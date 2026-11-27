// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {TesselHub} from "./TesselHub.sol";
import {TesselBinPool} from "./TesselBinPool.sol";
import {TesselRangePool} from "./TesselRangePool.sol";

/// @title CharterVault — holds one charter's position
/// @notice One vault per charter (EIP-1167 clone), so every position and its fees stay separate.
/// Only TesselCharters can call it; it has no other entry points.
contract CharterVault {
    using SafeERC20 for IERC20;

    /// @dev Immutable in the implementation's code, so every clone reads the same value.
    address public immutable charters;

    error OnlyCharters();

    constructor() {
        charters = msg.sender;
    }

    modifier onlyCharters() {
        if (msg.sender != charters) revert OnlyCharters();
        _;
    }

    function binRemove(
        TesselBinPool pool,
        uint24[] calldata ids,
        uint256[] calldata shares,
        uint256 minX,
        uint256 minY,
        address to,
        uint256 deadline
    ) external onlyCharters returns (uint256, uint256) {
        return pool.removeLiquidity(ids, shares, minX, minY, to, deadline);
    }

    /// @dev Approves exactly the amounts it may spend and clears the approval afterwards.
    function binAdd(TesselBinPool pool, TesselBinPool.AddParams calldata p, uint256 maxX, uint256 maxY)
        external
        onlyCharters
        returns (uint256 usedX, uint256 usedY)
    {
        IERC20 x = pool.tokenX();
        IERC20 y = pool.tokenY();
        x.forceApprove(address(pool), maxX);
        y.forceApprove(address(pool), maxY);
        (usedX, usedY,) = pool.addLiquidity(p);
        x.forceApprove(address(pool), 0);
        y.forceApprove(address(pool), 0);
    }

    function rangeBurn(TesselRangePool pool, uint256 L, uint256 min0, uint256 min1, address to, uint256 deadline)
        external
        onlyCharters
        returns (uint256, uint256)
    {
        return pool.burn(L, min0, min1, to, deadline);
    }

    function rangeCollect(TesselRangePool pool, address to) external onlyCharters returns (uint256, uint256) {
        return pool.collect(to);
    }

    /// @dev Approves exactly what the mint may take and clears the approval afterwards.
    function rangeMint(TesselRangePool pool, uint256 L, uint256 max0, uint256 max1, uint256 deadline)
        external
        onlyCharters
        returns (uint256 a0, uint256 a1)
    {
        IERC20 t0 = pool.token0();
        IERC20 t1 = pool.token1();
        t0.forceApprove(address(pool), max0);
        t1.forceApprove(address(pool), max1);
        (a0, a1) = pool.mint(L, max0, max1, address(this), deadline);
        t0.forceApprove(address(pool), 0);
        t1.forceApprove(address(pool), 0);
    }

    /// @notice Sends the vault's whole balance of `token` to `to`.
    function push(IERC20 token, address to) external onlyCharters returns (uint256 amount) {
        amount = token.balanceOf(address(this));
        if (amount != 0) token.safeTransfer(to, amount);
    }
}

/// @title TesselCharters — limits under which an LP agent may manage a position
/// @notice The owner opens a charter for one pool, names an agent key and sets what it may do:
/// rebalance (bin pools only, inside a bin band), collect fees (range pools), migrate a range position to another
/// range pool of the same tokens, close (all or some bins).
/// Every token that leaves a vault goes to the charter owner. Agent actions that move liquidity
/// count toward per-day caps in each pool token. The owner may act at any time without limits,
/// and `revoke` stops the agent in the same block. See docs/INVARIANTS.md (items 18–21).
contract TesselCharters is ReentrancyGuard {
    uint8 public constant REBALANCE = 1;
    uint8 public constant COLLECT = 2;
    uint8 public constant CLOSE = 4;
    uint8 public constant MIGRATE = 8;
    uint8 internal constant ALL_ACTIONS = REBALANCE | COLLECT | CLOSE | MIGRATE;
    /// @notice An agent may only migrate between pools whose sqrt prices differ by at most this (0.5%, about 1% in price),
    /// so it cannot put the owner's tokens into a pool priced away from the market.
    uint256 public constant MAX_MIGRATE_SQRT_DEV_BPS = 50;
    uint256 internal constant ONE = 1e18;

    struct Terms {
        address agent;
        uint8 actions;
        uint64 expiry;
        uint24 minId; // bin band the agent may place liquidity in (bin pools)
        uint24 maxId;
        uint128 capX; // max amount of tokenX / token0 an agent may move per UTC day
        uint128 capY; // max amount of tokenY / token1 an agent may move per UTC day
    }

    struct Charter {
        address owner;
        address pool;
        CharterVault vault;
        bool isBin;
        Terms terms;
        uint64 day;
        uint128 usedX;
        uint128 usedY;
    }

    struct Rebalance {
        uint256 id;
        uint24[] removeIds;
        uint256[] removeShares;
        uint24[] addIds;
        uint256[] distX; // share of the removed X per bin, 1e18 = all
        uint256[] distY;
        uint24 expectedActiveId;
        uint24 idSlippage;
        uint256 deadline;
    }

    TesselHub public immutable hub;
    address public immutable vaultImplementation;

    Charter[] internal _charters;
    mapping(address => uint256[]) internal _byOwner;

    event Opened(uint256 indexed id, address indexed owner, address indexed pool, address vault);
    event TermsSet(uint256 indexed id, address indexed agent, Terms terms);
    event Revoked(uint256 indexed id);
    event Rebalanced(
        uint256 indexed id,
        address indexed by,
        uint256 removedX,
        uint256 removedY,
        uint256 addedX,
        uint256 addedY,
        uint256 returnedX,
        uint256 returnedY
    );
    event Closed(uint256 indexed id, address indexed by, uint256 amountX, uint256 amountY);
    event Collected(uint256 indexed id, address indexed by, uint256 amount0, uint256 amount1);
    event Rescued(uint256 indexed id, address indexed token, uint256 amount);
    event Migrated(
        uint256 indexed id,
        address indexed by,
        address indexed from,
        address to,
        uint256 burned,
        uint256 minted,
        uint256 back0,
        uint256 back1
    );

    error UnknownCharter();
    error UnknownPool();
    error BadTerms();
    error NotOwner();
    error NotAllowed();
    error CharterExpired();
    error ActionNotAllowed();
    error CapExceeded();
    error OutOfBand(uint24 id);
    error BadLength();
    error BadDistribution();
    error WrongPoolKind();
    error BadTarget();
    error PriceGap();

    constructor(TesselHub hub_) {
        hub = hub_;
        vaultImplementation = address(new CharterVault());
    }

    // ───────────────────────────── views ─────────────────────────────

    function charterCount() external view returns (uint256) {
        return _charters.length;
    }

    function getCharter(uint256 id) external view returns (Charter memory) {
        if (id >= _charters.length) revert UnknownCharter();
        return _charters[id];
    }

    function chartersOf(address owner) external view returns (uint256[] memory) {
        return _byOwner[owner];
    }

    /// @notice What the agent may still move today (resets at 00:00 UTC).
    function remainingToday(uint256 id) external view returns (uint256 x, uint256 y) {
        if (id >= _charters.length) revert UnknownCharter();
        Charter storage c = _charters[id];
        bool fresh = c.day != uint64(block.timestamp / 1 days);
        uint256 ux = fresh ? 0 : c.usedX;
        uint256 uy = fresh ? 0 : c.usedY;
        x = c.terms.capX > ux ? c.terms.capX - ux : 0;
        y = c.terms.capY > uy ? c.terms.capY - uy : 0;
    }

    // ───────────────────────────── owner ─────────────────────────────

    /// @notice Opens a charter and its vault. Move a position in by sending bin shares
    /// (`pool.transferShares`) or range LP tokens to the vault, or add liquidity with `to = vault`.
    function open(address pool, Terms calldata t) external nonReentrant returns (uint256 id, address vault) {
        TesselHub.Kind kind = hub.poolKind(pool);
        if (kind == TesselHub.Kind.None) revert UnknownPool();
        bool isBin = kind == TesselHub.Kind.Bin;
        _checkTerms(isBin, t);
        vault = Clones.clone(vaultImplementation);
        id = _charters.length;
        _charters.push();
        Charter storage c = _charters[id];
        c.owner = msg.sender;
        c.pool = pool;
        c.vault = CharterVault(vault);
        c.isBin = isBin;
        c.terms = t;
        _byOwner[msg.sender].push(id);
        emit Opened(id, msg.sender, pool, vault);
        emit TermsSet(id, t.agent, t);
    }

    /// @notice Replaces the terms. Today's usage is kept, so raising a cap does not reset the day.
    function setTerms(uint256 id, Terms calldata t) external nonReentrant {
        Charter storage c = _ownerOnly(id);
        _checkTerms(c.isBin, t);
        c.terms = t;
        emit TermsSet(id, t.agent, t);
    }

    /// @notice Removes the agent. Its next call reverts, including later calls in this block.
    function revoke(uint256 id) external nonReentrant {
        Charter storage c = _ownerOnly(id);
        c.terms.agent = address(0);
        emit Revoked(id);
    }

    /// @notice Sends any token sitting in the vault to the owner (for tokens sent there by mistake).
    function rescue(uint256 id, IERC20 token) external nonReentrant returns (uint256 amount) {
        Charter storage c = _ownerOnly(id);
        amount = c.vault.push(token, c.owner);
        emit Rescued(id, address(token), amount);
    }

    // ───────────────────────────── owner or agent ─────────────────────────────

    /// @notice Removes liquidity from some bins and places it again in others, all inside the vault.
    /// Whatever the pool does not take goes back to the owner in the same call.
    function rebalance(Rebalance calldata r) external nonReentrant returns (uint256 addedX, uint256 addedY) {
        Charter storage c = _get(r.id);
        if (!c.isBin) revert WrongPoolKind();
        bool byAgent = _authorize(c, REBALANCE);
        uint256 n = r.addIds.length;
        if (r.distX.length != n || r.distY.length != n) revert BadLength();

        TesselBinPool pool = TesselBinPool(c.pool);
        CharterVault vault = c.vault;
        (uint256 rx, uint256 ry) =
            vault.binRemove(pool, r.removeIds, r.removeShares, 0, 0, address(vault), r.deadline);
        if (byAgent) _spend(c, rx, ry);

        if (n != 0) {
            TesselBinPool.AddParams memory p;
            p.ids = r.addIds;
            p.amountsX = new uint256[](n);
            p.amountsY = new uint256[](n);
            p.minShares = new uint256[](n);
            p.expectedActiveId = r.expectedActiveId;
            p.idSlippage = r.idSlippage;
            p.to = address(vault);
            p.deadline = r.deadline;
            uint256 sumX;
            uint256 sumY;
            for (uint256 i; i < n; ++i) {
                uint24 bid = r.addIds[i];
                if (byAgent && (bid < c.terms.minId || bid > c.terms.maxId)) revert OutOfBand(bid);
                sumX += r.distX[i];
                sumY += r.distY[i];
                p.amountsX[i] = rx * r.distX[i] / ONE;
                p.amountsY[i] = ry * r.distY[i] / ONE;
            }
            if (sumX > ONE || sumY > ONE) revert BadDistribution();
            (addedX, addedY) = vault.binAdd(pool, p, rx, ry);
        }

        uint256 backX = vault.push(pool.tokenX(), c.owner);
        uint256 backY = vault.push(pool.tokenY(), c.owner);
        emit Rebalanced(r.id, msg.sender, rx, ry, addedX, addedY, backX, backY);
    }

    /// @notice Withdraws some or all bins of a bin charter straight to the owner.
    function closeBins(
        uint256 id,
        uint24[] calldata ids,
        uint256[] calldata shares,
        uint256 minX,
        uint256 minY,
        uint256 deadline
    ) external nonReentrant returns (uint256 ax, uint256 ay) {
        Charter storage c = _get(id);
        if (!c.isBin) revert WrongPoolKind();
        bool byAgent = _authorize(c, CLOSE);
        (ax, ay) = c.vault.binRemove(TesselBinPool(c.pool), ids, shares, minX, minY, c.owner, deadline);
        if (byAgent) _spend(c, ax, ay);
        emit Closed(id, msg.sender, ax, ay);
    }

    /// @notice Burns range LP held by the vault and sends the tokens to the owner.
    function closeRange(uint256 id, uint256 liquidity, uint256 min0, uint256 min1, uint256 deadline)
        external
        nonReentrant
        returns (uint256 a0, uint256 a1)
    {
        Charter storage c = _get(id);
        if (c.isBin) revert WrongPoolKind();
        bool byAgent = _authorize(c, CLOSE);
        (a0, a1) = c.vault.rangeBurn(TesselRangePool(c.pool), liquidity, min0, min1, c.owner, deadline);
        if (byAgent) _spend(c, a0, a1);
        emit Closed(id, msg.sender, a0, a1);
    }

    /// @notice Sends the range position's earned fees to the owner.
    function collect(uint256 id) external nonReentrant returns (uint256 f0, uint256 f1) {
        Charter storage c = _get(id);
        if (c.isBin) revert WrongPoolKind();
        _authorize(c, COLLECT);
        (f0, f1) = c.vault.rangeCollect(TesselRangePool(c.pool), c.owner);
        emit Collected(id, msg.sender, f0, f1);
    }

    /// @notice Moves the whole range position to `target`, another range pool of the same two tokens, and points the
    /// charter at it. Fees earned in the old pool and whatever the new mint does not take go to the owner. `newLiquidity`
    /// is found off chain from the burned amounts (`target.amountsForLiquidity`); `min0`/`min1` protect the burn.
    /// An agent needs MIGRATE, stays inside its daily caps (counted on the burned amounts), may only move between pools
    /// priced within MAX_MIGRATE_SQRT_DEV_BPS of each other, and must mint something (closing needs CLOSE).
    function migrate(
        uint256 id,
        address target,
        uint256 newLiquidity,
        uint256 min0,
        uint256 min1,
        uint256 deadline
    ) external nonReentrant returns (uint256 burned, uint256 minted) {
        Charter storage c = _get(id);
        if (c.isBin) revert WrongPoolKind();
        bool byAgent = _authorize(c, MIGRATE);
        TesselRangePool from = TesselRangePool(c.pool);
        TesselRangePool to = TesselRangePool(target);
        if (target == address(from) || hub.poolKind(target) != TesselHub.Kind.Range) revert BadTarget();
        IERC20 t0 = from.token0();
        IERC20 t1 = from.token1();
        if (to.token0() != t0 || to.token1() != t1) revert BadTarget();
        if (byAgent) {
            if (newLiquidity == 0) revert BadTarget();
            uint256 a = from.sqrtPriceX96();
            uint256 b = to.sqrtPriceX96();
            uint256 gap = a > b ? a - b : b - a;
            if (gap * 10_000 > a * MAX_MIGRATE_SQRT_DEV_BPS) revert PriceGap();
        }

        CharterVault vault = c.vault;
        vault.rangeCollect(from, c.owner);
        burned = from.balanceOf(address(vault));
        (uint256 a0, uint256 a1) = burned == 0 ? (0, 0) : vault.rangeBurn(from, burned, min0, min1, address(vault), deadline);
        if (byAgent) _spend(c, a0, a1);

        c.pool = target;
        if (newLiquidity != 0) {
            vault.rangeMint(to, newLiquidity, t0.balanceOf(address(vault)), t1.balanceOf(address(vault)), deadline);
            minted = newLiquidity;
        }
        uint256 back0 = vault.push(t0, c.owner);
        uint256 back1 = vault.push(t1, c.owner);
        emit Migrated(id, msg.sender, address(from), target, burned, minted, back0, back1);
    }

    // ───────────────────────────── internal ─────────────────────────────

    function _get(uint256 id) internal view returns (Charter storage) {
        if (id >= _charters.length) revert UnknownCharter();
        return _charters[id];
    }

    function _ownerOnly(uint256 id) internal view returns (Charter storage c) {
        c = _get(id);
        if (msg.sender != c.owner) revert NotOwner();
    }

    /// @return byAgent true when the caller is the agent (then caps and the band apply).
    function _authorize(Charter storage c, uint8 action) internal view returns (bool byAgent) {
        if (msg.sender == c.owner) return false;
        address agent = c.terms.agent;
        if (agent == address(0) || msg.sender != agent) revert NotAllowed();
        if (block.timestamp >= c.terms.expiry) revert CharterExpired();
        if (c.terms.actions & action == 0) revert ActionNotAllowed();
        return true;
    }

    function _spend(Charter storage c, uint256 x, uint256 y) internal {
        uint64 today = uint64(block.timestamp / 1 days);
        uint256 ux = c.usedX;
        uint256 uy = c.usedY;
        if (c.day != today) {
            c.day = today;
            ux = 0;
            uy = 0;
        }
        ux += x;
        uy += y;
        if (ux > c.terms.capX || uy > c.terms.capY) revert CapExceeded();
        c.usedX = uint128(ux);
        c.usedY = uint128(uy);
    }

    function _checkTerms(bool isBin, Terms calldata t) internal pure {
        if (t.actions & ~ALL_ACTIONS != 0) revert BadTerms();
        if (isBin) {
            if (t.actions & COLLECT != 0) revert BadTerms(); // bin fees stay in the bins
            if (t.minId > t.maxId) revert BadTerms();
            if (t.actions & MIGRATE != 0) revert BadTerms(); // bins move with rebalance
        } else if (t.actions & REBALANCE != 0) {
            revert BadTerms(); // a range pool has one fixed range; it moves with migrate
        }
    }
}
