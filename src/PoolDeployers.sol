// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TesselBinPool} from "./TesselBinPool.sol";
import {TesselRangePool} from "./TesselRangePool.sol";
import {VolatilityFee} from "./libraries/VolatilityFee.sol";

/// @dev Holds the bin pool creation code so the hub stays under the 24 KB contract size limit.
/// Only the hub set once at `setHub` may deploy.
abstract contract HubOnce {
    address public hub;
    address private immutable _deployer = msg.sender;

    error OnlyHub();
    error HubAlreadySet();

    function setHub(address hub_) external {
        if (msg.sender != _deployer || hub != address(0)) revert HubAlreadySet();
        hub = hub_;
    }

    modifier onlyHub() {
        if (msg.sender != hub) revert OnlyHub();
        _;
    }
}

contract BinPoolDeployer is HubOnce {
    function deploy(
        bytes32 salt,
        IERC20 x,
        IERC20 y,
        uint16 binStep,
        uint24 activeId,
        VolatilityFee.Params calldata p,
        uint16 protocolShare
    ) external onlyHub returns (address) {
        return address(new TesselBinPool{salt: salt}(msg.sender, x, y, binStep, activeId, p, protocolShare));
    }
}

contract RangePoolDeployer is HubOnce {
    struct Args {
        IERC20 token0;
        IERC20 token1;
        uint160 sqrtLow;
        uint160 sqrtHigh;
        uint160 sqrtStart;
        uint24 baseFee;
        uint24 startFee;
        uint32 decaySeconds;
        uint16 protocolShare;
    }

    function deploy(Args calldata a) external onlyHub returns (address) {
        return address(
            new TesselRangePool(
                msg.sender, a.token0, a.token1, a.sqrtLow, a.sqrtHigh, a.sqrtStart, a.baseFee, a.startFee, a.decaySeconds, a.protocolShare
            )
        );
    }
}
