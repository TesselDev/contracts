// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ShieldedPool, IWithdrawVerifier} from "../src/privacy/ShieldedPool.sol";
import {WithdrawVerifier} from "../src/privacy/WithdrawVerifier.sol";
import {PoseidonDeployer} from "./PoseidonDeployer.sol";
import {MainnetGuard} from "./MainnetGuard.sol";

/// @notice Private withdraw pools (10, 100 and 1,000 USDG) on a chain whose core is already deployed, without touching the
/// core. Deploy.s.sol builds the same pools on day one; this script adds them later (mainnet 4663 went live without them).
/// The verifier is PLONK on the PSE Perpetual Powers of Tau, so no circuit-specific ceremony is needed.
///
/// Env:
///   OWNER                 who can pause deposits (withdrawals never stop). Required on 4663 (the hub owner); default the sender.
///   MAX_PRIVATE_DEPOSITS  deposits each pool takes before it is full (immutable). Required on 4663; default 1,000 elsewhere.
/// The sender comes from forge (`--account` / `--private-key`); anvil defaults to its public test key.
/// 4663 also needs I_UNDERSTAND_MAINNET=yes (the owner's order for this step) and checks USDG is the real one.
/// Writes deployments/private-withdraw-<chainId>.json; copy its ShieldedPool_* keys into web/lib/deployments/<chainId>.json.
contract DeployPrivateWithdraw is Script {
    function run() external {
        uint256 id = block.chainid;
        require(id == 31337 || id == 46630 || id == 4663, "anvil, 46630 or 4663 only");
        bool mainnet = id == 4663;
        if (mainnet) require(keccak256(bytes(vm.envOr("I_UNDERSTAND_MAINNET", string("")))) == keccak256("yes"), "mainnet needs I_UNDERSTAND_MAINNET=yes");

        string memory d = vm.readFile(string.concat("./deployments/", vm.toString(id), ".json"));
        address usdg = vm.parseJsonAddress(d, ".USDG");
        if (mainnet) MainnetGuard.token("USDG", usdg, MainnetGuard.USDG, 6);

        if (id == 31337) vm.startBroadcast(vm.envOr("PRIVATE_KEY", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80)));
        else vm.startBroadcast();
        (, address me,) = vm.readCallers();
        address owner = mainnet ? vm.envAddress("OWNER") : vm.envOr("OWNER", me);
        uint256 maxDeposits = mainnet ? vm.envUint("MAX_PRIVATE_DEPOSITS") : vm.envOr("MAX_PRIVATE_DEPOSITS", uint256(1_000));
        require(owner != address(0), "OWNER");

        PoseidonDeployer.ensure(vm, vm.projectRoot());
        IWithdrawVerifier verifier = IWithdrawVerifier(address(new WithdrawVerifier()));
        uint256[3] memory amounts = [uint256(10e6), 100e6, 1_000e6];
        string[3] memory keys = ["ShieldedPool_USDG_10", "ShieldedPool_USDG_100", "ShieldedPool_USDG_1000"];
        address[3] memory pools;
        for (uint256 i; i < 3; ++i) {
            pools[i] = address(new ShieldedPool(IERC20(usdg), amounts[i], verifier, maxDeposits, owner));
        }
        vm.stopBroadcast();

        string memory o = "privateWithdraw";
        vm.serializeUint(o, "chainId", id);
        vm.serializeUint(o, "maxDeposits", maxDeposits);
        vm.serializeAddress(o, "owner", owner);
        vm.serializeAddress(o, "verifier", address(verifier));
        for (uint256 i; i < 2; ++i) vm.serializeAddress(o, keys[i], pools[i]);
        string memory json = vm.serializeAddress(o, keys[2], pools[2]);
        vm.writeJson(json, string.concat("./deployments/private-withdraw-", vm.toString(id), ".json"));
    }
}
