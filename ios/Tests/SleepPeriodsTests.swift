import XCTest
@testable import ZeroZeroFood

final class SleepPeriodsTests: XCTestCase {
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
            DateInterval(start: date(14, 5), end: date(14, 6)),
            DateInterval(start: date(14, 13), end: date(14, 14)),
        ]
        let periods = SleepPeriods.merged(intervals)
        let nap = DateInterval(start: date(14, 13), end: date(14, 14))
        XCTAssertEqual(periods, [DateInterval(start: date(13, 22), end: date(14, 7)), nap])
        XCTAssertEqual(SleepPeriods.byDay(periods, in: window, calendar: calendar), [
            date(13): [DateInterval(start: date(13, 22), end: date(14))],
            date(14): [DateInterval(start: date(14), end: date(14, 7)), nap],
        ])
    }

    func testClipsToLocalDayAndMiddayCutoffAcrossDaylightSavingChange() throws {
        let capture = date(25, 4)
        let window = try XCTUnwrap(DailyFeedbackHealthWindow(from: capture, through: capture,
                                                            capturedAt: capture, calendar: calendar))
        let intervals = [DateInterval(start: date(24, 23), end: date(25, 7))]
        let periods = SleepPeriods.byDay(intervals, in: window, calendar: calendar)
        XCTAssertEqual(periods[date(25)], [DateInterval(start: date(25), end: capture)])
        XCTAssertEqual(periods[date(25)]?.first?.duration, 300 * 60)
    }
}
