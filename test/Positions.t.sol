// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselPositions, PositionVault} from "../src/TesselPositions.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";

contract PositionsTest is Base {
    uint160 internal constant Q96 = uint160(1 << 96);
    TesselPositions internal positions;
    TesselBinPool internal bin;
    TesselRangePool internal range;
    MockERC20 internal X;
    MockERC20 internal Y;
    uint40 internal T0;

    function setUp() public override {
        super.setUp();
        positions = new TesselPositions(hub);
        bin = TesselBinPool(hub.createBinPool(address(tA), address(tB), STEP, MID));
        range = TesselRangePool(hub.createRangePool(address(tA), address(tB), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1));
        (X, Y) = _sorted();
        _seedBinPool(bin, bob, 100 ether);
        _fund(alice, X, 10_000 ether, address(bin));
        _fund(alice, Y, 10_000 ether, address(bin));
        vm.startPrank(alice);
        X.approve(address(range), type(uint256).max);
        Y.approve(address(range), type(uint256).max);
        range.approve(address(positions), type(uint256).max);
        vm.stopPrank();
        _fund(bob, X, 10_000 ether, address(range));
        _fund(bob, Y, 10_000 ether, address(range));
        T0 = uint40(block.timestamp);
    }

    // ───────────── helpers ─────────────

    function _openBin(uint40 start, uint40 end) internal returns (uint256 id, address vault) {
        vm.prank(alice);
        (id, vault) = positions.open(address(bin), start, end, alice);
        // 3 bins straight into the vault: Y below, both in the active bin, X above
        uint24[] memory ids = new uint24[](3);
        uint256[] memory ax = new uint256[](3);
        uint256[] memory ay = new uint256[](3);
        uint256[] memory mins = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (MID - 1, MID, MID + 1);
        (ay[0], ax[1], ay[1], ax[2]) = (10 ether, 5 ether, 5 ether, 10 ether);
        uint24 active = bin.activeId();
        vm.prank(alice);
        bin.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, active, 0, vault, block.timestamp));
    }

    function _lockRange(uint256 L, uint40 start, uint40 end) internal returns (uint256 id, address vault) {
        vm.startPrank(alice);
        range.mint(L, type(uint256).max, type(uint256).max, alice, block.timestamp);
        (id, vault) = positions.lockRange(address(range), L, start, end, alice);
        vm.stopPrank();
    }

    function _ids1(uint24 a) internal pure returns (uint24[] memory ids, uint256[] memory s) {
        ids = new uint24[](1);
        s = new uint256[](1);
        ids[0] = a;
    }

    // ───────────── open ─────────────

    function test_openRejectsUnknownPoolAndBadSchedule() public {
        vm.expectRevert(TesselPositions.UnknownPool.selector);
        positions.open(address(tA), 0, 0, alice);
        vm.expectRevert(TesselPositions.BadSchedule.selector);
        positions.open(address(bin), T0 + 10, T0 + 5, alice);
    }

    function test_lockRangeOnlyForRangePools() public {
        vm.prank(alice);
        vm.expectRevert(TesselPositions.WrongKind.selector);
        positions.lockRange(address(bin), 1, 0, 0, alice);
    }

    function test_openMintsNftWithVault() public {
        (uint256 id, address vault) = _openBin(T0 + 100, T0 + 100);
        assertEq(positions.ownerOf(id), alice);
        TesselPositions.Position memory p = positions.getPosition(id);
        assertEq(address(p.vault), vault);
        assertTrue(p.isBin);
        assertGt(bin.balanceOf(MID, vault), 0);
        assertEq(PositionVault(vault).positions(), address(positions));
    }

    // ───────────── lock and vesting ─────────────

    function test_plainLockReleasesNothingBeforeThenEverything() public {
        (uint256 id,) = _openBin(T0 + 30 days, T0 + 30 days);
        (uint24[] memory ids, uint256[] memory s) = _ids1(MID);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TesselPositions.NotVested.selector, MID));
        positions.releaseBins(id, ids, s, alice);

        vm.warp(T0 + 30 days);
        uint256 all = positions.held(id, MID);
        vm.prank(alice);
        positions.releaseBins(id, ids, s, alice);
        assertEq(bin.balanceOf(MID, alice), all);
        assertEq(positions.held(id, MID), 0);
    }

    function test_linearVestingRange() public {
        (uint256 id, address vault) = _lockRange(100 ether, T0, T0 + 100 days);
        vm.warp(T0 + 25 days);
        assertEq(positions.releasable(id, 0), 25 ether);
        vm.prank(alice);
        positions.releaseRange(id, 0, alice);
        assertEq(range.balanceOf(alice), 25 ether);
        assertEq(range.balanceOf(vault), 75 ether);
        assertEq(positions.releasable(id, 0), 0);

        vm.warp(T0 + 50 days);
        assertEq(positions.releasable(id, 0), 25 ether);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TesselPositions.NotVested.selector, uint24(0)));
        positions.releaseRange(id, 25 ether + 1, alice);

        vm.warp(T0 + 100 days);
        vm.prank(alice);
        (uint256 a0, uint256 a1) = positions.withdrawRange(id, 0, 0, 0, alice, block.timestamp);
        assertGt(a0 + a1, 0);
        assertEq(range.balanceOf(vault), 0);
    }

    function test_cliffThenLinear() public {
        (uint256 id,) = _lockRange(90 ether, T0 + 30 days, T0 + 120 days);
        vm.warp(T0 + 30 days - 1);
        assertEq(positions.releasable(id, 0), 0);
        vm.warp(T0 + 75 days);
        assertEq(positions.releasable(id, 0), 45 ether);
    }

    function test_vestedNeverExceedsTotalAtEnd() public {
        (uint256 id,) = _lockRange(7 ether + 3, T0, T0 + 3);
        uint256 got;
        for (uint256 t = 1; t <= 3; ++t) {
            vm.warp(T0 + t);
            uint256 r = positions.releasable(id, 0);
            if (r != 0) {
                vm.prank(alice);
                got += positions.releaseRange(id, 0, alice);
            }
        }
        assertEq(got, 7 ether + 3, "exactly the total by the end");
    }

    function testFuzz_releasedNeverAboveVested(uint256 L, uint40 dur, uint40[4] memory steps) public {
        L = bound(L, 1e6, 500 ether);
        dur = uint40(bound(dur, 1, 400 days));
        (uint256 id, address vault) = _lockRange(L, T0 + 1 days, T0 + 1 days + dur);
        uint256 got;
        uint256 t = T0;
        for (uint256 i; i < 4; ++i) {
            t += bound(steps[i], 0, 200 days);
            vm.warp(t);
            uint256 r = positions.releasable(id, 0);
            if (r != 0) {
                vm.prank(alice);
                got += positions.releaseRange(id, r, alice);
            }
            uint256 frac = positions.vestedFraction(id, t);
            assertLe(got, (L * frac) / 1e18, "released above vested");
            assertEq(got + range.balanceOf(vault), L, "nothing lost");
        }
    }

    function test_withdrawBinsAsTokens() public {
        (uint256 id,) = _openBin(0, 0);
        (uint24[] memory ids, uint256[] memory s) = _ids1(MID + 1);
        uint256 before = X.balanceOf(alice);
        vm.prank(alice);
        (uint256 ax,) = positions.withdrawBins(id, ids, s, 0, 0, alice, block.timestamp);
        assertApproxEqAbs(ax, 10 ether, 1);
        assertEq(X.balanceOf(alice) - before, ax);
    }

    // ───────────── malicious ─────────────

    function test_strangerCannotTouchPosition() public {
        (uint256 id,) = _openBin(0, 0);
        (uint24[] memory ids, uint256[] memory s) = _ids1(MID);
        vm.startPrank(eve);
        vm.expectRevert(TesselPositions.NotAuthorized.selector);
        positions.releaseBins(id, ids, s, eve);
        vm.expectRevert(TesselPositions.NotAuthorized.selector);
        positions.withdrawBins(id, ids, s, 0, 0, eve, block.timestamp);
        vm.expectRevert(TesselPositions.NotAuthorized.selector);
        positions.extend(id, 0, 1);
        vm.expectRevert(TesselPositions.NotAuthorized.selector);
        positions.rescue(id, IERC20(address(X)), eve);
        vm.stopPrank();
        PositionVault vault = positions.getPosition(id).vault;
        vm.prank(eve);
        vm.expectRevert(PositionVault.OnlyPositions.selector);
        vault.binTransfer(bin, ids, s, eve);
    }

    function test_scheduleCannotBeShortened() public {
        (uint256 id,) = _lockRange(10 ether, T0 + 10 days, T0 + 20 days);
        vm.startPrank(alice);
        vm.expectRevert(TesselPositions.BadSchedule.selector);
        positions.extend(id, T0 + 9 days, T0 + 20 days);
        vm.expectRevert(TesselPositions.BadSchedule.selector);
        positions.extend(id, T0 + 10 days, T0 + 19 days);
        vm.expectRevert(TesselPositions.BadSchedule.selector);
        positions.extend(id, T0 + 30 days, T0 + 25 days);
        positions.extend(id, T0 + 15 days, T0 + 40 days);
        vm.stopPrank();
        vm.warp(T0 + 20 days);
        assertEq(positions.releasable(id, 0), 2 ether);
    }

    function test_extendAfterPartialReleaseNeverUnderflows() public {
        (uint256 id,) = _lockRange(10 ether, T0, T0 + 10 days);
        vm.warp(T0 + 5 days);
        vm.prank(alice);
        positions.releaseRange(id, 0, alice); // 5 released
        vm.prank(alice);
        positions.extend(id, T0 + 5 days, T0 + 100 days); // vested falls to 0 of 10
        assertEq(positions.releasable(id, 0), 0);
        vm.warp(T0 + 100 days);
        assertEq(positions.releasable(id, 0), 5 ether);
    }

    function test_repeatedBinCannotDoubleRelease() public {
        (uint256 id,) = _openBin(T0, T0 + 10 days);
        vm.warp(T0 + 5 days);
        uint24[] memory ids = new uint24[](2);
        uint256[] memory s = new uint256[](2);
        (ids[0], ids[1]) = (MID, MID);
        vm.prank(alice);
        vm.expectRevert(TesselPositions.UnsortedBins.selector);
        positions.releaseBins(id, ids, s, alice);
    }

    function test_lpTokenCannotBeRescued() public {
        (uint256 id,) = _lockRange(10 ether, T0 + 10 days, T0 + 10 days);
        vm.prank(alice);
        vm.expectRevert(TesselPositions.LockedToken.selector);
        positions.rescue(id, IERC20(address(range)), alice);
    }

    function test_rescueStrayTokens() public {
        (uint256 id, address vault) = _lockRange(10 ether, T0 + 10 days, T0 + 10 days);
        tC.mint(vault, 3 ether);
        vm.prank(alice);
        positions.rescue(id, IERC20(address(tC)), alice);
        assertEq(tC.balanceOf(alice), 3 ether);
    }

    function test_nftTransferMovesPosition() public {
        (uint256 id,) = _lockRange(10 ether, T0, T0);
        vm.prank(alice);
        positions.transferFrom(alice, bob, id);
        vm.prank(alice);
        vm.expectRevert(TesselPositions.NotAuthorized.selector);
        positions.releaseRange(id, 0, alice);
        vm.prank(bob);
        positions.releaseRange(id, 0, bob);
        assertEq(range.balanceOf(bob), 10 ether);
    }

    function test_approvedOperatorMayAct() public {
        (uint256 id,) = _lockRange(10 ether, T0, T0);
        vm.prank(alice);
        positions.approve(eve, id);
        vm.prank(eve);
        positions.releaseRange(id, 0, alice);
        assertEq(range.balanceOf(alice), 10 ether);
    }

    function test_feesSeparatePerPositionAndNeverLocked() public {
        (uint256 a,) = _lockRange(100 ether, T0 + 365 days, T0 + 365 days);
        (uint256 b,) = _lockRange(300 ether, T0 + 365 days, T0 + 365 days);
        vm.warp(T0 + 2 hours); // past the launch fee
        vm.prank(bob);
        range.swap(true, 10 ether, 0, bob, block.timestamp);
        vm.prank(alice);
        (uint256 fa,) = positions.collect(a, alice);
        vm.prank(alice);
        (uint256 fb,) = positions.collect(b, alice);
        assertGt(fa, 0);
        assertApproxEqRel(fb, fa * 3, 1e12);
        // collecting again pays nothing
        vm.prank(alice);
        (uint256 again,) = positions.collect(a, alice);
        assertEq(again, 0);
    }

    function test_donationFollowsSchedule() public {
        (uint256 id, address vault) = _lockRange(10 ether, T0, T0 + 10 days);
        vm.prank(alice);
        range.mint(10 ether, type(uint256).max, type(uint256).max, vault, block.timestamp);
        vm.warp(T0 + 5 days);
        assertEq(positions.releasable(id, 0), 10 ether);
    }

    function test_tokenUriIsJson() public {
        (uint256 id,) = _lockRange(1 ether, T0, T0);
        string memory u = positions.tokenURI(id);
        assertEq(bytes(u).length > 40, true);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 99));
        positions.tokenURI(99);
    }
}
