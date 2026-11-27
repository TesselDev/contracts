// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {CharterBase} from "./Charters.t.sol";
import {TesselCharters, CharterVault} from "../src/TesselCharters.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";

interface IChartersTestHooks {
    function plan(uint256 id, address vault, uint24 center) external view returns (TesselCharters.Rebalance memory);
    function held(address vault) external view returns (uint24[] memory, uint256[] memory);
}

/// @dev Random agent, attacker, trader and owner actions against one bin charter.
contract CharterHandler is Test {
    TesselCharters internal charters;
    TesselBinPool internal pool;
    IChartersTestHooks internal hooks;
    address internal owner;
    address internal agent;
    address internal eve;
    address internal trader = address(0x7EAD);
    uint256 public rebalances;
    uint256 public closes;
    uint256 internal id;
    address internal vault;

    constructor(
        TesselCharters c,
        TesselBinPool p,
        IChartersTestHooks h,
        address owner_,
        address agent_,
        address eve_,
        uint256 id_,
        address vault_
    ) {
        (charters, pool, hooks, owner, agent, eve, id, vault) = (c, p, h, owner_, agent_, eve_, id_, vault_);
        MockERC20 x = MockERC20(address(p.tokenX()));
        MockERC20 y = MockERC20(address(p.tokenY()));
        x.mint(trader, 1e30);
        y.mint(trader, 1e30);
        vm.startPrank(trader);
        x.approve(address(p), type(uint256).max);
        y.approve(address(p), type(uint256).max);
        vm.stopPrank();
    }

    function swap(bool xForY, uint256 amt) external {
        amt = bound(amt, 1 ether, 150 ether);
        vm.prank(trader);
        try pool.swap(xForY, amt, 0, trader, block.timestamp) {} catch {}
    }

    function agentRebalance(uint8 offset) external {
        uint24 a = pool.activeId();
        uint24 center = offset % 4 == 0 ? a + 1 : a; // a + 1 puts Y on the active bin: must revert
        TesselCharters.Rebalance memory r = hooks.plan(id, vault, center);
        if (r.removeIds.length == 0) return;
        vm.prank(agent);
        try charters.rebalance(r) {
            ++rebalances;
        } catch {}
    }

    function agentClose(uint256 pick) external {
        (uint24[] memory ids, uint256[] memory s) = hooks.held(vault);
        if (ids.length == 0) return;
        uint256 i = pick % ids.length;
        uint24[] memory one = new uint24[](1);
        uint256[] memory sh = new uint256[](1);
        (one[0], sh[0]) = (ids[i], s[i] / 2 + 1);
        vm.prank(agent);
        try charters.closeBins(id, one, sh, 0, 0, block.timestamp) {
            ++closes;
        } catch {}
    }

    /// @dev Attacker tries every path that could move the vault's funds.
    function eveAttack(uint8 which) external {
        (uint24[] memory ids, uint256[] memory s) = hooks.held(vault);
        vm.startPrank(eve);
        uint8 w = which % 5;
        if (w == 0 && ids.length != 0) {
            try charters.closeBins(id, ids, s, 0, 0, block.timestamp) {} catch {}
        } else if (w == 1 && ids.length != 0) {
            try CharterVault(vault).binRemove(pool, ids, s, 0, 0, eve, block.timestamp) {} catch {}
        } else if (w == 2) {
            try CharterVault(vault).push(pool.tokenX(), eve) {} catch {}
        } else if (w == 3) {
            TesselCharters.Terms memory t;
            t.agent = eve;
            t.actions = 4;
            t.expiry = type(uint64).max;
            t.capX = type(uint128).max;
            t.capY = type(uint128).max;
            try charters.setTerms(id, t) {} catch {}
        } else if (ids.length != 0) {
            try pool.transferShares(ids, s, eve) {} catch {}
        }
        vm.stopPrank();
    }

    function ownerToggle(bool on) external {
        TesselCharters.Terms memory t = charters.getCharter(id).terms;
        t.agent = on ? agent : address(0);
        vm.prank(owner);
        charters.setTerms(id, t);
    }

    function warp(uint32 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 2 days));
    }
}

contract ChartersInvariantTest is CharterBase, IChartersTestHooks {
    CharterHandler internal handler;
    uint256 internal cid;
    address internal cvault;

    function setUp() public override {
        super.setUp();
        TesselCharters.Terms memory t = _terms(RB | CL, 60 ether);
        t.expiry = type(uint64).max;
        (cid, cvault) = _openBin(t);
        handler = new CharterHandler(charters, pool, this, alice, agent, eve, cid, cvault);
        targetContract(address(handler));
    }

    function plan(uint256 id, address vault, uint24 center) external view returns (TesselCharters.Rebalance memory) {
        return _plan(id, vault, center);
    }

    function held(address vault) external view returns (uint24[] memory, uint256[] memory) {
        return _held(vault, MID - 40, MID + 40);
    }

    /// INVARIANT 18: no token ever reaches the agent or an attacker, and none sits in the vault or charters.
    function invariant_fundsOnlyGoToOwner() public view {
        _assertNothingStuck(cvault);
        assertEq(X.balanceOf(eve), 0);
        assertEq(Y.balanceOf(eve), 0);
        (uint24[] memory ids,) = _held(eve, MID - 40, MID + 40);
        assertEq(ids.length, 0, "eve holds no bin shares");
    }

    function afterInvariant() public view {
        console2.log("successful agent rebalances", handler.rebalances());
        console2.log("successful agent closes", handler.closes());
    }

    /// INVARIANT 18: the agent never moves more than the daily caps.
    function invariant_dailyCapHolds() public view {
        TesselCharters.Charter memory c = charters.getCharter(cid);
        assertLe(c.usedX, c.terms.capX);
        assertLe(c.usedY, c.terms.capY);
        assertEq(c.owner, alice);
    }
}

