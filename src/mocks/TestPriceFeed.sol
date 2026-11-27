// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Chainlink-style feed whose answer the deployer sets. Local and testnet only: Deploy refuses it on 4663.
contract TestPriceFeed {
    address public immutable setter;
    uint8 public immutable decimals;
    int256 internal _answer;
    uint256 internal _updatedAt;
    uint80 internal _round;

    error OnlySetter();

    constructor(uint8 decimals_, int256 answer_) {
        setter = msg.sender;
        decimals = decimals_;
        _set(answer_);
    }

    function set(int256 answer_) external {
        if (msg.sender != setter) revert OnlySetter();
        _set(answer_);
    }

    function _set(int256 a) internal {
        _answer = a;
        _updatedAt = block.timestamp;
        _round++;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (_round, _answer, _updatedAt, _updatedAt, _round);
    }
}
