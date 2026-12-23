// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AgentRegistry} from "../src/AgentRegistry.sol";
import {CallLog} from "../src/CallLog.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {Limits, Order, PolicyModule} from "../src/PolicyModule.sol";
import {Base} from "./Base.t.sol";
import {TestAgentRegistry} from "./TestAgentRegistry.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

contract FollowTest is Base {
    address builder;
    address payout = makeAddr("payout");
    bytes32 leader;

    function _newAgentRegistry() internal override returns (AgentRegistry) {
        return new TestAgentRegistry(admin);
    }

    function setUp() public override {
        super.setUp();
        builder = factory.createWithWallet(makeAddr("builder"), 0);
        vm.startPrank(builder);
        leader = agents.register("some-model", keccak256("prompt v1"), payout, "ipfs://agent");
        agents.list(leader);
        vm.stopPrank();
        vm.prank(admin);
        agents.setVerified(leader, true);
    }

    function _follow(uint96 cap) internal returns (uint256) {
        vm.prank(safe);
        return module.follow(agent, leader, _limits(), new address[](0), cap);
    }

    function _price(uint256 usd) internal {
        nvdaFeed.set(int256(usd * 1e8), vm.getBlockTimestamp());
        _setPool(nvdaPool, address(nvda), usd * 1e18, address(usdg), 1e18, 5_000_000e18);
    }

    function test_feeComesOutOfProfitOnly() public {
        uint256 id = _follow(100e18);
        uint256 got = _buy(id, 200);
        _price(160);
        uint256 feesBefore = usdg.balanceOf(address(feeRouter));
        uint256 proceeds = _sell(id, got);

        uint256 gross = (got * 160 / 1e12) * 9995 / 10_000;
        uint256 profit = gross * 999 / 1000 - 200e6;
        uint256 fee = profit / 10;
        uint256 followFee = usdg.balanceOf(address(feeRouter)) - feesBefore - gross / 1000;
        assertApproxEqRel(followFee, fee, 0.001e18);
        assertApproxEqRel(proceeds, 200e6 + profit - fee, 0.0001e18);

        uint256 credited = feeRouter.agentBalance(leader, address(usdg));
        assertApproxEqRel(credited, followFee * 7 / 10, 0.0001e18);
        feeRouter.claim(leader, address(usdg));
        assertEq(usdg.balanceOf(payout), credited);
        assertEq(feeRouter.owed(address(usdg)), 0);
    }

    function test_noFeeOnALoss() public {
        uint256 id = _follow(100e18);
        uint256 got = _buy(id, 200);
        _price(130);
        _sell(id, got);
        assertEq(feeRouter.agentBalance(leader, address(usdg)), 0);
    }

    function test_noFeeOnTokensTheGrantDidNotBuy() public {
        nvda.mint(safe, 10e18);
        uint256 id = _follow(100e18);
        _price(160);
        _sell(id, 1e18);
        assertEq(feeRouter.agentBalance(leader, address(usdg)), 0);

        _buy(id, 160);
        _price(200);
        _sell(id, 1.2e18);
        (uint128 left,) = module.lots(id, address(nvda));
        assertEq(left, 0);
        uint256 credited = feeRouter.agentBalance(leader, address(usdg));
        assertApproxEqRel(credited, 2.8e6, 0.02e18);
    }

    function test_monthlyCap() public {
        uint256 id = _follow(1e18);
        uint256 got = _buy(id, 200);
        _price(160);
        _sell(id, got / 2);
        _sell(id, got / 2);
        assertApproxEqAbs(feeRouter.agentBalance(leader, address(usdg)), 0.7e6, 2);
        (, uint96 paid,) = module.followFees(id);
        assertEq(paid, 1e18);
    }

    function test_monthlyCapStartsAgainInTheNextPeriod() public {
        uint256 next = 693 * 30 days; // 2026-12-03 00:00 UTC, 19:00 in New York
        _warp(next - 20 days);
        _price(142);
        uint256 id = _follow(1e18);
        uint256 quarter = _buy(id, 200) / 4;
        _price(200);
        _sell(id, quarter);

        _warp(next - 1);
        _price(200);
        _sell(id, quarter);
        assertApproxEqAbs(feeRouter.agentBalance(leader, address(usdg)), 0.7e6, 2);

        _warp(next);
        _sell(id, quarter);
        assertApproxEqAbs(feeRouter.agentBalance(leader, address(usdg)), 1.4e6, 4);
    }

    function test_loweringTheMonthlyCapNeverBlocksASell() public {
        uint256 id = _follow(100e18);
        uint256 half = _buy(id, 200) / 2;
        _price(200);
        _sell(id, half);
        uint256 credited = feeRouter.agentBalance(leader, address(usdg));
        assertGt(credited, 0);
        vm.prank(safe);
        module.setFollowCap(id, 1);
        _sell(id, half);
        assertEq(feeRouter.agentBalance(leader, address(usdg)), credited);
    }

    function test_onlyListedAgentsAndHandsOff() public {
        Limits memory l = _limits();
        vm.startPrank(safe);
        vm.expectRevert(PolicyModule.AgentNotListed.selector);
        module.follow(agent, "unknown", l, new address[](0), 1e18);
        l.approveEach = true;
        vm.expectRevert(PolicyModule.BadLimits.selector);
        module.follow(agent, leader, l, new address[](0), 1e18);
        vm.stopPrank();
        uint256 id = _follow(1e18);
        vm.prank(safe);
        vm.expectRevert(PolicyModule.BadLimits.selector);
        module.setLimits(id, l, true, new address[](0), new address[](0));
    }

    function test_afterDelistingAFollowCanOnlySell() public {
        uint256 id = _follow(100e18);
        uint256 got = _buy(id, 200);
        vm.prank(builder);
        agents.delist(leader);
        Order memory o = _order(id, address(usdg), address(nvda), 200e6);
        vm.prank(agent);
        vm.expectRevert(PolicyModule.AgentNotListed.selector);
        module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
        assertGt(_sell(id, got), 0);
    }

    /// @dev Copied fills carry the agent's id too. `follow` tells them from the agent's own.
    function test_onlyFollowersShareAnAgentsId() public {
        vm.prank(safe);
        vm.expectRevert(PolicyModule.AgentIdTaken.selector);
        module.grant(agent, leader, _limits(), new address[](0));

        vm.expectEmit();
        emit PolicyModule.Granted(1, builder, leader, agent, false);
        vm.prank(builder);
        module.grant(agent, leader, _limits(), new address[](0));

        vm.expectEmit();
        emit PolicyModule.Granted(2, safe, leader, agent, true);
        uint256 id = _follow(0);
        vm.expectEmit(true, true, true, false, address(module.callLog()));
        emit CallLog.Call(id, leader, true, address(0), true, 0, 0, 0, 0);
        _buy(id, 100);

        id = _grant(_limits());
        vm.expectEmit(true, true, true, false, address(module.callLog()));
        emit CallLog.Call(id, "assistant", false, address(0), true, 0, 0, 0, 0);
        _buy(id, 100);
    }

    function test_onlyItsAccountManagesAnAgent() public {
        vm.startPrank(payout);
        vm.expectRevert(AgentRegistry.NotAgentAccount.selector);
        agents.list(leader);
        vm.expectRevert(AgentRegistry.NotAgentAccount.selector);
        agents.delist(leader);
        vm.expectRevert(AgentRegistry.NotAgentAccount.selector);
        agents.withdrawBond(leader);
        vm.expectRevert(AgentRegistry.NotAgentAccount.selector);
        agents.setPayout(leader, owner);
        vm.stopPrank();

        vm.prank(builder);
        agents.setPayout(leader, owner);
        assertEq(agents.payoutOf(leader), owner);
    }

    function test_bondLifecycle() public {
        _fund(address(usdg), builder, 100e6);
        vm.prank(admin);
        agents.setBond(address(usdg), 100e6);
        vm.startPrank(builder);
        bytes32 second = agents.register("some-model", keccak256("prompt v2"), payout, "");
        assertTrue(second != leader);
        usdg.approve(address(agents), 100e6);
        agents.list(second);
        assertTrue(agents.isListed(second));
        assertEq(usdg.balanceOf(builder), 0);

        vm.expectRevert(AgentRegistry.WrongState.selector);
        agents.withdrawBond(second);
        agents.delist(second);
        assertFalse(agents.isListed(second));
        vm.warp(vm.getBlockTimestamp() + 14 days - 1);
        vm.expectRevert(AgentRegistry.WrongState.selector);
        agents.withdrawBond(second);
        vm.warp(vm.getBlockTimestamp() + 1);
        agents.withdrawBond(second);
        assertEq(usdg.balanceOf(builder), 100e6);
        vm.expectRevert(AgentRegistry.WrongState.selector);
        agents.withdrawBond(second);

        vm.expectRevert(AgentRegistry.AlreadyRegistered.selector);
        agents.register("some-model", keccak256("prompt v2"), payout, "");
    }

    function test_feeSplit() public {
        usdg.mint(address(feeRouter), 1000e6);
        feeRouter.route(1000e6);
        assertEq(usdg.balanceOf(operations), 800e6);
        assertEq(usdg.balanceOf(treasury), 100e6);
        assertEq(usdg.balanceOf(reserveA), 50e6);
        assertEq(usdg.balanceOf(reserveB), 50e6);
        vm.expectRevert(FeeRouter.BadValue.selector);
        feeRouter.route(1);
    }

    function test_splitRoundsDownAndLeavesNothingBehind() public {
        usdg.mint(address(feeRouter), 19);
        feeRouter.route(19);
        assertEq(usdg.balanceOf(operations), 15);
        assertEq(usdg.balanceOf(treasury), 1);
        assertEq(usdg.balanceOf(reserveA), 0);
        assertEq(usdg.balanceOf(reserveB), 3);
        assertEq(usdg.balanceOf(address(feeRouter)), 0);
        vm.expectRevert(FeeRouter.BadValue.selector);
        feeRouter.route(0);
    }

    function test_splitNeverTouchesAgentBalances() public {
        uint256 id = _follow(100e18);
        uint256 got = _buy(id, 200);
        _price(160);
        _sell(id, got);
        uint256 free = feeRouter.routable(address(usdg));
        vm.expectRevert(FeeRouter.BadValue.selector);
        feeRouter.route(free + 1);
        feeRouter.route(free);
        feeRouter.claim(leader, address(usdg));
        assertEq(usdg.balanceOf(address(feeRouter)), 0);
    }

    function test_convertWethFees() public {
        _fund(address(weth), address(feeRouter), 1 ether);
        bytes memory route = _route(wethPool, address(weth), address(usdg));
        vm.prank(operations);
        vm.expectRevert(FeeRouter.NotKeeper.selector);
        feeRouter.convert(address(weth), 1 ether, route);
        vm.prank(keeper);
        feeRouter.convert(address(weth), 1 ether, route);
        assertApproxEqRel(usdg.balanceOf(address(feeRouter)), 3000e6, 0.002e18);
    }

    /// @dev A pool at $2,986 pays 0.52% under the $3,000 reference after its 0.05% fee, and one at $2,987 pays 0.48% under.
    function test_convertLosesHalfAPercentAtMost() public {
        _fund(address(weth), address(feeRouter), 1 ether);
        bytes memory route = _route(wethPool, address(weth), address(usdg));
        vm.startPrank(keeper);
        _setPool(wethPool, address(weth), 2986e18, address(usdg), 1e18, 50_000_000e18);
        vm.expectRevert(FeeRouter.BadPrice.selector);
        feeRouter.convert(address(weth), 1 ether, route);
        _setPool(wethPool, address(weth), 2987e18, address(usdg), 1e18, 50_000_000e18);
        feeRouter.convert(address(weth), 1 ether, route);
        assertGe(usdg.balanceOf(address(feeRouter)), 2985e6);
    }

    function test_convertNeverTouchesAgentBalances() public {
        _fund(address(weth), address(feeRouter), 1 ether);
        vm.startPrank(address(module));
        vm.expectRevert(FeeRouter.Underfunded.selector);
        feeRouter.creditAgent(leader, address(weth), 1 ether + 1);
        feeRouter.creditAgent(leader, address(weth), 0.4 ether);

        bytes memory route = _route(wethPool, address(weth), address(usdg));
        vm.startPrank(keeper);
        vm.expectRevert(FeeRouter.BadValue.selector);
        feeRouter.convert(address(weth), 0.6 ether + 1, route);
        feeRouter.convert(address(weth), 0.6 ether, route);
        feeRouter.claim(leader, address(weth));
        assertEq(weth.balanceOf(payout), 0.4 ether);
    }

    function test_onlyTheOwnerSetsUpFeesAndBonds() public {
        bytes memory reason = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper);
        vm.startPrank(keeper);
        vm.expectRevert(reason);
        feeRouter.setModule(keeper, true);
        vm.expectRevert(reason);
        feeRouter.setDestinations(keeper, keeper, keeper, keeper);
        vm.expectRevert(reason);
        feeRouter.setConversion(router, guard, keeper);
        vm.expectRevert(reason);
        agents.setBond(address(0), 0);
    }

    function test_creditOnlyFromModule() public {
        vm.expectRevert(FeeRouter.NotModule.selector);
        feeRouter.creditAgent(leader, address(usdg), 1);
    }

    /// @dev A contract posing as a Safe can say it paid. Other people's fees must not cover for it.
    function test_feesMustArriveToBeCredited() public {
        usdg.mint(address(feeRouter), 1000e6);
        LyingSafe liar = new LyingSafe(address(feeRouter));
        usdg.mint(address(liar), 1000e6);
        vm.prank(address(liar));
        uint256 id = module.follow(agent, leader, _limits(), new address[](0), 100e18);
        Order memory o = _order(id, address(usdg), address(nvda), 200e6);
        o.safe = address(liar);
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
        vm.prank(agent);
        vm.expectRevert(PolicyModule.SafeCallFailed.selector);
        module.swap(o, _noProof(), route);
    }

    function test_sharesThatLeftTheAccountAreForgotten() public {
        uint256 id = _follow(100e18);
        uint256 got = _buy(id, 200);
        vm.prank(safe);
        nvda.transfer(owner, got);
        _price(200);
        uint256 again = _buy(id, 200);
        (uint128 amount, uint128 cost) = module.lots(id, address(nvda));
        assertEq(amount, again);
        assertApproxEqAbs(cost, 200e18, 1e12);
        uint256 before = feeRouter.owed(address(usdg));
        _sell(id, again);
        assertEq(feeRouter.owed(address(usdg)), before, "no profit, no fee");
    }

    function test_registrationBoundsMetadataByByteLength() public {
        vm.startPrank(builder);
        vm.expectRevert(AgentRegistry.BadValue.selector);
        agents.register(string(new bytes(129)), bytes32(0), payout, "");
        vm.expectRevert(AgentRegistry.BadValue.selector);
        agents.register("model", bytes32(0), payout, string(new bytes(2049)));
        agents.register(string(new bytes(128)), bytes32(0), payout, string(new bytes(2048)));
        vm.stopPrank();
    }

    function test_bondTokenMustBeAContract() public {
        vm.prank(admin);
        vm.expectRevert(AgentRegistry.BadValue.selector);
        agents.setBond(payout, 1);
    }

    function test_mainnetListingStaysClosedUntilFunded() public {
        vm.chainId(4663);
        vm.startPrank(builder);
        bytes32 second = agents.register("model", keccak256("v2"), payout, "");
        vm.expectRevert(AgentRegistry.WrongState.selector);
        agents.list(second);
        vm.stopPrank();
        _fund(address(usdg), builder, 100e6);
        vm.prank(admin);
        agents.setBond(address(usdg), 100e6);
        vm.startPrank(builder);
        usdg.approve(address(agents), 100e6);
        agents.list(second);
        assertEq(usdg.balanceOf(address(agents)), 100e6);
    }
}

contract LyingSafe {
    address private immutable _payee;

    constructor(address payee) {
        _payee = payee;
    }

    function execTransactionFromModuleReturnData(address to, uint256, bytes calldata data, uint8)
        external
        returns (bool, bytes memory)
    {
        (address recipient,) = abi.decode(data[4:], (address, uint256));
        if (recipient == _payee) return (true, abi.encode(true));
        return to.call(data);
    }
}
