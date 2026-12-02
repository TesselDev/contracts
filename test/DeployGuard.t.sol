// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {MainnetGuard} from "../script/MainnetGuard.sol";
import {LocalToken} from "../src/mocks/LocalTokens.sol";
import {TestPriceFeed} from "../src/mocks/TestPriceFeed.sol";
import {BinMath} from "../src/libraries/BinMath.sol";

contract Meta {
    string public symbol;
    uint8 public decimals;

    constructor(string memory s, uint8 d) {
        symbol = s;
        decimals = d;
    }
}

contract RealFeedStub {
    int256 public answer;
    uint256 public age;

    function set(int256 a, uint256 age_) external {
        answer = a;
        age = age_;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function description() external pure returns (string memory) {
        return "ETH / USD";
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, 0, block.timestamp - age, 1);
    }
}

/// Chain 4663 inputs that must stop Deploy before it sends anything. `checkMainnet` runs before the first transaction.
contract DeployGuardTest is Test {
    Deploy d;
    LocalToken fakeUsdg;
    LocalToken fakeWeth;
    TestPriceFeed fakeFeed;
    address constant NONE = address(0xdead01);

    function setUp() public {
        vm.warp(10_000_000);
        vm.chainId(4663);
        d = new Deploy();
        fakeUsdg = new LocalToken("Local USDG", "USDG", 6, address(this), 1);
        fakeWeth = new LocalToken("Local Wrapped Ether", "WETH", 18, address(this), 1);
        fakeFeed = new TestPriceFeed(8, 1_670e8);
        deployCodeTo("DeployGuard.t.sol:Meta", abi.encode("USDG", uint8(6)), MainnetGuard.USDG);
        deployCodeTo("DeployGuard.t.sol:Meta", abi.encode("WETH", uint8(18)), MainnetGuard.WETH);
        deployCodeTo("DeployGuard.t.sol:RealFeedStub", "", MainnetGuard.ETH_USD);
        RealFeedStub(MainnetGuard.ETH_USD).set(1_670e8, 60);
    }

    function test_realAddressesPass() public view {
        assertEq(d.checkMainnet(MainnetGuard.USDG, MainnetGuard.WETH, MainnetGuard.ETH_USD), 1_670e8);
    }

    function test_refusesLocalTokens() public {
        vm.expectRevert(abi.encodeWithSelector(MainnetGuard.NotTheRealContract.selector, "USDG", address(fakeUsdg), MainnetGuard.USDG));
        d.checkMainnet(address(fakeUsdg), MainnetGuard.WETH, MainnetGuard.ETH_USD);
        vm.expectRevert(abi.encodeWithSelector(MainnetGuard.NotTheRealContract.selector, "WETH", address(fakeWeth), MainnetGuard.WETH));
        d.checkMainnet(MainnetGuard.USDG, address(fakeWeth), MainnetGuard.ETH_USD);
    }

    function test_refusesTestPriceFeed() public {
        vm.expectRevert(
            abi.encodeWithSelector(MainnetGuard.NotTheRealContract.selector, "ETH / USD", address(fakeFeed), MainnetGuard.ETH_USD)
        );
        d.checkMainnet(MainnetGuard.USDG, MainnetGuard.WETH, address(fakeFeed));
    }

    function test_refusesAddressWithoutCode() public {
        vm.expectRevert(abi.encodeWithSelector(MainnetGuard.NoCode.selector, "USDG", NONE));
        d.checkMainnet(NONE, MainnetGuard.WETH, MainnetGuard.ETH_USD);
        vm.expectRevert(abi.encodeWithSelector(MainnetGuard.NoCode.selector, "WETH", address(0)));
        d.checkMainnet(MainnetGuard.USDG, address(0), MainnetGuard.ETH_USD);
        vm.expectRevert(abi.encodeWithSelector(MainnetGuard.NoCode.selector, "ETH / USD", NONE));
        d.checkMainnet(MainnetGuard.USDG, MainnetGuard.WETH, NONE);
    }

    function test_refusesSwappedTokensAndWrongMetadata() public {
        vm.expectRevert(
            abi.encodeWithSelector(MainnetGuard.NotTheRealContract.selector, "USDG", MainnetGuard.WETH, MainnetGuard.USDG)
        );
        d.checkMainnet(MainnetGuard.WETH, MainnetGuard.USDG, MainnetGuard.ETH_USD);
        deployCodeTo("DeployGuard.t.sol:Meta", abi.encode("USDG", uint8(18)), MainnetGuard.USDG);
        vm.expectRevert(abi.encodeWithSelector(MainnetGuard.WrongMetadata.selector, "USDG"));
        d.checkMainnet(MainnetGuard.USDG, MainnetGuard.WETH, MainnetGuard.ETH_USD);
    }

    function test_refusesStaleOrEmptyRound() public {
        RealFeedStub(MainnetGuard.ETH_USD).set(0, 60);
        vm.expectRevert(MainnetGuard.BadRound.selector);
        d.checkMainnet(MainnetGuard.USDG, MainnetGuard.WETH, MainnetGuard.ETH_USD);
        RealFeedStub(MainnetGuard.ETH_USD).set(1_670e8, 90_001);
        vm.expectRevert(MainnetGuard.BadRound.selector);
        d.checkMainnet(MainnetGuard.USDG, MainnetGuard.WETH, MainnetGuard.ETH_USD);
    }

    /// ETH/USD 1,670.20 is bin 8,380,514: 2^23 + round(ln(1670.2e-12) / ln(1.0025)).
    function test_binFromPrice() public pure {
        assertEq(MainnetGuard.wethUsdgBin(1_670.2e8, 25), 8_380_514);
    }

    function testFuzz_binIsNearest(uint256 price8) public pure {
        price8 = bound(price8, 100e8, 100_000e8);
        uint256 p = Math.mulDiv(BinMath.getPrice(MainnetGuard.wethUsdgBin(price8, 25), 25), 1e20, BinMath.Q128);
        assertApproxEqRel(p, price8, 0.00126e18); // half a step plus rounding
    }
}
