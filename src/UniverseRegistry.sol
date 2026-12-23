// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IAggregator} from "./interfaces/IExternal.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

uint256 constant ROBINHOOD_MAINNET = 4663;

/// @notice What Callside may trade, where, and at what tolerance. Every change is proposed by one curator, waits out
///         `delay`, and is then approved by another. Halting is immediate and takes only the guardian or one curator.
/// @dev There are always at least three curators, so one lost key leaves two who can still act and replace it.
contract UniverseRegistry {
    struct Token {
        bool listed;
        bool halted;
        uint8 sessions;
        address feed;
        address feed247;
    }

    struct Cash {
        address feed;
        uint8 decimals;
    }

    struct Change {
        address proposer;
        uint40 readyAt;
        bool closed;
        bool replacesGuardian;
    }

    uint256 public constant MAX_BAND_BPS = 500;
    uint256 public constant MAX_FEE_BPS = 30;
    /// @dev The least `setDelay` takes. A test network can be deployed with less.
    uint256 public constant MIN_DELAY = 1 days;
    uint256 public constant MAX_DELAY = 14 days;
    uint256 public constant CHANGE_LIFE = 30 days;
    uint256 public constant MIN_CURATORS = 3;
    /// @dev Every buy values the account across all of them, so this bounds its gas.
    uint256 public constant MAX_ASSETS = 64;

    address private _deployer;
    uint256 public delay;
    uint256 public nonce;
    bool public allHalted;

    address public guardian;
    mapping(address => bool) public isCurator;
    uint256 public curatorCount;

    address public beacon;
    address public approvedImplementation;
    address public refSigner;
    address public discountSource;

    mapping(address => Token) private _tokens;
    mapping(address => Cash) private _cash;
    address[] private _assets;
    mapping(address => uint256) private _assetSlot;
    mapping(bytes32 => bool) public poolAllowed;
    mapping(uint8 session => uint256) public bandBps;

    uint256 public feedSlackBps;
    uint256 public feeBps;
    uint256 public accountCapUsd;

    mapping(bytes32 => Change) public changes;

    event ChangeProposed(
        bytes32 indexed sha, address indexed proposer, uint256 readyAt, bytes[] calls, string note
    );
    event ChangeExecuted(bytes32 indexed sha, address indexed approver);
    event ChangeCancelled(bytes32 indexed sha, address indexed by);
    event TokenSet(address indexed token, bool listed, uint8 sessions, address feed, address feed247);
    event TokenHalted(address indexed token, bool halted);
    event AllHalted(bool halted);
    event CashSet(address indexed token, address feed, uint8 decimals);
    event PoolSet(bytes32 indexed key, uint8 venue, bytes32 id, bool allowed);
    event CuratorSet(address indexed curator, bool active);
    event ConfigSet(bytes32 indexed name, uint256 value);

    error NotCurator();
    error NotGuardian();
    error NotSelf();
    error NotProposer();
    error SameCurator();
    error ProposerRemoved();
    error TooFewCurators();
    error UnknownChange();
    error NotReady();
    error Expired();
    error BadValue();
    error TooManyAssets();
    error NoAnswer(address target);
    error CallFailed(uint256 index, bytes reason);

    modifier onlySelf() {
        if (msg.sender != address(this)) revert NotSelf();
        _;
    }

    modifier onlyCurator() {
        if (!isCurator[msg.sender]) revert NotCurator();
        _;
    }

    constructor(address[] memory curators, address guardian_, uint256 delay_) {
        if (guardian_ == address(0) || delay_ > MAX_DELAY) revert BadValue();
        if (block.chainid == ROBINHOOD_MAINNET && delay_ < MIN_DELAY) revert BadValue();
        for (uint256 i; i < curators.length; ++i) {
            _setCurator(curators[i], true);
        }
        if (curatorCount < MIN_CURATORS) revert TooFewCurators();
        guardian = guardian_;
        delay = delay_;
        _deployer = msg.sender;
    }

    /// @notice Lets the deployer set up the registry in one call, without a second curator or a waiting time. Works
    ///         once.
    function bootstrap(bytes[] calldata calls) external {
        if (msg.sender != _deployer) revert NotCurator();
        _deployer = address(0);
        bytes32 sha = changeHash(calls, nonce++);
        emit ChangeProposed(sha, msg.sender, block.timestamp, calls, "bootstrap");
        _run(calls);
        emit ChangeExecuted(sha, msg.sender);
    }

    /// @notice sha256 over the chain, this registry, a nonce and the calls: the hash published with each change.
    function changeHash(bytes[] calldata calls, uint256 nonce_) public view returns (bytes32) {
        return sha256(abi.encode(block.chainid, address(this), nonce_, calls));
    }

    /// @param note Where the evidence for the change is published.
    function propose(bytes[] calldata calls, string calldata note)
        external
        onlyCurator
        returns (bytes32 sha)
    {
        if (_deployer != address(0) || calls.length == 0) revert BadValue();
        sha = changeHash(calls, nonce++);
        uint40 readyAt = uint40(block.timestamp + delay);
        bool replacesGuardian = calls.length == 1 && bytes4(calls[0]) == this.setGuardian.selector;
        changes[sha] = Change(msg.sender, readyAt, false, replacesGuardian);
        emit ChangeProposed(sha, msg.sender, readyAt, calls, note);
    }

    /// @notice A second curator approves and applies a proposed change once its delay has passed.
    function execute(bytes[] calldata calls, uint256 nonce_) external onlyCurator {
        bytes32 sha = changeHash(calls, nonce_);
        Change storage c = changes[sha];
        if (c.proposer == address(0) || c.closed) revert UnknownChange();
        if (c.proposer == msg.sender) revert SameCurator();
        if (!isCurator[c.proposer]) revert ProposerRemoved();
        if (block.timestamp < c.readyAt) revert NotReady();
        if (block.timestamp > c.readyAt + CHANGE_LIFE) revert Expired();
        c.closed = true;
        _run(calls);
        emit ChangeExecuted(sha, msg.sender);
    }

    /// @notice Drops a change. Its proposer can, and so can the guardian, except for a change that replaces the
    ///         guardian and does nothing else. No single key can block the others for good.
    function cancel(bytes32 sha) external {
        Change storage c = changes[sha];
        if (c.proposer == address(0) || c.closed) revert UnknownChange();
        if (msg.sender != c.proposer && (msg.sender != guardian || c.replacesGuardian)) revert NotProposer();
        c.closed = true;
        emit ChangeCancelled(sha, msg.sender);
    }

    /// @notice Stops trading in one stock token. It has no effect on USDG or WETH: use `haltAll` for those. Lifting a
    ///         halt takes a two-person change.
    function halt(address token) external {
        if (msg.sender != guardian && !isCurator[msg.sender]) revert NotGuardian();
        _tokens[token].halted = true;
        emit TokenHalted(token, true);
    }

    function haltAll() external {
        if (msg.sender != guardian && !isCurator[msg.sender]) revert NotGuardian();
        allHalted = true;
        emit AllHalted(true);
    }

    function setToken(address token, bool listed, uint8 sessions, address feed, address feed247)
        external
        onlySelf
    {
        if (token == address(0) || _cash[token].feed != address(0) || sessions > 15) {
            revert BadValue();
        }
        if (listed) {
            if (block.chainid == ROBINHOOD_MAINNET && feed == address(0) && feed247 == address(0)) {
                revert BadValue();
            }
            _checkAnswers(token, feed, feed247);
        }
        Token storage t = _tokens[token];
        t.listed = listed;
        t.sessions = sessions;
        t.feed = feed;
        t.feed247 = feed247;
        _track(token, listed);
        emit TokenSet(token, listed, sessions, feed, feed247);
    }

    function resume(address token) external onlySelf {
        _tokens[token].halted = false;
        emit TokenHalted(token, false);
    }

    function resumeAll() external onlySelf {
        allHalted = false;
        emit AllHalted(false);
    }

    /// @param feed Zero removes the token as cash.
    /// @param decimals_ The token's own decimals. The module reads 0 as 18, so set it for every cash token.
    function setCash(address token, address feed, uint8 decimals_) external onlySelf {
        if (_tokens[token].listed || decimals_ > 18) revert BadValue();
        if (feed != address(0)) _checkAnswers(token, feed, address(0));
        _cash[token] = Cash(feed, decimals_);
        _track(token, feed != address(0));
        emit CashSet(token, feed, decimals_);
    }

    /// @param id The pool address for address-based venues, or the pool id on Uniswap v4.
    function setPool(uint8 venue, bytes32 id, bool allowed) external onlySelf {
        bytes32 key = keccak256(abi.encode(venue, id));
        poolAllowed[key] = allowed;
        emit PoolSet(key, venue, id, allowed);
    }

    function setBand(uint8 session, uint256 bps) external onlySelf {
        if (bps > MAX_BAND_BPS) revert BadValue();
        bandBps[session] = bps;
        emit ConfigSet("band", uint256(session) << 128 | bps);
    }

    function setFeedSlack(uint256 bps) external onlySelf {
        if (bps > 100) revert BadValue();
        feedSlackBps = bps;
        emit ConfigSet("feedSlack", bps);
    }

    function setFee(uint256 bps) external onlySelf {
        if (bps > MAX_FEE_BPS) revert BadValue();
        feeBps = bps;
        emit ConfigSet("fee", bps);
    }

    /// @notice The most an account may hold and still buy, counting everything in `assets`. Zero means no cap.
    function setAccountCap(uint256 usd) external onlySelf {
        accountCapUsd = usd;
        emit ConfigSet("accountCap", usd);
    }

    function setIssuer(address beacon_, address implementation) external onlySelf {
        beacon = beacon_;
        approvedImplementation = implementation;
        emit ConfigSet("implementation", uint160(implementation));
    }

    function setRefSigner(address signer) external onlySelf {
        refSigner = signer;
        emit ConfigSet("refSigner", uint160(signer));
    }

    /// @notice Sets the optional discount contract. It can only lower fees.
    function setDiscountSource(address discountSource_) external onlySelf {
        discountSource = discountSource_;
        emit ConfigSet("discountSource", uint160(discountSource_));
    }

    function setGuardian(address guardian_) external onlySelf {
        if (guardian_ == address(0)) revert BadValue();
        guardian = guardian_;
        emit ConfigSet("guardian", uint160(guardian_));
    }

    function setCurator(address curator, bool active) external onlySelf {
        _setCurator(curator, active);
        if (curatorCount < MIN_CURATORS) revert TooFewCurators();
    }

    function setDelay(uint256 delay_) external onlySelf {
        if (delay_ < MIN_DELAY || delay_ > MAX_DELAY) revert BadValue();
        delay = delay_;
        emit ConfigSet("delay", delay_);
    }

    function tokenInfo(address token) external view returns (Token memory) {
        return _tokens[token];
    }

    function cashInfo(address token) external view returns (Cash memory) {
        return _cash[token];
    }

    function isCash(address token) external view returns (bool) {
        return _cash[token].feed != address(0);
    }

    /// @notice Every listed stock token and every cash token, in no particular order.
    function assets() external view returns (address[] memory) {
        return _assets;
    }

    /// @dev Every buy reads the account's balance of every asset and prices the ones it holds, so a token is listed only
    ///      when it and its feeds answer.
    function _checkAnswers(address token, address feed, address feed247) private view {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeCall(IERC20.balanceOf, (address(this))));
        if (!ok || data.length < 32) revert NoAnswer(token);
        _checkFeed(feed);
        _checkFeed(feed247);
    }

    function _checkFeed(address feed) private view {
        if (feed == address(0)) return;
        (bool ok, bytes memory data) = feed.staticcall(abi.encodeCall(IAggregator.latestRoundData, ()));
        if (!ok || data.length < 160) revert NoAnswer(feed);
        (, int256 answer) = abi.decode(data, (uint256, int256));
        (ok, data) = feed.staticcall(abi.encodeCall(IAggregator.decimals, ()));
        if (answer <= 0 || !ok || data.length < 32 || abi.decode(data, (uint256)) > 18) {
            revert NoAnswer(feed);
        }
    }

    function _track(address token, bool active) private {
        uint256 slot = _assetSlot[token];
        if (active == (slot != 0)) return;
        if (active) {
            if (_assets.length == MAX_ASSETS) revert TooManyAssets();
            _assets.push(token);
            _assetSlot[token] = _assets.length;
            return;
        }
        address last = _assets[_assets.length - 1];
        _assets[slot - 1] = last;
        _assetSlot[last] = slot;
        _assets.pop();
        delete _assetSlot[token];
    }

    function _setCurator(address curator, bool active) private {
        if (curator == address(0)) revert BadValue();
        if (isCurator[curator] == active) return;
        isCurator[curator] = active;
        active ? ++curatorCount : --curatorCount;
        emit CuratorSet(curator, active);
    }

    function _run(bytes[] calldata calls) private {
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory out) = address(this).call(calls[i]);
            if (!ok) revert CallFailed(i, out);
        }
    }
}
