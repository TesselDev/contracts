// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TesselHub} from "../src/TesselHub.sol";
import {TesselRouter} from "../src/TesselRouter.sol";
import {TesselRangePool} from "../src/TesselRangePool.sol";
import {TesselBuyback} from "../src/TesselBuyback.sol";
import {LocalBurnableToken, LocalToken} from "../src/mocks/LocalTokens.sol";

/// @notice Test setup for buyback and burn: a stand-in TESSEL token (burnable), a TESSEL/USDG range pool around 0.01 USDG,
/// and `TesselBuyback` in front of the hub and router in deployments/<chainId>.json. anvil and 46630 only: mainnet waits for
/// the real TESSEL token and the owner's order. When the deployer owns the hub it also points the hub's fee recipient at
/// the buyback; otherwise the hub owner does that. Writes DEPLOY_OUT (default deployments/buyback-<chainId>.json).
/// Env (all optional): TREASURY, KEEPER (default the deployer), TREASURY_BPS (default 2000), MIN_INTERVAL (default 3600).
contract DeployBuyback is Script {
    function run() external {
        require(block.chainid == 31337 || block.chainid == 46630, "anvil or 46630 only (mainnet needs the real TESSEL)");
        string memory id = vm.toString(block.chainid);
        string memory d = vm.readFile(string.concat("./deployments/", id, ".json"));
        TesselHub hub = TesselHub(vm.parseJsonAddress(d, ".hub"));
        TesselRouter router = TesselRouter(vm.parseJsonAddress(d, ".router"));
        LocalToken usdg = LocalToken(vm.parseJsonAddress(d, ".USDG"));
        // 46630's WETH mock cannot wrap ETH, so ETH sent to the buyback there could not be used.
        address weth = block.chainid == 31337 ? vm.parseJsonAddress(d, ".WETH") : address(0);
        uint256 startBlock = block.number;

        if (block.chainid == 31337) {
            vm.startBroadcast(vm.envOr("PRIVATE_KEY", uint256(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80)));
        } else {
            vm.startBroadcast();
        }
        (, address me,) = vm.readCallers();
        address treasury = vm.envOr("TREASURY", me);
        address keeper = vm.envOr("KEEPER", me);

        LocalBurnableToken tessel = new LocalBurnableToken("Tessel (test)", "TESSEL", me, 10_000_000 ether);
        bool tesselFirst = address(tessel) < address(usdg);
        TesselRangePool pool = TesselRangePool(
            tesselFirst
                ? hub.createRangePool(address(tessel), address(usdg), _sqrtX96(5e3, 1e18), _sqrtX96(2e4, 1e18), _sqrtX96(1e4, 1e18), 1)
                : hub.createRangePool(address(tessel), address(usdg), _sqrtX96(1e18, 2e4), _sqrtX96(1e18, 5e3), _sqrtX96(1e18, 1e4), 1)
        );
        if (usdg.balanceOf(me) < 1_000e6) usdg.faucet();
        tessel.approve(address(pool), type(uint256).max);
        usdg.approve(address(pool), type(uint256).max);
        (uint256 a0, uint256 a1) = pool.amountsForLiquidity(1e15);
        uint256 usdgPer = tesselFirst ? a1 : a0;
        pool.mint((1e15 * 500e6) / usdgPer, type(uint256).max, type(uint256).max, me, block.timestamp + 1 hours);

        TesselBuyback bb = new TesselBuyback(
            me,
            hub,
            router,
            IERC20(address(tessel)),
            treasury,
            weth,
            true,
            uint16(vm.envOr("TREASURY_BPS", uint256(2_000))),
            uint32(vm.envOr("MIN_INTERVAL", uint256(3_600)))
        );
        bb.setKeeper(keeper, true);
        bb.setMaxIn(address(usdg), 100e6);
        if (weth != address(0)) bb.setMaxIn(weth, 0.05 ether);
        bool feesHere = hub.owner() == me;
        if (feesHere) hub.setFeeRecipient(address(bb));
        vm.stopBroadcast();

        string memory o = "buyback";
        vm.serializeUint(o, "chainId", block.chainid);
        vm.serializeUint(o, "startBlock", startBlock);
        vm.serializeAddress(o, "TESSEL", address(tessel));
        vm.serializeAddress(o, "rangeTesselUsdg", address(pool));
        string memory json = vm.serializeAddress(o, "buyback", address(bb));
        vm.writeJson(json, vm.envOr("DEPLOY_OUT", string.concat("./deployments/buyback-", id, ".json")));
        console2.log("TESSEL", address(tessel));
        console2.log("rangeTesselUsdg", address(pool));
        console2.log("buyback", address(bb));
        if (!feesHere) console2.log("Hub owner must call hub.setFeeRecipient(buyback)");
    }

    function _sqrtX96(uint256 amount1, uint256 amount0) internal pure returns (uint160) {
        return uint160(_sqrt((amount1 << 192) / amount0));
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }
}
