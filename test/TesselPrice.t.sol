// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {TesselBinPool} from "../src/TesselBinPool.sol";
import {BinMath} from "../src/libraries/BinMath.sol";
import {MockERC20} from "./utils/Mocks.sol";

/// @notice Checks scripts/tessel-price.mjs against the contract math: the ids it prints give back the input price,
/// its JS port of BinMath.getPrice matches the contract to the last wei, and the hub puts WETH as X for TESSEL/WETH.
contract TesselPriceTest is Base {
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address internal constant TESSEL = 0x9eE0ccb81756fa7EF4719a14B450A65b88e3Bb3E;

    /// @dev 3.8e7 TESSEL per WETH as 128.128 (numberToQ128(3.8e7) in the script).
    uint256 internal constant INPUT = 38_000_000 << 128;

    /// @dev `node scripts/tessel-price.mjs --price 3.8e7 --step 25` prints 8395598; step 100 prints 8390362.
    uint24 internal constant ID_STEP_25 = 8_395_598;
    uint24 internal constant ID_STEP_100 = 8_390_362;

    function _gapPpm(uint256 p) internal pure returns (uint256) {
        uint256 d = p > INPUT ? p - INPUT : INPUT - p;
        return (d * 1e6) / INPUT; // parts per million
    }

    function test_scriptIdStep25WithinOneBin() public pure {
        uint256 p = BinMath.getPrice(ID_STEP_25, 25);
        assertLe(_gapPpm(p), 2_500, "more than 0.25% from input");
        // Nearest bin: both neighbours are farther from the input.
        assertGt(_gapPpm(BinMath.getPrice(ID_STEP_25 - 1, 25)), _gapPpm(p));
        assertGt(_gapPpm(BinMath.getPrice(ID_STEP_25 + 1, 25)), _gapPpm(p));
    }

    function test_scriptIdStep100WithinOneBin() public pure {
        uint256 p = BinMath.getPrice(ID_STEP_100, 100);
        assertLe(_gapPpm(p), 10_000, "more than 1% from input");
        assertGt(_gapPpm(BinMath.getPrice(ID_STEP_100 - 1, 100)), _gapPpm(p));
        assertGt(_gapPpm(BinMath.getPrice(ID_STEP_100 + 1, 100)), _gapPpm(p));
    }

    /// @dev Values printed by the script's binPriceQ128; a mismatch means the JS port drifted from BinMath.
    function test_jsPortMatchesContract() public pure {
        assertEq(BinMath.getPrice(8_395_598, 25), 12931969677111410234391568763173161977606949960);
        assertEq(BinMath.getPrice(8_390_362, 100), 12927932019829443904072504266280007054399116325);
        assertEq(BinMath.getPrice(8_395_806, 25), 21737819906428950754016059176367568091706793068);
    }

    function test_hubSortsWethAsX() public {
        deployCodeTo("Mocks.sol:MockERC20", abi.encode("Wrapped Ether", "WETH", uint8(18)), WETH);
        deployCodeTo("Mocks.sol:MockERC20", abi.encode("Tessel", "TESSEL", uint8(18)), TESSEL);
        // Argument order does not matter: the hub sorts by address.
        TesselBinPool pool = TesselBinPool(hub.createBinPool(TESSEL, WETH, STEP, ID_STEP_25));
        assertEq(address(pool.tokenX()), WETH);
        assertEq(address(pool.tokenY()), TESSEL);
        assertEq(pool.activeId(), ID_STEP_25);
        assertEq(pool.getPrice(ID_STEP_25), BinMath.getPrice(ID_STEP_25, STEP));
        assertEq(MockERC20(WETH).decimals(), MockERC20(TESSEL).decimals());
    }
}
