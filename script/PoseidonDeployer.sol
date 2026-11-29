// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";

/// @notice Puts poseidon-solidity's PoseidonT3 at its fixed address when a chain doesn't have it yet
/// (a fresh Anvil, or the test EVM), through the standard CREATE2 factory. Robinhood Chain testnet
/// already has it (checked 2026-11-19).
library PoseidonDeployer {
    address internal constant POSEIDON_T3 = 0x3333333C0A88F9BE4fd23ed0536F9B6c427e3B93;
    address internal constant CREATE2_FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    /// `data` is the factory call (salt then init code), from test/fixtures/PoseidonT3.create2.hex.
    function ensure(Vm vm, string memory root) internal {
        if (POSEIDON_T3.code.length > 0) return;
        bytes memory data = vm.parseBytes(vm.readFile(string.concat(root, "/test/fixtures/PoseidonT3.create2.hex")));
        (bool ok,) = CREATE2_FACTORY.call(data);
        require(ok && POSEIDON_T3.code.length > 0, "Poseidon deploy failed");
    }
}
