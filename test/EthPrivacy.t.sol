// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {EthShieldedPool} from "../src/privacy/EthShieldedPool.sol";
import {IWithdrawVerifier} from "../src/privacy/ShieldedPool.sol";
import {WithdrawVerifier} from "../src/privacy/WithdrawVerifier.sol";
import {PoseidonDeployer} from "../script/PoseidonDeployer.sol";

contract RefusesEth {
    receive() external payable {
        revert("no");
    }
}

/// docs/INVARIANTS.md items 36–39 and 57 for the native ETH private withdraw pool. Replays the same real PLONK proof as
/// Privacy.t.sol (contracts/test/fixtures/withdraw.json): the proof does not name the asset, only root, nullifier,
/// recipient, relayer and fee, so it works against an ETH pool holding the same commitments.
contract EthPrivacyTest is Test {
    EthShieldedPool pool;
    address alice = makeAddr("alice");

    uint256[] commitments;
    uint256 root;
    uint256 nullifierHash;
    address recipient;
    address relayer;
    uint256 denomination;
    uint256 fee;
    uint256[24] proof;

    function setUp() public {
        PoseidonDeployer.ensure(vm, vm.projectRoot());
        string memory j = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/withdraw.json"));
        commitments = vm.parseJsonUintArray(j, ".commitments");
        root = vm.parseJsonUint(j, ".root");
        nullifierHash = vm.parseJsonUint(j, ".nullifierHash");
        recipient = vm.parseJsonAddress(j, ".recipient");
        relayer = vm.parseJsonAddress(j, ".relayer");
        denomination = vm.parseJsonUint(j, ".denomination");
        fee = vm.parseJsonUint(j, ".fee");
        uint256[] memory words = vm.parseJsonUintArray(j, ".proof");
        for (uint256 i; i < 24; i++) {
            proof[i] = words[i];
        }
        pool = new EthShieldedPool(denomination, IWithdrawVerifier(address(new WithdrawVerifier())), 2 ** 16, address(this));
        vm.deal(alice, 100 ether);
    }

    function depositAll() internal {
        for (uint256 i = 0; i < commitments.length; i++) {
            vm.prank(alice);
            pool.deposit{value: denomination}(commitments[i]);
        }
    }

    function withdraw() internal {
        pool.withdraw(proof, root, nullifierHash, recipient, relayer, fee);
    }

    function test_depositsBuildTheSameTreeAsTheApp() public {
        depositAll();
        assertEq(pool.latestRoot(), root);
        assertEq(address(pool).balance, 3 * denomination);
    }

    function test_depositTakesExactlyTheDenomination() public {
        vm.startPrank(alice);
        vm.expectRevert(EthShieldedPool.WrongAmount.selector);
        pool.deposit{value: denomination - 1}(commitments[0]);
        vm.expectRevert(EthShieldedPool.WrongAmount.selector);
        pool.deposit{value: denomination + 1}(commitments[0]);
        pool.deposit{value: denomination}(commitments[0]);
        vm.expectRevert(EthShieldedPool.AlreadyCommitted.selector);
        pool.deposit{value: denomination}(commitments[0]);
        vm.stopPrank();
    }

    function test_withdrawPaysEthToRecipientAndRelayer() public {
        depositAll();
        uint256 r0 = recipient.balance;
        uint256 f0 = relayer.balance;
        vm.prank(makeAddr("anyone"));
        withdraw();
        assertEq(recipient.balance - r0, denomination - fee, "recipient gets native ETH");
        assertEq(relayer.balance - f0, fee);
        assertEq(address(pool).balance, 2 * denomination, "exactly one denomination left");
        vm.expectRevert(EthShieldedPool.AlreadySpent.selector);
        withdraw();
    }

    function test_proofIsBoundToItsRecipientRelayerAndFee() public {
        depositAll();
        vm.expectRevert(EthShieldedPool.BadProof.selector);
        pool.withdraw(proof, root, nullifierHash, alice, relayer, fee);
        vm.expectRevert(EthShieldedPool.BadProof.selector);
        pool.withdraw(proof, root, nullifierHash, recipient, alice, fee);
        vm.expectRevert(EthShieldedPool.BadProof.selector);
        pool.withdraw(proof, root, nullifierHash, recipient, relayer, fee - 1);
    }

    function test_rulesFromShieldedPoolHold() public {
        vm.expectRevert(EthShieldedPool.UnknownRoot.selector);
        withdraw();
        depositAll();
        vm.expectRevert(EthShieldedPool.BadFee.selector);
        pool.withdraw(proof, root, nullifierHash, recipient, relayer, denomination + 1);
        vm.expectRevert(EthShieldedPool.ZeroRecipient.selector);
        pool.withdraw(proof, root, nullifierHash, address(0), relayer, fee);
    }

    function test_pauseStopsDepositsNeverWithdrawals() public {
        depositAll();
        pool.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pool.deposit{value: denomination}(123);
        withdraw();
        assertTrue(pool.spent(nullifierHash));
    }

    function test_capHolds() public {
        EthShieldedPool small = new EthShieldedPool(denomination, pool.verifier(), 2, address(this));
        vm.startPrank(alice);
        small.deposit{value: denomination}(1);
        small.deposit{value: denomination}(2);
        vm.expectRevert(EthShieldedPool.PoolFull.selector);
        small.deposit{value: denomination}(3);
        vm.stopPrank();
    }

    function test_plainEthIsRefused() public {
        vm.prank(alice);
        (bool ok,) = address(pool).call{value: 1 ether}("");
        assertFalse(ok, "no receive: ETH only enters with a commitment");
    }

    function test_aRecipientThatRefusesEthLeavesTheNoteUnspent() public {
        depositAll();
        vm.etch(recipient, address(new RefusesEth()).code);
        vm.expectRevert(EthShieldedPool.EthSendFailed.selector);
        withdraw();
        assertFalse(pool.spent(nullifierHash), "still withdrawable with a new proof");
    }
}
