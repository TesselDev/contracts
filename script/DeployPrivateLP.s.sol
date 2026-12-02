// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselPrivateLP, ITransactVerifier, IV3SwapRouterLike, IWETHLike, INonfungiblePositionManagerLike} from "../src/privacy/TesselPrivateLP.sol";
import {TransactVerifier} from "../src/privacy/TransactVerifier.sol";
import {PoseidonDeployer} from "./PoseidonDeployer.sol";
import {MainnetGuard} from "./MainnetGuard.sol";

/// @notice Dark Pool (TesselPrivateLP) on the hub of anvil (after DeployLocal), testnet 46630 or mainnet 4663, USDG and WETH.
/// The verifier comes from contracts/src/privacy/TransactVerifier.sol: only deploy 4663 once it holds the ceremony key
/// (docs/CEREMONY-DARK-POOL.md). 4663 needs I_UNDERSTAND_MAINNET=yes, CAP_USDG, CAP_WETH and OWNER; Uniswap and native ETH on.
/// anvil: no cap, anvil's public deployer key by default. 46630: deposit caps (100,000 USDG, 50 WETH) so the cap path is
/// exercised; sender from forge. Writes deployments/private-lp-<chainId>.json. On 46630 `block.number`
/// is the L1 block: set `startBlock` to the L2 block of the first receipt afterwards (as scripts/deploy.mjs does).
contract DeployPrivateLP is Script {
    /// Uniswap v3 SwapRouter02 on Robinhood Chain (sdk/src/uniswap.ts UNISWAP_V3[4663].router).
    address internal constant UNISWAP_4663 = 0xCaf681a66D020601342297493863E78C959E5cb2;
    /// Uniswap v3 NonfungiblePositionManager on 4663 (sdk-core ROBINHOOD_ADDRESSES; factory and WETH9 read on chain 2026-11-28).
    address internal constant UNISWAP_NPM_4663 = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;

    function run() external {
        uint256 id_ = block.chainid;
        bool local = id_ == 31337;
        bool mainnet = id_ == 4663;
        require(local || id_ == 46630 || mainnet, "anvil, 46630 or 4663 only");
        if (mainnet) require(keccak256(bytes(vm.envOr("I_UNDERSTAND_MAINNET", string("")))) == keccak256("yes"), "mainnet needs I_UNDERSTAND_MAINNET=yes");
        string memory id = vm.toString(id_);
        string memory d = vm.readFile(string.concat("./deployments/", id, ".json"));
        address hub = vm.parseJsonAddress(d, ".hub");
        address usdg = vm.parseJsonAddress(d, ".USDG");
        address weth = vm.parseJsonAddress(d, ".WETH");
        address router = vm.parseJsonAddress(d, ".router");
        if (mainnet) {
            MainnetGuard.token("USDG", usdg, MainnetGuard.USDG, 6);
            MainnetGuard.token("WETH", weth, MainnetGuard.WETH, 18);
        }
        // Uniswap v3 SwapRouter02 for private swaps (0 = Tessel pools only). 46630 has none.
        address uniswap = mainnet ? UNISWAP_4663 : vm.envOr("UNISWAP_ROUTER", address(0));
        // Uniswap v3 positions (0 = off). 46630 has none.
        address npm = mainnet ? UNISWAP_NPM_4663 : vm.envOr("UNISWAP_NPM", address(0));
        // Reuse a deployed TransactVerifier (same circuit and ceremony key) instead of deploying a new one.
        address verifierAddr = vm.envOr("VERIFIER", address(0));
        // Native ETH in and out needs a WETH that wraps; 46630's mock cannot.
        address ethWeth = local || mainnet ? weth : address(0);
        // Caps: what the contract may hold per token (owner can change them later; 0 = none). Required on 4663.
        uint256 capUsdg = mainnet ? vm.envUint("CAP_USDG") : (local ? 0 : 100_000e6);
        uint256 capWeth = mainnet ? vm.envUint("CAP_WETH") : (local ? 0 : 50 ether);
        // Final owner (pause, tokens, caps). 4663: the hub owner, who then calls acceptOwnership (Ownable2Step).
        address finalOwner = mainnet ? vm.envAddress("OWNER") : address(0);
        uint256 startBlock = block.number;

        // anvil: its public test key by default; 46630 and 4663: the sender from forge (--account / --private-key).
        if (local) vm.startBroadcast(vm.envOr("PRIVATE_KEY", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80)));
        else vm.startBroadcast();
        (, address me,) = vm.readCallers();
        PoseidonDeployer.ensure(vm, vm.projectRoot());
        TesselPrivateLP lp = new TesselPrivateLP(
            ITransactVerifier(verifierAddr != address(0) ? verifierAddr : address(new TransactVerifier())),
            TesselHub(hub),
            me,
            TesselRouter(router),
            IV3SwapRouterLike(uniswap),
            IWETHLike(ethWeth),
            INonfungiblePositionManagerLike(npm)
        );
        lp.setToken(usdg, true, capUsdg);
        lp.setToken(weth, true, capWeth);
        if (finalOwner != address(0) && finalOwner != me) lp.transferOwnership(finalOwner);
        vm.stopBroadcast();

        string memory o = "privateLp";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "startBlock", startBlock);
        vm.serializeAddress(o, "vaultImplementation", lp.vaultImplementation());
        string memory json = vm.serializeAddress(o, "privateLp", address(lp));
        vm.writeJson(json, string.concat("./deployments/private-lp-", id, ".json"));
    }
}
