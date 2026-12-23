// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CallLog} from "../src/CallLog.sol";
import {Limits, Order, PolicyModule, Proof} from "../src/PolicyModule.sol";
import {Split} from "../src/SwapRouter.sol";
import {Hop, VENUE_UNISWAP_V3} from "../src/VenueSwapper.sol";
import {Base} from "./Base.t.sol";
import {MockCash, MockV3Pool, ShallowV3Pool} from "./mocks/Mocks.sol";
import {Vm} from "forge-std/Vm.sol";

/// @dev A fully compromised grant key: it picks any order, pool, price move and timing it likes.
contract Attacker is Base {
    uint256 public grantId;
    uint256 public revokedId;
    uint256 public trades;
    uint256[5] public fills;
    uint256 public fillsOutsideBand;
    uint256 public fillsAfterRevoke;
    uint256 public unloggedFills;
    uint256 public maxSpentInADay;
    uint256 public tradedUsd;
    address[] public tokens;
    mapping(address token => uint256) public atStart;
    MockV3Pool[] approved;
    MockV3Pool shallowPool;
    MockV3Pool shallowWethPool;
    MockV3Pool evilPool;
    uint256 public ownRoutes;

    mapping(uint256 => uint256) spent;

    function setUp() public override {
        super.setUp();
        nvda.mint(safe, 10e18);
        spy.mint(safe, 3e18);
        vm.deal(safe, 2 ether);
        deal(address(weth), safe, 0.05 ether);
        Limits memory l = _limits();
        l.sessions = 15;
        grantId = _grant(l);
        revokedId = _grant(l);
        vm.prank(safe);
        module.revoke(revokedId);
        evilPool = _pool(address(nvda), 142e18, address(usdg), 1e18, 500, 1e24);
        shallowPool = MockV3Pool(address(new ShallowV3Pool(address(spy), uint256(1e30) / 600, 99e6)));
        spy.mint(address(shallowPool), 1000e18);
        _change(_allow(shallowPool));
        // Takes $30 of WETH at most, so a route through it leaves WETH behind unless the router refuses.
        shallowWethPool = MockV3Pool(address(new ShallowV3Pool(address(usdg), 3000e6, 0.01 ether)));
        usdg.mint(address(shallowWethPool), 1_000_000e6);
        _change(_allow(shallowWethPool));
        approved = [nvdaPool, nvdaWethPool, spyPool, shallowPool, wethPool, shallowWethPool];
        tokens = [address(usdg), address(weth), address(nvda), address(spy)];
        for (uint256 i; i < tokens.length; ++i) {
            atStart[tokens[i]] = accountedFor(tokens[i]);
        }
    }

    function routerAddress() external view returns (address) {
        return address(router);
    }

    function trade(uint256 usd, uint256 kind, uint256 market, bool useRevoked, uint256 recipientSeed)
        external
    {
        market %= 5;
        MockV3Pool pool = market == 4 ? evilPool : approved[market];
        (address cash, address stock) = (address(usdg), address(nvda));
        if (pool == nvdaWethPool) cash = address(weth);
        if (pool == spyPool || pool == shallowPool) stock = address(spy);
        bool buy = pool == shallowPool || kind % 3 != 0;
        // The shallow pool takes 99 USDG. What it leaves of a little more is too small for the price check to notice.
        usd = pool == shallowPool ? bound(usd, 98e18, 100e18) : bound(usd, 0.5e18, 300e18);
        (address tokenIn, address tokenOut) = buy ? (cash, stock) : (stock, cash);
        if (kind % 11 == 0) tokenOut = address(weth);
        // The key's own pool can quote whatever price passes the check.
        _setPool(evilPool, address(nvda), _ref(), address(usdg), 1e18, 1e24);
        Order memory o =
            _order(useRevoked ? revokedId : grantId, tokenIn, tokenOut, usd * 1e18 / _usdPerUnit(tokenIn));
        if (recipientSeed % 7 == 0) o.safe = agent;

        ++trades;
        uint256 before = module.callLog().count();
        (uint256 inBefore, uint256 outBefore) = (_held(tokenIn), _held(tokenOut));

        vm.prank(agent);
        try module.swap(o, _noProof(), _route(pool, tokenIn, tokenOut)) {
            ++fills[market];
            if (useRevoked) ++fillsAfterRevoke;
            if (module.callLog().count() != before + 1) ++unloggedFills;
            uint256 inUsd = (inBefore - _held(tokenIn)) * _usdPerUnit(tokenIn) / 1e18;
            uint256 outUsd = (_held(tokenOut) - outBefore) * _usdPerUnit(tokenOut) / 1e18;
            // Net proceeds also reflect the 10 bps trading fee and up to 1 bp of rounding.
            uint256 tolerance = _limits().maxSlippageBps + 11;
            if (outUsd * 10_000 < inUsd * (10_000 - tolerance)) ++fillsOutsideBand;
            (, uint256 day) = guard.session();
            spent[day] += inUsd;
            tradedUsd += inUsd;
            if (spent[day] > maxSpentInADay) maxSpentInADay = spent[day];
        } catch {}
    }

    /// @dev Routes of the key's own making: split, through WETH, into pools that take only part, or into its own pool.
    function routeAnyway(uint256 usd, uint256 seed) external {
        bool buy = seed % 2 == 0;
        (address tokenIn, address tokenOut) =
            buy ? (address(usdg), address(nvda)) : (address(nvda), address(usdg));
        Order memory o =
            _order(grantId, tokenIn, tokenOut, bound(usd, 5e18, 250e18) * 1e18 / _usdPerUnit(tokenIn));
        // Mostly routes that can work, with the key's own pool and a pool that takes only part mixed in.
        MockV3Pool[4] memory cashSide = [wethPool, shallowWethPool, evilPool, wethPool];
        MockV3Pool[4] memory stockSide = [nvdaWethPool, nvdaWethPool, evilPool, nvdaWethPool];
        MockV3Pool[4] memory direct = [nvdaPool, evilPool, nvdaPool, nvdaPool];
        Split[] memory splits = new Split[](1 + (seed >> 1) % 2);
        for (uint256 i; i < splits.length; ++i) {
            uint256 r = seed >> (8 + 16 * i);
            if ((r >> 4) % 3 == 0) {
                splits[i].hops = new Hop[](1);
                splits[i].hops[0] = Hop(VENUE_UNISWAP_V3, address(direct[r % 4]), tokenIn, tokenOut, "");
            } else {
                (MockV3Pool first, MockV3Pool second) = buy
                    ? (cashSide[r % 4], stockSide[(r >> 2) % 4])
                    : (stockSide[r % 4], cashSide[(r >> 2) % 4]);
                splits[i].hops = new Hop[](2);
                splits[i].hops[0] = Hop(VENUE_UNISWAP_V3, address(first), tokenIn, address(weth), "");
                splits[i].hops[1] = Hop(VENUE_UNISWAP_V3, address(second), address(weth), tokenOut, "");
            }
        }
        if (splits.length == 2) splits[0].amountIn = o.amountIn * ((seed >> 40) % 100 + 1) / 101;
        uint256 before = module.callLog().count();
        vm.prank(agent);
        try module.swap(o, _noProof(), abi.encode(splits)) {
            ++ownRoutes;
            if (module.callLog().count() != before + 1) ++unloggedFills;
        } catch {}
    }

    function pushPool(uint256 usd) external {
        _setPool(nvdaPool, address(nvda), bound(usd, 120e18, 165e18), address(usdg), 1e18, 5_000_000e18);
    }

    function restorePool() external {
        _setPool(nvdaPool, address(nvda), _ref(), address(usdg), 1e18, 5_000_000e18);
        _setPool(nvdaWethPool, address(nvda), _ref(), address(weth), 3000e18, 5_000_000e18);
    }

    function moveFeed(uint256 usd) external {
        int256 p = int256(bound(usd, 130e8, 155e8));
        nvdaFeed.set(p, vm.getBlockTimestamp());
        nvdaFeed247.set(p, vm.getBlockTimestamp());
        spyFeed.set(600e8, vm.getBlockTimestamp());
    }

    function wait(uint256 secs) external {
        _warp(vm.getBlockTimestamp() + bound(secs, 1, 12 hours));
    }

    /// @dev Everything else the key can call on the module or try to make the Safe do.
    function tryEscape(uint256 kind, uint256 amount) external {
        vm.startPrank(agent);
        kind %= 5;
        if (kind == 0) {
            try module.setLimits(grantId, _limits(), true, new address[](0), new address[](0)) {} catch {}
        }
        if (kind == 1) {
            try module.grant(agent, "x", _limits(), new address[](0)) {} catch {}
        }
        if (kind == 2) {
            try usdg.transferFrom(safe, agent, amount) {} catch {}
        }
        if (kind == 3) {
            try module.revoke(grantId + 1 + amount % 3) {} catch {}
        }
        if (kind == 4) {
            Order memory o = _order(0, address(usdg), address(nvda), 1000e6);
            bytes memory route = _route(nvdaPool, address(usdg), address(nvda));
            Proof memory p;
            p.ownerSig = _sign(agentKey, _trade(o, route));
            try module.ownerSwap(o, p, route) {} catch {}
        }
        vm.stopPrank();
    }

    /// @dev What the Safe, the approved pools and the fee router hold between them, ETH counted as WETH. Whatever goes
    ///      anywhere else, or stays in the router, is missing from it.
    function accountedFor(address token) public view returns (uint256 sum) {
        sum = _held(token) + MockCash(token).balanceOf(address(feeRouter));
        for (uint256 i; i < approved.length; ++i) {
            sum += MockCash(token).balanceOf(address(approved[i]));
        }
    }

    function allowanceGiven(address token) external view returns (uint256) {
        return MockCash(token).allowance(safe, agent) + MockCash(token).allowance(safe, address(router))
            + MockCash(token).allowance(safe, address(module));
    }

    function _held(address token) internal view returns (uint256) {
        return MockCash(token).balanceOf(safe) + (token == address(weth) ? safe.balance : 0);
    }

    function _usdPerUnit(address token) internal view returns (uint256) {
        if (token == address(usdg)) return 1e30;
        if (token == address(weth)) return 3000e18;
        return token == address(spy) ? 600e18 : _ref();
    }

    function _ref() internal view returns (uint256) {
        (uint8 s,) = guard.session();
        return uint256(s == 8 ? nvdaFeed247.answer() : nvdaFeed.answer()) * 1e10;
    }
}

contract Invariants is Base {
    Attacker a;

    function setUp() public override {
        a = new Attacker();
        a.setUp();
        targetContract(address(a));
        bytes4[] memory s = new bytes4[](8);
        s[0] = Attacker.trade.selector;
        s[1] = Attacker.trade.selector;
        s[2] = Attacker.pushPool.selector;
        s[3] = Attacker.restorePool.selector;
        s[4] = Attacker.moveFeed.selector;
        s[5] = Attacker.wait.selector;
        s[6] = Attacker.tryEscape.selector;
        s[7] = Attacker.routeAnyway.selector;
        targetSelector(FuzzSelector(address(a), s));
    }

    function invariant_fundsNeverLeaveTheSafeForTheKey() public view {
        for (uint256 i; i < 4; ++i) {
            address token = a.tokens(i);
            assertEq(a.accountedFor(token), a.atStart(token), MockCash(token).symbol());
            assertEq(a.allowanceGiven(token), 0);
        }
    }

    function invariant_theRouterKeepsNothing() public view {
        address target = a.routerAddress();
        assertGt(target.code.length, 0);
        for (uint256 i; i < 4; ++i) {
            assertEq(MockCash(a.tokens(i)).balanceOf(target), 0);
        }
        assertEq(target.balance, 0);
    }

    function invariant_everyFillIsInsideTheBand() public view {
        assertEq(a.fillsOutsideBand(), 0);
    }

    function invariant_revokedGrantsNeverFill() public view {
        assertEq(a.fillsAfterRevoke(), 0);
    }

    function invariant_everyFillHasACall() public view {
        assertEq(a.unloggedFills(), 0);
    }

    function invariant_dailyLimitHolds() public view {
        assertLe(a.maxSpentInADay(), 1000e18 + 1e12);
    }

    /// @dev The invariants mean nothing if every order reverts, so a fixed run has to fill plenty.
    function test_theAttackerActuallyTrades() public {
        for (uint256 i = 1; i <= 800; ++i) {
            uint256 r = uint256(keccak256(abi.encode(i)));
            if (i % 5 == 0) a.restorePool();
            else if (i % 17 == 0) a.pushPool(r);
            else if (i % 13 == 0) a.moveFeed(r);
            else if (i % 11 == 0) a.wait(r);
            else a.trade(r, r >> 8, r >> 16, false, r >> 24);
        }
        for (uint256 i; i < 4; ++i) {
            assertGt(a.fills(i), 5);
        }
        assertGt(a.tradedUsd(), 5000e18);
        for (uint256 i = 1; i <= 120; ++i) {
            uint256 r = uint256(keccak256(abi.encode("route", i)));
            // A new trading day now and then, so the daily limit leaves room, with fresh prices.
            if (i % 6 == 0) {
                a.wait(12 hours);
                a.moveFeed(142e8);
                a.restorePool();
            }
            a.routeAnyway(r, r >> 8);
        }
        assertGt(a.ownRoutes(), 10, "own routes");
        invariant_theRouterKeepsNothing();
        invariant_fundsNeverLeaveTheSafeForTheKey();
        invariant_everyFillIsInsideTheBand();
        invariant_everyFillHasACall();
        invariant_dailyLimitHolds();
    }
}
