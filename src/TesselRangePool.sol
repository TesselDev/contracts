// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {RangeMath} from "./libraries/RangeMath.sol";

interface ITesselHubFeeRecipient {
    function feeRecipient() external view returns (address);
}

/// @title TesselRangePool — one fixed price range (DAMM)
/// @notice All liquidity sits in one range [low, high]. LP shares are this ERC-20: 1 share = 1 unit of liquidity.
/// The fee starts at `startFee` when the first liquidity arrives and falls linearly to `baseFee` over
/// `decaySeconds`, so early snipers pay LPs. LP fees accrue per share and are claimed with `collect`.
/// See docs/INVARIANTS.md (items 11–15). No owner, no upgrade, no pause.
contract TesselRangePool is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 internal constant Q128 = 1 << 128;
    uint256 public constant FEE_ONE = 1_000_000;
    uint256 public constant MAX_FEE = 100_000; // 10%
    uint16 public constant MAX_PROTOCOL_SHARE = 5_000;

    address public immutable hub;
    IERC20 public immutable token0;
    IERC20 public immutable token1;
    uint160 public immutable sqrtLowX96;
    uint160 public immutable sqrtHighX96;
    uint24 public immutable baseFee;
    uint24 public immutable startFee;
    uint32 public immutable decaySeconds;

    uint160 public sqrtPriceX96;
    uint40 public launchedAt; // first liquidity
    uint16 public protocolShare;

    uint128 public reserve0;
    uint128 public reserve1;
    uint128 public protocolFees0;
    uint128 public protocolFees1;
    uint128 public lpFees0; // fees owed to LPs (claimed or not), still held by the pool
    uint128 public lpFees1;

    uint256 public feeGrowth0X128;
    uint256 public feeGrowth1X128;
    mapping(address => uint256) public lastGrowth0;
    mapping(address => uint256) public lastGrowth1;
    mapping(address => uint256) public owed0;
    mapping(address => uint256) public owed1;

    event Swap(address indexed sender, address indexed to, bool zeroForOne, uint256 amountIn, uint256 amountOut, uint256 fee, uint160 sqrtPriceAfter);
    event Mint(address indexed sender, address indexed to, uint256 liquidity, uint256 amount0, uint256 amount1);
    event Burn(address indexed sender, address indexed to, uint256 liquidity, uint256 amount0, uint256 amount1);
    event Collect(address indexed owner, address indexed to, uint256 amount0, uint256 amount1);
    event ProtocolShareSet(uint16 share);
    event ProtocolFeesCollected(address indexed to, uint256 amount0, uint256 amount1);

    error Expired();
    error BadRange();
    error BadFee();
    error ZeroAmount();
    error Slippage();
    error InsufficientLiquidity();
    error TransferAmountMismatch();
    error OnlyHub();
    error OnlyFeeRecipient();
    error ShareTooHigh();
    error TooLarge();

    modifier ensure(uint256 deadline) {
        if (block.timestamp > deadline) revert Expired();
        _;
    }

    constructor(
        address hub_,
        IERC20 token0_,
        IERC20 token1_,
        uint160 sqrtLow_,
        uint160 sqrtHigh_,
        uint160 sqrtStart_,
        uint24 baseFee_,
        uint24 startFee_,
        uint32 decaySeconds_,
        uint16 protocolShare_
    ) ERC20("Tessel Range LP", "TSL-RLP") {
        if (sqrtLow_ == 0 || sqrtLow_ >= sqrtHigh_ || sqrtStart_ < sqrtLow_ || sqrtStart_ > sqrtHigh_) revert BadRange();
        if (baseFee_ == 0 || startFee_ < baseFee_ || startFee_ > MAX_FEE) revert BadFee();
        if (protocolShare_ > MAX_PROTOCOL_SHARE) revert ShareTooHigh();
        hub = hub_;
        token0 = token0_;
        token1 = token1_;
        sqrtLowX96 = sqrtLow_;
        sqrtHighX96 = sqrtHigh_;
        sqrtPriceX96 = sqrtStart_;
        baseFee = baseFee_;
        startFee = startFee_;
        decaySeconds = decaySeconds_;
        protocolShare = protocolShare_;
    }

    // ───────────── views ─────────────

    /// @notice Fee rate now (1e6 = 100%).
    function currentFee() public view returns (uint256) {
        if (launchedAt == 0 || decaySeconds == 0) return launchedAt == 0 ? startFee : baseFee;
        uint256 elapsed = block.timestamp - launchedAt;
        if (elapsed >= decaySeconds) return baseFee;
        return startFee - (uint256(startFee - baseFee) * elapsed) / decaySeconds;
    }

    function liquidity() public view returns (uint256) {
        return totalSupply();
    }

    /// @notice Token amounts needed to add `L` liquidity at the current price (rounded up).
    function amountsForLiquidity(uint256 L) public view returns (uint256 a0, uint256 a1) {
        uint256 p = sqrtPriceX96;
        a0 = RangeMath.amount0(L, p, sqrtHighX96, true);
        a1 = RangeMath.amount1(L, sqrtLowX96, p, true);
    }

    function pendingFees(address a) external view returns (uint256 f0, uint256 f1) {
        uint256 bal = balanceOf(a);
        f0 = owed0[a] + Math.mulDiv(bal, feeGrowth0X128 - lastGrowth0[a], Q128);
        f1 = owed1[a] + Math.mulDiv(bal, feeGrowth1X128 - lastGrowth1[a], Q128);
    }

    function quote(bool zeroForOne, uint256 amountIn) external view returns (uint256 amountOut, uint256 fee, uint160 sqrtAfter) {
        (amountOut, fee, sqrtAfter) = _compute(zeroForOne, amountIn);
    }

    // ───────────── swap ─────────────

    function _compute(bool zeroForOne, uint256 amountIn) internal view returns (uint256 out, uint256 fee, uint160 next) {
        if (amountIn == 0) revert ZeroAmount();
        if (amountIn > type(uint128).max) revert TooLarge();
        uint256 L = totalSupply();
        if (L == 0) revert InsufficientLiquidity();
        fee = Math.mulDiv(amountIn, currentFee(), FEE_ONE, Math.Rounding.Ceil);
        uint256 net = amountIn - fee;
        uint256 p = sqrtPriceX96;
        uint256 n;
        if (zeroForOne) {
            n = RangeMath.nextSqrtFrom0(p, L, net);
            if (n < sqrtLowX96) revert InsufficientLiquidity();
            out = RangeMath.amount1(L, n, p, false);
            if (out > reserve1) out = reserve1;
        } else {
            n = RangeMath.nextSqrtFrom1(p, L, net);
            if (n > sqrtHighX96) revert InsufficientLiquidity();
            out = RangeMath.amount0(L, p, n, false);
            if (out > reserve0) out = reserve0;
        }
        next = uint160(n);
    }

    function swap(bool zeroForOne, uint256 amountIn, uint256 minAmountOut, address to, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        returns (uint256 amountOut)
    {
        uint256 fee;
        uint160 next;
        (amountOut, fee, next) = _compute(zeroForOne, amountIn);
        if (amountOut < minAmountOut) revert Slippage();
        _pull(zeroForOne ? token0 : token1, amountIn);

        uint256 proto = (fee * protocolShare) / 10_000;
        uint256 lpFee = fee - proto;
        uint256 L = totalSupply();
        uint256 net = amountIn - fee;
        if (zeroForOne) {
            reserve0 += uint128(net);
            reserve1 -= uint128(amountOut);
            protocolFees0 += uint128(proto);
            lpFees0 += uint128(lpFee);
            feeGrowth0X128 += Math.mulDiv(lpFee, Q128, L);
        } else {
            reserve1 += uint128(net);
            reserve0 -= uint128(amountOut);
            protocolFees1 += uint128(proto);
            lpFees1 += uint128(lpFee);
            feeGrowth1X128 += Math.mulDiv(lpFee, Q128, L);
        }
        sqrtPriceX96 = next;
        (zeroForOne ? token1 : token0).safeTransfer(to, amountOut);
        emit Swap(msg.sender, to, zeroForOne, amountIn, amountOut, fee, next);
    }

    // ───────────── liquidity ─────────────

    function mint(uint256 L, uint256 max0, uint256 max1, address to, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        returns (uint256 a0, uint256 a1)
    {
        if (L == 0) revert ZeroAmount();
        if (L > type(uint128).max) revert TooLarge();
        (a0, a1) = amountsForLiquidity(L);
        if (a0 > type(uint128).max || a1 > type(uint128).max) revert TooLarge();
        if (a0 > max0 || a1 > max1) revert Slippage();
        if (a0 == 0 && a1 == 0) revert ZeroAmount();
        if (a0 != 0) _pull(token0, a0);
        if (a1 != 0) _pull(token1, a1);
        reserve0 += uint128(a0);
        reserve1 += uint128(a1);
        if (launchedAt == 0) launchedAt = uint40(block.timestamp);
        _mint(to, L);
        emit Mint(msg.sender, to, L, a0, a1);
    }

    function burn(uint256 L, uint256 min0, uint256 min1, address to, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        returns (uint256 a0, uint256 a1)
    {
        if (L == 0) revert ZeroAmount();
        uint256 p = sqrtPriceX96;
        a0 = RangeMath.amount0(L, p, sqrtHighX96, false);
        a1 = RangeMath.amount1(L, sqrtLowX96, p, false);
        // When the last shares leave, hand out everything that is left so no reserve is stuck.
        if (L == totalSupply()) {
            a0 = reserve0;
            a1 = reserve1;
        }
        if (a0 > reserve0) a0 = reserve0;
        if (a1 > reserve1) a1 = reserve1;
        if (a0 < min0 || a1 < min1) revert Slippage();
        _burn(msg.sender, L);
        reserve0 -= uint128(a0);
        reserve1 -= uint128(a1);
        if (a0 != 0) token0.safeTransfer(to, a0);
        if (a1 != 0) token1.safeTransfer(to, a1);
        emit Burn(msg.sender, to, L, a0, a1);
    }

    function collect(address to) external nonReentrant returns (uint256 f0, uint256 f1) {
        _settle(msg.sender);
        f0 = owed0[msg.sender];
        f1 = owed1[msg.sender];
        owed0[msg.sender] = 0;
        owed1[msg.sender] = 0;
        lpFees0 -= uint128(f0);
        lpFees1 -= uint128(f1);
        if (f0 != 0) token0.safeTransfer(to, f0);
        if (f1 != 0) token1.safeTransfer(to, f1);
        emit Collect(msg.sender, to, f0, f1);
    }

    // ───────────── protocol ─────────────

    function setProtocolShare(uint16 share) external {
        if (msg.sender != hub) revert OnlyHub();
        if (share > MAX_PROTOCOL_SHARE) revert ShareTooHigh();
        protocolShare = share;
        emit ProtocolShareSet(share);
    }

    function collectProtocolFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        address r = ITesselHubFeeRecipient(hub).feeRecipient();
        if (msg.sender != r) revert OnlyFeeRecipient();
        a0 = protocolFees0;
        a1 = protocolFees1;
        protocolFees0 = 0;
        protocolFees1 = 0;
        if (a0 != 0) token0.safeTransfer(r, a0);
        if (a1 != 0) token1.safeTransfer(r, a1);
        emit ProtocolFeesCollected(r, a0, a1);
    }

    // ───────────── internals ─────────────

    function _settle(address a) internal {
        if (a == address(0)) return;
        uint256 bal = balanceOf(a);
        uint256 g0 = feeGrowth0X128;
        uint256 g1 = feeGrowth1X128;
        if (bal != 0) {
            owed0[a] += Math.mulDiv(bal, g0 - lastGrowth0[a], Q128);
            owed1[a] += Math.mulDiv(bal, g1 - lastGrowth1[a], Q128);
        }
        lastGrowth0[a] = g0;
        lastGrowth1[a] = g1;
    }

    /// @dev Settles fees for both sides before any balance change, so shares never carry past fees.
    function _update(address from, address to, uint256 value) internal override {
        _settle(from);
        _settle(to);
        super._update(from, to, value);
    }

    function _pull(IERC20 token, uint256 amount) internal {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) - before != amount) revert TransferAmountMismatch();
    }
}
