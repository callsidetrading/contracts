// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {AccountFactory} from "../../src/AccountFactory.sol";
import {AgentRegistry} from "../../src/AgentRegistry.sol";
import {FeeRouter} from "../../src/FeeRouter.sol";
import {Limits, Order, PolicyModule, Proof} from "../../src/PolicyModule.sol";
import {PriceGuard} from "../../src/PriceGuard.sol";
import {RouteQuoter} from "../../src/RouteQuoter.sol";
import {SessionCalendar} from "../../src/SessionCalendar.sol";
import {Split, SwapRouter} from "../../src/SwapRouter.sol";
import {UniverseRegistry} from "../../src/UniverseRegistry.sol";
import {
    Hop,
    VENUE_METRIC,
    VENUE_RAMSES,
    VENUE_SLIPSTREAM,
    VENUE_UNISWAP_V3,
    VENUE_UNISWAP_V4
} from "../../src/VenueSwapper.sol";
import {IAgentRegistry} from "../../src/interfaces/ICallside.sol";
import {
    IBeacon,
    IPoolManager,
    ISafeProxyFactory,
    IStockToken,
    IWebAuthnSignerFactory,
    PoolKey
} from "../../src/interfaces/IExternal.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Test, console} from "forge-std/Test.sol";

/// @dev Runs against the live state of Robinhood Chain: real NVDA, real feeds, one real pool per venue, real Safe.
///      The public RPC keeps only a few minutes of state, so the fork always starts at the latest block.
///      FOUNDRY_PROFILE=fork forge test --threads 1
contract ForkTest is Test {
    address constant NVDA = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
    address constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
    address constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73;
    address constant BEACON = 0xe10b6f6B275de231345c20D14Ab812db62151b00;
    address constant NVDA_FEED = 0x379EC4f7C378F34a1B47E4F3cbeBCbAC3E8E9F15;
    address constant NVDA_FEED_247 = 0x321A36e441DfBadA01Aa6f9884F14a344E133D1F;
    address constant ETH_FEED = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address constant USDG_FEED = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    IPoolManager constant POOL_MANAGER = IPoolManager(0x8366a39CC670B4001A1121B8F6A443A643e40951);

    uint256 agentKey = uint256(keccak256("callside fork agent"));
    address agent = vm.addr(agentKey);
    address admin = makeAddr("callside fork admin");

    UniverseRegistry registry;
    PriceGuard guard;
    SwapRouter router;
    RouteQuoter quoter;
    PolicyModule module;
    address safe;
    uint256 grantId;
    uint256 nonce;

    function setUp() public {
        vm.createSelectFork(vm.envOr("FORK_RPC", string("https://rpc.mainnet.chain.robinhood.com")));
        address[] memory curators = new address[](3);
        (curators[0], curators[1], curators[2]) =
        (admin, makeAddr("callside fork curator"), makeAddr("callside fork curator 2"));
        SessionCalendar calendar = new SessionCalendar(admin);
        registry = new UniverseRegistry(curators, admin, 1 days);
        guard = new PriceGuard(calendar, registry);
        AgentRegistry agents = new AgentRegistry(admin, address(0));
        FeeRouter fees = new FeeRouter(admin, IERC20(USDG), agents, admin, admin, admin, admin);
        router = new SwapRouter(registry, POOL_MANAGER, WETH, address(fees));
        quoter = new RouteQuoter(POOL_MANAGER, WETH);
        module =
            new PolicyModule(registry, guard, router, IAgentRegistry(address(agents)), address(fees), WETH);
        AccountFactory factory = new AccountFactory(
            ISafeProxyFactory(0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67),
            0x29fcB43b46531BcA003ddC8FCB67FFE91900C762,
            0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99,
            IWebAuthnSignerFactory(0x1d31F259eE307358a26dFb23EB365939E8641195),
            address(module)
        );
        vm.startPrank(admin);
        for (uint256 y = 2026; y < 2031; ++y) {
            calendar.publishYear(y);
        }
        fees.setModule(address(module), true);
        vm.stopPrank();
        registry.bootstrap(_genesis());

        safe = factory.createWithWallet(admin, 0);
        Limits memory l =
            Limits(1000e18, 10_000e18, 10_000, 200, 15, uint40(vm.getBlockTimestamp() + 1 days), false);
        vm.prank(safe);
        grantId = module.grant(agent, "fork", l, new address[](0));
        deal(USDG, safe, 5000e6);
        deal(WETH, safe, 1 ether);
    }

    function _genesis() internal view returns (bytes[] memory c) {
        c = new bytes[](16);
        c[0] = abi.encodeCall(registry.setIssuer, (BEACON, IBeacon(BEACON).implementation()));
        c[1] = abi.encodeCall(registry.setCash, (USDG, USDG_FEED, 6));
        c[2] = abi.encodeCall(registry.setCash, (WETH, ETH_FEED, 18));
        c[3] = abi.encodeCall(registry.setToken, (NVDA, true, 15, NVDA_FEED, NVDA_FEED_247));
        c[4] = abi.encodeCall(registry.setBand, (1, 75));
        c[5] = abi.encodeCall(registry.setBand, (2, 150));
        c[6] = abi.encodeCall(registry.setBand, (4, 150));
        c[7] = abi.encodeCall(registry.setBand, (8, 300));
        c[8] = abi.encodeCall(registry.setFeedSlack, (50));
        c[9] = abi.encodeCall(registry.setFee, (10));
        Hop[6] memory hops = _hops();
        for (uint256 i; i < 6; ++i) {
            c[10 + i] = abi.encodeCall(registry.setPool, (hops[i].venue, router.hopId(hops[i]), true));
        }
    }

    function _hops() internal pure returns (Hop[6] memory h) {
        h[0] = Hop(VENUE_UNISWAP_V3, 0xd4EB21209C4D6093f80B5b84f5C45cc093EA14a3, USDG, NVDA, "");
        h[1] = Hop(VENUE_SLIPSTREAM, 0xA1513DA56f71b83D98124D645828A14a191b8010, USDG, NVDA, "");
        h[2] = Hop(VENUE_RAMSES, 0xdac1904D823F7d6bcAaF431ceEe40c934fEd321b, USDG, NVDA, "");
        h[3] = Hop(VENUE_METRIC, 0xBc6426CdBCE142dfbff33303dc0923509f61eedc, USDG, NVDA, "");
        h[4] = Hop(
            VENUE_UNISWAP_V4, address(0), USDG, NVDA, abi.encode(PoolKey(USDG, NVDA, 3000, 60, address(0)))
        );
        h[5] = Hop(
            VENUE_UNISWAP_V4,
            address(0),
            WETH,
            NVDA,
            abi.encode(PoolKey(address(0), NVDA, 500, 10, address(0)))
        );
    }

    function _swap(Hop memory hop, uint256 amountIn) internal returns (uint256) {
        Split[] memory s = new Split[](1);
        s[0].hops = new Hop[](1);
        s[0].hops[0] = hop;
        Order memory o = Order(
            grantId, safe, hop.tokenIn, hop.tokenOut, amountIn, 0, 0, ++nonce, vm.getBlockTimestamp() + 60
        );
        Proof memory p;
        vm.prank(agent);
        return module.swap(o, p, abi.encode(s));
    }

    function _roundTrip(uint256 i) internal {
        Hop memory hop = _hops()[i];
        uint256 amountIn = hop.tokenIn == USDG ? 20e6 : 0.008 ether;
        Hop[] memory path = new Hop[](1);
        path[0] = hop;
        uint256 quoted = quoter.quote(path, amountIn - amountIn * 10 / 10_000);
        uint256 gasBefore = gasleft();
        uint256 got = _swap(hop, amountIn);
        console.log("venue", hop.venue, "gas", gasBefore - gasleft());
        assertEq(got, quoted, "quote");
        assertEq(IERC20(NVDA).balanceOf(safe), got);

        (hop.tokenIn, hop.tokenOut) = (hop.tokenOut, hop.tokenIn);
        uint256 back = _swap(hop, got);
        assertGt(back, amountIn * 97 / 100);
        assertEq(IERC20(NVDA).balanceOf(safe), 0);
        assertEq(address(router).balance, 0);
    }

    function test_uniswapV3() public {
        _roundTrip(0);
    }

    function test_slipstream() public {
        _roundTrip(1);
    }

    function test_ramses() public {
        _roundTrip(2);
    }

    function test_metricExecutionOrConfirmedPause() public {
        Hop[6] memory hops = _hops();
        Hop[][] memory paths = new Hop[][](2);
        uint256[] memory amounts = new uint256[](2);
        for (uint256 i; i < 2; ++i) {
            paths[i] = new Hop[](1);
            paths[i][0] = i == 0 ? hops[3] : hops[0];
            amounts[i] = 20e6 - 20e6 * 10 / 10_000;
        }
        uint256[] memory quotes = quoter.quoteMany(paths, amounts);
        if (quotes[0] != 0) {
            _roundTrip(3);
            return;
        }

        // A zero quote alone could also mean a broken integration.
        vm.expectRevert(bytes4(keccak256("PoolPaused()")));
        _swap(hops[3], 20e6);
        assertEq(IERC20(USDG).balanceOf(safe), 5000e6);
        assertGt(quotes[1], 0);
        console.log("Metric paused. Testing a new Uniswap v3 order.");
        _roundTrip(0);
    }

    function test_uniswapV4() public {
        _roundTrip(4);
    }

    function test_uniswapV4NativeEth() public {
        _roundTrip(5);
    }

    function test_realTokenMatchesWhatTheGuardExpects() public view {
        assertFalse(IStockToken(NVDA).paused());
        assertFalse(IStockToken(NVDA).oraclePaused());
        assertGt(IStockToken(NVDA).effectiveAt(), 0);
        assertEq(IBeacon(BEACON).implementation(), registry.approvedImplementation());
    }

    /// @dev Switches the real issuer's token pause on with its storage slot and checks the module refuses.
    function test_realIssuerPause() public {
        bytes32 slot =
            bytes32(uint256(0x8d25ea8ee309999a79f0af498fbab0e424669497170669bd9e93b81a62babc00) + 1);
        vm.store(NVDA, slot, bytes32(uint256(1)));
        assertTrue(IStockToken(NVDA).paused());
        Hop memory hop = _hops()[0];
        Split[] memory s = new Split[](1);
        s[0].hops = new Hop[](1);
        s[0].hops[0] = hop;
        Order memory o = Order(grantId, safe, USDG, NVDA, 20e6, 0, 0, ++nonce, vm.getBlockTimestamp() + 60);
        Proof memory p;
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(PriceGuard.IssuerPaused.selector, NVDA));
        module.swap(o, p, abi.encode(s));
    }
}
