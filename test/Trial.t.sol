// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AgentRegistry} from "../src/AgentRegistry.sol";
import {Limits, Order, PolicyModule, Proof} from "../src/PolicyModule.sol";
import {TrialRegistry} from "../src/TrialRegistry.sol";
import {Base} from "./Base.t.sol";
import {TestAgentRegistry} from "./TestAgentRegistry.sol";

abstract contract TrialFixture is Base {
    bytes32 constant TRIAL = keccak256("observation 1");
    bytes32 constant RULES = keccak256("daily rebalancing, benchmark SPY");
    uint96 constant BUDGET = 1000e18;
    uint40 constant LAST_BUY = uint40(WEEKDAY + 1 hours);
    uint40 constant EXPIRY = uint40(WEEKDAY + 2 hours);

    TrialRegistry trials;
    address follower;
    bytes32 strategy;
    uint256 leaderGrant;
    uint256 copyGrant;

    function setUp() public override {
        super.setUp();
        follower = factory.createWithWallet(makeAddr("participant"), 0);
        usdg.mint(follower, BUDGET / 1e12);
        trials = module.trials();
        vm.startPrank(safe);
        strategy = agents.register("model", keccak256("prompt"), owner, "ipfs://terms");
        agents.list(strategy);
        vm.stopPrank();
        vm.prank(admin);
        trials.register(TRIAL, strategy, RULES, uint40(WEEKDAY), LAST_BUY, EXPIRY, 10);
    }

    function _terms() internal pure returns (Limits memory) {
        return Limits(1000e18, 3000e18, 10_000, 200, ALL_OPEN, EXPIRY, false);
    }

    function _invite(address participant, uint96 budget, Limits memory limits) internal {
        bytes32 terms = keccak256(abi.encode(TRIAL, participant, agent, budget, limits, new address[](0)));
        vm.prank(admin);
        trials.admit(TRIAL, participant, terms);
    }

    function _join(address participant, uint96 budget, Limits memory limits) internal returns (uint256) {
        _invite(participant, budget, limits);
        vm.prank(participant);
        return module.joinTrial(TRIAL, agent, budget, limits, new address[](0));
    }

    function _start() internal {
        leaderGrant = _join(safe, BUDGET, _terms());
        copyGrant = _join(follower, BUDGET, _terms());
    }

    function _trade(uint256 id, bool buy, uint256 amount, bytes32 source) internal returns (Order memory o) {
        o = buy
            ? _order(id, address(usdg), address(nvda), amount)
            : _order(id, address(nvda), address(usdg), amount);
        if (id == copyGrant) {
            o.safe = follower;
            o.thesisHash = source;
        }
    }

    function _fill(Order memory o) internal returns (uint256) {
        vm.prank(agent);
        return module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
    }

    function _source(bool buy, uint256 amount) internal returns (bytes32) {
        Order memory o = _trade(leaderGrant, buy, amount, 0);
        _fill(o);
        return module.hashOrder(o);
    }

    function _cash(address account) internal view returns (uint256 usd) {
        (,, usd,) = trials.accounts(account);
    }

    function _price(uint256 price) internal {
        nvdaFeed.set(int256(price * 1e8), vm.getBlockTimestamp());
        _setPool(nvdaPool, address(nvda), price * 1e18, address(usdg), 1e18, 5_000_000e18);
    }
}

contract TrialTest is TrialFixture {
    function _newAgentRegistry() internal override returns (AgentRegistry) {
        return new AgentRegistry(admin, makeAddr("trial reviewer"));
    }

    function test_pilotOwnerCannotVerifyEvenAfterLiveTrading() public {
        _start();
        bytes32 buy = _source(true, 100e6);
        _fill(_trade(copyGrant, true, 50e6, buy));
        vm.startPrank(admin);
        vm.expectRevert(AgentRegistry.VerificationClosed.selector);
        agents.setVerified(strategy, true);
        agents.setVerified(strategy, false);
        vm.stopPrank();
        assertFalse(agents.verified(strategy));
        vm.prank(owner);
        vm.expectRevert(PolicyModule.AgentNotVerified.selector);
        module.follow(agent, strategy, _terms(), new address[](0), 0);
    }

    function test_screeningAndConsentAreBothRequired() public {
        Limits memory l = _terms();
        vm.expectRevert(TrialRegistry.NotOperator.selector);
        trials.admit(TRIAL, follower, "terms");
        vm.prank(admin);
        vm.expectRevert(TrialRegistry.InvalidTrial.selector);
        trials.register(TRIAL, strategy, "changed", uint40(WEEKDAY), LAST_BUY, EXPIRY, 10);
        vm.prank(follower);
        vm.expectRevert(TrialRegistry.NotAdmitted.selector);
        module.joinTrial(TRIAL, agent, BUDGET, l, new address[](0));
        _invite(follower, BUDGET, l);
        vm.prank(admin);
        vm.expectRevert(TrialRegistry.NotAdmitted.selector);
        module.joinTrial(TRIAL, agent, BUDGET, l, new address[](0));
        vm.startPrank(follower);
        vm.expectRevert(TrialRegistry.NotAdmitted.selector);
        module.joinTrial(TRIAL, agent, 500e18, l, new address[](0));
        vm.expectRevert(TrialRegistry.NotAdmitted.selector);
        module.joinTrial(TRIAL, owner, BUDGET, l, new address[](0));
        l.maxDayUsd++;
        vm.expectRevert(TrialRegistry.NotAdmitted.selector);
        module.joinTrial(TRIAL, agent, BUDGET, l, new address[](0));
        vm.stopPrank();
        assertEq(module.trialGrant(follower), 0);
        vm.prank(admin);
        trials.admit(TRIAL, follower, bytes32(0));
        vm.prank(follower);
        vm.expectRevert(TrialRegistry.NotAdmitted.selector);
        module.joinTrial(TRIAL, agent, BUDGET, _terms(), new address[](0));
    }

    function test_onlyModuleMayEnrollOrRecord() public {
        vm.expectRevert(TrialRegistry.NotModule.selector);
        trials.enroll(TRIAL, follower, agent, BUDGET, _terms(), new address[](0), 1);
        Order memory order;
        PolicyModule.Fill memory fill;
        vm.expectRevert(TrialRegistry.NotModule.selector);
        trials.record(order, 0, fill, 0, 0, false);
    }

    function test_usesDedicatedAccountAndLocksEveryDelegatedRoute() public {
        _grantTo(follower, agent, _limits());
        _invite(follower, BUDGET, _terms());
        vm.prank(follower);
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.joinTrial(TRIAL, agent, BUDGET, _terms(), new address[](0));

        uint256 id = _join(safe, BUDGET, _terms());
        vm.startPrank(safe);
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.grant(agent, strategy, _terms(), new address[](0));
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.grant(owner, "other agent", _terms(), new address[](0));
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.joinTrial(TRIAL, agent, BUDGET, _terms(), new address[](0));
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.setLimits(id, _terms(), true, new address[](0), new address[](0));
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.setFollowCap(id, 1 ether);
        vm.expectRevert(PolicyModule.AgentNotVerified.selector);
        module.follow(agent, strategy, _terms(), new address[](0), 0);
        vm.stopPrank();
    }

    function test_initialCapitalMustBeFundedAndExactlyRepresentable() public {
        _invite(follower, BUDGET + 1e18, _terms());
        vm.prank(follower);
        vm.expectRevert(TrialRegistry.BudgetExceeded.selector);
        module.joinTrial(TRIAL, agent, BUDGET + 1e18, _terms(), new address[](0));
        _invite(follower, BUDGET - 1, _terms());
        vm.prank(follower);
        vm.expectRevert(TrialRegistry.InvalidTrial.selector);
        module.joinTrial(TRIAL, agent, BUDGET - 1, _terms(), new address[](0));
    }

    function test_cashGiftsAndLossesDoNotRefillTheBudget() public {
        uint256 id = _join(safe, 100e18, _terms());
        uint256 got = _buy(id, 100);
        assertEq(_cash(safe), 0);
        usdg.mint(safe, 200e6);
        vm.expectRevert(TrialRegistry.BudgetExceeded.selector);
        _buy(id, 50);
        _price(105);
        uint256 proceeds = _sell(id, got);
        assertLt(proceeds, 80e6);
        assertEq(_cash(safe), proceeds);
        vm.expectRevert(TrialRegistry.BudgetExceeded.selector);
        _buy(id, 80);
        assertEq(_cash(safe), proceeds);
        _buy(id, 50);
        assertEq(_cash(safe), proceeds - 50e6);
    }

    function test_preexistingSharesCannotBeSoldByTheAgent() public {
        nvda.mint(safe, 1e18);
        uint256 id = _join(safe, BUDGET, _terms());
        vm.expectRevert(TrialRegistry.PositionExceeded.selector);
        _sell(id, 1e18);
        uint256 got = _buy(id, 100);
        vm.expectRevert(TrialRegistry.PositionExceeded.selector);
        _sell(id, got + 1);
        _sell(id, got);
        assertEq(nvda.balanceOf(safe), 1e18);
    }

    function test_omittingTrialHoldingsCannotBypassTheAccountCap() public {
        uint256 id = _join(safe, 10_000e18, _terms());
        _buy(id, 500);
        _change(abi.encodeCall(registry.setAccountCap, (9700e18)));
        Order memory o = _order(id, address(usdg), address(spy), 100e6);
        vm.expectPartialRevert(PolicyModule.OverAccountCap.selector);
        vm.prank(agent);
        module.swap(o, _noProof(), _route(spyPool, o.tokenIn, o.tokenOut));
        assertEq(_cash(safe), 9500e6);
        assertEq(trials.positions(safe, address(spy)), 0);
    }

    function test_unrelatedHoldingsCannotRaiseTrialConcentrationLimit() public {
        uint256 id = _join(safe, 100e18, _limitsForTrial(2500));
        vm.expectRevert(TrialRegistry.PositionExceeded.selector);
        _buy(id, 26);
        assertGt(_buy(id, 24), 0);
    }

    function _limitsForTrial(uint16 bps) private pure returns (Limits memory l) {
        l = _terms();
        l.maxTokenBps = bps;
    }

    function test_cannotPayFromEther() public {
        uint256 id = _join(safe, BUDGET, _terms());
        vm.deal(safe, 0.1 ether);
        Order memory o = _order(id, address(weth), address(nvda), 0.01 ether);
        vm.prank(agent);
        vm.expectRevert(TrialRegistry.InvalidTrial.selector);
        module.swap(o, _noProof(), _route(nvdaWethPool, o.tokenIn, o.tokenOut));
        assertEq(safe.balance, 0.1 ether);
    }

    function test_copyNeedsTheSameDecisionAndCannotSpendMoreOrBuyTwice() public {
        _start();
        bytes32 source = _source(true, 100e6);
        vm.expectRevert(TrialRegistry.InvalidSource.selector);
        _fill(_trade(copyGrant, true, 100e6, "unknown"));
        vm.expectRevert(TrialRegistry.InvalidSource.selector);
        _fill(_trade(copyGrant, true, 101e6, source));
        uint256 got = _fill(_trade(copyGrant, true, 100e6, source));
        assertEq(trials.positions(follower, address(nvda)), got);
        vm.expectRevert(TrialRegistry.InvalidSource.selector);
        _fill(_trade(copyGrant, true, 10e6, source));
        vm.expectRevert(TrialRegistry.InvalidSource.selector);
        _fill(_trade(copyGrant, false, got, source));
    }

    function test_noHistoricalCopiesOrStaleBuys() public {
        leaderGrant = _join(safe, BUDGET, _terms());
        bytes32 historical = _source(true, 100e6);
        copyGrant = _join(follower, BUDGET, _terms());
        vm.expectRevert(TrialRegistry.InvalidSource.selector);
        _fill(_trade(copyGrant, true, 50e6, historical));
        bytes32 fresh = _source(true, 100e6);
        _warp(WEEKDAY + 301);
        _price(142);
        vm.expectRevert(TrialRegistry.InvalidSource.selector);
        _fill(_trade(copyGrant, true, 50e6, fresh));
    }

    function test_splitCopiesShareOneSellAllowanceAndNoPerformanceFee() public {
        _start();
        bytes32 buy = _source(true, 200e6);
        uint256 got = _fill(_trade(copyGrant, true, 100e6, buy));
        _price(170);
        uint256 held = nvda.balanceOf(safe);
        bytes32 sale = _source(false, held / 2);
        uint256 allowed = got * (held / 2) / held;
        _fill(_trade(copyGrant, false, allowed / 2, sale));
        vm.expectRevert(TrialRegistry.InvalidSource.selector);
        _fill(_trade(copyGrant, false, allowed - allowed / 2 + 1, sale));
        _fill(_trade(copyGrant, false, allowed - allowed / 2, sale));
        assertEq(nvda.balanceOf(follower), got - allowed);
        assertEq(feeRouter.agentBalance(strategy, address(usdg)), 0);
        assertEq(_cash(follower), usdg.balanceOf(follower));
    }

    function test_pauseAndBuyCutoffProtectQueuedOrdersButAllowAuthorizedSales() public {
        _start();
        bytes32 source = _source(true, 200e6);
        uint256 got = _fill(_trade(copyGrant, true, 150e6, source));
        vm.prank(admin);
        trials.setPaused(TRIAL, true);
        vm.expectRevert(TrialRegistry.TrialClosed.selector);
        _buy(leaderGrant, 100);
        bytes32 sell = _source(false, nvda.balanceOf(safe) / 2);
        _fill(_trade(copyGrant, false, got / 3, sell));
        vm.prank(admin);
        trials.setPaused(TRIAL, false);
        _warp(LAST_BUY - 5);
        _price(142);
        bytes32 late = _source(true, 100e6);
        Order memory queued = _trade(copyGrant, true, 50e6, late);
        _warp(LAST_BUY);
        vm.expectRevert(TrialRegistry.TrialClosed.selector);
        _fill(queued);
        _sell(leaderGrant, nvda.balanceOf(safe));
    }

    function test_revokeAndExpiryStopEvenSales() public {
        _start();
        bytes32 source = _source(true, 100e6);
        uint256 got = _fill(_trade(copyGrant, true, 100e6, source));
        bytes32 sale = _source(false, nvda.balanceOf(safe) / 2);
        vm.prank(follower);
        module.revoke(copyGrant);
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        _fill(_trade(copyGrant, false, got / 3, sale));
        _warp(EXPIRY);
        uint256 amount = nvda.balanceOf(safe);
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        _sell(leaderGrant, amount);
        assertEq(nvda.balanceOf(follower), got);
        assertEq(nvda.balanceOf(safe), amount);
    }

    function test_higherFeeCannotBeTakenEvenOnAnExistingGrant() public {
        uint256 id = _join(safe, BUDGET, _terms());
        _change(abi.encodeCall(registry.setFee, (11)));
        vm.expectRevert(TrialRegistry.FeeExceeded.selector);
        _buy(id, 100);
        assertEq(_cash(safe), BUDGET / 1e12);
    }

    function test_renewalNeedsNewConsentAndKeepsInventoryBudgetAndDailyUsage() public {
        Limits memory l = _terms();
        l.maxDayUsd = BUDGET;
        uint256 old = _join(safe, BUDGET, l);
        uint256 got = _buy(old, 250);
        vm.prank(safe);
        module.revoke(old);
        vm.prank(safe);
        vm.expectRevert(TrialRegistry.NotAdmitted.selector);
        module.joinTrial(TRIAL, agent, BUDGET, l, new address[](0));
        _invite(safe, 2000e18, l);
        vm.prank(safe);
        vm.expectRevert(TrialRegistry.InvalidTrial.selector);
        module.joinTrial(TRIAL, agent, 2000e18, l, new address[](0));
        uint256 renewed = _join(safe, BUDGET, l);
        assertEq(module.remainingToday(renewed), 750e18);
        assertEq(_cash(safe), 750e6);
        assertEq(trials.positions(safe, address(nvda)), got);
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        _buy(old, 10);
        assertGt(_sell(renewed, got), 0);
    }

    function test_followerCannotCrossTrialOrReplaceSourceInTransit() public {
        leaderGrant = _join(safe, BUDGET, _terms());
        bytes32 other = keccak256("different trial");
        Limits memory l = _terms();
        bytes32 terms = keccak256(abi.encode(other, follower, agent, BUDGET, l, new address[](0)));
        vm.startPrank(admin);
        trials.register(other, strategy, RULES, uint40(WEEKDAY), LAST_BUY, EXPIRY, 10);
        trials.admit(other, follower, terms);
        vm.stopPrank();
        vm.prank(follower);
        copyGrant = module.joinTrial(other, agent, BUDGET, l, new address[](0));

        bytes32 source = _source(true, 100e6);
        Order memory o = _trade(copyGrant, true, 100e6, source);
        Proof memory p;
        bytes memory route = _route(nvdaPool, o.tokenIn, o.tokenOut);
        p.executorSig = _sign(agentKey, _execution(module.hashOrder(o), route));
        vm.expectRevert(TrialRegistry.InvalidSource.selector);
        module.swap(o, p, route);
        o.thesisHash = "replacement";
        vm.expectRevert(PolicyModule.NotExecutor.selector);
        module.swap(o, p, route);
    }

    function test_renewalCarriesOnlyTheSameAgentAndRulesIntoTheNextWindow() public {
        _start();
        bytes32 buy = _source(true, 200e6);
        uint256 got = _fill(_trade(copyGrant, true, 100e6, buy));
        bytes32 next = keccak256("new observation");
        bytes32 changed = keccak256("different strategy");
        Limits memory l = _terms();
        l.expiry = EXPIRY + 1 days;
        vm.startPrank(admin);
        trials.register(changed, strategy, "different rules", EXPIRY, l.expiry - 1 hours, l.expiry, 10);
        trials.register(next, strategy, RULES, EXPIRY, l.expiry - 1 hours, l.expiry, 10);
        trials.admit(
            changed, follower, keccak256(abi.encode(changed, follower, agent, BUDGET, l, new address[](0)))
        );
        trials.admit(
            next, follower, keccak256(abi.encode(next, follower, agent, BUDGET, l, new address[](0)))
        );
        trials.admit(next, safe, keccak256(abi.encode(next, safe, agent, BUDGET, l, new address[](0))));
        vm.stopPrank();
        _warp(EXPIRY);
        _price(142);
        vm.startPrank(follower);
        vm.expectRevert(TrialRegistry.InvalidTrial.selector);
        module.joinTrial(changed, agent, BUDGET, l, new address[](0));
        copyGrant = module.joinTrial(next, agent, BUDGET, l, new address[](0));
        vm.stopPrank();
        assertEq(_cash(follower), 900e6);
        vm.prank(safe);
        leaderGrant = module.joinTrial(next, agent, BUDGET, l, new address[](0));
        bytes32 sale = _source(false, nvda.balanceOf(safe));
        assertGt(_fill(_trade(copyGrant, false, got, sale)), 0);
        assertEq(trials.positions(follower, address(nvda)), 0);
    }

    function testFuzz_topupsAndRealizedLossesNeverIncreaseTradingAuthority(
        uint256 gift,
        uint256 price,
        uint256 spent
    ) public {
        gift = bound(gift, 1, 1000e6);
        price = bound(price, 55, 135);
        spent = bound(spent, 10, 500);
        uint256 id = _join(safe, BUDGET, _terms());
        uint256 shares = _buy(id, spent);
        usdg.mint(safe, gift);
        _price(price);
        uint256 received = _sell(id, shares);
        uint256 remaining = BUDGET / 1e12 - spent * 1e6 + received;
        assertLt(remaining, BUDGET / 1e12);
        assertEq(_cash(safe), remaining);
        vm.expectRevert(TrialRegistry.BudgetExceeded.selector);
        _fill(_trade(id, true, remaining + 1, 0));
    }

    function test_ownerCanExitIndependentlyAndStopsTheAgent() public {
        uint256 id = _join(safe, BUDGET, _terms());
        uint256 got = _buy(id, 100);
        Order memory o = _order(0, address(nvda), address(usdg), got);
        bytes memory route = _route(nvdaPool, o.tokenIn, o.tokenOut);
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        module.ownerSwap(o, p, route);
        assertTrue(module.getGrant(id).revoked);
        assertEq(nvda.balanceOf(safe), 0);
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        _buy(id, 10);
    }
}

contract GraduationTest is TrialFixture {
    function _newAgentRegistry() internal override returns (AgentRegistry) {
        return new TestAgentRegistry(admin);
    }

    function test_provisionalListingDoesNotEnableOrdinaryCopies() public {
        vm.prank(follower);
        vm.expectRevert(PolicyModule.AgentNotVerified.selector);
        module.follow(agent, strategy, _terms(), new address[](0), 0);
        vm.prank(admin);
        agents.setVerified(strategy, true);
        vm.prank(follower);
        uint256 id = module.follow(agent, strategy, _terms(), new address[](0), 0);
        copyGrant = id;
        uint256 got = _fill(_trade(id, true, 100e6, 0));
        vm.prank(admin);
        agents.setVerified(strategy, false);
        Order memory buy = _trade(id, true, 100e6, 0);
        vm.expectRevert(PolicyModule.AgentNotVerified.selector);
        _fill(buy);
        assertGt(_fill(_trade(id, false, got, 0)), 0);
    }

    function test_delistingRemovesVerification() public {
        vm.prank(admin);
        agents.setVerified(strategy, true);
        vm.prank(safe);
        agents.delist(strategy);
        assertFalse(agents.verified(strategy));
    }

    function test_onlyVerifiedCreatorMayGraduateOnceBySigningANewGrant() public {
        _start();
        bytes32 source = _source(true, 100e6);
        uint256 shares = nvda.balanceOf(safe);
        vm.prank(admin);
        agents.setVerified(strategy, true);
        vm.prank(safe);
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.grant(agent, strategy, _terms(), new address[](0));

        vm.startPrank(follower);
        module.revoke(copyGrant);
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.grant(agent, "other", _terms(), new address[](0));
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.follow(agent, strategy, _terms(), new address[](0), 0);
        vm.stopPrank();

        vm.prank(safe);
        module.revoke(leaderGrant);
        vm.prank(admin);
        agents.setVerified(strategy, false);
        vm.prank(safe);
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.grant(agent, strategy, _terms(), new address[](0));
        vm.prank(admin);
        agents.setVerified(strategy, true);

        vm.startPrank(safe);
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.grant(agent, "other", _terms(), new address[](0));
        assertEq(module.trialGrant(safe), leaderGrant);
        uint256 ordinary = module.grant(agent, strategy, _terms(), new address[](0));
        vm.stopPrank();
        assertEq(module.trialGrant(safe), 0);
        assertGt(_buy(ordinary, 100), 0);
        assertEq(trials.positions(safe, address(nvda)), shares);
        assertEq(_cash(safe), 900e6);
        (bytes32 oldTrial,,,,,,) = trials.sources(source);
        assertEq(oldTrial, TRIAL);
        assertTrue(module.getGrant(leaderGrant).revoked);
        vm.prank(safe);
        module.revoke(ordinary);
        _invite(safe, BUDGET, _terms());
        vm.prank(safe);
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.joinTrial(TRIAL, agent, BUDGET, _terms(), new address[](0));
    }

    function test_graduationCannotReviveAnExpiredTrial() public {
        uint256 id = _join(safe, BUDGET, _terms());
        vm.prank(admin);
        agents.setVerified(strategy, true);
        _warp(EXPIRY);
        Limits memory l = _limits();
        vm.startPrank(safe);
        module.grant(agent, strategy, l, new address[](0));
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.setLimits(id, l, true, new address[](0), new address[](0));
        vm.expectRevert(PolicyModule.DedicatedAccount.selector);
        module.setFollowCap(id, 1 ether);
        vm.stopPrank();
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        _buy(id, 10);
    }
}
