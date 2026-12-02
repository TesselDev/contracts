// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {BinMath} from "../src/libraries/BinMath.sol";

interface IFeed {
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice What Deploy accepts on Robinhood Chain (4663): these addresses only, and only when the code behind them
/// answers as the real contract does. Test tokens and feeds can never pass, whatever they answer. The addresses were
/// read on chain (docs/DECISIONS.md); check them again on the day.
library MainnetGuard {
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant ETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    /// Heartbeat is 86,400 s.
    uint256 internal constant MAX_FEED_AGE = 90_000;

    error NoCode(string what, address at);
    error NotTheRealContract(string what, address given, address expected);
    error WrongMetadata(string what);
    error BadRound();

    function token(string memory symbol, address given, address expected, uint8 decimals) internal view {
        _pinned(symbol, given, expected);
        if (!_eq(IERC20Metadata(given).symbol(), symbol) || IERC20Metadata(given).decimals() != decimals) revert WrongMetadata(symbol);
    }

    /// @return answer price with 8 decimals, from a fresh round.
    function ethUsd(address given) internal view returns (uint256 answer) {
        _pinned("ETH / USD", given, ETH_USD);
        if (!_eq(IFeed(given).description(), "ETH / USD") || IFeed(given).decimals() != 8) revert WrongMetadata("ETH / USD");
        (, int256 a,, uint256 updatedAt,) = IFeed(given).latestRoundData();
        if (a <= 0 || updatedAt == 0 || updatedAt > block.timestamp || block.timestamp - updatedAt > MAX_FEED_AGE) revert BadRound();
        return uint256(a);
    }

    /// Nearest bin (in ratio) to a WETH price, for a WETH (X) / USDG (Y) pool. `price8` is USD with 8 decimals.
    function wethUsdgBin(uint256 price8, uint16 binStep) internal pure returns (uint24) {
        // Y units per X unit: price8 / 1e8 * 1e6 / 1e18, as 128.128
        uint256 target = Math.mulDiv(price8, BinMath.Q128, 1e20);
        uint24 lo = BinMath.ID_OFFSET - 20_000;
        uint24 hi = BinMath.ID_OFFSET;
        while (hi - lo > 1) {
            uint24 mid = (lo + hi) / 2;
            if (BinMath.getPrice(mid, binStep) <= target) lo = mid;
            else hi = mid;
        }
        // The nearer of the two in ratio: compare target / P(lo) with P(hi) / target.
        uint256 up = Math.mulDiv(target, 1e30, BinMath.getPrice(lo, binStep));
        uint256 down = Math.mulDiv(BinMath.getPrice(hi, binStep), 1e30, target);
        return up <= down ? lo : hi;
    }

    function _pinned(string memory what, address given, address expected) private view {
        if (given.code.length == 0) revert NoCode(what, given);
        if (given != expected) revert NotTheRealContract(what, given, expected);
    }

    function _eq(string memory a, string memory b) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
