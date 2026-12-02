// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {EthShieldedPool} from "../src/privacy/EthShieldedPool.sol";
import {IWithdrawVerifier} from "../src/privacy/ShieldedPool.sol";
import {WithdrawVerifier} from "../src/privacy/WithdrawVerifier.sol";
import {PoseidonDeployer} from "./PoseidonDeployer.sol";

/// @notice Native ETH private withdraw pools (0.01, 0.1 and 1 ETH) beside the USDG ones, without touching anything else.
/// Same PLONK verifier as the USDG pools (no ceremony): it reuses the one in deployments/private-withdraw-<chainId>.json
/// when that file exists, else deploys a new one.
///
/// Env:
///   OWNER                 who can pause deposits (withdrawals never stop). Required on 4663; default the sender.
///   MAX_PRIVATE_DEPOSITS  deposits each pool takes before it is full (immutable). Required on 4663; default 1,000 elsewhere.
/// 4663 also needs I_UNDERSTAND_MAINNET=yes (the owner's order for this step).
/// Writes deployments/private-withdraw-eth-<chainId>.json; copy its ShieldedPool_ETH_* keys into web/lib/deployments/<chainId>.json.
contract DeployEthPrivateWithdraw is Script {
    function run() external {
        uint256 id = block.chainid;
        require(id == 31337 || id == 46630 || id == 4663, "anvil, 46630 or 4663 only");
        bool mainnet = id == 4663;
        if (mainnet) require(keccak256(bytes(vm.envOr("I_UNDERSTAND_MAINNET", string("")))) == keccak256("yes"), "mainnet needs I_UNDERSTAND_MAINNET=yes");

        string memory known = string.concat("./deployments/private-withdraw-", vm.toString(id), ".json");
        address verifier = vm.exists(known) ? vm.parseJsonAddress(vm.readFile(known), ".verifier") : address(0);
        if (verifier != address(0) && verifier.code.length == 0) verifier = address(0);

        if (id == 31337) vm.startBroadcast(vm.envOr("PRIVATE_KEY", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80)));
        else vm.startBroadcast();
        (, address me,) = vm.readCallers();
        address owner = mainnet ? vm.envAddress("OWNER") : vm.envOr("OWNER", me);
        uint256 maxDeposits = mainnet ? vm.envUint("MAX_PRIVATE_DEPOSITS") : vm.envOr("MAX_PRIVATE_DEPOSITS", uint256(1_000));
        require(owner != address(0), "OWNER");

        PoseidonDeployer.ensure(vm, vm.projectRoot());
        if (verifier == address(0)) verifier = address(new WithdrawVerifier());
        uint256[3] memory amounts = [uint256(0.01 ether), 0.1 ether, 1 ether];
        string[3] memory keys = ["ShieldedPool_ETH_0p01", "ShieldedPool_ETH_0p1", "ShieldedPool_ETH_1"];
        address[3] memory pools;
        for (uint256 i; i < 3; ++i) {
            pools[i] = address(new EthShieldedPool(amounts[i], IWithdrawVerifier(verifier), maxDeposits, owner));
        }
        vm.stopBroadcast();

        string memory o = "privateWithdrawEth";
        vm.serializeUint(o, "chainId", id);
        vm.serializeUint(o, "maxDeposits", maxDeposits);
        vm.serializeAddress(o, "owner", owner);
        vm.serializeAddress(o, "verifier", verifier);
        for (uint256 i; i < 2; ++i) vm.serializeAddress(o, keys[i], pools[i]);
        string memory json = vm.serializeAddress(o, keys[2], pools[2]);
        vm.writeJson(json, string.concat("./deployments/private-withdraw-eth-", vm.toString(id), ".json"));
    }
}
