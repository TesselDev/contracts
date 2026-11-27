// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Dynamic fee for bin pools: a base fee plus a variable part that grows with the number of bins
/// the price crossed recently and decays when the market is quiet.
library VolatilityFee {
    uint256 internal constant MAX_FEE = 1e17; // 10%
    uint256 internal constant BPS = 10_000;

    struct Params {
        uint16 baseFactor; // base fee = baseFactor * binStep * 1e10   (5_000 with step 25 = 0.125%)
        uint16 filterPeriod; // seconds: swaps closer than this share the same reference
        uint16 decayPeriod; // seconds: after this the reference resets to zero
        uint16 reductionFactor; // bps of the accumulator kept as reference after a filter period
        uint24 variableFeeControl; // scales the variable part
        uint24 maxVolatilityAccumulator;
    }

    struct State {
        uint24 volatilityAccumulator;
        uint24 volatilityReference;
        uint24 idReference;
        uint40 lastUpdate;
    }

    error BadParams();

    function validate(Params memory p) internal pure {
        if (p.filterPeriod >= p.decayPeriod || p.reductionFactor > BPS || p.baseFactor == 0) revert BadParams();
    }

    /// @dev Called once at the start of a swap.
    function updateReferences(State memory s, Params memory p, uint24 activeId, uint256 nowTs) internal pure {
        uint256 dt = nowTs - s.lastUpdate;
        if (dt >= p.filterPeriod) {
            s.idReference = activeId;
            s.volatilityReference =
                dt < p.decayPeriod ? uint24((uint256(s.volatilityAccumulator) * p.reductionFactor) / BPS) : 0;
        }
        s.lastUpdate = uint40(nowTs);
    }

    /// @dev Called for every bin the swap touches.
    function updateAccumulator(State memory s, Params memory p, uint24 activeId) internal pure {
        uint256 delta = activeId > s.idReference ? activeId - s.idReference : s.idReference - activeId;
        uint256 va = uint256(s.volatilityReference) + delta * BPS;
        if (va > p.maxVolatilityAccumulator) va = p.maxVolatilityAccumulator;
        s.volatilityAccumulator = uint24(va);
    }

    function totalFee(State memory s, Params memory p, uint16 binStep) internal pure returns (uint256 fee) {
        uint256 base = uint256(p.baseFactor) * binStep * 1e10;
        uint256 prod = uint256(s.volatilityAccumulator) * binStep;
        uint256 variable = (prod * prod * p.variableFeeControl + 99) / 100;
        fee = base + variable;
        if (fee > MAX_FEE) fee = MAX_FEE;
    }
}
