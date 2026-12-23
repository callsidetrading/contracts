// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {RouteQuoter} from "../src/RouteQuoter.sol";
import {Split, SwapRouter} from "../src/SwapRouter.sol";
import {Hop, VENUE_METRIC, VENUE_UNISWAP_V3, VENUE_UNISWAP_V4, VenueSwapper} from "../src/VenueSwapper.sol";
import {IMetricPool, IPoolManager, PoolKey} from "../src/interfaces/IExternal.sol";
import {Base} from "./Base.t.sol";
import {MockPoolManager, MockV3Pool, ShallowV3Pool} from "./mocks/Mocks.sol";

contract EndlessPool {
    address public token0;

    function swap(address, bool, int256, uint160, bytes calldata) external pure returns (int256, int256) {
        while (true) {}
        return (0, 0);
    }
}

contract SwapRouterTest is Base {
    address to = makeAddr("to");

    function _swap(uint256 amount, bytes memory route) internal returns (uint256) {
        usdg.mint(address(router), amount);
        return router.swap(address(usdg), address(nvda), amount, to, route);
    }

    function test_strayTokensNeitherBlockNorPaySwaps() public {
        usdg.mint(address(router), 77);
        nvda.mint(address(router), 5);
        _swap(100e6, _route(nvdaPool, address(usdg), address(nvda)));
        assertEq(usdg.balanceOf(address(router)), 77);
        assertEq(nvda.balanceOf(address(router)), 5);
    }

    function test_unknownPoolIsRefused() public {
        MockV3Pool evil = _pool(address(nvda), 142e18, address(usdg), 1e18, 500, 1e24);
        usdg.mint(address(router), 1e6);
        vm.expectPartialRevert(SwapRouter.PoolNotAllowed.selector);
        router.swap(address(usdg), address(nvda), 1e6, to, _route(evil, address(usdg), address(nvda)));
    }

    function test_callbackOnlyFromTheActivePool() public {
        usdg.mint(address(router), 1e6);
        vm.expectRevert(VenueSwapper.UnexpectedCallback.selector);
        router.uniswapV3SwapCallback(1e6, 0, "");
        vm.expectRevert(VenueSwapper.UnexpectedCallback.selector);
        router.metricOmmSwapCallback(1e6, 0, "");
        vm.expectRevert(VenueSwapper.UnexpectedCallback.selector);
        router.unlockCallback("");
        (bool ok,) = address(router).call{value: 1}("");
        assertFalse(ok);
    }

    /// @dev Whichever hop runs dry, the swap fails. Otherwise the rest would sit here for the next caller to take.
    function test_aPoolThatRunsDryFailsTheSwap() public {
        MockV3Pool one = MockV3Pool(address(new ShallowV3Pool(address(nvda), uint256(1e30) / 142, 99e6)));
        MockV3Pool two =
            MockV3Pool(address(new ShallowV3Pool(address(nvda), uint256(3000e18) / 142, 0.033 ether)));
        nvda.mint(address(one), 10e18);
        nvda.mint(address(two), 10e18);
        _change(_allow(one));
        _change(_allow(two));
        usdg.mint(address(router), 100e6);

        vm.expectRevert(abi.encodeWithSelector(SwapRouter.Unfilled.selector, 1e6));
        router.swap(address(usdg), address(nvda), 100e6, to, _route(one, address(usdg), address(nvda)));

        Split[] memory s = new Split[](1);
        s[0].hops = new Hop[](2);
        s[0].hops[0] = Hop(VENUE_UNISWAP_V3, address(wethPool), address(usdg), address(weth), "");
        s[0].hops[1] = Hop(VENUE_UNISWAP_V3, address(two), address(weth), address(nvda), "");
        vm.expectPartialRevert(SwapRouter.Unfilled.selector);
        router.swap(address(usdg), address(nvda), 100e6, to, abi.encode(s));
    }

    function test_badRoutes() public {
        usdg.mint(address(router), 10e6);
        Split[] memory s = new Split[](0);
        _expectBad(s);
        s = new Split[](5);
        _expectBad(s);
        s = new Split[](1);
        _expectBad(s);
        s[0].hops = new Hop[](1);
        s[0].hops[0] = Hop(VENUE_UNISWAP_V3, address(nvdaWethPool), address(weth), address(nvda), "");
        _expectBad(s);
        s = new Split[](2);
        s[0].amountIn = 11e6;
        s[0].hops = new Hop[](1);
        s[0].hops[0] = Hop(VENUE_UNISWAP_V3, address(nvdaPool), address(usdg), address(nvda), "");
        s[1].hops = s[0].hops;
        _expectBad(s);

        Hop memory toEth = Hop(VENUE_UNISWAP_V3, address(wethPool), address(usdg), address(weth), "");
        Hop memory toCash = Hop(VENUE_UNISWAP_V3, address(wethPool), address(weth), address(usdg), "");
        Hop memory toStock = s[0].hops[0];
        s = new Split[](1);
        s[0].hops = new Hop[](1);
        s[0].hops[0] = toEth;
        _expectBad(s);
        s[0].hops = new Hop[](2);
        (s[0].hops[0], s[0].hops[1]) = (toEth, toStock);
        _expectBad(s);
        s[0].hops = new Hop[](3);
        (s[0].hops[0], s[0].hops[1], s[0].hops[2]) = (toEth, toCash, toStock);
        _expectBad(s);
    }

    function _expectBad(Split[] memory s) internal {
        vm.expectRevert(SwapRouter.BadRoute.selector);
        router.swap(address(usdg), address(nvda), 10e6, to, abi.encode(s));
    }

    /// @dev Live pools have thousands of initialised ticks, so a large enough quote never finishes.
    function test_aRunawayQuoteLeavesGasForTheRest() public {
        RouteQuoter quoter = new RouteQuoter(IPoolManager(address(0xdead)), address(weth));
        Hop[][] memory paths = new Hop[][](3);
        uint256[] memory amounts = new uint256[](3);
        for (uint256 i; i < 3; ++i) {
            address pool = i == 0 ? address(new EndlessPool()) : address(nvdaPool);
            paths[i] = new Hop[](1);
            paths[i][0] = Hop(VENUE_UNISWAP_V3, pool, address(usdg), address(nvda), "");
            amounts[i] = 250e6;
        }
        uint256[] memory out = quoter.quoteMany{gas: 10_000_000}(paths, amounts);
        assertEq(out[0], 0);
        assertGt(out[1], 0);
        assertEq(out[1], out[2]);
    }

    function test_pausedMetricDoesNotSuppressAnAlternativeQuote() public {
        RouteQuoter quoter = new RouteQuoter(IPoolManager(address(0xdead)), address(weth));
        address metric = makeAddr("metric");
        vm.mockCall(
            metric,
            abi.encodeCall(IMetricPool.getImmutables, ()),
            abi.encode(address(1), address(nvda), address(usdg))
        );
        vm.mockCallRevert(
            metric, abi.encodePacked(IMetricPool.swap.selector), abi.encodeWithSignature("PoolPaused()")
        );
        Hop[][] memory paths = new Hop[][](2);
        paths[0] = new Hop[](1);
        paths[0][0] = Hop(VENUE_METRIC, metric, address(usdg), address(nvda), "");
        paths[1] = new Hop[](1);
        paths[1][0] = Hop(VENUE_UNISWAP_V3, address(nvdaPool), address(usdg), address(nvda), "");
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = amounts[1] = 20e6;
        uint256 healthy = quoter.quote(paths[1], amounts[1]);
        assertGt(healthy, 0);
        vm.expectCall(metric, abi.encodePacked(IMetricPool.swap.selector));
        uint256[] memory out = quoter.quoteMany(paths, amounts);
        assertEq(out[0], 0);
        assertEq(out[1], healthy);
    }

    function test_quoterMatchesTheSwap() public {
        RouteQuoter quoter = new RouteQuoter(IPoolManager(address(0xdead)), address(weth));
        Hop[] memory hops = new Hop[](2);
        hops[0] = Hop(VENUE_UNISWAP_V3, address(wethPool), address(usdg), address(weth), "");
        hops[1] = Hop(VENUE_UNISWAP_V3, address(nvdaWethPool), address(weth), address(nvda), "");
        uint256 quoted = quoter.quote(hops, 250e6);

        Split[] memory s = new Split[](1);
        s[0].hops = hops;
        uint256 feePips = _swap(250e6, abi.encode(s));
        assertEq(nvda.balanceOf(to), quoted);
        assertEq(feePips, 1000);
    }

    function test_quoteOfABrokenPoolIsZero() public {
        RouteQuoter quoter = new RouteQuoter(IPoolManager(address(0xdead)), address(weth));
        Hop[] memory hops = new Hop[](1);
        hops[0] = Hop(VENUE_UNISWAP_V3, makeAddr("nothing"), address(usdg), address(nvda), "");
        assertEq(quoter.quote(hops, 1e6), 0);
    }
}

contract UniswapV4Test is Base {
    address to = makeAddr("to");
    MockPoolManager manager = new MockPoolManager();
    PoolKey ethUsdg;
    PoolKey ethNvda;

    function setUp() public override {
        super.setUp();
        router = new SwapRouter(registry, IPoolManager(address(manager)), address(weth), address(feeRouter));
        ethUsdg = PoolKey(address(0), address(usdg), 500, 10, address(0));
        ethNvda = PoolKey(address(0), address(nvda), 0x800000, 10, address(0)); // a pool with a dynamic fee
        manager.set(ethUsdg, 1e18, 3000e6, 500);
        manager.set(ethNvda, 142e18, 3000e18, 700);
        _change(abi.encodeCall(registry.setPool, (VENUE_UNISWAP_V4, keccak256(abi.encode(ethUsdg)), true)));
        _change(abi.encodeCall(registry.setPool, (VENUE_UNISWAP_V4, keccak256(abi.encode(ethNvda)), true)));
        vm.deal(address(manager), 10 ether);
        nvda.mint(address(manager), 10e18);
        usdg.mint(address(router), 300e6);
    }

    function _hop(PoolKey memory key, address tokenIn, address tokenOut) internal pure returns (Hop memory) {
        return Hop(VENUE_UNISWAP_V4, address(0), tokenIn, tokenOut, abi.encode(key));
    }

    function test_buyThroughEthAndSellForWeth() public {
        RouteQuoter quoter = new RouteQuoter(IPoolManager(address(manager)), address(weth));
        Split[] memory s = new Split[](1);
        s[0].hops = new Hop[](2);
        s[0].hops[0] = _hop(ethUsdg, address(usdg), address(weth));
        s[0].hops[1] = _hop(ethNvda, address(weth), address(nvda));
        uint256 quoted = quoter.quote(s[0].hops, 300e6);
        assertEq(router.swap(address(usdg), address(nvda), 300e6, to, abi.encode(s)), 1200);
        assertEq(nvda.balanceOf(to), quoted);
        assertApproxEqRel(quoted, uint256(300e18) / 142, 0.0013e18);

        nvda.mint(address(router), 1e18);
        s[0].hops = new Hop[](1);
        s[0].hops[0] = _hop(ethNvda, address(nvda), address(weth));
        assertEq(router.swap(address(nvda), address(weth), 1e18, to, abi.encode(s)), 700);
        assertApproxEqRel(weth.balanceOf(to), uint256(142e18) / 3000, 0.0008e18);
        assertEq(usdg.balanceOf(address(router)) + nvda.balanceOf(address(router)), 0);
        assertEq(weth.balanceOf(address(router)) + address(router).balance, 0);
    }

    /// @dev The hook is part of the key, so a pool with the same tokens and fee can still be a different one.
    function test_onlyTheApprovedPoolAndOnlyItsTokens() public {
        Split[] memory s = new Split[](1);
        s[0].hops = new Hop[](1);
        s[0].hops[0] = _hop(ethUsdg, address(usdg), address(nvda));
        vm.expectRevert(VenueSwapper.PoolMismatch.selector);
        router.swap(address(usdg), address(nvda), 300e6, to, abi.encode(s));

        ethUsdg.hooks = address(this);
        s[0].hops[0] = _hop(ethUsdg, address(usdg), address(weth));
        vm.expectRevert(
            abi.encodeWithSelector(
                SwapRouter.PoolNotAllowed.selector, VENUE_UNISWAP_V4, keccak256(abi.encode(ethUsdg))
            )
        );
        router.swap(address(usdg), address(weth), 300e6, to, abi.encode(s));
    }
}
