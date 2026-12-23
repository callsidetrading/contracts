// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {PolicyModule} from "./PolicyModule.sol";
import {SessionCalendar} from "./SessionCalendar.sol";
import {TrialRegistry} from "./TrialRegistry.sol";
import {ROBINHOOD_MAINNET} from "./UniverseRegistry.sol";
import {IAgentRegistry} from "./interfaces/ICallside.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Public agents. Builders declare the model and prompt fingerprint. Only a new registration starts a record.
///         Mainnet listings require a bond, refundable 14 days after delisting.
contract AgentRegistry is IAgentRegistry, Ownable2Step {
    using SafeERC20 for IERC20;

    struct Agent {
        address account;
        address payout;
        uint40 listedAt;
        uint40 delistedAt;
        address bondToken;
        uint256 bond;
    }

    uint256 public constant COOLDOWN = 14 days;

    address public bondToken;
    uint256 public bondAmount;
    mapping(bytes32 => Agent) private _agents;
    address public immutable reviewer;
    TrialRegistry public trials;
    mapping(bytes32 => bytes32) public attestationDigest;
    mapping(bytes32 => uint40) public validUntil;
    mapping(bytes32 => bool) private _approved;
    uint256 private _revision;

    event Registered(
        bytes32 indexed agent, address indexed account, string model, bytes32 promptHash, string uri
    );
    event TrialsBound(address indexed registry);
    event Attested(
        bytes32 indexed agent,
        bytes32 indexed trialId,
        bytes32 indexed digest,
        bytes32 methodHash,
        bytes32 reportHash,
        uint40 startsAt,
        uint40 reviewedThrough,
        uint40 expiresAt,
        uint32 filledOwners,
        uint32 periods,
        uint8 category
    );
    event AttestationWithdrawn(bytes32 indexed agent, bytes32 indexed digest);
    event AttestationApproved(bytes32 indexed agent, bytes32 indexed digest);
    event VerificationSet(bytes32 indexed agent, bool verified);
    event Listed(bytes32 indexed agent, uint256 bond);
    event Delisted(bytes32 indexed agent);
    event BondReturned(bytes32 indexed agent, uint256 amount);
    event PayoutSet(bytes32 indexed agent, address payout);
    event BondSet(address token, uint256 amount);

    error AlreadyRegistered();
    error NotAgentAccount();
    error WrongState();
    error VerificationClosed();
    error BadValue();

    error NotReviewer();
    error InvalidAttestation();

    /// @param reviewer_ Independent reviewer. Zero keeps verification closed permanently.
    constructor(address owner_, address reviewer_) Ownable(owner_) {
        if (owner_ == reviewer_) revert BadValue();
        reviewer = reviewer_;
    }

    error OwnershipRequired();

    function renounceOwnership() public pure override {
        revert OwnershipRequired();
    }

    function transferOwnership(address next) public override onlyOwner {
        if (next != address(0) && next == reviewer) revert BadValue();
        super.transferOwnership(next);
    }

    function bindTrials(address registry_) external onlyOwner {
        if (address(trials) != address(0) || registry_ == address(0)) revert WrongState();
        TrialRegistry registry = TrialRegistry(registry_);
        PolicyModule module = PolicyModule(registry.module());
        if (
            address(registry.agents()) != address(this) || address(module.trials()) != registry_
                || address(module.agents()) != address(this) || module.guard() != registry.guard()
        ) revert BadValue();
        trials = registry;
        emit TrialsBound(registry_);
    }

    /// @notice Applies to new listings. Existing bonds keep the token and amount they were posted with.
    function setBond(address token, uint256 amount) external onlyOwner {
        if (amount != 0 && token.code.length == 0) revert BadValue();
        bondToken = token;
        bondAmount = amount;
        emit BondSet(token, amount);
    }

    function agentId(address account, string calldata model, bytes32 promptHash)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(account, model, promptHash));
    }

    /// @notice Registers an agent that trades from the calling account.
    function register(string calldata model, bytes32 promptHash, address payout, string calldata uri)
        external
        returns (bytes32 agent)
    {
        if (
            payout == address(0) || bytes(model).length == 0 || bytes(model).length > 128
                || bytes(uri).length > 2048
        ) revert BadValue();
        agent = agentId(msg.sender, model, promptHash);
        if (_agents[agent].account != address(0)) revert AlreadyRegistered();
        _agents[agent].account = msg.sender;
        _agents[agent].payout = payout;
        emit Registered(agent, msg.sender, model, promptHash, uri);
        emit PayoutSet(agent, payout);
    }

    function list(bytes32 agent) external {
        Agent storage a = _own(agent);
        if (a.listedAt != 0 || (block.chainid == ROBINHOOD_MAINNET && bondAmount == 0)) revert WrongState();
        a.listedAt = uint40(block.timestamp);
        a.delistedAt = 0;
        a.bondToken = bondToken;
        a.bond = bondAmount;
        emit Listed(agent, a.bond);
        if (a.bond != 0) IERC20(a.bondToken).safeTransferFrom(msg.sender, address(this), a.bond);
    }

    /// @dev The reviewer certifies ownership, screening, completeness and confidence. The chain
    ///      independently checks the registration, elapsed time and distinct follower accounts with fills.
    function attest(
        bytes32 agent,
        bytes32 trialId,
        bytes32 methodHash,
        bytes32 reportHash,
        uint40 startsAt,
        uint40 reviewedThrough,
        uint40 expiresAt,
        uint32 filledOwners,
        uint32 periods,
        uint8 category,
        bool complete,
        bool confident
    ) external {
        if (msg.sender != reviewer || reviewer == address(0) || _related(agent, reviewer)) {
            revert NotReviewer();
        }
        if (!isListed(agent) || address(trials) == address(0)) revert WrongState();
        (bytes32 registered, bytes32 rulesHash, uint40 start,, uint40 end,,) = trials.trials(trialId);
        uint40 reached = trials.cohortReachedAt(trialId, filledOwners);
        if (
            registered != agent || startsAt != start || startsAt < _agents[agent].listedAt || methodHash == 0
                || reportHash == 0 || !complete || !confident || filledOwners < 5 || reached == 0
                || reached > reviewedThrough || reviewedThrough < startsAt + 30 days
                || reviewedThrough > block.timestamp || reviewedThrough > end || expiresAt <= block.timestamp
                || !_enoughPeriods(startsAt, reviewedThrough, periods, category)
        ) revert InvalidAttestation();

        _clear(agent);
        bytes32 digest = keccak256(
            abi.encode(
                block.chainid, address(this), address(trials), reviewer, ++_revision, rulesHash, msg.data
            )
        );
        attestationDigest[agent] = digest;
        validUntil[agent] = expiresAt;
        emit Attested(
            agent,
            trialId,
            digest,
            methodHash,
            reportHash,
            startsAt,
            reviewedThrough,
            expiresAt,
            filledOwners,
            periods,
            category
        );
    }

    function _enoughPeriods(uint40 start, uint40 end, uint32 periods, uint8 category)
        private
        view
        returns (bool)
    {
        SessionCalendar calendar = trials.guard().calendar();
        if (category == 1) return periods >= 8 && periods <= (end - start) / 1 weeks;
        if (category == 2) return periods >= 3 && periods <= calendar.elapsedMonths(start, end);
        if (category != 0 || periods < 20) return false;
        (, uint256 first,) = calendar.sessionAt(start);
        (, uint256 last,) = calendar.sessionAt(end);
        for (uint256 day = first; day <= last; ++day) {
            if (calendar.dayKind(day) != SessionCalendar.DayKind.Closed && --periods == 0) return true;
        }
        return false;
    }

    function approveAttestation(bytes32 agent, bytes32 digest) external onlyOwner {
        if (
            digest == 0 || digest != attestationDigest[agent] || block.timestamp >= validUntil[agent]
                || _related(agent, msg.sender) || _related(agent, reviewer) || !isListed(agent)
        ) revert InvalidAttestation();
        _approved[agent] = true;
        emit AttestationApproved(agent, digest);
        emit VerificationSet(agent, true);
    }

    function verified(bytes32 agent) external view returns (bool) {
        return _approved[agent] && block.timestamp < validUntil[agent] && !_related(agent, reviewer)
            && !_related(agent, owner());
    }

    function _related(bytes32 agent, address who) private view returns (bool) {
        Agent storage a = _agents[agent];
        return who == a.account || who == a.payout;
    }

    function withdrawAttestation(bytes32 agent) external {
        if (msg.sender != reviewer || reviewer == address(0)) revert NotReviewer();
        if (attestationDigest[agent] == 0) revert WrongState();
        _clear(agent);
    }

    function _clear(bytes32 agent) private {
        bytes32 digest = attestationDigest[agent];
        if (digest != 0) {
            delete attestationDigest[agent];
            emit AttestationWithdrawn(agent, digest);
        }
        delete validUntil[agent];
        if (_approved[agent]) {
            delete _approved[agent];
            emit VerificationSet(agent, false);
        }
    }

    /// @notice Production approvals require an exact attestation digest. Owners may always withdraw.
    function setVerified(bytes32 agent, bool approved) external onlyOwner {
        if (!isListed(agent)) revert WrongState();
        if (!approved) return _clear(agent);
        if (!_canVerify(agent)) revert VerificationClosed();
        validUntil[agent] = type(uint40).max;
        _approved[agent] = true;
        emit VerificationSet(agent, true);
    }

    function _canVerify(bytes32) internal view virtual returns (bool) {
        return false;
    }

    function delist(bytes32 agent) external {
        Agent storage a = _own(agent);
        if (!isListed(agent)) revert WrongState();
        _clear(agent);
        a.delistedAt = uint40(block.timestamp);
        emit Delisted(agent);
    }

    /// @notice Returns the bond once the cooldown is over. The agent can be listed again afterwards.
    function withdrawBond(bytes32 agent) external {
        Agent storage a = _own(agent);
        if (a.delistedAt == 0 || block.timestamp < a.delistedAt + COOLDOWN) revert WrongState();
        uint256 amount = a.bond;
        a.bond = 0;
        a.listedAt = 0;
        a.delistedAt = 0;
        emit BondReturned(agent, amount);
        if (amount != 0) IERC20(a.bondToken).safeTransfer(msg.sender, amount);
    }

    function setPayout(bytes32 agent, address payout) external {
        if (payout == address(0)) revert BadValue();
        _own(agent).payout = payout;
        if (payout == reviewer || payout == owner()) _clear(agent);
        emit PayoutSet(agent, payout);
    }

    function accountOf(bytes32 agent) external view returns (address) {
        return _agents[agent].account;
    }

    function payoutOf(bytes32 agent) external view returns (address) {
        return _agents[agent].payout;
    }

    function isListed(bytes32 agent) public view returns (bool) {
        Agent storage a = _agents[agent];
        return a.listedAt != 0 && a.delistedAt == 0;
    }

    function _own(bytes32 agent) private view returns (Agent storage a) {
        a = _agents[agent];
        if (a.account != msg.sender) revert NotAgentAccount();
    }
}
