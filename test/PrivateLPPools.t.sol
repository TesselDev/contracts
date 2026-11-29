// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Base} from "./utils/Base.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {ApprovingVerifier} from "./PrivateLP.t.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselPrivateLP, IV3SwapRouterLike, IWETHLike, INonfungiblePositionManagerLike} from "../src/privacy/TesselPrivateLP.sol";
import {PoseidonDeployer} from "../script/PoseidonDeployer.sol";

/// docs/INVARIANTS.md item 43 (and 40, 44, 45 for pool actions): private positions in hub-registered bin and range
/// pools. The stand-in verifier accepts exactly the public inputs a test approved; PrivateLPProof.t.sol covers real proofs.
contract PrivateLPPoolsTest is Base {
    uint256 constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint160 constant Q96 = 2 ** 96;
    uint256 constant POS_OWNER = 1111;
    uint256 constant CHANGE_OWNER = 2222;
    uint256 constant PROCEEDS_OWNER = 3333;

    ApprovingVerifier verifier;
    TesselPrivateLP lp;
    TesselBinPool bin;
    TesselRangePool range;
    MockERC20 X;
    MockERC20 Y;
    address relayer = makeAddr("relayer");
    uint256 nonce = 1;

    function setUp() public override {
        super.setUp();
        PoseidonDeployer.ensure(vm, vm.projectRoot());
        bin = TesselBinPool(hub.createBinPool(address(tA), address(tB), STEP, MID));
        range = TesselRangePool(hub.createRangePool(address(tA), address(tB), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1));
        (X, Y) = _sorted();
        _seedBinPool(bin, bob, 100 ether);
        _fund(bob, X, 10_000 ether, address(range));
        _fund(bob, Y, 10_000 ether, address(range));
        vm.prank(bob);
        range.mint(1_000 ether, type(uint256).max, type(uint256).max, bob, block.timestamp);

        verifier = new ApprovingVerifier();
        lp = new TesselPrivateLP(verifier, hub, address(this), router, IV3SwapRouterLike(address(0)), IWETHLike(address(0)), INonfungiblePositionManagerLike(address(0)));
        lp.setToken(address(X), true, 0);
        lp.setToken(address(Y), true, 0);
        _fund(alice, X, 1_000 ether, address(lp));
        _fund(alice, Y, 1_000 ether, address(lp));
        vm.startPrank(alice);
        lp.deposit(address(X), 100 ether, 7, "");
        lp.deposit(address(Y), 100 ether, 7, "");
        vm.stopPrank();
    }

    // ───────────── helpers ─────────────

    function neg(uint256 x) internal pure returns (uint256) {
        return x == 0 ? 0 : FIELD - x;
    }

    function _proof(address tA_, address tB_, uint256 outA, uint256 outB) internal returns (TesselPrivateLP.Proof memory p) {
        p.root = lp.latestRoot();
        p.tokenA = tA_;
        p.tokenB = tB_;
        p.publicAmountA = neg(outA);
        p.publicAmountB = neg(outB);
        p.inNullifier = [nonce * 2, nonce * 2 + 1];
        p.outCommitment = [uint256(keccak256(abi.encode(nonce, "o0"))) % FIELD, uint256(keccak256(abi.encode(nonce, "o1"))) % FIELD];
        nonce++;
    }

    function _ext(uint8 action, bytes memory data, address rel, address feeToken, uint256 fee)
        internal
        pure
        returns (TesselPrivateLP.ExtData memory e)
    {
        e.action = action;
        e.relayer = rel;
        e.feeToken = feeToken;
        e.fee = fee;
        e.actionData = data;
    }

    function _run(TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) internal {
        _approve(p, e);
        lp.transact(p, e);
    }

    function _approve(TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) internal {
        verifier.approve(
            [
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
            ]
        );
    }

    function _openBinData(uint256 x, uint256 y) internal view returns (bytes memory) {
        uint24 a = bin.activeId();
        uint24[] memory ids = new uint24[](3);
        uint256[] memory ax = new uint256[](3);
        uint256[] memory ay = new uint256[](3);
        uint256[] memory mins = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (a - 1, a, a + 1);
        (ay[0], ax[1], ay[1], ax[2]) = (y / 2, x / 2, y / 2, x / 2);
        return abi.encode(TesselPrivateLP.OpenBin(address(bin), ids, ax, ay, mins, a, 0, block.timestamp, POS_OWNER, CHANGE_OWNER));
    }

    function _openBin(uint256 outX, uint256 outY) internal returns (address vault) {
        TesselPrivateLP.Proof memory p = _proof(address(X), address(Y), outX, outY);
        vault = lp.vaultFor(p.inNullifier[0]);
        _run(p, _ext(lp.ACTION_OPEN_BIN(), _openBinData(outX, outY), address(0), address(0), 0));
    }

    function _openRange(uint256 L, uint256 out0, uint256 out1) internal returns (address vault) {
        TesselPrivateLP.Proof memory p = _proof(address(X), address(Y), out0, out1);
        vault = lp.vaultFor(p.inNullifier[0]);
        bytes memory data = abi.encode(TesselPrivateLP.OpenRange(address(range), L, block.timestamp, POS_OWNER, CHANGE_OWNER));
        _run(p, _ext(lp.ACTION_OPEN_RANGE(), data, address(0), address(0), 0));
    }

    function _posData(uint256[] memory amounts) internal view returns (bytes memory) {
        return abi.encode(TesselPrivateLP.PositionAction(amounts, 0, 0, block.timestamp, POS_OWNER, PROCEEDS_OWNER));
    }

    function _act(address vault, uint8 action, uint256[] memory amounts, address rel, address feeToken, uint256 fee) internal {
        _run(_proof(vault, address(0), 1, 0), _ext(action, _posData(amounts), rel, feeToken, fee));
    }

    function _leaves() internal view returns (uint256[] memory) {
        return lp.getCommitments(0, lp.commitmentCount());
    }

    function _has(uint256 leaf) internal view returns (bool) {
        uint256[] memory l = _leaves();
        for (uint256 i; i < l.length; i++) if (l[i] == leaf) return true;
        return false;
    }

    function _backed() internal view {
        assertEq(X.balanceOf(address(lp)), lp.held(address(X)), "X backing");
        assertEq(Y.balanceOf(address(lp)), lp.held(address(Y)), "Y backing");
        assertEq(X.allowance(address(lp), address(bin)) + X.allowance(address(lp), address(range)), 0, "X allowance");
        assertEq(Y.allowance(address(lp), address(bin)) + Y.allowance(address(lp), address(range)), 0, "Y allowance");
    }

    function _swapRange() internal {
        vm.startPrank(bob);
        range.swap(true, 50 ether, 0, bob, block.timestamp);
        range.swap(false, 50 ether, 0, bob, block.timestamp);
        vm.stopPrank();
    }

    // ───────────── open ─────────────

    function test_openBinPutsSharesInAVaultAndWritesNotes() public {
        address vault = _openBin(40 ether, 30 ether);
        (address pool, bool isBin, bool open) = lp.vaults(vault);
        assertEq(pool, address(bin));
        assertTrue(isBin && open);
        uint24 a = bin.activeId();
        assertGt(bin.balanceOf(a - 1, vault), 0);
        assertGt(bin.balanceOf(a, vault), 0);
        assertGt(bin.balanceOf(a + 1, vault), 0);
        assertEq(bin.balanceOf(a, address(lp)), 0, "no shares on the contract");
        assertTrue(_has(lp.commitmentOf(vault, 1, POS_OWNER)), "position note");
        _backed();
        // The pool took at most what left; the rest came back as change notes.
        uint256 usedX = 100 ether - lp.held(address(X));
        uint256 usedY = 100 ether - lp.held(address(Y));
        assertLe(usedX, 40 ether);
        assertLe(usedY, 30 ether);
        if (usedX < 40 ether) assertTrue(_has(lp.commitmentOf(address(X), 40 ether - usedX, CHANGE_OWNER)), "X change");
        if (usedY < 30 ether) assertTrue(_has(lp.commitmentOf(address(Y), 30 ether - usedY, CHANGE_OWNER)), "Y change");
    }

    function test_openRangeMintsToTheVault() public {
        address vault = _openRange(10 ether, 20 ether, 20 ether);
        assertEq(range.balanceOf(vault), 10 ether);
        assertEq(range.balanceOf(address(lp)), 0);
        assertTrue(_has(lp.commitmentOf(vault, 1, POS_OWNER)));
        _backed();
    }

    function test_openRefusesWhatItShould() public {
        // Asks the pool for more than left the private balance.
        TesselPrivateLP.Proof memory p = _proof(address(X), address(Y), 10 ether, 10 ether);
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_OPEN_BIN(), _openBinData(40 ether, 30 ether), address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.OverOutflow.selector);
        lp.transact(p, e);

        // Tokens of the proof are not the pool's.
        p = _proof(address(X), address(tC), 40 ether, 30 ether);
        e = _ext(lp.ACTION_OPEN_BIN(), _openBinData(40 ether, 30 ether), address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.TokensMismatch.selector);
        lp.transact(p, e);

        // A pool the hub does not know.
        TesselBinPool fake = TesselBinPool(address(new MockERC20("Fake", "F", 18)));
        uint24[] memory ids = new uint24[](1);
        uint256[] memory z = new uint256[](1);
        p = _proof(address(X), address(Y), 1 ether, 1 ether);
        e = _ext(
            lp.ACTION_OPEN_BIN(),
            abi.encode(TesselPrivateLP.OpenBin(address(fake), ids, z, z, z, MID, 0, block.timestamp, POS_OWNER, CHANGE_OWNER)),
            address(0),
            address(0),
            0
        );
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.NotAPool.selector);
        lp.transact(p, e);

        // Range data on a bin action.
        p = _proof(address(X), address(Y), 20 ether, 20 ether);
        e = _ext(
            lp.ACTION_OPEN_BIN(),
            abi.encode(TesselPrivateLP.OpenBin(address(range), ids, z, z, z, MID, 0, block.timestamp, POS_OWNER, CHANGE_OWNER)),
            address(0),
            address(0),
            0
        );
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.NotAPool.selector);
        lp.transact(p, e);

        // Paused: no new positions.
        lp.pause();
        p = _proof(address(X), address(Y), 20 ether, 20 ether);
        e = _ext(
            lp.ACTION_OPEN_RANGE(),
            abi.encode(TesselPrivateLP.OpenRange(address(range), 1 ether, block.timestamp, POS_OWNER, CHANGE_OWNER)),
            address(0),
            address(0),
            0
        );
        _approve(p, e);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        lp.transact(p, e);
        _backed();
    }

    function test_openPaysTheRelayerFromWhatLeaves() public {
        TesselPrivateLP.Proof memory p = _proof(address(X), address(Y), 21 ether, 20 ether);
        bytes memory data = abi.encode(TesselPrivateLP.OpenRange(address(range), 10 ether, block.timestamp, POS_OWNER, CHANGE_OWNER));
        _run(p, _ext(lp.ACTION_OPEN_RANGE(), data, relayer, address(X), 1 ether));
        assertEq(X.balanceOf(relayer), 1 ether);
        _backed();
    }

    // ───────────── 43: who can act on a position ─────────────

    /// Item 54: a position note is not a token; a swap cannot spend it.
    function test_aPositionNoteCannotBeSwapped() public {
        address vault = _openRange(10 ether, 20 ether, 20 ether);
        TesselRouter.Hop[] memory h = new TesselRouter.Hop[](1);
        h[0] = TesselRouter.Hop(address(range), true);
        bytes memory data = abi.encode(
            TesselPrivateLP.Swap(0, abi.encode(h), address(Y), 1, block.timestamp, PROCEEDS_OWNER, address(0), false)
        );
        TesselPrivateLP.Proof memory p = _proof(vault, address(0), 1, 0);
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_SWAP(), data, address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.NotAPosition.selector);
        lp.transact(p, e);
    }

    function test_positionActionMustSpendThePositionNote() public {
        address vault = _openRange(10 ether, 20 ether, 20 ether);
        uint256[] memory none = new uint256[](0);
        bytes memory data = _posData(none);
        // No outflow of the vault: nothing proves the note was spent.
        TesselPrivateLP.Proof memory p = _proof(vault, address(0), 0, 0);
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_COLLECT(), data, address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.BadAction.selector);
        lp.transact(p, e);
        // Second token must be empty.
        p = _proof(vault, address(X), 1, 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.BadAction.selector);
        lp.transact(p, e);
        // Not a vault.
        p = _proof(makeAddr("notAVault"), address(0), 1, 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.NotAPosition.selector);
        lp.transact(p, e);
        // A vault token cannot be withdrawn as if it were a token.
        p = _proof(vault, address(0), 1, 0);
        e = _ext(lp.ACTION_WITHDRAW(), "", address(0), address(0), 0);
        e.recipient = eve;
        _approve(p, e);
        vm.expectRevert();
        lp.transact(p, e);
        // The owner cannot turn a vault into a depositable token.
        vm.expectRevert(TesselPrivateLP.VaultNotToken.selector);
        lp.setToken(vault, true, 0);
    }

    function test_collectPaysFeesIntoTheOwnersNote() public {
        address vault = _openRange(100 ether, 100 ether, 100 ether);
        _swapRange();
        uint256 x0 = lp.held(address(X));
        uint256 y0 = lp.held(address(Y));
        uint256 n0 = lp.commitmentCount();
        _act(vault, lp.ACTION_COLLECT(), new uint256[](0), relayer, address(Y), 0.001 ether);
        uint256 gotX = lp.held(address(X)) - x0;
        uint256 gotY = lp.held(address(Y)) - y0;
        assertGt(gotX, 0, "fees in X");
        assertGt(gotY, 0, "fees in Y");
        assertEq(Y.balanceOf(relayer), 0.001 ether, "relayer paid from proceeds");
        assertTrue(_has(lp.commitmentOf(address(X), gotX, PROCEEDS_OWNER)), "X proceeds note");
        assertTrue(_has(lp.commitmentOf(address(Y), gotY, PROCEEDS_OWNER)), "Y proceeds note");
        assertTrue(_has(lp.commitmentOf(vault, 1, POS_OWNER)), "position note again");
        assertEq(lp.commitmentCount(), n0 + 2 + 3, "2 outputs + 2 proceeds + position");
        assertEq(range.balanceOf(vault), 100 ether, "liquidity stays");
        _backed();
    }

    function test_feeAboveProceedsReverts() public {
        address vault = _openRange(10 ether, 20 ether, 20 ether);
        TesselPrivateLP.Proof memory p = _proof(vault, address(0), 1, 0);
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_COLLECT(), _posData(new uint256[](0)), relayer, address(X), 1 ether);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.BadFee.selector);
        lp.transact(p, e);
    }

    function test_proceedsOwnerIsBoundToTheProof() public {
        address vault = _openRange(10 ether, 20 ether, 20 ether);
        TesselPrivateLP.Proof memory p = _proof(vault, address(0), 1, 0);
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_CLOSE(), _posData(new uint256[](0)), address(0), address(0), 0);
        _approve(p, e);
        // A relayer swaps in its own owner value: the proof no longer matches.
        TesselPrivateLP.ExtData memory f = _ext(
            lp.ACTION_CLOSE(),
            abi.encode(TesselPrivateLP.PositionAction(new uint256[](0), 0, 0, block.timestamp, POS_OWNER, 9999)),
            address(0),
            address(0),
            0
        );
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, f);
        lp.transact(p, e);
    }

    function test_rangeRemoveThenClose() public {
        address vault = _openRange(100 ether, 100 ether, 100 ether);
        uint256[] memory part = new uint256[](1);
        part[0] = 40 ether;
        uint256 x0 = lp.held(address(X));
        _act(vault, lp.ACTION_REMOVE(), part, address(0), address(0), 0);
        assertEq(range.balanceOf(vault), 60 ether);
        assertGt(lp.held(address(X)), x0);
        _swapRange();
        _act(vault, lp.ACTION_CLOSE(), new uint256[](0), address(0), address(0), 0);
        assertEq(range.balanceOf(vault), 0);
        (,, bool open) = lp.vaults(vault);
        assertFalse(open);
        _backed();
        // Closed: nothing more to do, the position note is not written again.
        TesselPrivateLP.Proof memory p = _proof(vault, address(0), 1, 0);
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_CLOSE(), _posData(new uint256[](0)), address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.NotAPosition.selector);
        lp.transact(p, e);
    }

    function test_binRemoveThenClose() public {
        address vault = _openBin(40 ether, 30 ether);
        uint24 a = bin.activeId();
        uint256[] memory part = new uint256[](3);
        uint256 before = bin.balanceOf(a, vault);
        part[1] = before / 2;
        _act(vault, lp.ACTION_REMOVE(), part, address(0), address(0), 0);
        assertEq(bin.balanceOf(a, vault), before - part[1]);
        assertGt(bin.balanceOf(a + 1, vault), 0, "other bins untouched");
        // A swap moves the price; close still empties every bin of the position.
        vm.prank(bob);
        bin.swap(true, 30 ether, 0, bob, block.timestamp);
        _act(vault, lp.ACTION_CLOSE(), new uint256[](0), address(0), address(0), 0);
        assertEq(bin.balanceOf(a - 1, vault) + bin.balanceOf(a, vault) + bin.balanceOf(a + 1, vault), 0);
        _backed();
    }

    function test_binCollectIsNotAThing() public {
        address vault = _openBin(40 ether, 30 ether);
        TesselPrivateLP.Proof memory p = _proof(vault, address(0), 1, 0);
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_COLLECT(), _posData(new uint256[](0)), address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.BadAction.selector);
        lp.transact(p, e);
    }

    // ───────────── 44: pause never traps a position ─────────────

    function test_pauseNeverBlocksCollectRemoveClose() public {
        address r = _openRange(100 ether, 100 ether, 100 ether);
        address b = _openBin(40 ether, 30 ether);
        lp.pause();
        _swapRange();
        _act(r, lp.ACTION_COLLECT(), new uint256[](0), address(0), address(0), 0);
        uint256[] memory part = new uint256[](1);
        part[0] = 10 ether;
        _act(r, lp.ACTION_REMOVE(), part, address(0), address(0), 0);
        _act(r, lp.ACTION_CLOSE(), new uint256[](0), address(0), address(0), 0);
        _act(b, lp.ACTION_CLOSE(), new uint256[](0), address(0), address(0), 0);
        // Disallowing the pool's tokens does not trap the proceeds either.
        lp.setToken(address(X), false, 0);
        _backed();
    }

    // ───────────── 40: backing across many actions ─────────────

    function testFuzz_backingHoldsThroughPositions(uint96 a, uint96 b, uint96 cut, bool swapFirst) public {
        uint256 out0 = bound(uint256(a), 2 ether, 90 ether);
        uint256 out1 = bound(uint256(b), 2 ether, 90 ether);
        address r = _openRange(1 ether, out0, out1);
        address v = _openBin(out0 / 10, out1 / 10);
        if (swapFirst) _swapRange();
        uint256[] memory part = new uint256[](1);
        part[0] = bound(uint256(cut), 1, 1 ether);
        _act(r, lp.ACTION_REMOVE(), part, address(0), address(0), 0);
        _backed();
        _act(r, lp.ACTION_CLOSE(), new uint256[](0), address(0), address(0), 0);
        _act(v, lp.ACTION_CLOSE(), new uint256[](0), address(0), address(0), 0);
        _backed();
    }
}
