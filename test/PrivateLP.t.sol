// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {TesselPrivateLP, ITransactVerifier, IV3SwapRouterLike, IWETHLike, INonfungiblePositionManagerLike} from "../src/privacy/TesselPrivateLP.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {PoseidonDeployer} from "../script/PoseidonDeployer.sol";

/// Accepts exactly the public inputs a test approved, standing in for a proof of them. Real proofs from
/// sdk/zk/transact.circom are checked against the generated verifier in a separate test once its key exists.
contract ApprovingVerifier is ITransactVerifier {
    mapping(bytes32 => bool) public ok;

    function approve(uint256[10] memory pub) external {
        ok[keccak256(abi.encode(pub))] = true;
    }

    function verifyProof(uint256[2] calldata, uint256[2][2] calldata, uint256[2] calldata, uint256[10] calldata pub)
        external
        view
        returns (bool)
    {
        return ok[keccak256(abi.encode(pub))];
    }
}

/// docs/INVARIANTS.md items 40–45 (private LP), parts that do not need pool actions.
contract PrivateLPTest is Test {
    uint256 constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;

    MockERC20 usd;
    MockERC20 weth;
    MockERC20 other;
    ApprovingVerifier verifier;
    TesselPrivateLP lp;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address relayer = makeAddr("relayer");
    address mallory = makeAddr("mallory");

    function setUp() public {
        PoseidonDeployer.ensure(vm, vm.projectRoot());
        usd = new MockERC20("Global Dollar", "USDG", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        other = new MockERC20("Other", "OTH", 18);
        verifier = new ApprovingVerifier();
        lp = new TesselPrivateLP(verifier, TesselHub(address(0)), address(this), TesselRouter(address(0)), IV3SwapRouterLike(address(0)), IWETHLike(address(0)), INonfungiblePositionManagerLike(address(0)));
        lp.setToken(address(usd), true, 0);
        lp.setToken(address(weth), true, 0);
        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : mallory;
            usd.mint(u, 1_000_000e6);
            weth.mint(u, 1_000e18);
            other.mint(u, 1_000e18);
            vm.startPrank(u);
            usd.approve(address(lp), type(uint256).max);
            weth.approve(address(lp), type(uint256).max);
            other.approve(address(lp), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ───────────── helpers ─────────────

    function neg(uint256 x) internal pure returns (uint256) {
        return x == 0 ? 0 : FIELD - x;
    }

    function ext(uint8 action, address to, address rel, address feeToken, uint256 fee)
        internal
        pure
        returns (TesselPrivateLP.ExtData memory e)
    {
        e.action = action;
        e.recipient = to;
        e.relayer = rel;
        e.feeToken = feeToken;
        e.fee = fee;
    }

    function proofFor(address tA, address tB, uint256 pubA, uint256 pubB, uint256 n0, uint256 n1)
        internal
        view
        returns (TesselPrivateLP.Proof memory p)
    {
        p.root = lp.latestRoot();
        p.tokenA = tA;
        p.tokenB = tB;
        p.publicAmountA = pubA;
        p.publicAmountB = pubB;
        p.inNullifier = [n0, n1];
        p.outCommitment = [uint256(keccak256(abi.encode(n0, "out0"))) % FIELD, uint256(keccak256(abi.encode(n1, "out1"))) % FIELD];
    }

    function pubOf(TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) internal pure returns (uint256[10] memory) {
        return [
            p.root,
            uint256(uint160(p.tokenA)),
            uint256(uint160(p.tokenB)),
            p.publicAmountA,
            p.publicAmountB,
            uint256(keccak256(abi.encode(e))) % FIELD,
            p.inNullifier[0],
            p.inNullifier[1],
            p.outCommitment[0],
            p.outCommitment[1]
        ];
    }

    function prove(TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) internal {
        verifier.approve(pubOf(p, e));
    }

    function depositUsd(uint256 amount) internal {
        vm.prank(alice);
        lp.deposit(address(usd), amount, 123, "");
    }

    // ───────────── deposit ─────────────

    function test_depositWritesTheNoteTheAppComputes() public {
        uint256 before = lp.latestRoot();
        vm.prank(alice);
        uint256 c = lp.deposit(address(usd), 50e6, 777, "enc");
        assertEq(c, lp.commitmentOf(address(usd), 50e6, 777));
        assertEq(lp.commitmentCount(), 1);
        assertTrue(lp.latestRoot() != before);
        assertEq(lp.held(address(usd)), 50e6);
        assertEq(usd.balanceOf(address(lp)), 50e6);
    }

    function test_depositRefusesWhatItShould() public {
        vm.startPrank(alice);
        vm.expectRevert(TesselPrivateLP.TokenNotAllowed.selector);
        lp.deposit(address(other), 1e18, 1, "");
        vm.expectRevert(TesselPrivateLP.ZeroAmount.selector);
        lp.deposit(address(usd), 0, 1, "");
        vm.expectRevert(TesselPrivateLP.OutsideField.selector);
        lp.deposit(address(usd), 1e6, FIELD, "");
        vm.stopPrank();

        lp.setToken(address(usd), true, 100e6);
        depositUsd(60e6);
        vm.prank(alice);
        vm.expectRevert(TesselPrivateLP.CapReached.selector);
        lp.deposit(address(usd), 41e6, 1, "");
    }

    // ───────────── withdraw (40, 41, 42) ─────────────

    function test_withdrawPaysRecipientAndRelayer() public {
        depositUsd(100e6);
        TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), neg(30e6), 0, 11, 12);
        TesselPrivateLP.ExtData memory e = ext(0, bob, relayer, address(usd), 1e6);
        prove(p, e);
        lp.transact(p, e);
        assertEq(usd.balanceOf(bob), 29e6);
        assertEq(usd.balanceOf(relayer), 1e6);
        assertEq(lp.held(address(usd)), 70e6);
        assertEq(usd.balanceOf(address(lp)), 70e6);
        assertTrue(lp.spent(11) && lp.spent(12));
        assertEq(lp.commitmentCount(), 3);
    }

    function test_noteSpendsOnce() public {
        depositUsd(100e6);
        TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), neg(10e6), 0, 21, 22);
        TesselPrivateLP.ExtData memory e = ext(0, bob, address(0), address(0), 0);
        prove(p, e);
        lp.transact(p, e);
        // Same nullifier with a fresh root and fresh outputs: still refused.
        TesselPrivateLP.Proof memory q = proofFor(address(usd), address(weth), neg(10e6), 0, 21, 23);
        prove(q, e);
        vm.expectRevert(TesselPrivateLP.AlreadySpent.selector);
        lp.transact(q, e);
        TesselPrivateLP.Proof memory r = proofFor(address(usd), address(weth), neg(10e6), 0, 24, 24);
        prove(r, e);
        vm.expectRevert(TesselPrivateLP.SameNullifier.selector);
        lp.transact(r, e);
    }

    function test_proofIsBoundToRecipientRelayerFeeAndAction() public {
        depositUsd(100e6);
        TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), neg(40e6), 0, 31, 32);
        TesselPrivateLP.ExtData memory e = ext(0, bob, relayer, address(usd), 1e6);
        prove(p, e);

        TesselPrivateLP.ExtData memory f = ext(0, mallory, relayer, address(usd), 1e6);
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, f);
        f = ext(0, bob, mallory, address(usd), 1e6);
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, f);
        f = ext(0, bob, relayer, address(usd), 39e6);
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, f);
        f = ext(1, bob, relayer, address(usd), 1e6);
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, f);
        // Amounts, tokens and outputs are public inputs too.
        TesselPrivateLP.Proof memory q = proofFor(address(usd), address(weth), neg(41e6), 0, 31, 32);
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(q, e);
        q = proofFor(address(usd), address(weth), neg(40e6), 0, 31, 32);
        q.outCommitment[1] = 5;
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(q, e);

        lp.transact(p, e);
        assertEq(usd.balanceOf(bob), 39e6);
    }

    function test_rejectsUnknownRootAndFieldOverflow() public {
        depositUsd(100e6);
        TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), neg(1e6), 0, 41, 42);
        p.root = 999;
        TesselPrivateLP.ExtData memory e = ext(0, bob, address(0), address(0), 0);
        prove(p, e);
        vm.expectRevert(TesselPrivateLP.UnknownRoot.selector);
        lp.transact(p, e);
        p = proofFor(address(usd), address(weth), neg(1e6), 0, FIELD, 42);
        prove(p, e);
        vm.expectRevert(TesselPrivateLP.OutsideField.selector);
        lp.transact(p, e);
    }

    function test_valueCannotAppear() public {
        depositUsd(100e6);
        // A small field element means "+5": it would mint value, so it is refused before the proof is checked.
        TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), 5e6, 0, 51, 52);
        TesselPrivateLP.ExtData memory e = ext(1, address(0), address(0), address(0), 0);
        prove(p, e);
        vm.expectRevert(TesselPrivateLP.PositiveAmount.selector);
        lp.transact(p, e);
    }

    function test_cannotWithdrawMoreThanWasDeposited() public {
        depositUsd(100e6);
        vm.prank(mallory);
        weth.transfer(address(lp), 1e18); // sent directly: not backing any note
        TesselPrivateLP.Proof memory p = proofFor(address(weth), address(usd), neg(1e18), 0, 61, 62);
        TesselPrivateLP.ExtData memory e = ext(0, mallory, address(0), address(0), 0);
        prove(p, e);
        vm.expectRevert(); // held[weth] is 0: underflow
        lp.transact(p, e);
        p = proofFor(address(usd), address(weth), neg(101e6), 0, 63, 64);
        prove(p, e);
        vm.expectRevert();
        lp.transact(p, e);
    }

    function test_feeRules() public {
        depositUsd(100e6);
        TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), neg(2e6), 0, 71, 72);
        TesselPrivateLP.ExtData memory e = ext(0, bob, address(0), address(usd), 1e6);
        prove(p, e);
        vm.expectRevert(TesselPrivateLP.BadFee.selector);
        lp.transact(p, e);
        e = ext(0, bob, relayer, address(usd), 3e6);
        prove(p, e);
        vm.expectRevert(TesselPrivateLP.BadFee.selector);
        lp.transact(p, e);
        e = ext(0, bob, relayer, address(weth), 1);
        prove(p, e);
        vm.expectRevert(TesselPrivateLP.BadFee.selector);
        lp.transact(p, e);
    }

    // ───────────── transfer ─────────────

    function test_transferMovesNothingButTheFee() public {
        depositUsd(100e6);
        TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), neg(1e6), 0, 81, 82);
        TesselPrivateLP.ExtData memory e = ext(1, address(0), relayer, address(usd), 1e6);
        prove(p, e);
        lp.transact(p, e);
        assertEq(usd.balanceOf(relayer), 1e6);
        assertEq(lp.held(address(usd)), 99e6);

        TesselPrivateLP.Proof memory q = proofFor(address(usd), address(weth), neg(2e6), 0, 83, 84);
        TesselPrivateLP.ExtData memory f = ext(1, address(0), relayer, address(usd), 1e6);
        prove(q, f);
        vm.expectRevert(TesselPrivateLP.BadAction.selector);
        lp.transact(q, f);
    }

    // ───────────── pause (44) and owner ─────────────

    function test_pauseStopsDepositsNeverWithdrawals() public {
        depositUsd(100e6);
        lp.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        lp.deposit(address(usd), 1e6, 1, "");
        TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), neg(100e6), 0, 91, 92);
        TesselPrivateLP.ExtData memory e = ext(0, alice, address(0), address(0), 0);
        prove(p, e);
        lp.transact(p, e);
        assertEq(lp.held(address(usd)), 0);
        // Disallowing a token does not trap its notes either.
        lp.unpause();
        depositUsd(5e6);
        lp.setToken(address(usd), false, 0);
        p = proofFor(address(usd), address(weth), neg(5e6), 0, 93, 94);
        prove(p, e);
        lp.transact(p, e);
    }

    function test_onlyOwnerManagesTokensAndPause() public {
        vm.startPrank(mallory);
        vm.expectRevert();
        lp.setToken(address(other), true, 0);
        vm.expectRevert();
        lp.pause();
        vm.stopPrank();
    }

    // ───────────── 40: holdings match the notes ─────────────

    function testFuzz_heldAlwaysMatchesBalance(uint96[6] memory deposits, uint96[6] memory outs) public {
        uint256 total;
        for (uint256 i; i < 6; i++) {
            uint256 d = bound(uint256(deposits[i]), uint256(1), uint256(80_000e6));
            depositUsd(d);
            total += d;
            uint256 o = bound(uint256(outs[i]), uint256(0), total);
            if (o == 0) continue;
            TesselPrivateLP.Proof memory p = proofFor(address(usd), address(weth), neg(o), 0, 1000 + 2 * i, 1001 + 2 * i);
            TesselPrivateLP.ExtData memory e = ext(0, bob, address(0), address(0), 0);
            prove(p, e);
            lp.transact(p, e);
            total -= o;
            assertEq(lp.held(address(usd)), total);
            assertEq(usd.balanceOf(address(lp)), total);
        }
    }
}
