import SwiftUI

struct FoodTimelinePeriod: Hashable {
    enum Kind: Hashable {
        case sleep
        case workout(name: String, type: UInt)

        var sortOrder: UInt {
            switch self {
            case .sleep: 0
            case .workout(_, let type): type
            }
        }
    }

    struct Placement {
        let period: FoodTimelinePeriod
        let column: Int
        let columnCount: Int
    }

    let kind: Kind
    let interval: DateInterval

    static func combined(_ recordings: [FoodTimelinePeriod], overlapping day: DateInterval) -> [FoodTimelinePeriod] {
        Dictionary(grouping: recordings, by: \.kind).flatMap { kind, periods in
            HealthPeriods.merged(periods.map(\.interval), maximumGap: HealthPeriods.maximumTimelineGap)
                .filter { $0.start < day.end && $0.end > day.start }
                .map { FoodTimelinePeriod(kind: kind, interval: $0) }
        }.sorted(by: startsBefore)
    }

    static func placements(for periods: [FoodTimelinePeriod]) -> [Placement] {
        // Only periods in the same overlapping group share horizontal space.
        var groups: [[FoodTimelinePeriod]] = []
        var groupEnd: Date?
        for period in periods.sorted(by: startsBefore) {
            if let groupEnd, period.interval.start < groupEnd {
                groups[groups.count - 1].append(period)
            } else {
                groups.append([period])
            }
            groupEnd = max(groupEnd ?? period.interval.end, period.interval.end)
        }
        return groups.flatMap { group in
            var columnEnds: [Date] = []
            let columns = group.map { period in
                if let column = columnEnds.firstIndex(where: { $0 <= period.interval.start }) {
                    columnEnds[column] = period.interval.end
                    return column
                }
                columnEnds.append(period.interval.end)
                return columnEnds.count - 1
            }
            return zip(group, columns).map { Placement(period: $0, column: $1, columnCount: columnEnds.count) }
        }
    }

    private static func startsBefore(_ lhs: FoodTimelinePeriod, _ rhs: FoodTimelinePeriod) -> Bool {
        if lhs.interval.start != rhs.interval.start { return lhs.interval.start < rhs.interval.start }
        return lhs.kind.sortOrder < rhs.kind.sortOrder
    }
}

struct FoodTimelineDay {
    let interval: DateInterval
    let calendar: Calendar
    private let slotDuration: TimeInterval = 15 * 60

    init(day: Date, calendar: Calendar = .current) {
        self.calendar = calendar
        interval = calendar.dateInterval(of: .day, for: day) ?? DateInterval(start: day, duration: 86400)
    }

    var slots: [Date] {
        stride(from: 0.0, to: interval.duration, by: slotDuration).map {
            interval.start.addingTimeInterval($0)
        }
    }

    func slot(containing time: Date) -> Date {
        interval.start.addingTimeInterval(floor(time.timeIntervalSince(interval.start) / slotDuration) * slotDuration)
    }

    func verticalSpan(for period: DateInterval, in frames: [Date: CGRect]) -> Range<CGFloat>? {
        let start = max(period.start, interval.start)
        let end = min(period.end, interval.end)
        guard start < end,
              let top = position(at: start, in: frames),
              let bottom = position(at: end, in: frames), top < bottom else { return nil }
        return top..<bottom
    }

    private func position(at time: Date, in frames: [Date: CGRect]) -> CGFloat? {
        let slot = slot(containing: min(time, interval.end.addingTimeInterval(-1)))
        guard let frame = frames[slot] else { return nil }
        let end = min(slot.addingTimeInterval(slotDuration), interval.end)
        let fraction = time.timeIntervalSince(slot) / end.timeIntervalSince(slot)
        return frame.minY + frame.height * fraction
    }

    func time(for log: FoodLog) -> Date {
        guard let time = FoodDates.parseTimestamp(log.loggedAt) else { return interval.start }
        if time >= interval.start && time < interval.end { return time }
        // A log made in another time zone still belongs to its original log day.
        return FoodDates.logTimestamp(on: interval.start, now: time, calendar: calendar)
    }
}

struct FoodTimelineView: View {
    @Environment(FoodStore.self) private var store
    @Environment(HealthEnergy.self) private var health
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .caption) private var timeGutter: CGFloat = 66
    @State private var workouts: [FoodTimelinePeriod] = []
    @State private var requestingWorkouts = false
    @State private var jumpToWorkouts = false
    @State private var sleepPeriods: [DateInterval] = []
    @State private var requestingSleep = false
    @State private var jumpToSleep = false
    @State private var targetedSlot: Date?
    @State private var slotFrames: [Date: CGRect] = [:]
    @State private var scrollPosition = ScrollPosition(idType: Date.self)
    @State private var scrollOffset: CGFloat = 0
    @State private var dragY: CGFloat?
    @State private var editingLog: FoodLog?
    @State private var editedTime = Date()
    @State private var timeError: String?
    @State private var workoutError: String?
    @State private var sleepError: String?

    let date: Date

    private var canReadWorkouts: Bool {
        health.available && (health.workoutAccessRequested || store.shareWorkoutDetailsWithAgent)
    }

    private var canReadSleep: Bool { health.available && health.sleepAccessRequested }

    private struct FoodEntry {
        let log: FoodLog
        let start: Date
    }

    var body: some View {
        let day = FoodTimelineDay(day: date)
        let foods = store.logs(on: date).map { FoodEntry(log: $0, start: day.time(for: $0)) }
        let entries = Dictionary(grouping: foods.sorted {
            $0.start == $1.start ? $0.log.id < $1.log.id : $0.start < $1.start
        }) { day.slot(containing: $0.start) }
        let periods = FoodTimelinePeriod.placements(for: sleepPeriods.map { FoodTimelinePeriod(kind: .sleep, interval: $0) } + workouts)
        let first = entries.keys.min() ?? day.calendar.date(byAdding: .hour, value: 8, to: day.interval.start) ?? day.interval.start
        let initialSlot = day.calendar.dateInterval(of: .hour, for: first)?.start ?? first

        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                header(hasFoods: !foods.isEmpty)
                Divider()
                timeline(day, entries: entries, periods: periods, initialSlot: day.slot(containing: initialSlot))
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Day timeline")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: canReadWorkouts) {
                guard canReadWorkouts else { return }
                do {
                    let result = try await health.timelineWorkouts(for: date)
                    try Task.checkCancellation()
                    workouts = result
                    workoutError = nil
                    if jumpToWorkouts {
                        scroll(to: result.first?.interval.start, on: day)
                    } else if foods.isEmpty {
                        scrollToFirstHealthPeriod(on: day)
                    }
                    jumpToWorkouts = false
                } catch where !Task.isCancelled {
                    workoutError = "Couldn’t load Apple Health workouts."
                    jumpToWorkouts = false
                } catch {}
            }
            .task(id: canReadSleep) {
                guard canReadSleep else { return }
                do {
                    let result = try await health.timelineSleep(for: date)
                    try Task.checkCancellation()
                    sleepPeriods = result
                    sleepError = nil
                    if jumpToSleep {
                        scroll(to: result.first?.start, on: day)
                    } else if foods.isEmpty {
                        scrollToFirstHealthPeriod(on: day)
                    }
                    jumpToSleep = false
                } catch where !Task.isCancelled {
                    sleepError = "Couldn’t load Apple Health sleep."
                    jumpToSleep = false
                } catch {}
            }
            .sheet(item: $editingLog) { log in
                timePicker(for: log, on: day)
            }
            .alert("Couldn’t change food time", isPresented: Binding(
                get: { timeError != nil && editingLog == nil }, set: { if !$0 { timeError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: { Text(timeError ?? "") }
        }
    }

    private func scrollToFirstHealthPeriod(on day: FoodTimelineDay) {
        scroll(to: [sleepPeriods.first?.start, workouts.first?.interval.start].compactMap { $0 }.min(), on: day)
    }

    private func scroll(to time: Date?, on day: FoodTimelineDay) {
        guard let time else { return }
        scrollPosition.scrollTo(id: day.slot(containing: max(time, day.interval.start)), anchor: .top)
    }

    private func timeline(_ day: FoodTimelineDay, entries: [Date: [FoodEntry]],
                          periods: [FoodTimelinePeriod.Placement], initialSlot: Date) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(day.slots, id: \.self) { time in
                    slot(time, entries: entries[time] ?? [], day: day)
                        .anchorPreference(key: FoodTimelineSlotBounds.self, value: .bounds) { [time: $0] }
                        .id(time)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .backgroundPreferenceValue(FoodTimelineSlotBounds.self) { bounds in
                GeometryReader { proxy in
                    let frames = bounds.mapValues { proxy[$0] }
                    ZStack(alignment: .topLeading) {
                        Color.clear
                            .onChange(of: frames, initial: true) { _, frames in slotFrames = frames }
                            .accessibilityHidden(true)
                        periodBands(periods, on: day, frames: frames, occupiedSlots: entries.keys.sorted())
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { ids, session in
            guard session.localSession != nil, ids.count == 1, let id = ids.first,
                  let time = slot(at: scrollOffset + session.location.y),
                  let log = store.logs.first(where: { $0.id == id }),
                  day.slot(containing: day.time(for: log)) != time else { return }
            move(id: id, to: time)
        }
        .dropConfiguration { session in
            DropConfiguration(operation: session.localSession == nil ? .cancel : .move)
        }
        .onDropSessionUpdated { session in
            guard session.localSession != nil else { return }
            switch session.phase {
            case .entering, .active:
                let y = session.location.y
                dragY = y
                targetedSlot = slot(at: scrollOffset + y)
            default:
                targetedSlot = nil
                dragY = nil
            }
        }
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: CGFloat.self) { $0.visibleRect.minY } action: { _, offset in
            scrollOffset = offset
            if let dragY { targetedSlot = slot(at: offset + dragY) }
        }
        .onAppear { scrollPosition.scrollTo(id: initialSlot, anchor: .top) }
    }

    private func slot(at y: CGFloat) -> Date? {
        if let match = slotFrames.first(where: { $0.value.minY <= y && y < $0.value.maxY }) {
            return match.key
        }
        // The scroll view can overshoot the grid while a drag is near an edge.
        if let first = slotFrames.keys.min(), let bounds = slotFrames[first], y < bounds.minY { return first }
        if let last = slotFrames.keys.max(), let bounds = slotFrames[last], y >= bounds.maxY { return last }
        return nil
    }

    private func header(hasFoods: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(date.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if hasFoods {
                Text("Hold and drag a food to move it, or tap to set an exact time.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if health.available && !canReadWorkouts {
                Button("Show Apple Health workouts", systemImage: "heart.text.square") {
                    requestingWorkouts = true
                    jumpToWorkouts = true
                    Task {
                        defer { requestingWorkouts = false }
                        do { try await health.requestWorkoutAccess() }
                        catch {
                            jumpToWorkouts = false
                            workoutError = error.localizedDescription
                        }
                    }
                }
                .font(.subheadline)
                .disabled(requestingWorkouts || requestingSleep)
            }
            if let workoutError {
                Text(workoutError).font(.footnote).foregroundStyle(.secondary)
            }
            if health.available && !canReadSleep {
                Button("Show Apple Health sleep", systemImage: "bed.double") {
                    requestingSleep = true
                    jumpToSleep = true
                    Task {
                        defer { requestingSleep = false }
                        do { try await health.requestSleepAccess() }
                        catch {
                            jumpToSleep = false
                            sleepError = error.localizedDescription
                        }
                    }
                }
                .font(.subheadline)
                .disabled(requestingSleep || requestingWorkouts)
            }
            if let sleepError {
                Text(sleepError).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func slot(_ time: Date, entries: [FoodEntry], day: FoodTimelineDay) -> some View {
        let hour = day.calendar.component(.minute, from: time) == 0
        let active = targetedSlot == time
        return HStack(alignment: .top, spacing: 8) {
            Text(time, format: .dateTime.hour().minute())
                .font(.caption.monospacedDigit().weight(active ? .semibold : .regular))
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .opacity(hour || active ? 1 : 0)
                .frame(width: min(timeGutter, 100), alignment: .trailing)
                .padding(.top, 3)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                Rectangle()
                    .fill(active ? Color.accentColor : Color(uiColor: .separator).opacity(hour ? 0.75 : 0.26))
                    .frame(height: 1)
                    .accessibilityHidden(true)
                ForEach(entries, id: \.log.id) { entry in
                    foodCard(entry.log, start: entry.start)
                }
            }
            .padding(.bottom, entries.isEmpty ? 0 : 4)
        }
        .frame(minHeight: 23, alignment: .top)
        .background(active ? Color.accentColor.opacity(0.10) : .clear)
    }

    private func foodCard(_ log: FoodLog, start: Date) -> some View {
        Button {
            timeError = nil
            editedTime = start
            editingLog = log
        } label: {
            card(name: log.foodName, detail: start.formatted(date: .omitted, time: .shortened),
                 icon: "fork.knife", trailingIcon: "line.3.horizontal", tint: .orange)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Set an exact time")
        .draggable(log.id)
        .dragConfiguration(.init(operationsWithinApp: .init(allowMove: true),
                                 operationsOutsideApp: .init(allowCopy: false)))
    }

    @ViewBuilder
    private func periodBands(_ placements: [FoodTimelinePeriod.Placement], on day: FoodTimelineDay,
                             frames: [Date: CGRect], occupiedSlots: [Date]) -> some View {
        if let firstRow = frames[day.interval.start] {
            let left = firstRow.minX + min(timeGutter, 100) + 8
            let width = max(0, firstRow.maxX - left)
            let occupiedRows = occupiedSlots.compactMap { frames[$0] }
            ForEach(placements, id: \.period) { placement in
                if let span = day.verticalSpan(for: placement.period.interval, in: frames) {
                    let columnCount = CGFloat(placement.columnCount)
                    let spacing = min(4, width / (2 * columnCount))
                    let columnWidth = (width - spacing * (columnCount - 1)) / columnCount
                    periodBand(placement.period, day: day, span: span, width: columnWidth,
                               labelSpace: periodLabelSpace(in: span, avoiding: occupiedRows))
                        .offset(x: left + CGFloat(placement.column) * (columnWidth + spacing), y: span.lowerBound)
                }
            }
        }
    }

    private func periodLabelSpace(in span: Range<CGFloat>, avoiding rows: [CGRect]) -> Range<CGFloat>? {
        // Keep the label clear of food cards drawn over the band.
        var spaces: [Range<CGFloat>] = []
        var top = span.lowerBound
        for row in rows where row.maxY > span.lowerBound && row.minY < span.upperBound {
            if top < row.minY { spaces.append(top..<row.minY) }
            top = max(top, row.maxY)
        }
        if top < span.upperBound { spaces.append(top..<span.upperBound) }
        let height: (Range<CGFloat>) -> CGFloat = { $0.upperBound - $0.lowerBound }
        return spaces.first { height($0) >= 48 } ?? spaces.max { height($0) < height($1) }
    }

    private func periodBand(_ period: FoodTimelinePeriod, day: FoodTimelineDay, span: Range<CGFloat>, width: CGFloat,
                            labelSpace: Range<CGFloat>?) -> some View {
        let appearance: (title: String, icon: String, tint: Color) = switch period.kind {
        case .sleep: (String(localized: "Sleep"), "bed.double", .indigo)
        case .workout(let name, _): (name, "figure.mixed.cardio", .teal)
        }
        let interval = period.interval
        let start = interval.start.formatted(date: interval.start < day.interval.start ? .abbreviated : .omitted, time: .shortened)
        let end = interval.end.formatted(date: interval.end >= day.interval.end ? .abbreviated : .omitted, time: .shortened)
        let detail = "\(start) – \(end)"
        let shape = RoundedRectangle(cornerRadius: 9)
        return shape.fill(appearance.tint.opacity(0.14))
            .overlay { shape.strokeBorder(appearance.tint.opacity(0.35)) }
            .frame(width: width, height: span.upperBound - span.lowerBound)
            .overlay(alignment: .topLeading) {
                if let labelSpace {
                    ViewThatFits(in: .vertical) {
                        cardContents(name: appearance.title, detail: detail, icon: appearance.icon,
                                     trailingIcon: "lock", tint: appearance.tint)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                        Label(appearance.title, systemImage: appearance.icon)
                            .font(.caption.weight(.semibold))
                            .labelStyle(.tintedIcon(appearance.tint))
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                        Color.clear.frame(height: 0)
                    }
                    .frame(height: labelSpace.upperBound - labelSpace.lowerBound, alignment: .top)
                    .offset(y: labelSpace.lowerBound - span.lowerBound)
                }
            }
            .clipShape(shape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(appearance.title), \(detail)")
            .accessibilityHint("Recorded in Apple Health")
    }

    private func card(name: String, detail: String, icon: String, trailingIcon: String, tint: Color) -> some View {
        cardContents(name: name, detail: detail, icon: icon, trailingIcon: trailingIcon, tint: tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(minHeight: 44)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
            .background(Color(uiColor: .systemGroupedBackground), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
    }

    private func cardContents(name: String, detail: String, icon: String, trailingIcon: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: trailingIcon).font(.caption).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    private func timePicker(for log: FoodLog, on day: FoodTimelineDay) -> some View {
        NavigationStack {
            Form {
                DatePicker("Time", selection: $editedTime,
                           in: day.interval.start...day.interval.end.addingTimeInterval(-1), displayedComponents: .hourAndMinute)
                    .datePickerStyle(.wheel)
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                if let timeError {
                    Text(timeError).foregroundStyle(.red)
                }
            }
            .navigationTitle(log.foodName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { editingLog = nil; timeError = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        move(id: log.id, to: editedTime)
                        if timeError == nil { editingLog = nil }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(timeError != nil)
    }

    private func move(id: String, to date: Date) {
        timeError = nil
        do { try store.moveLog(id: id, to: date) }
        catch { timeError = error.localizedDescription }
    }
}

private struct FoodTimelineSlotBounds: PreferenceKey {
    static var defaultValue: [Date: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [Date: Anchor<CGRect>], nextValue: () -> [Date: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}
