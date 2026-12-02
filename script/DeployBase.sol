// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {LocalToken, LocalUSDG, LocalWETH} from "../src/mocks/LocalTokens.sol";
import {TesselCharters} from "../src/TesselCharters.sol";
import {TesselPositions} from "../src/TesselPositions.sol";
import {TesselCredit, IPriceFeed} from "../src/TesselCredit.sol";
import {TestPriceFeed} from "../src/mocks/TestPriceFeed.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShieldedPool, IWithdrawVerifier} from "../src/privacy/ShieldedPool.sol";
import {WithdrawVerifier} from "../src/privacy/WithdrawVerifier.sol";
import {PoseidonDeployer} from "./PoseidonDeployer.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {BinPoolDeployer, RangePoolDeployer} from "../src/PoolDeployers.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {VolatilityFee} from "../src/libraries/VolatilityFee.sol";
import {ChainGuard} from "./ChainGuard.sol";

/// @notice Shared deploy steps for DeployLocal (anvil) and Deploy (testnet, mainnet, mainnet fork).
/// Order matters for local addresses: core, then the test market, then charters.
abstract contract DeployBase is Script {
    uint24 internal constant MID = 1 << 23;

    struct Core {
        TesselHub hub;
        TesselRouter router;
    }

    struct Market {
        address weth;
        address usdg;
        address tsla;
        address bin;
        address rangeTsla;
        address rangeWeth;
    }

    /// Hub (owned by `me` until handed over), router and the fee presets from docs/DECISIONS.md items 2–4.
    function _core(address me, address feeRecipient, uint16 protocolShare) internal returns (Core memory c) {
        BinPoolDeployer bd = new BinPoolDeployer();
        RangePoolDeployer rd = new RangePoolDeployer();
        c.hub = new TesselHub(me, feeRecipient, protocolShare, bd, rd);
        bd.setHub(address(c.hub));
        rd.setHub(address(c.hub));
        c.router = new TesselRouter(c.hub);
        c.hub.setBinPreset(
            25,
            VolatilityFee.Params({
                baseFactor: 5_000,
                filterPeriod: 30,
                decayPeriod: 600,
                reductionFactor: 5_000,
                variableFeeControl: 40_000,
                maxVolatilityAccumulator: 350_000
            }),
            true
        );
        c.hub.setRangePreset(1, TesselHub.RangePreset({baseFee: 3_000, startFee: 50_000, decaySeconds: 3_600, enabled: true}));
    }

    /// Test tokens (anyone can call `faucet()`; USDG supports EIP-3009 with the mainnet domain) and three seeded pools:
    /// WETH/USDG bins near 3,000, TSLA/USDG range 352–448, WETH/USDG range 2,700–3,300. Never on mainnet.
    function _testMarket(TesselHub hub, address me) internal returns (Market memory m) {
        require(!_realMoneyChain(), "no test tokens on mainnet");
        LocalWETH weth = new LocalWETH(me, 10_000 ether);
        LocalUSDG usdg = new LocalUSDG(me, 100_000_000e6);
        LocalToken tsla = new LocalToken("Local TSLA", "TSLA", 18, me, 100_000 ether);
        (m.weth, m.usdg, m.tsla) = (address(weth), address(usdg), address(tsla));

        TesselBinPool bin = TesselBinPool(hub.createBinPool(address(weth), address(usdg), 25, MID));
        bool wethIsX = address(bin.tokenX()) == address(weth);
        uint24 active = wethIsX ? MID - 7_859 : MID + 7_859; // ln(3000e6/1e18) / ln(1.0025) = -7859.5
        weth.approve(address(bin), type(uint256).max);
        usdg.approve(address(bin), type(uint256).max);
        _seedBins(bin, active, wethIsX, me);
        m.bin = address(bin);

        TesselRangePool range = TesselRangePool(
            address(tsla) < address(usdg)
                ? hub.createRangePool(address(tsla), address(usdg), _sqrtX96(352e6, 1e18), _sqrtX96(448e6, 1e18), _sqrtX96(400e6, 1e18), 1)
                : hub.createRangePool(address(tsla), address(usdg), _sqrtX96(1e18, 448e6), _sqrtX96(1e18, 352e6), _sqrtX96(1e18, 400e6), 1)
        );
        tsla.approve(address(range), type(uint256).max);
        usdg.approve(address(range), type(uint256).max);
        (uint256 a0, uint256 a1) = range.amountsForLiquidity(1e15);
        uint256 tslaPer = address(range.token0()) == address(tsla) ? a0 : a1;
        range.mint((1e15 * 2_000 ether) / tslaPer, type(uint256).max, type(uint256).max, me, block.timestamp + 1 hours);
        m.rangeTsla = address(range);

        bool wethFirst = address(weth) < address(usdg);
        TesselRangePool range2 = TesselRangePool(
            wethFirst
                ? hub.createRangePool(address(weth), address(usdg), _sqrtX96(2_700e6, 1e18), _sqrtX96(3_300e6, 1e18), _sqrtX96(3_000e6, 1e18), 1)
                : hub.createRangePool(address(weth), address(usdg), _sqrtX96(1e18, 3_300e6), _sqrtX96(1e18, 2_700e6), _sqrtX96(1e18, 3_000e6), 1)
        );
        weth.approve(address(range2), type(uint256).max);
        usdg.approve(address(range2), type(uint256).max);
        (uint256 b0, uint256 b1) = range2.amountsForLiquidity(1e15);
        uint256 wethPer = wethFirst ? b0 : b1;
        range2.mint((1e15 * 40 ether) / wethPer, type(uint256).max, type(uint256).max, me, block.timestamp + 1 hours);
        m.rangeWeth = address(range2);
    }

    /// Writes the addresses the web app, SDK and workers read. `startBlock` is where log scans begin.
    /// Contracts built on the core: one entry per optional module; zero addresses are left out of the file.
    struct Periphery {
        address charters;
        address positions;
        address credit;
        address wethFeed; // test feed (testnet and local only)
        address[3] shielded; // private withdraw pools: 10, 100, 1,000 USDG
    }

    /// Fixed-amount private withdraw pools for USDG (phase 5, site flag off by default). PoseidonT3 must sit at its
    /// CREATE2 address first. `maxDeposits` caps each pool while it is new (docs/DECISIONS.md).
    function _shielded(address usdg, address owner, uint256 maxDeposits) internal returns (address[3] memory pools) {
        PoseidonDeployer.ensure(vm, vm.projectRoot());
        IWithdrawVerifier verifier = IWithdrawVerifier(address(new WithdrawVerifier()));
        uint256[3] memory amounts = [uint256(10e6), 100e6, 1_000e6];
        for (uint256 i; i < 3; ++i) {
            pools[i] = address(new ShieldedPool(IERC20(usdg), amounts[i], verifier, maxDeposits, owner));
        }
    }

    /// Charters, position NFTs and, when USDG is known, credit. With a test market, credit gets a test WETH feed
    /// (USD 3,000, settable by the deployer) and lists the WETH/USDG range pool. On mainnet the owner lists markets
    /// with real feeds after deploy (docs/DEPLOY-MAINNET.md).
    function _periphery(TesselHub hub, Market memory m, address treasury, address me) internal returns (Periphery memory p) {
        p.charters = address(new TesselCharters(hub));
        p.positions = address(new TesselPositions(hub));
        if (m.usdg == address(0)) return p;
        TesselCredit credit = new TesselCredit(me, IERC20(m.usdg), hub, treasury);
        p.credit = address(credit);
        if (m.rangeWeth != address(0)) {
            require(!_realMoneyChain(), "no test feed on mainnet");
            TestPriceFeed feed = new TestPriceFeed(8, 3_000e8);
            p.wethFeed = address(feed);
            bool wethIs0 = m.weth < m.usdg;
            credit.listMarket(
                m.rangeWeth,
                wethIs0 ? IPriceFeed(address(feed)) : IPriceFeed(address(0)),
                wethIs0 ? IPriceFeed(address(0)) : IPriceFeed(address(feed)),
                5_000,
                12_500,
                3 days,
                250_000e6
            );
            credit.setDepositCap(1_000_000e6);
        }
    }

    /// Chains where tokens are real money: Robinhood Chain 4663 and the extra mainnets in ChainGuard (web/lib/chains.ts,
    /// `mainnet: true`). Test tokens, test feeds and the faucet never go there.
    function _realMoneyChain() internal view returns (bool) {
        return block.chainid == 4663 || ChainGuard.isMainnet(block.chainid);
    }

    function _write(string memory path, uint256 startBlock, Core memory c, Periphery memory p, Market memory m) internal {
        string memory o = "deploy";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "startBlock", startBlock);
        vm.serializeAddress(o, "hub", address(c.hub));
        vm.serializeAddress(o, "router", address(c.router));
        if (m.tsla != address(0)) {
            vm.serializeAddress(o, "TSLA", m.tsla);
            vm.serializeAddress(o, "rangeTslaUsdg", m.rangeTsla);
            vm.serializeAddress(o, "rangeWethUsdg", m.rangeWeth);
        }
        if (m.bin != address(0)) vm.serializeAddress(o, "binWethUsdg", m.bin);
        if (m.weth != address(0)) vm.serializeAddress(o, "WETH", m.weth);
        if (m.usdg != address(0)) vm.serializeAddress(o, "USDG", m.usdg);
        if (p.positions != address(0)) vm.serializeAddress(o, "positions", p.positions);
        if (p.credit != address(0)) vm.serializeAddress(o, "credit", p.credit);
        if (p.wethFeed != address(0)) vm.serializeAddress(o, "wethFeed", p.wethFeed);
        if (p.shielded[0] != address(0)) {
            vm.serializeAddress(o, "ShieldedPool_USDG_10", p.shielded[0]);
            vm.serializeAddress(o, "ShieldedPool_USDG_100", p.shielded[1]);
            vm.serializeAddress(o, "ShieldedPool_USDG_1000", p.shielded[2]);
        }
        string memory json = vm.serializeAddress(o, "charters", p.charters);
        vm.writeJson(json, path);
        console2.log("hub", address(c.hub));
        console2.log("router", address(c.router));
        console2.log("charters", p.charters);
        console2.log("positions", p.positions);
        console2.log("credit", p.credit);
        console2.log("written", path);
    }

    function _seedBins(TesselBinPool bin, uint24 active, bool wethIsX, address me) internal {
        uint256 n = 21;
        uint24[] memory ids = new uint24[](n);
        uint256[] memory ax = new uint256[](n);
        uint256[] memory ay = new uint256[](n);
        uint256[] memory mins = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            uint24 id = active - 10 + uint24(i);
            ids[i] = id;
            // curve shape: more liquidity near the active bin
            uint256 w = 11 - (i > 10 ? i - 10 : 10 - i);
            uint256 wethAmt = w * 1 ether;
            uint256 usdgAmt = w * 3_000e6;
            uint256 xAmt = wethIsX ? wethAmt : usdgAmt;
            uint256 yAmt = wethIsX ? usdgAmt : wethAmt;
            if (id > active) ax[i] = xAmt;
            else if (id < active) ay[i] = yAmt;
            else (ax[i], ay[i]) = (xAmt / 2, yAmt / 2);
        }
        bin.addLiquidity(TesselBinPool.AddParams(ids, ax, ay, mins, active, 0, me, block.timestamp + 1 hours));
    }

    function _sqrtX96(uint256 amount1, uint256 amount0) internal pure returns (uint160) {
        return uint160(_sqrt((amount1 << 192) / amount0)); // sqrt(amount1/amount0) * 2^96
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }
}
