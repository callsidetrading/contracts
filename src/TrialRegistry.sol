// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Limits, Order, PolicyModule} from "./PolicyModule.sol";
import {PriceGuard} from "./PriceGuard.sol";
import {IAgentRegistry} from "./interfaces/ICallside.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";

/// @notice An opt-in trial of one registered agent. The module executes trades. This contract keeps
///         a separate book for each participant and rejects any fill outside its authority.
contract TrialRegistry {
    using EnumerableSet for EnumerableSet.AddressSet;

    struct Trial {
        bytes32 agent;
        bytes32 rulesHash;
        uint40 startsAt;
        uint40 buyUntil;
        uint40 expiresAt;
        uint16 maxFeeBps;
        bool paused;
    }

    struct Account {
        bytes32 trialId;
        uint96 budgetUsd;
        uint256 cash;
        uint64 joinedAfter;
    }

    struct Source {
        bytes32 trialId;
        address stock;
        uint64 sequence;
        uint40 at;
        bool buy;
        uint256 part;
        uint256 whole;
    }

    struct Copy {
        uint64 sequence;
        uint256 remaining;
    }

    uint256 private constant USDG_SCALE = 1e12;
    uint256 private constant MAX_POSITIONS = 64;
    address public immutable module;
    IAgentRegistry public immutable agents;
    PriceGuard public immutable guard;
    IERC20 public immutable usdg;

    mapping(bytes32 => Trial) public trials;
    mapping(bytes32 => mapping(address => bytes32)) public admissions;
    mapping(address => Account) public accounts;
    mapping(address => mapping(address => uint256)) public positions;
    mapping(address => EnumerableSet.AddressSet) private _held;
    mapping(bytes32 => Source) public sources;
    mapping(address => mapping(address => Copy)) public copies;
    uint64 public sequence;
    mapping(bytes32 => uint32) public filledFollowers;
    mapping(bytes32 => mapping(address => bool)) private _filled;
    mapping(bytes32 => mapping(uint32 => uint40)) public cohortReachedAt;

    event Registered(
        bytes32 indexed trialId,
        bytes32 indexed agent,
        bytes32 rulesHash,
        uint40 startsAt,
        uint40 buyUntil,
        uint40 expiresAt,
        uint16 maxFeeBps
    );
    event AdmissionSet(bytes32 indexed trialId, address indexed safe, bytes32 termsHash);
    event PauseSet(bytes32 indexed trialId, bool paused);
    event Enrolled(
        bytes32 indexed trialId,
        address indexed safe,
        uint256 indexed grantId,
        uint96 budgetUsd,
        bool follower
    );

    error NotOperator();
    error NotModule();
    error InvalidTrial();
    error NotAdmitted();
    error TrialClosed();
    error BudgetExceeded();
    error PositionExceeded();
    error FeeExceeded();
    error InvalidSource();

    modifier onlyOperator() {
        if (msg.sender != Ownable(address(agents)).owner()) revert NotOperator();
        _;
    }

    modifier onlyModule() {
        if (msg.sender != module) revert NotModule();
        _;
    }

    constructor(IAgentRegistry agents_, PriceGuard guard_, IERC20 usdg_) {
        module = msg.sender;
        agents = agents_;
        guard = guard_;
        usdg = usdg_;
    }

    /// @param rulesHash Commitment to the strategy version, benchmark, schedule and published terms.
    function register(
        bytes32 trialId,
        bytes32 agent,
        bytes32 rulesHash,
        uint40 startsAt,
        uint40 buyUntil,
        uint40 expiresAt,
        uint16 maxFeeBps
    ) external onlyOperator {
        if (agents.reviewer() == address(0)) revert InvalidTrial();
        if (
            trialId == 0 || trials[trialId].agent != 0 || agent == 0 || !agents.isListed(agent)
                || rulesHash == 0 || startsAt < block.timestamp || buyUntil <= startsAt
                || expiresAt < buyUntil || maxFeeBps > 30
        ) revert InvalidTrial();
        trials[trialId] = Trial(agent, rulesHash, startsAt, buyUntil, expiresAt, maxFeeBps, false);
        emit Registered(trialId, agent, rulesHash, startsAt, buyUntil, expiresAt, maxFeeBps);
    }

    /// @notice Approves one exact set of terms after screening. Zero withdraws an unused invitation.
    function admit(bytes32 trialId, address safe, bytes32 termsHash) external onlyOperator {
        Trial storage t = trials[trialId];
        if (safe == address(0) || t.agent == 0) revert InvalidTrial();
        if (termsHash != 0 && (t.paused || block.timestamp >= t.buyUntil)) revert TrialClosed();
        admissions[trialId][safe] = termsHash;
        emit AdmissionSet(trialId, safe, termsHash);
    }

    /// @notice Stops new enrolments and buys. Exits stay open within each owner's original authorisation.
    function setPaused(bytes32 trialId, bool paused) external onlyOperator {
        if (trials[trialId].agent == 0) revert InvalidTrial();
        trials[trialId].paused = paused;
        emit PauseSet(trialId, paused);
    }

    function enroll(
        bytes32 trialId,
        address safe,
        address executor,
        uint96 budgetUsd,
        Limits calldata limits,
        address[] calldata tokens,
        uint256 grantId
    ) external onlyModule returns (bytes32 agent, bool follower) {
        Trial storage t = trials[trialId];
        agent = t.agent;
        if (agent == 0 || !agents.isListed(agent)) revert InvalidTrial();
        if (
            t.paused || block.timestamp >= t.buyUntil || limits.expiry > t.expiresAt
                || limits.expiry <= t.startsAt
        ) {
            revert TrialClosed();
        }
        bytes32 terms = keccak256(abi.encode(trialId, safe, executor, budgetUsd, limits, tokens));
        if (admissions[trialId][safe] != terms) revert NotAdmitted();
        delete admissions[trialId][safe];

        Account storage account = accounts[safe];
        if (account.trialId == 0) {
            if (budgetUsd == 0 || budgetUsd % USDG_SCALE != 0) revert InvalidTrial();
            account.budgetUsd = budgetUsd;
            account.cash = budgetUsd / USDG_SCALE;
            if (usdg.balanceOf(safe) < account.cash) revert BudgetExceeded();
        } else {
            // A renewal never replenishes cash or forgets an open position.
            Trial storage previous = trials[account.trialId];
            if (
                previous.agent != agent || previous.rulesHash != t.rulesHash || account.budgetUsd != budgetUsd
                    || (trialId != account.trialId && t.startsAt < previous.expiresAt)
            ) revert InvalidTrial();
        }
        follower = agents.accountOf(agent) != safe;
        if (follower && limits.approveEach) revert InvalidTrial();
        account.trialId = trialId;
        account.joinedAfter = sequence;
        emit Enrolled(trialId, safe, grantId, budgetUsd, follower);
    }

    /// @dev The module calls this in the swap transaction after measuring actual proceeds. Any rejection
    ///      rolls back the swap, the fee transfers, and the changes to this book together.
    function record(
        Order calldata order,
        bytes32 orderHash,
        PolicyModule.Fill calldata f,
        uint256 feePips,
        uint16 maxTokenBps,
        bool follower
    ) external onlyModule {
        Account storage a = accounts[order.safe];
        Trial storage t = trials[a.trialId];
        if (block.timestamp < t.startsAt || block.timestamp >= t.expiresAt) revert TrialClosed();
        if (f.buy && (t.paused || block.timestamp >= t.buyUntil || !agents.isListed(t.agent))) {
            revert TrialClosed();
        }
        if (feePips > uint256(t.maxFeeBps) * 100) revert FeeExceeded();
        if (f.cash != address(usdg)) revert InvalidTrial();

        uint256 balance = IERC20(f.stock).balanceOf(order.safe);
        uint256 beforeStock = f.buy ? balance - f.amountOut : balance + order.amountIn;
        uint256 held = Math.min(beforeStock, positions[order.safe][f.stock]);
        if (follower) {
            _copy(a, order, f, held);
            if (!_filled[a.trialId][order.safe]) {
                _filled[a.trialId][order.safe] = true;
                cohortReachedAt[a.trialId][++filledFollowers[a.trialId]] = uint40(block.timestamp);
            }
        }

        uint256 equity;
        if (f.buy) {
            if (order.amountIn > a.cash) revert BudgetExceeded();
            a.cash = Math.min(a.cash - order.amountIn, usdg.balanceOf(order.safe));
            positions[order.safe][f.stock] = held + f.amountOut;
            _held[order.safe].add(f.stock);
            equity = _equity(order.safe, a.cash, f);
            uint256 cap = guard.registry().accountCapUsd();
            if (cap != 0 && equity > cap) revert PolicyModule.OverAccountCap(equity);
            if ((held + f.amountOut) * f.ref / 1e18 > equity * maxTokenBps / 10_000) {
                revert PositionExceeded();
            }
        } else {
            if (order.amountIn > held) revert PositionExceeded();
            positions[order.safe][f.stock] = held - order.amountIn;
            if (held == order.amountIn) _held[order.safe].remove(f.stock);
            a.cash = Math.min(a.cash + f.amountOut, usdg.balanceOf(order.safe));
        }
        if (!follower) {
            sources[orderHash] = Source({
                trialId: a.trialId,
                stock: f.stock,
                sequence: ++sequence,
                at: uint40(block.timestamp),
                buy: f.buy,
                part: f.buy ? Math.min(f.notionalUsd, equity) : order.amountIn,
                whole: f.buy ? equity : held
            });
        }
    }

    /// @dev A trial copy's thesisHash names the original strategy order. Buys are single use.
    ///      Split sales draw down one allowance fixed when the first part fills.
    function _copy(Account storage a, Order calldata order, PolicyModule.Fill calldata f, uint256 held)
        private
    {
        Source storage source = sources[order.thesisHash];
        Copy storage copy = copies[order.safe][f.stock];
        if (
            source.trialId != a.trialId || source.stock != f.stock || source.buy != f.buy
                || source.sequence <= a.joinedAfter || source.sequence < copy.sequence
                || block.timestamp > source.at + (source.buy ? 5 minutes : 4 days)
        ) revert InvalidSource();
        if (f.buy) {
            uint256 maximum = Math.mulDiv(a.budgetUsd / USDG_SCALE, source.part, source.whole);
            if (source.sequence == copy.sequence || order.amountIn > maximum) revert InvalidSource();
            copy.remaining = 0;
        } else {
            if (source.sequence > copy.sequence) {
                copy.remaining = Math.mulDiv(held, source.part, source.whole);
            }
            if (order.amountIn > copy.remaining) revert InvalidSource();
            copy.remaining -= order.amountIn;
        }
        copy.sequence = source.sequence;
    }

    /// @dev Ignore gifts and unrelated holdings. Caller-provided portfolio lists cannot enlarge the book.
    function _equity(address safe, uint256 cash, PolicyModule.Fill calldata f)
        private
        view
        returns (uint256 total)
    {
        total = cash * f.cashPrice / 1e6;
        EnumerableSet.AddressSet storage held = _held[safe];
        uint256 n = held.length();
        if (n > MAX_POSITIONS) revert PositionExceeded();
        for (uint256 i; i < n; ++i) {
            address token = held.at(i);
            uint256 price = token == f.stock ? f.ref : guard.valuationPrice(token);
            if (price == 0) revert PositionExceeded();
            total += Math.min(positions[safe][token], IERC20(token).balanceOf(safe)) * price / 1e18;
        }
    }
}
