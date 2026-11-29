// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Base} from "./utils/Base.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {ApprovingVerifier} from "./PrivateLP.t.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselPrivateLP, IV3SwapRouterLike, IWETHLike, INonfungiblePositionManagerLike} from "../src/privacy/TesselPrivateLP.sol";
import {PoseidonDeployer} from "../script/PoseidonDeployer.sol";

/// WETH that wraps and unwraps real ETH 1:1 (mint stays available for seeding pools; tests deal ETH to back it).
contract MockWETH is MockERC20 {
    constructor() MockERC20("Wrapped Ether", "WETH", 18) {}

    function deposit() external payable {
        _mint(msg.sender, msg.value);
    }

    function withdraw(uint256 wad) external {
        _burn(msg.sender, wad);
        (bool ok,) = msg.sender.call{value: wad}("");
        require(ok, "eth");
    }
}

/// Stand-in for Uniswap SwapRouter02 `exactInput`: pays `rate`/1e18 of the input in the path's last token. `shortPay`
/// pays less than it reports; `takeLess` pulls one unit less than `amountIn`.
contract MockV3Router {
    uint256 public rate = 2e18;
    bool public shortPay;
    bool public takeLess;

    function set(uint256 r, bool s, bool t) external {
        (rate, shortPay, takeLess) = (r, s, t);
    }

    function exactInput(IV3SwapRouterLike.ExactInputParams calldata p) external payable returns (uint256 out) {
        bytes memory path = p.path;
        address tin;
        address tout;
        uint256 last = path.length - 20;
        assembly {
            tin := shr(96, mload(add(path, 32)))
            tout := shr(96, mload(add(add(path, 32), last)))
        }
        MockERC20(tin).transferFrom(msg.sender, address(this), takeLess ? p.amountIn - 1 : p.amountIn);
        out = p.amountIn * rate / 1e18;
        require(out >= p.amountOutMinimum, "Too little received");
        MockERC20(tout).mint(p.recipient, shortPay ? out / 2 : out);
    }
}

contract RejectsEth {
    receive() external payable {
        revert("no");
    }
}

/// docs/INVARIANTS.md items 51–56: private swap and native ETH in the Dark Pool. The stand-in verifier accepts exactly the
/// public inputs a test approved; binding of the real proof to `ExtData` is item 42 (PrivateLPProof.t.sol).
contract PrivateLPSwapTest is Base {
    uint256 constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint256 constant OUT_OWNER = 4444;

    ApprovingVerifier verifier;
    TesselPrivateLP lp;
    TesselBinPool bin;
    MockWETH weth;
    MockERC20 usd;
    MockV3Router v3;
    address relayer = makeAddr("relayer");
    address fresh = makeAddr("fresh");
    uint256 nonce = 1;

    function setUp() public override {
        super.setUp();
        PoseidonDeployer.ensure(vm, vm.projectRoot());
        weth = new MockWETH();
        usd = tA;
        v3 = new MockV3Router();
        bin = TesselBinPool(hub.createBinPool(address(weth), address(usd), STEP, MID));
        _seedBinPool(bin, bob, 100 ether);
        vm.deal(address(weth), 10_000 ether); // backs minted WETH for unwrapping

        verifier = new ApprovingVerifier();
        lp = new TesselPrivateLP(verifier, hub, address(this), router, IV3SwapRouterLike(address(v3)), IWETHLike(address(weth)), INonfungiblePositionManagerLike(address(0)));
        lp.setToken(address(usd), true, 0);
        lp.setToken(address(weth), true, 0);
        _fund(alice, usd, 1_000 ether, address(lp));
        _fund(alice, weth, 1_000 ether, address(lp));
        vm.startPrank(alice);
        lp.deposit(address(usd), 100 ether, 7, "");
        lp.deposit(address(weth), 100 ether, 7, "");
        vm.stopPrank();
    }

    // ───────────── helpers ─────────────

    function neg(uint256 x) internal pure returns (uint256) {
        return x == 0 ? 0 : FIELD - x;
    }

    function _proof(address tokenA, address tokenB, uint256 outA, uint256 outB) internal returns (TesselPrivateLP.Proof memory p) {
        p.root = lp.latestRoot();
        p.tokenA = tokenA;
        p.tokenB = tokenB;
        p.publicAmountA = neg(outA);
        p.publicAmountB = neg(outB);
        p.inNullifier = [nonce * 2, nonce * 2 + 1];
        p.outCommitment = [uint256(keccak256(abi.encode(nonce, "o0"))) % FIELD, uint256(keccak256(abi.encode(nonce, "o1"))) % FIELD];
        nonce++;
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

    function _hops(bool dir) internal view returns (bytes memory) {
        TesselRouter.Hop[] memory h = new TesselRouter.Hop[](1);
        h[0] = TesselRouter.Hop(address(bin), dir);
        return abi.encode(h);
    }

    /// Bin pool direction that sells `tokenIn`.
    function _dir(address tokenIn) internal view returns (bool) {
        return address(bin.tokenX()) == tokenIn;
    }

    function _swapData(uint8 venue, bytes memory route, address tokenOut, uint256 minOut, address recipient, bool asEth)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(TesselPrivateLP.Swap(venue, route, tokenOut, minOut, block.timestamp + 120, OUT_OWNER, recipient, asEth));
    }

    function _ext(uint8 action, bytes memory data, address rel, address feeToken, uint256 fee, address recipient)
        internal
        pure
        returns (TesselPrivateLP.ExtData memory e)
    {
        e.action = action;
        e.recipient = recipient;
        e.relayer = rel;
        e.feeToken = feeToken;
        e.fee = fee;
        e.actionData = data;
    }

    function _swapExt(bytes memory data) internal view returns (TesselPrivateLP.ExtData memory) {
        return _ext(lp.ACTION_SWAP(), data, address(0), address(0), 0, address(0));
    }

    function _run(TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e) internal {
        _approve(p, e);
        lp.transact(p, e);
    }

    function _expect(TesselPrivateLP.Proof memory p, TesselPrivateLP.ExtData memory e, bytes4 err) internal {
        _approve(p, e);
        vm.expectRevert(err);
        lp.transact(p, e);
    }

    function _v3Path(address a, address b) internal pure returns (bytes memory) {
        return abi.encodePacked(a, uint24(100), b);
    }

    function _has(uint256 leaf) internal view returns (bool) {
        uint256[] memory l = lp.getCommitments(0, lp.commitmentCount());
        for (uint256 i; i < l.length; i++) if (l[i] == leaf) return true;
        return false;
    }

    function _backed() internal view {
        assertEq(usd.balanceOf(address(lp)), lp.held(address(usd)), "usd backing");
        assertEq(weth.balanceOf(address(lp)), lp.held(address(weth)), "weth backing");
        assertEq(address(lp).balance, 0, "no ETH kept");
        assertEq(usd.allowance(address(lp), address(router)) + usd.allowance(address(lp), address(v3)), 0, "usd allowance");
        assertEq(weth.allowance(address(lp), address(router)) + weth.allowance(address(lp), address(v3)), 0, "weth allowance");
        assertEq(usd.balanceOf(address(router)) + weth.balanceOf(address(router)), 0, "router holds nothing");
    }

    // ───────────── swap into a note (51, 52) ─────────────

    function test_swapThroughTesselWritesTheOutputNote() public {
        uint256 usdBefore = lp.held(address(usd));
        uint256 quote;
        {
            TesselRouter.Hop[] memory h = abi.decode(_hops(_dir(address(weth))), (TesselRouter.Hop[]));
            (quote,) = router.quoteExactIn(h, 10 ether);
        }
        _run(_proof(address(weth), address(0), 10 ether, 0), _swapExt(_swapData(0, _hops(_dir(address(weth))), address(usd), 1, address(0), false)));
        uint256 got = lp.held(address(usd)) - usdBefore;
        assertEq(got, quote, "output = router quote");
        assertEq(lp.held(address(weth)), 90 ether, "exactly the amount in left");
        assertTrue(_has(lp.commitmentOf(address(usd), got, OUT_OWNER)), "output note");
        _backed();
    }

    function test_swapThroughUniswapWritesTheOutputNote() public {
        _run(_proof(address(usd), address(0), 10 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 20 ether, address(0), false)));
        assertEq(lp.held(address(usd)), 90 ether);
        assertEq(lp.held(address(weth)), 120 ether);
        assertTrue(_has(lp.commitmentOf(address(weth), 20 ether, OUT_OWNER)));
        _backed();
    }

    function test_relayerFeeComesOutOfTheInputSide() public {
        TesselPrivateLP.ExtData memory e = _ext(lp.ACTION_SWAP(), _swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false), relayer, address(usd), 0.5 ether, address(0));
        _run(_proof(address(usd), address(0), 10 ether, 0), e);
        assertEq(usd.balanceOf(relayer), 0.5 ether, "relayer gets exactly the fee");
        assertEq(lp.held(address(weth)), 100 ether + 19 ether, "9.5 in at rate 2");
        _backed();
        // A fee in the output token is refused: nothing of it leaves the notes.
        e = _ext(lp.ACTION_SWAP(), _swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false), relayer, address(weth), 0.5 ether, address(0));
        _expect(_proof(address(usd), address(0), 10 ether, 0), e, TesselPrivateLP.BadFee.selector);
    }

    // ───────────── swap out to a recipient, ETH out (53, 55) ─────────────

    function test_swapCanPayARecipientDirectly() public {
        _run(_proof(address(usd), address(0), 10 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, fresh, false)));
        assertEq(weth.balanceOf(fresh), 20 ether);
        assertEq(lp.held(address(weth)), 100 ether, "no note, nothing kept");
        _backed();
    }

    function test_swapCanPayARecipientInEth() public {
        _run(_proof(address(usd), address(0), 10 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, fresh, true)));
        assertEq(fresh.balance, 20 ether, "native ETH");
        assertEq(weth.balanceOf(fresh), 0);
        _backed();
        // ETH out of a swap that does not end in WETH is refused.
        _expect(_proof(address(weth), address(0), 1 ether, 0), _swapExt(_swapData(1, _v3Path(address(weth), address(usd)), address(usd), 1, fresh, true)), TesselPrivateLP.NoEth.selector);
    }

    // ───────────── route rules (54) ─────────────

    function test_routeRulesHold() public {
        MockERC20 other = tC;
        // Route starts somewhere else than the spent token.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, _v3Path(address(weth), address(usd)), address(usd), 1, address(0), false)), TesselPrivateLP.BadRoute.selector);
        // Route ends somewhere else than tokenOut.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, abi.encodePacked(address(usd), uint24(100), address(weth), uint24(100), address(other)), address(weth), 1, address(0), false)), TesselPrivateLP.BadRoute.selector);
        // Through a token that is not allowed.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, abi.encodePacked(address(usd), uint24(100), address(other), uint24(100), address(weth)), address(weth), 1, address(0), false)), TesselPrivateLP.BadRoute.selector);
        // Output token not allowed.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(other)), address(other), 1, address(0), false)), TesselPrivateLP.BadRoute.selector);
        // Malformed path.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, abi.encodePacked(address(usd), uint24(100)), address(weth), 1, address(0), false)), TesselPrivateLP.BadRoute.selector);
        // No minimum, or the same token.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 0, address(0), false)), TesselPrivateLP.BadRoute.selector);
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(usd)), address(usd), 1, address(0), false)), TesselPrivateLP.BadRoute.selector);
        // Tessel hop whose input is not the spent token.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(0, _hops(_dir(address(weth))), address(usd), 1, address(0), false)), TesselPrivateLP.BadRoute.selector);
        // Unknown venue.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(9, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false)), TesselPrivateLP.VenueOff.selector);
        // A second token side, or nothing in.
        _expect(_proof(address(usd), address(weth), 1 ether, 1 ether), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false)), TesselPrivateLP.BadAction.selector);
        _expect(_proof(address(usd), address(0), 0, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false)), TesselPrivateLP.ZeroAmount.selector);
    }

    function test_tesselRouteOnlyUsesHubPools() public {
        TesselRouter.Hop[] memory h = new TesselRouter.Hop[](1);
        h[0] = TesselRouter.Hop(address(0xBEEF), true);
        TesselPrivateLP.Proof memory p = _proof(address(usd), address(0), 1 ether, 0);
        TesselPrivateLP.ExtData memory e = _swapExt(_swapData(0, abi.encode(h), address(weth), 1, address(0), false));
        _approve(p, e);
        vm.expectRevert(abi.encodeWithSelector(TesselRouter.UnknownPool.selector, address(0xBEEF)));
        lp.transact(p, e);
    }

    function test_venueOffWhenNotSet() public {
        TesselPrivateLP bare = new TesselPrivateLP(verifier, hub, address(this), TesselRouter(address(0)), IV3SwapRouterLike(address(0)), IWETHLike(address(0)), INonfungiblePositionManagerLike(address(0)));
        bare.setToken(address(usd), true, 0);
        bare.setToken(address(weth), true, 0);
        vm.prank(alice);
        usd.approve(address(bare), type(uint256).max);
        vm.prank(alice);
        bare.deposit(address(usd), 10 ether, 7, "");
        lp = bare; // helpers read the root from `lp`
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false)), TesselPrivateLP.VenueOff.selector);
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(0, _hops(_dir(address(usd))), address(weth), 1, address(0), false)), TesselPrivateLP.VenueOff.selector);
    }

    // ───────────── slippage, deadline, lying venue (51, 52) ─────────────

    function test_minimumAndDeadlineHold() public {
        // Uniswap pays 20 for 10; asking 21 fails.
        TesselPrivateLP.Proof memory p = _proof(address(usd), address(0), 10 ether, 0);
        TesselPrivateLP.ExtData memory e = _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 21 ether, address(0), false));
        _approve(p, e);
        vm.expectRevert(bytes("Too little received"));
        lp.transact(p, e);

        bytes memory late = abi.encode(TesselPrivateLP.Swap(1, _v3Path(address(usd), address(weth)), address(weth), 1, block.timestamp - 1, OUT_OWNER, address(0), false));
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(late), TesselPrivateLP.Expired.selector);
    }

    function test_aVenueThatPaysLessOrTakesLessIsRefused() public {
        v3.set(2e18, true, false); // reports 20, pays 10
        _expect(_proof(address(usd), address(0), 10 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 15 ether, address(0), false)), TesselPrivateLP.Slippage.selector);
        v3.set(2e18, false, true); // pulls one unit less than the amount in
        _expect(_proof(address(usd), address(0), 10 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false)), TesselPrivateLP.WrongAmount.selector);
        _backed();
    }

    // ───────────── binding, pause, cap (52, 56) ─────────────

    function test_aRelayerCannotChangeTheSwap() public {
        TesselPrivateLP.Proof memory p = _proof(address(usd), address(0), 10 ether, 0);
        TesselPrivateLP.ExtData memory e = _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 20 ether, address(0), false));
        _approve(p, e);
        TesselPrivateLP.ExtData memory changed = _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false));
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, changed);
        changed = _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 20 ether, relayer, false));
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, changed);
        // The same proof cannot be sent as a withdrawal.
        changed = _ext(lp.ACTION_WITHDRAW(), e.actionData, address(0), address(0), 0, relayer);
        vm.expectRevert(TesselPrivateLP.BadProof.selector);
        lp.transact(p, changed);
        lp.transact(p, e);
        vm.expectRevert(TesselPrivateLP.AlreadySpent.selector);
        lp.transact(p, e);
    }

    function test_pauseStopsSwapsAndEthDepositsButNotWithdrawals() public {
        lp.pause();
        _expect(_proof(address(usd), address(0), 1 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false)), Pausable.EnforcedPause.selector);
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        lp.depositEth{value: 1 ether}(7, "");
        _run(_proof(address(weth), address(0), 1 ether, 0), _ext(lp.ACTION_WITHDRAW(), abi.encode(TesselPrivateLP.Withdraw(true)), address(0), address(0), 0, fresh));
        assertEq(fresh.balance, 1 ether);
    }

    function test_swapIntoANoteRespectsTheCap() public {
        lp.setToken(address(weth), true, 110 ether);
        _expect(_proof(address(usd), address(0), 10 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, address(0), false)), TesselPrivateLP.CapReached.selector);
        // Paid out directly, nothing new is held, so the cap does not apply.
        _run(_proof(address(usd), address(0), 10 ether, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, fresh, false)));
        assertEq(weth.balanceOf(fresh), 20 ether);
    }

    // ───────────── native ETH (55) ─────────────

    function test_depositEthWritesAWethNote() public {
        vm.deal(alice, 2 ether);
        vm.prank(alice);
        uint256 c = lp.depositEth{value: 1.5 ether}(99, "");
        assertEq(c, lp.commitmentOf(address(weth), 1.5 ether, 99));
        assertEq(lp.held(address(weth)), 101.5 ether);
        _backed();
    }

    function test_depositEthRefusesWhatItShould() public {
        vm.deal(alice, 10 ether);
        vm.prank(alice);
        vm.expectRevert(TesselPrivateLP.ZeroAmount.selector);
        lp.depositEth{value: 0}(7, "");
        lp.setToken(address(weth), true, 100.5 ether);
        vm.prank(alice);
        vm.expectRevert(TesselPrivateLP.CapReached.selector);
        lp.depositEth{value: 1 ether}(7, "");
        lp.setToken(address(weth), false, 0);
        vm.prank(alice);
        vm.expectRevert(TesselPrivateLP.TokenNotAllowed.selector);
        lp.depositEth{value: 1 ether}(7, "");

        TesselPrivateLP bare = new TesselPrivateLP(verifier, hub, address(this), router, IV3SwapRouterLike(address(0)), IWETHLike(address(0)), INonfungiblePositionManagerLike(address(0)));
        vm.prank(alice);
        vm.expectRevert(TesselPrivateLP.NoEth.selector);
        bare.depositEth{value: 1 ether}(7, "");
    }

    function test_withdrawAsEth() public {
        _run(_proof(address(weth), address(0), 3 ether, 0), _ext(lp.ACTION_WITHDRAW(), abi.encode(TesselPrivateLP.Withdraw(true)), relayer, address(weth), 0.01 ether, fresh));
        assertEq(fresh.balance, 2.99 ether, "ETH to the recipient");
        assertEq(weth.balanceOf(relayer), 0.01 ether, "fee stays WETH");
        _backed();
        // Two tokens: only the WETH side turns into ETH.
        _run(_proof(address(usd), address(weth), 5 ether, 1 ether), _ext(lp.ACTION_WITHDRAW(), abi.encode(TesselPrivateLP.Withdraw(true)), address(0), address(0), 0, fresh));
        assertEq(usd.balanceOf(fresh), 5 ether);
        assertEq(fresh.balance, 3.99 ether);
        _backed();
        // No WETH side at all: refused.
        _expect(_proof(address(usd), address(0), 1 ether, 0), _ext(lp.ACTION_WITHDRAW(), abi.encode(TesselPrivateLP.Withdraw(true)), address(0), address(0), 0, fresh), TesselPrivateLP.NoEth.selector);
        // Old encoding (empty action data) still pays WETH.
        _run(_proof(address(weth), address(0), 1 ether, 0), _ext(lp.ACTION_WITHDRAW(), "", address(0), address(0), 0, fresh));
        assertEq(weth.balanceOf(fresh), 1 ether);
    }

    function test_ethToARecipientThatRefusesItFails() public {
        address r = address(new RejectsEth());
        _expect(_proof(address(weth), address(0), 1 ether, 0), _ext(lp.ACTION_WITHDRAW(), abi.encode(TesselPrivateLP.Withdraw(true)), address(0), address(0), 0, r), TesselPrivateLP.EthSendFailed.selector);
    }

    function test_onlyWethMaySendEth() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(lp).call{value: 1 ether}("");
        assertFalse(ok);
    }

    // ───────────── full flow and backing ─────────────

    /// The owner's case: ETH in from one wallet, USDG out to a fresh one, the wallet never on the swap.
    function test_ethInUsdgOut() public {
        vm.deal(eve, 1 ether);
        vm.prank(eve);
        lp.depositEth{value: 1 ether}(55, "");
        _run(_proof(address(weth), address(0), 1 ether, 0), _ext(lp.ACTION_SWAP(), _swapData(1, _v3Path(address(weth), address(usd)), address(usd), 1, fresh, false), relayer, address(weth), 0.001 ether, address(0)));
        assertEq(usd.balanceOf(fresh), 1.998 ether, "0.999 WETH at rate 2");
        assertEq(weth.balanceOf(relayer), 0.001 ether);
        _backed();
    }

    function testFuzz_backingHoldsAcrossSwaps(uint256 a, uint256 b, bool viaTessel) public {
        a = bound(a, 1e6, 50 ether);
        b = bound(b, 1e6, 50 ether);
        if (viaTessel) {
            _run(_proof(address(weth), address(0), a, 0), _swapExt(_swapData(0, _hops(_dir(address(weth))), address(usd), 1, address(0), false)));
            _run(_proof(address(usd), address(0), b, 0), _swapExt(_swapData(0, _hops(_dir(address(usd))), address(weth), 1, address(0), false)));
        } else {
            _run(_proof(address(weth), address(0), a, 0), _swapExt(_swapData(1, _v3Path(address(weth), address(usd)), address(usd), 1, address(0), false)));
            _run(_proof(address(usd), address(0), b, 0), _swapExt(_swapData(1, _v3Path(address(usd), address(weth)), address(weth), 1, fresh, true)));
        }
        _backed();
    }
}
