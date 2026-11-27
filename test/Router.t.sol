// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {MockERC20} from "./utils/Mocks.sol";

contract RouterTest is Base {
    uint160 internal constant Q96 = uint160(1 << 96);
    TesselBinPool internal binAB;
    TesselRangePool internal rangeBC;

    function setUp() public override {
        super.setUp();
        binAB = TesselBinPool(hub.createBinPool(address(tA), address(tB), STEP, MID));
        _seedBinPool(binAB, alice, 100 ether);
        rangeBC = TesselRangePool(hub.createRangePool(address(tB), address(tC), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1));
        _fund(alice, tB, 1_000 ether, address(rangeBC));
        _fund(alice, tC, 1_000 ether, address(rangeBC));
        vm.prank(alice);
        rangeBC.mint(1_000 ether, type(uint256).max, type(uint256).max, alice, block.timestamp);
        _fund(bob, tA, 100 ether, address(router));
    }

    function _path() internal view returns (TesselRouter.Hop[] memory hops) {
        hops = new TesselRouter.Hop[](2);
        hops[0] = TesselRouter.Hop(address(binAB), address(binAB.tokenX()) == address(tA));
        hops[1] = TesselRouter.Hop(address(rangeBC), address(rangeBC.token0()) == address(tB));
    }

    function test_twoHopMatchesQuoteAndLeavesNothing() public {
        TesselRouter.Hop[] memory hops = _path();
        (uint256 q,) = router.quoteExactIn(hops, 5 ether);
        vm.prank(bob);
        uint256 out = router.swapExactIn(hops, 5 ether, q, bob, block.timestamp);
        assertEq(out, q);
        assertEq(tC.balanceOf(bob), out);
        assertEq(tA.balanceOf(address(router)), 0);
        assertEq(tB.balanceOf(address(router)), 0);
        assertEq(tC.balanceOf(address(router)), 0);
    }

    function test_slippage() public {
        TesselRouter.Hop[] memory hops = _path();
        (uint256 q,) = router.quoteExactIn(hops, 5 ether);
        vm.prank(bob);
        vm.expectRevert(TesselRouter.Slippage.selector);
        router.swapExactIn(hops, 5 ether, q + 1, bob, block.timestamp);
    }

    function test_unknownPoolRejected() public {
        TesselRouter.Hop[] memory hops = new TesselRouter.Hop[](1);
        hops[0] = TesselRouter.Hop(address(0xBAD), true);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TesselRouter.UnknownPool.selector, address(0xBAD)));
        router.swapExactIn(hops, 1 ether, 0, bob, block.timestamp);
    }

    function test_brokenPathRejected() public {
        TesselRouter.Hop[] memory hops = _path();
        hops[1].dir = !hops[1].dir; // second hop now expects C in
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TesselRouter.BrokenPath.selector, 1));
        router.swapExactIn(hops, 1 ether, 0, bob, block.timestamp);
    }

    function test_hubRejectsDuplicateAndDisabled() public {
        vm.expectRevert(TesselHub.PoolExists.selector);
        hub.createBinPool(address(tB), address(tA), STEP, MID);
        vm.expectRevert(TesselHub.PresetDisabled.selector);
        hub.createBinPool(address(tA), address(tC), 7, MID);
        vm.expectRevert();
        hub.setFeeRecipient(eve); // not owner
    }
}
