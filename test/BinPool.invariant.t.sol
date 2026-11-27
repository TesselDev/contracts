// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Base} from "./utils/Base.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {MockERC20} from "./utils/Mocks.sol";

contract BinHandler is Test {
    TesselBinPool public pool;
    MockERC20 public X;
    MockERC20 public Y;
    address[3] public actors;
    uint24[] public ids;
    mapping(uint24 => bool) public seen;

    constructor(TesselBinPool p, address[3] memory a) {
        pool = p;
        X = MockERC20(address(p.tokenX()));
        Y = MockERC20(address(p.tokenY()));
        actors = a;
        for (uint256 i; i < 3; ++i) {
            X.mint(a[i], 1e30);
            Y.mint(a[i], 1e30);
            vm.startPrank(a[i]);
            X.approve(address(p), type(uint256).max);
            Y.approve(address(p), type(uint256).max);
            vm.stopPrank();
        }
        uint24 active = p.activeId();
        for (uint24 d; d <= 20; ++d) {
            _track(active - 10 + d);
        }
    }

    function _track(uint24 id) internal {
        if (!seen[id]) {
            seen[id] = true;
            ids.push(id);
        }
    }

    function idCount() external view returns (uint256) {
        return ids.length;
    }

    function swap(uint256 who, bool dir, uint256 amt) external {
        address a = actors[who % 3];
        amt = bound(amt, 1, 50 ether);
        vm.prank(a);
        try pool.swap(dir, amt, 0, a, block.timestamp) {} catch {}
        vm.warp(block.timestamp + (amt % 90));
    }

    function deposit(uint256 who, uint256 offset, uint256 amt) external {
        address a = actors[who % 3];
        uint24 active = pool.activeId();
        uint24 id = active - 10 + uint24(offset % 21);
        amt = bound(amt, 1e4, 20 ether);
        uint24[] memory i_ = new uint24[](1);
        uint256[] memory ax = new uint256[](1);
        uint256[] memory ay = new uint256[](1);
        uint256[] memory m = new uint256[](1);
        i_[0] = id;
        if (id >= active) ax[0] = amt;
        if (id <= active) ay[0] = amt;
        vm.prank(a);
        try pool.addLiquidity(TesselBinPool.AddParams(i_, ax, ay, m, active, 0, a, block.timestamp)) {
            _track(id);
        } catch {}
    }

    function withdraw(uint256 who, uint256 idx, uint256 frac) external {
        if (ids.length == 0) return;
        address a = actors[who % 3];
        uint24 id = ids[idx % ids.length];
        uint256 bal = pool.balanceOf(id, a);
        if (bal == 0) return;
        uint256 s = (bal * bound(frac, 1, 100)) / 100;
        if (s == 0) return;
        uint24[] memory i_ = new uint24[](1);
        uint256[] memory amts = new uint256[](1);
        i_[0] = id;
        amts[0] = s;
        vm.prank(a);
        pool.removeLiquidity(i_, amts, 0, 0, a, block.timestamp);
    }
}

contract BinPoolInvariantTest is Base {
    TesselBinPool internal pool;
    BinHandler internal handler;
    address internal carol;

    function setUp() public override {
        super.setUp();
        pool = TesselBinPool(hub.createBinPool(address(tA), address(tB), STEP, MID));
        _seedBinPool(pool, alice, 50 ether);
        carol = makeAddr("carol");
        handler = new BinHandler(pool, [bob, eve, carol]);
        targetContract(address(handler));
    }

    function _sumReserves() internal view returns (uint256 sx, uint256 sy) {
        uint256 n = handler.idCount();
        for (uint256 i; i < n; ++i) {
            (uint128 rx, uint128 ry) = pool.getBin(handler.ids(i));
            sx += rx;
            sy += ry;
        }
    }

    function invariant_solvency() public view {
        (uint256 sx, uint256 sy) = _sumReserves();
        assertGe(handler.X().balanceOf(address(pool)), sx + pool.protocolFeesX());
        assertGe(handler.Y().balanceOf(address(pool)), sy + pool.protocolFeesY());
    }

    function invariant_binSides() public view {
        uint24 active = pool.activeId();
        uint256 n = handler.idCount();
        for (uint256 i; i < n; ++i) {
            uint24 id = handler.ids(i);
            (uint128 rx, uint128 ry) = pool.getBin(id);
            if (id > active) assertEq(ry, 0, "Y above active");
            if (id < active) assertEq(rx, 0, "X below active");
        }
    }

    function invariant_shareSums() public view {
        uint256 n = handler.idCount();
        address[5] memory who = [alice, bob, eve, carol, pool.DEAD()];
        for (uint256 i; i < n; ++i) {
            uint24 id = handler.ids(i);
            uint256 sum;
            for (uint256 j; j < who.length; ++j) sum += pool.balanceOf(id, who[j]);
            assertEq(sum, pool.totalShares(id));
        }
    }
}
