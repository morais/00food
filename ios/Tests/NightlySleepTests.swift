import HealthKit
import XCTest
@testable import ZeroZeroFood

final class NightlySleepTests: XCTestCase {
    private let midnight = Date(timeIntervalSinceReferenceDate: 0)
    private let previousDay = Date(timeIntervalSinceReferenceDate: -86_400)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func recording(_ stage: HKCategoryValueSleepAnalysis, _ start: Double, _ end: Double) -> SleepRecording {
        SleepRecording(stage: stage, interval: DateInterval(start: midnight.addingTimeInterval(start * 60),
                                                            end: midnight.addingTimeInterval(end * 60)))
    }

    func testMainOvernightSessionUsesWakeDateAndDeduplicatesAwakeAndSleep() throws {
        let window = try XCTUnwrap(DailyFeedbackHealthWindow(from: previousDay, through: midnight, calendar: calendar))
        let recordings = [
            recording(.asleepUnspecified, -60, 300),
            recording(.asleepCore, -60, 20), recording(.asleepCore, -20, 10),
            recording(.awake, 20, 25), recording(.awake, 23, 30),
            recording(.asleepREM, 30, 90), recording(.awake, 90, 100),
            recording(.asleepDeep, 100, 160), recording(.asleepCore, 600, 650),
        ]
        let nights = NightlySleep.summaries(recordings, in: window, calendar: calendar)
        XCTAssertNil(nights[previousDay])
        XCTAssertEqual(nights[midnight], NightlySleepSummary(startedAt: "2000-12-31T23:00:00.000Z",
            endedAt: "2001-01-01T05:00:00.000Z", awakeMinutes: 20, interruptionCount: 2,
            remMinutes: 60, coreMinutes: 80, deepMinutes: 60, unclassifiedMinutes: 140))
    }

    func testConflictingStagesAndAwakeEvidenceDoNotDoubleCount() throws {
        let window = try XCTUnwrap(DailyFeedbackHealthWindow(from: midnight, through: midnight, calendar: calendar))
        let night = try XCTUnwrap(NightlySleep.summaries([
            recording(.asleepCore, 0, 30), recording(.asleepDeep, 20, 50),
            recording(.awake, 40, 55), recording(.asleepREM, 55, 80),
        ], in: window, calendar: calendar)[midnight])

        XCTAssertEqual(night.coreMinutes, 20)
        XCTAssertEqual(night.deepMinutes, 10)
        XCTAssertEqual(night.remMinutes, 25)
        XCTAssertEqual(night.unclassifiedMinutes, 10)
        XCTAssertEqual(night.awakeMinutes, 5)
        XCTAssertEqual(night.interruptionCount, 1)
    }

    func testPreviousEveningCountsAndUnrecordedGapsAreUnknown() throws {
        let window = try XCTUnwrap(DailyFeedbackHealthWindow(from: midnight, through: midnight, calendar: calendar))
        let night = try XCTUnwrap(NightlySleep.summaries([
            recording(.asleepUnspecified, -60, 180), recording(.asleepUnspecified, 200, 360),
        ], in: window, calendar: calendar)[midnight])

        XCTAssertEqual(night.unclassifiedMinutes, 400)
        XCTAssertNil(night.awakeMinutes)
        XCTAssertNil(night.interruptionCount)
        XCTAssertNil(night.remMinutes)
        XCTAssertNil(night.coreMinutes)
        XCTAssertNil(night.deepMinutes)
    }

    func testOngoingSessionIsOmittedFromAnEarlierSnapshot() throws {
        let capture = midnight.addingTimeInterval(185 * 60)
        let window = try XCTUnwrap(DailyFeedbackHealthWindow(from: midnight, through: midnight,
                                                            capturedAt: capture, calendar: calendar))
        let nights = NightlySleep.summaries([
            recording(.asleepCore, -60, 180), recording(.asleepREM, 190, 210),
        ], in: window, calendar: calendar)

        XCTAssertTrue(nights.isEmpty)
    }
}
