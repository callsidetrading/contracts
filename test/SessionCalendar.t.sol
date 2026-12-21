// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {CLOSED, REGULAR, SessionCalendar} from "../src/SessionCalendar.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Test} from "forge-std/Test.sol";

contract SessionCalendarTest is Test {
    SessionCalendar calendar = new SessionCalendar(address(this));

    /// @dev Callside's services have the same calendar in TypeScript, and these vectors were made with it.
    function test_matchesTypeScriptCalendar() public {
        string memory json = vm.readFile("test/vectors/calendar.json");
        uint256[] memory years_ = vm.parseJsonUintArray(json, ".years");
        for (uint256 i; i < years_.length; ++i) {
            calendar.publishYear(years_[i]);
        }
        calendar.setDays(vm.parseJsonUintArray(json, ".closed"), SessionCalendar.DayKind.Closed);
        calendar.setDays(vm.parseJsonUintArray(json, ".early"), SessionCalendar.DayKind.Early);

        uint256[] memory ts = vm.parseJsonUintArray(json, ".ts");
        uint256[] memory session = vm.parseJsonUintArray(json, ".session");
        uint256[] memory day = vm.parseJsonUintArray(json, ".tradingDay");
        uint256[] memory fresh = vm.parseJsonUintArray(json, ".freshAfter");
        assertGt(ts.length, 1500);
        for (uint256 i; i < ts.length; ++i) {
            (uint8 s, uint256 d, uint256 f) = calendar.sessionAt(ts[i]);
            assertEq(s, session[i], vm.toString(ts[i]));
            assertEq(d, day[i], vm.toString(ts[i]));
            assertEq(f, fresh[i], vm.toString(ts[i]));
        }
    }

    function test_unpublishedYearIsClosed() public {
        uint256 weekday = 1_797_433_200;
        (uint8 s,,) = calendar.sessionAt(weekday);
        assertEq(s, CLOSED);
        calendar.publishYear(2026);
        (s,,) = calendar.sessionAt(weekday);
        assertEq(s, REGULAR);
    }

    function test_onlyOwner() public {
        vm.startPrank(address(1));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(1)));
        calendar.publishYear(2026);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(1)));
        calendar.setDays(new uint256[](1), SessionCalendar.DayKind.Closed);
    }

    function testFuzz_neverReverts(uint256 ts) public view {
        calendar.sessionAt(bound(ts, 1_600_000_000, 7_000_000_000));
    }
}
