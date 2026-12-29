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
        let periods = HealthPeriods.merged(intervals)
        let nap = DateInterval(start: date(14, 13), end: date(14, 14))
        XCTAssertEqual(periods, [DateInterval(start: date(13, 22), end: date(14, 7)), nap])
        XCTAssertEqual(HealthPeriods.byDay(periods, in: window, calendar: calendar), [
            date(13): [DateInterval(start: date(13, 22), end: date(14))],
            date(14): [DateInterval(start: date(14), end: date(14, 7)), nap],
        ])
    }

    func testClipsToLocalDayAndMiddayCutoffAcrossDaylightSavingChange() throws {
        let capture = date(25, 4)
        let window = try XCTUnwrap(DailyFeedbackHealthWindow(from: capture, through: capture,
                                                            capturedAt: capture, calendar: calendar))
        let intervals = [DateInterval(start: date(24, 23), end: date(25, 7))]
        let periods = HealthPeriods.byDay(intervals, in: window, calendar: calendar)
        XCTAssertEqual(periods[date(25)], [DateInterval(start: date(25), end: capture)])
        XCTAssertEqual(periods[date(25)]?.first?.duration, 300 * 60)
    }

    func testTimelineJoinsBriefGapsWhileRecordedPeriodsStaySeparate() {
        let midnight = date(14)
        let overnight = DateInterval(start: midnight.addingTimeInterval(-20 * 60), end: date(14, 1))
        let morning = DateInterval(start: overnight.end.addingTimeInterval(75), end: date(14, 7))
        let nap = DateInterval(start: morning.end.addingTimeInterval(10 * 60), end: date(14, 8))
        let recordings = [nap, morning, overnight]

        XCTAssertEqual(HealthPeriods.merged(recordings), [overnight, morning, nap])
        XCTAssertEqual(HealthPeriods.merged(recordings, maximumGap: HealthPeriods.maximumTimelineGap),
                       [DateInterval(start: overnight.start, end: morning.end), nap])
    }

    func testTimelineMapsSleepToExactPositionsWithinSlotsOfDifferentHeights() {
        let day = FoodTimelineDay(day: date(14), calendar: calendar)
        let start = day.interval.start
        let nextSlot = start.addingTimeInterval(15 * 60)
        let frames = [
            start: CGRect(x: 0, y: 8, width: 300, height: 30),
            nextSlot: CGRect(x: 0, y: 38, width: 300, height: 60),
        ]
        let period = DateInterval(start: start.addingTimeInterval(5 * 60),
                                  end: nextSlot.addingTimeInterval(7.5 * 60))

        XCTAssertEqual(day.verticalSpan(for: period, in: frames), 18..<68)
    }

    func testTimelineClipsOvernightSleepAtTheDayEdges() throws {
        let day = FoodTimelineDay(day: date(25), calendar: calendar)
        let lastSlot = try XCTUnwrap(day.slots.last)
        let frames = [
            day.interval.start: CGRect(x: 0, y: 8, width: 300, height: 23),
            lastSlot: CGRect(x: 0, y: 2285, width: 300, height: 23),
        ]
        let period = DateInterval(start: day.interval.start.addingTimeInterval(-60),
                                  end: day.interval.end.addingTimeInterval(60))

        XCTAssertEqual(day.verticalSpan(for: period, in: frames), 8..<2308)
    }
}
