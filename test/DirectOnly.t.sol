// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AgentRegistry} from "../src/AgentRegistry.sol";
import {Limits, PolicyModule} from "../src/PolicyModule.sol";
import {TrialRegistry} from "../src/TrialRegistry.sol";
import {Base} from "./Base.t.sol";
import {ISafeFull} from "./Passkey.t.sol";

contract DirectOnlyTest is Base {
    bytes32 constant TRIAL = keccak256("observation");
    bytes32 strategy;
    TrialRegistry trials;

    function setUp() public override {
        super.setUp();
        assertEq(agents.reviewer(), address(0));
        trials = module.trials();
        vm.prank(admin);
        agents.bindTrials(address(trials));
        vm.startPrank(safe);
        strategy = agents.register("model", keccak256("prompt"), owner, "ipfs://terms");
        agents.list(strategy);
        vm.stopPrank();
    }

    function test_noTrialCanBeRegisteredOrJoined() public {
        Limits memory l = _limits();
        vm.startPrank(admin);
        vm.expectRevert(TrialRegistry.InvalidTrial.selector);
        trials.register(TRIAL, strategy, "rules", uint40(WEEKDAY), l.expiry - 1 days, l.expiry, 10);
        vm.expectRevert(TrialRegistry.InvalidTrial.selector);
        trials.admit(TRIAL, safe, "terms");
        vm.stopPrank();

        vm.prank(safe);
        vm.expectRevert(TrialRegistry.InvalidTrial.selector);
        module.joinTrial(TRIAL, agent, 1000e18, l, new address[](0));
        assertEq(module.trialGrant(safe), 0);
        assertEq(module.grantCount(), 0);
    }

    function test_noAttestationVerificationOrFollow() public {
        vm.startPrank(admin);
        vm.expectRevert(AgentRegistry.NotReviewer.selector);
        agents.attest(strategy, TRIAL, "method", "report", 1, 2, 3, 5, 20, 0, true, true);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.approveAttestation(strategy, "digest");
        vm.expectRevert(AgentRegistry.VerificationClosed.selector);
        agents.setVerified(strategy, true);
        vm.stopPrank();
        assertFalse(agents.verified(strategy));

        address follower = factory.createWithWallet(makeAddr("participant"), 0);
        vm.prank(follower);
        vm.expectRevert(PolicyModule.AgentNotVerified.selector);
        module.follow(agent, strategy, _limits(), new address[](0), 0);
        assertEq(module.grantCount(), 0);
    }

    function test_ownerCanWithdrawWithoutAReviewer() public {
        ISafeFull wallet = ISafeFull(safe);
        bytes memory data = abi.encodeCall(usdg.transfer, (owner, 10_000e6));
        bytes32 digest = wallet.getTransactionHash(
            address(usdg), 0, data, 0, 0, 0, 0, address(0), address(0), wallet.nonce()
        );
        assertTrue(
            wallet.execTransaction(
                address(usdg), 0, data, 0, 0, 0, 0, address(0), payable(0), _sign(ownerKey, digest)
            )
        );
        assertEq(usdg.balanceOf(owner), 10_000e6);
        assertEq(usdg.balanceOf(safe), 0);
    }

    function test_directGrantCanBuySellAndRevoke() public {
        vm.prank(safe);
        uint256 id = module.grant(agent, strategy, _limits(), new address[](0));
        uint256 bought = _buy(id, 100);
        assertGt(bought, 0);
        assertGt(_sell(id, bought), 0);
        assertEq(nvda.balanceOf(safe), 0);

        vm.prank(safe);
        module.revoke(id);
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        _buy(id, 100);
    }
}
