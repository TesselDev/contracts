// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TesselRouter} from "./TesselRouter.sol";

interface IWETH is IERC20 {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}

/// @title TesselEthRouter — swaps that start or end in native ETH, in one transaction
/// @notice Pools hold WETH. This wrapper wraps the ETH sent with the call before the swap, or unwraps the WETH a swap
/// produced and sends it on as ETH, so the user signs one transaction instead of wrap + swap or swap + unwrap. It routes
/// through `TesselRouter` unchanged (same pools, same checks), holds nothing between transactions, and has no owner
/// (docs/INVARIANTS.md 17a–17c).
contract TesselEthRouter is ReentrancyGuard {
    using SafeERC20 for IERC20;

    TesselRouter public immutable router;
    IWETH public immutable weth;

    error NoHops();
    error NoValue();
    error ZeroRecipient();
    error PathMustStartWithWeth();
    error PathMustEndWithWeth();
    error UseWethWithdraw();
    error TransferAmountMismatch();
    error OnlyWeth();
    error EthTransferFailed();

    constructor(TesselRouter router_, IWETH weth_) {
        router = router_;
        weth = weth_;
    }

    /// @dev ETH arrives only from WETH while unwrapping; plain transfers are refused so nothing can be left here.
    receive() external payable {
        if (msg.sender != address(weth)) revert OnlyWeth();
    }

    /// @notice Swap exactly `msg.value` ETH along `hops` (the first hop must take WETH); the output goes to `to`.
    function swapExactETHIn(TesselRouter.Hop[] calldata hops, uint256 minAmountOut, address to, uint256 deadline)
        external
        payable
        nonReentrant
        returns (uint256 amountOut)
    {
        if (msg.value == 0) revert NoValue();
        if (to == address(0)) revert ZeroRecipient();
        if (hops.length == 0) revert NoHops();
        (IERC20 tin,) = router.hopTokens(hops[0]);
        if (address(tin) != address(weth)) revert PathMustStartWithWeth();

        weth.deposit{value: msg.value}();
        IERC20(address(weth)).forceApprove(address(router), msg.value);
        amountOut = router.swapExactIn(hops, msg.value, minAmountOut, to, deadline);
    }

    /// @notice Swap exactly `amountIn` of the first hop's token (taken from the caller, who approved this contract) along
    /// `hops` (the last hop must give WETH), unwrap the WETH and send it to `to` as ETH.
    function swapExactInToETH(TesselRouter.Hop[] calldata hops, uint256 amountIn, uint256 minAmountOut, address to, uint256 deadline)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        if (to == address(0)) revert ZeroRecipient();
        uint256 n = hops.length;
        if (n == 0) revert NoHops();
        (IERC20 tin,) = router.hopTokens(hops[0]);
        (, IERC20 tout) = router.hopTokens(hops[n - 1]);
        if (address(tout) != address(weth)) revert PathMustEndWithWeth();
        if (address(tin) == address(weth)) revert UseWethWithdraw();

        uint256 before = tin.balanceOf(address(this));
        tin.safeTransferFrom(msg.sender, address(this), amountIn);
        if (tin.balanceOf(address(this)) - before != amountIn) revert TransferAmountMismatch();
        tin.forceApprove(address(router), amountIn);

        uint256 wethBefore = weth.balanceOf(address(this));
        router.swapExactIn(hops, amountIn, minAmountOut, address(this), deadline);
        amountOut = weth.balanceOf(address(this)) - wethBefore;

        weth.withdraw(amountOut);
        (bool ok,) = to.call{value: amountOut}("");
        if (!ok) revert EthTransferFailed();
    }
}
