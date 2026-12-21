// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Append-only record of agent fills. Only the module that made the fill can write, in the same transaction.
contract CallLog {
    address public immutable module;
    uint256 public count;

    /// @param follow True when this fill is a follower's copy. Leave those out of the agent's own record.
    event Call(
        uint256 indexed grantId,
        bytes32 indexed agent,
        bool indexed follow,
        address token,
        bool buy,
        uint256 notionalUsd,
        uint256 ref,
        uint256 fill,
        bytes32 thesisHash
    );

    error NotModule();

    constructor(address module_) {
        module = module_;
    }

    function record(
        uint256 grantId,
        bytes32 agent,
        bool follow,
        address token,
        bool buy,
        uint256 notionalUsd,
        uint256 ref,
        uint256 fill,
        bytes32 thesisHash
    ) external {
        if (msg.sender != module) revert NotModule();
        ++count;
        emit Call(grantId, agent, follow, token, buy, notionalUsd, ref, fill, thesisHash);
    }
}
