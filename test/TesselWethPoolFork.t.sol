// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {BinMath} from "../src/libraries/BinMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IStateView {
    function getSlot0(bytes32 id) external view returns (uint160, int24, uint24, uint24);
}

interface IWETH9 {
    function deposit() external payable;
}

/// A2 rehearsal on a fork of Robinhood Chain (4663): the owner's steps for the TESSEL/WETH bin pool, done by a stand-in
/// wallet on the real hub and router, at the live Uniswap v4 price. Nothing here goes on chain.
///   1. step 25 is enabled on the hub, step 100 is not (D1);
///   2. createBinPool(WETH, TESSEL, 25, id) with id from the v4 price lands within one bin step of it, X = WETH;
///   3. liquidity around the active bin: WETH above, TESSEL below, both in the active bin;
///   4. a 0.0001 WETH quote through the router returns TESSEL from that pool, close to the v4 price.
/// Needs FORK_URL_4663 (for example the local proxy http://127.0.0.1:8548); skipped without it.
contract TesselWethPoolForkTest is Test {
    TesselHub internal constant HUB = TesselHub(0x75F5CcF1891167a96f338A850E3D92DeB766f38c);
    TesselRouter internal constant ROUTER = TesselRouter(0x546848869D85b6da9F2a062303d98552cd41b58a);
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    IERC20 internal constant TESSEL = IERC20(0x9eE0ccb81756fa7EF4719a14B450A65b88e3Bb3E);
    IStateView internal constant STATE_VIEW = IStateView(0xF3334192D15450CdD385c8B70e03f9A6bD9E673b);
    bytes32 internal constant V4_POOL = 0x31cccfdfcf856ba27d7667cc08a77057b0262a63dcebb6a99dadf36bf3fea075;
    // Uniswap v4 PoolManager on 4663, the largest TESSEL holder; used only to fund the stand-in owner.
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    uint16 internal constant STEP = 25;

    address internal owner = makeAddr("owner");
    bool internal on;

    function setUp() public {
        string memory url = vm.envOr("FORK_URL_4663", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        on = true;
    }

    modifier fork() {
        if (!on) {
            vm.skip(true);
            return;
        }
        _;
    }

    /// Live v4 price as 128.128 TESSEL per ETH (both 18 decimals), as scripts/tessel-price.mjs reads it.
    function _v4PriceQ128() internal view returns (uint256) {
        (uint160 sqrtP,,,) = STATE_VIEW.getSlot0(V4_POOL);
        require(sqrtP > 0, "v4 pool has no price");
        return (uint256(sqrtP) * uint256(sqrtP)) >> 64;
    }

    /// Bin id whose price is closest to `target` (prices rise with the id).
    function _idFor(uint256 target) internal pure returns (uint24) {
        uint24 lo = 1 << 23;
        uint24 hi = lo + 10_000; // 1.0025^10000 ≈ 7e10 TESSEL per WETH, far above any likely price
        require(BinMath.getPrice(lo, STEP) <= target && BinMath.getPrice(hi, STEP) > target, "price out of search range");
        while (hi - lo > 1) {
            uint24 mid = lo + (hi - lo) / 2; // lo + hi overflows uint24 here
            if (BinMath.getPrice(mid, STEP) <= target) lo = mid;
            else hi = mid;
        }
        // lo <= target < hi: take the nearer in ratio terms (target / P(lo) vs P(hi) / target).
        uint256 below = Math.mulDiv(target, 1 << 128, BinMath.getPrice(lo, STEP));
        uint256 above = Math.mulDiv(BinMath.getPrice(hi, STEP), 1 << 128, target);
        return below <= above ? lo : hi;
    }

    function _create() internal returns (TesselBinPool pool, uint24 id, uint256 v4) {
        v4 = _v4PriceQ128();
        id = _idFor(v4);
        vm.prank(owner);
        pool = TesselBinPool(HUB.createBinPool(WETH, address(TESSEL), STEP, id));
    }

    /// 5 bins each side: 0.01 WETH per bin above, the same value in TESSEL per bin below, half each in the active bin.
    function _seed(TesselBinPool pool) internal returns (uint24 a) {
        a = pool.activeId();
        uint256 tesselPerBin = (0.01 ether * BinMath.getPrice(a, STEP)) >> 128;
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        IWETH9(WETH).deposit{value: 0.1 ether}();
        vm.prank(POOL_MANAGER);
        TESSEL.transfer(owner, tesselPerBin * 10);

        uint24[] memory ids = new uint24[](11);
        uint256[] memory ax = new uint256[](11);
        uint256[] memory ay = new uint256[](11);
        uint256[] memory mins = new uint256[](11);
        for (uint256 i; i < 11; ++i) {
            uint24 bin = a - 5 + uint24(i);
            ids[i] = bin;
            if (bin > a) ax[i] = 0.01 ether;
            else if (bin < a) ay[i] = tesselPerBin;
            else (ax[i], ay[i]) = (0.005 ether, tesselPerBin / 2);
        }
        vm.startPrank(owner);
        IERC20(WETH).approve(address(pool), type(uint256).max);
        TESSEL.approve(address(pool), type(uint256).max);
        pool.addLiquidity(
            TesselBinPool.AddParams({
                ids: ids, amountsX: ax, amountsY: ay, minShares: mins, expectedActiveId: a, idSlippage: 0, to: owner, deadline: block.timestamp
            })
        );
        vm.stopPrank();
    }

    function test_presets() public fork {
        assertTrue(HUB.binStepEnabled(25), "step 25 enabled");
        assertFalse(HUB.binStepEnabled(100), "step 100 needs setBinPreset first (D1)");
        assertEq(HUB.getBinPool(WETH, address(TESSEL), STEP), address(0), "no TESSEL/WETH pool yet");
    }

    function test_createAtV4Price() public fork {
        (TesselBinPool pool, uint24 id, uint256 v4) = _create();
        assertTrue(HUB.isPool(address(pool)), "registered");
        assertEq(address(pool.tokenX()), WETH, "X = WETH");
        assertEq(address(pool.tokenY()), address(TESSEL), "Y = TESSEL");
        assertEq(pool.activeId(), id, "starts at the v4 bin");
        uint256 p = BinMath.getPrice(id, STEP);
        // Within half a bin step (0.125%) of the v4 price, so well inside one step.
        uint256 gap = p > v4 ? p - v4 : v4 - p;
        assertLt(gap * 10_000 / v4, 13, "bin price within half a step of v4");
        emit log_named_uint("bin id", id);
        emit log_named_uint("TESSEL per WETH (bin)", p >> 128);
    }

    function test_seedPutsTokensOnTheRightSide() public fork {
        (TesselBinPool pool,,) = _create();
        uint24 a = _seed(pool);
        (uint128 xAbove, uint128 yAbove) = pool.getBin(a + 1);
        (uint128 xBelow, uint128 yBelow) = pool.getBin(a - 1);
        (uint128 xA, uint128 yA) = pool.getBin(a);
        assertGt(xAbove, 0, "WETH above");
        assertEq(yAbove, 0, "no TESSEL above");
        assertEq(xBelow, 0, "no WETH below");
        assertGt(yBelow, 0, "TESSEL below");
        assertGt(xA, 0, "WETH in the active bin");
        assertGt(yA, 0, "TESSEL in the active bin");
    }

    /// Done when (part): a 0.0001 ETH quote returns TESSEL from the Tessel pool, close to the v4 price.
    function test_smallQuoteNearV4() public fork {
        (TesselBinPool pool,, uint256 v4) = _create();
        _seed(pool);
        TesselRouter.Hop[] memory hops = new TesselRouter.Hop[](1);
        hops[0] = TesselRouter.Hop(address(pool), true); // X (WETH) in, Y (TESSEL) out
        (uint256 out,) = ROUTER.quoteExactIn(hops, 0.0001 ether);
        uint256 atV4 = (0.0001 ether * v4) >> 128;
        assertGt(out, 0, "quote returns TESSEL");
        // Fee plus at most one bin from the v4 price.
        assertGt(out, atV4 * 98 / 100, "within 2% of the v4 price");
        assertLe(out, atV4 * 1003 / 1000, "not better than v4 plus half a step");

        // And the swap itself pays it out.
        address taker = makeAddr("taker");
        vm.deal(taker, 0.001 ether);
        vm.startPrank(taker);
        IWETH9(WETH).deposit{value: 0.0001 ether}();
        IERC20(WETH).approve(address(ROUTER), 0.0001 ether);
        uint256 got = ROUTER.swapExactIn(hops, 0.0001 ether, out, taker, block.timestamp);
        vm.stopPrank();
        assertEq(got, out, "swap pays the quote");
        assertEq(TESSEL.balanceOf(taker), out, "taker holds the TESSEL");
    }

    function test_secondPoolSameStepReverts() public fork {
        _create();
        uint24 id = _idFor(_v4PriceQ128());
        vm.expectRevert(TesselHub.PoolExists.selector);
        HUB.createBinPool(address(TESSEL), WETH, STEP, id);
    }
}
