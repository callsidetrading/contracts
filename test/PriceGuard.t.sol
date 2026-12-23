// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {PriceGuard, SignedRef} from "../src/PriceGuard.sol";
import {Base} from "./Base.t.sol";
import {MockStockToken} from "./mocks/Mocks.sol";

contract PriceGuardTest is Base {
    uint256 constant SUNDAY_REOPEN = 1_797_814_800; // 2026-12-21 01:00 UTC, Sunday 20:00 in New York

    function _price(MockStockToken t) internal view returns (uint256 p, uint256 slack) {
        SignedRef memory none;
        return guard.stockPrice(address(t), none);
    }

    function _expect(MockStockToken t, bytes memory reason) internal {
        SignedRef memory none;
        vm.expectRevert(reason);
        guard.stockPrice(address(t), none);
    }

    function _noRef(MockStockToken t) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(PriceGuard.NoReference.selector, address(t));
    }

    function test_scalesTo18Decimals() public view {
        (uint256 p, uint256 slack) = _price(nvda);
        assertEq(p, 142e18);
        assertEq(slack, 50);
    }

    function test_staleFeedHolds() public {
        _warp(vm.getBlockTimestamp() + 1 hours);
        _price(spy);
        _warp(vm.getBlockTimestamp() + 1);
        _expect(spy, _noRef(spy));
    }

    function test_fallsBackTo247Feed() public {
        _warp(vm.getBlockTimestamp() + 1 days + 11 minutes);
        nvdaFeed247.set(143e8, vm.getBlockTimestamp());
        (uint256 p,) = _price(nvda);
        assertEq(p, 143e18);
    }

    function test_reopenNeedsAPrintFromAfterTheClosure() public {
        vm.warp(SUNDAY_REOPEN - 2 hours);
        spyFeed.set(600e8, vm.getBlockTimestamp());
        _warp(SUNDAY_REOPEN + 30);
        _expect(spy, _noRef(spy));
        spyFeed.set(601e8, SUNDAY_REOPEN + 31);
        _warp(SUNDAY_REOPEN + 31);
        (uint256 p,) = _price(spy);
        assertEq(p, 601e18);
    }

    function test_weekendUsesOnlyThe247Feed() public {
        _warp(SATURDAY);
        nvdaFeed.set(999e8, SATURDAY);
        nvdaFeed247.set(141e8, SATURDAY);
        (uint256 p,) = _price(nvda);
        assertEq(p, 141e18);
        _expect(spy, abi.encodeWithSelector(PriceGuard.SessionNotAllowed.selector, address(spy), 8));
    }

    function test_multiplierChange() public {
        uint256 at = vm.getBlockTimestamp() + 1 hours;
        nvda.updateMultiplier(1.01e18, at);
        _price(nvda);
        _warp(at - 10 minutes);
        _expect(nvda, abi.encodeWithSelector(PriceGuard.MultiplierChange.selector, address(nvda), at));
        _warp(at + 5 minutes);
        _expect(nvda, abi.encodeWithSelector(PriceGuard.MultiplierChange.selector, address(nvda), at));
        nvdaFeed.set(143e8, at + 5 minutes);
        (uint256 p,) = _price(nvda);
        assertEq(p, 143e18);
    }

    function test_issuerPauseStopsPricing() public {
        nvda.pauseOracle();
        _expect(nvda, abi.encodeWithSelector(PriceGuard.IssuerPaused.selector, address(nvda)));
        nvda.unpauseOracle();
        issuer.setPaused(true);
        _expect(nvda, abi.encodeWithSelector(PriceGuard.IssuerPaused.selector, address(nvda)));
        issuer.setPaused(false);
        _price(nvda);
    }

    function test_beaconUpgradeHoldsEverythingUntilReviewed() public {
        address next = address(new MockStockToken(issuer));
        beacon.upgradeTo(next);
        bytes memory reason = abi.encodeWithSelector(PriceGuard.ImplementationNotReviewed.selector, next);
        _expect(nvda, reason);
        _expect(spy, reason);
        _change(abi.encodeCall(registry.setIssuer, (address(beacon), next)));
        _price(nvda);
    }

    function test_haltStopsOneTokenOrAll() public {
        vm.prank(guardian);
        registry.halt(address(nvda));
        _expect(nvda, abi.encodeWithSelector(PriceGuard.Halted.selector, address(nvda)));
        _price(spy);
        vm.prank(guardian);
        registry.haltAll();
        _expect(spy, abi.encodeWithSelector(PriceGuard.Halted.selector, address(spy)));
    }

    function test_unlisted() public {
        MockStockToken other = _stock("OTHER");
        _expect(other, abi.encodeWithSelector(PriceGuard.NotListed.selector, address(other)));
        vm.expectRevert(abi.encodeWithSelector(PriceGuard.NotListed.selector, address(other)));
        guard.cashPrice(address(other));
        assertEq(guard.valuationPrice(address(other)), 0);
    }

    function test_signedReference() public {
        SignedRef memory ref = _signedRef(address(thin), 20e18, vm.getBlockTimestamp());
        (uint256 p, uint256 slack) = guard.stockPrice(address(thin), ref);
        assertEq(p, 20e18);
        assertEq(slack, 0);

        ref.price = 21e18;
        vm.expectRevert(_noRef(thin));
        guard.stockPrice(address(thin), ref);

        ref = _signedRef(address(nvda), 20e18, vm.getBlockTimestamp());
        vm.expectRevert(_noRef(thin));
        guard.stockPrice(address(thin), ref);

        ref = _signedRef(address(thin), 20e18, vm.getBlockTimestamp() - 61);
        vm.expectRevert(_noRef(thin));
        guard.stockPrice(address(thin), ref);

        ref = _signedRef(address(thin), 20e18, vm.getBlockTimestamp() + 1);
        vm.expectRevert(_noRef(thin));
        guard.stockPrice(address(thin), ref);

        _change(abi.encodeCall(registry.setRefSigner, (address(0))));
        ref = _signedRef(address(thin), 20e18, vm.getBlockTimestamp());
        vm.expectRevert(_noRef(thin));
        guard.stockPrice(address(thin), ref);
    }

    /// @dev A signed price cannot override a Chainlink feed.
    function test_signedReferenceIgnoredWhenAFeedExists() public view {
        (uint256 p,) =
            guard.stockPrice(address(nvda), _signedRef(address(nvda), 1e18, vm.getBlockTimestamp()));
        assertEq(p, 142e18);
    }

    function test_aTokenWithOnlyThe247FeedUsesIt() public {
        _change(
            abi.encodeCall(registry.setToken, (address(nvda), true, 15, address(0), address(nvdaFeed247)))
        );
        (uint256 price,) = _price(nvda);
        assertEq(price, 142e18);
    }

    function test_badAnswersAreNotPrices() public {
        spyFeed.set(0, vm.getBlockTimestamp());
        _expect(spy, _noRef(spy));
        spyFeed.set(-1, vm.getBlockTimestamp());
        _expect(spy, _noRef(spy));
        spyFeed.set(600e8, vm.getBlockTimestamp() + 1);
        _expect(spy, _noRef(spy));
    }

    function test_zeroTimestampIsInvalidEvenInsideTheFreshnessWindow() public {
        vm.warp(1 hours);
        spyFeed.set(600e8, 0);
        usdgFeed.set(1e8, 0);
        assertEq(guard.valuationPrice(address(spy)), 0);
        assertEq(guard.valuationPrice(address(usdg)), 0);
        vm.expectRevert(abi.encodeWithSelector(PriceGuard.NoReference.selector, address(usdg)));
        guard.cashPrice(address(usdg));
    }

    function test_valuationOutlivesTheSession() public {
        _warp(vm.getBlockTimestamp() + 4 days);
        assertEq(guard.valuationPrice(address(spy)), 600e18);
        _warp(vm.getBlockTimestamp() + 2 days);
        assertEq(guard.valuationPrice(address(spy)), 0);
    }

    function test_closedSessionRejectsSignedPricesEvenWhenAllowedBySessionMask() public {
        _change(abi.encodeCall(registry.setToken, (address(thin), true, 15, address(0), address(0))));
        _warp(SATURDAY);
        SignedRef memory ref = _signedRef(address(thin), 20e18, SATURDAY);
        vm.expectRevert(_noRef(thin));
        guard.stockPrice(address(thin), ref);
    }

    function test_mainnetNeverTradesOnASingleSignature() public {
        vm.chainId(4663);
        SignedRef memory ref = _signedRef(address(thin), 20e18, vm.getBlockTimestamp());
        vm.expectRevert(_noRef(thin));
        guard.stockPrice(address(thin), ref);
    }

    function test_overnightFeedExpiresAfterFourHours() public {
        uint256 at = WEEKDAY + 10 hours;
        _warp(at);
        spyFeed.set(600e8, at);
        _warp(at + 4 hours);
        _price(spy);
        _warp(at + 4 hours + 1);
        _expect(spy, _noRef(spy));
    }
}
