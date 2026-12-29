import XCTest
@testable import ZeroZeroFood

final class FoodTimelinePeriodTests: XCTestCase {
    private let midnight = Date(timeIntervalSinceReferenceDate: 0)
    private let walk = FoodTimelinePeriod.Kind.workout(name: "Walking", type: 1)
    private let run = FoodTimelinePeriod.Kind.workout(name: "Running", type: 2)

    private func period(_ kind: FoodTimelinePeriod.Kind, from start: Double, to end: Double) -> FoodTimelinePeriod {
        FoodTimelinePeriod(kind: kind, interval: DateInterval(start: midnight.addingTimeInterval(start * 60),
                                                              end: midnight.addingTimeInterval(end * 60)))
    }

    func testCombinesNearbyWorkoutsOfTheSameActivityAcrossMidnight() {
        let day = DateInterval(start: midnight, duration: 24 * 60 * 60)
        let laterWalk = period(walk, from: 18, to: 25)
        let morningRun = period(run, from: 14, to: 20)
        let recordings = [
            laterWalk, period(walk, from: -32, to: -2), period(walk, from: 0, to: 15),
            period(walk, from: 10, to: 12), morningRun, period(run, from: -40, to: -30),
        ]

        XCTAssertEqual(FoodTimelinePeriod.combined(recordings, overlapping: day),
                       [period(walk, from: -32, to: 15), morningRun, laterWalk])
    }

    func testOverlappingSleepAndWorkoutsShareSpaceAndLaterWorkoutsUseFullWidth() {
        let sleep = period(.sleep, from: 0, to: 90)
        let running = period(run, from: 15, to: 45)
        let walking = period(walk, from: 45, to: 70)
        let later = period(run, from: 120, to: 150)

        let placements = FoodTimelinePeriod.placements(for: [later, walking, sleep, running])
        XCTAssertEqual(placements.map(\.period), [sleep, running, walking, later])
        XCTAssertEqual(placements.map(\.column), [0, 1, 1, 0])
        XCTAssertEqual(placements.map(\.columnCount), [2, 2, 2, 1])
    }
}
