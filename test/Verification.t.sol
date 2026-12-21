// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AgentRegistry} from "../src/AgentRegistry.sol";
import {Limits, PolicyModule} from "../src/PolicyModule.sol";
import {TrialRegistry} from "../src/TrialRegistry.sol";
import {ISafe, ISafeProxyFactory} from "../src/interfaces/IExternal.sol";
import {ISafeFull} from "./Passkey.t.sol";
import {TrialFixture} from "./Trial.t.sol";

interface IReviewerSafe is ISafeFull {
    function swapOwner(address previous, address oldOwner, address newOwner) external;
    function getThreshold() external view returns (uint256);
}

contract VerificationTest is TrialFixture {
    address reviewer;
    uint256 constant FIRST = uint256(keccak256("reviewer 1"));
    uint256 constant SECOND = uint256(keccak256("reviewer 2"));
    uint256 constant LOST = uint256(keccak256("reviewer 3"));
    uint256 constant REPLACEMENT = uint256(keccak256("reviewer 4"));
    bytes32 constant OBSERVATION = keccak256("assessment");
    bytes32 constant METHOD = keccak256("calibrated method");
    bytes32 constant REPORT = keccak256("signed report");
    uint40 constant START = uint40(WEEKDAY);
    uint40 constant THROUGH = START + 31 days;
    uint40 constant VALID_UNTIL = START + 140 days;

    function _newAgentRegistry() internal override returns (AgentRegistry) {
        address[] memory owners = new address[](3);
        (owners[0], owners[1], owners[2]) = (vm.addr(FIRST), vm.addr(SECOND), vm.addr(LOST));
        bytes memory init =
            abi.encodeCall(ISafe.setup, (owners, 2, address(0), "", address(0), address(0), 0, payable(0)));
        ISafeProxyFactory proxies = ISafeProxyFactory(_safeBuild("SafeProxyFactory"));
        reviewer = proxies.createProxyWithNonce(_safeBuild("SafeL2"), init, 0);
        return new AgentRegistry(admin, reviewer);
    }

    function _enter(address account) internal returns (uint256) {
        Limits memory l = _terms();
        bytes32 terms = keccak256(abi.encode(OBSERVATION, account, agent, BUDGET, l, new address[](0)));
        vm.prank(admin);
        trials.admit(OBSERVATION, account, terms);
        vm.prank(account);
        return module.joinTrial(OBSERVATION, agent, BUDGET, l, new address[](0));
    }

    function _observe(uint32 count) internal {
        vm.startPrank(admin);
        agents.bindTrials(address(trials));
        trials.register(OBSERVATION, strategy, RULES, START, START + 110 days, START + 120 days, 10);
        vm.stopPrank();
        leaderGrant = _enter(safe);
        uint256[] memory grants = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            address account = factory.createWithWallet(vm.addr(100 + i), 0);
            usdg.mint(account, 1000e6);
            grants[i] = _enter(account);
        }
        bytes32 source = _source(true, 100e6);
        for (uint256 i; i < count; ++i) {
            copyGrant = grants[i];
            follower = module.getGrant(copyGrant).safe;
            _fill(_trade(copyGrant, true, 50e6, source));
        }
        bytes32 again = _source(true, 100e6);
        _fill(_trade(copyGrant, true, 50e6, again));
        assertEq(trials.filledFollowers(OBSERVATION), count);
        assertEq(trials.cohortReachedAt(OBSERVATION, count), START);
    }

    function _attest(uint40 through, uint32 count, uint32 periods, uint8 category) internal {
        agents.attest(
            strategy,
            OBSERVATION,
            METHOD,
            REPORT,
            START,
            through,
            VALID_UNTIL,
            count,
            periods,
            category,
            true,
            true
        );
    }

    function _approve() internal returns (bytes32 digest) {
        vm.prank(reviewer);
        _attest(THROUGH, 5, 20, 0);
        digest = agents.attestationDigest(strategy);
        assertNotEq(digest, bytes32(0));
        assertFalse(agents.verified(strategy));
        vm.prank(admin);
        agents.approveAttestation(strategy, digest);
        assertTrue(agents.verified(strategy));
    }

    function _reviewSignatures(address to, bytes memory data, uint256 a, uint256 b)
        private
        view
        returns (bytes memory)
    {
        ISafeFull panel = ISafeFull(reviewer);
        bytes32 hash =
            panel.getTransactionHash(to, 0, data, 0, 0, 0, 0, address(0), address(0), panel.nonce());
        if (vm.addr(a) > vm.addr(b)) (a, b) = (b, a);
        return bytes.concat(_sign(a, hash), _sign(b, hash));
    }

    function _executeReview(address to, bytes memory data, bytes memory signatures) private returns (bool) {
        return
            ISafeFull(reviewer).execTransaction(to, 0, data, 0, 0, 0, 0, address(0), payable(0), signatures);
    }

    function test_reviewerSafeReplacesLostSignerWithoutInterruptingApproval() public {
        _observe(5);
        _warp(THROUGH);
        address target = address(agents);
        bytes memory attest = abi.encodeCall(
            agents.attest,
            (strategy, OBSERVATION, METHOD, REPORT, START, THROUGH, VALID_UNTIL, 5, 20, 0, true, true)
        );
        assertTrue(_executeReview(target, attest, _reviewSignatures(target, attest, FIRST, LOST)));
        bytes32 digest = agents.attestationDigest(strategy);
        vm.prank(admin);
        agents.approveAttestation(strategy, digest);
        assertTrue(agents.verified(strategy));

        IReviewerSafe panel = IReviewerSafe(reviewer);
        bytes memory swap =
            abi.encodeCall(panel.swapOwner, (vm.addr(SECOND), vm.addr(LOST), vm.addr(REPLACEMENT)));
        assertTrue(_executeReview(reviewer, swap, _reviewSignatures(reviewer, swap, FIRST, SECOND)));
        assertEq(panel.getThreshold(), 2);
        assertEq(panel.getOwners()[2], vm.addr(REPLACEMENT));
        assertEq(agents.reviewer(), reviewer);
        assertEq(agents.attestationDigest(strategy), digest);
        assertTrue(agents.verified(strategy));

        bytes memory withdraw = abi.encodeCall(agents.withdrawAttestation, (strategy));
        bytes memory stale = _reviewSignatures(target, withdraw, FIRST, LOST);
        vm.expectRevert("GS026");
        _executeReview(target, withdraw, stale);
        assertTrue(agents.verified(strategy));
        assertTrue(_executeReview(target, withdraw, _reviewSignatures(target, withdraw, FIRST, REPLACEMENT)));
        assertFalse(agents.verified(strategy));
        assertEq(agents.attestationDigest(strategy), bytes32(0));
    }

    function test_constructorRejectsOwnerAsReviewer() public {
        vm.expectRevert(AgentRegistry.BadValue.selector);
        new AgentRegistry(admin, admin);
    }

    function test_reviewerMustStaySeparateFromOwnerAndAgent() public {
        vm.prank(admin);
        vm.expectRevert(AgentRegistry.BadValue.selector);
        agents.transferOwnership(reviewer);
        _observe(5);
        _warp(THROUGH);
        vm.startPrank(admin);
        vm.expectRevert(AgentRegistry.NotReviewer.selector);
        _attest(THROUGH, 5, 20, 0);
        vm.expectRevert(AgentRegistry.VerificationClosed.selector);
        agents.setVerified(strategy, true);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.approveAttestation(strategy, 0);
        vm.stopPrank();
        vm.prank(safe);
        agents.setPayout(strategy, reviewer);
        vm.prank(reviewer);
        vm.expectRevert(AgentRegistry.NotReviewer.selector);
        _attest(THROUGH, 5, 20, 0);
    }

    function test_bindExactlyTheModuleRegistryOnce() public {
        TrialRegistry wrong = new TrialRegistry(agents, guard, usdg);
        vm.startPrank(admin);
        vm.expectRevert();
        agents.bindTrials(address(wrong));
        agents.bindTrials(address(trials));
        assertEq(address(agents.trials()), address(trials));
        vm.expectRevert(AgentRegistry.WrongState.selector);
        agents.bindTrials(address(trials));
        vm.stopPrank();
    }

    function test_repeatedFillsDoNotCountAsIndependentFollowers() public {
        _observe(4);
        _warp(THROUGH);
        vm.startPrank(reviewer);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(THROUGH, 4, 20, 0);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(THROUGH, 5, 20, 0);
        vm.stopPrank();
    }

    function test_requiresActualWindowAndCompleteScreenedEvidence() public {
        _observe(5);
        vm.startPrank(reviewer);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(THROUGH, 5, 20, 0);
        _warp(THROUGH);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(START + 30 days - 1, 5, 20, 0);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(THROUGH, 6, 20, 0);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.attest(
            strategy, OBSERVATION, METHOD, REPORT, START - 1, THROUGH, VALID_UNTIL, 5, 20, 0, true, true
        );
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.attest(strategy, TRIAL, METHOD, REPORT, START, THROUGH, VALID_UNTIL, 5, 20, 0, true, true);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.attest(strategy, OBSERVATION, 0, REPORT, START, THROUGH, VALID_UNTIL, 5, 20, 0, true, true);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.attest(strategy, OBSERVATION, METHOD, 0, START, THROUGH, VALID_UNTIL, 5, 20, 0, true, true);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.attest(
            strategy, OBSERVATION, METHOD, REPORT, START, THROUGH, VALID_UNTIL, 5, 20, 0, false, true
        );
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.attest(
            strategy, OBSERVATION, METHOD, REPORT, START, THROUGH, VALID_UNTIL, 5, 20, 0, true, false
        );
        vm.stopPrank();
    }

    function test_periodClaimsCannotExceedTheCalendar() public {
        _observe(5);
        _warp(START + 100 days);
        vm.startPrank(reviewer);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(THROUGH, 5, 19, 0);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(THROUGH, 5, 30, 0);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(THROUGH, 5, 20, 3);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(START + 55 days, 5, 8, 1);
        _attest(START + 56 days, 5, 8, 1);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(START + 89 days, 5, 3, 2);
        _attest(START + 90 days, 5, 3, 2);
        vm.stopPrank();
    }

    function test_attestationCanOnlyAuthorizeTheRegisteredAgentAndObservationWindow() public {
        _observe(5);
        vm.startPrank(safe);
        bytes32 newer = agents.register("model", keccak256("next version"), owner, "ipfs://terms");
        agents.list(newer);
        vm.stopPrank();
        _warp(START + 121 days);
        vm.startPrank(reviewer);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.attest(newer, OBSERVATION, METHOD, REPORT, START, THROUGH, VALID_UNTIL, 5, 20, 0, true, true);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        _attest(START + 121 days, 5, 20, 0);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.attest(strategy, OBSERVATION, METHOD, REPORT, START, THROUGH, THROUGH, 5, 20, 0, true, true);
        vm.stopPrank();
        _approve();
        assertFalse(agents.verified(newer));
    }

    function test_approvalRequiresOwnerWhoIsIndependentOfTheAgent() public {
        _observe(5);
        _warp(THROUGH);
        vm.prank(safe);
        agents.setPayout(strategy, admin);
        vm.prank(reviewer);
        _attest(THROUGH, 5, 20, 0);
        bytes32 digest = agents.attestationDigest(strategy);
        vm.prank(reviewer);
        vm.expectRevert();
        agents.approveAttestation(strategy, digest);
        vm.prank(admin);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.approveAttestation(strategy, digest);
        assertFalse(agents.verified(strategy));
    }

    function test_replacementRequiresApprovalOfTheExactNewDigest() public {
        _observe(5);
        _warp(THROUGH);
        bytes32 old = _approve();
        vm.prank(reviewer);
        _attest(THROUGH, 5, 20, 0);
        bytes32 next = agents.attestationDigest(strategy);
        assertNotEq(old, next);
        assertFalse(agents.verified(strategy));
        vm.startPrank(admin);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.approveAttestation(strategy, old);
        agents.approveAttestation(strategy, next);
        vm.stopPrank();
        assertTrue(agents.verified(strategy));
        _warp(VALID_UNTIL);
        assertFalse(agents.verified(strategy));
        vm.prank(admin);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.approveAttestation(strategy, next);
        Limits memory l = _limits();
        vm.prank(owner);
        vm.expectRevert(PolicyModule.AgentNotVerified.selector);
        module.follow(agent, strategy, l, new address[](0), 0);
    }

    function test_withdrawalAndDelistingClearApprovalAndEvidencePointer() public {
        _observe(5);
        _warp(THROUGH);
        bytes32 old = _approve();
        vm.prank(reviewer);
        agents.withdrawAttestation(strategy);
        assertFalse(agents.verified(strategy));
        vm.prank(admin);
        vm.expectRevert(AgentRegistry.InvalidAttestation.selector);
        agents.approveAttestation(strategy, old);
        _approve();
        vm.prank(admin);
        agents.setVerified(strategy, false);
        assertFalse(agents.verified(strategy));
        assertEq(agents.attestationDigest(strategy), bytes32(0));
        _approve();
        vm.prank(safe);
        agents.delist(strategy);
        assertFalse(agents.verified(strategy));
        assertEq(agents.attestationDigest(strategy), bytes32(0));
    }
}
