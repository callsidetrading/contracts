// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

uint8 constant REGULAR = 1;
uint8 constant EXTENDED = 2;
uint8 constant OVERNIGHT = 4;
uint8 constant CLOSED = 8;

/// @notice US equity sessions in New York time. A trading day runs from 20:00 the evening before to 20:00.
/// @dev The owner lists holidays and early closes, then publishes the year. An unpublished year counts as closed, when
///      only tokens with a round-the-clock feed can trade.
contract SessionCalendar is Ownable2Step {
    uint256 private constant DAY = 1 days;

    enum DayKind {
        Full,
        Early,
        Closed
    }

    mapping(uint256 day => DayKind) public special;
    mapping(uint256 year => bool) public published;

    event DaySet(uint256 indexed day, DayKind kind);
    event YearPublished(uint256 indexed year);

    constructor(address owner_) Ownable(owner_) {}

    error OwnershipRequired();

    function renounceOwnership() public pure override {
        revert OwnershipRequired();
    }

    function setDays(uint256[] calldata days_, DayKind kind) external onlyOwner {
        for (uint256 i; i < days_.length; ++i) {
            special[days_[i]] = kind;
            emit DaySet(days_[i], kind);
        }
    }

    function publishYear(uint256 year) external onlyOwner {
        published[year] = true;
        emit YearPublished(year);
    }

    function dayKind(uint256 day) public view returns (DayKind) {
        uint256 dow = (day + 4) % 7;
        if (dow == 0 || dow == 6) return DayKind.Closed;
        (uint256 year,) = _yearStart(day);
        if (!published[year]) return DayKind.Closed;
        return special[day];
    }

    /// @return session One of REGULAR, EXTENDED, OVERNIGHT or CLOSED.
    /// @return tradingDay Days since the epoch of the trading day `ts` belongs to.
    /// @return freshAfter When the market reopened into this trading day, or 0 if the day before traded in full or
    ///         the market is closed at `ts`.
    ///         A 24/5 price older than this predates the closure.
    function sessionAt(uint256 ts)
        public
        view
        returns (uint8 session, uint256 tradingDay, uint256 freshAfter)
    {
        uint256 local = ts - nyOffset(ts);
        uint256 tod = local % DAY;
        tradingDay = local / DAY + (tod >= 20 hours ? 1 : 0);

        DayKind kind = dayKind(tradingDay);
        if (kind == DayKind.Closed) return (CLOSED, tradingDay, 0);

        if (dayKind(tradingDay - 1) != DayKind.Full) {
            uint256 start = tradingDay * DAY - 4 hours;
            freshAfter = start + nyOffset(start + 5 hours);
        }

        if (tod >= 20 hours || tod < 4 hours) return (OVERNIGHT, tradingDay, freshAfter);
        if (tod < 9.5 hours) return (EXTENDED, tradingDay, freshAfter);

        bool early = kind == DayKind.Early;
        if (tod < (early ? 13 hours : 16 hours)) return (REGULAR, tradingDay, freshAfter);
        if (early && tod >= 17 hours) return (CLOSED, tradingDay, 0);
        return (EXTENDED, tradingDay, freshAfter);
    }

    /// @notice Seconds New York is behind UTC. Summer time runs from 07:00 UTC on the second Sunday of March
    ///         to 06:00 UTC on the first Sunday of November.
    function nyOffset(uint256 ts) public pure returns (uint256) {
        (uint256 year, uint256 jan1) = _yearStart(ts / DAY);
        uint256 mar1 = jan1 + 59 + (_isLeap(year) ? 1 : 0);
        uint256 nov1 = mar1 + 245;
        uint256 start = (_firstSunday(mar1) + 7) * DAY + 7 hours;
        uint256 end = _firstSunday(nov1) * DAY + 6 hours;
        return ts >= start && ts < end ? 4 hours : 5 hours;
    }

    /// @notice Whole UTC calendar months from `from` to `through`. A month is complete once `through` reaches the day of
    ///         the month that `from` is on.
    function elapsedMonths(uint256 from, uint256 through) external pure returns (uint256) {
        (uint256 start, uint256 first) = _month(from / DAY);
        (uint256 end, uint256 last) = _month(through / DAY);
        if (end <= start) return 0;
        return end - start - (last < first ? 1 : 0);
    }

    function _month(uint256 day) private pure returns (uint256 month, uint256 offset) {
        (uint256 year, uint256 jan1) = _yearStart(day);
        uint8[12] memory lengths = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
        if (_isLeap(year)) lengths[1] = 29;
        offset = day - jan1;
        while (offset >= lengths[month]) {
            offset -= lengths[month];
            ++month;
        }
        month += 12 * year;
    }

    function _firstSunday(uint256 monthStart) private pure returns (uint256) {
        return monthStart + (7 - ((monthStart + 4) % 7)) % 7;
    }

    function _isLeap(uint256 y) private pure returns (bool) {
        return y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    }

    function _yearStart(uint256 day) private pure returns (uint256 year, uint256 jan1) {
        year = 1970 + day / 366;
        while (true) {
            uint256 next = _daysBefore(year + 1);
            if (day < next) return (year, _daysBefore(year));
            ++year;
        }
    }

    function _daysBefore(uint256 year) private pure returns (uint256) {
        uint256 p = year - 1;
        return (year - 1970) * 365 + (p / 4 - p / 100 + p / 400) - 477;
    }
}
