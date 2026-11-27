// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TesselHub} from "../../src/TesselHub.sol";
import {BinPoolDeployer, RangePoolDeployer} from "../../src/PoolDeployers.sol";
import {TesselBinPool} from "../../src/TesselBinPool.sol";
import {TesselRangePool} from "../../src/TesselRangePool.sol";
import {TesselRouter} from "../../src/TesselRouter.sol";
import {VolatilityFee} from "../../src/libraries/VolatilityFee.sol";
import {MockERC20} from "./Mocks.sol";

abstract contract Base is Test {
    uint24 internal constant MID = 1 << 23;
    uint16 internal constant STEP = 25;

    address internal owner = makeAddr("owner");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal eve = makeAddr("eve");

    TesselHub internal hub;
    TesselRouter internal router;
    MockERC20 internal tA;
    MockERC20 internal tB;
    MockERC20 internal tC;

    function _params() internal pure returns (VolatilityFee.Params memory) {
        return VolatilityFee.Params({
            baseFactor: 5_000,
            filterPeriod: 30,
            decayPeriod: 600,
            reductionFactor: 5_000,
            variableFeeControl: 40_000,
            maxVolatilityAccumulator: 350_000
        });
    }

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        BinPoolDeployer bd = new BinPoolDeployer();
        RangePoolDeployer rd = new RangePoolDeployer();
        hub = new TesselHub(owner, treasury, 2_000, bd, rd);
        bd.setHub(address(hub));
        rd.setHub(address(hub));
        router = new TesselRouter(hub);
        vm.startPrank(owner);
        hub.setBinPreset(STEP, _params(), true);
        hub.setRangePreset(1, TesselHub.RangePreset({baseFee: 3_000, startFee: 50_000, decaySeconds: 3_600, enabled: true}));
        vm.stopPrank();
        tA = new MockERC20("Token A", "A", 18);
        tB = new MockERC20("Token B", "B", 18);
        tC = new MockERC20("Token C", "C", 18);
    }

    function _fund(address who, MockERC20 t, uint256 amt, address spender) internal {
        t.mint(who, amt);
        vm.prank(who);
        t.approve(spender, type(uint256).max);
    }

    /// @dev Bin pool with Y in 5 bins below, both in the active bin, X in 5 bins above.
    function _seedBinPool(TesselBinPool pool, address lp, uint256 perBin) internal {
        MockERC20 x = MockERC20(address(pool.tokenX()));
        MockERC20 y = MockERC20(address(pool.tokenY()));
        _fund(lp, x, perBin * 20, address(pool));
        _fund(lp, y, perBin * 20, address(pool));
        uint24 a = pool.activeId();
        uint24[] memory ids = new uint24[](11);
        uint256[] memory ax = new uint256[](11);
        uint256[] memory ay = new uint256[](11);
        uint256[] memory mins = new uint256[](11);
        for (uint256 i; i < 11; ++i) {
            uint24 id = a - 5 + uint24(i);
            ids[i] = id;
            if (id > a) ax[i] = perBin;
            else if (id < a) ay[i] = perBin;
            else (ax[i], ay[i]) = (perBin / 2, perBin / 2);
        }
        vm.prank(lp);
        pool.addLiquidity(
            TesselBinPool.AddParams({
                ids: ids,
                amountsX: ax,
                amountsY: ay,
                minShares: mins,
                expectedActiveId: a,
                idSlippage: 0,
                to: lp,
                deadline: block.timestamp
            })
        );
    }

    function _one(uint24 id, uint256 x, uint256 y) internal pure returns (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) {
        ids = new uint24[](1);
        ax = new uint256[](1);
        ay = new uint256[](1);
        mins = new uint256[](1);
        ids[0] = id;
        ax[0] = x;
        ay[0] = y;
    }

    function _addOne(TesselBinPool pool, address lp, uint24 id, uint256 x, uint256 y) internal returns (uint256 shares) {
        (uint24[] memory ids, uint256[] memory ax, uint256[] memory ay, uint256[] memory mins) = _one(id, x, y);
        uint24 active = pool.activeId();
        vm.prank(lp);
        (,, uint256[] memory s) =
            pool.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, active, 0, lp, block.timestamp));
        return s[0];
    }

    function _sorted() internal view returns (MockERC20 x, MockERC20 y) {
        (address a, address b) = hub.sortTokens(address(tA), address(tB));
        return (MockERC20(a), MockERC20(b));
    }

    function _balanceOf(IERC20 t, address a) internal view returns (uint256) {
        return t.balanceOf(a);
    }
}
