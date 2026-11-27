// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

contract RangePoolTest is Base {
    uint160 internal constant Q96 = uint160(1 << 96);
    TesselRangePool internal pool;
    MockERC20 internal T0;
    MockERC20 internal T1;

    function setUp() public override {
        super.setUp();
        // range price 0.81 .. 1.21 (sqrt 0.9 .. 1.1), start at 1
        pool = TesselRangePool(
            hub.createRangePool(address(tA), address(tB), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1)
        );
        (T0, T1) = _sorted();
        _fund(alice, T0, 1_000 ether, address(pool));
        _fund(alice, T1, 1_000 ether, address(pool));
        _fund(bob, T0, 1_000 ether, address(pool));
        _fund(bob, T1, 1_000 ether, address(pool));
        vm.prank(alice);
        pool.mint(1_000 ether, type(uint256).max, type(uint256).max, alice, block.timestamp);
    }

    function _swap(address who, bool dir, uint256 amt) internal returns (uint256 out) {
        vm.prank(who);
        out = pool.swap(dir, amt, 0, who, block.timestamp);
    }

    function test_launchFeeDecays() public {
        assertEq(pool.currentFee(), 50_000);
        vm.warp(block.timestamp + 1_800);
        assertEq(pool.currentFee(), 50_000 - (47_000 * 1_800) / 3_600);
        vm.warp(block.timestamp + 10_000);
        assertEq(pool.currentFee(), 3_000);
    }

    function testFuzz_feeNeverIncreases(uint32 a, uint32 b) public {
        a = uint32(bound(a, 0, 10_000));
        b = uint32(bound(b, a, 20_000));
        uint256 t0 = block.timestamp;
        vm.warp(t0 + a);
        uint256 fa = pool.currentFee();
        vm.warp(t0 + b);
        assertLe(pool.currentFee(), fa);
    }

    function _k() internal view returns (uint256 vx, uint256 vy) {
        uint256 L = pool.totalSupply();
        vx = pool.reserve0() + Math.mulDiv(L, 1 << 96, pool.sqrtHighX96());
        vy = pool.reserve1() + Math.mulDiv(L, pool.sqrtLowX96(), 1 << 96);
    }

    function testFuzz_curveNeverDecreases(uint256 amt, bool dir) public {
        amt = bound(amt, 1e6, 20 ether);
        (uint256 x0, uint256 y0) = _k();
        _swap(bob, dir, amt);
        (uint256 x1, uint256 y1) = _k();
        // product of virtual reserves never falls (compare in 512 bits through mulDiv)
        assertGe(Math.mulDiv(x1, y1, 1e18), Math.mulDiv(x0, y0, 1e18));
        assertGe(pool.sqrtPriceX96(), pool.sqrtLowX96());
        assertLe(pool.sqrtPriceX96(), pool.sqrtHighX96());
    }

    function testFuzz_quoteMatchesSwap(uint256 amt, bool dir) public {
        amt = bound(amt, 1e6, 30 ether);
        (uint256 q,,) = pool.quote(dir, amt);
        assertEq(_swap(bob, dir, amt), q);
    }

    function testFuzz_roundTripLoses(uint256 amt) public {
        amt = bound(amt, 1e6, 30 ether);
        uint256 a0 = T0.balanceOf(bob);
        uint256 a1 = T1.balanceOf(bob);
        uint256 o = _swap(bob, true, amt);
        _swap(bob, false, o);
        assertLe(T0.balanceOf(bob), a0);
        assertLe(T1.balanceOf(bob), a1);
    }

    function testFuzz_mintBurnNoProfit(uint256 L) public {
        L = bound(L, 1e9, 500 ether);
        uint256 a0 = T0.balanceOf(bob);
        uint256 a1 = T1.balanceOf(bob);
        vm.startPrank(bob);
        pool.mint(L, type(uint256).max, type(uint256).max, bob, block.timestamp);
        pool.burn(L, 0, 0, bob, block.timestamp);
        vm.stopPrank();
        assertLe(T0.balanceOf(bob), a0);
        assertLe(T1.balanceOf(bob), a1);
    }

    function test_tooFarOutOfRangeReverts() public {
        vm.prank(bob);
        vm.expectRevert(TesselRangePool.InsufficientLiquidity.selector);
        pool.swap(true, 900 ether, 0, bob, block.timestamp);
    }

    function test_lpFeesAccrueAndCollect() public {
        _swap(bob, true, 10 ether);
        (uint256 f0,) = pool.pendingFees(alice);
        assertGt(f0, 0);
        vm.prank(alice);
        (uint256 c0,) = pool.collect(alice);
        assertEq(c0, f0);
    }

    /// @dev Buying shares after a swap must not carry the fees earned before.
    function test_feeNotStealableByTransfer() public {
        _swap(bob, true, 10 ether);
        (uint256 before,) = pool.pendingFees(alice);
        vm.prank(alice);
        pool.transfer(eve, 500 ether);
        (uint256 eveFees,) = pool.pendingFees(eve);
        assertEq(eveFees, 0);
        (uint256 after_,) = pool.pendingFees(alice);
        assertEq(after_, before);
    }

    function test_feesSplitBetweenLps() public {
        vm.prank(bob);
        pool.mint(1_000 ether, type(uint256).max, type(uint256).max, bob, block.timestamp);
        _swap(eve == address(0) ? bob : bob, true, 10 ether);
        (uint256 fa,) = pool.pendingFees(alice);
        (uint256 fb,) = pool.pendingFees(bob);
        assertApproxEqAbs(fa, fb, 2);
    }

    function test_protocolFeeOnlyRecipient() public {
        _swap(bob, true, 10 ether);
        vm.prank(eve);
        vm.expectRevert(TesselRangePool.OnlyFeeRecipient.selector);
        pool.collectProtocolFees();
        vm.prank(treasury);
        (uint256 p0,) = pool.collectProtocolFees();
        assertGt(p0, 0);
    }

    function test_solvencyAfterActivity() public {
        for (uint256 i; i < 8; ++i) {
            uint256 o = _swap(bob, true, 5 ether);
            _swap(bob, false, o / 2);
        }
        assertGe(T0.balanceOf(address(pool)), pool.reserve0() + pool.lpFees0() + pool.protocolFees0());
        assertGe(T1.balanceOf(address(pool)), pool.reserve1() + pool.lpFees1() + pool.protocolFees1());
        // everyone exits: pool keeps nothing it owes
        vm.startPrank(alice);
        pool.collect(alice);
        pool.burn(pool.balanceOf(alice), 0, 0, alice, block.timestamp);
        vm.stopPrank();
        assertEq(pool.reserve0(), 0);
        assertEq(pool.reserve1(), 0);
    }

    function test_deadlineAndSlippage() public {
        vm.prank(bob);
        vm.expectRevert(TesselRangePool.Expired.selector);
        pool.swap(true, 1 ether, 0, bob, block.timestamp - 1);
        vm.prank(bob);
        vm.expectRevert(TesselRangePool.Slippage.selector);
        pool.swap(true, 1 ether, 1 ether, bob, block.timestamp);
    }
}
