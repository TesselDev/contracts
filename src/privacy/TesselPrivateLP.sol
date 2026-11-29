// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {PoseidonT3} from "../libraries/PoseidonT3.sol";
import {TesselHub} from "../TesselHub.sol";
import {TesselBinPool} from "../TesselBinPool.sol";
import {TesselRangePool} from "../TesselRangePool.sol";
import {TesselRouter} from "../TesselRouter.sol";

interface IWETHLike is IERC20 {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}

/// Uniswap SwapRouter02 (IV3SwapRouter): exact input along a packed v3 path (token, fee, token, ...). It has no
/// deadline; TesselPrivateLP checks its own.
interface IV3SwapRouterLike {
    struct ExactInputParams {
        bytes path;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
    }

    function exactInput(ExactInputParams calldata params) external payable returns (uint256 amountOut);
}

/// Uniswap v3 NonfungiblePositionManager: the parts a private position uses. It only reaches pools of its own factory.
interface INonfungiblePositionManagerLike {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    struct DecreaseLiquidityParams {
        uint256 tokenId;
        uint128 liquidity;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    struct CollectParams {
        uint256 tokenId;
        address recipient;
        uint128 amount0Max;
        uint128 amount1Max;
    }

    function mint(MintParams calldata params)
        external
        payable
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);

    function decreaseLiquidity(DecreaseLiquidityParams calldata params) external payable returns (uint256 amount0, uint256 amount1);

    function collect(CollectParams calldata params) external payable returns (uint256 amount0, uint256 amount1);

    function positions(uint256 tokenId)
        external
        view
        returns (
            uint96 nonce,
            address operator,
            address token0,
            address token1,
            uint24 fee,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 feeGrowthInside0LastX128,
            uint256 feeGrowthInside1LastX128,
            uint128 tokensOwed0,
            uint128 tokensOwed1
        );
}

/// Groth16 verifier generated from sdk/zk/transact.circom. Public inputs, in the circuit's order:
/// root, tokenA, tokenB, publicAmountA, publicAmountB, extDataHash, inNullifier[2], outCommitment[2].
interface ITransactVerifier {
    function verifyProof(uint256[2] calldata a, uint256[2][2] calldata b, uint256[2] calldata c, uint256[10] calldata pub)
        external
        view
        returns (bool);
}

/// @title PrivateLPVault — holds one private position's bin shares, range LP or Uniswap v3 NFT (one EIP-1167 clone each)
/// @notice Only TesselPrivateLP can call it, and it sends everything back to TesselPrivateLP.
contract PrivateLPVault {
    using SafeERC20 for IERC20;

    address public immutable lp;

    /// Uniswap v3 position held by this vault (0 for bin and range positions).
    uint256 public uniTokenId;
    address public token0;
    address public token1;

    error OnlyPrivateLP();

    constructor() {
        lp = msg.sender;
    }

    modifier onlyLp() {
        if (msg.sender != lp) revert OnlyPrivateLP();
        _;
    }

    function binRemove(TesselBinPool pool, uint24[] calldata ids, uint256[] calldata shares, uint256 minX, uint256 minY, uint256 deadline)
        external
        onlyLp
    {
        pool.removeLiquidity(ids, shares, minX, minY, lp, deadline);
    }

    function rangeBurn(TesselRangePool pool, uint256 liquidity, uint256 min0, uint256 min1, uint256 deadline) external onlyLp {
        pool.burn(liquidity, min0, min1, lp, deadline);
    }

    function rangeCollect(TesselRangePool pool) external onlyLp {
        pool.collect(lp);
    }

    /// Mints a Uniswap v3 position owned by this vault from the desired amounts TesselPrivateLP just sent here, and sends
    /// back exactly what the position did not use. Tokens anyone else sent here stay here.
    function uniMint(INonfungiblePositionManagerLike npm, INonfungiblePositionManagerLike.MintParams memory m)
        external
        onlyLp
        returns (uint256 used0, uint256 used1)
    {
        token0 = m.token0;
        token1 = m.token1;
        m.recipient = address(this);
        IERC20(m.token0).forceApprove(address(npm), m.amount0Desired);
        IERC20(m.token1).forceApprove(address(npm), m.amount1Desired);
        (uniTokenId,, used0, used1) = npm.mint(m);
        IERC20(m.token0).forceApprove(address(npm), 0);
        IERC20(m.token1).forceApprove(address(npm), 0);
        if (m.amount0Desired > used0) IERC20(m.token0).safeTransfer(lp, m.amount0Desired - used0);
        if (m.amount1Desired > used1) IERC20(m.token1).safeTransfer(lp, m.amount1Desired - used1);
    }

    /// Removes `liquidity` (all of it when `all`), then collects everything the position owes to TesselPrivateLP.
    function uniOut(INonfungiblePositionManagerLike npm, uint128 liquidity, bool all, uint256 min0, uint256 min1, uint256 deadline)
        external
        onlyLp
    {
        uint256 id = uniTokenId;
        if (all) (,,,,,,, liquidity,,,,) = npm.positions(id);
        if (liquidity != 0) {
            npm.decreaseLiquidity(INonfungiblePositionManagerLike.DecreaseLiquidityParams(id, liquidity, min0, min1, deadline));
        }
        npm.collect(INonfungiblePositionManagerLike.CollectParams(id, lp, type(uint128).max, type(uint128).max));
    }
}

/// @title TesselPrivateLP — private balances (phase 7, docs/PRIVATE-LP.md)
/// @notice Notes of any allowed token live in one Merkle tree. A note is
///     Poseidon(Poseidon(token, amount), owner),  owner = Poseidon(pubKey, blinding),
/// so the contract can create a note for an amount it only learns on chain (deposit, and later pool proceeds) from the
/// `owner` the user supplies. Spending notes needs a `transact` proof bound to one `ExtData`.
/// Actions: withdraw, transfer between notes, and positions in hub-registered pools: open (bin or range), collect
/// (range fees), remove part, close. A position is a vault clone plus one note `(vault, 1, owner)` that only this
/// contract writes; acting on it needs a proof that spends that note. Swap trades a note's token for another allowed
/// token through TesselRouter or Uniswap v3 SwapRouter02; the output becomes a note or leaves to a recipient. Native
/// ETH goes in through `depositEth` and out of withdraw or swap as ETH (held as WETH in between).
/// Money rules: docs/INVARIANTS.md items 40–45 and 51–56.
contract TesselPrivateLP is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant FIELD = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    uint32 public constant LEVELS = 20;
    uint32 public constant ROOT_HISTORY = 30;
    uint256 public constant ZERO_LEAF = uint256(keccak256("tessel-private-lp")) % FIELD;
    /// Amounts are range-checked to 248 bits in the circuit; the contract holds itself to the same bound.
    uint256 public constant MAX_AMOUNT = 2 ** 248;

    uint8 public constant ACTION_WITHDRAW = 0;
    uint8 public constant ACTION_TRANSFER = 1;
    uint8 public constant ACTION_OPEN_BIN = 2;
    uint8 public constant ACTION_OPEN_RANGE = 3;
    uint8 public constant ACTION_COLLECT = 4;
    uint8 public constant ACTION_REMOVE = 5;
    uint8 public constant ACTION_CLOSE = 6;
    uint8 public constant ACTION_SWAP = 7;
    uint8 public constant ACTION_OPEN_UNI = 8;

    uint8 public constant VENUE_TESSEL = 0;
    uint8 public constant VENUE_UNISWAP_V3 = 1;

    struct Proof {
        /// Groth16 proof: A.x, A.y, B.x (c1, c0), B.y (c1, c0), C.x, C.y.
        uint256[8] proof;
        uint256 root;
        address tokenA;
        address tokenB;
        uint256 publicAmountA;
        uint256 publicAmountB;
        uint256[2] inNullifier;
        uint256[2] outCommitment;
    }

    /// Everything the proof is bound to beyond the notes. `extDataHash = keccak256(abi.encode(ext)) mod FIELD`.
    struct ExtData {
        uint8 action;
        address recipient;
        address relayer;
        address feeToken;
        uint256 fee;
        bytes actionData;
        bytes encryptedOutput0;
        bytes encryptedOutput1;
    }

    /// `ext.actionData` of ACTION_OPEN_BIN. Spent notes fund it; the pool takes at most `sum(amountsX/Y)`, which must fit
    /// in what left the private balance. Unused tokens come back as notes for `changeOwner`.
    struct OpenBin {
        address pool;
        uint24[] ids; // strictly increasing
        uint256[] amountsX;
        uint256[] amountsY;
        uint256[] minShares;
        uint24 expectedActiveId;
        uint24 idSlippage;
        uint256 deadline;
        uint256 positionOwner;
        uint256 changeOwner;
    }

    /// `ext.actionData` of ACTION_OPEN_RANGE: what left the private balance is the most the pool may take.
    struct OpenRange {
        address pool;
        uint256 liquidity;
        uint256 deadline;
        uint256 positionOwner;
        uint256 changeOwner;
    }

    /// `ext.actionData` of ACTION_OPEN_UNI: a Uniswap v3 position through the fixed position manager. The proof's two
    /// tokens are the pair; what left the private balance (after the relayer fee) is the desired amount of each.
    struct OpenUni {
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
        uint256 positionOwner;
        uint256 changeOwner;
    }

    /// `ext.actionData` of ACTION_COLLECT, ACTION_REMOVE and ACTION_CLOSE. `amounts`: for REMOVE on a bin position, shares
    /// per bin in the order the position was opened (0 skips a bin); on a range or Uniswap position, `[liquidity]`. Unused otherwise.
    struct PositionAction {
        uint256[] amounts;
        uint256 min0;
        uint256 min1;
        uint256 deadline;
        uint256 positionOwner; // owner of the position note written again (not used by CLOSE)
        uint256 proceedsOwner; // owner of the notes for the tokens that come out
    }

    /// `ext.actionData` of ACTION_SWAP. What leaves the private balance in `tokenA` (after the relayer fee) is the exact
    /// amount in. `route`: for VENUE_TESSEL `abi.encode(TesselRouter.Hop[])`, for VENUE_UNISWAP_V3 a packed v3 path. The
    /// route must start at `tokenA` and end at `tokenOut`; every token after the first must be allowed. With
    /// `recipient == 0` the output becomes a note for `outputOwner`; otherwise it is paid to `recipient` (as ETH when
    /// `asEth` and `tokenOut` is WETH).
    struct Swap {
        uint8 venue;
        bytes route;
        address tokenOut;
        uint256 minAmountOut;
        uint256 deadline;
        uint256 outputOwner;
        address recipient;
        bool asEth;
    }

    /// `ext.actionData` of ACTION_WITHDRAW: empty, or `abi.encode(Withdraw)`. `asEth` pays the WETH side as native ETH.
    struct Withdraw {
        bool asEth;
    }

    struct Vault {
        address pool;
        bool isBin;
        bool open;
    }

    ITransactVerifier public immutable verifier;
    TesselHub public immutable hub;
    address public immutable vaultImplementation;
    /// Swap venues and WETH. Zero turns that part off (Uniswap where it is not deployed, ETH where WETH cannot wrap).
    TesselRouter public immutable router;
    IV3SwapRouterLike public immutable uniswapRouter;
    IWETHLike public immutable weth;
    /// Uniswap v3 NonfungiblePositionManager for private Uniswap positions (0 = off).
    INonfungiblePositionManagerLike public immutable positionManager;

    mapping(address => bool) public allowedToken;
    /// Most of a token the contract may hold (0 = no limit). Lowering it never blocks a withdrawal.
    mapping(address => uint256) public cap;
    /// What the contract holds per token for unspent notes. Equal to its balance unless someone sends tokens directly.
    mapping(address => uint256) public held;

    mapping(uint256 => bool) public spent;
    uint256[] public commitments;
    uint256[LEVELS + 1] public zeros;
    uint256[LEVELS] public filledSubtrees;
    uint256[ROOT_HISTORY] public roots;
    uint32 public currentRootIndex;

    mapping(address => Vault) public vaults;
    mapping(address => uint24[]) internal _vaultBins;

    event NewCommitment(uint256 indexed commitment, uint32 index, bytes encryptedOutput);
    event NewNullifier(uint256 indexed nullifier);
    event Deposited(address indexed from, address indexed token, uint256 amount);
    event Withdrawn(address indexed to, address indexed token, uint256 amount);
    event RelayerPaid(address indexed relayer, address indexed token, uint256 fee);
    event TokenAllowed(address indexed token, bool allowed, uint256 cap);
    /// A note this contract wrote itself (change, position, proceeds). Its amount is public anyway (pool events show it);
    /// `owner` is a blinded value only its holder recognises.
    event NoteWritten(uint256 indexed commitment, address indexed token, uint256 amount, uint256 owner);
    event PositionOpened(address indexed vault, address indexed pool);
    event PositionClosed(address indexed vault);
    event Proceeds(address indexed vault, address indexed token, uint256 amount);
    event Swapped(address indexed tokenIn, address indexed tokenOut, uint8 venue, uint256 amountIn, uint256 amountOut);

    error OutsideField();
    error TokenNotAllowed();
    error CapReached();
    error WrongAmount();
    error ZeroAmount();
    error AmountTooLarge();
    error TreeFull();
    error UnknownRoot();
    error AlreadySpent();
    error SameNullifier();
    error BadProof();
    error BadFee();
    error BadAction();
    error ZeroRecipient();
    error PositiveAmount();
    error NotAPool();
    error TokensMismatch();
    error OverOutflow();
    error NotAPosition();
    error VaultNotToken();
    error BadBins();
    error BadRoute();
    error VenueOff();
    error Expired();
    error Slippage();
    error NoEth();
    error EthSendFailed();

    constructor(
        ITransactVerifier verifier_,
        TesselHub hub_,
        address owner_,
        TesselRouter router_,
        IV3SwapRouterLike uniswapRouter_,
        IWETHLike weth_,
        INonfungiblePositionManagerLike positionManager_
    ) Ownable(owner_) {
        positionManager = positionManager_;
        verifier = verifier_;
        hub = hub_;
        router = router_;
        uniswapRouter = uniswapRouter_;
        weth = weth_;
        vaultImplementation = address(new PrivateLPVault());
        uint256 z = ZERO_LEAF;
        for (uint32 i = 0; i < LEVELS; i++) {
            zeros[i] = z;
            filledSubtrees[i] = z;
            z = PoseidonT3.hash([z, z]);
        }
        zeros[LEVELS] = z;
        roots[0] = z;
    }

    // ───────────── owner ─────────────

    /// Allows a token for new deposits and sets its cap. Disallowing stops new deposits only; notes stay spendable.
    function setToken(address token, bool allowed, uint256 cap_) external onlyOwner {
        if (vaults[token].pool != address(0)) revert VaultNotToken();
        allowedToken[token] = allowed;
        cap[token] = cap_;
        emit TokenAllowed(token, allowed, cap_);
    }

    /// Stops deposits, opening positions and swaps. Withdraw, transfer, collect, remove and close never stop.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // ───────────── notes ─────────────

    function commitmentOf(address token, uint256 amount, uint256 owner_) public pure returns (uint256) {
        return PoseidonT3.hash([PoseidonT3.hash([uint256(uint160(token)), amount]), owner_]);
    }

    /// @notice Pulls `amount` of `token` and writes one note for it, owned by `owner_` (= Poseidon(pubKey, blinding)).
    function deposit(address token, uint256 amount, uint256 owner_, bytes calldata encryptedOutput)
        external
        whenNotPaused
        nonReentrant
        returns (uint256 commitment)
    {
        if (!allowedToken[token]) revert TokenNotAllowed();
        uint256 before = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
        if (IERC20(token).balanceOf(address(this)) - before != amount) revert WrongAmount();
        commitment = _depositNote(token, amount, owner_, encryptedOutput);
    }

    /// @notice Wraps the ETH sent into WETH and writes one WETH note for it, owned by `owner_`.
    function depositEth(uint256 owner_, bytes calldata encryptedOutput)
        external
        payable
        whenNotPaused
        nonReentrant
        returns (uint256 commitment)
    {
        if (address(weth) == address(0)) revert NoEth();
        if (!allowedToken[address(weth)]) revert TokenNotAllowed();
        uint256 before = weth.balanceOf(address(this));
        weth.deposit{value: msg.value}();
        if (weth.balanceOf(address(this)) - before != msg.value) revert WrongAmount();
        commitment = _depositNote(address(weth), msg.value, owner_, encryptedOutput);
    }

    /// Only WETH unwrapping sends ETH here, and it leaves again in the same transaction.
    receive() external payable {
        if (msg.sender != address(weth)) revert NoEth();
    }

    function _depositNote(address token, uint256 amount, uint256 owner_, bytes calldata encryptedOutput)
        internal
        returns (uint256 commitment)
    {
        if (amount == 0) revert ZeroAmount();
        if (amount >= MAX_AMOUNT) revert AmountTooLarge();
        if (owner_ >= FIELD) revert OutsideField();
        held[token] += amount;
        _checkCap(token);
        commitment = commitmentOf(token, amount, owner_);
        _insert(commitment, encryptedOutput);
        emit Deposited(msg.sender, token, amount);
    }

    function _checkCap(address token) internal view {
        uint256 c = cap[token];
        if (c != 0 && held[token] > c) revert CapReached();
    }

    /// @notice Spends up to two notes and writes two, then runs `ext.action`. Anyone may submit it (usually a relayer);
    /// the proof fixes the action, recipient, relayer and fee, so the submitter cannot change them.
    function transact(Proof calldata p, ExtData calldata ext) external nonReentrant {
        if (p.inNullifier[0] == p.inNullifier[1]) revert SameNullifier();
        for (uint256 i; i < 2; i++) {
            if (p.inNullifier[i] >= FIELD || p.outCommitment[i] >= FIELD) revert OutsideField();
            if (spent[p.inNullifier[i]]) revert AlreadySpent();
        }
        if (!isKnownRoot(p.root)) revert UnknownRoot();
        uint256 outA = _outflow(p.publicAmountA);
        uint256 outB = _outflow(p.publicAmountB);
        if (ext.relayer == address(0) && ext.fee != 0) revert BadFee();

        uint256 extHash = uint256(keccak256(abi.encode(ext))) % FIELD;
        uint256[10] memory pub = [
            p.root,
            uint256(uint160(p.tokenA)),
            uint256(uint160(p.tokenB)),
            p.publicAmountA,
            p.publicAmountB,
            extHash,
            p.inNullifier[0],
            p.inNullifier[1],
            p.outCommitment[0],
            p.outCommitment[1]
        ];
        if (
            !verifier.verifyProof(
                [p.proof[0], p.proof[1]],
                [[p.proof[2], p.proof[3]], [p.proof[4], p.proof[5]]],
                [p.proof[6], p.proof[7]],
                pub
            )
        ) revert BadProof();

        for (uint256 i; i < 2; i++) {
            spent[p.inNullifier[i]] = true;
            emit NewNullifier(p.inNullifier[i]);
        }
        _insert(p.outCommitment[0], ext.encryptedOutput0);
        _insert(p.outCommitment[1], ext.encryptedOutput1);

        uint8 act = ext.action;
        if (act >= ACTION_COLLECT && act <= ACTION_CLOSE) {
            // The relayer fee comes out of the proceeds, inside.
            _positionAction(p, ext, outA, outB);
            return;
        }

        // The fee comes out of what leaves on its token's side.
        if (ext.fee != 0) {
            if (ext.feeToken == p.tokenA && outA >= ext.fee) outA -= ext.fee;
            else if (ext.feeToken == p.tokenB && outB >= ext.fee) outB -= ext.fee;
            else revert BadFee();
            _pay(ext.feeToken, ext.relayer, ext.fee);
            emit RelayerPaid(ext.relayer, ext.feeToken, ext.fee);
        }

        if (act == ACTION_WITHDRAW) {
            if (ext.recipient == address(0)) revert ZeroRecipient();
            bool asEth = ext.actionData.length != 0 && abi.decode(ext.actionData, (Withdraw)).asEth;
            if (asEth && p.tokenA != address(weth) && p.tokenB != address(weth)) revert NoEth();
            if (outA != 0) _withdraw(p.tokenA, ext.recipient, outA, asEth && p.tokenA == address(weth));
            if (outB != 0) _withdraw(p.tokenB, ext.recipient, outB, asEth && p.tokenB == address(weth));
        } else if (act == ACTION_TRANSFER) {
            // Notes only change hands or shape; nothing but the relayer fee leaves.
            if (outA != 0 || outB != 0) revert BadAction();
        } else if (act == ACTION_OPEN_BIN) {
            _requireNotPaused();
            _openBin(p, ext, outA, outB);
        } else if (act == ACTION_OPEN_RANGE) {
            _requireNotPaused();
            _openRange(p, ext, outA, outB);
        } else if (act == ACTION_OPEN_UNI) {
            _requireNotPaused();
            _openUni(p, ext, outA, outB);
        } else if (act == ACTION_SWAP) {
            _requireNotPaused();
            if (p.tokenB != address(0) || outB != 0) revert BadAction();
            _swap(p.tokenA, outA, abi.decode(ext.actionData, (Swap)));
        } else {
            revert BadAction();
        }
    }

    // ───────────── views ─────────────

    function isKnownRoot(uint256 root) public view returns (bool) {
        if (root == 0) return false;
        uint32 i = currentRootIndex;
        for (uint32 n = 0; n < ROOT_HISTORY; n++) {
            if (roots[i] == root) return true;
            i = i == 0 ? ROOT_HISTORY - 1 : i - 1;
        }
        return false;
    }

    /// Address of the vault a position opened by a proof whose first nullifier is `nullifier0` gets.
    function vaultFor(uint256 nullifier0) external view returns (address) {
        return Clones.predictDeterministicAddress(vaultImplementation, bytes32(nullifier0));
    }

    function vaultBins(address vault) external view returns (uint24[] memory) {
        return _vaultBins[vault];
    }

    function latestRoot() external view returns (uint256) {
        return roots[currentRootIndex];
    }

    function commitmentCount() external view returns (uint256) {
        return commitments.length;
    }

    function getCommitments(uint256 from, uint256 count) external view returns (uint256[] memory page) {
        uint256 n = commitments.length;
        if (from >= n) return new uint256[](0);
        if (count > n - from) count = n - from;
        page = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            page[i] = commitments[from + i];
        }
    }

    // ───────────── positions ─────────────

    function _openBin(Proof calldata p, ExtData calldata ext, uint256 outA, uint256 outB) internal {
        OpenBin memory a = abi.decode(ext.actionData, (OpenBin));
        if (hub.poolKind(a.pool) != TesselHub.Kind.Bin) revert NotAPool();
        TesselBinPool pool = TesselBinPool(a.pool);
        address x = address(pool.tokenX());
        address y = address(pool.tokenY());
        (uint256 outX, uint256 outY) = _match(p, x, y, outA, outB);
        uint256 n = a.ids.length;
        if (n == 0 || a.amountsX.length != n || a.amountsY.length != n) revert BadBins();
        uint256 sumX;
        uint256 sumY;
        for (uint256 i; i < n; i++) {
            // Strictly increasing, so close can take every bin's full balance once.
            if (i != 0 && a.ids[i] <= a.ids[i - 1]) revert BadBins();
            sumX += a.amountsX[i];
            sumY += a.amountsY[i];
        }
        if (sumX > outX || sumY > outY) revert OverOutflow();

        address vault = _newVault(p.inNullifier[0], a.pool, true);
        _vaultBins[vault] = a.ids;
        IERC20(x).forceApprove(a.pool, sumX);
        IERC20(y).forceApprove(a.pool, sumY);
        (uint256 usedX, uint256 usedY,) = pool.addLiquidity(
            TesselBinPool.AddParams(a.ids, a.amountsX, a.amountsY, a.minShares, a.expectedActiveId, a.idSlippage, vault, a.deadline)
        );
        IERC20(x).forceApprove(a.pool, 0);
        IERC20(y).forceApprove(a.pool, 0);
        _settleOpen(vault, x, y, outX - usedX, outY - usedY, usedX, usedY, a.positionOwner, a.changeOwner);
    }

    function _openRange(Proof calldata p, ExtData calldata ext, uint256 outA, uint256 outB) internal {
        OpenRange memory a = abi.decode(ext.actionData, (OpenRange));
        if (hub.poolKind(a.pool) != TesselHub.Kind.Range) revert NotAPool();
        TesselRangePool pool = TesselRangePool(a.pool);
        address t0 = address(pool.token0());
        address t1 = address(pool.token1());
        (uint256 out0, uint256 out1) = _match(p, t0, t1, outA, outB);

        address vault = _newVault(p.inNullifier[0], a.pool, false);
        IERC20(t0).forceApprove(a.pool, out0);
        IERC20(t1).forceApprove(a.pool, out1);
        (uint256 used0, uint256 used1) = pool.mint(a.liquidity, out0, out1, vault, a.deadline);
        IERC20(t0).forceApprove(a.pool, 0);
        IERC20(t1).forceApprove(a.pool, 0);
        _settleOpen(vault, t0, t1, out0 - used0, out1 - used1, used0, used1, a.positionOwner, a.changeOwner);
    }

    /// Uniswap v3 position: the vault mints it from what left the notes and sends back exactly what it did not use.
    function _openUni(Proof calldata p, ExtData calldata ext, uint256 outA, uint256 outB) internal {
        INonfungiblePositionManagerLike npm = positionManager;
        if (address(npm) == address(0)) revert VenueOff();
        OpenUni memory a = abi.decode(ext.actionData, (OpenUni));
        (address t0, address t1) = p.tokenA < p.tokenB ? (p.tokenA, p.tokenB) : (p.tokenB, p.tokenA);
        if (t0 == t1) revert TokensMismatch();
        (uint256 out0, uint256 out1) = _match(p, t0, t1, outA, outB);

        address vault = _newVault(p.inNullifier[0], address(npm), false);
        uint256 b0 = IERC20(t0).balanceOf(address(this));
        uint256 b1 = IERC20(t1).balanceOf(address(this));
        if (out0 != 0) IERC20(t0).safeTransfer(vault, out0);
        if (out1 != 0) IERC20(t1).safeTransfer(vault, out1);
        (uint256 used0, uint256 used1) = PrivateLPVault(vault).uniMint(
            npm,
            INonfungiblePositionManagerLike.MintParams(
                t0, t1, a.fee, a.tickLower, a.tickUpper, out0, out1, a.amount0Min, a.amount1Min, vault, a.deadline
            )
        );
        if (b0 - IERC20(t0).balanceOf(address(this)) != used0 || b1 - IERC20(t1).balanceOf(address(this)) != used1) {
            revert WrongAmount();
        }
        _settleOpen(vault, t0, t1, out0 - used0, out1 - used1, used0, used1, a.positionOwner, a.changeOwner);
    }

    /// The proof's two tokens are the pool's two (either order), both allowed. Returns the outflows in pool order.
    function _match(Proof calldata p, address t0, address t1, uint256 outA, uint256 outB) internal view returns (uint256, uint256) {
        if (!allowedToken[t0] || !allowedToken[t1]) revert TokenNotAllowed();
        if (p.tokenA == t0 && p.tokenB == t1) return (outA, outB);
        if (p.tokenA == t1 && p.tokenB == t0) return (outB, outA);
        revert TokensMismatch();
    }

    function _newVault(uint256 salt, address pool, bool isBin) internal returns (address vault) {
        vault = Clones.cloneDeterministic(vaultImplementation, bytes32(salt));
        vaults[vault] = Vault(pool, isBin, true);
        emit PositionOpened(vault, pool);
    }

    function _settleOpen(
        address vault,
        address t0,
        address t1,
        uint256 change0,
        uint256 change1,
        uint256 used0,
        uint256 used1,
        uint256 positionOwner,
        uint256 changeOwner
    ) internal {
        held[t0] -= used0;
        held[t1] -= used1;
        if (change0 != 0) _note(t0, change0, changeOwner);
        if (change1 != 0) _note(t1, change1, changeOwner);
        _note(vault, 1, positionOwner);
    }

    /// Collect, remove, close. The proof must spend the position note: exactly 1 of the vault leaves, nothing else.
    function _positionAction(Proof calldata p, ExtData calldata ext, uint256 outA, uint256 outB) internal {
        address vault = p.tokenA;
        Vault storage v = vaults[vault];
        if (!v.open) revert NotAPosition();
        if (outA != 1 || outB != 0 || p.tokenB != address(0)) revert BadAction();
        PositionAction memory a = abi.decode(ext.actionData, (PositionAction));
        uint8 act = ext.action;

        bool uni = v.pool == address(positionManager);
        (address t0, address t1) = uni
            ? (PrivateLPVault(vault).token0(), PrivateLPVault(vault).token1())
            : v.isBin
                ? (address(TesselBinPool(v.pool).tokenX()), address(TesselBinPool(v.pool).tokenY()))
                : (address(TesselRangePool(v.pool).token0()), address(TesselRangePool(v.pool).token1()));
        uint256 b0 = IERC20(t0).balanceOf(address(this));
        uint256 b1 = IERC20(t1).balanceOf(address(this));

        if (uni) {
            uint256 l;
            if (act == ACTION_REMOVE) {
                if (a.amounts.length != 1 || a.amounts[0] == 0 || a.amounts[0] > type(uint128).max) revert BadAction();
                l = a.amounts[0];
            }
            PrivateLPVault(vault).uniOut(positionManager, uint128(l), act == ACTION_CLOSE, a.min0, a.min1, a.deadline);
        } else if (v.isBin) {
            if (act == ACTION_COLLECT) revert BadAction(); // bin fees stay in the bins
            _binOut(vault, v.pool, a, act == ACTION_CLOSE);
        } else {
            _rangeOut(vault, v.pool, a, act);
        }
        if (act == ACTION_CLOSE) {
            v.open = false;
            emit PositionClosed(vault);
        }

        uint256 got0 = IERC20(t0).balanceOf(address(this)) - b0;
        uint256 got1 = IERC20(t1).balanceOf(address(this)) - b1;
        if (ext.fee != 0) {
            if (ext.feeToken == t0 && got0 >= ext.fee) got0 -= ext.fee;
            else if (ext.feeToken == t1 && got1 >= ext.fee) got1 -= ext.fee;
            else revert BadFee();
            IERC20(ext.feeToken).safeTransfer(ext.relayer, ext.fee);
            emit RelayerPaid(ext.relayer, ext.feeToken, ext.fee);
        }
        if (got0 != 0) {
            held[t0] += got0;
            _note(t0, got0, a.proceedsOwner);
            emit Proceeds(vault, t0, got0);
        }
        if (got1 != 0) {
            held[t1] += got1;
            _note(t1, got1, a.proceedsOwner);
            emit Proceeds(vault, t1, got1);
        }
        if (act != ACTION_CLOSE) _note(vault, 1, a.positionOwner);
    }

    function _binOut(address vault, address pool, PositionAction memory a, bool all) internal {
        uint24[] storage bins = _vaultBins[vault];
        uint256 n = bins.length;
        if (!all && a.amounts.length != n) revert BadBins();
        uint24[] memory ids = new uint24[](n);
        uint256[] memory shares = new uint256[](n);
        uint256 k;
        for (uint256 i; i < n; i++) {
            uint256 s = all ? TesselBinPool(pool).balanceOf(bins[i], vault) : a.amounts[i];
            if (s == 0) continue;
            ids[k] = bins[i];
            shares[k] = s;
            k++;
        }
        if (k == 0) {
            if (all) return;
            revert ZeroAmount();
        }
        assembly ("memory-safe") {
            mstore(ids, k)
            mstore(shares, k)
        }
        PrivateLPVault(vault).binRemove(TesselBinPool(pool), ids, shares, a.min0, a.min1, a.deadline);
    }

    function _rangeOut(address vault, address pool, PositionAction memory a, uint8 act) internal {
        TesselRangePool r = TesselRangePool(pool);
        if (act == ACTION_REMOVE) {
            if (a.amounts.length != 1) revert BadAction();
            PrivateLPVault(vault).rangeBurn(r, a.amounts[0], a.min0, a.min1, a.deadline);
        } else if (act == ACTION_CLOSE) {
            uint256 l = r.balanceOf(vault);
            if (l != 0) PrivateLPVault(vault).rangeBurn(r, l, a.min0, a.min1, a.deadline);
            PrivateLPVault(vault).rangeCollect(r);
        } else {
            PrivateLPVault(vault).rangeCollect(r);
        }
    }

    /// A note the contract writes for an amount it only knows on chain, owned by `owner_` from the proof's ExtData.
    function _note(address token, uint256 amount, uint256 owner_) internal {
        if (owner_ >= FIELD) revert OutsideField();
        uint256 c = commitmentOf(token, amount, owner_);
        _insert(c, "");
        emit NoteWritten(c, token, amount, owner_);
    }

    // ───────────── internal ─────────────

    /// A public amount is 0 or negative in the field (p - x): value may leave, never appear.
    function _outflow(uint256 publicAmount) internal pure returns (uint256) {
        if (publicAmount == 0) return 0;
        if (publicAmount >= FIELD) revert OutsideField();
        uint256 out = FIELD - publicAmount;
        if (out >= MAX_AMOUNT) revert PositiveAmount();
        return out;
    }

    function _withdraw(address token, address to, uint256 amount, bool asEth) internal {
        if (asEth) {
            if (token != address(weth) || token == address(0)) revert NoEth();
            held[token] -= amount;
            weth.withdraw(amount);
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert EthSendFailed();
        } else {
            _pay(token, to, amount);
        }
        emit Withdrawn(to, token, amount);
    }

    // ───────────── swap ─────────────

    /// Exact input of `amountIn` of `tokenIn` (already out of the notes, relayer fee taken); output measured by balance.
    function _swap(address tokenIn, uint256 amountIn, Swap memory s) internal {
        if (amountIn == 0) revert ZeroAmount();
        if (block.timestamp > s.deadline) revert Expired();
        if (s.minAmountOut == 0 || s.tokenOut == tokenIn || !allowedToken[s.tokenOut]) revert BadRoute();
        if (vaults[tokenIn].pool != address(0)) revert NotAPosition();

        address venue;
        TesselRouter.Hop[] memory hops;
        if (s.venue == VENUE_TESSEL) {
            venue = address(router);
            if (venue == address(0)) revert VenueOff();
            hops = abi.decode(s.route, (TesselRouter.Hop[]));
            _checkTesselRoute(tokenIn, s.tokenOut, hops);
        } else if (s.venue == VENUE_UNISWAP_V3) {
            venue = address(uniswapRouter);
            if (venue == address(0)) revert VenueOff();
            _checkV3Path(tokenIn, s.tokenOut, s.route);
        } else {
            revert VenueOff();
        }

        uint256 inBefore = IERC20(tokenIn).balanceOf(address(this));
        uint256 outBefore = IERC20(s.tokenOut).balanceOf(address(this));
        IERC20(tokenIn).forceApprove(venue, amountIn);
        if (s.venue == VENUE_TESSEL) {
            router.swapExactIn(hops, amountIn, s.minAmountOut, address(this), s.deadline);
        } else {
            uniswapRouter.exactInput(IV3SwapRouterLike.ExactInputParams(s.route, address(this), amountIn, s.minAmountOut));
        }
        IERC20(tokenIn).forceApprove(venue, 0);
        if (inBefore - IERC20(tokenIn).balanceOf(address(this)) != amountIn) revert WrongAmount();
        uint256 got = IERC20(s.tokenOut).balanceOf(address(this)) - outBefore;
        if (got < s.minAmountOut) revert Slippage();

        held[tokenIn] -= amountIn;
        held[s.tokenOut] += got;
        emit Swapped(tokenIn, s.tokenOut, s.venue, amountIn, got);
        if (s.recipient == address(0)) {
            _checkCap(s.tokenOut);
            _note(s.tokenOut, got, s.outputOwner);
        } else {
            _withdraw(s.tokenOut, s.recipient, got, s.asEth);
        }
    }

    function _checkTesselRoute(address tokenIn, address tokenOut, TesselRouter.Hop[] memory hops) internal view {
        uint256 n = hops.length;
        if (n == 0 || n > 4) revert BadRoute();
        address prev = tokenIn;
        for (uint256 i; i < n; ++i) {
            (IERC20 tin, IERC20 tout) = router.hopTokens(hops[i]);
            if (address(tin) != prev || !allowedToken[address(tout)]) revert BadRoute();
            prev = address(tout);
        }
        if (prev != tokenOut) revert BadRoute();
    }

    /// Packed v3 path: token (20) | fee (3) | token (20) | ... The first token is `tokenIn`, the last is `tokenOut`, and
    /// every token after the first is allowed. SwapRouter02 only reaches pools of the Uniswap v3 factory.
    function _checkV3Path(address tokenIn, address tokenOut, bytes memory path) internal view {
        uint256 len = path.length;
        if (len < 43 || (len - 20) % 23 != 0 || (len - 20) / 23 > 4) revert BadRoute();
        if (_addressAt(path, 0) != tokenIn) revert BadRoute();
        address t;
        for (uint256 off = 23; off < len; off += 23) {
            t = _addressAt(path, off);
            if (!allowedToken[t]) revert BadRoute();
        }
        if (t != tokenOut) revert BadRoute();
    }

    function _addressAt(bytes memory b, uint256 off) internal pure returns (address a) {
        assembly ("memory-safe") {
            a := shr(96, mload(add(add(b, 32), off)))
        }
    }

    function _pay(address token, address to, uint256 amount) internal {
        // Only allowed tokens were ever deposited, so `held` covers every real outflow; anything else underflows here.
        held[token] -= amount;
        IERC20(token).safeTransfer(to, amount);
    }

    function _insert(uint256 leaf, bytes memory encryptedOutput) internal {
        uint256 next = commitments.length;
        if (next >= 2 ** LEVELS) revert TreeFull();
        uint32 index = uint32(next);
        commitments.push(leaf);

        uint256 node = leaf;
        uint32 i = index;
        for (uint32 level = 0; level < LEVELS; level++) {
            if (i % 2 == 0) {
                filledSubtrees[level] = node;
                node = PoseidonT3.hash([node, zeros[level]]);
            } else {
                node = PoseidonT3.hash([filledSubtrees[level], node]);
            }
            i /= 2;
        }
        currentRootIndex = (currentRootIndex + 1) % ROOT_HISTORY;
        roots[currentRootIndex] = node;
        emit NewCommitment(leaf, index, encryptedOutput);
    }
}
