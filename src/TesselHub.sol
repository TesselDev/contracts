// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {TesselBinPool} from "./TesselBinPool.sol";
import {TesselRangePool} from "./TesselRangePool.sol";
import {BinPoolDeployer, RangePoolDeployer} from "./PoolDeployers.sol";
import {VolatilityFee} from "./libraries/VolatilityFee.sol";

/// @title TesselHub — pool factory and registry
/// @notice Anyone can create a pool from an approved preset. The owner (a Safe on mainnet) can add presets,
/// set the fee recipient and the protocol share of fees (capped at 50% inside every pool). The owner cannot
/// move, pause or upgrade pools.
contract TesselHub is Ownable2Step {
    enum Kind {
        None,
        Bin,
        Range
    }

    struct RangePreset {
        uint24 baseFee; // 1e6 = 100%
        uint24 startFee; // launch fee at t = 0 (>= baseFee)
        uint32 decaySeconds; // time for the launch fee to fall to baseFee
        bool enabled;
    }

    BinPoolDeployer public immutable binDeployer;
    RangePoolDeployer public immutable rangeDeployer;
    address public feeRecipient;
    uint16 public defaultProtocolShare;

    mapping(uint16 => VolatilityFee.Params) public binPresets; // binStep => params
    mapping(uint16 => bool) public binStepEnabled;
    mapping(uint8 => RangePreset) public rangePresets;

    mapping(address => Kind) public poolKind;
    address[] public allPools;
    /// @dev tokenX => tokenY => binStep => pool
    mapping(address => mapping(address => mapping(uint16 => address))) public getBinPool;

    event BinPresetSet(uint16 binStep, VolatilityFee.Params params, bool enabled);
    event RangePresetSet(uint8 id, RangePreset preset);
    event FeeRecipientSet(address recipient);
    event DefaultProtocolShareSet(uint16 share);
    event BinPoolCreated(address indexed pool, address indexed tokenX, address indexed tokenY, uint16 binStep, uint24 activeId);
    event RangePoolCreated(
        address indexed pool, address indexed token0, address indexed token1, uint160 sqrtPriceLowX96, uint160 sqrtPriceHighX96, uint8 preset
    );

    error SameToken();
    error ZeroAddress();
    error PresetDisabled();
    error PoolExists();
    error ShareTooHigh();
    error BadPreset();

    constructor(
        address owner_,
        address feeRecipient_,
        uint16 protocolShare_,
        BinPoolDeployer binDeployer_,
        RangePoolDeployer rangeDeployer_
    ) Ownable(owner_) {
        binDeployer = binDeployer_;
        rangeDeployer = rangeDeployer_;
        if (feeRecipient_ == address(0)) revert ZeroAddress();
        if (protocolShare_ > 5_000) revert ShareTooHigh();
        feeRecipient = feeRecipient_;
        defaultProtocolShare = protocolShare_;
    }

    // ───────────── admin ─────────────

    function setBinPreset(uint16 binStep, VolatilityFee.Params calldata params, bool enabled) external onlyOwner {
        if (binStep == 0 || binStep > 200) revert BadPreset();
        VolatilityFee.validate(params);
        binPresets[binStep] = params;
        binStepEnabled[binStep] = enabled;
        emit BinPresetSet(binStep, params, enabled);
    }

    function setRangePreset(uint8 id, RangePreset calldata p) external onlyOwner {
        if (p.startFee < p.baseFee || p.startFee > 100_000 || p.baseFee == 0) revert BadPreset();
        rangePresets[id] = p;
        emit RangePresetSet(id, p);
    }

    function setFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert ZeroAddress();
        feeRecipient = r;
        emit FeeRecipientSet(r);
    }

    function setDefaultProtocolShare(uint16 share) external onlyOwner {
        if (share > 5_000) revert ShareTooHigh();
        defaultProtocolShare = share;
        emit DefaultProtocolShareSet(share);
    }

    function setPoolProtocolShare(address pool, uint16 share) external onlyOwner {
        Kind k = poolKind[pool];
        if (k == Kind.Bin) TesselBinPool(pool).setProtocolShare(share);
        else if (k == Kind.Range) TesselRangePool(pool).setProtocolShare(share);
        else revert ZeroAddress();
    }

    // ───────────── pools ─────────────

    function sortTokens(address a, address b) public pure returns (address, address) {
        if (a == b) revert SameToken();
        if (a == address(0) || b == address(0)) revert ZeroAddress();
        return a < b ? (a, b) : (b, a);
    }

    /// @param activeId starting bin; the price is token1 per token0 after sorting.
    function createBinPool(address tokenA, address tokenB, uint16 binStep, uint24 activeId) external returns (address pool) {
        (address x, address y) = sortTokens(tokenA, tokenB);
        if (!binStepEnabled[binStep]) revert PresetDisabled();
        if (getBinPool[x][y][binStep] != address(0)) revert PoolExists();
        pool = binDeployer.deploy(
            keccak256(abi.encode(x, y, binStep)), IERC20(x), IERC20(y), binStep, activeId, binPresets[binStep], defaultProtocolShare
        );
        getBinPool[x][y][binStep] = pool;
        poolKind[pool] = Kind.Bin;
        allPools.push(pool);
        emit BinPoolCreated(pool, x, y, binStep, activeId);
    }

    /// @notice Creates a single-range pool. Several range pools may exist per pair (different ranges or presets).
    function createRangePool(
        address tokenA,
        address tokenB,
        uint160 sqrtPriceLowX96,
        uint160 sqrtPriceHighX96,
        uint160 sqrtPriceStartX96,
        uint8 preset
    ) external returns (address pool) {
        (address t0, address t1) = sortTokens(tokenA, tokenB);
        RangePreset memory p = rangePresets[preset];
        if (!p.enabled) revert PresetDisabled();
        pool = rangeDeployer.deploy(
            RangePoolDeployer.Args({
                token0: IERC20(t0),
                token1: IERC20(t1),
                sqrtLow: sqrtPriceLowX96,
                sqrtHigh: sqrtPriceHighX96,
                sqrtStart: sqrtPriceStartX96,
                baseFee: p.baseFee,
                startFee: p.startFee,
                decaySeconds: p.decaySeconds,
                protocolShare: defaultProtocolShare
            })
        );
        poolKind[pool] = Kind.Range;
        allPools.push(pool);
        emit RangePoolCreated(pool, t0, t1, sqrtPriceLowX96, sqrtPriceHighX96, preset);
    }

    function poolCount() external view returns (uint256) {
        return allPools.length;
    }

    function isPool(address pool) external view returns (bool) {
        return poolKind[pool] != Kind.None;
    }
}
