// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TesselHub} from "./TesselHub.sol";
import {TesselRangePool} from "./TesselRangePool.sol";
import {RangeMath} from "./libraries/RangeMath.sol";

/// @notice Chainlink AggregatorV3 subset.
interface IPriceFeed {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256 answer, uint256 startedAt, uint256 updatedAt, uint80);
}

/// @title CreditVault — holds the LP collateral of one loan
/// @notice One clone per loan, so the range pool pays each loan's LP fees separately; they always belong to the borrower.
contract CreditVault {
    address public immutable credit;

    error OnlyCredit();

    constructor() {
        credit = msg.sender;
    }

    function push(IERC20 lp, uint256 amount, address to) external {
        if (msg.sender != credit) revert OnlyCredit();
        SafeERC20.safeTransfer(lp, to, amount);
    }

    function collect(TesselRangePool pool, address to) external returns (uint256, uint256) {
        if (msg.sender != credit) revert OnlyCredit();
        return pool.collect(to);
    }
}

/// @title TesselCredit — borrow USDG against Tessel range-pool LP
/// @notice Lenders deposit USDG for shares. Borrowers lock range LP and take a fixed-tenor loan with a flat fee
/// (1% per 30 days). Collateral is valued at the **oracle** price with the range formula, never at the pool's spot
/// price, so moving the pool cannot change a loan's health. A loan below its liquidation threshold, or past due plus
/// one day, can be liquidated by anyone: the liquidator pays the collateral value less a discount and receives the LP;
/// lenders are paid first, then the reserve and treasury, and any surplus is the borrower's to claim.
/// The owner can pause new deposits and loans only; repay, withdraw, add collateral, liquidate and claim never pause.
/// Ported in spirit from Sailbound's LendingPool. See docs/INVARIANTS.md (items 30–36).
contract TesselCredit is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant FEE_BPS_30D = 100; // 1% per 30 days
    uint256 public constant LENDER_FEE_BPS = 8_000;
    uint256 public constant RESERVE_FEE_BPS = 1_500; // rest of the fee (5%) to the treasury
    uint256 public constant MAX_BORROWER_BPS = 2_000; // one address may owe at most 20% of lender assets
    uint256 public constant GRACE = 1 days;
    uint256 internal constant VIRTUAL_SHARES = 1e6; // first-depositor inflation guard
    uint256 internal constant Q96 = 1 << 96;

    uint256 public constant MIN_LTV_BPS = 1_000;
    uint256 public constant MAX_LTV_BPS = 5_000;
    uint256 public constant MIN_LIQ_THRESHOLD_BPS = 11_000;
    uint256 public constant MAX_LIQ_THRESHOLD_BPS = 15_000;
    uint256 public constant MAX_LTV_X_THRESHOLD = 85_000_000; // ltv × threshold: keeps a buffer between borrow and liquidation
    uint256 public constant MAX_LIQ_DISCOUNT_BPS = 500;
    uint256 public constant MIN_MAX_AGE = 60;
    uint256 public constant MAX_MAX_AGE = 3 days;

    struct Market {
        bool listed;
        bool enabled; // false: no new loans; open loans unaffected
        IPriceFeed feed0; // address(0) only when the token is USDG (priced at 1)
        IPriceFeed feed1;
        uint16 ltvBps;
        uint16 liqThresholdBps;
        uint32 maxAge;
        uint256 debtCap;
        uint256 debt;
    }

    enum Status {
        None,
        Open,
        Repaid,
        Liquidated
    }

    struct Loan {
        address borrower;
        address pool;
        CreditVault vault;
        uint64 borrowedAt;
        uint64 dueAt;
        uint16 liqThresholdBps; // frozen at borrow
        Status status;
        uint256 collateral; // LP units
        uint256 principal;
        uint256 fee;
    }

    IERC20 public immutable usdg;
    TesselHub public immutable hub;
    address public immutable vaultImplementation;

    address public treasury;
    uint256 public depositCap = 10_000e6;
    uint256 public minLoan = 10e6;
    uint256 public liqDiscountBps = 300;

    uint256 public idle; // lender USDG not lent out
    uint256 public principalOut;
    uint256 public reserve; // covers lender shortfalls in liquidations
    uint256 public treasuryAccrued;
    uint256 public totalClaimable; // liquidation surplus owed to borrowers
    uint256 public totalShares;
    uint256 public lenderLoss;

    mapping(address => uint256) public sharesOf;
    mapping(address => Market) public markets;
    address[] public marketList;
    mapping(address => uint256) public debtOf;
    mapping(address => uint256) public claimable;
    mapping(uint256 => Loan) public loans;
    uint256 public loanCount;

    event Deposited(address indexed lender, uint256 amount, uint256 shares);
    event Withdrawn(address indexed lender, uint256 shares, uint256 amount);
    event Borrowed(uint256 indexed loanId, address indexed borrower, address indexed pool, address vault, uint256 collateral, uint256 principal, uint256 fee, uint64 dueAt);
    event CollateralAdded(uint256 indexed loanId, address indexed from, uint256 amount);
    event Repaid(uint256 indexed loanId, address indexed borrower, address payer, uint256 principal, uint256 fee);
    event Liquidated(uint256 indexed loanId, address indexed borrower, address indexed liquidator, uint256 value, uint256 paid, uint256 toLenders, uint256 toBorrower, uint256 reserveUsed, uint256 loss);
    event Claimed(address indexed who, uint256 amount);
    event TreasuryClaimed(address indexed treasury, uint256 amount);
    event ReserveFunded(address indexed from, uint256 amount);
    event MarketListed(address indexed pool, address feed0, address feed1, uint256 ltvBps, uint256 liqThresholdBps, uint256 maxAge, uint256 debtCap);
    event MarketUpdated(address indexed pool, bool enabled, uint256 ltvBps, uint256 liqThresholdBps, uint256 maxAge, uint256 debtCap);
    event TreasurySet(address treasury);
    event DepositCapSet(uint256 cap);
    event MinLoanSet(uint256 minLoan);
    event LiqDiscountSet(uint256 bps);

    error ZeroAddress();
    error ZeroAmount();
    error ZeroShares();
    error DepositCapExceeded();
    error NoLiquidity();
    error NotRangePool();
    error AlreadyListed();
    error BadParam();
    error MarketClosed();
    error BadTenor();
    error BelowMinLoan();
    error ExceedsLtv();
    error ExceedsBorrowerCap();
    error ExceedsMarketCap();
    error LoanNotOpen();
    error NotBorrower();
    error NotLiquidatable();
    error StalePrice();
    error TransferMismatch();

    constructor(address owner_, IERC20 usdg_, TesselHub hub_, address treasury_) Ownable(owner_) {
        if (address(usdg_) == address(0) || address(hub_) == address(0) || treasury_ == address(0)) revert ZeroAddress();
        usdg = usdg_;
        hub = hub_;
        treasury = treasury_;
        vaultImplementation = address(new CreditVault());
    }

    // ───────────────────────── lenders ─────────────────────────

    function lenderAssets() public view returns (uint256) {
        return idle + principalOut;
    }

    function sharesToAssets(uint256 shares) public view returns (uint256) {
        return (shares * (lenderAssets() + 1)) / (totalShares + VIRTUAL_SHARES);
    }

    function deposit(uint256 amount) external whenNotPaused nonReentrant returns (uint256 shares) {
        if (amount == 0) revert ZeroAmount();
        uint256 la = lenderAssets();
        if (la + amount > depositCap) revert DepositCapExceeded();
        shares = (amount * (totalShares + VIRTUAL_SHARES)) / (la + 1); // rounds down: favours the pool
        if (shares == 0) revert ZeroShares();
        _pullExact(usdg, amount);
        idle += amount;
        totalShares += shares;
        sharesOf[msg.sender] += shares;
        emit Deposited(msg.sender, amount, shares);
    }

    /// @notice Withdraws up to what is idle. Never paused.
    function withdraw(uint256 shares) external nonReentrant returns (uint256 amount) {
        if (shares == 0 || shares > sharesOf[msg.sender]) revert ZeroShares();
        amount = sharesToAssets(shares); // rounds down
        if (amount > idle) revert NoLiquidity();
        sharesOf[msg.sender] -= shares;
        totalShares -= shares;
        idle -= amount;
        usdg.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, shares, amount);
    }

    // ───────────────────────── borrowers ─────────────────────────

    function isTenor(uint256 tenorDays) public pure returns (bool) {
        return tenorDays == 7 || tenorDays == 14 || tenorDays == 30 || tenorDays == 90;
    }

    function feeFor(uint256 principal, uint256 tenorDays) public pure returns (uint256) {
        return Math.ceilDiv(principal * FEE_BPS_30D * tenorDays, BPS * 30);
    }

    function borrowerCap() public view returns (uint256) {
        return (lenderAssets() * MAX_BORROWER_BPS) / BPS;
    }

    function borrow(address pool, uint256 collateral, uint256 principal, uint256 tenorDays)
        external
        whenNotPaused
        nonReentrant
        returns (uint256 loanId, address vault)
    {
        Market storage m = markets[pool];
        if (!m.listed || !m.enabled) revert MarketClosed();
        if (!isTenor(tenorDays)) revert BadTenor();
        if (collateral == 0) revert ZeroAmount();
        if (principal < minLoan) revert BelowMinLoan();
        if (principal * BPS > lpValue(pool, collateral) * m.ltvBps) revert ExceedsLtv();
        if (debtOf[msg.sender] + principal > borrowerCap()) revert ExceedsBorrowerCap();
        if (principal > idle) revert NoLiquidity();
        if (m.debt + principal > m.debtCap) revert ExceedsMarketCap();

        vault = Clones.clone(vaultImplementation);
        _pullExactTo(IERC20(pool), collateral, vault);
        uint256 fee = feeFor(principal, tenorDays);
        uint64 dueAt = uint64(block.timestamp + tenorDays * 1 days);
        loanId = ++loanCount;
        loans[loanId] = Loan({
            borrower: msg.sender,
            pool: pool,
            vault: CreditVault(vault),
            borrowedAt: uint64(block.timestamp),
            dueAt: dueAt,
            liqThresholdBps: m.liqThresholdBps,
            status: Status.Open,
            collateral: collateral,
            principal: principal,
            fee: fee
        });
        idle -= principal;
        principalOut += principal;
        debtOf[msg.sender] += principal;
        m.debt += principal;
        usdg.safeTransfer(msg.sender, principal);
        emit Borrowed(loanId, msg.sender, pool, vault, collateral, principal, fee, dueAt);
    }

    /// @notice Anyone may add LP to an open loan. Never paused and needs no price.
    function addCollateral(uint256 loanId, uint256 amount) external nonReentrant {
        Loan storage l = loans[loanId];
        if (l.status != Status.Open) revert LoanNotOpen();
        if (amount == 0) revert ZeroAmount();
        _pullExactTo(IERC20(l.pool), amount, address(l.vault));
        l.collateral += amount;
        emit CollateralAdded(loanId, msg.sender, amount);
    }

    /// @notice Pays principal + fee in full (anyone may pay); the LP and its fees go back to the borrower.
    /// Works at any time before liquidation, also with a stale price or while paused.
    function repay(uint256 loanId) external nonReentrant {
        Loan storage l = loans[loanId];
        if (l.status != Status.Open) revert LoanNotOpen();
        uint256 lenderFee = (l.fee * LENDER_FEE_BPS) / BPS;
        uint256 reserveFee = (l.fee * RESERVE_FEE_BPS) / BPS;
        l.status = Status.Repaid;
        _closeBook(l);
        idle += l.principal + lenderFee;
        reserve += reserveFee;
        treasuryAccrued += l.fee - lenderFee - reserveFee;
        usdg.safeTransferFrom(msg.sender, address(this), l.principal + l.fee);
        l.vault.collect(TesselRangePool(l.pool), l.borrower);
        l.vault.push(IERC20(l.pool), l.collateral, l.borrower);
        emit Repaid(loanId, l.borrower, msg.sender, l.principal, l.fee);
    }

    /// @notice LP fees earned by the collateral are never part of it: the borrower collects them at any time.
    function collectFees(uint256 loanId) external nonReentrant returns (uint256 f0, uint256 f1) {
        Loan storage l = loans[loanId];
        if (l.status != Status.Open) revert LoanNotOpen();
        if (msg.sender != l.borrower) revert NotBorrower();
        (f0, f1) = l.vault.collect(TesselRangePool(l.pool), l.borrower);
    }

    // ───────────────────────── liquidation ─────────────────────────

    /// @notice Collateral value / (principal + fee), in bps. Reverts when a price is stale.
    function healthBps(uint256 loanId) public view returns (uint256) {
        Loan storage l = loans[loanId];
        if (l.status != Status.Open) revert LoanNotOpen();
        return (lpValue(l.pool, l.collateral) * BPS) / (l.principal + l.fee);
    }

    function isLiquidatable(uint256 loanId) public view returns (bool) {
        Loan storage l = loans[loanId];
        if (l.status != Status.Open) return false;
        uint256 h = healthBps(loanId);
        return block.timestamp > uint256(l.dueAt) + GRACE || h < l.liqThresholdBps;
    }

    /// @notice The liquidator pays the collateral value less the discount and receives the LP. Needs a fresh price,
    /// also for overdue loans. Lenders get principal + 80% of the fee first; a shortfall is covered by the reserve;
    /// after the fee shares, the surplus is the borrower's to claim.
    function liquidate(uint256 loanId) external nonReentrant returns (uint256 paid) {
        Loan storage l = loans[loanId];
        if (l.status != Status.Open) revert LoanNotOpen();
        uint256 value = lpValue(l.pool, l.collateral);
        bool overdue = block.timestamp > uint256(l.dueAt) + GRACE;
        if (!overdue && value * BPS >= (l.principal + l.fee) * l.liqThresholdBps) revert NotLiquidatable();

        paid = (value * (BPS - liqDiscountBps)) / BPS;
        Split memory sp = split(paid, l.principal, l.fee, reserve);
        l.status = Status.Liquidated;
        _closeBook(l);
        reserve = reserve - sp.reserveUsed + sp.toReserve;
        idle += sp.toLenders;
        treasuryAccrued += sp.toTreasury;
        lenderLoss += sp.loss;
        if (sp.toBorrower != 0) {
            claimable[l.borrower] += sp.toBorrower;
            totalClaimable += sp.toBorrower;
        }
        usdg.safeTransferFrom(msg.sender, address(this), paid);
        l.vault.collect(TesselRangePool(l.pool), l.borrower);
        l.vault.push(IERC20(l.pool), l.collateral, msg.sender);
        emit Liquidated(loanId, l.borrower, msg.sender, value, paid, sp.toLenders, sp.toBorrower, sp.reserveUsed, sp.loss);
    }

    struct Split {
        uint256 toLenders;
        uint256 toReserve;
        uint256 toTreasury;
        uint256 toBorrower;
        uint256 reserveUsed;
        uint256 loss;
    }

    /// @notice How a liquidation payment is shared. Pure, so the site can show it before anyone liquidates.
    function split(uint256 paid, uint256 principal, uint256 fee, uint256 reserveAvail) public pure returns (Split memory sp) {
        uint256 lenderFee = (fee * LENDER_FEE_BPS) / BPS;
        uint256 owedLender = principal + lenderFee;
        if (paid >= owedLender) {
            sp.toLenders = owedLender;
            uint256 rest = paid - owedLender;
            sp.toReserve = Math.min(rest, (fee * RESERVE_FEE_BPS) / BPS);
            rest -= sp.toReserve;
            sp.toTreasury = Math.min(rest, fee - lenderFee - (fee * RESERVE_FEE_BPS) / BPS);
            sp.toBorrower = rest - sp.toTreasury;
        } else {
            sp.reserveUsed = Math.min(reserveAvail, owedLender - paid);
            sp.toLenders = paid + sp.reserveUsed;
        }
        sp.loss = sp.toLenders < principal ? principal - sp.toLenders : 0;
    }

    // ───────────────────────── claims and reserve ─────────────────────────

    function claim() external nonReentrant returns (uint256 amt) {
        amt = claimable[msg.sender];
        if (amt == 0) revert ZeroAmount();
        claimable[msg.sender] = 0;
        totalClaimable -= amt;
        usdg.safeTransfer(msg.sender, amt);
        emit Claimed(msg.sender, amt);
    }

    /// @notice Sends the treasury's share to the treasury address. Anyone may trigger it.
    function claimTreasury() external nonReentrant returns (uint256 amt) {
        amt = treasuryAccrued;
        if (amt == 0) revert ZeroAmount();
        treasuryAccrued = 0;
        usdg.safeTransfer(treasury, amt);
        emit TreasuryClaimed(treasury, amt);
    }

    function fundReserve(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _pullExact(usdg, amount);
        reserve += amount;
        emit ReserveFunded(msg.sender, amount);
    }

    // ───────────────────────── pricing ─────────────────────────

    /// @notice USD price of one whole token, 18 decimals. Reverts on a stale or bad answer.
    function tokenPrice(IPriceFeed feed, address token, uint256 maxAge) public view returns (uint256) {
        if (address(feed) == address(0)) {
            if (token != address(usdg)) revert StalePrice();
            return 1e18;
        }
        (, int256 answer,, uint256 updatedAt,) = feed.latestRoundData();
        if (answer <= 0 || updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > maxAge) revert StalePrice();
        return Math.mulDiv(uint256(answer), 1e18, 10 ** feed.decimals());
    }

    /// @notice Oracle sqrt price (token1 per token0, raw units, Q64.96) for a market.
    function oracleSqrtPriceX96(address pool) public view returns (uint256) {
        Market storage m = markets[pool];
        TesselRangePool p = TesselRangePool(pool);
        address t0 = address(p.token0());
        address t1 = address(p.token1());
        uint256 p0 = tokenPrice(m.feed0, t0, m.maxAge);
        uint256 p1 = tokenPrice(m.feed1, t1, m.maxAge);
        // raw price = (p0 / 10^dec0) / (p1 / 10^dec1)
        uint256 num = p0 * 10 ** IERC20Metadata(t1).decimals();
        uint256 den = p1 * 10 ** IERC20Metadata(t0).decimals();
        return Math.sqrt(Math.mulDiv(num, Q96 * Q96, den));
    }

    /// @notice USDG value (6 decimals) of `L` LP at the oracle price, rounded down. Independent of the pool's price.
    function lpValue(address pool, uint256 L) public view returns (uint256) {
        Market storage m = markets[pool];
        if (!m.listed) revert MarketClosed();
        TesselRangePool p = TesselRangePool(pool);
        uint256 sLo = p.sqrtLowX96();
        uint256 sHi = p.sqrtHighX96();
        uint256 s = Math.min(Math.max(oracleSqrtPriceX96(pool), sLo), sHi);
        uint256 a0 = RangeMath.amount0(L, s, sHi, false);
        uint256 a1 = RangeMath.amount1(L, sLo, s, false);
        address t0 = address(p.token0());
        address t1 = address(p.token1());
        uint256 v0 = Math.mulDiv(a0, tokenPrice(m.feed0, t0, m.maxAge), 10 ** (uint256(IERC20Metadata(t0).decimals()) + 12));
        uint256 v1 = Math.mulDiv(a1, tokenPrice(m.feed1, t1, m.maxAge), 10 ** (uint256(IERC20Metadata(t1).decimals()) + 12));
        return v0 + v1;
    }

    // ───────────────────────── owner ─────────────────────────

    function listMarket(address pool, IPriceFeed feed0, IPriceFeed feed1, uint256 ltvBps, uint256 liqThresholdBps, uint256 maxAge, uint256 debtCap)
        external
        onlyOwner
    {
        if (hub.poolKind(pool) != TesselHub.Kind.Range) revert NotRangePool();
        if (markets[pool].listed) revert AlreadyListed();
        TesselRangePool p = TesselRangePool(pool);
        if (address(feed0) == address(0) && address(p.token0()) != address(usdg)) revert BadParam();
        if (address(feed1) == address(0) && address(p.token1()) != address(usdg)) revert BadParam();
        _checkRisk(ltvBps, liqThresholdBps, maxAge);
        markets[pool] = Market({
            listed: true,
            enabled: true,
            feed0: feed0,
            feed1: feed1,
            ltvBps: uint16(ltvBps),
            liqThresholdBps: uint16(liqThresholdBps),
            maxAge: uint32(maxAge),
            debtCap: debtCap,
            debt: 0
        });
        marketList.push(pool);
        lpValue(pool, 1e18); // feeds must answer now
        emit MarketListed(pool, address(feed0), address(feed1), ltvBps, liqThresholdBps, maxAge, debtCap);
    }

    /// @notice Changes apply to new loans; an open loan keeps the threshold it was opened with.
    function updateMarket(address pool, bool enabled, uint256 ltvBps, uint256 liqThresholdBps, uint256 maxAge, uint256 debtCap)
        external
        onlyOwner
    {
        Market storage m = markets[pool];
        if (!m.listed) revert MarketClosed();
        _checkRisk(ltvBps, liqThresholdBps, maxAge);
        m.enabled = enabled;
        m.ltvBps = uint16(ltvBps);
        m.liqThresholdBps = uint16(liqThresholdBps);
        m.maxAge = uint32(maxAge);
        m.debtCap = debtCap;
        emit MarketUpdated(pool, enabled, ltvBps, liqThresholdBps, maxAge, debtCap);
    }

    function _checkRisk(uint256 ltv, uint256 th, uint256 maxAge) internal pure {
        if (ltv < MIN_LTV_BPS || ltv > MAX_LTV_BPS) revert BadParam();
        if (th < MIN_LIQ_THRESHOLD_BPS || th > MAX_LIQ_THRESHOLD_BPS) revert BadParam();
        if (ltv * th > MAX_LTV_X_THRESHOLD) revert BadParam();
        if (maxAge < MIN_MAX_AGE || maxAge > MAX_MAX_AGE) revert BadParam();
    }

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert ZeroAddress();
        treasury = t;
        emit TreasurySet(t);
    }

    function setDepositCap(uint256 cap) external onlyOwner {
        depositCap = cap;
        emit DepositCapSet(cap);
    }

    function setMinLoan(uint256 v) external onlyOwner {
        if (v == 0) revert BadParam();
        minLoan = v;
        emit MinLoanSet(v);
    }

    function setLiqDiscount(uint256 bps) external onlyOwner {
        if (bps > MAX_LIQ_DISCOUNT_BPS) revert BadParam();
        liqDiscountBps = bps;
        emit LiqDiscountSet(bps);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    function marketCount() external view returns (uint256) {
        return marketList.length;
    }

    // ───────────────────────── internals ─────────────────────────

    function _closeBook(Loan storage l) internal {
        principalOut -= l.principal;
        debtOf[l.borrower] -= l.principal;
        markets[l.pool].debt -= l.principal;
    }

    /// @dev Refuses fee-on-transfer tokens: the amount received must match exactly.
    function _pullExact(IERC20 token, uint256 amount) internal {
        _pullExactTo(token, amount, address(this));
    }

    function _pullExactTo(IERC20 token, uint256 amount, address to) internal {
        uint256 before = token.balanceOf(to);
        token.safeTransferFrom(msg.sender, to, amount);
        if (token.balanceOf(to) - before != amount) revert TransferMismatch();
    }
}
