// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AgentRegistry} from "../src/AgentRegistry.sol";

/// @dev Synthetic verified agents for isolated follow and graduation tests.
contract TestAgentRegistry is AgentRegistry {
    constructor(address owner_) AgentRegistry(owner_, address(0xBEEF)) {}

    function _canVerify(bytes32) internal pure override returns (bool) {
        return true;
    }
}
