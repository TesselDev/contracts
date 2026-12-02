// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {DeployBase} from "./DeployBase.sol";
import {TesselCredit} from "../src/TesselCredit.sol";
import {MainnetGuard} from "./MainnetGuard.sol";

/// @notice Testnet (46630), mainnet (4663) and mainnet-fork rehearsals. Run through `pnpm deploy:contracts`
/// (scripts/deploy.mjs), which passes the deployer key on the command line and syncs the web app afterwards.
///
/// Env:
///   FEE_RECIPIENT    required. Receives the protocol share of fees and x402 payments (a Safe on mainnet).
///   HUB_OWNER        optional, default the deployer. When set, ownership of the hub and credit is offered to it (Ownable2Step); it must
///                    call acceptOwnership() (the Safe does this on mainnet).
///   PROTOCOL_SHARE   optional, bps of each fee, default 2000 (docs/DECISIONS.md item 4).
///   TEST_MARKET      "true" on testnet: deploy test WETH/USDG/TSLA (faucet) and seed three pools.
///   USDG, WETH       real token addresses to record (testnet without TEST_MARKET). On 4663 both default to the real
///                    ones and anything else is refused (MainnetGuard), as is an ETH_USD_FEED other than Chainlink's.
///                    On 4663 the script also creates the WETH/USDG bin pool (step 25) at the bin of the feed price.
///   PRIVATE_POOLS    "true" to deploy the USDG private withdraw pools without a test market; MAX_PRIVATE_DEPOSITS
///                    caps each (default 100 then, 65,536 with a test market). Their owner is HUB_OWNER.
///   I_UNDERSTAND_MAINNET  must be "yes" on chain 4663 (the fork rehearsal sets it; real mainnet needs the owner's order).
///   DEPLOY_OUT       output file, default deployments/<chainId>.json.
contract Deploy is DeployBase {
    function run() external {
        require(block.chainid == 46630 || block.chainid == 4663, "testnet or mainnet only; use DeployLocal on anvil");
        if (block.chainid == 4663) require(_eq(vm.envOr("I_UNDERSTAND_MAINNET", string("")), "yes"), "mainnet needs I_UNDERSTAND_MAINNET=yes");

        address feeRecipient = vm.envAddress("FEE_RECIPIENT");
        uint16 share = uint16(vm.envOr("PROTOCOL_SHARE", uint256(2_000)));
        bool testMarket = vm.envOr("TEST_MARKET", false);
        require(!(testMarket && block.chainid == 4663), "no test market on mainnet");

        address usdg = vm.envOr("USDG", block.chainid == 4663 ? MainnetGuard.USDG : address(0));
        address weth = vm.envOr("WETH", block.chainid == 4663 ? MainnetGuard.WETH : address(0));
        uint256 ethPrice;
        if (block.chainid == 4663) ethPrice = checkMainnet(usdg, weth, vm.envOr("ETH_USD_FEED", MainnetGuard.ETH_USD));

        uint256 startBlock = block.number;
        vm.startBroadcast();
        (, address me,) = vm.readCallers();
        address owner = vm.envOr("HUB_OWNER", me);

        Core memory c = _core(me, feeRecipient, share);
        Market memory m;
        if (testMarket) {
            m = _testMarket(c.hub, me);
        } else {
            (m.usdg, m.weth) = (usdg, weth);
        }
        if (block.chainid == 4663) m.bin = c.hub.createBinPool(weth, usdg, 25, MainnetGuard.wethUsdgBin(ethPrice, 25));
        Periphery memory p = _periphery(c.hub, m, feeRecipient, me);
        // Private withdraw pools: on with a test market, or PRIVATE_POOLS=true (mainnet: small MAX_PRIVATE_DEPOSITS).
        if (m.usdg != address(0) && (testMarket || vm.envOr("PRIVATE_POOLS", false))) {
            p.shielded = _shielded(m.usdg, owner, vm.envOr("MAX_PRIVATE_DEPOSITS", uint256(testMarket ? 65_536 : 100)));
        }
        if (owner != me) {
            c.hub.transferOwnership(owner);
            if (p.credit != address(0)) TesselCredit(p.credit).transferOwnership(owner);
        }
        vm.stopBroadcast();

        string memory out = vm.envOr("DEPLOY_OUT", string.concat("./deployments/", vm.toString(block.chainid), ".json"));
        _write(out, startBlock, c, p, m);
    }

    /// Reverts unless these are the real contracts on 4663. Returns ETH/USD with 8 decimals.
    function checkMainnet(address usdg, address weth, address feed) public view returns (uint256) {
        require(block.chainid == 4663, "mainnet only");
        MainnetGuard.token("USDG", usdg, MainnetGuard.USDG, 6);
        MainnetGuard.token("WETH", weth, MainnetGuard.WETH, 18);
        return MainnetGuard.ethUsd(feed);
    }

    function _eq(string memory a, string memory b) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
