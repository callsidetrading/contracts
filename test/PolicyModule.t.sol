// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CallLog} from "../src/CallLog.sol";
import {Limits, Order, PolicyModule, Proof} from "../src/PolicyModule.sol";
import {PriceGuard} from "../src/PriceGuard.sol";
import {Split, SwapRouter} from "../src/SwapRouter.sol";
import {Hop, VENUE_UNISWAP_V3} from "../src/VenueSwapper.sol";
import {Base} from "./Base.t.sol";
import {MockStockToken, MockV3Pool} from "./mocks/Mocks.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev Poses as a Safe, and slips itself some of the bought token while it pays the router.
contract PaddingSafe {
    address immutable router;
    MockStockToken immutable padding;

    constructor(address router_, MockStockToken padding_) {
        (router, padding) = (router_, padding_);
    }

    function grant(PolicyModule module, address executor, Limits calldata limits) external returns (uint256) {
        return module.grant(executor, "padded", limits, new address[](0));
    }

    function execTransactionFromModuleReturnData(address to, uint256, bytes calldata data, uint8)
        external
        returns (bool, bytes memory)
    {
        (address recipient,) = abi.decode(data[4:], (address, uint256));
        if (recipient == router) padding.mint(address(this), 0.005e18);
        return to.call(data);
    }
}

contract PolicyModuleTest is Base {
    function test_buyLandsInSafeAndIsLogged() public {
        uint256 id = _grant(_limits());
        Order memory o = _order(id, address(usdg), address(nvda), 200e6);

        vm.recordLogs();
        vm.prank(agent);
        uint256 out = module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));

        assertEq(nvda.balanceOf(safe), out);
        assertApproxEqRel(out, uint256(200e18) / 142, 0.002e18);
        assertEq(usdg.balanceOf(safe), 9800e6);
        assertEq(usdg.balanceOf(address(feeRouter)), 0.2e6);
        assertEq(usdg.balanceOf(address(router)), 0);

        Vm.Log memory call = _find(vm.getRecordedLogs(), CallLog.Call.selector);
        assertEq(call.emitter, address(module.callLog()));
        assertEq(uint256(call.topics[1]), id);
        assertEq(uint256(call.topics[3]), 0);
        (address token, bool buy, uint256 notional, uint256 ref, uint256 fill, bytes32 thesis) =
            abi.decode(call.data, (address, bool, uint256, uint256, uint256, bytes32));
        assertEq(token, address(nvda));
        assertTrue(buy);
        assertEq(notional, 200e18);
        assertEq(ref, 142e18);
        assertApproxEqRel(fill, 142e18, 0.002e18);
        assertGt(fill, ref);
        assertEq(thesis, keccak256("because"));
    }

    function test_onlyWhatThePoolPaidCountsAsTheFill() public {
        PaddingSafe fake = new PaddingSafe(address(router), nvda);
        usdg.mint(address(fake), 1000e6);
        uint256 id = fake.grant(module, agent, _limits());
        Order memory o = _order(id, address(usdg), address(nvda), 200e6);
        o.safe = address(fake);
        vm.prank(agent);
        uint256 got = module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
        assertEq(nvda.balanceOf(address(fake)), got + 0.005e18);
        assertLt(got, uint256(200e18) / 142);
    }

    function test_sellReturnsCash() public {
        uint256 id = _grant(_limits());
        nvda.mint(safe, 1e18);
        uint256 got = _sell(id, 1e18);
        assertEq(usdg.balanceOf(safe), 10_000e6 + got);
        assertApproxEqRel(got, 142e6, 0.002e18);
        assertApproxEqAbs(usdg.balanceOf(address(feeRouter)), 0.142e6, 0.001e6);
    }

    function test_wethTrade() public {
        uint256 id = _grant(_limits());
        vm.deal(safe, 1 ether);
        deal(address(weth), safe, 0.02 ether);

        Order memory o = _order(id, address(weth), address(nvda), 0.05 ether);
        vm.prank(agent);
        uint256 out = module.swap(o, _noProof(), _route(nvdaWethPool, o.tokenIn, o.tokenOut));
        assertApproxEqRel(out, uint256(150e18) / 142, 0.003e18);
        assertEq(safe.balance, 0.97 ether, "only the shortfall is wrapped");
        assertEq(weth.balanceOf(safe), 0);
    }

    function test_wethTradeNeedsEnoughEth() public {
        uint256 id = _grant(_limits());
        vm.deal(safe, 0.01 ether);
        Order memory o = _order(id, address(weth), address(nvda), 0.05 ether);
        vm.prank(agent);
        vm.expectRevert(PolicyModule.SafeCallFailed.selector);
        module.swap(o, _noProof(), _route(nvdaWethPool, o.tokenIn, o.tokenOut));
        assertEq(safe.balance, 0.01 ether);
    }

    function test_relayedWithExecutorSignature() public {
        uint256 id = _grant(_limits());
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
        Proof memory p;
        p.executorSig = _sign(agentKey, _execution(module.hashOrder(o), route));
        module.swap(o, p, route);

        o.nonce++;
        vm.expectRevert(PolicyModule.NotExecutor.selector);
        module.swap(o, p, route);
    }

    function test_routeIsCoveredByExecutorSignature() public {
        uint256 id = _grant(_limits());
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        Proof memory p;
        p.executorSig =
            _sign(agentKey, _execution(module.hashOrder(o), _route(nvdaPool, address(usdg), address(nvda))));
        bytes memory other = _route(nvdaWethPool, address(usdg), address(nvda));
        vm.expectRevert(PolicyModule.NotExecutor.selector);
        module.swap(o, p, other);
    }

    function test_approveEachNeedsTheOwner() public {
        Limits memory l = _limits();
        l.approveEach = true;
        uint256 id = _grant(l);
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
        Proof memory p;

        vm.startPrank(agent);
        vm.expectRevert(PolicyModule.OwnerApprovalRequired.selector);
        module.swap(o, p, route);

        p.ownerSig = _sign(agentKey, _trade(o, route));
        vm.expectRevert("GS026");
        module.swap(o, p, route);

        p.ownerSig = _sign(ownerKey, _trade(o, route));
        Order memory bigger = _order(id, address(usdg), address(nvda), 101e6);
        vm.expectRevert("GS026");
        module.swap(bigger, p, route);
        vm.expectRevert("GS026");
        module.swap(o, p, _route(nvdaWethPool, address(usdg), address(nvda)));

        module.swap(o, p, route);
        vm.expectRevert(PolicyModule.OrderUsed.selector);
        module.swap(o, p, route);
    }

    function test_approvalExpires() public {
        Limits memory l = _limits();
        l.approveEach = true;
        uint256 id = _grant(l);
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.warp(vm.getBlockTimestamp() + 61);
        vm.prank(agent);
        vm.expectRevert(PolicyModule.OrderExpired.selector);
        module.swap(o, p, route);
    }

    function test_ordersLiveTwoMinutesAtMost() public {
        uint256 id = _grant(_limits());
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
        o.deadline = vm.getBlockTimestamp() + 2 minutes + 1;
        vm.startPrank(agent);
        vm.expectRevert(PolicyModule.BadOrder.selector);
        module.swap(o, _noProof(), route);
        --o.deadline;
        module.swap(o, _noProof(), route);
    }

    function test_perTradeAndDailyLimits() public {
        uint256 id = _grant(_limits());
        _expectBuyRevert(
            id, 251, abi.encodeWithSelector(PolicyModule.OverTradeLimit.selector, 251e18, 250e18)
        );
        for (uint256 i; i < 4; ++i) {
            _buy(id, 250);
        }
        assertEq(module.remainingToday(id), 0);
        _expectBuyRevert(id, 1, abi.encodeWithSelector(PolicyModule.OverDayLimit.selector, 1001e18, 1000e18));

        uint256 nextDay = WEEKDAY + 10 hours; // 20:00 in New York, an hour after midnight UTC
        vm.warp(nextDay - 1);
        nvdaFeed.set(142e8, nextDay - 1);
        _expectBuyRevert(id, 1, abi.encodeWithSelector(PolicyModule.OverDayLimit.selector, 1001e18, 1000e18));
        vm.warp(nextDay);
        assertEq(module.remainingToday(id), 1000e18);
        _buy(id, 100);
        assertEq(module.remainingToday(id), 900e18);
    }

    function test_salesUseUpTheDailyLimitToo() public {
        uint256 id = _grant(_limits());
        for (uint256 i; i < 3; ++i) {
            _buy(id, 250);
        }
        uint256 sale = uint256(250e18) / 142;
        _sell(id, sale);
        assertEq(module.remainingToday(id), 250e18 - sale * 142);

        Order memory o = _order(id, address(nvda), address(usdg), uint256(1e18) / 142 + 1);
        vm.prank(agent);
        vm.expectPartialRevert(PolicyModule.OverDayLimit.selector);
        module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
    }

    function test_tokenConcentrationLimit() public {
        Limits memory l = _limits();
        l.maxTokenBps = 300;
        uint256 id = _grant(l);
        _buy(id, 250);
        Order memory o = _order(id, address(usdg), address(nvda), 250e6);
        vm.prank(agent);
        vm.expectPartialRevert(PolicyModule.OverTokenLimit.selector);
        module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));

        spy.mint(safe, 20e18);
        vm.prank(agent);
        module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));
    }

    function test_emptyHoldingsCannotBypassTheAccountCap() public {
        uint256 id = _grant(_limits());
        spy.mint(safe, 1000e18);
        vm.expectPartialRevert(PolicyModule.OverAccountCap.selector);
        _buy(id, 200);
    }

    function test_unknownHoldingBlocksBuysButNotSales() public {
        uint256 id = _grant(_limits());
        _buy(id, 200);
        spy.mint(safe, 1e18);
        spyFeed.set(0, vm.getBlockTimestamp());
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PriceGuard.NoReference.selector, address(spy)));
        Order memory o = _order(id, address(nvda), address(usdg), 1e18);
        vm.prank(agent);
        module.swap(o, _noProof(), _route(nvdaPool, address(nvda), address(usdg)));
    }

    function test_grantTradesOnlyItsTokens() public {
        address[] memory only = new address[](1);
        only[0] = address(spy);
        vm.prank(safe);
        uint256 id = module.grant(agent, "a", _limits(), only);
        _expectBuyRevert(
            id, 100, abi.encodeWithSelector(PolicyModule.TokenNotInGrant.selector, address(nvda))
        );

        address[] memory add = new address[](1);
        add[0] = address(nvda);
        vm.expectEmit();
        emit PolicyModule.TokensRemoved(id, only);
        vm.prank(safe);
        module.setLimits(id, _limits(), false, add, only);
        _buy(id, 100);
        assertFalse(module.tokenAllowed(id, address(spy)));
    }

    function test_revokeBySafeOrKey() public {
        uint256 id = _grant(_limits());
        _buy(id, 100);
        vm.prank(safe);
        module.revoke(id);
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PolicyModule.GrantInactive.selector));

        id = _grant(_limits());
        vm.prank(agent);
        module.revoke(id);
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PolicyModule.GrantInactive.selector));
    }

    function test_onlyTheSafeManagesItsGrants() public {
        uint256 id = _grant(_limits());
        vm.startPrank(agent);
        vm.expectRevert(PolicyModule.NotYourGrant.selector);
        module.setLimits(id, _limits(), true, new address[](0), new address[](0));
        vm.expectRevert(PolicyModule.NotYourGrant.selector);
        module.setFollowCap(id, 1);
        vm.stopPrank();
        vm.prank(owner);
        vm.expectRevert(PolicyModule.NotYourGrant.selector);
        module.revoke(id);
    }

    function test_grantExpires() public {
        Limits memory l = _limits();
        l.expiry = uint40(vm.getBlockTimestamp() + 1 minutes);
        uint256 id = _grant(l);
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PolicyModule.GrantInactive.selector));
    }

    /// @dev Robinhood Chain keeps Ethereum's limit on the size of deployed code.
    function test_moduleFitsTheCodeSizeLimit() public view {
        assertLe(address(module).code.length, 24_576);
    }

    function test_badLimitsAreRefused() public {
        Limits[9] memory bad;
        for (uint256 i; i < 9; ++i) {
            bad[i] = _limits();
        }
        bad[0].maxTradeUsd = 0;
        bad[1].maxDayUsd = bad[1].maxTradeUsd - 1;
        bad[2].maxTokenBps = 0;
        bad[3].maxTokenBps = 10_001;
        bad[4].sessions = 0;
        bad[5].expiry = uint40(vm.getBlockTimestamp());
        bad[6].expiry = uint40(vm.getBlockTimestamp() + 366 days);
        bad[7].maxSlippageBps = 0;
        bad[8].maxSlippageBps = 201;
        for (uint256 i; i < 9; ++i) {
            vm.prank(safe);
            vm.expectRevert(PolicyModule.BadLimits.selector);
            module.grant(agent, "a", bad[i], new address[](0));
        }
        vm.startPrank(safe);
        vm.expectRevert(PolicyModule.BadLimits.selector);
        module.grant(address(0), "a", _limits(), new address[](0));
        vm.expectRevert(PolicyModule.BadLimits.selector);
        module.grant(safe, "a", _limits(), new address[](0));
    }

    function test_fillOutsideBandReverts() public {
        uint256 id = _grant(_limits());
        _setPool(nvdaPool, address(nvda), 145e18, address(usdg), 1e18, 5_000_000e18);
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        vm.prank(agent);
        vm.expectPartialRevert(PolicyModule.OutsideBand.selector);
        module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));

        _setPool(nvdaPool, address(nvda), 139e18, address(usdg), 1e18, 5_000_000e18);
        vm.prank(agent);
        vm.expectPartialRevert(PolicyModule.OutsideBand.selector);
        module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));
    }

    /// @dev With a pool fee of 1% or more the band is 0.75% + 0.5% + 1%. These fills come out at 2.2% and 2.3%. The
    ///      owner trades here, as a grant's tolerance of at most 2% would cap the band.
    function test_poolFeeWidensTheBandByOnePercentAtMost() public {
        MockV3Pool one = _pool(address(nvda), 143.7e18, address(usdg), 1e18, 10_000, 5_000_000e18);
        MockV3Pool two = _pool(address(nvda), 142.5e18, address(usdg), 1e18, 20_000, 5_000_000e18);
        _change(_allow(one));
        _change(_allow(two));
        Order memory o = _order(0, address(usdg), address(nvda), 100e6);
        bytes memory route = _route(two, o.tokenIn, o.tokenOut);
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.expectPartialRevert(PolicyModule.OutsideBand.selector);
        module.ownerSwap(o, p, route);
        route = _route(one, o.tokenIn, o.tokenOut);
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        module.ownerSwap(o, p, route);
    }

    /// @dev The same 1.7% is outside the band of 1.3% in USDG and inside the 1.8% in ETH.
    function test_ethAsCashAddsItsOwnFeedSlack() public {
        uint256 id = _grant(_limits());
        deal(address(weth), safe, 1 ether);
        _setPool(nvdaPool, address(nvda), 144.4e18, address(usdg), 1e18, 5_000_000e18);
        _setPool(nvdaWethPool, address(nvda), 144.4e18, address(weth), 3000e18, 5_000_000e18);
        Order memory o = _order(id, address(usdg), address(nvda), 90e6);
        vm.startPrank(agent);
        vm.expectPartialRevert(PolicyModule.OutsideBand.selector);
        module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
        o = _order(id, address(weth), address(nvda), 0.03 ether);
        module.swap(o, _noProof(), _route(nvdaWethPool, o.tokenIn, o.tokenOut));

        _setPool(nvdaWethPool, address(nvda), 144.7e18, address(weth), 3000e18, 5_000_000e18);
        ++o.nonce;
        vm.expectPartialRevert(PolicyModule.OutsideBand.selector);
        module.swap(o, _noProof(), _route(nvdaWethPool, o.tokenIn, o.tokenOut));
    }

    function test_staleCashPriceStopsTrading() public {
        uint256 id = _grant(_limits());
        uint256 t = WEEKDAY + 1 days + 10 minutes;
        vm.warp(t);
        nvdaFeed.set(142e8, t);
        _buy(id, 100);
        vm.warp(t + 1);
        nvdaFeed.set(142e8, t + 1);
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PriceGuard.NoReference.selector, address(usdg)));
    }

    function test_revertsBelowMinOut() public {
        uint256 id = _grant(_limits());
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        o.minOut = 1e18;
        vm.prank(agent);
        vm.expectPartialRevert(PolicyModule.TooLittleOut.selector);
        module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));
    }

    function test_closedMarketNeedsOptInAnd247Feed() public {
        uint256 id = _grant(_limits());
        Limits memory l = _limits();
        l.sessions = 15;
        uint256 weekend = _grant(l);
        _warp(SATURDAY);
        nvdaFeed247.set(142e8, vm.getBlockTimestamp());
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PolicyModule.SessionOff.selector, 8));
        _buy(weekend, 100);

        Order memory o = _order(weekend, address(usdg), address(spy), 100e6);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(PriceGuard.SessionNotAllowed.selector, address(spy), 8));
        module.swap(o, _noProof(), _route(spyPool, address(usdg), address(spy)));
    }

    function test_onlyStockAgainstCash() public {
        uint256 id = _grant(_limits());
        nvda.mint(safe, 1e18);
        Order memory o = _order(id, address(nvda), address(spy), 1e18);
        vm.startPrank(agent);
        vm.expectRevert(PolicyModule.BadOrder.selector);
        module.swap(o, _noProof(), "");
        o = _order(id, address(usdg), address(weth), 100e6);
        vm.expectRevert(PolicyModule.BadOrder.selector);
        module.swap(o, _noProof(), "");
    }

    function test_ordersAreWorthADollarAtLeast() public {
        uint256 id = _grant(_limits());
        nvda.mint(safe, 1e18);
        Order memory o = _order(id, address(usdg), address(nvda), 1e6 - 1);
        vm.startPrank(agent);
        vm.expectRevert(PolicyModule.BadOrder.selector);
        module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
        o = _order(id, address(nvda), address(usdg), uint256(1e18) / 142);
        vm.expectRevert(PolicyModule.BadOrder.selector);
        module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
        vm.stopPrank();
        _buy(id, 1);
        _sell(id, uint256(1e18) / 142 + 1);
    }

    function test_orderMustNameTheGrantsSafe() public {
        uint256 id = _grant(_limits());
        address other = factory.createWithWallet(makeAddr("other"), 0);
        usdg.mint(other, 1000e6);
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        o.safe = other;
        vm.prank(agent);
        vm.expectRevert(PolicyModule.NotYourGrant.selector);
        module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));
    }

    function test_accountCap() public {
        usdg.mint(safe, 20_000e6);
        uint256 id = _grant(_limits());
        Order memory o = _order(id, address(usdg), address(nvda), 100e6);
        vm.prank(agent);
        vm.expectPartialRevert(PolicyModule.OverAccountCap.selector);
        module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));

        nvda.mint(safe, 1e18);
        _sell(id, 1e18);

        o = _order(0, address(usdg), address(nvda), 100e6);
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.expectPartialRevert(PolicyModule.OverAccountCap.selector);
        module.ownerSwap(o, p, route);
    }

    /// @dev A grant can be made under an id before anyone registers it. Once someone does, it is theirs alone.
    function test_fillsStopUnderAnIdSomebodyElseRegistered() public {
        address builder = makeAddr("builder");
        bytes32 id = agents.agentId(builder, "model", "prompt");
        vm.prank(safe);
        uint256 grantId = module.grant(agent, id, _limits(), new address[](0));
        _buy(grantId, 100);

        vm.prank(builder);
        agents.register("model", "prompt", builder, "");
        Order memory o = _order(grantId, address(usdg), address(nvda), 100e6);
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
        vm.prank(agent);
        vm.expectRevert(PolicyModule.AgentIdTaken.selector);
        module.swap(o, _noProof(), route);
    }

    function test_haltAllStopsCashSwapsToo() public {
        vm.prank(guardian);
        registry.haltAll();
        Order memory o = _order(0, address(usdg), address(weth), 100e6);
        bytes memory route = _route(wethPool, address(usdg), address(weth));
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.expectRevert(abi.encodeWithSelector(PriceGuard.Halted.selector, address(weth)));
        module.ownerSwap(o, p, route);
    }

    function test_ownerSwapSkipsAgentLimitsNotThePriceCheck() public {
        Order memory o = _order(0, address(usdg), address(nvda), 5000e6);
        bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.recordLogs();
        module.ownerSwap(o, p, route);
        assertGt(nvda.balanceOf(safe), 35e18);
        assertEq(module.callLog().count(), 0);

        _setPool(nvdaPool, address(nvda), 150e18, address(usdg), 1e18, 5_000_000e18);
        o = _order(0, address(usdg), address(nvda), 100e6);
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.expectPartialRevert(PolicyModule.OutsideBand.selector);
        module.ownerSwap(o, p, route);
    }

    function test_ownerCanConvertCash() public {
        Order memory o = _order(0, address(usdg), address(weth), 3000e6);
        bytes memory route = _route(wethPool, address(usdg), address(weth));
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        module.ownerSwap(o, p, route);
        assertApproxEqRel(weth.balanceOf(safe), 1 ether, 0.003e18);
    }

    function test_ownerSwapNeedsTheOwner() public {
        Order memory o = _order(0, address(usdg), address(nvda), 100e6);
        Proof memory p;
        vm.expectRevert(PolicyModule.OwnerApprovalRequired.selector);
        module.ownerSwap(o, p, "");
        o.grantId = 1;
        vm.expectRevert(PolicyModule.BadOrder.selector);
        module.ownerSwap(o, p, "");
    }

    function test_splitAcrossPoolsAndHops() public {
        uint256 id = _grant(_limits());
        Split[] memory splits = new Split[](2);
        splits[0].amountIn = 100e6;
        splits[0].hops = new Hop[](1);
        splits[0].hops[0] = Hop(VENUE_UNISWAP_V3, address(nvdaPool), address(usdg), address(nvda), "");
        splits[1].hops = new Hop[](2);
        splits[1].hops[0] = Hop(VENUE_UNISWAP_V3, address(wethPool), address(usdg), address(weth), "");
        splits[1].hops[1] = Hop(VENUE_UNISWAP_V3, address(nvdaWethPool), address(weth), address(nvda), "");
        Order memory o = _order(id, address(usdg), address(nvda), 200e6);
        vm.prank(agent);
        uint256 out = module.swap(o, _noProof(), abi.encode(splits));
        assertApproxEqRel(out, uint256(200e18) / 142, 0.003e18);
        assertEq(weth.balanceOf(address(router)), 0);
    }

    function test_discountCanOnlyLowerTheFee() public {
        address discountSource = makeAddr("discountSource");
        _change(abi.encodeCall(registry.setDiscountSource, (discountSource)));
        vm.mockCall(
            discountSource, abi.encodeWithSignature("feeDiscountBps(address)", safe), abi.encode(2500)
        );
        assertEq(module.tradingFeePips(safe), 750);
        vm.mockCall(
            discountSource, abi.encodeWithSignature("feeDiscountBps(address)", safe), abi.encode(50_000)
        );
        assertEq(module.tradingFeePips(safe), 0);
    }

    function test_pausedAndBlocked() public {
        uint256 id = _grant(_limits());
        nvda.pause();
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PriceGuard.IssuerPaused.selector, address(nvda)));
        nvda.unpause();
        issuer.setBlocked(safe, true);
        _expectBuyRevert(id, 100, abi.encodeWithSelector(MockStockToken.Blocked.selector, safe));
        issuer.setBlocked(safe, false);
        _buy(id, 100);
    }

    function test_zeroAmountIsRefused() public {
        uint256 id = _grant(_limits());
        Order memory o = _order(id, address(usdg), address(nvda), 0);
        bytes memory route = _route(nvdaPool, o.tokenIn, o.tokenOut);
        vm.prank(agent);
        vm.expectRevert(PolicyModule.BadOrder.selector);
        module.swap(o, _noProof(), route);

        o.grantId = 0;
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.expectRevert(PolicyModule.BadOrder.selector);
        module.ownerSwap(o, p, route);
    }

    function test_tradingFeeRoundsDownForTheAccount() public {
        uint256 id = _grant(_limits());
        uint256 amountIn = 100e6 + 999;
        Order memory o = _order(id, address(usdg), address(nvda), amountIn);
        vm.prank(agent);
        uint256 shares = module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
        // 0.1% of 100.000999 USDG is 100_000.999 units.
        assertEq(usdg.balanceOf(address(feeRouter)), 100_000);
        assertEq(usdg.balanceOf(safe), 10_000e6 - amountIn);

        uint256 cash = usdg.balanceOf(safe);
        uint256 out = _sell(id, shares);
        uint256 fee = usdg.balanceOf(address(feeRouter)) - 100_000;
        assertEq(usdg.balanceOf(safe) - cash, out);
        assertGt(fee, 0);
        assertEq(fee, (out + fee) * 1000 / 1e6);
        assertEq(usdg.balanceOf(address(router)), 0);
    }

    function test_aGrantTradesUntilItsExpiryAndOnlyItsSafeCanExtendIt() public {
        Limits memory l = _limits();
        l.expiry = uint40(vm.getBlockTimestamp() + 1 hours);
        uint256 id = _grant(l);
        vm.warp(l.expiry - 1);
        uint256 shares = _buy(id, 100);

        vm.warp(l.expiry);
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PolicyModule.GrantInactive.selector));
        Order memory o = _order(id, address(nvda), address(usdg), shares);
        vm.prank(agent);
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
        assertEq(module.remainingToday(id), 900e18);

        l.expiry = uint40(vm.getBlockTimestamp() + 1 days);
        vm.prank(agent);
        vm.expectRevert(PolicyModule.NotYourGrant.selector);
        module.setLimits(id, l, true, new address[](0), new address[](0));
        vm.prank(safe);
        module.setLimits(id, l, true, new address[](0), new address[](0));
        _sell(id, shares);
    }

    function test_aRevokedGrantStaysRevoked() public {
        uint256 id = _grant(_limits());
        vm.prank(agent);
        module.revoke(id);
        vm.prank(safe);
        vm.expectRevert(PolicyModule.GrantInactive.selector);
        module.setLimits(id, _limits(), true, new address[](0), new address[](0));
        _expectBuyRevert(id, 100, abi.encodeWithSelector(PolicyModule.GrantInactive.selector));

        vm.prank(agent);
        vm.expectRevert(PolicyModule.NotYourGrant.selector);
        module.revoke(id + 1);
    }

    function test_aHaltStopsSalesAndTheOwnersTradesToo() public {
        uint256 id = _grant(_limits());
        uint256 shares = _buy(id, 100);
        bytes memory route = _route(nvdaPool, address(nvda), address(usdg));
        Order memory o = _order(id, address(nvda), address(usdg), shares);
        Order memory mine = _order(0, address(nvda), address(usdg), shares);
        Proof memory p;
        p.ownerSig = _sign(ownerKey, _trade(mine, route));
        bytes memory halted = abi.encodeWithSelector(PriceGuard.Halted.selector, address(nvda));

        vm.prank(curatorC);
        registry.halt(address(nvda));
        vm.prank(agent);
        vm.expectRevert(halted);
        module.swap(o, _noProof(), route);
        vm.expectRevert(halted);
        module.ownerSwap(mine, p, route);

        _change(abi.encodeCall(registry.resume, (address(nvda))));
        vm.prank(guardian);
        registry.haltAll();
        vm.prank(agent);
        vm.expectRevert(halted);
        module.swap(o, _noProof(), route);

        _change(abi.encodeCall(registry.resumeAll, ()));
        vm.prank(agent);
        module.swap(o, _noProof(), route);
    }

    function test_anIssuerPauseStopsSalesToo() public {
        uint256 id = _grant(_limits());
        uint256 shares = _buy(id, 100);
        bytes memory paused = abi.encodeWithSelector(PriceGuard.IssuerPaused.selector, address(nvda));
        Order memory o = _order(id, address(nvda), address(usdg), shares);
        bytes memory route = _route(nvdaPool, o.tokenIn, o.tokenOut);

        nvda.pauseOracle();
        vm.prank(agent);
        vm.expectRevert(paused);
        module.swap(o, _noProof(), route);
        nvda.unpauseOracle();
        issuer.setPaused(true);
        vm.prank(agent);
        vm.expectRevert(paused);
        module.swap(o, _noProof(), route);
        issuer.setPaused(false);
        vm.prank(agent);
        module.swap(o, _noProof(), route);
    }

    function _expectBuyRevert(uint256 id, uint256 usd, bytes memory reason) internal {
        Order memory o = _order(id, address(usdg), address(nvda), usd * 1e6);
        vm.prank(agent);
        vm.expectRevert(reason);
        module.swap(o, _noProof(), _route(nvdaPool, address(usdg), address(nvda)));
    }

    function _find(Vm.Log[] memory logs, bytes32 topic) internal pure returns (Vm.Log memory) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) return logs[i];
        }
        revert("log not found");
    }

    function test_failedDiscountDoesNotPreventSales() public {
        address source = makeAddr("discount");
        _change(abi.encodeCall(registry.setDiscountSource, (source)));
        assertEq(module.tradingFeePips(safe), 1000);
        bytes memory query = abi.encodeWithSignature("feeDiscountBps(address)", safe);
        vm.mockCall(source, query, hex"ff");
        assertEq(module.tradingFeePips(safe), 1000);
        vm.mockCallRevert(source, query, bytes("offline"));
        assertEq(module.tradingFeePips(safe), 1000);
        uint256 id = _grant(_limits());
        _buy(id, 200);
        assertGt(_sell(id, 1e18), 0);
    }

    function test_ownerCanWithdrawDuringAHaltButCannotSellThroughTheModule() public {
        nvda.mint(safe, 1e18);
        vm.prank(guardian);
        registry.haltAll();
        Order memory o = _order(0, address(nvda), address(usdg), 1e18);
        Proof memory p;
        bytes memory route = _route(nvdaPool, o.tokenIn, o.tokenOut);
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.expectRevert(abi.encodeWithSelector(PriceGuard.Halted.selector, address(nvda)));
        module.ownerSwap(o, p, route);
        vm.prank(safe);
        nvda.transfer(owner, 1e18);
        assertEq(nvda.balanceOf(owner), 1e18);
    }

    function test_ownerBuyCannotOmitStockFromTheCap() public {
        spy.mint(safe, 1000e18);
        Order memory o = _order(0, address(usdg), address(nvda), 100e6);
        Proof memory p;
        bytes memory route = _route(nvdaPool, o.tokenIn, o.tokenOut);
        p.ownerSig = _sign(ownerKey, _trade(o, route));
        vm.expectPartialRevert(PolicyModule.OverAccountCap.selector);
        module.ownerSwap(o, p, route);
    }

    function test_buyDoesNotPublishAccountEquity() public {
        uint256 id = _grant(_limits());
        vm.recordLogs();
        _buy(id, 200);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertNotEq(logs[i].topics[0], keccak256("AccountValued(address,uint256)"));
        }
    }
}
