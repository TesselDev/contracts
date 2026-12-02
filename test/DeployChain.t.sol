// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {DeployChain} from "../script/DeployChain.s.sol";
import {ChainGuard} from "../script/ChainGuard.sol";
import {BinMath} from "../src/libraries/BinMath.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselEthRouter} from "../src/TesselEthRouter.sol";

contract TokenStub {
    string public symbol;
    uint8 public decimals;
    uint256 public totalSupply;

    constructor(string memory s, uint8 d) {
        symbol = s;
        decimals = d;
    }

    function setSupply(uint256 s) external {
        totalSupply = s;
    }
}

contract GuardHarness {
    function check(uint256 id) external view returns (ChainGuard.Tokens memory) {
        return ChainGuard.check(id);
    }
}

/// DeployChain must stop before it sends anything unless the pinned tokens of the chain answer as the real ones.
contract DeployChainTest is Test {
    GuardHarness g;
    string constant OUT = "./deployments/test-chain.json";
    uint256[18] ids =
        [uint256(99901), 99801, 42161, 421614, 8453, 84532, 999, 998, 10, 11155420, 137, 80002, 43114, 43113, 1, 11155111, 56, 97];

    function setUp() public {
        g = new GuardHarness();
    }

    function _real(uint256 id) internal returns (ChainGuard.Tokens memory t) {
        vm.chainId(id);
        t = ChainGuard.tokens(id);
        deployCodeTo("DeployChain.t.sol:TokenStub", abi.encode(t.wrappedSymbol, uint8(18)), t.wrapped);
        deployCodeTo("DeployChain.t.sol:TokenStub", abi.encode(t.dollarSymbol, t.dollarDecimals), t.dollar);
        TokenStub(t.wrapped).setSupply(100 ether);
        vm.deal(t.wrapped, 100 ether);
    }

    function test_pinnedTokensPass() public {
        for (uint256 i; i < ids.length; ++i) {
            ChainGuard.Tokens memory want = _real(ids[i]);
            ChainGuard.Tokens memory got = g.check(ids[i]);
            assertEq(got.wrapped, want.wrapped);
            assertEq(got.dollar, want.dollar);
        }
    }

    /// The pinned addresses, written out once more so a typo in ChainGuard shows up here (values from DECISIONS.md).
    function test_pinnedAddresses() public pure {
        _is(99901, 0xbA876237B0F021A6c6D852d6c26E107997cC5E81, "WHYPE", 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65);
        _is(99801, 0xCD57F65c2B0e5881CFC2E609F7CD53b746E1F234, "WHYPE", 0x7D29d8047B905000459c0E80c34a26CeedcB47b2);
        _is(42161, 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1, "WETH", 0xaf88d065e77c8cC2239327C5EDb3A432268e5831);
        _is(421614, 0x980B62Da83eFf3D4576C647993b0c1D7faf17c73, "WETH", 0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d);
        _is(8453, 0x4200000000000000000000000000000000000006, "WETH", 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
        _is(84532, 0x4200000000000000000000000000000000000006, "WETH", 0x036CbD53842c5426634e7929541eC2318f3dCF7e);
        _is(999, 0x5555555555555555555555555555555555555555, "WHYPE", 0xb88339CB7199b77E23DB6E890353E22632Ba630f);
        _is(998, 0x5555555555555555555555555555555555555555, "WHYPE", 0x2B3370eE501B4a559b57D449569354196457D8Ab);
        _is(10, 0x4200000000000000000000000000000000000006, "WETH", 0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85);
        _is(11155420, 0x4200000000000000000000000000000000000006, "WETH", 0x5fd84259d66Cd46123540766Be93DFE6D43130D7);
        _is(137, 0x0d500B1d8E8eF31E21C99d1Db9A6444d3ADf1270, "WPOL", 0x3c499c542cEF5E3811e1192ce70d8cC03d5c3359);
        _is(80002, 0x360ad4f9a9A8EFe9A8DCB5f461c4Cc1047E1Dcf9, "WPOL", 0x41E94Eb019C0762f9Bfcf9Fb1E58725BfB0e7582);
        _is(43114, 0xB31f66AA3C1e785363F0875A1B74E27b85FD66c7, "WAVAX", 0xB97EF9Ef8734C71904D8002F8b6Bc66Dd9c48a6E);
        _is(43113, 0xd00ae08403B9bbb9124bB305C09058E32C39A48c, "WAVAX", 0x5425890298aed601595a70AB815c96711a31Bc65);
        _is(1, 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2, "WETH", 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48);
        _is(11155111, 0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14, "WETH", 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238);
        _is(56, 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c, "WBNB", 0x55d398326f99059fF775485246999027B3197955);
        _is(97, 0xae13d989daC2f0dEbFf460aC112a837C89BAa7cd, "WBNB", 0x337610d27c682E347C9cD60BD4b3b107C9d34dDd);
    }

    function _is(uint256 id, address wrapped, string memory sym, address dollar) internal pure {
        ChainGuard.Tokens memory t = ChainGuard.tokens(id);
        assertEq(t.wrapped, wrapped);
        assertEq(t.wrappedSymbol, sym);
        assertEq(t.dollar, dollar);
        bool bnb = id == 56 || id == 97; // Binance-Peg USDT, 18 decimals; Circle USDC (6) everywhere else
        assertEq(t.dollarSymbol, bnb ? "USDT" : "USDC");
        assertEq(t.dollarDecimals, bnb ? 18 : 6);
    }

    /// Every mainnet needs the owner's order; every testnet in the table does not.
    function test_mainnetFlags() public pure {
        uint256[9] memory mains = [uint256(99901), 42161, 8453, 999, 10, 137, 43114, 1, 56];
        for (uint256 i; i < mains.length; ++i) assertTrue(ChainGuard.isMainnet(mains[i]));
        uint256[9] memory tests = [uint256(99801), 421614, 84532, 998, 11155420, 80002, 43113, 11155111, 97];
        for (uint256 i; i < tests.length; ++i) assertTrue(ChainGuard.isSupported(tests[i]) && !ChainGuard.isMainnet(tests[i]));
    }

    function test_refusesOtherChains() public {
        for (uint256 i; i < 4; ++i) {
            uint256 id = [uint256(4663), 46630, 31337, 5][i]; // 5: Goerli, retired
            vm.expectRevert(abi.encodeWithSelector(ChainGuard.NotSupported.selector, id));
            g.check(id);
        }
    }

    function test_refusesMissingCode() public {
        vm.expectRevert(abi.encodeWithSelector(ChainGuard.NoCode.selector, "WETH", ChainGuard.tokens(42161).wrapped));
        g.check(42161);
        ChainGuard.Tokens memory t = ChainGuard.tokens(421614);
        deployCodeTo("DeployChain.t.sol:TokenStub", abi.encode("WETH", uint8(18)), t.wrapped);
        vm.expectRevert(abi.encodeWithSelector(ChainGuard.NoCode.selector, "USDC", t.dollar));
        g.check(421614);
    }

    function test_refusesWrongMetadata() public {
        ChainGuard.Tokens memory t = _real(42161);
        deployCodeTo("DeployChain.t.sol:TokenStub", abi.encode("USDC", uint8(18)), t.dollar); // 18-decimal look-alike
        vm.expectRevert(abi.encodeWithSelector(ChainGuard.WrongMetadata.selector, "USDC"));
        g.check(42161);
        t = _real(99901);
        deployCodeTo("DeployChain.t.sol:TokenStub", abi.encode("Wrapped HYPE", uint8(18)), t.wrapped);
        vm.expectRevert(abi.encodeWithSelector(ChainGuard.WrongMetadata.selector, "WHYPE"));
        g.check(99901);
        t = _real(56);
        deployCodeTo("DeployChain.t.sol:TokenStub", abi.encode("USDT", uint8(6)), t.dollar); // 6-decimal look-alike on BSC
        vm.expectRevert(abi.encodeWithSelector(ChainGuard.WrongMetadata.selector, "USDT"));
        g.check(56);
    }

    function test_refusesUnbackedWrapper() public {
        ChainGuard.Tokens memory t = _real(42161);
        vm.deal(t.wrapped, 99.8 ether); // 0.2% short
        vm.expectRevert(abi.encodeWithSelector(ChainGuard.NotBacked.selector, 99.8 ether, 100 ether));
        g.check(42161);
        vm.deal(t.wrapped, 0);
        vm.expectRevert(abi.encodeWithSelector(ChainGuard.NotBacked.selector, 0, 100 ether));
        g.check(42161);
    }

    /// Base Sepolia's WETH held 0.013% less than its supply when checked: up to 0.1% short still passes.
    function test_acceptsSmallShortfall() public {
        ChainGuard.Tokens memory t = _real(84532);
        vm.deal(t.wrapped, 99.9 ether);
        g.check(84532);
    }

    function _cfg(uint256 nativeUsd, bool order, string memory out) internal pure returns (DeployChain.Config memory) {
        return DeployChain.Config(address(0xfee), address(0), 2_000, nativeUsd, order, out);
    }

    function test_mainnetNeedsOrder() public {
        for (uint256 i; i < 2; ++i) {
            _real([uint256(99901), 42161][i]);
            DeployChain d = new DeployChain();
            vm.expectRevert(bytes("mainnet needs I_UNDERSTAND_MAINNET=yes"));
            d.deployWith(_cfg(0, false, OUT));
        }
    }

    function test_refusesOtherChainRun() public {
        vm.chainId(46630);
        DeployChain d = new DeployChain();
        vm.expectRevert(bytes("chain not in ChainGuard"));
        d.deployWith(_cfg(0, false, OUT));
    }

    /// Full testnet runs with stubs at the pinned addresses: hub, router, native router on the wrapper, empty bin pool at
    /// the bin of the given price, and the deployment file. On Elysium testnet USDC sorts first; on Arbitrum Sepolia too.
    function test_testnetRuns() public {
        _run(99801, "WHYPE", 6_242_000_000, false); // HYPE 62.42
        _run(421614, "WETH", 300_000_000_000, false); // ETH 3,000
        _run(80002, "WPOL", 7_527_400, false); // POL 0.075
        _run(43113, "WAVAX", 643_248_331, false); // AVAX 6.43
        _run(998, "WHYPE", 6_242_000_000, false);
        _run(11155111, "WETH", 165_021_000_000, false); // ETH 1,650.21
        _run(97, "WBNB", 55_206_000_000, false); // BNB 552.06, USDT with 18 decimals
    }

    /// Ethereum and BNB Chain with the owner's order: the dollar token sorts first on both.
    function test_ethereumAndBnbRuns() public {
        _run(1, "WETH", 165_021_000_000, true);
        _run(56, "WBNB", 55_206_000_000, true);
    }

    /// Arbitrum One with the owner's order: WETH sorts before USDC there, so the pool is WETH (X) / USDC (Y).
    function test_arbitrumOneRun() public {
        _run(42161, "WETH", 300_000_000_000, true);
    }

    function _run(uint256 id, string memory sym, uint256 price8, bool order) internal {
        ChainGuard.Tokens memory t = _real(id);
        string memory out = string.concat("./deployments/test-chain-", vm.toString(id), ".json");
        DeployChain d = new DeployChain();
        d.deployWith(_cfg(price8, order, out));
        string memory j = vm.readFile(out);
        vm.removeFile(out);

        assertEq(vm.parseJsonUint(j, ".chainId"), id);
        assertEq(vm.parseJsonAddress(j, string.concat(".", sym)), t.wrapped);
        assertEq(vm.parseJsonAddress(j, ".wrappedNative"), t.wrapped);
        assertEq(vm.parseJsonAddress(j, string.concat(".", t.dollarSymbol)), t.dollar);
        TesselHub hub = TesselHub(vm.parseJsonAddress(j, ".hub"));
        assertEq(address(TesselEthRouter(payable(vm.parseJsonAddress(j, ".ethRouter"))).weth()), t.wrapped);
        TesselBinPool bin = TesselBinPool(vm.parseJsonAddress(j, string.concat(".bin", sym, t.dollarSymbol)));
        bool wrappedIsX = t.wrapped < t.dollar;
        assertEq(wrappedIsX ? hub.getBinPool(t.wrapped, t.dollar, 25) : hub.getBinPool(t.dollar, t.wrapped, 25), address(bin));
        assertEq(address(bin.tokenX()), wrappedIsX ? t.wrapped : t.dollar);
        // Pool price (Y per X, raw units) scaled by 1e28. Wrapped is X: dollar units per wei = price8 * 10^(dec-26).
        // Dollar is X: wei per dollar unit = 10^(26-dec) / price8.
        uint256 p = Math.mulDiv(BinMath.getPrice(bin.activeId(), 25), 1e28, BinMath.Q128);
        uint256 dec = t.dollarDecimals;
        assertApproxEqRel(p, wrappedIsX ? price8 * 10 ** (dec + 2) : 10 ** (54 - dec) / price8, 0.00126e18);
    }

    /// Same price, either token order and either dollar decimals (6 or 18): the two bins mirror around ID_OFFSET, and the
    /// dollar-first bin prices 1 dollar unit at 10^(26-dec) / price wei of the wrapped coin.
    function testFuzz_binForBothOrders(uint256 price8, bool eighteen) public {
        price8 = bound(price8, 1e4, 100_000e8);
        uint256 dec = eighteen ? 18 : 6;
        DeployChain d = new DeployChain();
        uint24 a = d.binFor(address(1), address(2), uint8(dec), price8); // wrapped sorts first
        uint24 b = d.binFor(address(2), address(1), uint8(dec), price8); // dollar sorts first
        assertEq(uint256(a) + b, 2 * uint256(BinMath.ID_OFFSET));
        uint256 got = Math.mulDiv(BinMath.getPrice(b, 25), 1e20, BinMath.Q128); // scaled by 1e20
        assertApproxEqRel(got, 10 ** (46 - dec) / price8, 0.00126e18);
    }
}
