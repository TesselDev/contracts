// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TesselHub} from "./TesselHub.sol";

/// @dev Bin pools and range pools share the same swap/quote shape.
interface ITesselPool {
    function swap(bool dir, uint256 amountIn, uint256 minAmountOut, address to, uint256 deadline) external returns (uint256);
    function quote(bool dir, uint256 amountIn) external view returns (uint256 amountOut, uint256 fee, uint256 after_);
}

interface IBinTokens {
    function tokenX() external view returns (IERC20);
    function tokenY() external view returns (IERC20);
}

interface IRangeTokens {
    function token0() external view returns (IERC20);
    function token1() external view returns (IERC20);
}

/// @title TesselRouter — exact-input swaps across bin and range pools
/// @notice Routes are found off chain (the app and SDK quote every candidate path); the router executes one
/// path atomically and checks the final output. It only calls pools registered in the hub and holds nothing
/// between transactions (docs/INVARIANTS.md items 16–17).
contract TesselRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Hop {
        address pool;
        bool dir; // bin pool: xForY, range pool: zeroForOne
    }

    TesselHub public immutable hub;

    error Expired();
    error NoHops();
    error UnknownPool(address pool);
    error BrokenPath(uint256 hop);
    error Slippage();
    error TransferAmountMismatch();

    constructor(TesselHub hub_) {
        hub = hub_;
    }

    function hopTokens(Hop calldata h) public view returns (IERC20 tokenIn, IERC20 tokenOut) {
        TesselHub.Kind k = hub.poolKind(h.pool);
        IERC20 a;
        IERC20 b;
        if (k == TesselHub.Kind.Bin) {
            a = IBinTokens(h.pool).tokenX();
            b = IBinTokens(h.pool).tokenY();
        } else if (k == TesselHub.Kind.Range) {
            a = IRangeTokens(h.pool).token0();
            b = IRangeTokens(h.pool).token1();
        } else {
            revert UnknownPool(h.pool);
        }
        return h.dir ? (a, b) : (b, a);
    }

    function quoteExactIn(Hop[] calldata hops, uint256 amountIn) external view returns (uint256 amountOut, uint256[] memory fees) {
        if (hops.length == 0) revert NoHops();
        fees = new uint256[](hops.length);
        amountOut = amountIn;
        IERC20 prevOut;
        for (uint256 i; i < hops.length; ++i) {
            (IERC20 tin, IERC20 tout) = hopTokens(hops[i]);
            if (i != 0 && tin != prevOut) revert BrokenPath(i);
            (amountOut, fees[i],) = ITesselPool(hops[i].pool).quote(hops[i].dir, amountOut);
            prevOut = tout;
        }
    }

    function swapExactIn(Hop[] calldata hops, uint256 amountIn, uint256 minAmountOut, address to, uint256 deadline)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        if (block.timestamp > deadline) revert Expired();
        uint256 n = hops.length;
        if (n == 0) revert NoHops();

        (IERC20 tin,) = hopTokens(hops[0]);
        uint256 before = tin.balanceOf(address(this));
        tin.safeTransferFrom(msg.sender, address(this), amountIn);
        if (tin.balanceOf(address(this)) - before != amountIn) revert TransferAmountMismatch();

        amountOut = amountIn;
        for (uint256 i; i < n; ++i) {
            (IERC20 hin, IERC20 hout) = hopTokens(hops[i]);
            if (hin != tin) revert BrokenPath(i);
            address recipient = i == n - 1 ? to : address(this);
            hin.forceApprove(hops[i].pool, amountOut);
            amountOut = ITesselPool(hops[i].pool).swap(hops[i].dir, amountOut, 0, recipient, deadline);
            tin = hout;
        }
        if (amountOut < minAmountOut) revert Slippage();
    }
}
