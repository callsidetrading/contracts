// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CLOSED, REGULAR, SessionCalendar} from "./SessionCalendar.sol";
import {ROBINHOOD_MAINNET, UniverseRegistry} from "./UniverseRegistry.sol";
import {IAggregator, IBeacon, IStockToken} from "./interfaces/IExternal.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

/// @notice A price signed by the registry's reference signer, for tokens without a Chainlink feed.
struct SignedRef {
    address token;
    uint256 price;
    uint256 at;
    bytes signature;
}

/// @notice Decides whether a token may trade now and at what reference price. Prices are USD per whole token,
///         18 decimals, already adjusted for the token's multiplier.
/// @dev Ages are measured in block time. After the chain itself has stood still, the first blocks can still see a price
///      from before that.
contract PriceGuard {
    uint256 public constant HEARTBEAT = 1 days + 10 minutes;
    uint256 public constant REGULAR_AGE = 1 hours;
    uint256 public constant OTHER_AGE = 4 hours;
    uint256 public constant VALUATION_AGE = 5 days;
    uint256 public constant SIGNED_REF_AGE = 60;
    uint256 public constant ACTION_LEAD = 10 minutes;

    SessionCalendar public immutable calendar;
    UniverseRegistry public immutable registry;

    error NotListed(address token);
    error Halted(address token);
    error SessionNotAllowed(address token, uint8 session);
    error NoReference(address token);
    error IssuerPaused(address token);
    error MultiplierChange(address token, uint256 effectiveAt);
    error ImplementationNotReviewed(address implementation);

    constructor(SessionCalendar calendar_, UniverseRegistry registry_) {
        calendar = calendar_;
        registry = registry_;
    }

    function session() external view returns (uint8 s, uint256 tradingDay) {
        (s, tradingDay,) = calendar.sessionAt(block.timestamp);
    }

    /// @notice Reference price for a fill happening now. Reverts with the reason when the token must not trade.
    /// @return price USD per whole token, 18 decimals.
    /// @return slackBps Extra tolerance for the feed's own update threshold. Zero for signed references.
    function stockPrice(address token, SignedRef calldata ref)
        external
        view
        returns (uint256 price, uint256 slackBps)
    {
        UniverseRegistry.Token memory t = registry.tokenInfo(token);
        if (!t.listed) revert NotListed(token);
        if (t.halted || registry.allHalted()) revert Halted(token);

        address implementation = IBeacon(registry.beacon()).implementation();
        if (implementation != registry.approvedImplementation()) {
            revert ImplementationNotReviewed(implementation);
        }
        if (IStockToken(token).paused() || IStockToken(token).oraclePaused()) revert IssuerPaused(token);

        (uint8 s,, uint256 freshAfter) = calendar.sessionAt(block.timestamp);
        if (t.sessions & s == 0) revert SessionNotAllowed(token, s);

        uint256 effectiveAt = IStockToken(token).effectiveAt();
        if (effectiveAt > block.timestamp && effectiveAt <= block.timestamp + ACTION_LEAD) {
            revert MultiplierChange(token, effectiveAt);
        }
        // A price from before the multiplier changed still describes the old token. The token only tells its latest change,
        // so of two close together this sees the second. Callside's services follow both.
        bool changed = effectiveAt != 0 && effectiveAt <= block.timestamp;
        if (changed && effectiveAt > freshAfter) freshAfter = effectiveAt;

        uint256 at;
        if (t.feed == address(0) && t.feed247 == address(0)) {
            if (s == CLOSED || block.chainid == ROBINHOOD_MAINNET) revert NoReference(token);
            (price, at) = _signed(token, ref);
            if (at + SIGNED_REF_AGE < block.timestamp) revert NoReference(token);
        } else {
            uint256 maxAge = s == REGULAR ? REGULAR_AGE : OTHER_AGE;
            slackBps = registry.feedSlackBps();
            if (s != CLOSED) (price, at) = _fresh(t.feed, freshAfter, maxAge);
            if (price == 0) (price, at) = _fresh(t.feed247, freshAfter, maxAge);
        }
        if (price == 0 || at < freshAfter) {
            if (changed && effectiveAt == freshAfter) revert MultiplierChange(token, effectiveAt);
            revert NoReference(token);
        }
    }

    function cashPrice(address token) external view returns (uint256 price) {
        UniverseRegistry.Cash memory c = registry.cashInfo(token);
        if (c.feed == address(0)) revert NotListed(token);
        (price,) = _fresh(c.feed, 0, HEARTBEAT);
        if (price == 0) revert NoReference(token);
    }

    /// @notice Last known value for portfolio maths. Unknown values block buys while the account holds the asset.
    function valuationPrice(address token) external view returns (uint256) {
        UniverseRegistry.Token memory t = registry.tokenInfo(token);
        if (!t.listed) {
            (uint256 cash, uint256 at_) = _tryRead(registry.cashInfo(token).feed);
            return at_ + HEARTBEAT < block.timestamp ? 0 : cash;
        }
        (uint256 a, uint256 atA) = _tryRead(t.feed);
        (uint256 b, uint256 atB) = _tryRead(t.feed247);
        (uint256 price, uint256 at) = atB > atA ? (b, atB) : (a, atA);
        return at + VALUATION_AGE < block.timestamp ? 0 : price;
    }

    function signedRefDigest(address token, uint256 price, uint256 at) public view returns (bytes32) {
        return MessageHashUtils.toEthSignedMessageHash(
            keccak256(abi.encode("callside.ref.v1", block.chainid, address(this), token, price, at))
        );
    }

    function _signed(address token, SignedRef calldata ref) private view returns (uint256, uint256) {
        address signer = registry.refSigner();
        if (signer == address(0) || ref.token != token || ref.at > block.timestamp) return (0, 0);
        (address got, ECDSA.RecoverError err,) =
            ECDSA.tryRecover(signedRefDigest(token, ref.price, ref.at), ref.signature);
        if (err != ECDSA.RecoverError.NoError || got != signer) return (0, 0);
        return (ref.price, ref.at);
    }

    function _fresh(address feed, uint256 freshAfter, uint256 maxAge)
        private
        view
        returns (uint256, uint256)
    {
        (uint256 price, uint256 at) = _read(feed);
        if (at + maxAge < block.timestamp || at < freshAfter) return (0, 0);
        return (price, at);
    }

    /// @dev `_read` for valuation only: a feed that reverts gives no price instead of an error.
    function _tryRead(address feed) private view returns (uint256, uint256) {
        if (feed == address(0)) return (0, 0);
        try IAggregator(feed).latestRoundData() returns (uint80, int256 answer, uint256, uint256 at, uint80) {
            try IAggregator(feed).decimals() returns (uint8 d) {
                if (answer > 0 && at > 0 && at <= block.timestamp && d <= 18) {
                    return (uint256(answer) * 10 ** (18 - d), at);
                }
            } catch {}
        } catch {}
        return (0, 0);
    }

    function _read(address feed) private view returns (uint256, uint256) {
        if (feed == address(0)) return (0, 0);
        (, int256 answer,, uint256 at,) = IAggregator(feed).latestRoundData();
        if (answer <= 0 || at == 0 || at > block.timestamp) return (0, 0);
        return (uint256(answer) * 10 ** (18 - IAggregator(feed).decimals()), at);
    }
}
