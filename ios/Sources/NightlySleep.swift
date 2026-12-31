import Foundation
import HealthKit

struct SleepRecording {
    let stage: HKCategoryValueSleepAnalysis
    let interval: DateInterval
}

enum NightlySleep {
    static let maximumSessionGap: TimeInterval = 90 * 60
    private static let maximumSessionLength: TimeInterval = 26 * 60 * 60
    private static let detailedStages: [HKCategoryValueSleepAnalysis] = [.asleepREM, .asleepCore, .asleepDeep]

    static func summaries(_ recordings: [SleepRecording], in window: DailyFeedbackHealthWindow,
                          calendar: Calendar) -> [Date: NightlySleepSummary] {
        let segments = resolvedSegments(recordings)
        let asleep = segments.filter { $0.stage != .awake }.map(\.interval)
        let sessions = HealthPeriods.merged(asleep, maximumGap: maximumSessionGap)
        let requestedDays = Set(window.days)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var days: [Date: (asleepSeconds: TimeInterval, summary: NightlySleepSummary)] = [:]
        for session in sessions where session.end <= window.queryEnd && session.duration <= maximumSessionLength {
            let wakeDay = calendar.startOfDay(for: session.end)
            guard requestedDays.contains(wakeDay) else { continue }
            let inside = segments.filter { $0.interval.start >= session.start && $0.interval.end <= session.end }
            let sleepSeconds = inside.reduce(0.0) { $1.stage == .awake ? $0 : $0 + $1.interval.duration }
            // Choose the session with the most recorded sleep, including across midnight.
            guard sleepSeconds > (days[wakeDay]?.asleepSeconds ?? 0) else { continue }
            let start = formatter.string(from: session.start)
            let end = formatter.string(from: session.end)
            guard start != end else { continue }
            let byStage = Dictionary(grouping: inside, by: \.stage)
            func minutes(_ stage: HKCategoryValueSleepAnalysis) -> Int? {
                byStage[stage].map { Int(($0.reduce(0) { $0 + $1.interval.duration } / 60).rounded()) }
            }
            let interruptions = byStage[.awake].map { HealthPeriods.merged($0.map(\.interval)).count }
            days[wakeDay] = (sleepSeconds, NightlySleepSummary(startedAt: start, endedAt: end,
                awakeMinutes: minutes(.awake), interruptionCount: interruptions, remMinutes: minutes(.asleepREM),
                coreMinutes: minutes(.asleepCore), deepMinutes: minutes(.asleepDeep),
                unclassifiedMinutes: minutes(.asleepUnspecified)))
        }
        return days.mapValues { $0.summary }
    }

    private static func resolvedSegments(_ recordings: [SleepRecording]) -> [SleepRecording] {
        let boundaries = recordings.flatMap { recording in
            [(date: recording.interval.start, stage: recording.stage, change: 1),
             (date: recording.interval.end, stage: recording.stage, change: -1)]
        }.sorted { $0.date < $1.date }
        var active: [HKCategoryValueSleepAnalysis: Int] = [:]
        var segments: [SleepRecording] = []
        var previous: Date?
        for boundary in boundaries {
            if let previous, previous < boundary.date, let stage = resolvedStage(active) {
                segments.append(SleepRecording(stage: stage, interval: DateInterval(start: previous, end: boundary.date)))
            }
            active[boundary.stage, default: 0] += boundary.change
            previous = boundary.date
        }
        return segments
    }

    private static func resolvedStage(_ active: [HKCategoryValueSleepAnalysis: Int]) -> HKCategoryValueSleepAnalysis? {
        let detailed = detailedStages.filter { active[$0, default: 0] > 0 }
        // Prefer specific samples over generic asleep records. Conflicting
        // awake and staged-asleep samples give no reliable state for that interval.
        if active[.awake, default: 0] > 0 { return detailed.isEmpty ? .awake : nil }
        if detailed.count == 1 { return detailed[0] }
        if detailed.count > 1 || active[.asleepUnspecified, default: 0] > 0 { return .asleepUnspecified }
        return nil
    }
}
