// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Price of a bin and the swap step inside one bin.
/// Prices are Y per X as 128.128 fixed point: P(id) = (1 + binStep/10_000)^(id - 2^23).
library BinMath {
    uint256 internal constant Q128 = 1 << 128;
    uint24 internal constant ID_OFFSET = 1 << 23;
    uint256 internal constant BPS = 10_000;
    /// @dev Fee precision: 1e18 = 100%.
    uint256 internal constant FEE_ONE = 1e18;
    /// @dev Prices are kept within [2^-100, 2^100] so every amount * price fits in 256 bits.
    uint256 internal constant MIN_PRICE = 1 << 28;
    uint256 internal constant MAX_PRICE = 1 << 228;

    error PriceOutOfRange();

    function getPrice(uint24 id, uint16 binStep) internal pure returns (uint256 price) {
        uint256 base = Q128 + (uint256(binStep) * Q128) / BPS;
        bool negative = id < ID_OFFSET;
        uint256 n = negative ? uint256(ID_OFFSET - id) : uint256(id - ID_OFFSET);
        if (n > 1 << 22) revert PriceOutOfRange();

        uint256 result = Q128;
        uint256 sq = base;
        while (n != 0) {
            if (n & 1 == 1) {
                result = Math.mulDiv(result, sq, Q128);
                if (result > MAX_PRICE) revert PriceOutOfRange();
            }
            n >>= 1;
            if (n != 0) {
                if (sq > MAX_PRICE) revert PriceOutOfRange();
                sq = Math.mulDiv(sq, sq, Q128);
            }
        }
        price = negative ? Math.mulDiv(Q128, Q128, result) : result;
        if (price < MIN_PRICE || price > MAX_PRICE) revert PriceOutOfRange();
    }

    /// @dev Value of (x, y) in Y units at `price`, rounded down.
    function valueInY(uint256 x, uint256 y, uint256 price) internal pure returns (uint256) {
        return Math.mulDiv(x, price, Q128) + y;
    }

    struct Step {
        uint256 amountInNet; // goes into the bin
        uint256 fee; // total fee charged on this step (LP part + protocol part)
        uint256 amountOut;
        bool drained; // the bin's out-side reserve is now empty
    }

    /// @notice One swap step inside a bin. All rounding favours the pool.
    /// @param xForY true: X in, Y out at `price`. false: Y in, X out.
    /// @param amountLeft gross input still to be swapped (fee included).
    /// @param reserveOut the bin's reserve of the output token.
    /// @param fee fee rate, 1e18 = 100%. Must be < FEE_ONE.
    function step(bool xForY, uint256 amountLeft, uint256 reserveOut, uint256 price, uint256 fee)
        internal
        pure
        returns (Step memory s)
    {
        if (reserveOut == 0 || amountLeft == 0) return s;
        uint256 maxInNet = xForY
            ? Math.mulDiv(reserveOut, Q128, price, Math.Rounding.Ceil)
            : Math.mulDiv(reserveOut, price, Q128, Math.Rounding.Ceil);
        uint256 maxFee = Math.mulDiv(maxInNet, fee, FEE_ONE - fee, Math.Rounding.Ceil);

        if (amountLeft >= maxInNet + maxFee) {
            s.amountInNet = maxInNet;
            s.fee = maxFee;
            s.amountOut = reserveOut;
            s.drained = true;
        } else {
            s.fee = Math.mulDiv(amountLeft, fee, FEE_ONE, Math.Rounding.Ceil);
            s.amountInNet = amountLeft - s.fee;
            s.amountOut = xForY ? Math.mulDiv(s.amountInNet, price, Q128) : Math.mulDiv(s.amountInNet, Q128, price);
            // amountInNet < maxInNet, so amountOut < reserveOut always holds; keep the guard anyway.
            if (s.amountOut >= reserveOut) {
                s.amountOut = reserveOut;
                s.drained = true;
            }
        }
    }
}
