// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselCredit, CreditVault, IPriceFeed} from "../src/TesselCredit.sol";
import {TestPriceFeed} from "../src/mocks/TestPriceFeed.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract CreditTest is Base {
    TesselCredit internal credit;
    MockERC20 internal weth;
    MockERC20 internal usd;
    TesselRangePool internal pool;
    TestPriceFeed internal feed;
    address internal liquidator = makeAddr("liquidator");
    bool internal wethIs0;
    /// @dev 1e14 LP ≈ $2k in this WETH/USDG range (1e18 LP ≈ $20M).
    uint256 internal constant U = 1e14;

    function _sqrtFor(uint256 usdPerWeth) internal view returns (uint160) {
        // raw price token1 per token0
        return wethIs0
            ? uint160(Math.sqrt(Math.mulDiv(usdPerWeth * 1e6, 1 << 192, 1e18)))
            : uint160(Math.sqrt(Math.mulDiv(1e18, 1 << 192, usdPerWeth * 1e6)));
    }

    function setUp() public override {
        super.setUp();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usd = new MockERC20("Global Dollar", "USDG", 6);
        wethIs0 = address(weth) < address(usd);
        (uint160 lo, uint160 hi) = wethIs0 ? (_sqrtFor(2000), _sqrtFor(4500)) : (_sqrtFor(4500), _sqrtFor(2000));
        pool = TesselRangePool(hub.createRangePool(address(weth), address(usd), lo, hi, _sqrtFor(3000), 1));
        feed = new TestPriceFeed(8, 3000e8);
        credit = new TesselCredit(owner, IERC20(address(usd)), hub, treasury);

        // alice: LP + borrower; bob: lender + trader
        _fund(alice, weth, 1_000 ether, address(pool));
        _fund(alice, usd, 3_000_000e6, address(pool));
        vm.prank(alice);
        pool.mint(100 * U, type(uint256).max, type(uint256).max, alice, block.timestamp);
        vm.prank(alice);
        pool.approve(address(credit), type(uint256).max);
        _fund(bob, usd, 1_000_000e6, address(credit));
        vm.prank(bob);
        usd.approve(address(pool), type(uint256).max);
        _fund(bob, weth, 1_000 ether, address(pool));
        _fund(liquidator, usd, 1_000_000e6, address(credit));

        vm.startPrank(owner);
        credit.setDepositCap(1_000_000e6);
        (IPriceFeed f0, IPriceFeed f1) = wethIs0
            ? (IPriceFeed(address(feed)), IPriceFeed(address(0)))
            : (IPriceFeed(address(0)), IPriceFeed(address(feed)));
        credit.listMarket(address(pool), f0, f1, 5_000, 12_500, 1 hours, 500_000e6);
        vm.stopPrank();
        vm.prank(bob);
        credit.deposit(500_000e6);
    }

    function _borrow(uint256 L, uint256 principal) internal returns (uint256 id) {
        vm.prank(alice);
        (id,) = credit.borrow(address(pool), L, principal, 30);
    }

    /// Every USDG the contract holds is accounted for.
    function _solvent() internal view {
        assertEq(
            usd.balanceOf(address(credit)),
            credit.idle() + credit.reserve() + credit.treasuryAccrued() + credit.totalClaimable(),
            "books"
        );
    }

    // ───────────── valuation ─────────────

    function test_lpValueMatchesOracleAtStart() public view {
        // pool price == oracle price, so the oracle value equals the pool's own amounts
        (uint256 a0, uint256 a1) = pool.amountsForLiquidity(U);
        (uint256 w, uint256 u) = wethIs0 ? (a0, a1) : (a1, a0);
        uint256 expected = (w * 3000e6) / 1e18 + u;
        assertApproxEqRel(credit.lpValue(address(pool), U), expected, 1e14);
    }

    function test_spotManipulationDoesNotMoveValue() public {
        uint256 before = credit.lpValue(address(pool), 10 * U);
        vm.warp(block.timestamp + 2 hours);
        feed.set(3000e8); // keep fresh
        // bob dumps WETH into the pool, moving the spot price a lot
        vm.prank(bob);
        pool.swap(wethIs0, 10 ether, 0, bob, block.timestamp);
        uint256 spot = pool.sqrtPriceX96();
        assertTrue(spot != _sqrtFor(3000));
        assertEq(credit.lpValue(address(pool), 10 * U), before, "value follows the oracle, not the pool");
    }

    function test_valueClampsOutsideRange() public {
        feed.set(10_000e8); // above the range: all USDG side
        uint256 v = credit.lpValue(address(pool), U);
        (uint256 a0, uint256 a1) = (0, 0);
        feed.set(100_000e8);
        assertEq(credit.lpValue(address(pool), U), v, "clamped at the range edge");
        (a0, a1);
    }

    // ───────────── lenders ─────────────

    function test_firstDepositorDonationDoesNotStealFromNextLender() public {
        TesselCredit c = new TesselCredit(owner, IERC20(address(usd)), hub, treasury);
        vm.prank(owner);
        c.setDepositCap(type(uint256).max);
        _fund(eve, usd, 2_000_000e6, address(c));
        vm.startPrank(eve);
        c.deposit(1);
        usd.transfer(address(c), 1_000_000e6); // donation is not counted in idle
        vm.stopPrank();
        _fund(alice, usd, 100e6, address(c));
        vm.prank(alice);
        uint256 s = c.deposit(100e6);
        assertGt(s, 0);
        vm.prank(alice);
        uint256 out = c.withdraw(s);
        assertApproxEqAbs(out, 100e6, 1, "victim keeps the deposit");
    }

    function test_depositCap() public {
        vm.prank(owner);
        credit.setDepositCap(500_001e6);
        vm.prank(bob);
        vm.expectRevert(TesselCredit.DepositCapExceeded.selector);
        credit.deposit(2e6);
    }

    function test_lenderEarnsFeeOnRepay() public {
        uint256 id = _borrow(50 * U, 10_000e6);
        (,,,,,,,,, uint256 fee) = credit.loans(id);
        vm.prank(alice);
        usd.approve(address(credit), type(uint256).max);
        vm.prank(alice);
        credit.repay(id);
        uint256 shares = credit.sharesOf(bob);
        vm.prank(bob);
        uint256 out = credit.withdraw(shares);
        assertApproxEqAbs(out, 500_000e6 + (fee * 8_000) / 10_000, 2);
        _solvent();
    }

    // ───────────── borrowing ─────────────

    function test_borrowWithinLtvAndCaps() public {
        uint256 v = credit.lpValue(address(pool), 10 * U);
        vm.prank(alice);
        vm.expectRevert(TesselCredit.ExceedsLtv.selector);
        credit.borrow(address(pool), 10 * U, v / 2 + 1, 30);
        vm.prank(alice);
        vm.expectRevert(TesselCredit.BadTenor.selector);
        credit.borrow(address(pool), 10 * U, 100e6, 31);
        vm.prank(alice);
        vm.expectRevert(TesselCredit.BelowMinLoan.selector);
        credit.borrow(address(pool), 10 * U, 1e6, 30);
        uint256 id = _borrow(10 * U, v / 2);
        (, , CreditVault vault,,,,,,,) = credit.loans(id);
        assertEq(pool.balanceOf(address(vault)), 10 * U);
        _solvent();
    }

    function test_borrowerCapTwentyPercent() public {
        vm.prank(alice);
        vm.expectRevert(TesselCredit.ExceedsBorrowerCap.selector);
        credit.borrow(address(pool), 100 * U, 100_001e6, 30);
    }

    function test_onlyRangePoolsAndSaneRisk() public {
        TesselBinPool b = TesselBinPool(hub.createBinPool(address(tA), address(tB), STEP, MID));
        vm.startPrank(owner);
        vm.expectRevert(TesselCredit.NotRangePool.selector);
        credit.listMarket(address(b), IPriceFeed(address(feed)), IPriceFeed(address(feed)), 5_000, 12_500, 1 hours, 1);
        vm.expectRevert(TesselCredit.AlreadyListed.selector);
        credit.listMarket(address(pool), IPriceFeed(address(feed)), IPriceFeed(address(0)), 5_000, 12_500, 1 hours, 1);
        vm.expectRevert(TesselCredit.BadParam.selector);
        credit.updateMarket(address(pool), true, 6_000, 12_500, 1 hours, 1);
        vm.expectRevert(TesselCredit.BadParam.selector);
        credit.updateMarket(address(pool), true, 5_000, 18_000, 1 hours, 1);
        vm.stopPrank();
        vm.prank(eve);
        vm.expectRevert();
        credit.updateMarket(address(pool), false, 5_000, 12_500, 1 hours, 1);
    }

    function test_stalePriceBlocksBorrowAndLiquidationNotRepay() public {
        uint256 id = _borrow(10 * U, 5_000e6);
        vm.warp(block.timestamp + 2 hours);
        vm.prank(alice);
        vm.expectRevert(TesselCredit.StalePrice.selector);
        credit.borrow(address(pool), 10 * U, 5_000e6, 30);
        vm.prank(liquidator);
        vm.expectRevert(TesselCredit.StalePrice.selector);
        credit.liquidate(id);
        vm.startPrank(alice);
        usd.approve(address(credit), type(uint256).max);
        credit.repay(id);
        vm.stopPrank();
        assertEq(pool.balanceOf(alice), 100 * U);
        _solvent();
    }

    function test_pauseOnlyBlocksNewMoney() public {
        uint256 id = _borrow(10 * U, 5_000e6);
        vm.prank(owner);
        credit.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        credit.borrow(address(pool), 10 * U, 5_000e6, 30);
        vm.prank(bob);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        credit.deposit(1e6);
        vm.startPrank(alice);
        usd.approve(address(credit), type(uint256).max);
        credit.repay(id);
        vm.stopPrank();
        uint256 s = credit.sharesOf(bob) / 2;
        vm.prank(bob);
        credit.withdraw(s);
        _solvent();
    }

    function test_thirdPartyRepayReturnsLpToBorrower() public {
        uint256 id = _borrow(10 * U, 5_000e6);
        vm.prank(bob);
        credit.repay(id);
        assertEq(pool.balanceOf(alice), 100 * U);
        assertEq(pool.balanceOf(bob), 0);
        vm.expectRevert(TesselCredit.LoanNotOpen.selector);
        vm.prank(bob);
        credit.repay(id);
    }

    function test_feesBelongToBorrower() public {
        uint256 id = _borrow(50 * U, 5_000e6);
        vm.warp(block.timestamp + 2 hours);
        feed.set(3000e8);
        vm.prank(bob);
        pool.swap(!wethIs0, 3_000e6, 0, bob, block.timestamp);
        vm.prank(eve);
        vm.expectRevert(TesselCredit.NotBorrower.selector);
        credit.collectFees(id);
        uint256 before = usd.balanceOf(alice);
        vm.prank(alice);
        credit.collectFees(id);
        assertGt(usd.balanceOf(alice), before, "fees paid to the borrower");
    }

    // ───────────── liquidation ─────────────

    function test_healthyLoanCannotBeLiquidated() public {
        uint256 id = _borrow(10 * U, 5_000e6);
        vm.prank(liquidator);
        vm.expectRevert(TesselCredit.NotLiquidatable.selector);
        credit.liquidate(id);
    }

    function test_priceDropLiquidationPaysLendersAndBorrowerSurplus() public {
        uint256 v = credit.lpValue(address(pool), 10 * U);
        uint256 id = _borrow(10 * U, (v * 45) / 100);
        feed.set(1400e8); // below the range: the LP is all WETH
        assertTrue(credit.isLiquidatable(id));
        uint256 idleBefore = credit.idle();
        (,,,,,,,, uint256 principal, uint256 fee) = credit.loans(id);
        vm.prank(liquidator);
        uint256 paid = credit.liquidate(id);
        assertEq(pool.balanceOf(liquidator), 10 * U);
        assertEq(credit.idle() - idleBefore, principal + (fee * 8_000) / 10_000);
        assertGt(credit.claimable(alice), 0, "surplus to the borrower");
        assertGt(paid, principal + fee);
        vm.prank(alice);
        credit.claim();
        assertEq(credit.lenderLoss(), 0);
        _solvent();
    }

    function test_crashUsesReserveThenRecordsLoss() public {
        vm.prank(bob);
        credit.fundReserve(100e6);
        uint256 v = credit.lpValue(address(pool), 10 * U);
        uint256 id = _borrow(10 * U, (v * 49) / 100);
        feed.set(500e8); // far below the range: all WETH, worth little
        vm.prank(liquidator);
        credit.liquidate(id);
        assertEq(credit.reserve(), 0, "reserve used first");
        assertGt(credit.lenderLoss(), 0);
        assertEq(credit.claimable(alice), 0);
        _solvent();
    }

    function test_overdueLoanLiquidatableAtFreshPrice() public {
        uint256 id = _borrow(10 * U, 1_000e6);
        vm.warp(block.timestamp + 30 days + 1 days + 1);
        feed.set(3000e8);
        assertTrue(credit.isLiquidatable(id));
        vm.prank(liquidator);
        credit.liquidate(id);
        _solvent();
    }

    function test_vaultOnlyCredit() public {
        uint256 id = _borrow(10 * U, 1_000e6);
        (, , CreditVault vault,,,,,,,) = credit.loans(id);
        vm.prank(eve);
        vm.expectRevert(CreditVault.OnlyCredit.selector);
        vault.push(IERC20(address(pool)), 10 * U, eve);
    }

    function test_treasuryClaim() public {
        uint256 id = _borrow(10 * U, 9_000e6);
        vm.startPrank(alice);
        usd.approve(address(credit), type(uint256).max);
        credit.repay(id);
        vm.stopPrank();
        uint256 t = credit.treasuryAccrued();
        assertGt(t, 0);
        credit.claimTreasury();
        assertEq(usd.balanceOf(treasury), t);
        _solvent();
    }

    function testFuzz_splitConserves(uint256 paid, uint256 principal, uint256 fee, uint256 reserveAvail) public view {
        principal = bound(principal, 1, 1e15);
        fee = bound(fee, 0, principal);
        paid = bound(paid, 0, 3e15);
        reserveAvail = bound(reserveAvail, 0, 1e15);
        TesselCredit.Split memory s = credit.split(paid, principal, fee, reserveAvail);
        assertEq(s.toLenders + s.toReserve + s.toTreasury + s.toBorrower, paid + s.reserveUsed, "conserved");
        assertLe(s.toLenders, principal + (fee * 8_000) / 10_000, "lenders never paid above what they are owed");
        assertLe(s.reserveUsed, reserveAvail);
    }
}
