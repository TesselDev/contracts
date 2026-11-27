// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {TesselHub} from "./TesselHub.sol";
import {TesselRouter} from "./TesselRouter.sol";

interface IProtocolFeePool {
    function collectProtocolFees() external returns (uint256, uint256);
}

interface IBurnable {
    function burn(uint256 amount) external;
}

interface IWETHDeposit {
    function deposit() external payable;
}

/// @title TesselBuyback — protocol revenue buys the platform token and burns it
/// @notice Set as the hub's fee recipient. It receives the protocol share of pool fees (`harvest`), the Uniswap route fee
/// (tokens or ETH) and x402 payments. Every amount it spends is split once: `treasuryBps` to the fixed treasury, the rest
/// swapped to `token` (TESSEL) through registered Tessel pools and burned. Tokens can leave only three ways: to `treasury`, into a
/// router swap whose output comes back here, or burned (docs/INVARIANTS.md 46–50). The owner sets keepers, input caps,
/// the cooldown and the treasury share (at most 50%); the owner cannot withdraw anything.
contract TesselBuyback is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint16 public constant MAX_TREASURY_BPS = 5_000;
    uint32 public constant MAX_INTERVAL = 7 days;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    TesselHub public immutable hub;
    TesselRouter public immutable router;
    IERC20 public immutable token;
    address public immutable treasury;
    /// @dev WETH, so ETH sent here (Uniswap route fee paid as ETH) can be wrapped and bought with. Zero disables it.
    address public immutable weth;
    /// @dev true: `token.burn` lowers total supply; false: burned TESSEL goes to DEAD.
    bool public immutable burnable;

    uint16 public treasuryBps;
    uint32 public minInterval;
    uint64 public lastBuyAt;
    mapping(address => bool) public isKeeper;
    /// @dev Largest amount of a token one buy may spend; 0 = the token cannot be spent by a buy.
    mapping(address => uint256) public maxIn;

    uint256 public totalBurned;
    mapping(address => uint256) public totalSpent;
    mapping(address => uint256) public totalToTreasury;

    event Harvested(address indexed pool, uint256 amountA, uint256 amountB);
    event BoughtAndBurned(address indexed tokenIn, uint256 spent, uint256 toTreasury, uint256 burned);
    event HeldBurned(uint256 toTreasury, uint256 burned);
    event EthWrapped(uint256 amount);
    event KeeperSet(address indexed keeper, bool allowed);
    event MaxInSet(address indexed token, uint256 amount);
    event TreasuryBpsSet(uint16 bps);
    event MinIntervalSet(uint32 seconds_);

    error ZeroAddress();
    error NotKeeper();
    error UnknownPool(address pool);
    error TooSoon();
    error OverCap();
    error NoMinOut();
    error NoHops();
    error PathMustEndWithToken();
    error UseBurnHeld();
    error InsufficientBalance();
    error BpsTooHigh();
    error IntervalTooLong();
    error NothingToDo();
    error NoWeth();

    constructor(
        address owner_,
        TesselHub hub_,
        TesselRouter router_,
        IERC20 token_,
        address treasury_,
        address weth_,
        bool burnable_,
        uint16 treasuryBps_,
        uint32 minInterval_
    ) Ownable(owner_) {
        if (address(hub_) == address(0) || address(router_) == address(0) || address(token_) == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        if (treasuryBps_ > MAX_TREASURY_BPS) revert BpsTooHigh();
        if (minInterval_ > MAX_INTERVAL) revert IntervalTooLong();
        hub = hub_;
        router = router_;
        token = token_;
        treasury = treasury_;
        weth = weth_;
        burnable = burnable_;
        treasuryBps = treasuryBps_;
        minInterval = minInterval_;
    }

    /// @dev Accepts ETH (the Uniswap route pays its fee in ETH when the output is ETH). `wrapEth` turns it into WETH.
    receive() external payable {}

    // ───────────── anyone ─────────────

    /// @notice Pull the protocol fees of registered pools here. Works only while this contract is the hub's fee recipient.
    function harvest(address[] calldata pools) external nonReentrant {
        for (uint256 i; i < pools.length; ++i) {
            if (hub.poolKind(pools[i]) == TesselHub.Kind.None) revert UnknownPool(pools[i]);
            (uint256 a, uint256 b) = IProtocolFeePool(pools[i]).collectProtocolFees();
            emit Harvested(pools[i], a, b);
        }
    }

    function wrapEth() external nonReentrant {
        if (weth == address(0)) revert NoWeth();
        uint256 v = address(this).balance;
        if (v == 0) revert NothingToDo();
        IWETHDeposit(weth).deposit{value: v}();
        emit EthWrapped(v);
    }

    /// @notice Burn the TESSEL held here (fees from TESSEL pools), after the treasury share. No price involved, so anyone may.
    function burnHeld() external nonReentrant returns (uint256 burned) {
        uint256 bal = token.balanceOf(address(this));
        if (bal == 0) revert NothingToDo();
        uint256 share = (bal * treasuryBps) / 10_000;
        if (share != 0) {
            token.safeTransfer(treasury, share);
            totalToTreasury[address(token)] += share;
        }
        burned = bal - share;
        _burn(burned);
        emit HeldBurned(share, burned);
    }

    // ───────────── keepers ─────────────

    /// @notice Spend `amountIn` of the first hop's token: the treasury share goes to `treasury`, the rest is swapped along
    /// `hops` (must end in TESSEL) and every TESSEL received is burned. `minTokenOut` (> 0) is checked by the router.
    function buyAndBurn(TesselRouter.Hop[] calldata hops, uint256 amountIn, uint256 minTokenOut, uint256 deadline)
        external
        nonReentrant
        returns (uint256 burned)
    {
        if (!isKeeper[msg.sender]) revert NotKeeper();
        if (block.timestamp < uint256(lastBuyAt) + minInterval) revert TooSoon();
        if (minTokenOut == 0) revert NoMinOut();
        uint256 n = hops.length;
        if (n == 0) revert NoHops();
        (IERC20 tin,) = router.hopTokens(hops[0]);
        (, IERC20 tout) = router.hopTokens(hops[n - 1]);
        if (tout != token) revert PathMustEndWithToken();
        if (tin == token) revert UseBurnHeld();
        if (amountIn == 0 || amountIn > maxIn[address(tin)]) revert OverCap();
        if (tin.balanceOf(address(this)) < amountIn) revert InsufficientBalance();
        lastBuyAt = uint64(block.timestamp);

        uint256 share = (amountIn * treasuryBps) / 10_000;
        uint256 swapIn = amountIn - share;
        if (share != 0) {
            tin.safeTransfer(treasury, share);
            totalToTreasury[address(tin)] += share;
        }
        totalSpent[address(tin)] += amountIn;

        uint256 before = token.balanceOf(address(this));
        tin.forceApprove(address(router), swapIn);
        router.swapExactIn(hops, swapIn, minTokenOut, address(this), deadline);
        tin.forceApprove(address(router), 0);
        burned = token.balanceOf(address(this)) - before;
        _burn(burned);
        emit BoughtAndBurned(address(tin), amountIn, share, burned);
    }

    // ───────────── owner ─────────────

    function setKeeper(address k, bool allowed) external onlyOwner {
        if (k == address(0)) revert ZeroAddress();
        isKeeper[k] = allowed;
        emit KeeperSet(k, allowed);
    }

    function setMaxIn(address t, uint256 amount) external onlyOwner {
        maxIn[t] = amount;
        emit MaxInSet(t, amount);
    }

    function setTreasuryBps(uint16 bps) external onlyOwner {
        if (bps > MAX_TREASURY_BPS) revert BpsTooHigh();
        treasuryBps = bps;
        emit TreasuryBpsSet(bps);
    }

    function setMinInterval(uint32 s) external onlyOwner {
        if (s > MAX_INTERVAL) revert IntervalTooLong();
        minInterval = s;
        emit MinIntervalSet(s);
    }

    // ───────────── internal ─────────────

    function _burn(uint256 amount) internal {
        if (amount == 0) return;
        if (burnable) IBurnable(address(token)).burn(amount);
        else token.safeTransfer(DEAD, amount);
        totalBurned += amount;
    }
}
