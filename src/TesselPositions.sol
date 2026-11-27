// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TesselHub} from "./TesselHub.sol";
import {TesselBinPool} from "./TesselBinPool.sol";
import {TesselRangePool} from "./TesselRangePool.sol";

/// @title PositionVault — holds the liquidity of one position NFT
/// @notice One vault per NFT (EIP-1167 clone), so shares and range fees of different positions never mix.
/// Only TesselPositions can call it.
contract PositionVault {
    using SafeERC20 for IERC20;

    address public immutable positions;

    error OnlyPositions();

    constructor() {
        positions = msg.sender;
    }

    modifier onlyPositions() {
        if (msg.sender != positions) revert OnlyPositions();
        _;
    }

    function binTransfer(TesselBinPool pool, uint24[] calldata ids, uint256[] calldata shares, address to) external onlyPositions {
        pool.transferShares(ids, shares, to);
    }

    function binRemove(
        TesselBinPool pool,
        uint24[] calldata ids,
        uint256[] calldata shares,
        uint256 minX,
        uint256 minY,
        address to,
        uint256 deadline
    ) external onlyPositions returns (uint256, uint256) {
        return pool.removeLiquidity(ids, shares, minX, minY, to, deadline);
    }

    function rangeBurn(TesselRangePool pool, uint256 L, uint256 min0, uint256 min1, address to, uint256 deadline)
        external
        onlyPositions
        returns (uint256, uint256)
    {
        return pool.burn(L, min0, min1, to, deadline);
    }

    function rangeCollect(TesselRangePool pool, address to) external onlyPositions returns (uint256, uint256) {
        return pool.collect(to);
    }

    function push(IERC20 token, uint256 amount, address to) external onlyPositions {
        token.safeTransfer(to, amount);
    }
}

/// @title TesselPositions — liquidity positions as NFTs, with an optional lock and linear vesting
/// @notice `open` mints an NFT with its own vault. Liquidity goes into the vault by adding with `to = vault`
/// (bin `addLiquidity`, range `mint`), by moving shares to it, or through `lockRange`. Nothing leaves the vault
/// before it vests: the vested part of every bin and of the range LP balance is
///     total × vested(t),   vested = 0 before `start`, linear to 1 at `end` (start == end: a plain lock).
/// The holder of the NFT may release vested liquidity (as shares or as tokens), collect range fees at any time,
/// and lengthen the schedule; nobody can shorten it. Transferring the NFT transfers the position.
/// See docs/INVARIANTS.md (items 25–29).
contract TesselPositions is ERC721, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Position {
        address pool;
        bool isBin;
        uint40 start;
        uint40 end;
        PositionVault vault;
    }

    uint256 internal constant ONE = 1e18;

    TesselHub public immutable hub;
    address public immutable vaultImplementation;

    uint256 public nextId = 1;
    mapping(uint256 => Position) internal _positions;
    /// @dev Released bin shares per position and bin id; range: id 0 holds released LP.
    mapping(uint256 => mapping(uint24 => uint256)) public released;

    event Opened(uint256 indexed id, address indexed pool, address vault, address indexed owner, uint40 start, uint40 end);
    event ScheduleExtended(uint256 indexed id, uint40 start, uint40 end);
    event Released(uint256 indexed id, address indexed to, uint24 binId, uint256 amount, bool asTokens);
    event FeesCollected(uint256 indexed id, address indexed to, uint256 amount0, uint256 amount1);

    error UnknownPool();
    error BadSchedule();
    error NotAuthorized();
    error NotVested(uint24 binId);
    error WrongKind();
    error LockedToken();
    error ZeroAmount();
    error UnsortedBins();

    constructor(TesselHub hub_) ERC721("Tessel Position", "TPOS") {
        hub = hub_;
        vaultImplementation = address(new PositionVault());
    }

    // ───────────────────────────── views ─────────────────────────────

    function getPosition(uint256 id) external view returns (Position memory) {
        _requireOwned(id);
        return _positions[id];
    }

    /// @notice Vested fraction of the position at time `t`, 1e18 = 100%.
    function vestedFraction(uint256 id, uint256 t) public view returns (uint256) {
        Position storage p = _positions[id];
        if (t < p.start) return 0;
        if (t >= p.end) return ONE;
        return Math.mulDiv(t - p.start, ONE, p.end - p.start);
    }

    /// @notice Shares (bin) or LP (range, binId ignored) that may leave the vault now.
    function releasable(uint256 id, uint24 binId) public view returns (uint256) {
        Position storage p = _positions[id];
        uint24 key = p.isBin ? binId : 0;
        uint256 rel = released[id][key];
        uint256 total = _held(p, binId) + rel;
        uint256 vested = Math.mulDiv(total, vestedFraction(id, block.timestamp), ONE); // rounds down: favours the lock
        return vested > rel ? vested - rel : 0;
    }

    /// @notice What the vault holds now: bin shares of `binId`, or range LP.
    function held(uint256 id, uint24 binId) external view returns (uint256) {
        return _held(_positions[id], binId);
    }

    // ───────────────────────────── open / lock ─────────────────────────────

    /// @notice Mints a position NFT for `pool` with an empty vault. `start` = 0 and `end` = 0 means no lock.
    function open(address pool, uint40 start, uint40 end, address to) public nonReentrant returns (uint256 id, address vault) {
        TesselHub.Kind k = hub.poolKind(pool);
        if (k == TesselHub.Kind.None) revert UnknownPool();
        if (end < start) revert BadSchedule();
        id = nextId++;
        vault = Clones.clone(vaultImplementation);
        _positions[id] = Position({pool: pool, isBin: k == TesselHub.Kind.Bin, start: start, end: end, vault: PositionVault(vault)});
        _safeMint(to, id);
        emit Opened(id, pool, vault, to, start, end);
    }

    /// @notice Opens a position and moves `amount` range LP from the caller into its vault in one call.
    function lockRange(address pool, uint256 amount, uint40 start, uint40 end, address to) external returns (uint256 id, address vault) {
        if (amount == 0) revert ZeroAmount();
        (id, vault) = open(pool, start, end, to);
        if (_positions[id].isBin) revert WrongKind();
        IERC20(pool).safeTransferFrom(msg.sender, vault, amount);
    }

    /// @notice Lengthens the schedule. Both ends may only move later.
    function extend(uint256 id, uint40 start, uint40 end) external nonReentrant {
        _auth(id);
        Position storage p = _positions[id];
        if (start < p.start || end < p.end || end < start) revert BadSchedule();
        p.start = start;
        p.end = end;
        emit ScheduleExtended(id, start, end);
    }

    // ───────────────────────────── release ─────────────────────────────

    /// @notice Sends vested bin shares to `to` (as shares). `shares[i]` = 0 means everything vested in that bin.
    function releaseBins(uint256 id, uint24[] calldata ids, uint256[] calldata shares, address to)
        external
        nonReentrant
        returns (uint256[] memory amounts)
    {
        Position storage p = _binAuth(id);
        amounts = _takeBins(id, ids, shares, to, false);
        p.vault.binTransfer(TesselBinPool(p.pool), ids, amounts, to);
    }

    /// @notice Removes vested bin liquidity and sends the tokens to `to`.
    function withdrawBins(
        uint256 id,
        uint24[] calldata ids,
        uint256[] calldata shares,
        uint256 minX,
        uint256 minY,
        address to,
        uint256 deadline
    ) external nonReentrant returns (uint256 amountX, uint256 amountY) {
        Position storage p = _binAuth(id);
        uint256[] memory amounts = _takeBins(id, ids, shares, to, true);
        (amountX, amountY) = p.vault.binRemove(TesselBinPool(p.pool), ids, amounts, minX, minY, to, deadline);
    }

    /// @notice Sends vested range LP to `to` (as the pool's ERC-20). `amount` = 0 means everything vested.
    function releaseRange(uint256 id, uint256 amount, address to) external nonReentrant returns (uint256) {
        Position storage p = _rangeAuth(id);
        amount = _takeRange(id, amount, to, false);
        p.vault.push(IERC20(p.pool), amount, to);
        return amount;
    }

    /// @notice Burns vested range LP and sends the tokens to `to`. `amount` = 0 means everything vested.
    function withdrawRange(uint256 id, uint256 amount, uint256 min0, uint256 min1, address to, uint256 deadline)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        Position storage p = _rangeAuth(id);
        amount = _takeRange(id, amount, to, true);
        (amount0, amount1) = p.vault.rangeBurn(TesselRangePool(p.pool), amount, min0, min1, to, deadline);
    }

    /// @notice Range fees are never locked: the NFT holder collects them at any time.
    function collect(uint256 id, address to) external nonReentrant returns (uint256 f0, uint256 f1) {
        Position storage p = _rangeAuth(id);
        (f0, f1) = p.vault.rangeCollect(TesselRangePool(p.pool), to);
        emit FeesCollected(id, to, f0, f1);
    }

    /// @notice Sends tokens that landed in the vault by mistake. The range pool's LP token is locked and refused.
    function rescue(uint256 id, IERC20 token, address to) external nonReentrant returns (uint256 amount) {
        _auth(id);
        Position storage p = _positions[id];
        if (address(token) == p.pool) revert LockedToken();
        amount = token.balanceOf(address(p.vault));
        if (amount != 0) p.vault.push(token, amount, to);
    }

    // ───────────────────────────── metadata ─────────────────────────────

    function tokenURI(uint256 id) public view override returns (string memory) {
        _requireOwned(id);
        Position storage p = _positions[id];
        string memory json = string.concat(
            '{"name":"Tessel position #',
            Strings.toString(id),
            '","description":"Liquidity in a Tessel ',
            p.isBin ? "bin" : "range",
            ' pool, held by its own vault.","attributes":[{"trait_type":"Pool","value":"',
            Strings.toHexString(p.pool),
            '"},{"trait_type":"Vault","value":"',
            Strings.toHexString(address(p.vault)),
            '"},{"display_type":"date","trait_type":"Unlock starts","value":',
            Strings.toString(p.start),
            '},{"display_type":"date","trait_type":"Fully unlocked","value":',
            Strings.toString(p.end),
            "}]}"
        );
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    // ───────────────────────────── internals ─────────────────────────────

    function _held(Position storage p, uint24 binId) internal view returns (uint256) {
        if (p.pool == address(0)) return 0;
        return p.isBin ? TesselBinPool(p.pool).balanceOf(binId, address(p.vault)) : IERC20(p.pool).balanceOf(address(p.vault));
    }

    function _auth(uint256 id) internal view {
        address o = _requireOwned(id);
        if (!_isAuthorized(o, msg.sender, id)) revert NotAuthorized();
    }

    function _binAuth(uint256 id) internal view returns (Position storage p) {
        _auth(id);
        p = _positions[id];
        if (!p.isBin) revert WrongKind();
    }

    function _rangeAuth(uint256 id) internal view returns (Position storage p) {
        _auth(id);
        p = _positions[id];
        if (p.isBin) revert WrongKind();
    }

    function _takeBins(uint256 id, uint24[] calldata ids, uint256[] calldata shares, address to, bool asTokens)
        internal
        returns (uint256[] memory amounts)
    {
        uint256 n = ids.length;
        if (n == 0 || n != shares.length) revert ZeroAmount();
        amounts = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            // Strictly increasing ids: shares move after the loop, so a repeated bin would be checked twice
            // against the same balance.
            if (i != 0 && ids[i] <= ids[i - 1]) revert UnsortedBins();
            uint256 can = releasable(id, ids[i]);
            uint256 a = shares[i] == 0 ? can : shares[i];
            if (a == 0 || a > can) revert NotVested(ids[i]);
            released[id][ids[i]] += a;
            amounts[i] = a;
            emit Released(id, to, ids[i], a, asTokens);
        }
    }

    function _takeRange(uint256 id, uint256 amount, address to, bool asTokens) internal returns (uint256) {
        uint256 can = releasable(id, 0);
        if (amount == 0) amount = can;
        if (amount == 0 || amount > can) revert NotVested(0);
        released[id][0] += amount;
        emit Released(id, to, 0, amount, asTokens);
        return amount;
    }
}
