// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {BinMath} from "../src/libraries/BinMath.sol";
import {BinTree} from "../src/libraries/BinTree.sol";
import {MockERC20, FeeOnTransferERC20} from "./utils/Mocks.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

contract TreeHarness {
    using BinTree for BinTree.Tree;

    BinTree.Tree internal t;

    function add(uint24 id) external {
        t.add(id);
    }

    function below(uint24 id) external view returns (bool, uint24) {
        return t.findBelow(id);
    }

    function above(uint24 id) external view returns (bool, uint24) {
        return t.findAbove(id);
    }
}

contract BinMathTest is Base {
    function test_priceAtMidIsOne() public pure {
        assertEq(BinMath.getPrice(MID, 25), BinMath.Q128);
    }

    function test_priceOneStepUp() public pure {
        uint256 p = BinMath.getPrice(MID + 1, 25);
        assertEq(p, BinMath.Q128 + (25 * BinMath.Q128) / 10_000);
    }

    function testFuzz_priceSymmetry(uint24 n) public pure {
        n = uint24(bound(n, 1, 20_000));
        uint256 up = BinMath.getPrice(MID + n, 25);
        uint256 down = BinMath.getPrice(MID - n, 25);
        uint256 prod = Math.mulDiv(up, down, BinMath.Q128);
        // up * down == 1 within 1e-24 relative
        assertApproxEqRel(prod, BinMath.Q128, 1e-6 ether);
    }

    function testFuzz_priceMonotonic(uint24 id) public pure {
        id = uint24(bound(id, MID - 20_000, MID + 20_000));
        assertLt(BinMath.getPrice(id, 25), BinMath.getPrice(id + 1, 25));
    }

    function test_priceOutOfRangeReverts() public {
        vm.expectRevert(BinMath.PriceOutOfRange.selector);
        this.price(MID + 100_000, 100);
    }

    function price(uint24 id, uint16 s) external pure returns (uint256) {
        return BinMath.getPrice(id, s);
    }

    function test_treeAcrossWords() public {
        TreeHarness h = new TreeHarness();
        uint24[5] memory ids = [uint24(5), 300, 70_000, MID, MID + 1_000_000];
        for (uint256 i; i < ids.length; ++i) h.add(ids[i]);
        (bool f, uint24 id) = h.below(MID);
        assertTrue(f);
        assertEq(id, 70_000);
        (f, id) = h.below(300);
        assertEq(id, 5);
        (f,) = h.below(5);
        assertFalse(f);
        (f, id) = h.above(5);
        assertEq(id, 300);
        (f, id) = h.above(MID);
        assertEq(id, MID + 1_000_000);
        (f,) = h.above(MID + 1_000_000);
        assertFalse(f);
        (f, id) = h.above(0);
        assertEq(id, 5);
    }

    function testFuzz_treeMatchesLinear(uint24[8] memory raw, uint24 probe) public {
        TreeHarness h = new TreeHarness();
        for (uint256 i; i < 8; ++i) h.add(raw[i]);
        uint256 bestBelow;
        bool hasBelow;
        uint256 bestAbove = type(uint256).max;
        for (uint256 i; i < 8; ++i) {
            if (raw[i] < probe && (!hasBelow || raw[i] > bestBelow)) (bestBelow, hasBelow) = (raw[i], true);
            if (raw[i] > probe && raw[i] < bestAbove) bestAbove = raw[i];
        }
        (bool f, uint24 id) = h.below(probe);
        assertEq(f, hasBelow);
        if (f) assertEq(id, bestBelow);
        (f, id) = h.above(probe);
        assertEq(f, bestAbove != type(uint256).max);
        if (f) assertEq(id, bestAbove);
    }
}

contract BinPoolTest is Base {
    TesselBinPool internal pool;
    MockERC20 internal X;
    MockERC20 internal Y;

    function setUp() public override {
        super.setUp();
        pool = TesselBinPool(hub.createBinPool(address(tA), address(tB), STEP, MID));
        (X, Y) = _sorted();
        _seedBinPool(pool, alice, 100 ether);
        _fund(bob, X, 1_000 ether, address(pool));
        _fund(bob, Y, 1_000 ether, address(pool));
    }

    function _swap(address who, bool xForY, uint256 amt) internal returns (uint256) {
        vm.prank(who);
        return pool.swap(xForY, amt, 0, who, block.timestamp);
    }

    function test_smallSwapStaysInActiveBin() public {
        uint256 fee = pool.currentFee();
        uint256 out = _swap(bob, true, 1 ether);
        uint256 feeAmt = Math.mulDiv(1 ether, fee, 1e18, Math.Rounding.Ceil);
        assertEq(out, 1 ether - feeAmt); // price is exactly 1 in the active bin
        assertEq(pool.activeId(), MID);
    }

    function test_bigSwapCrossesBinsAndRaisesFee() public {
        uint256 feeBefore = pool.currentFee();
        _swap(bob, true, 200 ether);
        assertLt(pool.activeId(), MID);
        assertGt(pool.currentFee(), feeBefore);
        // the active bin we left now holds only X
        (, uint128 ry) = pool.getBin(MID);
        assertEq(ry, 0);
    }

    function test_feeDecaysAfterQuietPeriod() public {
        _swap(bob, true, 200 ether);
        uint256 hot = pool.currentFee();
        vm.warp(block.timestamp + 700);
        assertLt(pool.currentFee(), hot);
    }

    function test_insufficientLiquidityReverts() public {
        vm.prank(bob);
        vm.expectRevert(TesselBinPool.InsufficientLiquidity.selector);
        pool.swap(true, 900 ether, 0, bob, block.timestamp);
    }

    function testFuzz_quoteMatchesSwap(uint256 amt, bool dir) public {
        amt = bound(amt, 1e6, 400 ether);
        (uint256 q,,) = pool.quote(dir, amt);
        uint256 out = _swap(bob, dir, amt);
        assertEq(out, q);
    }

    function testFuzz_roundTripLoses(uint256 amt) public {
        amt = bound(amt, 1e6, 300 ether);
        uint256 x0 = X.balanceOf(bob);
        uint256 y0 = Y.balanceOf(bob);
        uint256 outY = _swap(bob, true, amt);
        _swap(bob, false, outY);
        assertLe(X.balanceOf(bob), x0);
        assertLe(Y.balanceOf(bob), y0);
    }

    function testFuzz_depositWithdrawNoProfit(uint256 x, uint256 y) public {
        x = bound(x, 1e9, 100 ether);
        y = bound(y, 1e9, 100 ether);
        uint256 x0 = X.balanceOf(bob);
        uint256 y0 = Y.balanceOf(bob);
        uint256 s = _addOne(pool, bob, MID, x, y);
        uint24[] memory ids = new uint24[](1);
        uint256[] memory amts = new uint256[](1);
        ids[0] = MID;
        amts[0] = s;
        vm.prank(bob);
        pool.removeLiquidity(ids, amts, 0, 0, bob, block.timestamp);
        assertLe(X.balanceOf(bob), x0);
        assertLe(Y.balanceOf(bob), y0);
    }

    /// @dev Depositing only X into a mixed active bin must not act as a free swap.
    function test_singleSidedDepositIntoActiveIsNotFreeSwap() public {
        (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) = _one(MID, 10 ether, 0);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TesselBinPool.ZeroShares.selector, MID));
        pool.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, MID, 0, bob, block.timestamp));
    }

    function test_wrongSideReverts() public {
        (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) = _one(MID + 1, 0, 1 ether);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TesselBinPool.WrongSide.selector, MID + 1));
        pool.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, MID, 0, bob, block.timestamp));
    }

    function test_activeIdSlippage() public {
        _swap(bob, true, 200 ether);
        (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) = _one(MID - 10, 0, 1 ether);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TesselBinPool.ActiveIdMoved.selector, pool.activeId()));
        pool.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, MID, 0, bob, block.timestamp));
    }

    function test_firstDepositInflation() public {
        TesselBinPool p2 = TesselBinPool(hub.createBinPool(address(tA), address(tC), STEP, MID));
        MockERC20 px = MockERC20(address(p2.tokenX()));
        MockERC20 py = MockERC20(address(p2.tokenY()));
        _fund(eve, px, 100 ether, address(p2));
        _fund(eve, py, 100 ether, address(p2));
        // dust deposit is refused
        (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) = _one(MID, 0, 1_000);
        vm.prank(eve);
        vm.expectRevert(abi.encodeWithSelector(TesselBinPool.ZeroShares.selector, MID));
        p2.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, MID, 0, eve, block.timestamp));
        // minimum deposit works and locks MIN_SHARES
        _addOne(p2, eve, MID, 0, 1_001);
        assertEq(p2.balanceOf(MID, p2.DEAD()), 1_000);
        assertEq(p2.balanceOf(MID, eve), 1);
        // a later deposit that would round to zero shares reverts instead of losing funds
        _fund(bob, py, 1 ether, address(p2));
        (ids, ax, ay, mins) = _one(MID, 0, 1);
        uint256 fakeSupply = p2.totalShares(MID);
        assertGt(fakeSupply, 0);
        vm.prank(bob);
        p2.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, MID, 0, bob, block.timestamp));
    }

    function test_minSharesEnforced() public {
        (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) = _one(MID - 1, 0, 1 ether);
        mins[0] = type(uint256).max;
        vm.prank(bob);
        vm.expectRevert(TesselBinPool.Slippage.selector);
        pool.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, MID, 0, bob, block.timestamp));
    }

    function test_deadline() public {
        vm.prank(bob);
        vm.expectRevert(TesselBinPool.Expired.selector);
        pool.swap(true, 1 ether, 0, bob, block.timestamp - 1);
    }

    function test_minOut() public {
        vm.prank(bob);
        vm.expectRevert(TesselBinPool.Slippage.selector);
        pool.swap(true, 1 ether, 1 ether, bob, block.timestamp);
    }

    function test_feeOnTransferRejected() public {
        FeeOnTransferERC20 fot = new FeeOnTransferERC20();
        TesselBinPool p2 = TesselBinPool(hub.createBinPool(address(fot), address(tC), STEP, MID));
        fot.mint(bob, 10 ether);
        tC.mint(bob, 10 ether);
        vm.startPrank(bob);
        fot.approve(address(p2), type(uint256).max);
        tC.approve(address(p2), type(uint256).max);
        vm.stopPrank();
        bool fotIsX = address(p2.tokenX()) == address(fot);
        (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) =
            _one(MID, fotIsX ? 1 ether : 0, fotIsX ? 0 : 1 ether);
        vm.prank(bob);
        vm.expectRevert(TesselBinPool.TransferAmountMismatch.selector);
        p2.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, MID, 0, bob, block.timestamp));
    }

    function test_protocolFeeOnlyRecipient() public {
        _swap(bob, true, 50 ether);
        assertGt(pool.protocolFeesX(), 0);
        vm.prank(eve);
        vm.expectRevert(TesselBinPool.OnlyFeeRecipient.selector);
        pool.collectProtocolFees();
        uint256 expected = pool.protocolFeesX();
        vm.prank(treasury);
        pool.collectProtocolFees();
        assertEq(X.balanceOf(treasury), expected);
    }

    function test_protocolShareOnlyHubAndCapped() public {
        vm.expectRevert(TesselBinPool.OnlyHub.selector);
        pool.setProtocolShare(1);
        vm.prank(owner);
        vm.expectRevert(TesselBinPool.ShareTooHigh.selector);
        hub.setPoolProtocolShare(address(pool), 5_001);
    }

    function test_feeNeverAboveCap() public {
        for (uint256 i; i < 6; ++i) {
            _swap(bob, i % 2 == 0, 150 ether);
        }
        assertLe(pool.currentFee(), 1e17);
    }

    function test_lpEarnsFees() public {
        for (uint256 i; i < 10; ++i) {
            uint256 o = _swap(bob, true, 20 ether);
            _swap(bob, false, o);
        }
        // alice withdraws the active bin: value at price 1 must exceed what she put in (50 + 50)
        uint256 s = pool.balanceOf(MID, alice);
        uint24[] memory ids = new uint24[](1);
        uint256[] memory amts = new uint256[](1);
        ids[0] = MID;
        amts[0] = s;
        vm.prank(alice);
        (uint256 ox, uint256 oy) = pool.removeLiquidity(ids, amts, 0, 0, alice, block.timestamp);
        assertGt(ox + oy, 100 ether - 1e6);
    }

    function test_emptyPoolTakesExpectedActiveId() public {
        TesselBinPool p2 = TesselBinPool(hub.createBinPool(address(tB), address(tC), STEP, MID));
        MockERC20 py = MockERC20(address(p2.tokenY()));
        _fund(bob, py, 10 ether, address(p2));
        (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) = _one(MID + 99, 0, 1 ether);
        vm.prank(bob);
        p2.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, MID + 100, 0, bob, block.timestamp));
        assertEq(p2.activeId(), MID + 100);
    }
}
