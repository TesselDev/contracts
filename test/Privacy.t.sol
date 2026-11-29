// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ShieldedPool, IWithdrawVerifier} from "../src/privacy/ShieldedPool.sol";
import {WithdrawVerifier} from "../src/privacy/WithdrawVerifier.sol";
import {PoseidonDeployer} from "../script/PoseidonDeployer.sol";

/// Replays a real proof (contracts/test/fixtures/withdraw.json, made by sdk/scripts/zk-fixture.ts with
/// the committed proving key) against the pool and the generated verifier. Ported from Meridian.
contract PrivacyTest is Test {
    MockERC20 usd;
    ShieldedPool pool;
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
        require(words.length == 24, "fixture proof");
        for (uint256 i; i < 24; i++) {
            proof[i] = words[i];
        }

        usd = new MockERC20("Global Dollar", "USDG", 6);
        pool = new ShieldedPool(IERC20(address(usd)), denomination, IWithdrawVerifier(address(new WithdrawVerifier())), 2 ** 16, address(this));
        usd.mint(alice, 1_000e6);
        vm.prank(alice);
        usd.approve(address(pool), type(uint256).max);
    }

    function depositAll() internal {
        for (uint256 i = 0; i < commitments.length; i++) {
            vm.prank(alice);
            pool.deposit(commitments[i]);
        }
    }

    function withdraw() internal {
        pool.withdraw(proof, root, nullifierHash, recipient, relayer, fee);
    }

    function test_DepositsBuildTheSameTreeAsTheApp() public {
        uint256 empty = pool.latestRoot();
        assertEq(empty, pool.zeros(pool.LEVELS()));
        depositAll();
        assertEq(pool.latestRoot(), root);
        assertEq(pool.commitmentCount(), 3);
        assertEq(usd.balanceOf(address(pool)), 3 * denomination);
        uint256[] memory page = pool.getCommitments(1, 10);
        assertEq(page.length, 2);
        assertEq(page[0], commitments[1]);
        assertEq(pool.getCommitments(5, 1).length, 0);
    }

    function test_WithdrawPaysRecipientAndRelayer() public {
        depositAll();
        vm.prank(makeAddr("anyone")); // whoever sends it, the funds go where the proof says
        withdraw();
        assertEq(usd.balanceOf(recipient), denomination - fee);
        assertEq(usd.balanceOf(relayer), fee);
        assertTrue(pool.spent(nullifierHash));
    }

    function test_NoteSpendsOnce() public {
        depositAll();
        withdraw();
        vm.expectRevert(ShieldedPool.AlreadySpent.selector);
        withdraw();
    }

    function test_ProofIsBoundToItsRecipientRelayerAndFee() public {
        depositAll();
        vm.expectRevert(ShieldedPool.BadProof.selector);
        pool.withdraw(proof, root, nullifierHash, alice, relayer, fee);
        vm.expectRevert(ShieldedPool.BadProof.selector);
        pool.withdraw(proof, root, nullifierHash, recipient, alice, fee);
        vm.expectRevert(ShieldedPool.BadProof.selector);
        pool.withdraw(proof, root, nullifierHash, recipient, relayer, fee - 1);
        vm.expectRevert(ShieldedPool.BadProof.selector);
        pool.withdraw(proof, root, nullifierHash + 1, recipient, relayer, fee);
        uint256[24] memory bad = proof;
        bad[18] = bad[18] + 1; // eval_a
        vm.expectRevert(ShieldedPool.BadProof.selector);
        pool.withdraw(bad, root, nullifierHash, recipient, relayer, fee);
    }

    function test_RejectsUnknownRoot() public {
        // Before the deposits the proof's root doesn't exist yet.
        vm.expectRevert(ShieldedPool.UnknownRoot.selector);
        withdraw();
        depositAll();
        vm.expectRevert(ShieldedPool.UnknownRoot.selector);
        pool.withdraw(proof, 0, nullifierHash, recipient, relayer, fee);
    }

    function test_OldRootStaysValidForAWhile() public {
        depositAll();
        // 29 more deposits keep the proof's root inside the 30-root history.
        uint256 field = pool.FIELD();
        for (uint256 i = 0; i < 29; i++) {
            vm.prank(alice);
            pool.deposit(uint256(keccak256(abi.encode(i))) % field);
        }
        assertTrue(pool.isKnownRoot(root));
        vm.prank(alice);
        pool.deposit(uint256(keccak256("one more")) % field);
        assertFalse(pool.isKnownRoot(root));
    }

    function test_FeeRules() public {
        depositAll();
        vm.expectRevert(ShieldedPool.BadFee.selector);
        pool.withdraw(proof, root, nullifierHash, recipient, relayer, denomination + 1);
        vm.expectRevert(ShieldedPool.BadFee.selector);
        pool.withdraw(proof, root, nullifierHash, recipient, address(0), 1);
        vm.expectRevert(ShieldedPool.ZeroRecipient.selector);
        pool.withdraw(proof, root, nullifierHash, address(0), relayer, fee);
    }

    function test_DepositChecks() public {
        vm.startPrank(alice);
        pool.deposit(commitments[0]);
        vm.expectRevert(ShieldedPool.AlreadyCommitted.selector);
        pool.deposit(commitments[0]);
        uint256 field = pool.FIELD();
        vm.expectRevert(ShieldedPool.OutsideField.selector);
        pool.deposit(field);
        vm.stopPrank();

        address broke = makeAddr("broke");
        vm.prank(broke);
        vm.expectRevert();
        pool.deposit(commitments[1]);
    }

    function test_PauseStopsDepositsNeverWithdrawals() public {
        depositAll();
        pool.pause();
        uint256 late = uint256(keccak256("late")) % pool.FIELD();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        pool.deposit(late);
        withdraw();
        assertEq(usd.balanceOf(recipient), denomination - fee);
        vm.prank(alice);
        vm.expectRevert();
        pool.unpause();
    }

    function test_DepositCapHolds() public {
        ShieldedPool small = new ShieldedPool(IERC20(address(usd)), denomination, pool.verifier(), 2, address(this));
        vm.startPrank(alice);
        usd.approve(address(small), type(uint256).max);
        small.deposit(1);
        small.deposit(2);
        vm.expectRevert(ShieldedPool.PoolFull.selector);
        small.deposit(3);
        vm.stopPrank();
    }

    // ------------------------------------------------------------ fuzz against the real verifier

    /// Any change to any word of a real proof makes it fail.
    function testFuzz_TamperedProofNeverVerifies(uint8 word, uint256 delta) public {
        delta = bound(delta, 1, type(uint128).max);
        uint256[24] memory bad = proof;
        uint256 i = word % 24;
        unchecked {
            bad[i] = bad[i] + delta;
        }
        uint256[5] memory pub = [root, nullifierHash, uint256(uint160(recipient)), uint256(uint160(relayer)), fee];
        assertFalse(_verifies(bad, pub));
    }

    /// Any change to any public input makes a real proof fail, including values pushed past the field.
    function testFuzz_ChangedPublicInputNeverVerifies(uint8 which, uint256 value) public {
        uint256[5] memory pub = [root, nullifierHash, uint256(uint160(recipient)), uint256(uint160(relayer)), fee];
        uint256 i = which % 5;
        vm.assume(value != pub[i]);
        pub[i] = value;
        assertFalse(_verifies(proof, pub));
    }

    /// A different recipient, relayer or fee can never take the note, whoever sends the transaction.
    function testFuzz_FrontRunnerCannotRedirect(address to, address via, uint256 f) public {
        vm.assume(to != address(0) && (to != recipient || via != relayer || f != fee));
        f = bound(f, 0, denomination);
        vm.assume(via != address(0) || f == 0);
        vm.assume(to != recipient || via != relayer || f != fee);
        depositAll();
        vm.expectRevert(ShieldedPool.BadProof.selector);
        pool.withdraw(proof, root, nullifierHash, to, via, f);
    }

    function _verifies(uint256[24] memory p, uint256[5] memory pub) internal view returns (bool) {
        IWithdrawVerifier v = pool.verifier();
        try v.verifyProof(p, pub) returns (bool ok) {
            return ok;
        } catch {
            return false;
        }
    }
}
