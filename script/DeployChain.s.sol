// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/Script.sol";
import {DeployBase} from "./DeployBase.sol";
import {ChainGuard} from "./ChainGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TesselCharters} from "../src/TesselCharters.sol";
import {TesselPositions} from "../src/TesselPositions.sol";
import {TesselEthRouter, IWETH} from "../src/TesselEthRouter.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {BinMath} from "../src/libraries/BinMath.sol";

/// @notice Extra chains (not Robinhood Chain), each with a testnet: Kinetiq's Elysium, Arbitrum, Base, HyperEVM, OP Mainnet,
/// Polygon PoS, Avalanche C-Chain, Ethereum and BNB Chain (ids and tokens in ChainGuard). Run through `pnpm deploy:contracts` (scripts/deploy.mjs picks this script by chain id). Pools, swaps and
/// positions only: credit, locks, burn, x402, private withdraw and the Dark Pool stay on Robinhood Chain
/// (docs/DECISIONS.md "Multi-chain foundation").
///
/// Tokens are not taken from env: the wrapped native coin and the dollar token are pinned per chain in ChainGuard and checked before
/// anything is sent. No test tokens, test feeds or faucet on any of these chains.
///
/// Env:
///   FEE_RECIPIENT  required. Receives the protocol share of fees (a Safe on mainnet).
///   HUB_OWNER      optional, default the deployer. Ownership of the hub is offered to it (Ownable2Step).
///   PROTOCOL_SHARE optional, bps of each fee, default 2000.
///   NATIVE_USD     optional, price of the native coin (ETH, HYPE, POL, AVAX, BNB) in USD with 8 decimals. When set, the wrapped/dollar bin
///                  pool (step 25) is created, empty, at the bin of that price. The price is the operator's: read it from
///                  the market on the day. Unset = no pool; anyone can create it on the site.
///   I_UNDERSTAND_MAINNET  must be "yes" on every mainnet in ChainGuard (the owner's order for that step).
/// HyperEVM (999, 998): five deploy transactions need more than the 3M gas of a fast block, so the deployer must use big
/// blocks first (a HyperCore user action, `evmUserModify usingBigBlocks`; see docs/DECISIONS.md).
///   DEPLOY_OUT     output file, default deployments/<chainId>.json.
contract DeployChain is DeployBase {
    struct Out {
        address ethRouter;
        address charters;
        address positions;
        address bin;
    }

    struct Config {
        address feeRecipient;
        address hubOwner; // 0 = the deployer
        uint16 protocolShare;
        uint256 nativeUsd; // 0 = no pool
        bool mainnetOrder; // I_UNDERSTAND_MAINNET=yes
        string out;
    }

    function run() external {
        deployWith(
            Config({
                feeRecipient: vm.envAddress("FEE_RECIPIENT"),
                hubOwner: vm.envOr("HUB_OWNER", address(0)),
                protocolShare: uint16(vm.envOr("PROTOCOL_SHARE", uint256(2_000))),
                nativeUsd: vm.envOr("NATIVE_USD", uint256(0)),
                mainnetOrder: keccak256(bytes(vm.envOr("I_UNDERSTAND_MAINNET", string("")))) == keccak256("yes"),
                out: vm.envOr("DEPLOY_OUT", string.concat("./deployments/", vm.toString(block.chainid), ".json"))
            })
        );
    }

    /// Everything after reading env (tests call this directly: env is shared by tests running in parallel).
    function deployWith(Config memory cfg) public {
        require(ChainGuard.isSupported(block.chainid), "chain not in ChainGuard");
        if (ChainGuard.isMainnet(block.chainid)) require(cfg.mainnetOrder, "mainnet needs I_UNDERSTAND_MAINNET=yes");
        require(cfg.feeRecipient != address(0), "FEE_RECIPIENT required");
        require(cfg.nativeUsd == 0 || (cfg.nativeUsd >= 1e4 && cfg.nativeUsd <= 100_000e8), "NATIVE_USD: 8 decimals, 0.0001 to 100,000 USD");

        ChainGuard.Tokens memory t = ChainGuard.check(block.chainid);
        Out memory o;

        uint256 startBlock = block.number; // L1 block on Nitro chains; scripts/deploy.mjs replaces it with the L2 block
        vm.startBroadcast();
        (, address me,) = vm.readCallers();
        address owner = cfg.hubOwner == address(0) ? me : cfg.hubOwner;

        Core memory c = _core(me, cfg.feeRecipient, cfg.protocolShare);
        o.ethRouter = address(new TesselEthRouter(c.router, IWETH(t.wrapped)));
        o.charters = address(new TesselCharters(c.hub));
        o.positions = address(new TesselPositions(c.hub));
        if (cfg.nativeUsd != 0) o.bin = c.hub.createBinPool(t.wrapped, t.dollar, 25, binFor(t.wrapped, t.dollar, t.dollarDecimals, cfg.nativeUsd));
        if (owner != me) c.hub.transferOwnership(owner);
        vm.stopBroadcast();

        require(address(TesselEthRouter(payable(o.ethRouter)).weth()) == t.wrapped, "read back failed");
        if (o.bin != address(0)) {
            require(address(TesselBinPool(o.bin).tokenX()) == (t.wrapped < t.dollar ? t.wrapped : t.dollar), "pool tokens");
        }
        _out(cfg.out, startBlock, c, o, t);
    }

    /// Bin nearest to `price8` (USD per native coin, 8 decimals) for a wrapped (18 decimals) / dollar (`dollarDecimals`) pool,
    /// whichever token sorts first. The hub orders tokens by address; when the dollar token sorts first the price is
    /// inverted, and the bin of 1/p is the mirror of the bin of p around ID_OFFSET.
    function binFor(address wrapped, address dollar, uint8 dollarDecimals, uint256 price8) public pure returns (uint24) {
        // Dollar units per wrapped unit (wrapped as X), as 128.128: price8 / 1e8 * 10^dollarDecimals / 1e18.
        uint256 target = Math.mulDiv(price8 * 10 ** uint256(dollarDecimals), BinMath.Q128, 1e26);
        uint24 id = _nearest(target);
        return wrapped < dollar ? id : uint24(2 * uint256(BinMath.ID_OFFSET) - id);
    }

    /// Nearest bin (in ratio) to a 128.128 price, step 25, within 27,000 bins of the middle (1.0025^27000 ≈ 1.9e29, inside the 2^±100 price range).
    function _nearest(uint256 target) internal pure returns (uint24) {
        uint24 lo = BinMath.ID_OFFSET - 27_000;
        uint24 hi = BinMath.ID_OFFSET + 27_000;
        require(BinMath.getPrice(lo, 25) <= target && target <= BinMath.getPrice(hi, 25), "price out of range");
        while (hi - lo > 1) {
            uint24 mid = uint24((uint256(lo) + hi) / 2);
            if (BinMath.getPrice(mid, 25) <= target) lo = mid;
            else hi = mid;
        }
        uint256 up = Math.mulDiv(target, 1e30, BinMath.getPrice(lo, 25));
        uint256 down = Math.mulDiv(BinMath.getPrice(hi, 25), 1e30, target);
        return up <= down ? lo : hi;
    }

    function _out(string memory path, uint256 startBlock, Core memory c, Out memory o, ChainGuard.Tokens memory t) internal {
        string memory k = "chain";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeUint(k, "startBlock", startBlock);
        vm.serializeAddress(k, "hub", address(c.hub));
        vm.serializeAddress(k, "router", address(c.router));
        vm.serializeAddress(k, "ethRouter", o.ethRouter);
        vm.serializeAddress(k, "charters", o.charters);
        vm.serializeAddress(k, "positions", o.positions);
        vm.serializeAddress(k, t.wrappedSymbol, t.wrapped);
        vm.serializeAddress(k, "wrappedNative", t.wrapped);
        if (o.bin != address(0)) vm.serializeAddress(k, string.concat("bin", t.wrappedSymbol, t.dollarSymbol), o.bin);
        string memory json = vm.serializeAddress(k, t.dollarSymbol, t.dollar);
        vm.writeJson(json, path);
        console2.log("hub", address(c.hub));
        console2.log("router", address(c.router));
        console2.log("ethRouter", o.ethRouter);
        console2.log("written", path);
    }
}
