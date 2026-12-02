// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {DeployChain} from "../script/DeployChain.s.sol";

/// S3 on a fork of Robinhood Chain (4663) with the real hub, TSLA and USDG. "Open TSLA/USDG" creates a step-25 bin pool.
/// D14 asks whether a pool opened at a wrong price stays wrong. Answer: not while it is empty. The first addLiquidity
/// moves the active bin to the LP's `expectedActiveId`. Once liquidity is in, the pool is never empty again (MIN_SHARES
/// stay in each bin), and the price moves only by swaps. So empty pools are harmless, and the site still opens a pool
/// only at a fresh price, right before the first add.
/// Needs FORK_URL_4663 (for example the local proxy http://127.0.0.1:8548); skipped without it.
contract OpenPoolForkTest is Test {
    TesselHub internal constant HUB = TesselHub(0x75F5CcF1891167a96f338A850E3D92DeB766f38c);
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant TSLA = 0x322F0929c4625eD5bAd873c95208D54E1c003b2d;
    uint16 internal constant STEP = 25;

    DeployChain internal d;
    address internal lp = makeAddr("lp");
    bool internal on;

    function setUp() public {
        string memory url = vm.envOr("FORK_URL_4663", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        on = true;
        d = new DeployChain(); // after the fork is selected, so it exists there
        deal(TSLA, lp, 10 ether);
        deal(USDG, lp, 10_000e6);
    }

    modifier fork() {
        if (!on) {
            vm.skip(true);
            return;
        }
        _;
    }

    /// Bin for `usd` USDG per TSLA at step 25 in the hub's token order (TSLA has 18 decimals, USDG 6).
    function _id(uint256 usd) internal view returns (uint24) {
        return d.binFor(TSLA, USDG, 6, usd * 1e8);
    }

    function _open(uint24 id) internal returns (TesselBinPool p) {
        p = TesselBinPool(HUB.createBinPool(TSLA, USDG, STEP, id));
    }

    /// Adds 1 TSLA and 400 USDG over three bins around `expected` (X above, Y below, both in the middle).
    function _add(TesselBinPool p, uint24 expected) internal returns (uint256[] memory shares) {
        uint24[] memory ids = new uint24[](3);
        uint256[] memory ax = new uint256[](3);
        uint256[] memory ay = new uint256[](3);
        uint256[] memory mins = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (expected - 1, expected, expected + 1);
        bool tslaIsX = address(p.tokenX()) == TSLA;
        (uint256 x, uint256 y) = tslaIsX ? (uint256(1 ether), uint256(400e6)) : (uint256(400e6), uint256(1 ether));
        (ay[0], ax[1], ay[1], ax[2]) = (y, x / 2, y / 2, x);
        vm.startPrank(lp);
        IERC20(TSLA).approve(address(p), type(uint256).max);
        IERC20(USDG).approve(address(p), type(uint256).max);
        (,, shares) = p.addLiquidity(
            TesselBinPool.AddParams({
                ids: ids, amountsX: ax, amountsY: ay, minShares: mins, expectedActiveId: expected, idSlippage: 0, to: lp, deadline: block.timestamp
            })
        );
        vm.stopPrank();
    }

    function addExternal(TesselBinPool p, uint24 expected) external {
        _add(p, expected);
    }

    function test_openAtFreshPriceThenAdd() public fork {
        assertEq(HUB.getBinPool(TSLA, USDG, STEP), address(0), "no TSLA/USDG step-25 pool on chain yet");
        uint24 id = _id(400);
        TesselBinPool p = _open(id);
        assertEq(HUB.getBinPool(TSLA, USDG, STEP), address(p));
        assertEq(p.activeId(), id, "opened at the shown price");
        _add(p, id);
        assertEq(p.activeId(), id);
        assertGt(IERC20(TSLA).balanceOf(address(p)), 0, "real TSLA moves into the pool");
        assertGt(IERC20(USDG).balanceOf(address(p)), 0);
    }

    /// D14: an empty pool opened at a wrong price (2x here) is re-priced by its first LP.
    function test_emptyPoolOpenedAtWrongPriceIsRepricedByFirstAdd() public fork {
        uint24 wrong = _id(800);
        uint24 right = _id(400);
        TesselBinPool p = _open(wrong);
        assertEq(p.activeId(), wrong);
        _add(p, right);
        assertEq(p.activeId(), right, "first LP's price wins over the opening price");
    }

    /// Once liquidity is in, a later add at another price is refused.
    function test_poolWithLiquidityCannotBeRepricedByAdd() public fork {
        uint24 right = _id(400);
        TesselBinPool p = _open(right);
        _add(p, right);
        uint24 other = _id(800);
        vm.expectRevert(abi.encodeWithSelector(TesselBinPool.ActiveIdMoved.selector, right));
        this.addExternal(p, other);
        assertEq(p.activeId(), right);
    }

    /// After the only LP removes everything, MIN_SHARES stay in each bin, so the pool is not empty and keeps its price.
    function test_removingEverythingDoesNotEmptyThePool() public fork {
        uint24 right = _id(400);
        TesselBinPool p = _open(right);
        uint256[] memory shares = _add(p, right);
        uint24[] memory ids = new uint24[](3);
        (ids[0], ids[1], ids[2]) = (right - 1, right, right + 1);
        vm.prank(lp);
        p.removeLiquidity(ids, shares, 0, 0, lp, block.timestamp);
        uint24 other = _id(800);
        vm.expectRevert(abi.encodeWithSelector(TesselBinPool.ActiveIdMoved.selector, right));
        this.addExternal(p, other);
    }

    /// One pool per pair and step: a second Open of the same pair, in either token order, is refused by the hub.
    function test_secondOpenOfSamePairReverts() public fork {
        uint24 id = _id(400);
        _open(id);
        vm.expectRevert(TesselHub.PoolExists.selector);
        HUB.createBinPool(USDG, TSLA, STEP, id);
    }
}
