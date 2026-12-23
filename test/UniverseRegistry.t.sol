// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {UniverseRegistry} from "../src/UniverseRegistry.sol";
import {Base} from "./Base.t.sol";

contract UniverseRegistryTest is Base {
    bytes[] calls;

    function setUp() public override {
        super.setUp();
        calls.push(abi.encodeCall(registry.setFee, (20)));
    }

    function _propose() internal returns (bytes32 sha, uint256 n) {
        n = registry.nonce();
        vm.prank(curatorA);
        sha = registry.propose(calls, "ipfs://evidence");
    }

    function test_twoPeopleAndADelay() public {
        (bytes32 sha, uint256 n) = _propose();
        assertEq(sha, sha256(abi.encode(block.chainid, address(registry), n, calls)));

        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(curatorA);
        vm.expectRevert(UniverseRegistry.SameCurator.selector);
        registry.execute(calls, n);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(UniverseRegistry.NotCurator.selector);
        registry.execute(calls, n);

        vm.startPrank(curatorB);
        registry.execute(calls, n);
        assertEq(registry.feeBps(), 20);
        vm.expectRevert(UniverseRegistry.UnknownChange.selector);
        registry.execute(calls, n);
    }

    function test_notBeforeTheDelayNorAfterExpiry() public {
        (, uint256 n) = _propose();
        uint256 t = vm.getBlockTimestamp();
        vm.startPrank(curatorB);
        vm.warp(t + 1 days - 1);
        vm.expectRevert(UniverseRegistry.NotReady.selector);
        registry.execute(calls, n);
        vm.warp(t + 31 days + 1);
        vm.expectRevert(UniverseRegistry.Expired.selector);
        registry.execute(calls, n);
    }

    function test_proposerAndGuardianCanCancel() public {
        address[2] memory who = [guardian, curatorA];
        for (uint256 i; i < who.length; ++i) {
            (bytes32 sha, uint256 n) = _propose();
            vm.prank(curatorC);
            vm.expectRevert(UniverseRegistry.NotProposer.selector);
            registry.cancel(sha);
            vm.prank(who[i]);
            registry.cancel(sha);
            vm.warp(vm.getBlockTimestamp() + 1 days);
            vm.prank(curatorB);
            vm.expectRevert(UniverseRegistry.UnknownChange.selector);
            registry.execute(calls, n);
        }
    }

    /// @dev A leaked guardian key can stop trading and drop changes, but two curators can always replace it.
    function test_guardianCannotKeepItsSeat() public {
        bytes[] memory swap = new bytes[](1);
        address next = makeAddr("next guardian");
        swap[0] = abi.encodeCall(registry.setGuardian, (next));
        uint256 n = registry.nonce();
        vm.prank(curatorA);
        bytes32 sha = registry.propose(swap, "");
        vm.prank(guardian);
        vm.expectRevert(UniverseRegistry.NotProposer.selector);
        registry.cancel(sha);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(curatorB);
        registry.execute(swap, n);
        assertEq(registry.guardian(), next);
    }

    function test_neverFewerThanThreeCurators() public {
        address[] memory two = new address[](2);
        (two[0], two[1]) = (curatorA, curatorB);
        vm.expectRevert(UniverseRegistry.TooFewCurators.selector);
        new UniverseRegistry(two, guardian, 0);
    }

    function test_twoCuratorsReplaceAThird() public {
        bytes[] memory lost = new bytes[](2);
        address d = makeAddr("curator d");
        lost[0] = abi.encodeCall(registry.setCurator, (d, true));
        lost[1] = abi.encodeCall(registry.setCurator, (curatorC, false));
        uint256 n = registry.nonce();
        vm.prank(curatorA);
        registry.propose(lost, "curator c lost their key");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(curatorB);
        registry.execute(lost, n);
        assertTrue(registry.isCurator(d));
        assertFalse(registry.isCurator(curatorC));
        assertEq(registry.curatorCount(), 3);
    }

    function test_removedCuratorsProposalDies() public {
        (, uint256 n) = _propose();
        address c = makeAddr("curator d");
        _change(abi.encodeCall(registry.setCurator, (c, true)));
        bytes[] memory drop = new bytes[](1);
        drop[0] = abi.encodeCall(registry.setCurator, (curatorA, false));
        uint256 m = registry.nonce();
        vm.prank(curatorB);
        registry.propose(drop, "");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.startPrank(c);
        registry.execute(drop, m);
        vm.expectRevert(UniverseRegistry.ProposerRemoved.selector);
        registry.execute(calls, n);
    }

    function test_settersOnlyThroughChanges() public {
        vm.startPrank(curatorA);
        vm.expectRevert(UniverseRegistry.NotSelf.selector);
        registry.setFee(1);
        vm.expectRevert(UniverseRegistry.NotSelf.selector);
        registry.resumeAll();
        vm.expectRevert(UniverseRegistry.NotSelf.selector);
        registry.setToken(address(1), true, 7, address(1), address(0));
    }

    function test_bootstrapRunsOnce() public {
        vm.expectRevert(UniverseRegistry.NotCurator.selector);
        registry.bootstrap(calls);
    }

    function test_rejectsSettingsOutOfRange() public {
        _expectFailure(abi.encodeCall(registry.setFee, (31)));
        _expectFailure(abi.encodeCall(registry.setBand, (1, 501)));
        _expectFailure(abi.encodeCall(registry.setFeedSlack, (101)));
        _expectFailure(abi.encodeCall(registry.setDelay, (15 days)));
        _expectFailure(abi.encodeCall(registry.setDelay, (1 days - 1)));
        _expectFailure(abi.encodeCall(registry.setCurator, (curatorA, false)));
        _expectFailure(abi.encodeCall(registry.setToken, (address(usdg), true, 7, address(1), address(0))));
        _expectFailure(abi.encodeCall(registry.setCash, (address(nvda), address(1), 18)));
    }

    function test_guardianHaltsButCannotResume() public {
        vm.startPrank(guardian);
        registry.haltAll();
        vm.expectRevert(UniverseRegistry.NotSelf.selector);
        registry.resumeAll();
        vm.stopPrank();
        _change(abi.encodeCall(registry.resumeAll, ()));
        assertFalse(registry.allHalted());

        vm.expectRevert(UniverseRegistry.NotGuardian.selector);
        registry.halt(address(nvda));
    }

    function test_anyCuratorHaltsAndTwoResume() public {
        bytes[] memory lift = new bytes[](2);
        lift[0] = abi.encodeCall(registry.resume, (address(nvda)));
        lift[1] = abi.encodeCall(registry.resumeAll, ());
        uint256 n = registry.nonce();
        vm.startPrank(curatorC);
        registry.halt(address(nvda));
        registry.haltAll();
        vm.expectRevert(UniverseRegistry.NotSelf.selector);
        registry.resume(address(nvda));
        vm.expectRevert(UniverseRegistry.NotSelf.selector);
        registry.resumeAll();
        registry.propose(lift, "");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(UniverseRegistry.SameCurator.selector);
        registry.execute(lift, n);
        assertTrue(registry.tokenInfo(address(nvda)).halted && registry.allHalted());

        vm.startPrank(curatorA);
        registry.execute(lift, n);
        assertFalse(registry.tokenInfo(address(nvda)).halted || registry.allHalted());
    }

    function _expectFailure(bytes memory call) internal {
        bytes[] memory one = new bytes[](1);
        one[0] = call;
        uint256 n = registry.nonce();
        vm.prank(curatorA);
        registry.propose(one, "");
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(curatorB);
        vm.expectPartialRevert(UniverseRegistry.CallFailed.selector);
        registry.execute(one, n);
    }

    function test_mainnetRequiresDelayAndStockFeeds() public {
        vm.chainId(4663);
        address[] memory curators = new address[](3);
        (curators[0], curators[1], curators[2]) = (curatorA, curatorB, curatorC);
        vm.expectRevert(UniverseRegistry.BadValue.selector);
        new UniverseRegistry(curators, guardian, 1 days - 1);
        UniverseRegistry live = new UniverseRegistry(curators, guardian, 1 days);
        assertEq(live.delay(), 1 days);
        _expectFailure(abi.encodeCall(registry.setToken, (address(thin), true, 7, address(0), address(0))));
    }

    function test_assetsCountEachActiveTokenOnce() public {
        assertEq(registry.assets().length, 5);
        _change(abi.encodeCall(registry.setToken, (address(nvda), true, 7, address(nvdaFeed), address(0))));
        assertEq(registry.assets().length, 5);
        _change(abi.encodeCall(registry.setToken, (address(nvda), false, 0, address(0), address(0))));
        _change(abi.encodeCall(registry.setCash, (address(usdg), address(0), 6)));
        address[] memory assets = registry.assets();
        assertEq(assets.length, 3);
        for (uint256 i; i < assets.length; ++i) {
            assertNotEq(assets[i], address(usdg));
            assertNotEq(assets[i], address(nvda));
        }
    }

    function test_adminRolesCannotBeAbandoned() public {
        vm.startPrank(admin);
        vm.expectRevert(bytes4(keccak256("OwnershipRequired()")));
        agents.renounceOwnership();
        vm.expectRevert(bytes4(keccak256("OwnershipRequired()")));
        calendar.renounceOwnership();
        vm.expectRevert(bytes4(keccak256("OwnershipRequired()")));
        feeRouter.renounceOwnership();
        vm.stopPrank();
        assertEq(agents.owner(), admin);
        assertEq(calendar.owner(), admin);
        assertEq(feeRouter.owner(), admin);
    }
}
