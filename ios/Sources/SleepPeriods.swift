import Foundation

enum SleepPeriods {
    static func merged(_ intervals: [DateInterval]) -> [DateInterval] {
        var merged: [DateInterval] = []
        // Join adjacent sleep stages and overlapping sources while preserving gaps.
        for interval in intervals.sorted(by: { $0.start < $1.start }) where interval.duration > 0 {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1].end = max(last.end, interval.end)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    static func byDay(_ periods: [DateInterval], in window: DailyFeedbackHealthWindow,
                      calendar: Calendar) -> [Date: [DateInterval]] {
        var days: [Date: [DateInterval]] = [:]
        for day in window.days {
            guard let nextDay = calendar.dateInterval(of: .day, for: day)?.end else { continue }
            let cutoff = min(nextDay, window.queryEnd)
            for period in periods {
                let start = max(day, period.start)
                let end = min(cutoff, period.end)
                if start < end {
                    days[day, default: []].append(DateInterval(start: start, end: end))
                }
            }
        }
        return days
    }
}
