import XCTest
@testable import ZeroZeroFood

final class DailyHealthSharingTests: XCTestCase {
    func testOptionalHealthDataIsFilteredIndependentlyAfterOfflineQueueing() throws {
        let workout = DailyWorkoutSummary(id: UUID().uuidString, activity: "Running",
            startedAt: "2026-10-14T07:00:00Z", endedAt: "2026-10-14T07:30:00Z",
            durationMinutes: 30, activeKcal: 300, distanceMeters: 5_000)
        let sleep = DailySleepPeriod(startedAt: "2026-10-14T00:00:00Z", endedAt: "2026-10-14T07:00:00Z")
        let night = NightlySleepSummary(startedAt: "2026-10-13T23:00:00Z", endedAt: sleep.endedAt,
                                        awakeMinutes: 20, interruptionCount: 2, remMinutes: 80)
        let day = DailyHealthDay(localDate: "2026-10-14", activeKcal: 700, restingKcal: 1800,
            waterMl: 2000, weightKg: 80, bodyFatPercent: 25, workouts: [workout], workoutsTruncated: false,
            sleepMinutes: 420, sleepPeriods: [sleep], sleepPeriodsTruncated: false, nightlySleep: night)
        let upload = DailyFeedbackUpload(id: "request", localDate: day.localDate, timeZone: "UTC", healthDays: [day])
        let restored = try JSONDecoder().decode(DailyFeedbackUpload.self, from: JSONEncoder().encode(upload))
        XCTAssertEqual(restored.healthDays[0].workouts, [workout])
        XCTAssertEqual(restored.healthDays[0].sleepMinutes, 420)
        XCTAssertEqual(restored.healthDays[0].sleepPeriods, [sleep])
        XCTAssertEqual(restored.healthDays[0].nightlySleep, night)

        let reviewsOff = DailyHealthSharing(reviewsEnabled: false, shareWorkouts: true, shareSleep: true)
            .filter(restored.healthDays)[0]
        XCTAssertNil(reviewsOff.workouts)
        XCTAssertNil(reviewsOff.workoutsTruncated)
        XCTAssertNil(reviewsOff.sleepMinutes)
        XCTAssertNil(reviewsOff.sleepPeriods)
        XCTAssertNil(reviewsOff.nightlySleep)
        XCTAssertEqual(reviewsOff.activeKcal, 700)
        XCTAssertEqual(reviewsOff.restingKcal, 1800)
        XCTAssertEqual(reviewsOff.waterMl, 2000)

        let workoutsOnly = DailyHealthSharing(reviewsEnabled: true, shareWorkouts: true, shareSleep: false)
            .filter(restored.healthDays)[0]
        XCTAssertEqual(workoutsOnly.workouts, [workout])
        XCTAssertNil(workoutsOnly.sleepMinutes)
        XCTAssertNil(workoutsOnly.sleepPeriods)
        XCTAssertNil(workoutsOnly.sleepPeriodsTruncated)
        XCTAssertNil(workoutsOnly.nightlySleep)

        let sleepOnly = DailyHealthSharing(reviewsEnabled: true, shareWorkouts: false, shareSleep: true)
            .filter(restored.healthDays)[0]
        XCTAssertNil(sleepOnly.workouts)
        XCTAssertNil(sleepOnly.workoutsTruncated)
        XCTAssertEqual(sleepOnly.sleepMinutes, 420)
        XCTAssertEqual(sleepOnly.sleepPeriods, [sleep])
        XCTAssertEqual(sleepOnly.nightlySleep, night)
    }

    func testOlderHealthSummariesOmitOptionalSharingFields() throws {
        let data = Data(#"{"localDate":"2026-10-14","activeKcal":700}"#.utf8)
        let day = try JSONDecoder().decode(DailyHealthDay.self, from: data)
        XCTAssertNil(day.workouts)
        XCTAssertNil(day.workoutsTruncated)
        XCTAssertNil(day.sleepMinutes)
        XCTAssertNil(day.sleepPeriods)
        XCTAssertNil(day.nightlySleep)
    }
}
