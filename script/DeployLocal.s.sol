// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {DeployBase} from "./DeployBase.sol";

/// @notice anvil only: hub, router, presets, test tokens, three seeded pools, charters, position NFTs, credit.
/// Writes deployments/<chainId>.json for the web app. 31338 is a second anvil for testing the network switch.
contract DeployLocal is DeployBase {
    function run() external {
        require(block.chainid == 31337 || block.chainid == 31338, "local only");
        uint256 pk = vm.envOr("PRIVATE_KEY", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80));
        address me = vm.addr(pk);
        uint256 startBlock = block.number; // apps read logs from here, never from block 0
        vm.startBroadcast(pk);
        Core memory c = _core(me, me, 2_000);
        Market memory m = _testMarket(c.hub, me);
        Periphery memory p = _periphery(c.hub, m, me, me);
        p.shielded = _shielded(m.usdg, me, 65_536);
        vm.stopBroadcast();
        _write(string.concat("./deployments/", vm.toString(block.chainid), ".json"), startBlock, c, p, m);
    }
}
