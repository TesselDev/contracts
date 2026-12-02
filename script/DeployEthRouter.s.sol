// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselEthRouter, IWETH} from "../src/TesselEthRouter.sol";
import {MainnetGuard} from "./MainnetGuard.sol";

/// @notice Deploys `TesselEthRouter` in front of the router already in deployments/<chainId>.json. No owner, no settings.
/// anvil: anvil's public deployer key by default. 46630 is refused: its WETH has no deposit/withdraw. 4663: only with
/// I_UNDERSTAND_MAINNET=yes (the owner's order for this step), WETH pinned by MainnetGuard; broadcast with a keystore.
/// Writes DEPLOY_OUT (default deployments/eth-router-<chainId>.json; a fork rehearsal must set its own path); copy
/// `ethRouter` into web/lib/deployments/<chainId>.json.
contract DeployEthRouter is Script {
    function run() external {
        require(block.chainid == 31337 || block.chainid == 4663, "anvil or 4663 only (46630 WETH cannot wrap)");
        string memory id = vm.toString(block.chainid);
        string memory d = vm.readFile(string.concat("./deployments/", id, ".json"));
        TesselRouter router = TesselRouter(vm.parseJsonAddress(d, ".router"));
        address weth = vm.parseJsonAddress(d, ".WETH");
        if (block.chainid == 4663) {
            require(keccak256(bytes(vm.envOr("I_UNDERSTAND_MAINNET", string("")))) == keccak256("yes"), "mainnet needs I_UNDERSTAND_MAINNET=yes");
            MainnetGuard.token("WETH", weth, MainnetGuard.WETH, 18);
        }
        require(address(router).code.length > 0, "no router code");
        uint256 startBlock = block.number;

        if (block.chainid == 31337) {
            vm.startBroadcast(vm.envOr("PRIVATE_KEY", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80)));
        } else {
            vm.startBroadcast();
        }
        TesselEthRouter e = new TesselEthRouter(router, IWETH(weth));
        vm.stopBroadcast();

        require(address(e.router()) == address(router) && address(e.weth()) == weth, "read back failed");
        string memory o = "ethRouter";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "startBlock", startBlock);
        string memory json = vm.serializeAddress(o, "ethRouter", address(e));
        vm.writeJson(json, vm.envOr("DEPLOY_OUT", string.concat("./deployments/eth-router-", id, ".json")));
        console2.log("ethRouter", address(e));
    }
}
