// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Single-range concentrated liquidity math on sqrt prices in Q64.96 (token1 per token0).
library RangeMath {
    uint256 internal constant Q96 = 1 << 96;

    /// @dev token0 needed for liquidity L between sqrtA < sqrtB.
    function amount0(uint256 L, uint256 sqrtA, uint256 sqrtB, bool roundUp) internal pure returns (uint256) {
        if (sqrtA >= sqrtB) return 0;
        Math.Rounding r = roundUp ? Math.Rounding.Ceil : Math.Rounding.Floor;
        uint256 n = Math.mulDiv(L << 96, sqrtB - sqrtA, sqrtB, r);
        return Math.mulDiv(n, 1, sqrtA, r);
    }

    /// @dev token1 needed for liquidity L between sqrtA < sqrtB.
    function amount1(uint256 L, uint256 sqrtA, uint256 sqrtB, bool roundUp) internal pure returns (uint256) {
        if (sqrtA >= sqrtB) return 0;
        return Math.mulDiv(L, sqrtB - sqrtA, Q96, roundUp ? Math.Rounding.Ceil : Math.Rounding.Floor);
    }

    /// @dev Price after adding `amountIn` of token0 (price goes down). Rounded up (favours the pool).
    function nextSqrtFrom0(uint256 sqrtP, uint256 L, uint256 amountIn) internal pure returns (uint256) {
        uint256 num = L << 96;
        return Math.mulDiv(num, sqrtP, num + amountIn * sqrtP, Math.Rounding.Ceil);
    }

    /// @dev Price after adding `amountIn` of token1 (price goes up). Rounded down (favours the pool).
    function nextSqrtFrom1(uint256 sqrtP, uint256 L, uint256 amountIn) internal pure returns (uint256) {
        return sqrtP + Math.mulDiv(amountIn, Q96, L);
    }
}
