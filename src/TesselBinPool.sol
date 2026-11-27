// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {BinMath} from "./libraries/BinMath.sol";
import {BinTree} from "./libraries/BinTree.sol";
import {VolatilityFee} from "./libraries/VolatilityFee.sol";

interface ITesselHubFees {
    function feeRecipient() external view returns (address);
}

/// @title TesselBinPool — discrete-bin liquidity (DLMM)
/// @notice Liquidity sits in price bins. Inside a bin the price is fixed (constant sum, zero slippage);
/// a swap moves to the next bin only when the current one runs out. See docs/INVARIANTS.md (items 1–10).
/// No owner, no upgrade, no pause. The hub can only set the protocol share of fees (max 50%).
contract TesselBinPool is ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using BinTree for BinTree.Tree;

    struct Bin {
        uint128 reserveX;
        uint128 reserveY;
    }

    uint256 public constant MIN_SHARES = 1_000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint16 public constant MAX_PROTOCOL_SHARE = 5_000; // 50% of the fee

    address public immutable hub;
    IERC20 public immutable tokenX;
    IERC20 public immutable tokenY;
    uint16 public immutable binStep;

    VolatilityFee.Params internal _params;
    VolatilityFee.State internal _vol;

    uint24 public activeId;
    uint16 public protocolShare; // bps of each fee kept by the protocol
    uint128 public protocolFeesX;
    uint128 public protocolFeesY;

    mapping(uint24 => Bin) internal _bins;
    mapping(uint24 => uint256) public totalShares;
    mapping(uint24 => mapping(address => uint256)) public balanceOf;
    BinTree.Tree internal _tree;

    event Swap(
        address indexed sender,
        address indexed to,
        bool xForY,
        uint256 amountIn,
        uint256 amountOut,
        uint256 fee,
        uint24 activeIdAfter
    );
    event Deposit(address indexed sender, address indexed to, uint24 indexed id, uint256 amountX, uint256 amountY, uint256 shares);
    event Withdraw(address indexed sender, address indexed to, uint24 indexed id, uint256 amountX, uint256 amountY, uint256 shares);
    event SharesTransfer(address indexed from, address indexed to, uint24 indexed id, uint256 shares);
    event ProtocolShareSet(uint16 share);
    event ProtocolFeesCollected(address indexed to, uint256 amountX, uint256 amountY);

    error Expired();
    error OnlyHub();
    error OnlyFeeRecipient();
    error BadLength();
    error WrongSide(uint24 id);
    error ZeroShares(uint24 id);
    error Slippage();
    error ActiveIdMoved(uint24 activeId);
    error InsufficientLiquidity();
    error ZeroAmount();
    error TransferAmountMismatch();
    error InsufficientShares();
    error ShareTooHigh();

    modifier ensure(uint256 deadline) {
        if (block.timestamp > deadline) revert Expired();
        _;
    }

    constructor(
        address hub_,
        IERC20 tokenX_,
        IERC20 tokenY_,
        uint16 binStep_,
        uint24 activeId_,
        VolatilityFee.Params memory params_,
        uint16 protocolShare_
    ) {
        VolatilityFee.validate(params_);
        if (protocolShare_ > MAX_PROTOCOL_SHARE) revert ShareTooHigh();
        BinMath.getPrice(activeId_, binStep_); // reverts when the price is out of range
        hub = hub_;
        tokenX = tokenX_;
        tokenY = tokenY_;
        binStep = binStep_;
        activeId = activeId_;
        _params = params_;
        protocolShare = protocolShare_;
        _vol.idReference = activeId_;
        _vol.lastUpdate = uint40(block.timestamp);
    }

    // ───────────────────────────── views ─────────────────────────────

    function getBin(uint24 id) external view returns (uint128 reserveX, uint128 reserveY) {
        Bin memory b = _bins[id];
        return (b.reserveX, b.reserveY);
    }

    function getPrice(uint24 id) external view returns (uint256) {
        return BinMath.getPrice(id, binStep);
    }

    function feeParameters() external view returns (VolatilityFee.Params memory) {
        return _params;
    }

    function volatilityState() external view returns (VolatilityFee.State memory) {
        return _vol;
    }

    /// @notice Current total fee rate (1e18 = 100%) for a swap that stays in the active bin right now.
    function currentFee() external view returns (uint256) {
        VolatilityFee.State memory s = _vol;
        VolatilityFee.updateReferences(s, _params, activeId, block.timestamp);
        VolatilityFee.updateAccumulator(s, _params, activeId);
        return VolatilityFee.totalFee(s, _params, binStep);
    }

    /// @notice Next bin with liquidity strictly below / above `id`.
    function nextBin(uint24 id, bool below) external view returns (bool found, uint24 next) {
        return below ? _tree.findBelow(id) : _tree.findAbove(id);
    }

    /// @notice Simulates a swap with the same math as `swap`. Reverts with InsufficientLiquidity if it cannot fill.
    function quote(bool xForY, uint256 amountIn) external view returns (uint256 amountOut, uint256 fee, uint24 idAfter) {
        (amountOut, fee, idAfter) = _swapView(xForY, amountIn);
    }

    // ───────────────────────────── swap ─────────────────────────────

    /// @notice Exact-input swap. Pulls `amountIn` of the input token from msg.sender.
    function swap(bool xForY, uint256 amountIn, uint256 minAmountOut, address to, uint256 deadline)
        external
        nonReentrant
        ensure(deadline)
        returns (uint256 amountOut)
    {
        if (amountIn == 0) revert ZeroAmount();
        _pull(xForY ? tokenX : tokenY, amountIn);

        VolatilityFee.Params memory p = _params;
        VolatilityFee.State memory vs = _vol;
        VolatilityFee.updateReferences(vs, p, activeId, block.timestamp);

        uint24 id = activeId;
        uint256 left = amountIn;
        uint256 feeTotal;
        uint256 protoTotal;
        uint256 share = protocolShare;

        while (true) {
            Bin storage b = _bins[id];
            uint256 reserveOut = xForY ? b.reserveY : b.reserveX;
            if (reserveOut != 0) {
                VolatilityFee.updateAccumulator(vs, p, id);
                uint256 f = VolatilityFee.totalFee(vs, p, binStep);
                BinMath.Step memory s = BinMath.step(xForY, left, reserveOut, BinMath.getPrice(id, binStep), f);
                if (s.amountInNet != 0 || s.fee != 0) {
                    uint256 proto = (s.fee * share) / BinMath.BPS;
                    uint256 addIn = s.amountInNet + s.fee - proto;
                    if (xForY) {
                        b.reserveX = (uint256(b.reserveX) + addIn).toUint128();
                        b.reserveY = (reserveOut - s.amountOut).toUint128();
                    } else {
                        b.reserveY = (uint256(b.reserveY) + addIn).toUint128();
                        b.reserveX = (reserveOut - s.amountOut).toUint128();
                    }
                    left -= s.amountInNet + s.fee;
                    amountOut += s.amountOut;
                    feeTotal += s.fee;
                    protoTotal += proto;
                }
                if (left == 0) break;
            }
            (bool found, uint24 next) = xForY ? _tree.findBelow(id) : _tree.findAbove(id);
            if (!found) revert InsufficientLiquidity();
            id = next;
        }

        if (amountOut < minAmountOut) revert Slippage();
        activeId = id;
        _vol = vs;
        if (xForY) protocolFeesX = (uint256(protocolFeesX) + protoTotal).toUint128();
        else protocolFeesY = (uint256(protocolFeesY) + protoTotal).toUint128();

        (xForY ? tokenY : tokenX).safeTransfer(to, amountOut);
        emit Swap(msg.sender, to, xForY, amountIn, amountOut, feeTotal, id);
    }

    function _swapView(bool xForY, uint256 amountIn) internal view returns (uint256 amountOut, uint256 feeTotal, uint24 id) {
        if (amountIn == 0) revert ZeroAmount();
        VolatilityFee.Params memory p = _params;
        VolatilityFee.State memory vs = _vol;
        VolatilityFee.updateReferences(vs, p, activeId, block.timestamp);
        id = activeId;
        uint256 left = amountIn;
        while (true) {
            Bin memory b = _bins[id];
            uint256 reserveOut = xForY ? b.reserveY : b.reserveX;
            if (reserveOut != 0) {
                VolatilityFee.updateAccumulator(vs, p, id);
                uint256 f = VolatilityFee.totalFee(vs, p, binStep);
                BinMath.Step memory s = BinMath.step(xForY, left, reserveOut, BinMath.getPrice(id, binStep), f);
                left -= s.amountInNet + s.fee;
                amountOut += s.amountOut;
                feeTotal += s.fee;
                if (left == 0) break;
            }
            (bool found, uint24 next) = xForY ? _tree.findBelow(id) : _tree.findAbove(id);
            if (!found) revert InsufficientLiquidity();
            id = next;
        }
    }

    // ───────────────────────────── liquidity ─────────────────────────────

    struct AddParams {
        uint24[] ids;
        uint256[] amountsX;
        uint256[] amountsY;
        uint256[] minShares;
        uint24 expectedActiveId;
        uint24 idSlippage;
        address to;
        uint256 deadline;
    }

    /// @notice Adds liquidity bin by bin. Bins above the active bin take only X, bins below take only Y.
    /// Bins that already have shares take amounts proportional to their reserves; only what is used is pulled.
    /// If the pool holds no liquidity at all, the active bin is moved to `expectedActiveId` first.
    function addLiquidity(AddParams calldata a)
        external
        nonReentrant
        ensure(a.deadline)
        returns (uint256 usedX, uint256 usedY, uint256[] memory shares)
    {
        uint256 n = a.ids.length;
        if (n == 0 || a.amountsX.length != n || a.amountsY.length != n || a.minShares.length != n) revert BadLength();

        if (_tree.isEmpty()) {
            BinMath.getPrice(a.expectedActiveId, binStep);
            activeId = a.expectedActiveId;
            _vol.idReference = a.expectedActiveId;
        } else {
            uint24 cur = activeId;
            uint256 diff = cur > a.expectedActiveId ? cur - a.expectedActiveId : a.expectedActiveId - cur;
            if (diff > a.idSlippage) revert ActiveIdMoved(cur);
        }

        uint24 active = activeId;
        shares = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            uint24 id = a.ids[i];
            uint256 x = a.amountsX[i];
            uint256 y = a.amountsY[i];
            if ((id > active && y != 0) || (id < active && x != 0)) revert WrongSide(id);

            (uint256 ux, uint256 uy, uint256 s) = _deposit(id, x, y, a.to);
            if (s < a.minShares[i]) revert Slippage();
            usedX += ux;
            usedY += uy;
            shares[i] = s;
        }
        if (usedX != 0) _pull(tokenX, usedX);
        if (usedY != 0) _pull(tokenY, usedY);
    }

    function _deposit(uint24 id, uint256 x, uint256 y, address to) internal returns (uint256 ux, uint256 uy, uint256 s) {
        Bin storage b = _bins[id];
        uint256 supply = totalShares[id];
        if (supply == 0) {
            uint256 value = BinMath.valueInY(x, y, BinMath.getPrice(id, binStep));
            if (value <= MIN_SHARES) revert ZeroShares(id);
            ux = x;
            uy = y;
            s = value - MIN_SHARES;
            totalShares[id] = value;
            balanceOf[id][DEAD] = MIN_SHARES;
            _tree.add(id);
        } else {
            uint256 rx = b.reserveX;
            uint256 ry = b.reserveY;
            if (rx == 0 && ry == 0) revert ZeroShares(id);
            uint256 sx = rx == 0 ? type(uint256).max : Math.mulDiv(x, supply, rx);
            uint256 sy = ry == 0 ? type(uint256).max : Math.mulDiv(y, supply, ry);
            s = sx < sy ? sx : sy;
            if (s == 0) revert ZeroShares(id);
            ux = rx == 0 ? 0 : Math.mulDiv(s, rx, supply, Math.Rounding.Ceil);
            uy = ry == 0 ? 0 : Math.mulDiv(s, ry, supply, Math.Rounding.Ceil);
            totalShares[id] = supply + s;
        }
        b.reserveX = (uint256(b.reserveX) + ux).toUint128();
        b.reserveY = (uint256(b.reserveY) + uy).toUint128();
        balanceOf[id][to] += s;
        emit Deposit(msg.sender, to, id, ux, uy, s);
    }

    /// @notice Burns shares of msg.sender and sends the pro-rata reserves to `to`.
    function removeLiquidity(
        uint24[] calldata ids,
        uint256[] calldata shareAmounts,
        uint256 minX,
        uint256 minY,
        address to,
        uint256 deadline
    ) external nonReentrant ensure(deadline) returns (uint256 outX, uint256 outY) {
        uint256 n = ids.length;
        if (n == 0 || shareAmounts.length != n) revert BadLength();
        for (uint256 i; i < n; ++i) {
            uint24 id = ids[i];
            uint256 s = shareAmounts[i];
            if (s == 0) revert ZeroAmount();
            uint256 bal = balanceOf[id][msg.sender];
            if (bal < s) revert InsufficientShares();
            uint256 supply = totalShares[id];
            Bin storage b = _bins[id];
            uint256 ax = Math.mulDiv(s, b.reserveX, supply);
            uint256 ay = Math.mulDiv(s, b.reserveY, supply);
            balanceOf[id][msg.sender] = bal - s;
            totalShares[id] = supply - s;
            b.reserveX = uint128(b.reserveX - ax);
            b.reserveY = uint128(b.reserveY - ay);
            outX += ax;
            outY += ay;
            emit Withdraw(msg.sender, to, id, ax, ay, s);
        }
        if (outX < minX || outY < minY) revert Slippage();
        if (outX != 0) tokenX.safeTransfer(to, outX);
        if (outY != 0) tokenY.safeTransfer(to, outY);
    }

    /// @notice Moves bin shares (used by the positions contract and LP agents acting through charters).
    function transferShares(uint24[] calldata ids, uint256[] calldata amounts, address to) external nonReentrant {
        uint256 n = ids.length;
        if (n != amounts.length) revert BadLength();
        for (uint256 i; i < n; ++i) {
            uint256 bal = balanceOf[ids[i]][msg.sender];
            if (bal < amounts[i]) revert InsufficientShares();
            balanceOf[ids[i]][msg.sender] = bal - amounts[i];
            balanceOf[ids[i]][to] += amounts[i];
            emit SharesTransfer(msg.sender, to, ids[i], amounts[i]);
        }
    }

    // ───────────────────────────── protocol ─────────────────────────────

    function setProtocolShare(uint16 share) external {
        if (msg.sender != hub) revert OnlyHub();
        if (share > MAX_PROTOCOL_SHARE) revert ShareTooHigh();
        protocolShare = share;
        emit ProtocolShareSet(share);
    }

    function collectProtocolFees() external nonReentrant returns (uint256 ax, uint256 ay) {
        address recipient = ITesselHubFees(hub).feeRecipient();
        if (msg.sender != recipient) revert OnlyFeeRecipient();
        ax = protocolFeesX;
        ay = protocolFeesY;
        protocolFeesX = 0;
        protocolFeesY = 0;
        if (ax != 0) tokenX.safeTransfer(recipient, ax);
        if (ay != 0) tokenY.safeTransfer(recipient, ay);
        emit ProtocolFeesCollected(recipient, ax, ay);
    }

    function _pull(IERC20 token, uint256 amount) internal {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        if (token.balanceOf(address(this)) - before != amount) revert TransferAmountMismatch();
    }
}
