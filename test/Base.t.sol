// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {BeaconProxy} from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Test} from "forge-std/Test.sol";

import {AccountFactory} from "../src/AccountFactory.sol";
import {AgentRegistry} from "../src/AgentRegistry.sol";
import {CallLog} from "../src/CallLog.sol";
import {FeeRouter} from "../src/FeeRouter.sol";
import {Limits, Order, PolicyModule, Proof} from "../src/PolicyModule.sol";
import {PriceGuard, SignedRef} from "../src/PriceGuard.sol";
import {SessionCalendar} from "../src/SessionCalendar.sol";
import {Split, SwapRouter} from "../src/SwapRouter.sol";
import {UniverseRegistry} from "../src/UniverseRegistry.sol";
import {Hop, VENUE_UNISWAP_V3} from "../src/VenueSwapper.sol";
import {IAgentRegistry} from "../src/interfaces/ICallside.sol";
import {IPoolManager, ISafeProxyFactory, IWebAuthnSignerFactory} from "../src/interfaces/IExternal.sol";
import {MockCash, MockFeed, MockIssuer, MockStockToken, MockV3Pool, MockWETH} from "./mocks/Mocks.sol";

abstract contract Base is Test {
    uint256 constant WEEKDAY = 1_797_433_200; // 2026-12-16 15:00 UTC, 10:00 in New York
    uint256 constant SATURDAY = 1_797_692_400; // 2026-12-19 15:00 UTC
    uint8 constant ALL_OPEN = 7;

    address curatorA = makeAddr("curator a");
    address curatorB = makeAddr("curator b");
    address curatorC = makeAddr("curator c");
    address guardian = makeAddr("guardian");
    address admin = makeAddr("admin");
    address operations = makeAddr("operations");
    address treasury = makeAddr("treasury");
    address keeper = makeAddr("keeper");
    address reserveA = makeAddr("reserveA");
    address reserveB = makeAddr("reserveB");

    uint256 ownerKey = uint256(keccak256("owner"));
    uint256 agentKey = uint256(keccak256("agent"));
    uint256 refKey = uint256(keccak256("ref signer"));
    address owner = vm.addr(ownerKey);
    address agent = vm.addr(agentKey);
    address refSigner = vm.addr(refKey);

    MockIssuer issuer;
    UpgradeableBeacon beacon;
    MockStockToken nvda;
    MockStockToken spy;
    MockStockToken thin;
    MockCash usdg;
    MockWETH weth;
    MockFeed nvdaFeed;
    MockFeed nvdaFeed247;
    MockFeed spyFeed;
    MockFeed ethFeed;
    MockFeed usdgFeed;
    MockV3Pool nvdaPool;
    MockV3Pool spyPool;
    MockV3Pool thinPool;
    MockV3Pool nvdaWethPool;
    MockV3Pool wethPool;

    SessionCalendar calendar;
    UniverseRegistry registry;
    PriceGuard guard;
    SwapRouter router;
    AgentRegistry agents;
    FeeRouter feeRouter;
    PolicyModule module;
    AccountFactory factory;
    address safe;
    uint256 nonce;

    function setUp() public virtual {
        vm.warp(WEEKDAY);
        _deployMarket();
        _deployCallside();
        safe = factory.createWithWallet(owner, 0);
        usdg.mint(safe, 10_000e6);
    }

    function _deployMarket() internal {
        issuer = new MockIssuer();
        beacon = new UpgradeableBeacon(address(new MockStockToken(issuer)), address(this));
        nvda = _stock("NVDA");
        spy = _stock("SPY");
        thin = _stock("THIN");
        usdg = new MockCash("Global Dollar", "USDG", 6);
        weth = new MockWETH();

        nvdaFeed = _feed(142e8);
        nvdaFeed247 = _feed(142e8);
        spyFeed = _feed(600e8);
        ethFeed = _feed(3000e8);
        usdgFeed = _feed(1e8);

        nvdaPool = _pool(address(nvda), 142e18, address(usdg), 1e18, 500, 5_000_000e18);
        spyPool = _pool(address(spy), 600e18, address(usdg), 1e18, 500, 5_000_000e18);
        thinPool = _pool(address(thin), 20e18, address(usdg), 1e18, 3000, 500_000e18);
        nvdaWethPool = _pool(address(nvda), 142e18, address(weth), 3000e18, 500, 5_000_000e18);
        wethPool = _pool(address(weth), 3000e18, address(usdg), 1e18, 500, 50_000_000e18);
    }

    function _newAgentRegistry() internal virtual returns (AgentRegistry) {
        return new AgentRegistry(admin, address(0));
    }

    function _deployCallside() internal {
        calendar = new SessionCalendar(admin);
        address[] memory curators = new address[](3);
        (curators[0], curators[1], curators[2]) = (curatorA, curatorB, curatorC);
        registry = new UniverseRegistry(curators, guardian, 1 days);
        guard = new PriceGuard(calendar, registry);
        agents = _newAgentRegistry();
        feeRouter =
            new FeeRouter(admin, IERC20(address(usdg)), agents, operations, treasury, reserveA, reserveB);
        router = new SwapRouter(registry, IPoolManager(address(0xdead)), address(weth), address(feeRouter));
        module = new PolicyModule(
            registry, guard, router, IAgentRegistry(address(agents)), address(feeRouter), address(weth)
        );
        factory = new AccountFactory(
            ISafeProxyFactory(_safeBuild("SafeProxyFactory")),
            _safeBuild("SafeL2"),
            _safeBuild("CompatibilityFallbackHandler"),
            IWebAuthnSignerFactory(_safeBuild("SafeWebAuthnSignerFactory")),
            address(module)
        );

        vm.startPrank(admin);
        calendar.publishYear(2026);
        calendar.publishYear(2027);
        uint256[] memory closed = new uint256[](2);
        closed[0] = 20_812; // 2026-12-25
        closed[1] = 20_819; // 2027-01-01
        calendar.setDays(closed, SessionCalendar.DayKind.Closed);
        uint256[] memory early = new uint256[](1);
        early[0] = 20_811; // 2026-12-24
        calendar.setDays(early, SessionCalendar.DayKind.Early);
        feeRouter.setModule(address(module), true);
        feeRouter.setConversion(router, guard, keeper);
        vm.stopPrank();

        registry.bootstrap(_genesis());
    }

    /// @dev Deploys Safe's published build, the same bytecode that is live on Robinhood Chain.
    function _safeBuild(string memory name) internal returns (address at) {
        bytes memory code = vm.parseJsonBytes(vm.readFile("test/vectors/safe.json"), string.concat(".", name));
        assembly ("memory-safe") {
            at := create(0, add(code, 32), mload(code))
        }
        require(at != address(0), name);
    }

    function _genesis() internal view returns (bytes[] memory c) {
        c = new bytes[](19);
        c[0] = abi.encodeCall(registry.setIssuer, (address(beacon), beacon.implementation()));
        c[1] = abi.encodeCall(registry.setCash, (address(usdg), address(usdgFeed), 6));
        c[2] = abi.encodeCall(registry.setCash, (address(weth), address(ethFeed), 18));
        c[3] = abi.encodeCall(
            registry.setToken, (address(nvda), true, 15, address(nvdaFeed), address(nvdaFeed247))
        );
        c[4] = abi.encodeCall(registry.setToken, (address(spy), true, 7, address(spyFeed), address(0)));
        c[5] = abi.encodeCall(registry.setToken, (address(thin), true, 7, address(0), address(0)));
        c[6] = _allow(nvdaPool);
        c[7] = _allow(spyPool);
        c[8] = _allow(thinPool);
        c[9] = _allow(nvdaWethPool);
        c[10] = _allow(wethPool);
        c[11] = abi.encodeCall(registry.setBand, (1, 75));
        c[12] = abi.encodeCall(registry.setBand, (2, 150));
        c[13] = abi.encodeCall(registry.setBand, (4, 150));
        c[14] = abi.encodeCall(registry.setBand, (8, 300));
        c[15] = abi.encodeCall(registry.setFeedSlack, (50));
        c[16] = abi.encodeCall(registry.setFee, (10));
        c[17] = abi.encodeCall(registry.setAccountCap, (25_000e18));
        c[18] = abi.encodeCall(registry.setRefSigner, (refSigner));
    }

    /// @dev Moves time and lets the cash feeds tick, as they do around the clock.
    function _warp(uint256 ts) internal {
        vm.warp(ts);
        ethFeed.set(3000e8, ts);
        usdgFeed.set(1e8, ts);
    }

    function _allow(MockV3Pool pool) internal view returns (bytes memory) {
        return
            abi.encodeCall(
                registry.setPool, (VENUE_UNISWAP_V3, bytes32(uint256(uint160(address(pool)))), true)
            );
    }

    function _change(bytes memory call) internal {
        bytes[] memory calls = new bytes[](1);
        calls[0] = call;
        uint256 n = registry.nonce();
        vm.prank(curatorA);
        registry.propose(calls, "test");
        uint256 t = vm.getBlockTimestamp();
        vm.warp(t + 1 days);
        vm.prank(curatorB);
        registry.execute(calls, n);
        vm.warp(t);
    }

    function _stock(string memory symbol) internal returns (MockStockToken) {
        bytes memory init = abi.encodeCall(MockStockToken.initialize, (symbol, symbol));
        return MockStockToken(address(new BeaconProxy(address(beacon), init)));
    }

    function _feed(int256 price) internal returns (MockFeed f) {
        f = new MockFeed();
        f.set(price, vm.getBlockTimestamp());
    }

    /// @param depthUsd Value of each side of a full-range position at the starting price.
    function _pool(address a, uint256 usdA, address b, uint256 usdB, uint24 fee, uint256 depthUsd)
        internal
        returns (MockV3Pool pool)
    {
        pool = new MockV3Pool(a, b, fee);
        _setPool(pool, a, usdA, b, usdB, depthUsd);
        _fund(a, address(pool), depthUsd * 1e18 / usdA);
        _fund(b, address(pool), depthUsd * 10 ** MockCash(b).decimals() / usdB);
    }

    function _setPool(MockV3Pool pool, address a, uint256 usdA, address b, uint256 usdB, uint256 depthUsd)
        internal
    {
        uint256 amountA = depthUsd * 1e18 / usdA;
        uint256 amountB = depthUsd * 10 ** MockCash(b).decimals() / usdB;
        (uint256 r0, uint256 r1) = a < b ? (amountA, amountB) : (amountB, amountA);
        pool.set(uint160(Math.sqrt(Math.mulDiv(r1, 1 << 192, r0))), uint128(Math.sqrt(r0 * r1)));
    }

    function _fund(address token, address to, uint256 amount) internal {
        if (token == address(weth)) deal(token, to, amount);
        else MockCash(token).mint(to, amount);
    }

    function _limits() internal view returns (Limits memory) {
        return Limits({
            maxTradeUsd: 250e18,
            maxDayUsd: 1000e18,
            maxTokenBps: 2500,
            maxSlippageBps: 200,
            sessions: ALL_OPEN,
            expiry: uint40(vm.getBlockTimestamp() + 30 days),
            approveEach: false
        });
    }

    function _grant(Limits memory l) internal returns (uint256) {
        return _grantTo(safe, agent, l);
    }

    function _grantTo(address account, address executor, Limits memory l) internal returns (uint256) {
        vm.prank(account);
        return module.grant(executor, bytes32("assistant"), l, new address[](0));
    }

    function _order(uint256 grantId, address tokenIn, address tokenOut, uint256 amountIn)
        internal
        returns (Order memory)
    {
        return Order({
            grantId: grantId,
            safe: safe,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            amountIn: amountIn,
            minOut: 0,
            thesisHash: keccak256("because"),
            nonce: ++nonce,
            deadline: vm.getBlockTimestamp() + 60
        });
    }

    function _noProof() internal pure returns (Proof memory p) {}

    function _route(MockV3Pool pool, address tokenIn, address tokenOut) internal pure returns (bytes memory) {
        Split[] memory splits = new Split[](1);
        splits[0].hops = new Hop[](1);
        splits[0].hops[0] = Hop(VENUE_UNISWAP_V3, address(pool), tokenIn, tokenOut, "");
        return abi.encode(splits);
    }

    function _buy(uint256 grantId, uint256 usd) internal returns (uint256) {
        Order memory o = _order(grantId, address(usdg), address(nvda), usd * 1e6);
        vm.prank(agent);
        return module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
    }

    function _sell(uint256 grantId, uint256 amount) internal returns (uint256) {
        Order memory o = _order(grantId, address(nvda), address(usdg), amount);
        vm.prank(agent);
        return module.swap(o, _noProof(), _route(nvdaPool, o.tokenIn, o.tokenOut));
    }

    function _execution(bytes32 orderHash, bytes memory route) internal view returns (bytes32) {
        return _execution(orderHash, route, bytes32(0), address(0));
    }

    function _execution(bytes32 orderHash, bytes memory route, bytes32 ref, address submitter)
        internal
        view
        returns (bytes32)
    {
        bytes32 execution = keccak256(
            abi.encode(
                keccak256("Execution(bytes32 order,bytes32 route,bytes32 ref,address submitter)"),
                orderHash,
                keccak256(route),
                ref,
                submitter
            )
        );
        return keccak256(abi.encodePacked(hex"1901", _domain(), execution));
    }

    /// @dev What an owner signs: the order and the route it takes.
    function _trade(Order memory o, bytes memory route) internal view returns (bytes32) {
        bytes32 order = keccak256(
            abi.encode(
                module.ORDER_TYPEHASH(),
                o.grantId,
                o.safe,
                o.tokenIn,
                o.tokenOut,
                o.amountIn,
                o.minOut,
                o.thesisHash,
                o.nonce,
                o.deadline
            )
        );
        bytes32 trade = keccak256(
            abi.encode(
                keccak256(
                    "Trade(Order order,bytes32 route)Order(uint256 grantId,address safe,address tokenIn,address tokenOut,uint256 amountIn,uint256 minOut,bytes32 thesisHash,uint256 nonce,uint256 deadline)"
                ),
                order,
                keccak256(route)
            )
        );
        return keccak256(abi.encodePacked(hex"1901", _domain(), trade));
    }

    function _domain() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256("Callside"),
                keccak256("2"),
                block.chainid,
                address(module)
            )
        );
    }

    function _refHash(SignedRef memory r) internal pure returns (bytes32) {
        return keccak256(abi.encode(r.token, r.price, r.at));
    }

    function _sign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function _signedRef(address token, uint256 price, uint256 at) internal view returns (SignedRef memory) {
        return SignedRef(token, price, at, _sign(refKey, guard.signedRefDigest(token, price, at)));
    }
}
