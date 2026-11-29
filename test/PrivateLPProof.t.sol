// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {TesselPrivateLP, ITransactVerifier, IV3SwapRouterLike, IWETHLike, INonfungiblePositionManagerLike} from "../src/privacy/TesselPrivateLP.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TransactVerifier} from "../src/privacy/TransactVerifier.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {PoseidonDeployer} from "../script/PoseidonDeployer.sol";

/// Replays real proofs (contracts/test/fixtures/private-lp.json, made by sdk/scripts/zk-fixture-lp.ts with the key
/// from sdk/scripts/zk-build-lp.sh) against TesselPrivateLP and the generated verifier: the circuit, the SDK's tree
/// and the contract agree, and a real proof stays bound to everything it commits to (items 40-42, 45).
contract PrivateLPProofTest is Test {
    TesselPrivateLP lp;
    MockERC20 usd;
    MockERC20 weth;
    string j;
    address funder = makeAddr("funder");

    function setUp() public {
        PoseidonDeployer.ensure(vm, vm.projectRoot());
        j = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/private-lp.json"));
        address u = vm.parseJsonAddress(j, ".usdg");
        address w = vm.parseJsonAddress(j, ".weth");
        deployCodeTo("Mocks.sol:MockERC20", abi.encode("Global Dollar", "USDG", uint8(6)), u);
        deployCodeTo("Mocks.sol:MockERC20", abi.encode("Wrapped Ether", "WETH", uint8(18)), w);
        usd = MockERC20(u);
        weth = MockERC20(w);
        lp = new TesselPrivateLP(ITransactVerifier(address(new TransactVerifier())), TesselHub(address(0)), address(this), TesselRouter(address(0)), IV3SwapRouterLike(address(0)), IWETHLike(address(0)), INonfungiblePositionManagerLike(address(0)));
        lp.setToken(u, true, 0);
        lp.setToken(w, true, 0);
        usd.mint(funder, 100e6);
        weth.mint(funder, 1e18);
        vm.startPrank(funder);
        usd.approve(address(lp), type(uint256).max);
        weth.approve(address(lp), type(uint256).max);
        vm.stopPrank();
    }

    function _deposits() internal {
        for (uint256 i; i < 2; i++) {
            string memory k = string.concat(".deposits[", vm.toString(i), "]");
            vm.prank(funder);
            uint256 c = lp.deposit(
                vm.parseJsonAddress(j, string.concat(k, ".token")),
                vm.parseJsonUint(j, string.concat(k, ".amount")),
                vm.parseJsonUint(j, string.concat(k, ".owner")),
                ""
            );
            assertEq(c, vm.parseJsonUint(j, string.concat(k, ".commitment")), "deposit commitment");
        }
    }

    function _load(string memory t) internal view returns (TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) {
        uint256[] memory words = vm.parseJsonUintArray(j, string.concat(".", t, ".proof"));
        require(words.length == 8, "fixture proof");
        for (uint256 i; i < 8; i++) p.proof[i] = words[i];
        p.root = vm.parseJsonUint(j, string.concat(".", t, ".root"));
        p.tokenA = address(usd);
        p.tokenB = address(weth);
        p.publicAmountA = vm.parseJsonUint(j, string.concat(".", t, ".publicAmountA"));
        p.publicAmountB = vm.parseJsonUint(j, string.concat(".", t, ".publicAmountB"));
        uint256[] memory n = vm.parseJsonUintArray(j, string.concat(".", t, ".inNullifier"));
        uint256[] memory o = vm.parseJsonUintArray(j, string.concat(".", t, ".outCommitment"));
        p.inNullifier = [n[0], n[1]];
        p.outCommitment = [o[0], o[1]];
        e.action = uint8(vm.parseJsonUint(j, string.concat(".", t, ".action")));
        e.recipient = vm.parseJsonAddress(j, string.concat(".", t, ".recipient"));
        e.relayer = vm.parseJsonAddress(j, string.concat(".", t, ".relayer"));
        e.feeToken = vm.parseJsonAddress(j, string.concat(".", t, ".feeToken"));
        e.fee = vm.parseJsonUint(j, string.concat(".", t, ".fee"));
    }

    function test_realProofsRunTheWholeCycle() public {
        _deposits();
        (TesselPrivateLP.Proof memory p1, TesselPrivateLP.ExtData memory e1) = _load("tx1");
        assertEq(p1.root, lp.latestRoot(), "SDK root = contract root");
        lp.transact(p1, e1);
        assertEq(usd.balanceOf(e1.recipient), 29e6);
        assertEq(usd.balanceOf(e1.relayer), 1e6);

        (TesselPrivateLP.Proof memory p2, TesselPrivateLP.ExtData memory e2) = _load("tx2");
        lp.transact(p2, e2);
        assertEq(usd.balanceOf(e2.relayer), 2e6);

        (TesselPrivateLP.Proof memory p3, TesselPrivateLP.ExtData memory e3) = _load("tx3");
        lp.transact(p3, e3);
        assertEq(usd.balanceOf(e3.recipient), 69e6);

        // 100 in, 29 + 1 + 1 + 69 out; the WETH note is still private.
        assertEq(lp.held(address(usd)), 0);
        assertEq(usd.balanceOf(address(lp)), 0);
        assertEq(lp.held(address(weth)), 1e18);
        uint256[] memory leaves = vm.parseJsonUintArray(j, ".leaves");
        assertEq(lp.commitmentCount(), leaves.length);
        uint256[] memory onChain = lp.getCommitments(0, leaves.length);
        for (uint256 i; i < leaves.length; i++) assertEq(onChain[i], leaves[i], "tree order");
    }

    function test_realProofCannotBeReplayed() public {
        _deposits();
        (TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) = _load("tx1");
        lp.transact(p, e);
        vm.expectRevert(TesselPrivateLP.AlreadySpent.selector);
        lp.transact(p, e);
    }

    function test_realProofIsBoundToItsExtData() public {
        _deposits();
        (TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) = _load("tx1");
        address[3] memory thieves = [makeAddr("frontrunner"), e.relayer, address(this)];
        for (uint256 i; i < 3; i++) {
            (, TesselPrivateLP.ExtData memory f) = _load("tx1");
            f.recipient = thieves[i] == e.relayer ? address(1) : thieves[i];
            vm.expectRevert(TesselPrivateLP.BadProof.selector);
            lp.transact(p, f);
        }
        (, TesselPrivateLP.ExtData memory g) = _load("tx1");
        g.relayer = makeAddr("otherRelayer");
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, g);
        (, g) = _load("tx1");
        g.fee = 2e6;
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, g);
        (, g) = _load("tx1");
        g.encryptedOutput0 = hex"01";
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, g);
        lp.transact(p, e);
    }

    function test_realProofIsBoundToItsPublicInputs() public {
        _deposits();
        (TesselPrivateLP.Proof memory q, TesselPrivateLP.ExtData memory e) = _load("tx1");
        q.publicAmountA = q.publicAmountA - 1; // one unit more out
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(q, e);
        (q,) = _load("tx1");
        q.outCommitment[0] = q.outCommitment[0] ^ 1;
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(q, e);
        (q,) = _load("tx1");
        q.inNullifier[1] = q.inNullifier[1] ^ 1;
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(q, e);
        (q,) = _load("tx1");
        q.tokenB = makeAddr("otherToken");
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(q, e);
    }

    function testFuzz_tamperedProofWordNeverVerifies(uint8 word, uint256 delta) public {
        _deposits();
        (TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) = _load("tx1");
        uint256 i = bound(uint256(word), uint256(0), uint256(7));
        delta = bound(delta, uint256(1), type(uint128).max);
        unchecked {
            p.proof[i] = p.proof[i] + delta;
        }
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, e);
    }
}
