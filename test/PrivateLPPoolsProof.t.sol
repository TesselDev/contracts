// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {BinPoolDeployer, RangePoolDeployer} from "../src/PoolDeployers.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {VolatilityFee} from "../src/libraries/VolatilityFee.sol";
import {TesselPrivateLP, ITransactVerifier, IV3SwapRouterLike, IWETHLike, INonfungiblePositionManagerLike} from "../src/privacy/TesselPrivateLP.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TransactVerifier} from "../src/privacy/TransactVerifier.sol";
import {PoseidonDeployer} from "../script/PoseidonDeployer.sol";

/// Replays real proofs on a hub-registered range pool (contracts/test/fixtures/private-lp-pools.json, made by
/// sdk/scripts/zk-fixture-lp-pools.ts): open a private position, then close it by spending the position note the
/// contract wrote. Checks that the SDK predicts the vault, the tree and the notes the contract writes (item 43).
/// The setup is deterministic; `test_printSetup` prints the values the fixture script needs.
contract PrivateLPPoolsProofTest is Test {
    uint160 constant Q96 = uint160(1 << 96);
    uint256 constant L = 10 ether;

    TesselHub hub;
    TesselRangePool range;
    TesselPrivateLP lp;
    MockERC20 t0;
    MockERC20 t1;
    string j;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.warp(1_800_000_000);
        PoseidonDeployer.ensure(vm, vm.projectRoot());
        deployCodeTo("Mocks.sol:MockERC20", abi.encode("Global Dollar", "USDG", uint8(18)), 0x1000000000000000000000000000000000000001);
        deployCodeTo("Mocks.sol:MockERC20", abi.encode("Wrapped Ether", "WETH", uint8(18)), 0x2000000000000000000000000000000000000002);
        t0 = MockERC20(0x1000000000000000000000000000000000000001);
        t1 = MockERC20(0x2000000000000000000000000000000000000002);

        BinPoolDeployer bd = new BinPoolDeployer();
        RangePoolDeployer rd = new RangePoolDeployer();
        hub = new TesselHub(address(this), address(this), 2_000, bd, rd);
        bd.setHub(address(hub));
        rd.setHub(address(hub));
        hub.setRangePreset(1, TesselHub.RangePreset({baseFee: 3_000, startFee: 3_000, decaySeconds: 0, enabled: true}));
        range = TesselRangePool(hub.createRangePool(address(t0), address(t1), (Q96 / 10) * 9, (Q96 / 10) * 11, Q96, 1));
        t0.mint(bob, 10_000 ether);
        t1.mint(bob, 10_000 ether);
        vm.startPrank(bob);
        t0.approve(address(range), type(uint256).max);
        t1.approve(address(range), type(uint256).max);
        range.mint(1_000 ether, type(uint256).max, type(uint256).max, bob, block.timestamp);
        vm.stopPrank();

        lp = new TesselPrivateLP(ITransactVerifier(address(new TransactVerifier())), hub, address(this), TesselRouter(address(0)), IV3SwapRouterLike(address(0)), IWETHLike(address(0)), INonfungiblePositionManagerLike(address(0)));
        lp.setToken(address(t0), true, 0);
        lp.setToken(address(t1), true, 0);
        t0.mint(alice, 100 ether);
        t1.mint(alice, 100 ether);
        vm.startPrank(alice);
        t0.approve(address(lp), type(uint256).max);
        t1.approve(address(lp), type(uint256).max);
        vm.stopPrank();
    }

    function test_printSetup() public view {
        (uint256 a0, uint256 a1) = range.amountsForLiquidity(L);
        console2.log("lp", address(lp));
        console2.log("vaultImplementation", lp.vaultImplementation());
        console2.log("range", address(range));
        console2.log("amount0", a0);
        console2.log("amount1", a1);
    }

    function _load(string memory t) internal view returns (TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) {
        uint256[] memory words = vm.parseJsonUintArray(j, string.concat(".", t, ".proof"));
        for (uint256 i; i < 8; i++) p.proof[i] = words[i];
        p.root = vm.parseJsonUint(j, string.concat(".", t, ".root"));
        p.tokenA = vm.parseJsonAddress(j, string.concat(".", t, ".tokenA"));
        p.tokenB = vm.parseJsonAddress(j, string.concat(".", t, ".tokenB"));
        p.publicAmountA = vm.parseJsonUint(j, string.concat(".", t, ".publicAmountA"));
        p.publicAmountB = vm.parseJsonUint(j, string.concat(".", t, ".publicAmountB"));
        uint256[] memory n = vm.parseJsonUintArray(j, string.concat(".", t, ".inNullifier"));
        uint256[] memory o = vm.parseJsonUintArray(j, string.concat(".", t, ".outCommitment"));
        p.inNullifier = [n[0], n[1]];
        p.outCommitment = [o[0], o[1]];
        e.action = uint8(vm.parseJsonUint(j, string.concat(".", t, ".action")));
        e.actionData = vm.parseJsonBytes(j, string.concat(".", t, ".actionData"));
    }

    function test_realProofsOpenAndCloseARangePosition() public {
        j = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/private-lp-pools.json"));
        assertEq(vm.parseJsonAddress(j, ".lp"), address(lp), "setup moved: rerun test_printSetup and the fixture script");
        assertEq(vm.parseJsonAddress(j, ".range"), address(range));

        vm.startPrank(alice);
        lp.deposit(address(t0), 100 ether, vm.parseJsonUint(j, ".depositOwner0"), "");
        lp.deposit(address(t1), 100 ether, vm.parseJsonUint(j, ".depositOwner1"), "");
        vm.stopPrank();

        // Open: the SDK predicted the vault, and the contract wrote the position note the SDK expects.
        (TesselPrivateLP.Proof memory p1, TesselPrivateLP.ExtData memory e1) = _load("open");
        assertEq(p1.root, lp.latestRoot(), "SDK root = contract root");
        address vault = vm.parseJsonAddress(j, ".vault");
        assertEq(lp.vaultFor(p1.inNullifier[0]), vault, "vault address");
        lp.transact(p1, e1);
        assertEq(range.balanceOf(vault), L);

        uint256[] memory leaves = vm.parseJsonUintArray(j, ".leavesAfterOpen");
        uint256[] memory onChain = lp.getCommitments(0, lp.commitmentCount());
        assertEq(onChain.length, leaves.length, "leaf count");
        for (uint256 i; i < leaves.length; i++) assertEq(onChain[i], leaves[i], "tree after open");

        // Close: a real proof spends that position note; the proceeds land in a note for the owner it fixed.
        (TesselPrivateLP.Proof memory p2, TesselPrivateLP.ExtData memory e2) = _load("close");
        assertEq(p2.root, lp.latestRoot(), "SDK root after open");
        uint256 b0 = lp.held(address(t0));
        uint256 b1 = lp.held(address(t1));
        lp.transact(p2, e2);
        assertEq(range.balanceOf(vault), 0);
        (,, bool open) = lp.vaults(vault);
        assertFalse(open);
        uint256 got0 = lp.held(address(t0)) - b0;
        uint256 got1 = lp.held(address(t1)) - b1;
        uint256 owner_ = vm.parseJsonUint(j, ".proceedsOwner");
        uint256[] memory after_ = lp.getCommitments(0, lp.commitmentCount());
        assertEq(after_[after_.length - 2], lp.commitmentOf(address(t0), got0, owner_), "token0 proceeds note");
        assertEq(after_[after_.length - 1], lp.commitmentOf(address(t1), got1, owner_), "token1 proceeds note");
        assertEq(t0.balanceOf(address(lp)), lp.held(address(t0)));
        assertEq(t1.balanceOf(address(lp)), lp.held(address(t1)));

        // The same proof cannot close it twice.
        vm.expectRevert(TesselPrivateLP.AlreadySpent.selector);
        lp.transact(p2, e2);
    }
}
