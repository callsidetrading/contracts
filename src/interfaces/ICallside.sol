// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Optional source of fee discounts, expressed in basis points.
interface IFeeDiscount {
    function feeDiscountBps(address account) external view returns (uint256);
}

interface IAgentRegistry {
    function reviewer() external view returns (address);

    /// @return account The account an agent trades from, or zero if the id is unknown.
    function accountOf(bytes32 agent) external view returns (address account);
    function verified(bytes32 agent) external view returns (bool);
    function isListed(bytes32 agent) external view returns (bool);
}

interface IFeeRouter {
    function creditAgent(bytes32 agent, address token, uint256 amount) external;
}
