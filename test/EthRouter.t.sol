// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselEthRouter, IWETH} from "../src/TesselEthRouter.sol";
import {LocalWETH} from "../src/mocks/LocalTokens.sol";
import {FeeOnTransferERC20} from "./utils/Mocks.sol";

/// @dev Refuses ETH.
contract NoEth {}

/// @dev Tries to swap again through the wrapper when it receives ETH.
contract Reenterer {
    TesselEthRouter internal immutable eth;
    TesselRouter.Hop[] internal hops;

    constructor(TesselEthRouter e) {
        eth = e;
    }

    function setHops(TesselRouter.Hop[] memory h) external {
        delete hops;
        for (uint256 i; i < h.length; ++i) hops.push(h[i]);
    }

    receive() external payable {
        eth.swapExactETHIn{value: msg.value}(hops, 0, address(this), block.timestamp);
    }
}

contract EthRouterTest is Base {
    uint160 internal constant Q96 = uint160(1 << 96);
    LocalWETH internal weth;
    TesselEthRouter internal eth;
    TesselRangePool internal rangeWA; // WETH / A
    TesselBinPool internal binAB; // A / B

    function setUp() public override {
        super.setUp();
        weth = new LocalWETH(address(this), 0);
        eth = new TesselEthRouter(router, IWETH(address(weth)));

        rangeWA = TesselRangePool(hub.createRangePool(address(weth), address(tA), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1));
        vm.deal(alice, 2_000 ether);
        vm.startPrank(alice);
        weth.deposit{value: 2_000 ether}();
        weth.approve(address(rangeWA), type(uint256).max);
        vm.stopPrank();
        _fund(alice, tA, 2_000 ether, address(rangeWA));
        vm.prank(alice);
        rangeWA.mint(1_000 ether, type(uint256).max, type(uint256).max, alice, block.timestamp);

        binAB = TesselBinPool(hub.createBinPool(address(tA), address(tB), STEP, MID));
        _seedBinPool(binAB, alice, 100 ether);

        vm.deal(bob, 100 ether);
        _fund(bob, tB, 100 ether, address(eth));
        _fund(bob, tA, 100 ether, address(eth));
    }

    function _hop(address pool, address tokenIn) internal view returns (TesselRouter.Hop memory h) {
        (address a,) = _pair(pool);
        h = TesselRouter.Hop(pool, a == tokenIn);
    }

    function _pair(address pool) internal view returns (address a, address b) {
        if (pool == address(rangeWA)) return (address(rangeWA.token0()), address(rangeWA.token1()));
        return (address(binAB.tokenX()), address(binAB.tokenY()));
    }

    /// ETH -> A -> B
    function _ethToB() internal view returns (TesselRouter.Hop[] memory hops) {
        hops = new TesselRouter.Hop[](2);
        hops[0] = _hop(address(rangeWA), address(weth));
        hops[1] = _hop(address(binAB), address(tA));
    }

    /// B -> A -> ETH
    function _bToEth() internal view returns (TesselRouter.Hop[] memory hops) {
        hops = new TesselRouter.Hop[](2);
        hops[0] = _hop(address(binAB), address(tB));
        hops[1] = _hop(address(rangeWA), address(tA));
    }

    function _empty() internal view {
        assertEq(address(eth).balance, 0, "eth router holds ETH");
        assertEq(weth.balanceOf(address(eth)), 0, "eth router holds WETH");
        assertEq(tA.balanceOf(address(eth)), 0, "eth router holds A");
        assertEq(tB.balanceOf(address(eth)), 0, "eth router holds B");
        assertEq(weth.balanceOf(address(router)), 0, "router holds WETH");
        assertEq(tA.balanceOf(address(router)), 0, "router holds A");
        assertEq(weth.allowance(address(eth), address(router)), 0, "allowance left");
        assertEq(tB.allowance(address(eth), address(router)), 0, "allowance left");
    }

    // ---- ETH in ----

    function test_ethInTwoHopMatchesQuoteAndLeavesNothing() public {
        TesselRouter.Hop[] memory hops = _ethToB();
        (uint256 q,) = router.quoteExactIn(hops, 1 ether);
        uint256 b0 = tB.balanceOf(bob);
        vm.prank(bob);
        uint256 out = eth.swapExactETHIn{value: 1 ether}(hops, q, bob, block.timestamp);
        assertEq(out, q);
        assertEq(tB.balanceOf(bob) - b0, q);
        assertEq(bob.balance, 99 ether);
        _empty();
    }

    function test_ethInOneHopToOtherRecipient() public {
        TesselRouter.Hop[] memory hops = new TesselRouter.Hop[](1);
        hops[0] = _hop(address(rangeWA), address(weth));
        (uint256 q,) = router.quoteExactIn(hops, 2 ether);
        vm.prank(bob);
        eth.swapExactETHIn{value: 2 ether}(hops, q, carol(), block.timestamp);
        assertEq(tA.balanceOf(carol()), q);
        _empty();
    }

    function test_ethInPathMustStartWithWeth() public {
        TesselRouter.Hop[] memory hops = new TesselRouter.Hop[](1);
        hops[0] = _hop(address(binAB), address(tA));
        vm.prank(bob);
        vm.expectRevert(TesselEthRouter.PathMustStartWithWeth.selector);
        eth.swapExactETHIn{value: 1 ether}(hops, 0, bob, block.timestamp);
    }

    function test_ethInNeedsValueHopsAndRecipient() public {
        TesselRouter.Hop[] memory hops = _ethToB();
        vm.startPrank(bob);
        vm.expectRevert(TesselEthRouter.NoValue.selector);
        eth.swapExactETHIn(hops, 0, bob, block.timestamp);
        vm.expectRevert(TesselEthRouter.ZeroRecipient.selector);
        eth.swapExactETHIn{value: 1 ether}(hops, 0, address(0), block.timestamp);
        vm.expectRevert(TesselEthRouter.NoHops.selector);
        eth.swapExactETHIn{value: 1 ether}(new TesselRouter.Hop[](0), 0, bob, block.timestamp);
        vm.stopPrank();
    }

    function test_slippageEthIn() public {
        TesselRouter.Hop[] memory hops = _ethToB();
        (uint256 q,) = router.quoteExactIn(hops, 1 ether);
        vm.prank(bob);
        vm.expectRevert(TesselRouter.Slippage.selector);
        eth.swapExactETHIn{value: 1 ether}(hops, q + 1, bob, block.timestamp);
        assertEq(bob.balance, 100 ether);
        _empty();
    }

    function test_expiredAndUnknownPool() public {
        TesselRouter.Hop[] memory hops = _ethToB();
        vm.prank(bob);
        vm.expectRevert(TesselRouter.Expired.selector);
        eth.swapExactETHIn{value: 1 ether}(hops, 0, bob, block.timestamp - 1);

        hops[1] = TesselRouter.Hop(address(0xBAD), true);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TesselRouter.UnknownPool.selector, address(0xBAD)));
        eth.swapExactETHIn{value: 1 ether}(hops, 0, bob, block.timestamp);
    }

    // ---- ETH out ----

    function test_ethOutTwoHopMatchesQuoteAndLeavesNothing() public {
        TesselRouter.Hop[] memory hops = _bToEth();
        (uint256 q,) = router.quoteExactIn(hops, 5 ether);
        uint256 e0 = bob.balance;
        vm.prank(bob);
        uint256 out = eth.swapExactInToETH(hops, 5 ether, q, bob, block.timestamp);
        assertEq(out, q);
        assertEq(bob.balance - e0, q);
        assertEq(tB.balanceOf(bob), 95 ether);
        _empty();
    }

    function test_ethOutPathMustEndWithWethAndNotStartWithIt() public {
        TesselRouter.Hop[] memory hops = new TesselRouter.Hop[](1);
        hops[0] = _hop(address(binAB), address(tB));
        vm.prank(bob);
        vm.expectRevert(TesselEthRouter.PathMustEndWithWeth.selector);
        eth.swapExactInToETH(hops, 1 ether, 0, bob, block.timestamp);

        // WETH -> A -> ... -> WETH is not a swap to ETH; WETH alone unwraps with WETH.withdraw.
        TesselRouter.Hop[] memory loop = new TesselRouter.Hop[](2);
        loop[0] = _hop(address(rangeWA), address(weth));
        loop[1] = _hop(address(rangeWA), address(tA));
        vm.prank(bob);
        vm.expectRevert(TesselEthRouter.UseWethWithdraw.selector);
        eth.swapExactInToETH(loop, 1 ether, 0, bob, block.timestamp);
    }

    function test_slippageEthOut() public {
        TesselRouter.Hop[] memory hops = _bToEth();
        (uint256 q,) = router.quoteExactIn(hops, 5 ether);
        vm.prank(bob);
        vm.expectRevert(TesselRouter.Slippage.selector);
        eth.swapExactInToETH(hops, 5 ether, q + 1, bob, block.timestamp);
        assertEq(tB.balanceOf(bob), 100 ether);
        _empty();
    }

    function test_recipientRefusingEthReverts() public {
        address noEth = address(new NoEth());
        TesselRouter.Hop[] memory hops = _bToEth();
        vm.prank(bob);
        vm.expectRevert(TesselEthRouter.EthTransferFailed.selector);
        eth.swapExactInToETH(hops, 5 ether, 0, noEth, block.timestamp);
        assertEq(tB.balanceOf(bob), 100 ether);
        _empty();
    }

    function test_reentrancyFromRecipientReverts() public {
        Reenterer r = new Reenterer(eth);
        r.setHops(_ethToB());
        TesselRouter.Hop[] memory hops = _bToEth();
        vm.prank(bob);
        vm.expectRevert(TesselEthRouter.EthTransferFailed.selector); // the nested call hits the guard, so the send fails
        eth.swapExactInToETH(hops, 5 ether, 0, address(r), block.timestamp);
        assertEq(tB.balanceOf(bob), 100 ether);
        _empty();
    }

    function test_cannotSpendOthersAllowance() public {
        // bob approved the wrapper; eve has no B. The wrapper only pulls from the caller.
        TesselRouter.Hop[] memory hops = _bToEth();
        vm.prank(eve);
        vm.expectRevert();
        eth.swapExactInToETH(hops, 5 ether, 0, eve, block.timestamp);
        assertEq(tB.balanceOf(bob), 100 ether);
    }

    function test_feeOnTransferRejected() public {
        FeeOnTransferERC20 f = new FeeOnTransferERC20();
        TesselRangePool rangeFW = TesselRangePool(hub.createRangePool(address(f), address(weth), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1));
        f.mint(bob, 10 ether);
        vm.prank(bob);
        f.approve(address(eth), type(uint256).max);
        TesselRouter.Hop[] memory hops = new TesselRouter.Hop[](1);
        hops[0] = TesselRouter.Hop(address(rangeFW), address(rangeFW.token0()) == address(f));
        vm.prank(bob);
        vm.expectRevert(TesselEthRouter.TransferAmountMismatch.selector);
        eth.swapExactInToETH(hops, 1 ether, 0, bob, block.timestamp);
    }

    // ---- holding nothing ----

    function test_plainEthRefused() public {
        vm.prank(bob);
        (bool ok,) = address(eth).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(address(eth).balance, 0);
    }

    function testFuzz_roundTripLeavesNothing(uint96 ethIn) public {
        uint256 v = bound(uint256(ethIn), 1e9, 20 ether);
        vm.deal(bob, v);
        TesselRouter.Hop[] memory there = _ethToB();
        uint256 b0 = tB.balanceOf(bob);
        vm.prank(bob);
        uint256 got = eth.swapExactETHIn{value: v}(there, 0, bob, block.timestamp);
        assertEq(tB.balanceOf(bob) - b0, got);
        _empty();
        if (got == 0) return;
        uint256 e0 = bob.balance;
        TesselRouter.Hop[] memory back_ = _bToEth();
        vm.prank(bob);
        uint256 back = eth.swapExactInToETH(back_, got, 0, bob, block.timestamp);
        assertEq(bob.balance - e0, back);
        assertLt(back, v); // fees both ways: a round trip never gains
        _empty();
    }

    function carol() internal returns (address) {
        return makeAddr("carol");
    }
}
