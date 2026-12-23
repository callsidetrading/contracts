// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CallLog} from "./CallLog.sol";
import {FeeRouter} from "./FeeRouter.sol";
import {PriceGuard, SignedRef} from "./PriceGuard.sol";
import {SwapRouter} from "./SwapRouter.sol";
import {TrialRegistry} from "./TrialRegistry.sol";
import {UniverseRegistry} from "./UniverseRegistry.sol";
import {IAgentRegistry, IFeeDiscount, IFeeRouter} from "./interfaces/ICallside.sol";
import {ISafe, IWETH} from "./interfaces/IExternal.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";

/// @param maxTradeUsd Dollars with 18 decimals, like `maxDayUsd`, which counts a trading day.
/// @param maxTokenBps The most one stock token may be of the account's value after a buy, in basis points.
/// @param maxSlippageBps The furthest a fill may land from the reference, pool fee included, in basis points: 1 to 200.
///        The registry's band still applies where it is tighter.
/// @param sessions The sessions it may trade in, added up: 1 regular, 2 extended, 4 overnight, 8 closed.
/// @param expiry Unix time the grant stops at, at most 365 days ahead.
/// @param approveEach Every order also needs the owner's signature.
struct Limits {
    uint96 maxTradeUsd;
    uint96 maxDayUsd;
    uint16 maxTokenBps;
    uint16 maxSlippageBps;
    uint8 sessions;
    uint40 expiry;
    bool approveEach;
}

/// @param minOut Least the Safe receives after the trading fee. The fee on a copied trade's profit comes off later.
/// @param thesisHash Hash of the reason given for the trade. It goes into `CallLog` unchecked.
struct Order {
    uint256 grantId;
    address safe;
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 minOut;
    bytes32 thesisHash;
    uint256 nonce;
    uint256 deadline;
}

/// @param executorSig The grant key's signature over the order, the route, the signed reference and the submitter.
///        Empty when the key itself is the sender.
/// @param ownerSig Safe-format owner signatures over the order and the route.
/// @param submitter The only sender `executorSig` is good for. Zero lets anyone send it.
struct Proof {
    bytes executorSig;
    bytes ownerSig;
    address submitter;
    SignedRef ref;
}

/// @title Callside policy module
/// @notice Lets agents trade inside a Safe they can never withdraw from. Each agent holds a grant with its own limits.
///         The only thing a grant can do is swap between a stock token and cash through the Callside router, at a price
///         near the reference, with the proceeds landing back in the same Safe.
/// @dev Not upgradeable. A new version is a new module, which each owner has to enable.
contract PolicyModule is EIP712, ReentrancyGuardTransient {
    struct Grant {
        address safe;
        uint40 expiry;
        uint16 maxTokenBps;
        uint8 sessions;
        bool approveEach;
        bool revoked;
        bool follow;
        bool anyToken;
        address executor;
        uint32 day;
        uint16 maxSlippageBps;
        uint96 maxTradeUsd;
        uint96 maxDayUsd;
        uint96 spentUsd;
        bytes32 agent;
    }

    struct FollowFees {
        uint96 monthlyCapUsd;
        uint96 paidUsd;
        uint32 month;
    }

    struct Lot {
        uint128 amount;
        uint128 costUsd;
    }

    struct Fill {
        address stock;
        address cash;
        bool buy;
        uint256 ref;
        uint256 cashPrice;
        uint256 slackBps;
        uint256 fee;
        uint256 amountOut;
        uint256 notionalUsd;
    }

    uint256 public constant MAX_ORDER_LIFE = 2 minutes;
    uint256 public constant MAX_GRANT_LIFE = 365 days;
    /// @dev Per call. A longer list takes several.
    uint256 public constant MAX_TOKENS = 64;
    uint256 public constant MIN_NOTIONAL_USD = 1e18;
    uint256 public constant MAX_POOL_FEE_BPS = 100;
    uint256 public constant MAX_SLIPPAGE_BPS = 200;
    uint256 public constant FOLLOW_FEE_BPS = 1000;
    uint256 public constant BUILDER_SHARE_BPS = 7000;
    uint256 private constant BPS = 10_000;
    uint256 private constant PIPS = 1e6;

    bytes32 public constant ORDER_TYPEHASH = keccak256(
        "Order(uint256 grantId,address safe,address tokenIn,address tokenOut,uint256 amountIn,uint256 minOut,bytes32 thesisHash,uint256 nonce,uint256 deadline)"
    );
    bytes32 private constant TRADE_TYPEHASH = keccak256(
        "Trade(Order order,bytes32 route)Order(uint256 grantId,address safe,address tokenIn,address tokenOut,uint256 amountIn,uint256 minOut,bytes32 thesisHash,uint256 nonce,uint256 deadline)"
    );
    bytes32 private constant EXECUTION_TYPEHASH =
        keccak256("Execution(bytes32 order,bytes32 route,bytes32 ref,address submitter)");

    UniverseRegistry public immutable registry;
    PriceGuard public immutable guard;
    SwapRouter public immutable router;
    CallLog public immutable callLog;
    TrialRegistry public immutable trials;
    mapping(address => uint256) public trialGrant;
    // Expired grants remain immutable even after the Safe graduates to ordinary trading.
    mapping(uint256 => bool) private _isTrial;
    mapping(address => bool) private _ordinary;
    IAgentRegistry public immutable agents;
    address public immutable feeRouter;
    address public immutable weth;

    uint256 public grantCount;

    mapping(uint256 => Grant) private _grants;
    mapping(uint256 => FollowFees) public followFees;
    mapping(uint256 => mapping(address => bool)) public tokenAllowed;
    mapping(uint256 => mapping(address => Lot)) public lots;
    mapping(bytes32 => bool) public orderUsed;

    event Granted(
        uint256 indexed grantId, address indexed safe, bytes32 indexed agent, address executor, bool follow
    );
    event LimitsSet(uint256 indexed grantId, Limits limits, bool anyToken, address[] tokens);
    event TokensRemoved(uint256 indexed grantId, address[] tokens);
    event FollowCapSet(uint256 indexed grantId, uint256 monthlyCapUsd);
    event Revoked(uint256 indexed grantId, address by);
    /// @param amountOut What the Safe received, after the trading fee and any follow fee.
    /// @param fee The trading fee, in the cash token.
    /// @param stockLeft What the Safe still holds of the stock token after the fill.
    event Filled(
        bytes32 indexed orderHash,
        uint256 indexed grantId,
        address indexed safe,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        uint256 fee,
        uint256 stockLeft,
        uint8 session
    );
    event FollowFeeTaken(
        uint256 indexed grantId, bytes32 indexed agent, address token, uint256 amount, uint256 profitUsd
    );

    error NotYourGrant();
    error GrantInactive();
    error AgentIdTaken();
    error AgentNotListed();
    error AgentNotVerified();
    error DedicatedAccount();
    error NotExecutor();
    error NotSubmitter();
    error OwnerApprovalRequired();
    error BadLimits();
    error BadOrder();
    error OrderUsed();
    error OrderExpired();
    error TokenNotInGrant(address token);
    error SessionOff(uint8 session);
    error OverTradeLimit(uint256 usd, uint256 limit);
    error OverDayLimit(uint256 usd, uint256 limit);
    error OverTokenLimit(uint256 tokenUsd, uint256 limitUsd);
    error OverAccountCap(uint256 usd);
    error OutsideBand(uint256 deviationBps, uint256 bandBps);
    error TooLittleOut(uint256 got, uint256 wanted);
    error SafeCallFailed();

    constructor(
        UniverseRegistry registry_,
        PriceGuard guard_,
        SwapRouter router_,
        IAgentRegistry agents_,
        address feeRouter_,
        address weth_
    ) EIP712("Callside", "2") {
        registry = registry_;
        guard = guard_;
        router = router_;
        agents = agents_;
        feeRouter = feeRouter_;
        weth = weth_;
        callLog = new CallLog(address(this));
        trials = new TrialRegistry(agents_, guard_, FeeRouter(feeRouter_).usdg());
    }

    /// @notice Gives `executor` a grant on the calling Safe.
    /// @dev A verified creator may sign a first ordinary grant for the strategy after its trial grant ends.
    ///      This permanently closes trial enrolment for that Safe. Prior records stay in the trial registry.
    /// @param agent Id the fills are recorded under. An id registered to another account is refused.
    /// @param tokens Stock tokens the grant may trade. Empty means every listed token.
    function grant(address executor, bytes32 agent, Limits calldata limits, address[] calldata tokens)
        external
        returns (uint256 grantId)
    {
        address account = agents.accountOf(agent);
        if (account != address(0) && account != msg.sender) revert AgentIdTaken();
        uint256 previous = trialGrant[msg.sender];
        if (previous != 0) {
            Grant storage old = _grants[previous];
            if (
                old.follow || old.agent != agent || (!old.revoked && old.expiry > block.timestamp)
                    || !agents.verified(agent)
            ) revert DedicatedAccount();
            delete trialGrant[msg.sender];
        }
        _ordinaryAccount();
        return _grant(executor, agent, limits, tokens, false);
    }

    /// @notice Permits an executor to follow a verified agent. Only controlled trials bind each copy to a source fill.
    /// @param monthlyCapUsd Most the follow fee may take in each period of 30 days, counted from the Unix epoch.
    function follow(
        address executor,
        bytes32 agent,
        Limits calldata limits,
        address[] calldata tokens,
        uint96 monthlyCapUsd
    ) external returns (uint256 grantId) {
        if (!agents.isListed(agent)) revert AgentNotListed();
        if (!agents.verified(agent)) revert AgentNotVerified();
        if (limits.approveEach) revert BadLimits();
        _ordinaryAccount();
        grantId = _grant(executor, agent, limits, tokens, true);
        followFees[grantId].monthlyCapUsd = monthlyCapUsd;
        emit FollowCapSet(grantId, monthlyCapUsd);
    }

    function _ordinaryAccount() private {
        if (trialGrant[msg.sender] != 0) revert DedicatedAccount();
        _ordinary[msg.sender] = true;
    }

    /// @notice Enrols the calling Safe in a screened trial, which only a Safe dedicated to trials may join. The
    ///         strategy and each follower sign independently.
    /// @param budgetUsd Initial USDG budget in 18-decimal units. Trials charge no follow fee.
    function joinTrial(
        bytes32 trialId,
        address executor,
        uint96 budgetUsd,
        Limits calldata limits,
        address[] calldata tokens
    ) external returns (uint256 grantId) {
        uint256 previous = trialGrant[msg.sender];
        Grant storage old = _grants[previous];
        if (_ordinary[msg.sender] || (previous != 0 && !old.revoked && old.expiry > block.timestamp)) {
            revert DedicatedAccount();
        }
        (bytes32 agent, bool follower) =
            trials.enroll(trialId, msg.sender, executor, budgetUsd, limits, tokens, grantCount + 1);
        grantId = _grant(executor, agent, limits, tokens, follower);
        trialGrant[msg.sender] = grantId;
        _isTrial[grantId] = true;
        if (previous != 0) {
            _grants[grantId].day = old.day;
            _grants[grantId].spentUsd = old.spentUsd;
        }
    }

    /// @notice Replaces a grant's limits, and adds and removes the tokens named. Only the Safe can call this.
    /// @param anyToken True for every listed token. False for only those added, which may be none.
    function setLimits(
        uint256 grantId,
        Limits calldata limits,
        bool anyToken,
        address[] calldata add,
        address[] calldata remove
    ) external {
        Grant storage g = _grants[grantId];
        if (g.safe != msg.sender) revert NotYourGrant();
        if (g.revoked) revert GrantInactive();
        if (_isTrial[grantId]) revert DedicatedAccount();
        if (g.follow && limits.approveEach) revert BadLimits();
        for (uint256 i; i < remove.length; ++i) {
            tokenAllowed[grantId][remove[i]] = false;
        }
        if (remove.length != 0) emit TokensRemoved(grantId, remove);
        g.anyToken = anyToken;
        _setLimits(grantId, g, limits, add);
    }

    function setFollowCap(uint256 grantId, uint96 monthlyCapUsd) external {
        if (_grants[grantId].safe != msg.sender) revert NotYourGrant();
        if (_isTrial[grantId]) revert DedicatedAccount();
        followFees[grantId].monthlyCapUsd = monthlyCapUsd;
        emit FollowCapSet(grantId, monthlyCapUsd);
    }

    /// @notice Ends a grant at once. The Safe can do this, and so can the grant's own key.
    function revoke(uint256 grantId) external {
        Grant storage g = _grants[grantId];
        if (g.safe != msg.sender && g.executor != msg.sender) revert NotYourGrant();
        g.revoked = true;
        emit Revoked(grantId, msg.sender);
    }

    /// @notice Fills an agent's order inside its grant.
    function swap(Order calldata order, Proof calldata proof, bytes calldata route)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        Grant storage g = _grants[order.grantId];
        if (g.safe == address(0) || g.safe != order.safe) revert NotYourGrant();
        if (g.revoked || block.timestamp >= g.expiry) revert GrantInactive();
        // Another account may have registered this id after the grant was made. The record is theirs.
        if (!g.follow) {
            address account = agents.accountOf(g.agent);
            if (account != address(0) && account != order.safe) revert AgentIdTaken();
        }

        bytes32 orderHash = _consume(order);
        if (msg.sender != g.executor) _checkExecutor(g.executor, orderHash, route, proof);
        if (g.approveEach) _checkOwner(order, route, proof.ownerSig);

        (uint8 session, uint256 day) = guard.session();
        if (g.sessions & session == 0) revert SessionOff(session);

        Fill memory f = _open(order, proof.ref);
        if (f.stock == address(0)) revert BadOrder();
        if (!g.anyToken && !tokenAllowed[order.grantId][f.stock]) revert TokenNotInGrant(f.stock);
        // Once the agent is delisted, its followers can only sell.
        bool trial = _isTrial[order.grantId];
        if (g.follow && f.buy) {
            if (!agents.isListed(g.agent)) revert AgentNotListed();
            if (!trial && !agents.verified(g.agent)) revert AgentNotVerified();
        }
        _spend(g, day, f.notionalUsd);

        uint256 feePips = _execute(order, route, f, session);

        if (f.buy) {
            uint256 equity = _checkCaps(order.safe, f);
            uint256 held = _usd(_balance(f.stock, order.safe), f.ref, 18);
            uint256 limit = equity * g.maxTokenBps / BPS;
            if (held > limit) revert OverTokenLimit(held, limit);
        }
        uint256 fillPrice = _fillPrice(order, f);
        if (trial) trials.record(order, orderHash, f, feePips, g.maxTokenBps, g.follow);
        else if (g.follow) _settleFollow(order, g.agent, f);

        _emitFilled(order, orderHash, f, session);
        callLog.record(
            order.grantId,
            g.agent,
            g.follow,
            f.stock,
            f.buy,
            f.notionalUsd,
            f.ref,
            fillPrice,
            order.thesisHash
        );
        return f.amountOut;
    }

    /// @notice Fills an order the owner signed, without a grant. An agent's limits don't apply to it. The price band,
    ///         the list of tokens and pools and the account cap do. It isn't recorded as a call. On a trial account it
    ///         also ends the trial grant.
    function ownerSwap(Order calldata order, Proof calldata proof, bytes calldata route)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        if (order.grantId != 0) revert BadOrder();
        bytes32 orderHash = _consume(order);
        _checkOwner(order, route, proof.ownerSig);

        // A manual trade hands the trial account back to its owner before changing its holdings.
        uint256 active = trialGrant[order.safe];
        if (active != 0 && !_grants[active].revoked) {
            _grants[active].revoked = true;
            emit Revoked(active, order.safe);
        }

        (uint8 session,) = guard.session();
        Fill memory f = _open(order, proof.ref);
        _execute(order, route, f, session);
        if (f.buy && f.stock != address(0)) _checkCaps(order.safe, f);

        _emitFilled(order, orderHash, f, session);
        return f.amountOut;
    }

    function getGrant(uint256 grantId) external view returns (Grant memory) {
        return _grants[grantId];
    }

    /// @notice What is left of a grant's daily limit, which buys and sales both use up. Doesn't say whether the grant
    ///         is still active.
    function remainingToday(uint256 grantId) external view returns (uint256) {
        Grant storage g = _grants[grantId];
        (, uint256 day) = guard.session();
        return g.day == day ? g.maxDayUsd - _min(g.spentUsd, g.maxDayUsd) : g.maxDayUsd;
    }

    function hashOrder(Order calldata order) external view returns (bytes32) {
        return _hashTypedDataV4(_structHash(order));
    }

    function tradingFeePips(address safe) public view returns (uint256) {
        uint256 fee = registry.feeBps() * 100;
        address discountSource = registry.discountSource();
        if (discountSource == address(0)) return fee;
        // A discount is optional. Bound its gas and reject empty or malformed replies as well as reverts.
        (bool ok, bytes memory data) =
            discountSource.staticcall{gas: 50_000}(abi.encodeCall(IFeeDiscount.feeDiscountBps, (safe)));
        if (!ok || data.length != 32) return fee;
        return fee * (BPS - _min(abi.decode(data, (uint256)), BPS)) / BPS;
    }

    function _grant(
        address executor,
        bytes32 agent,
        Limits calldata limits,
        address[] calldata tokens,
        bool follow_
    ) private returns (uint256 grantId) {
        if (executor == address(0) || executor == msg.sender) revert BadLimits();
        grantId = ++grantCount;
        Grant storage g = _grants[grantId];
        g.safe = msg.sender;
        g.executor = executor;
        g.agent = agent;
        g.follow = follow_;
        g.anyToken = tokens.length == 0;
        emit Granted(grantId, msg.sender, agent, executor, follow_);
        _setLimits(grantId, g, limits, tokens);
    }

    function _setLimits(uint256 grantId, Grant storage g, Limits calldata l, address[] calldata tokens)
        private
    {
        if (
            l.maxTradeUsd == 0 || l.maxDayUsd < l.maxTradeUsd || l.maxTokenBps == 0 || l.maxTokenBps > BPS
                || l.maxSlippageBps == 0 || l.maxSlippageBps > MAX_SLIPPAGE_BPS || l.sessions == 0
                || l.sessions > 15 || l.expiry <= block.timestamp
                || l.expiry > block.timestamp + MAX_GRANT_LIFE || tokens.length > MAX_TOKENS
        ) revert BadLimits();
        g.maxTradeUsd = l.maxTradeUsd;
        g.maxDayUsd = l.maxDayUsd;
        g.maxTokenBps = l.maxTokenBps;
        g.maxSlippageBps = l.maxSlippageBps;
        g.sessions = l.sessions;
        g.expiry = l.expiry;
        g.approveEach = l.approveEach;
        for (uint256 i; i < tokens.length; ++i) {
            tokenAllowed[grantId][tokens[i]] = true;
        }
        emit LimitsSet(grantId, l, g.anyToken, tokens);
    }

    function _structHash(Order calldata o) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                ORDER_TYPEHASH,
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
    }

    function _consume(Order calldata o) private returns (bytes32 orderHash) {
        if (block.timestamp > o.deadline) revert OrderExpired();
        if (o.deadline > block.timestamp + MAX_ORDER_LIFE || o.amountIn == 0) revert BadOrder();
        orderHash = _hashTypedDataV4(_structHash(o));
        if (orderUsed[orderHash]) revert OrderUsed();
        orderUsed[orderHash] = true;
    }

    /// @dev A signed reference counts only when it carries a signature, so an order on a fed token signs zero.
    function _checkExecutor(address executor, bytes32 orderHash, bytes calldata route, Proof calldata proof)
        private
        view
    {
        if (proof.submitter != address(0) && proof.submitter != msg.sender) revert NotSubmitter();
        SignedRef calldata r = proof.ref;
        bytes32 refHash = r.signature.length == 0 ? bytes32(0) : keccak256(abi.encode(r.token, r.price, r.at));
        bytes32 digest = _hashTypedDataV4(
            keccak256(abi.encode(EXECUTION_TYPEHASH, orderHash, keccak256(route), refHash, proof.submitter))
        );
        (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, proof.executorSig);
        if (err != ECDSA.RecoverError.NoError || signer != executor) revert NotExecutor();
    }

    function _checkOwner(Order calldata o, bytes calldata route, bytes calldata sig) private view {
        if (sig.length == 0) revert OwnerApprovalRequired();
        bytes32 structHash = keccak256(abi.encode(TRADE_TYPEHASH, _structHash(o), keccak256(route)));
        bytes memory preimage = abi.encodePacked(hex"1901", _domainSeparatorV4(), structHash);
        ISafe(o.safe).checkSignatures(keccak256(preimage), preimage, sig);
    }

    /// @dev Works out the side, the reference prices and the notional before anything moves.
    function _open(Order calldata o, SignedRef calldata ref) private view returns (Fill memory f) {
        bool cashIn = registry.isCash(o.tokenIn);
        bool cashOut = registry.isCash(o.tokenOut);
        if (o.tokenIn == o.tokenOut || (!cashIn && !cashOut)) revert BadOrder();

        f.buy = cashIn;
        f.cash = cashIn ? o.tokenIn : o.tokenOut;
        f.cashPrice = guard.cashPrice(f.cash);
        if (cashIn && cashOut) {
            if (registry.allHalted()) revert PriceGuard.Halted(o.tokenOut);
            f.ref = guard.cashPrice(o.tokenOut);
            f.slackBps = registry.feedSlackBps();
        } else {
            f.stock = cashIn ? o.tokenOut : o.tokenIn;
            (f.ref, f.slackBps) = guard.stockPrice(f.stock, ref);
            if (f.cash == weth) f.slackBps += registry.feedSlackBps();
        }
        f.notionalUsd =
            cashIn ? _usd(o.amountIn, f.cashPrice, _decimals(o.tokenIn)) : _usd(o.amountIn, f.ref, 18);
        if (f.notionalUsd < MIN_NOTIONAL_USD) revert BadOrder();
    }

    function _spend(Grant storage g, uint256 day, uint256 usd) private {
        if (usd > g.maxTradeUsd) revert OverTradeLimit(usd, g.maxTradeUsd);
        uint256 spent = (g.day == day ? g.spentUsd : 0) + usd;
        if (spent > g.maxDayUsd) revert OverDayLimit(spent, g.maxDayUsd);
        g.day = uint32(day);
        g.spentUsd = uint96(spent);
    }

    function _execute(Order calldata o, bytes calldata route, Fill memory f, uint8 session)
        private
        returns (uint256 feePips)
    {
        feePips = tradingFeePips(o.safe);
        uint256 amountIn = o.amountIn;
        if (o.tokenIn == weth) _wrapShortfall(o.safe, amountIn);
        if (f.buy) {
            f.fee = amountIn * feePips / PIPS;
            amountIn -= f.fee;
            _transferFromSafe(o.safe, o.tokenIn, feeRouter, f.fee);
        }

        _transferFromSafe(o.safe, o.tokenIn, address(router), amountIn);
        // Measured after the last call to the Safe, so it can't add tokens and have them counted as the fill.
        uint256 before = _balance(o.tokenOut, o.safe);
        uint256 poolFeePips = router.swap(o.tokenIn, o.tokenOut, amountIn, o.safe, route);
        f.amountOut = _balance(o.tokenOut, o.safe) - before;
        _checkBand(o, f, amountIn, session, poolFeePips);

        if (!f.buy) {
            f.fee = f.amountOut * feePips / PIPS;
            f.amountOut -= f.fee;
            _transferFromSafe(o.safe, o.tokenOut, feeRouter, f.fee);
        }
        if (f.amountOut < o.minOut) revert TooLittleOut(f.amountOut, o.minOut);
    }

    /// @dev An order paid in WETH can also spend the Safe's ETH. Equity already counts both.
    function _wrapShortfall(address safe, uint256 needed) private {
        uint256 held = _balance(weth, safe);
        if (held < needed) _fromSafe(safe, weth, needed - held, abi.encodeCall(IWETH.deposit, ()));
    }

    /// @dev The owner trading for themselves sets no tolerance of their own, so the band alone applies.
    function _checkBand(Order calldata o, Fill memory f, uint256 amountIn, uint8 session, uint256 poolFeePips)
        private
        view
    {
        uint256 inUsd = _usd(amountIn, f.buy ? f.cashPrice : f.ref, _decimals(o.tokenIn));
        uint256 outUsd = _usd(f.amountOut, f.buy ? f.ref : f.cashPrice, _decimals(o.tokenOut));
        uint256 gap = outUsd > inUsd ? outUsd - inUsd : inUsd - outUsd;
        uint256 band = registry.bandBps(session) + f.slackBps + _min(poolFeePips / 100, MAX_POOL_FEE_BPS);
        if (o.grantId != 0) band = _min(band, _grants[o.grantId].maxSlippageBps);
        if (gap * BPS > inUsd * band) revert OutsideBand(gap * BPS / inUsd, band);
    }

    function _checkCaps(address safe, Fill memory f) private view returns (uint256 equity) {
        equity = _usd(_balance(f.stock, safe), f.ref, 18)
            + _usd(_balance(f.cash, safe), f.cashPrice, _decimals(f.cash));

        address[] memory assets = registry.assets();
        for (uint256 i; i < assets.length; ++i) {
            address token = assets[i];
            if (token == f.stock || token == f.cash || token == weth) continue;
            uint256 held = _balance(token, safe);
            if (held != 0) equity += _value(token, held, _decimals(token));
        }
        uint256 eth = safe.balance;
        if (f.cash != weth) eth += _balance(weth, safe);
        if (eth != 0) equity += _value(weth, eth, 18);

        uint256 cap = registry.accountCapUsd();
        if (cap != 0 && equity > cap) revert OverAccountCap(equity);
    }

    function _value(address token, uint256 held, uint256 decimals_) private view returns (uint256) {
        uint256 price = guard.valuationPrice(token);
        if (price == 0) revert PriceGuard.NoReference(token);
        return _usd(held, price, decimals_);
    }

    /// @dev Tracks what this grant bought and takes the follow fee from the profit on what it sells. Shares that left
    ///      the account since are forgotten, as far as its balance shows: shares sold and bought back in between two
    ///      fills still count as this grant's.
    function _settleFollow(Order calldata o, bytes32 agent, Fill memory f) private {
        Lot storage lot = lots[o.grantId][f.stock];
        uint256 left = _balance(f.stock, o.safe);
        uint256 held = f.buy ? left - f.amountOut : left + o.amountIn;
        if (held < lot.amount) {
            lot.costUsd = uint128(uint256(lot.costUsd) * held / lot.amount);
            lot.amount = uint128(held);
        }
        if (f.buy) {
            lot.amount += uint128(f.amountOut);
            lot.costUsd += uint128(f.notionalUsd);
            return;
        }
        uint256 sold = _min(o.amountIn, lot.amount);
        if (sold == 0) return;
        uint256 cost = uint256(lot.costUsd) * sold / lot.amount;
        lot.amount -= uint128(sold);
        lot.costUsd -= uint128(cost);

        uint256 proceeds = _usd(f.amountOut, f.cashPrice, _decimals(f.cash)) * sold / o.amountIn;
        if (proceeds <= cost) return;

        FollowFees storage ff = followFees[o.grantId];
        uint32 month = uint32(block.timestamp / 30 days);
        uint256 paid = ff.month == month ? ff.paidUsd : 0;
        uint256 feeUsd = (proceeds - cost) * FOLLOW_FEE_BPS / BPS;
        feeUsd = _min(feeUsd, ff.monthlyCapUsd > paid ? ff.monthlyCapUsd - paid : 0);
        if (feeUsd == 0) return;
        ff.month = month;
        ff.paidUsd = uint96(paid + feeUsd);

        uint256 fee = feeUsd * 10 ** _decimals(f.cash) / f.cashPrice;
        _transferFromSafe(o.safe, f.cash, feeRouter, fee);
        IFeeRouter(feeRouter).creditAgent(agent, f.cash, fee * BUILDER_SHARE_BPS / BPS);
        f.amountOut -= fee;
        emit FollowFeeTaken(o.grantId, agent, f.cash, fee, proceeds - cost);
    }

    /// @dev USD per whole stock token actually paid or received, after Callside's trading fee.
    function _fillPrice(Order calldata o, Fill memory f) private view returns (uint256) {
        uint256 stockAmount = f.buy ? f.amountOut : o.amountIn;
        uint256 cashAmount = f.buy ? o.amountIn : f.amountOut;
        return stockAmount == 0 ? 0 : _usd(cashAmount, f.cashPrice, _decimals(f.cash)) * 1e18 / stockAmount;
    }

    function _emitFilled(Order calldata o, bytes32 orderHash, Fill memory f, uint8 session) private {
        uint256 left = f.stock == address(0) ? 0 : _balance(f.stock, o.safe);
        emit Filled(
            orderHash, o.grantId, o.safe, o.tokenIn, o.tokenOut, o.amountIn, f.amountOut, f.fee, left, session
        );
    }

    /// @dev Checks what arrived, because `safe` can be any contract and may report a transfer it never made.
    function _transferFromSafe(address safe, address token, address to, uint256 amount) private {
        if (amount == 0) return;
        uint256 before = _balance(token, to);
        _fromSafe(safe, token, 0, abi.encodeCall(IERC20.transfer, (to, amount)));
        if (_balance(token, to) < before + amount) revert SafeCallFailed();
    }

    function _fromSafe(address safe, address to, uint256 value, bytes memory data) private {
        (bool ok, bytes memory out) = ISafe(safe).execTransactionFromModuleReturnData(to, value, data, 0);
        if (!ok) {
            if (out.length == 0) revert SafeCallFailed();
            assembly ("memory-safe") {
                revert(add(out, 32), mload(out))
            }
        }
    }

    function _balance(address token, address who) private view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }

    function _decimals(address token) private view returns (uint256) {
        uint8 d = registry.cashInfo(token).decimals;
        return d == 0 ? 18 : d;
    }

    function _usd(uint256 amount, uint256 price, uint256 decimals_) private pure returns (uint256) {
        return amount * price / 10 ** decimals_;
    }

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }
}
