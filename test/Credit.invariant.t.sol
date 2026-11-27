// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "./utils/Base.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselCredit, IPriceFeed} from "../src/TesselCredit.sol";
import {TestPriceFeed} from "../src/mocks/TestPriceFeed.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Random lender, borrower and liquidator actions plus price moves. Every action may revert; the books must hold.
contract CreditHandler is Test {
    TesselCredit internal credit;
    TesselRangePool internal pool;
    MockERC20 internal usd;
    TestPriceFeed internal feed;
    address[3] internal users;
    uint256 internal constant U = 1e14;

    uint256 public ghostLpOut; // LP that left the credit system to borrowers or liquidators
    uint256 public ghostLpIn;

    constructor(TesselCredit c, TesselRangePool p, MockERC20 u, TestPriceFeed f, address[3] memory us) {
        credit = c;
        pool = p;
        usd = u;
        feed = f;
        users = us;
    }

    function deposit(uint256 who, uint256 amt) external {
        address a = users[who % 3];
        amt = bound(amt, 1e6, 50_000e6);
        vm.prank(a);
        try credit.deposit(amt) {} catch {}
    }

    function withdraw(uint256 who, uint256 frac) external {
        address a = users[who % 3];
        uint256 s = (credit.sharesOf(a) * bound(frac, 1, 100)) / 100;
        if (s == 0) return;
        vm.prank(a);
        try credit.withdraw(s) {} catch {}
    }

    function borrow(uint256 who, uint256 L, uint256 pct, uint256 tenor) external {
        address a = users[who % 3];
        L = bound(L, U, 20 * U);
        if (pool.balanceOf(a) < L) return;
        uint256 v;
        try credit.lpValue(address(pool), L) returns (uint256 x) {
            v = x;
        } catch {
            return;
        }
        uint256 principal = (v * bound(pct, 1, 50)) / 100;
        uint256[4] memory t = [uint256(7), 14, 30, 90];
        vm.prank(a);
        try credit.borrow(address(pool), L, principal, t[tenor % 4]) {
            ghostLpIn += L;
        } catch {}
    }

    function repay(uint256 who, uint256 id) external {
        uint256 n = credit.loanCount();
        if (n == 0) return;
        id = bound(id, 1, n);
        (,,,,,, TesselCredit.Status st, uint256 coll,,) = credit.loans(id);
        vm.prank(users[who % 3]);
        try credit.repay(id) {
            if (st == TesselCredit.Status.Open) ghostLpOut += coll;
        } catch {}
    }

    function liquidate(uint256 who, uint256 id) external {
        uint256 n = credit.loanCount();
        if (n == 0) return;
        id = bound(id, 1, n);
        (,,,,,,, uint256 coll,,) = credit.loans(id);
        vm.prank(users[who % 3]);
        try credit.liquidate(id) {
            ghostLpOut += coll;
        } catch {}
    }

    function movePrice(uint256 p) external {
        address setter = feed.setter();
        vm.prank(setter);
        feed.set(int256(bound(p, 800, 6_000)) * 1e8);
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 20 days));
    }

    function claim(uint256 who) external {
        vm.prank(users[who % 3]);
        try credit.claim() {} catch {}
    }
}

contract CreditInvariant is Base {
    TesselCredit internal credit;
    TesselRangePool internal pool;
    MockERC20 internal usd;
    MockERC20 internal weth;
    CreditHandler internal handler;

    function setUp() public override {
        super.setUp();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usd = new MockERC20("Global Dollar", "USDG", 6);
        bool w0 = address(weth) < address(usd);
        uint160 s3000 = _sq(3000, w0);
        (uint160 lo, uint160 hi) = w0 ? (_sq(2000, w0), _sq(4500, w0)) : (_sq(4500, w0), _sq(2000, w0));
        pool = TesselRangePool(hub.createRangePool(address(weth), address(usd), lo, hi, s3000, 1));
        TestPriceFeed feed = new TestPriceFeed(8, 3000e8);
        credit = new TesselCredit(owner, IERC20(address(usd)), hub, treasury);
        vm.startPrank(owner);
        credit.setDepositCap(type(uint256).max);
        credit.listMarket(
            address(pool),
            w0 ? IPriceFeed(address(feed)) : IPriceFeed(address(0)),
            w0 ? IPriceFeed(address(0)) : IPriceFeed(address(feed)),
            5_000,
            12_500,
            3 days,
            type(uint256).max
        );
        vm.stopPrank();

        address[3] memory us = [alice, bob, eve];
        for (uint256 i; i < 3; ++i) {
            _fund(us[i], weth, 10_000 ether, address(pool));
            _fund(us[i], usd, 100_000_000e6, address(pool));
            vm.startPrank(us[i]);
            pool.mint(200 * 1e14, type(uint256).max, type(uint256).max, us[i], block.timestamp);
            pool.approve(address(credit), type(uint256).max);
            usd.approve(address(credit), type(uint256).max);
            vm.stopPrank();
        }
        handler = new CreditHandler(credit, pool, usd, feed, us);
        targetContract(address(handler));
    }

    function _sq(uint256 usdPerWeth, bool w0) internal pure returns (uint160) {
        return w0
            ? uint160(Math.sqrt(Math.mulDiv(usdPerWeth * 1e6, 1 << 192, 1e18)))
            : uint160(Math.sqrt(Math.mulDiv(1e18, 1 << 192, usdPerWeth * 1e6)));
    }

    /// Every USDG the contract holds is accounted for (no donations in this run).
    function invariant_usdgBooks() public view {
        assertEq(
            usd.balanceOf(address(credit)),
            credit.idle() + credit.reserve() + credit.treasuryAccrued() + credit.totalClaimable()
        );
    }

    /// LP held in loan vaults equals collateral of open loans.
    function invariant_lpConserved() public view {
        uint256 open;
        uint256 held;
        for (uint256 id = 1; id <= credit.loanCount(); ++id) {
            TesselCredit.Loan memory l = _loan(id);
            held += pool.balanceOf(address(l.vault));
            if (l.status == TesselCredit.Status.Open) open += l.collateral;
        }
        assertEq(held, open);
        assertEq(handler.ghostLpIn() - handler.ghostLpOut(), open);
    }

    /// Open principal is what borrowers owe.
    function invariant_principalMatchesDebt() public view {
        (,,,,,,,, uint256 debt) = credit.markets(address(pool));
        assertEq(credit.principalOut(), debt);
    }

    function _loan(uint256 id) internal view returns (TesselCredit.Loan memory l) {
        (l.borrower, l.pool, l.vault, l.borrowedAt, l.dueAt, l.liqThresholdBps, l.status, l.collateral, l.principal, l.fee) = credit.loans(id);
    }
}
