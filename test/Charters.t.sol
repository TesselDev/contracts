// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselCharters, CharterVault} from "../src/TesselCharters.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev Shared helpers for charter tests and the charter invariant handler.
abstract contract CharterBase is Base {
    TesselCharters internal charters;
    TesselBinPool internal pool;
    MockERC20 internal X;
    MockERC20 internal Y;
    address internal agent = makeAddr("agent");
    uint8 internal constant RB = 1;
    uint8 internal constant CO = 2;
    uint8 internal constant CL = 4;
    uint8 internal constant MG = 8;

    function setUp() public virtual override {
        super.setUp();
        charters = new TesselCharters(hub);
        pool = TesselBinPool(hub.createBinPool(address(tA), address(tB), STEP, MID));
        X = MockERC20(address(pool.tokenX()));
        Y = MockERC20(address(pool.tokenY()));
        _seedBinPool(pool, bob, 100 ether); // background liquidity, MID-5 .. MID+5
        _fund(alice, X, 1_000 ether, address(pool));
        _fund(alice, Y, 1_000 ether, address(pool));
    }

    function _terms(uint8 actions, uint128 cap) internal view returns (TesselCharters.Terms memory) {
        return TesselCharters.Terms({
            agent: agent,
            actions: actions,
            expiry: uint64(block.timestamp + 30 days),
            minId: MID - 20,
            maxId: MID + 20,
            capX: cap,
            capY: cap
        });
    }

    /// @dev Alice opens a bin charter and puts 5 bins (MID-2 .. MID+2, 10 tokens each side) into its vault.
    function _openBin(TesselCharters.Terms memory t) internal returns (uint256 id, address vault) {
        vm.prank(alice);
        (id, vault) = charters.open(address(pool), t);
        uint24[] memory ids = new uint24[](5);
        uint256[] memory ax = new uint256[](5);
        uint256[] memory ay = new uint256[](5);
        uint256[] memory mins = new uint256[](5);
        for (uint256 i; i < 5; ++i) {
            ids[i] = MID - 2 + uint24(i);
            if (ids[i] > MID) ax[i] = 10 ether;
            else if (ids[i] < MID) ay[i] = 10 ether;
            else (ax[i], ay[i]) = (5 ether, 5 ether);
        }
        uint24 active = pool.activeId();
        vm.prank(alice);
        pool.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, active, 0, vault, block.timestamp));
    }

    /// @dev Every bin in [lo, hi] where the vault holds shares.
    function _held(address vault, uint24 lo, uint24 hi) internal view returns (uint24[] memory ids, uint256[] memory s) {
        uint256 n;
        for (uint24 i = lo; i <= hi; ++i) if (pool.balanceOf(i, vault) != 0) ++n;
        ids = new uint24[](n);
        s = new uint256[](n);
        n = 0;
        for (uint24 i = lo; i <= hi; ++i) {
            uint256 b = pool.balanceOf(i, vault);
            if (b != 0) (ids[n], s[n++]) = (i, b);
        }
    }

    /// @dev Reference strategy: pull everything, put X in the 2 bins above the active bin, Y in the 2 below.
    function _plan(uint256 id, address vault, uint24 center)
        internal
        view
        returns (TesselCharters.Rebalance memory r)
    {
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 40, MID + 40);
        uint256 rx;
        uint256 ry;
        for (uint256 i; i < ids.length; ++i) {
            (uint128 bx, uint128 by) = pool.getBin(ids[i]);
            uint256 sup = pool.totalShares(ids[i]);
            rx += s[i] * bx / sup;
            ry += s[i] * by / sup;
        }
        uint256 n = (rx > 0 ? 2 : 0) + (ry > 0 ? 2 : 0);
        r.id = id;
        r.removeIds = ids;
        r.removeShares = s;
        r.addIds = new uint24[](n);
        r.distX = new uint256[](n);
        r.distY = new uint256[](n);
        uint256 k;
        if (rx > 0) {
            (r.addIds[k], r.distX[k++]) = (center + 1, 0.5e18);
            (r.addIds[k], r.distX[k++]) = (center + 2, 0.5e18);
        }
        if (ry > 0) {
            (r.addIds[k], r.distY[k++]) = (center - 1, 0.5e18);
            (r.addIds[k], r.distY[k++]) = (center - 2, 0.5e18);
        }
        r.expectedActiveId = pool.activeId();
        r.idSlippage = 0;
        r.deadline = block.timestamp;
    }

    function _pushPriceDown() internal {
        _fund(carolSwapper(), X, 1_000 ether, address(pool));
        vm.prank(carolSwapper());
        pool.swap(true, 400 ether, 0, carolSwapper(), block.timestamp);
    }

    function carolSwapper() internal pure returns (address) {
        return address(0xCA401);
    }

    function _assertNothingStuck(address vault) internal view {
        assertEq(X.balanceOf(vault), 0, "vault X");
        assertEq(Y.balanceOf(vault), 0, "vault Y");
        assertEq(X.balanceOf(address(charters)), 0, "charters X");
        assertEq(Y.balanceOf(address(charters)), 0, "charters Y");
        assertEq(X.balanceOf(agent), 0, "agent X");
        assertEq(Y.balanceOf(agent), 0, "agent Y");
    }
}

contract ChartersTest is CharterBase {
    // ───────── happy paths ─────────

    function test_agentRebalanceAfterPriceMove() public {
        (uint256 id, address vault) = _openBin(_terms(RB | CL, 1_000 ether));
        _pushPriceDown();
        uint24 a = pool.activeId();
        assertLt(a, MID - 2, "price left the position");

        TesselCharters.Rebalance memory r = _plan(id, vault, a);
        uint256 aliceX = X.balanceOf(alice);
        uint256 aliceY = Y.balanceOf(alice);
        vm.prank(agent);
        (uint256 addX, uint256 addY) = charters.rebalance(r);

        assertGt(addX + addY, 0);
        assertGt(pool.balanceOf(a + 1, vault), 0, "re-placed above the active bin");
        _assertNothingStuck(vault);
        // whatever the pool did not take went to alice, never to the agent
        assertGe(X.balanceOf(alice), aliceX);
        assertGe(Y.balanceOf(alice), aliceY);
    }

    function test_rebalanceConservesTokens() public {
        (uint256 id, address vault) = _openBin(_terms(RB, 1_000 ether));
        _pushPriceDown();
        TesselCharters.Rebalance memory r = _plan(id, vault, pool.activeId());
        uint256 aliceX = X.balanceOf(alice);
        uint256 aliceY = Y.balanceOf(alice);
        vm.recordLogs();
        vm.prank(agent);
        charters.rebalance(r);
        (uint256 rx, uint256 ry, uint256 ax, uint256 ay, uint256 bx, uint256 by) = _lastRebalanced();
        assertEq(rx, ax + bx, "X removed = added + returned");
        assertEq(ry, ay + by, "Y removed = added + returned");
        assertEq(X.balanceOf(alice) - aliceX, bx);
        assertEq(Y.balanceOf(alice) - aliceY, by);
    }

    function test_agentClosesBinsToOwner() public {
        (uint256 id, address vault) = _openBin(_terms(CL, 1_000 ether));
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 5, MID + 5);
        uint256 aliceX = X.balanceOf(alice);
        uint256 aliceY = Y.balanceOf(alice);
        vm.prank(agent);
        (uint256 ax, uint256 ay) = charters.closeBins(id, ids, s, 0, 0, block.timestamp);
        assertEq(X.balanceOf(alice) - aliceX, ax);
        assertEq(Y.balanceOf(alice) - aliceY, ay);
        assertApproxEqAbs(ax, 25 ether, 2);
        assertApproxEqAbs(ay, 25 ether, 2);
        _assertNothingStuck(vault);
    }

    function test_ownerActsWithoutLimits() public {
        TesselCharters.Terms memory t = _terms(0, 0);
        t.agent = address(0);
        (uint256 id, address vault) = _openBin(t);
        vm.warp(block.timestamp + 365 days);
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 5, MID + 5);
        vm.prank(alice);
        charters.closeBins(id, ids, s, 0, 0, block.timestamp);
        (ids,) = _held(vault, MID - 5, MID + 5);
        assertEq(ids.length, 0);
    }

    function test_ownerRebalanceIgnoresBand() public {
        TesselCharters.Terms memory t = _terms(RB, 1_000 ether);
        t.minId = MID;
        t.maxId = MID;
        (uint256 id, address vault) = _openBin(t);
        TesselCharters.Rebalance memory r = _plan(id, vault, MID); // MID±1, MID±2 are all outside the band
        vm.prank(alice);
        charters.rebalance(r);
        _assertNothingStuck(vault);
    }

    // ───────── malicious agent ─────────

    function test_agentCannotPlaceOutsideBand() public {
        TesselCharters.Terms memory t = _terms(RB, 1_000 ether);
        t.minId = MID - 3;
        t.maxId = MID + 3;
        (uint256 id, address vault) = _openBin(t);
        TesselCharters.Rebalance memory r = _plan(id, vault, MID + 3); // X lands in MID+4, MID+5
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(TesselCharters.OutOfBand.selector, MID + 4));
        charters.rebalance(r);
    }

    function test_agentCapPerDay() public {
        (uint256 id, address vault) = _openBin(_terms(RB | CL, 10 ether));
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 5, MID + 5);
        // all 5 bins = 25 X + 25 Y, over the 10/day cap
        vm.prank(agent);
        vm.expectRevert(TesselCharters.CapExceeded.selector);
        charters.closeBins(id, ids, s, 0, 0, block.timestamp);

        // one bin (10 Y) fits; the next one does not, today
        uint24[] memory one = new uint24[](1);
        uint256[] memory sh = new uint256[](1);
        (one[0], sh[0]) = (ids[0], s[0]);
        vm.prank(agent);
        charters.closeBins(id, one, sh, 0, 0, block.timestamp);
        (one[0], sh[0]) = (ids[1], s[1]);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.CapExceeded.selector);
        charters.closeBins(id, one, sh, 0, 0, block.timestamp);

        (uint256 leftX, uint256 leftY) = charters.remainingToday(id);
        assertEq(leftX, 10 ether);
        assertLt(leftY, 1e3);

        vm.warp(block.timestamp + 1 days);
        vm.prank(agent);
        charters.closeBins(id, one, sh, 0, 0, block.timestamp);
    }

    function test_agentExpired() public {
        (uint256 id, address vault) = _openBin(_terms(CL, 1_000 ether));
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 5, MID + 5);
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.CharterExpired.selector);
        charters.closeBins(id, ids, s, 0, 0, block.timestamp);
    }

    function test_revokeTakesEffectSameBlock() public {
        (uint256 id, address vault) = _openBin(_terms(CL, 1_000 ether));
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 5, MID + 5);
        vm.prank(alice);
        charters.revoke(id);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.NotAllowed.selector);
        charters.closeBins(id, ids, s, 0, 0, block.timestamp);
    }

    function test_agentActionNotInCharter() public {
        (uint256 id, address vault) = _openBin(_terms(CL, 1_000 ether));
        TesselCharters.Rebalance memory r = _plan(id, vault, MID);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.ActionNotAllowed.selector);
        charters.rebalance(r);
    }

    function test_strangerCannotTouchCharter() public {
        (uint256 id, address vault) = _openBin(_terms(RB | CL, 1_000 ether));
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 5, MID + 5);
        vm.startPrank(eve);
        vm.expectRevert(TesselCharters.NotAllowed.selector);
        charters.closeBins(id, ids, s, 0, 0, block.timestamp);
        vm.expectRevert(TesselCharters.NotOwner.selector);
        charters.revoke(id);
        TesselCharters.Terms memory t = _terms(RB | CL, type(uint128).max);
        t.agent = eve;
        vm.expectRevert(TesselCharters.NotOwner.selector);
        charters.setTerms(id, t);
        vm.expectRevert(TesselCharters.NotOwner.selector);
        charters.rescue(id, IERC20(address(X)));
        vm.stopPrank();
    }

    function test_agentCannotCallVaultDirectly() public {
        (, address vault) = _openBin(_terms(RB | CL, 1_000 ether));
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 5, MID + 5);
        vm.startPrank(agent);
        vm.expectRevert(CharterVault.OnlyCharters.selector);
        CharterVault(vault).binRemove(pool, ids, s, 0, 0, agent, block.timestamp);
        vm.expectRevert(CharterVault.OnlyCharters.selector);
        CharterVault(vault).push(IERC20(address(X)), agent);
        // the vault's shares cannot be moved by anyone but the vault
        vm.expectRevert();
        pool.transferShares(ids, s, agent);
        vm.stopPrank();
    }

    function test_agentOfOneCharterCannotUseAnother() public {
        (uint256 id1,) = _openBin(_terms(CL, 1_000 ether));
        TesselCharters.Terms memory t = _terms(CL, 1_000 ether);
        t.agent = bob;
        (uint256 id2, address vault2) = _openBin(t);
        assertTrue(id1 != id2);
        (uint24[] memory ids, uint256[] memory s) = _held(vault2, MID - 5, MID + 5);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.NotAllowed.selector);
        charters.closeBins(id2, ids, s, 0, 0, block.timestamp);
    }

    function test_agentCannotOverspendDistribution() public {
        (uint256 id, address vault) = _openBin(_terms(RB, 1_000 ether));
        _pushPriceDown();
        TesselCharters.Rebalance memory r = _plan(id, vault, pool.activeId());
        r.distX[0] = 0.9e18; // 0.9 + 0.5 > 1
        vm.prank(agent);
        vm.expectRevert(TesselCharters.BadDistribution.selector);
        charters.rebalance(r);
    }

    function test_rebalanceCannotPullFromOwnerApproval() public {
        // alice has a standing approval to the pool; the vault only spends what it removed
        (uint256 id, address vault) = _openBin(_terms(RB, 1_000 ether));
        _pushPriceDown();
        uint256 aliceX = X.balanceOf(alice);
        uint256 aliceY = Y.balanceOf(alice);
        TesselCharters.Rebalance memory r = _plan(id, vault, pool.activeId());
        vm.prank(agent);
        charters.rebalance(r);
        assertGe(X.balanceOf(alice), aliceX);
        assertGe(Y.balanceOf(alice), aliceY);
        assertEq(X.allowance(vault, address(pool)), 0);
        assertEq(Y.allowance(vault, address(pool)), 0);
    }

    function testFuzz_agentNeverReceives(uint256 seed, uint8 width) public {
        (uint256 id, address vault) = _openBin(_terms(RB | CL, type(uint128).max));
        if (seed % 2 == 0) _pushPriceDown();
        uint24 a = pool.activeId();
        uint24 w = uint24(bound(width, 0, 6));
        TesselCharters.Rebalance memory r = _plan(id, vault, seed % 3 == 0 ? a : a + w);
        if (r.addIds.length != 0 && r.addIds[0] <= a) return; // X must stay above the active bin
        vm.prank(agent);
        try charters.rebalance(r) {} catch {}
        _assertNothingStuck(vault);
        (uint24[] memory ids, uint256[] memory s) = _held(vault, MID - 40, MID + 40);
        if (ids.length != 0) {
            vm.prank(agent);
            charters.closeBins(id, ids, s, 0, 0, block.timestamp);
        }
        _assertNothingStuck(vault);
    }

    // ───────── terms ─────────

    function test_openRejectsUnknownPoolAndBadTerms() public {
        vm.startPrank(alice);
        vm.expectRevert(TesselCharters.UnknownPool.selector);
        charters.open(address(0xBEEF), _terms(CL, 1));
        vm.expectRevert(TesselCharters.BadTerms.selector);
        charters.open(address(pool), _terms(8, 1));
        vm.expectRevert(TesselCharters.BadTerms.selector);
        charters.open(address(pool), _terms(CO, 1)); // bin fees stay in bins
        TesselCharters.Terms memory t = _terms(RB, 1);
        (t.minId, t.maxId) = (MID + 1, MID);
        vm.expectRevert(TesselCharters.BadTerms.selector);
        charters.open(address(pool), t);
        vm.stopPrank();
    }

    function test_chartersOfAndRescue() public {
        (uint256 id, address vault) = _openBin(_terms(CL, 1));
        uint256[] memory mine = charters.chartersOf(alice);
        assertEq(mine.length, 1);
        assertEq(mine[0], id);
        X.mint(vault, 3 ether);
        uint256 before = X.balanceOf(alice);
        vm.prank(alice);
        charters.rescue(id, IERC20(address(X)));
        assertEq(X.balanceOf(alice) - before, 3 ether);
        assertEq(charters.getCharter(id).owner, alice);
    }

    // ───────── helpers ─────────

    function _lastRebalanced() internal returns (uint256, uint256, uint256, uint256, uint256, uint256) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == TesselCharters.Rebalanced.selector) {
                return abi.decode(logs[i - 1].data, (uint256, uint256, uint256, uint256, uint256, uint256));
            }
        }
        revert("no Rebalanced");
    }
}

contract RangeChartersTest is CharterBase {
    TesselRangePool internal range;
    MockERC20 internal T0;
    MockERC20 internal T1;
    uint160 internal constant Q96 = 1 << 96;

    function setUp() public override {
        super.setUp();
        range = TesselRangePool(hub.createRangePool(address(tA), address(tB), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1));
        (T0, T1) = _sorted();
        _fund(alice, T0, 1_000 ether, address(range));
        _fund(alice, T1, 1_000 ether, address(range));
        _fund(bob, T0, 1_000 ether, address(range));
        _fund(bob, T1, 1_000 ether, address(range));
        vm.prank(bob);
        range.mint(500 ether, type(uint256).max, type(uint256).max, bob, block.timestamp);
    }

    function _openRange(uint8 actions, uint128 cap) internal returns (uint256 id, address vault) {
        TesselCharters.Terms memory t = _terms(actions, cap);
        (t.minId, t.maxId) = (0, 0);
        vm.prank(alice);
        (id, vault) = charters.open(address(range), t);
        vm.prank(alice);
        range.mint(500 ether, type(uint256).max, type(uint256).max, vault, block.timestamp);
    }

    function test_agentCollectsFeesToOwner() public {
        (uint256 id, address vault) = _openRange(CO, 0);
        vm.prank(bob);
        range.swap(true, 20 ether, 0, bob, block.timestamp);
        (uint256 p0,) = range.pendingFees(vault);
        assertGt(p0, 0);
        uint256 before = T0.balanceOf(alice);
        vm.prank(agent);
        (uint256 f0,) = charters.collect(id);
        assertEq(f0, p0);
        assertEq(T0.balanceOf(alice) - before, p0);
        assertEq(T0.balanceOf(agent), 0);
    }

    function test_agentClosesRangeUnderCap() public {
        (uint256 id, address vault) = _openRange(CL, 30 ether);
        uint256 L = range.balanceOf(vault);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.CapExceeded.selector);
        charters.closeRange(id, L, 0, 0, block.timestamp);
        vm.prank(agent);
        charters.closeRange(id, L / 10, 0, 0, block.timestamp);
        assertEq(range.balanceOf(vault), L - L / 10);
        assertEq(T0.balanceOf(agent) + T1.balanceOf(agent), 0);
    }

    function test_rangeRejectsRebalanceTerms() public {
        TesselCharters.Terms memory t = _terms(RB, 1);
        vm.prank(alice);
        vm.expectRevert(TesselCharters.BadTerms.selector);
        charters.open(address(range), t);
    }

    function test_feesStaySeparatePerCharter() public {
        (uint256 id1, address v1) = _openRange(CO, 0);
        vm.prank(bob);
        range.swap(true, 20 ether, 0, bob, block.timestamp);
        (uint256 id2, address v2) = _openRange(CO, 0); // joins after the swap
        (uint256 p2,) = range.pendingFees(v2);
        assertEq(p2, 0);
        vm.prank(agent);
        (uint256 f2,) = charters.collect(id2);
        assertEq(f2, 0);
        vm.prank(agent);
        (uint256 f1,) = charters.collect(id1);
        assertGt(f1, 0);
        assertTrue(v1 != v2);
    }

    // ───────────── migrate ─────────────

    /// @dev Another range around the same tokens, wider: 0.8 .. 1.25.
    function _target(uint160 start) internal returns (TesselRangePool) {
        return TesselRangePool(hub.createRangePool(address(tA), address(tB), (Q96 / 10) * 8, (Q96 / 4) * 5, start, 1));
    }

    /// @dev Largest liquidity `to` can mint from what burning the vault's LP in `from` returns (as the agent does off chain).
    function _fit(TesselRangePool from, TesselRangePool to, address vault) internal view returns (uint256) {
        (uint256 a0, uint256 a1) = from.amountsForLiquidity(from.balanceOf(vault));
        a0 = a0 == 0 ? 0 : a0 - 1; // burn rounds down, the view rounds up
        a1 = a1 == 0 ? 0 : a1 - 1;
        (uint256 u0, uint256 u1) = to.amountsForLiquidity(1e18);
        uint256 l0 = u0 == 0 ? type(uint256).max : (a0 * 1e18) / u0;
        uint256 l1 = u1 == 0 ? type(uint256).max : (a1 * 1e18) / u1;
        uint256 L = l0 < l1 ? l0 : l1;
        return L > 1e9 ? L - 1e9 : 0; // margin for rounding up inside mint
    }

    function test_agentMigratesToNewRange() public {
        (uint256 id, address vault) = _openRange(MG | CO, 1_000 ether);
        vm.prank(bob);
        range.swap(true, 20 ether, 0, bob, block.timestamp); // fees owed to the vault
        TesselRangePool next = _target(range.sqrtPriceX96());
        uint256 L = _fit(range, next, vault);
        uint256 a0 = T0.balanceOf(alice);
        uint256 a1 = T1.balanceOf(alice);
        (uint256 v0, uint256 v1) = range.amountsForLiquidity(range.balanceOf(vault));
        (uint256 p0, uint256 p1) = range.pendingFees(vault);

        vm.prank(agent);
        (uint256 burned, uint256 minted) = charters.migrate(id, address(next), L, 0, 0, block.timestamp);

        assertEq(burned, 500 ether);
        assertEq(minted, L);
        assertEq(range.balanceOf(vault), 0);
        assertEq(next.balanceOf(vault), L);
        assertEq(charters.getCharter(id).pool, address(next));
        assertEq(T0.balanceOf(agent) + T1.balanceOf(agent) + next.balanceOf(agent), 0);
        assertEq(T0.balanceOf(vault) + T1.balanceOf(vault), 0);
        // Nothing lost: the owner's gain plus what the new LP holds is the old position plus its fees (rounding aside).
        (uint256 n0, uint256 n1) = next.amountsForLiquidity(L);
        assertApproxEqAbs(T0.balanceOf(alice) - a0 + n0, v0 + p0, 4);
        assertApproxEqAbs(T1.balanceOf(alice) - a1 + n1, v1 + p1, 4);

        // The charter now manages the new pool.
        _fund(bob, T1, 10 ether, address(next));
        vm.prank(bob);
        next.swap(false, 5 ether, 0, bob, block.timestamp);
        vm.prank(agent);
        (, uint256 f1) = charters.collect(id);
        assertGt(f1, 0);
    }

    function test_agentMigrateNeedsCloseNearPrice() public {
        (uint256 id, address vault) = _openRange(MG, 1_000 ether);
        TesselRangePool far = _target((Q96 / 100) * 102); // 2% off in sqrt price, about 4% in price
        uint256 L = _fit(range, far, vault);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.PriceGap.selector);
        charters.migrate(id, address(far), L, 0, 0, block.timestamp);
        // The owner decides for themself.
        vm.prank(alice);
        charters.migrate(id, address(far), L, 0, 0, block.timestamp);
        assertEq(far.balanceOf(vault), L);
    }

    function test_migrateRejectsBadTargets() public {
        (uint256 id, address vault) = _openRange(MG, 1_000 ether);
        uint256 L = range.balanceOf(vault);
        vm.startPrank(agent);
        vm.expectRevert(TesselCharters.BadTarget.selector);
        charters.migrate(id, address(range), L, 0, 0, block.timestamp); // same pool
        vm.expectRevert(TesselCharters.BadTarget.selector);
        charters.migrate(id, address(pool), L, 0, 0, block.timestamp); // a bin pool
        vm.expectRevert(TesselCharters.BadTarget.selector);
        charters.migrate(id, makeAddr("notAPool"), L, 0, 0, block.timestamp);
        vm.stopPrank();

        MockERC20 other = new MockERC20("Other", "OTH", 18);
        address stranger = hub.createRangePool(address(other), address(tB), (Q96 / 10) * 8, (Q96 / 4) * 5, Q96, 1);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.BadTarget.selector);
        charters.migrate(id, stranger, L, 0, 0, block.timestamp); // other tokens

        TesselRangePool next = _target(range.sqrtPriceX96());
        vm.prank(agent);
        vm.expectRevert(TesselCharters.BadTarget.selector);
        charters.migrate(id, address(next), 0, 0, 0, block.timestamp); // an agent may not close through migrate
    }

    function test_migrateLimits() public {
        TesselRangePool next = _target(range.sqrtPriceX96());
        (uint256 id, address vault) = _openRange(CO | CL, 1_000 ether);
        uint256 L = _fit(range, next, vault);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.ActionNotAllowed.selector);
        charters.migrate(id, address(next), L, 0, 0, block.timestamp);

        (uint256 id2, address vault2) = _openRange(MG, 10 ether); // the position holds far more than 10 of each token
        L = _fit(range, next, vault2);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.CapExceeded.selector);
        charters.migrate(id2, address(next), L, 0, 0, block.timestamp);

        vm.prank(alice);
        charters.revoke(id2);
        vm.prank(agent);
        vm.expectRevert(TesselCharters.NotAllowed.selector);
        charters.migrate(id2, address(next), L, 0, 0, block.timestamp);

        vm.prank(eve);
        vm.expectRevert(TesselCharters.NotAllowed.selector);
        charters.migrate(id, address(next), L, 0, 0, block.timestamp);
    }

    function test_migrateTooMuchLiquidityReverts() public {
        (uint256 id, address vault) = _openRange(MG, 1_000 ether);
        TesselRangePool next = _target(range.sqrtPriceX96());
        uint256 L = _fit(range, next, vault);
        uint256 a0 = T0.balanceOf(alice);
        vm.prank(agent);
        vm.expectRevert(TesselRangePool.Slippage.selector); // the vault cannot pay for more than it burned
        charters.migrate(id, address(next), L * 2, 0, 0, block.timestamp);
        assertEq(T0.balanceOf(alice), a0); // and the owner's wallet is never pulled from
        assertEq(range.balanceOf(vault), 500 ether);
    }

    function test_binChartersRejectMigrateTerms() public {
        TesselCharters.Terms memory t = _terms(MG, 1);
        vm.prank(alice);
        vm.expectRevert(TesselCharters.BadTerms.selector);
        charters.open(address(pool), t);
    }

    function testFuzz_migrateNeverPaysAgent(uint256 frac, uint256 swapIn) public {
        (uint256 id, address vault) = _openRange(MG, type(uint128).max);
        swapIn = bound(swapIn, 0, 50 ether);
        if (swapIn > 0) {
            vm.prank(bob);
            range.swap(true, swapIn, 0, bob, block.timestamp);
        }
        TesselRangePool next = _target(range.sqrtPriceX96());
        uint256 L = (_fit(range, next, vault) * bound(frac, 1, 100)) / 100;
        if (L == 0) return;
        vm.prank(agent);
        charters.migrate(id, address(next), L, 0, 0, block.timestamp);
        assertEq(T0.balanceOf(agent) + T1.balanceOf(agent) + next.balanceOf(agent) + range.balanceOf(agent), 0);
        assertEq(T0.balanceOf(vault) + T1.balanceOf(vault) + range.balanceOf(vault), 0);
        assertEq(next.balanceOf(vault), L);
    }
}
