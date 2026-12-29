import XCTest
@testable import ZeroZeroFood

final class DailySleepTotalsTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Lisbon")!
        return calendar
    }

    private func date(_ day: Int, _ hour: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!
    }

    func testMergesOverlapAndSplitsAtMidnightWithoutCountingGaps() throws {
        let window = try XCTUnwrap(DailyFeedbackHealthWindow(from: date(13), through: date(15), calendar: calendar))
        let intervals = [
            DateInterval(start: date(13, 23), end: date(14, 5)),
            DateInterval(start: date(13, 22), end: date(14, 3)),
            DateInterval(start: date(14, 6), end: date(14, 7)),
        ]
        let totals = DailySleepTotals.minutesByDay(asleepIntervals: intervals, in: window, calendar: calendar)
        XCTAssertEqual(totals, [date(13): 120, date(14): 360])
    }

    func testClipsToLocalDayAndMiddayCutoffAcrossDaylightSavingChange() throws {
        let capture = date(25, 4)
        let window = try XCTUnwrap(DailyFeedbackHealthWindow(from: capture, through: capture,
                                                            capturedAt: capture, calendar: calendar))
        let intervals = [DateInterval(start: date(24, 23), end: date(25, 7))]
        let totals = DailySleepTotals.minutesByDay(asleepIntervals: intervals, in: window, calendar: calendar)
        XCTAssertEqual(totals, [date(25): 300])
    }
}
