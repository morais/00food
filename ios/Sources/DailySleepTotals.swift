import Foundation

enum DailySleepTotals {
    static func minutesByDay(asleepIntervals: [DateInterval], in window: DailyFeedbackHealthWindow,
                             calendar: Calendar) -> [Date: Int] {
        var merged: [DateInterval] = []
        // Apple Health can contain overlapping asleep records from multiple sources.
        for interval in asleepIntervals.sorted(by: { $0.start < $1.start }) where interval.duration > 0 {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1].end = max(last.end, interval.end)
            } else {
                merged.append(interval)
            }
        }

        var totals: [Date: Int] = [:]
        for day in window.days {
            guard let nextDay = calendar.dateInterval(of: .day, for: day)?.end else { continue }
            let cutoff = min(nextDay, window.queryEnd)
            let seconds = merged.reduce(0.0) { total, interval in
                let start = max(day, interval.start)
                let end = min(cutoff, interval.end)
                return total + max(0, end.timeIntervalSince(start))
            }
            if seconds > 0 { totals[day] = Int((seconds / 60).rounded()) }
        }
        return totals
    }
}
