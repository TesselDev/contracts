// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ApprovingVerifier} from "./PrivateLP.t.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {
    TesselPrivateLP,
    PrivateLPVault,
    IV3SwapRouterLike,
    IWETHLike,
    INonfungiblePositionManagerLike
} from "../src/privacy/TesselPrivateLP.sol";

interface IERC721Like {
    function ownerOf(uint256 id) external view returns (address);
}

interface IV3FactoryLike {
    function getPool(address a, address b, uint24 fee) external view returns (address);
}

interface IV3PoolLike {
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
}

interface ISwapRouter02Like {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata p) external payable returns (uint256);
}

/// docs/INVARIANTS.md items 58-61: Dark Pool positions in Uniswap v3, on a 4663 fork with the real position manager,
/// pools, USDG and WETH. The stand-in verifier accepts exactly the public inputs a test approved (real proofs: the SDK
/// fork cycle). Needs FORK_URL_4663 (for example the local proxy http://127.0.0.1:8552); skipped without it.
contract PrivateLPUniswapTest is Test {
    uint256 constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint256 constant POS_OWNER = 1111;
    uint256 constant CHANGE_OWNER = 2222;
    uint256 constant PROCEEDS_OWNER = 3333;

    INonfungiblePositionManagerLike constant NPM = INonfungiblePositionManagerLike(0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3);
    IV3FactoryLike constant FACTORY = IV3FactoryLike(0x1f7d7550B1b028f7571E69A784071F0205FD2EfA);
    ISwapRouter02Like constant SWAP = ISwapRouter02Like(0xCaf681a66D020601342297493863E78C959E5cb2);
    /// Uniswap WETH/USDG 0.01% pool: a large USDG holder to fund test accounts on the fork.
    address constant USDG_HOLDER = 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca;
    uint24 constant FEE = 500;

    bool on;
    ApprovingVerifier verifier;
    TesselPrivateLP lp;
    IERC20 usdg;
    IWETHLike weth;
    address alice = makeAddr("alice");
    address trader = makeAddr("trader");
    address relayer = makeAddr("relayer");
    uint256 nonce = 1;

    function setUp() public {
        string memory url = vm.envOr("FORK_URL_4663", string(""));
        if (bytes(url).length == 0) return;
        vm.createSelectFork(url);
        on = true;
        string memory d = vm.readFile(string.concat(vm.projectRoot(), "/deployments/4663.json"));
        usdg = IERC20(vm.parseJsonAddress(d, ".USDG"));
        weth = IWETHLike(vm.parseJsonAddress(d, ".WETH"));
        verifier = new ApprovingVerifier();
        lp = new TesselPrivateLP(
            verifier,
            TesselHub(vm.parseJsonAddress(d, ".hub")),
            address(this),
            TesselRouter(vm.parseJsonAddress(d, ".router")),
            IV3SwapRouterLike(address(SWAP)),
            weth,
            NPM
        );
        lp.setToken(address(usdg), true, 0);
        lp.setToken(address(weth), true, 0);

        vm.prank(USDG_HOLDER);
        usdg.transfer(alice, 20_000e6);
        vm.deal(alice, 20 ether);
        vm.startPrank(alice);
        usdg.approve(address(lp), type(uint256).max);
        lp.deposit(address(usdg), 10_000e6, 7, "");
        lp.depositEth{value: 5 ether}(7, "");
        vm.stopPrank();
    }

    modifier fork() {
        if (!on) {
            vm.skip(true);
            return;
        }
        _;
    }

    // ───────────── helpers ─────────────

    function neg(uint256 x) internal pure returns (uint256) {
        return x == 0 ? 0 : FIELD - x;
    }

    function _proof(address a, address b, uint256 outA, uint256 outB) internal returns (TesselPrivateLP.Proof memory p) {
        p.root = lp.latestRoot();
        p.tokenA = a;
        p.tokenB = b;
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

    function _run(TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) internal {
        _approve(p, e);
        lp.transact(p, e);
    }

    /// A range of +-`width` ticks around the 0.05% pool's current tick (spacing 10).
    function _ticks(int24 width) internal view returns (int24 lo, int24 hi) {
        (, int24 tick,,,,,) = IV3PoolLike(FACTORY.getPool(address(weth), address(usdg), FEE)).slot0();
        int24 c = (tick / 10) * 10;
        return (c - width, c + width);
    }

    function _openData(int24 lo, int24 hi) internal view returns (bytes memory) {
        return abi.encode(TesselPrivateLP.OpenUni(FEE, lo, hi, 0, 0, block.timestamp, POS_OWNER, CHANGE_OWNER));
    }

    /// Opens WETH/USDG 0.05% with `outW` WETH and `outU` USDG leaving the notes.
    function _open(uint256 outW, uint256 outU) internal returns (address vault) {
        (int24 lo, int24 hi) = _ticks(200);
        TesselPrivateLP.Proof memory p = _proof(address(weth), address(usdg), outW, outU);
        vault = lp.vaultFor(p.inNullifier[0]);
        _run(p, _ext(lp.ACTION_OPEN_UNI(), _openData(lo, hi), address(0), address(0), 0));
    }

    function _posData(uint256[] memory amounts) internal view returns (bytes memory) {
        return abi.encode(TesselPrivateLP.PositionAction(amounts, 0, 0, block.timestamp, POS_OWNER, PROCEEDS_OWNER));
    }

    function _act(address vault, uint8 action, uint256[] memory amounts, address rel, address feeToken, uint256 fee) internal {
        _run(_proof(vault, address(0), 1, 0), _ext(action, _posData(amounts), rel, feeToken, fee));
    }

    function _none() internal pure returns (uint256[] memory) {
        return new uint256[](0);
    }

    function _liquidity(address vault) internal view returns (uint128 l) {
        (,,,,,,, l,,,,) = NPM.positions(PrivateLPVault(vault).uniTokenId());
    }

    function _has(uint256 c) internal view returns (bool) {
        uint256[] memory all = lp.getCommitments(0, lp.commitmentCount());
        for (uint256 i; i < all.length; i++) {
            if (all[i] == c) return true;
        }
        return false;
    }

    function _backed() internal view {
        assertEq(usdg.balanceOf(address(lp)), lp.held(address(usdg)), "USDG backing");
        assertEq(weth.balanceOf(address(lp)), lp.held(address(weth)), "WETH backing");
        assertEq(address(lp).balance, 0, "no ETH kept");
    }

    /// Swaps both ways through the 0.05% pool so positions in range earn fees.
    function _trade() internal {
        vm.prank(USDG_HOLDER);
        usdg.transfer(trader, 50_000e6);
        vm.deal(trader, 30 ether);
        vm.startPrank(trader);
        weth.deposit{value: 30 ether}();
        weth.approve(address(SWAP), type(uint256).max);
        usdg.approve(address(SWAP), type(uint256).max);
        SWAP.exactInputSingle(ISwapRouter02Like.ExactInputSingleParams(address(weth), address(usdg), FEE, trader, 20 ether, 0, 0));
        SWAP.exactInputSingle(ISwapRouter02Like.ExactInputSingleParams(address(usdg), address(weth), FEE, trader, 30_000e6, 0, 0));
        vm.stopPrank();
    }

    // ───────────── 58: open ─────────────

    function test_uniOpenMintsToTheVault() public fork {
        uint256 hw = lp.held(address(weth));
        uint256 hu = lp.held(address(usdg));
        uint256 n0 = lp.commitmentCount();
        address vault = _open(1 ether, 5_000e6);

        PrivateLPVault v = PrivateLPVault(vault);
        uint256 id = v.uniTokenId();
        assertGt(id, 0);
        assertEq(IERC721Like(address(NPM)).ownerOf(id), vault, "vault owns the NFT");
        assertEq(v.token0(), address(weth));
        assertEq(v.token1(), address(usdg));
        assertGt(_liquidity(vault), 0);

        uint256 usedW = hw - lp.held(address(weth));
        uint256 usedU = hu - lp.held(address(usdg));
        assertGt(usedW, 0);
        assertGt(usedU, 0);
        assertLe(usedW, 1 ether);
        assertLe(usedU, 5_000e6);
        _backed();
        // Nothing stays in the vault, no allowance stays anywhere.
        assertEq(weth.balanceOf(vault), 0);
        assertEq(usdg.balanceOf(vault), 0);
        assertEq(weth.allowance(vault, address(NPM)), 0);
        assertEq(usdg.allowance(vault, address(NPM)), 0);
        assertEq(weth.allowance(address(lp), address(NPM)), 0);
        assertEq(usdg.allowance(address(lp), address(NPM)), 0);

        // Two proof outputs, the change notes that apply, and the position note.
        assertTrue(_has(lp.commitmentOf(vault, 1, POS_OWNER)), "position note");
        if (usedW < 1 ether) assertTrue(_has(lp.commitmentOf(address(weth), 1 ether - usedW, CHANGE_OWNER)), "WETH change");
        if (usedU < 5_000e6) assertTrue(_has(lp.commitmentOf(address(usdg), 5_000e6 - usedU, CHANGE_OWNER)), "USDG change");
        (address pool,, bool open) = lp.vaults(vault);
        assertEq(pool, address(NPM));
        assertTrue(open);
        assertGe(lp.commitmentCount(), n0 + 3);
    }

    function test_uniOpenPaysTheRelayerFromWhatLeaves() public fork {
        (int24 lo, int24 hi) = _ticks(200);
        TesselPrivateLP.Proof memory p = _proof(address(weth), address(usdg), 1 ether, 2_000e6 + 20_000);
        _run(p, _ext(lp.ACTION_OPEN_UNI(), _openData(lo, hi), relayer, address(usdg), 20_000));
        assertEq(usdg.balanceOf(relayer), 20_000);
        _backed();
    }

    // ───────────── 58, 59: refusals ─────────────

    function test_uniOpenRefusesWhatItShould() public fork {
        (int24 lo, int24 hi) = _ticks(200);
        uint8 open = lp.ACTION_OPEN_UNI();
        bytes memory data = _openData(lo, hi);

        // Same token twice.
        TesselPrivateLP.Proof memory p = _proof(address(usdg), address(usdg), 100e6, 100e6);
        TesselPrivateLP.ExtData memory e = _ext(open, data, address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.TokensMismatch.selector);
        lp.transact(p, e);

        // A token that is not allowed (USDG switched off).
        lp.setToken(address(usdg), false, 0);
        p = _proof(address(weth), address(usdg), 1 ether, 1_000e6);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.TokenNotAllowed.selector);
        lp.transact(p, e);
        lp.setToken(address(usdg), true, 0);

        // No pool at that fee tier: the position manager refuses, nothing moves.
        p = _proof(address(weth), address(usdg), 1 ether, 1_000e6);
        TesselPrivateLP.ExtData memory bad =
            _ext(open, abi.encode(TesselPrivateLP.OpenUni(1234, lo, hi, 0, 0, block.timestamp, POS_OWNER, CHANGE_OWNER)), address(0), address(0), 0);
        _approve(p, bad);
        vm.expectRevert();
        lp.transact(p, bad);

        // Minimums the pool cannot meet.
        p = _proof(address(weth), address(usdg), 1 ether, 1_000e6);
        bad = _ext(
            open,
            abi.encode(TesselPrivateLP.OpenUni(FEE, lo, hi, 1 ether, 1_000e6, block.timestamp, POS_OWNER, CHANGE_OWNER)),
            address(0),
            address(0),
            0
        );
        _approve(p, bad);
        vm.expectRevert();
        lp.transact(p, bad);

        // Past the deadline.
        p = _proof(address(weth), address(usdg), 1 ether, 1_000e6);
        bad = _ext(
            open,
            abi.encode(TesselPrivateLP.OpenUni(FEE, lo, hi, 0, 0, block.timestamp - 1, POS_OWNER, CHANGE_OWNER)),
            address(0),
            address(0),
            0
        );
        _approve(p, bad);
        vm.expectRevert();
        lp.transact(p, bad);

        // A position note is not a token to open with.
        address vault = _open(1 ether, 2_000e6);
        p = _proof(vault, address(usdg), 1, 100e6);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.TokenNotAllowed.selector);
        lp.transact(p, e);

        // Paused: no opening.
        lp.pause();
        p = _proof(address(weth), address(usdg), 1 ether, 1_000e6);
        _approve(p, e);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        lp.transact(p, e);
        _backed();
    }

    function test_uniOffWithoutManager() public fork {
        TesselPrivateLP bare = new TesselPrivateLP(
            verifier, lp.hub(), address(this), lp.router(), IV3SwapRouterLike(address(SWAP)), weth, INonfungiblePositionManagerLike(address(0))
        );
        bare.setToken(address(weth), true, 0);
        bare.setToken(address(usdg), true, 0);
        vm.deal(alice, 2 ether);
        vm.startPrank(alice);
        bare.depositEth{value: 1 ether}(7, "");
        usdg.approve(address(bare), type(uint256).max);
        bare.deposit(address(usdg), 1_000e6, 7, "");
        vm.stopPrank();
        (int24 lo, int24 hi) = _ticks(200);
        TesselPrivateLP.Proof memory p;
        p.root = bare.latestRoot();
        p.tokenA = address(weth);
        p.tokenB = address(usdg);
        p.publicAmountA = neg(1 ether);
        p.publicAmountB = neg(1_000e6);
        p.inNullifier = [uint256(91), 92];
        p.outCommitment = [uint256(93), 94];
        TesselPrivateLP.ExtData memory e = _ext(bare.ACTION_OPEN_UNI(), _openData(lo, hi), address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.VenueOff.selector);
        bare.transact(p, e);
    }

    // ───────────── 60: out ─────────────

    function test_uniCollectRemoveClose() public fork {
        address vault = _open(2 ether, 6_000e6);
        uint128 l0 = _liquidity(vault);
        _trade();

        // Collect with the relayer paid in USDG from the proceeds.
        uint256 hu = lp.held(address(usdg));
        uint256 hw = lp.held(address(weth));
        uint256 n0 = lp.commitmentCount();
        _act(vault, lp.ACTION_COLLECT(), _none(), relayer, address(usdg), 1_000);
        assertEq(usdg.balanceOf(relayer), 1_000);
        uint256 gotU = lp.held(address(usdg)) - hu;
        uint256 gotW = lp.held(address(weth)) - hw;
        assertGt(gotU + gotW, 0, "fees came out");
        if (gotU != 0) assertTrue(_has(lp.commitmentOf(address(usdg), gotU, PROCEEDS_OWNER)));
        if (gotW != 0) assertTrue(_has(lp.commitmentOf(address(weth), gotW, PROCEEDS_OWNER)));
        assertTrue(_has(lp.commitmentOf(vault, 1, POS_OWNER)));
        assertEq(_liquidity(vault), l0, "collect keeps the liquidity");
        assertGt(lp.commitmentCount(), n0);
        _backed();

        // Remove half.
        uint256[] memory half = new uint256[](1);
        half[0] = l0 / 2;
        _act(vault, lp.ACTION_REMOVE(), half, address(0), address(0), 0);
        assertEq(_liquidity(vault), l0 - l0 / 2);
        _backed();

        // Close: no liquidity left, nothing owed, vault closed.
        _act(vault, lp.ACTION_CLOSE(), _none(), address(0), address(0), 0);
        assertEq(_liquidity(vault), 0);
        (,,,,,,,,,, uint128 owed0, uint128 owed1) = NPM.positions(PrivateLPVault(vault).uniTokenId());
        assertEq(owed0, 0);
        assertEq(owed1, 0);
        (,, bool open) = lp.vaults(vault);
        assertFalse(open);
        _backed();

        // Closed means closed.
        TesselPrivateLP.Proof memory p = _proof(vault, address(0), 1, 0);
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_COLLECT(), _posData(_none()), address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.NotAPosition.selector);
        lp.transact(p, e);
    }

    function test_uniActionMustSpendThePositionNote() public fork {
        address vault = _open(1 ether, 3_000e6);
        uint8 c = lp.ACTION_COLLECT();
        bytes memory data = _posData(_none());
        TesselPrivateLP.ExtData memory e = _ext(c, data, address(0), address(0), 0);

        TesselPrivateLP.Proof memory p = _proof(vault, address(0), 0, 0); // spends nothing of the vault
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.BadAction.selector);
        lp.transact(p, e);

        p = _proof(vault, address(usdg), 1, 1e6); // takes USDG along
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.BadAction.selector);
        lp.transact(p, e);

        // Remove with no or a zero liquidity amount.
        uint256[] memory zero = new uint256[](1);
        p = _proof(vault, address(0), 1, 0);
        e = _ext(lp.ACTION_REMOVE(), _posData(zero), address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.BadAction.selector);
        lp.transact(p, e);

        // Removing more than the position holds: the position manager refuses.
        uint256[] memory big = new uint256[](1);
        big[0] = uint256(_liquidity(vault)) + 1;
        p = _proof(vault, address(0), 1, 0);
        e = _ext(lp.ACTION_REMOVE(), _posData(big), address(0), address(0), 0);
        _approve(p, e);
        vm.expectRevert();
        lp.transact(p, e);

        // A relayer fee above the proceeds is refused.
        p = _proof(vault, address(0), 1, 0);
        e = _ext(c, data, relayer, address(usdg), 1e12);
        _approve(p, e);
        vm.expectRevert(TesselPrivateLP.BadFee.selector);
        lp.transact(p, e);

        // Only TesselPrivateLP can drive the vault.
        vm.expectRevert(PrivateLPVault.OnlyPrivateLP.selector);
        PrivateLPVault(vault).uniOut(NPM, 0, true, 0, 0, block.timestamp);
        _backed();
    }

    /// forge-config: default.fuzz.runs = 8
    function testFuzz_uniBackingHolds(uint96 w, uint96 u, bool trade) public fork {
        uint256 outW = bound(w, 1e12, 4 ether);
        uint256 outU = bound(u, 1e4, 9_000e6);
        address vault = _open(outW, outU);
        _backed();
        if (trade) _trade();
        _act(vault, lp.ACTION_CLOSE(), _none(), address(0), address(0), 0);
        _backed();
        assertEq(weth.balanceOf(vault), 0);
        assertEq(usdg.balanceOf(vault), 0);
    }

    // ───────────── 61: pause and donations ─────────────

    function test_uniPauseNeverBlocksOut() public fork {
        address vault = _open(2 ether, 6_000e6);
        uint128 l0 = _liquidity(vault);
        lp.pause();
        _act(vault, lp.ACTION_COLLECT(), _none(), address(0), address(0), 0);
        uint256[] memory part = new uint256[](1);
        part[0] = l0 / 3;
        _act(vault, lp.ACTION_REMOVE(), part, address(0), address(0), 0);
        _act(vault, lp.ACTION_CLOSE(), _none(), address(0), address(0), 0);
        assertEq(_liquidity(vault), 0);
        _backed();
    }

    function test_uniDonationToVaultChangesNothing() public fork {
        (int24 lo, int24 hi) = _ticks(200);
        TesselPrivateLP.Proof memory p = _proof(address(weth), address(usdg), 1 ether, 3_000e6);
        address vault = lp.vaultFor(p.inNullifier[0]);
        vm.prank(USDG_HOLDER);
        usdg.transfer(vault, 777e6); // before the vault exists
        uint256 hu = lp.held(address(usdg));
        _run(p, _ext(lp.ACTION_OPEN_UNI(), _openData(lo, hi), address(0), address(0), 0));
        assertEq(usdg.balanceOf(vault), 777e6, "the donation stays in the vault");
        _backed();

        vm.prank(USDG_HOLDER);
        usdg.transfer(vault, 1e6); // and after
        _act(vault, lp.ACTION_CLOSE(), _none(), address(0), address(0), 0);
        assertEq(usdg.balanceOf(vault), 778e6, "close does not pay out the donation");
        assertLe(lp.held(address(usdg)), hu, "proceeds are at most what went in (no trades)");
        _backed();
    }
}
