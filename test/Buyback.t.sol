// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Base} from "./utils/Base.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselBuyback} from "../src/TesselBuyback.sol";
import {LocalWETH} from "../src/mocks/LocalTokens.sol";

contract BurnableMock is MockERC20 {
    constructor() MockERC20("Tessel", "TESSEL", 18) {}

    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }
}

contract BuybackTest is Base {
    uint160 internal constant Q96 = uint160(1 << 96);

    BurnableMock internal tessel;
    LocalWETH internal weth;
    TesselBuyback internal bb;
    TesselBinPool internal binAT; // A / TESSEL
    TesselBinPool internal binBA; // B / A
    TesselRangePool internal rangeCA; // C / A
    address internal keeper = makeAddr("keeper");

    function setUp() public override {
        super.setUp();
        tessel = new BurnableMock();
        weth = new LocalWETH(address(this), 0);
        bb = new TesselBuyback(owner, hub, router, IERC20(address(tessel)), treasury, address(weth), true, 2_000, 1 hours);

        binAT = TesselBinPool(hub.createBinPool(address(tA), address(tessel), STEP, MID));
        _seedBinPool(binAT, alice, 100 ether);
        binBA = TesselBinPool(hub.createBinPool(address(tB), address(tA), STEP, MID));
        _seedBinPool(binBA, alice, 100 ether);
        rangeCA = TesselRangePool(hub.createRangePool(address(tC), address(tA), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1));
        _fund(alice, tC, 1_000 ether, address(rangeCA));
        _fund(alice, tA, 1_000 ether, address(rangeCA));
        vm.prank(alice);
        rangeCA.mint(100 ether, type(uint256).max, type(uint256).max, alice, block.timestamp);

        vm.startPrank(owner);
        hub.setFeeRecipient(address(bb));
        bb.setKeeper(keeper, true);
        bb.setMaxIn(address(tA), 10 ether);
        bb.setMaxIn(address(tB), 10 ether);
        vm.stopPrank();

        _fund(bob, tA, 1_000 ether, address(router));
        _fund(bob, tB, 1_000 ether, address(router));
        _fund(bob, tC, 1_000 ether, address(router));
    }

    // ───────────── helpers ─────────────

    function _hop(address pool, address tokenIn) internal view returns (TesselRouter.Hop memory h) {
        h = TesselRouter.Hop(pool, true);
        (IERC20 tin,) = router.hopTokens(h);
        if (address(tin) != tokenIn) h.dir = false;
    }

    function _aToTessel() internal view returns (TesselRouter.Hop[] memory hops) {
        hops = new TesselRouter.Hop[](1);
        hops[0] = _hop(address(binAT), address(tA));
    }

    function _bToTessel() internal view returns (TesselRouter.Hop[] memory hops) {
        hops = new TesselRouter.Hop[](2);
        hops[0] = _hop(address(binBA), address(tB));
        hops[1] = _hop(address(binAT), address(tA));
    }

    function _give(MockERC20 t, uint256 amt) internal {
        t.mint(address(bb), amt);
    }

    function _swap(address pool, MockERC20 tin, uint256 amt) internal {
        TesselRouter.Hop[] memory hops = new TesselRouter.Hop[](1);
        hops[0] = _hop(pool, address(tin));
        vm.prank(bob);
        router.swapExactIn(hops, amt, 0, bob, block.timestamp);
    }

    function _quote(TesselRouter.Hop[] memory hops, uint256 amt) internal view returns (uint256 q) {
        (q,) = router.quoteExactIn(hops, amt);
    }

    // ───────────── harvest ─────────────

    function test_harvestCollectsFromRegisteredPoolsOnly() public {
        _swap(address(binBA), tB, 5 ether);
        _swap(address(rangeCA), tC, 5 ether);
        uint256 pb = binBA.protocolFeesX() + binBA.protocolFeesY();
        uint256 pr = rangeCA.protocolFees0() + rangeCA.protocolFees1();
        assertGt(pb, 0);
        assertGt(pr, 0);

        address[] memory pools = new address[](2);
        pools[0] = address(binBA);
        pools[1] = address(rangeCA);
        vm.prank(eve); // anyone
        bb.harvest(pools);
        assertEq(tB.balanceOf(address(bb)) + tA.balanceOf(address(bb)) + tC.balanceOf(address(bb)), pb + pr);
        assertEq(binBA.protocolFeesX() + binBA.protocolFeesY(), 0);

        address[] memory bad = new address[](1);
        bad[0] = address(tA);
        vm.expectRevert(abi.encodeWithSelector(TesselBuyback.UnknownPool.selector, address(tA)));
        bb.harvest(bad);
    }

    function test_harvestNeedsToBeFeeRecipient() public {
        _swap(address(binBA), tB, 5 ether);
        vm.prank(owner);
        hub.setFeeRecipient(treasury);
        address[] memory pools = new address[](1);
        pools[0] = address(binBA);
        vm.expectRevert();
        bb.harvest(pools);
    }

    // ───────────── buy and burn ─────────────

    function test_buyBurnsEverythingAndLeavesNoAllowance() public {
        _give(tA, 10 ether);
        uint256 supply0 = tessel.totalSupply();
        uint256 share = (10 ether * 2_000) / 10_000;
        uint256 q = _quote(_aToTessel(), 10 ether - share);
        TesselRouter.Hop[] memory hops = _aToTessel();
        vm.prank(keeper);
        uint256 burned = bb.buyAndBurn(hops, 10 ether, q, block.timestamp);

        assertEq(burned, q);
        assertEq(tessel.totalSupply(), supply0 - q, "supply did not fall");
        assertEq(tessel.balanceOf(address(bb)), 0, "TESSEL left");
        assertEq(tA.balanceOf(treasury), share);
        assertEq(tA.balanceOf(address(bb)), 0);
        assertEq(tA.allowance(address(bb), address(router)), 0, "allowance left");
        assertEq(bb.totalBurned(), q);
        assertEq(bb.totalSpent(address(tA)), 10 ether);
        assertEq(bb.totalToTreasury(address(tA)), share);
        assertEq(tA.balanceOf(address(router)), 0);
    }

    function test_twoHopBuy() public {
        _give(tB, 5 ether);
        TesselRouter.Hop[] memory hops = _bToTessel();
        uint256 q = _quote(hops, 4 ether);
        vm.prank(keeper);
        bb.buyAndBurn(hops, 5 ether, q, block.timestamp);
        assertEq(bb.totalBurned(), q);
        assertEq(tB.balanceOf(treasury), 1 ether);
        assertEq(tA.balanceOf(address(bb)), 0);
        assertEq(tB.balanceOf(address(bb)), 0);
    }

    function test_buyRules() public {
        _give(tA, 100 ether);
        _give(tC, 100 ether);
        TesselRouter.Hop[] memory hops = _aToTessel();
        uint256 t = block.timestamp;

        vm.prank(eve);
        vm.expectRevert(TesselBuyback.NotKeeper.selector);
        bb.buyAndBurn(hops, 1 ether, 1, t);

        vm.startPrank(keeper);
        vm.expectRevert(TesselBuyback.NoMinOut.selector);
        bb.buyAndBurn(hops, 1 ether, 0, t);
        vm.expectRevert(TesselBuyback.OverCap.selector);
        bb.buyAndBurn(hops, 10 ether + 1, 1, t);
        vm.expectRevert(TesselBuyback.OverCap.selector);
        bb.buyAndBurn(hops, 0, 1, t);
        vm.expectRevert(TesselBuyback.NoHops.selector);
        bb.buyAndBurn(new TesselRouter.Hop[](0), 1 ether, 1, t);

        // C has no cap: it cannot be spent by a buy.
        TesselRouter.Hop[] memory c = new TesselRouter.Hop[](2);
        c[0] = _hop(address(rangeCA), address(tC));
        c[1] = _hop(address(binAT), address(tA));
        vm.expectRevert(TesselBuyback.OverCap.selector);
        bb.buyAndBurn(c, 1 ether, 1, t);

        // Path that does not end in TESSEL.
        TesselRouter.Hop[] memory notT = new TesselRouter.Hop[](1);
        notT[0] = _hop(address(binBA), address(tA));
        vm.expectRevert(TesselBuyback.PathMustEndWithToken.selector);
        bb.buyAndBurn(notT, 1 ether, 1, t);

        // Spending TESSEL itself goes through burnHeld.
        TesselRouter.Hop[] memory fromT = new TesselRouter.Hop[](2);
        fromT[0] = _hop(address(binAT), address(tessel));
        fromT[1] = _hop(address(binAT), address(tA));
        vm.expectRevert();
        bb.buyAndBurn(fromT, 1 ether, 1, t);

        // Unregistered pool.
        TesselRouter.Hop[] memory fake = new TesselRouter.Hop[](1);
        fake[0] = TesselRouter.Hop(address(tA), true);
        vm.expectRevert(abi.encodeWithSelector(TesselRouter.UnknownPool.selector, address(tA)));
        bb.buyAndBurn(fake, 1 ether, 1, t);
        vm.stopPrank();
    }

    function test_cannotSpendMoreThanHeld() public {
        _give(tA, 1 ether);
        TesselRouter.Hop[] memory hops = _aToTessel();
        vm.prank(keeper);
        vm.expectRevert(TesselBuyback.InsufficientBalance.selector);
        bb.buyAndBurn(hops, 2 ether, 1, block.timestamp);
    }

    function test_cooldown() public {
        _give(tA, 30 ether);
        TesselRouter.Hop[] memory hops = _aToTessel();
        vm.startPrank(keeper);
        bb.buyAndBurn(hops, 1 ether, 1, block.timestamp);
        vm.expectRevert(TesselBuyback.TooSoon.selector);
        bb.buyAndBurn(hops, 1 ether, 1, block.timestamp);
        vm.warp(block.timestamp + 1 hours - 1);
        vm.expectRevert(TesselBuyback.TooSoon.selector);
        bb.buyAndBurn(hops, 1 ether, 1, block.timestamp);
        vm.warp(block.timestamp + 1);
        bb.buyAndBurn(hops, 1 ether, 1, block.timestamp);
        vm.stopPrank();
    }

    function test_slippageRevertsWithoutChange() public {
        _give(tA, 10 ether);
        TesselRouter.Hop[] memory hops = _aToTessel();
        uint256 q = _quote(hops, 8 ether);
        vm.prank(keeper);
        vm.expectRevert(TesselRouter.Slippage.selector);
        bb.buyAndBurn(hops, 10 ether, q + 1, block.timestamp);
        assertEq(tA.balanceOf(address(bb)), 10 ether);
        assertEq(tA.balanceOf(treasury), 0);
        assertEq(bb.lastBuyAt(), 0);
    }

    /// A sandwich: someone pushes the price up before the buy. The keeper's minimum (from the earlier quote) stops it.
    function test_frontRunStoppedByMinimum() public {
        _give(tA, 10 ether);
        TesselRouter.Hop[] memory hops = _aToTessel();
        uint256 q = _quote(hops, 8 ether);
        _swap(address(binAT), tA, 250 ether); // crosses bins, so the price moves
        vm.prank(keeper);
        vm.expectRevert(TesselRouter.Slippage.selector);
        bb.buyAndBurn(hops, 10 ether, (q * 995) / 1000, block.timestamp);
    }

    // ───────────── held TESSEL, ETH, owner ─────────────

    function test_burnHeld() public {
        tessel.mint(address(bb), 10 ether);
        uint256 s0 = tessel.totalSupply();
        vm.prank(eve);
        uint256 burned = bb.burnHeld();
        assertEq(burned, 8 ether);
        assertEq(tessel.balanceOf(treasury), 2 ether);
        assertEq(tessel.totalSupply(), s0 - 8 ether);
        assertEq(tessel.balanceOf(address(bb)), 0);
        vm.expectRevert(TesselBuyback.NothingToDo.selector);
        bb.burnHeld();
    }

    function test_notBurnableSendsToDead() public {
        MockERC20 plain = new MockERC20("Plain", "P", 18);
        TesselBuyback b2 = new TesselBuyback(owner, hub, router, IERC20(address(plain)), treasury, address(0), false, 0, 0);
        plain.mint(address(b2), 3 ether);
        b2.burnHeld();
        assertEq(plain.balanceOf(b2.DEAD()), 3 ether);
        assertEq(b2.totalBurned(), 3 ether);
        vm.expectRevert(TesselBuyback.NoWeth.selector);
        b2.wrapEth();
    }

    function test_wrapEth() public {
        vm.deal(eve, 1 ether);
        vm.prank(eve);
        (bool ok,) = address(bb).call{value: 1 ether}("");
        assertTrue(ok);
        bb.wrapEth();
        assertEq(weth.balanceOf(address(bb)), 1 ether);
        assertEq(address(bb).balance, 0);
        vm.expectRevert(TesselBuyback.NothingToDo.selector);
        bb.wrapEth();
    }

    function test_ownerLimits() public {
        vm.startPrank(owner);
        vm.expectRevert(TesselBuyback.BpsTooHigh.selector);
        bb.setTreasuryBps(5_001);
        bb.setTreasuryBps(5_000);
        vm.expectRevert(TesselBuyback.IntervalTooLong.selector);
        bb.setMinInterval(7 days + 1);
        vm.expectRevert(TesselBuyback.ZeroAddress.selector);
        bb.setKeeper(address(0), true);
        vm.stopPrank();

        vm.startPrank(eve);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, eve));
        bb.setTreasuryBps(0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, eve));
        bb.setKeeper(eve, true);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, eve));
        bb.setMaxIn(address(tA), 1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, eve));
        bb.setMinInterval(0);
        vm.stopPrank();

        vm.expectRevert(TesselBuyback.BpsTooHigh.selector);
        new TesselBuyback(owner, hub, router, IERC20(address(tessel)), treasury, address(0), true, 5_001, 0);
        vm.expectRevert(TesselBuyback.ZeroAddress.selector);
        new TesselBuyback(owner, hub, router, IERC20(address(tessel)), address(0), address(0), true, 0, 0);
    }

    /// The owner, as a keeper, still cannot send tokens anywhere but the treasury, a swap back here, or the burn.
    function test_ownerCannotMoveFunds() public {
        _give(tA, 10 ether);
        vm.prank(owner);
        bb.setKeeper(owner, true);
        uint256 ownerA = tA.balanceOf(owner);
        TesselRouter.Hop[] memory hops = _aToTessel();
        vm.prank(owner);
        bb.buyAndBurn(hops, 10 ether, 1, block.timestamp);
        assertEq(tA.balanceOf(owner), ownerA);
        assertEq(tessel.balanceOf(owner), 0);
        assertEq(tessel.balanceOf(address(bb)), 0);
    }

    function testFuzz_splitConserves(uint256 amt, uint16 bps) public {
        amt = bound(amt, 1e6, 10 ether);
        bps = uint16(bound(bps, 0, 5_000));
        vm.prank(owner);
        bb.setTreasuryBps(bps);
        _give(tA, amt);
        TesselRouter.Hop[] memory hops = _aToTessel();
        uint256 share = (amt * bps) / 10_000;
        uint256 q = _quote(hops, amt - share);
        vm.assume(q > 0);
        uint256 s0 = tessel.totalSupply();
        uint256 poolA0 = tA.balanceOf(address(binAT));
        vm.prank(keeper);
        bb.buyAndBurn(hops, amt, q, block.timestamp);
        assertEq(tA.balanceOf(treasury), share);
        assertEq(tA.balanceOf(address(binAT)) - poolA0, amt - share, "pool got the rest");
        assertEq(s0 - tessel.totalSupply(), q);
        assertEq(tA.balanceOf(address(bb)), 0);
        assertLe(share * 2, amt);
    }
}
