import SwiftUI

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
    @State private var workouts: [DailyWorkoutSummary] = []
    @State private var requestingWorkouts = false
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

    private enum Entry {
        case food(FoodLog, Date)
        case workout(DailyWorkoutSummary, Date, Date)

        var id: String {
            switch self {
            case .food(let log, _): "food-\(log.id)"
            case .workout(let workout, _, _): "workout-\(workout.id)"
            }
        }

        var start: Date {
            switch self {
            case .food(_, let start), .workout(_, let start, _): start
            }
        }
    }

    var body: some View {
        let day = FoodTimelineDay(day: date)
        let foods = store.logs(on: date).map { Entry.food($0, day.time(for: $0)) }
        let exercise = workouts.compactMap { workout -> Entry? in
            guard let start = FoodDates.parseTimestamp(workout.startedAt),
                  let end = FoodDates.parseTimestamp(workout.endedAt),
                  start < day.interval.end, end > day.interval.start else { return nil }
            return .workout(workout, start, end)
        }
        let entries = Dictionary(grouping: (foods + exercise).sorted {
            $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start
        }) { day.slot(containing: max($0.start, day.interval.start)) }
        let first = entries.keys.min() ?? day.calendar.date(byAdding: .hour, value: 8, to: day.interval.start) ?? day.interval.start
        let initialSlot = day.calendar.dateInterval(of: .hour, for: first)?.start ?? first

        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                header(hasFoods: !foods.isEmpty)
                Divider()
                timeline(day, entries: entries, initialSlot: day.slot(containing: initialSlot))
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
                } catch where !Task.isCancelled {
                    workoutError = "Couldn’t load Apple Health workouts."
                } catch {}
            }
            .task(id: canReadSleep) {
                guard canReadSleep else { return }
                do {
                    let result = try await health.timelineSleep(for: date)
                    try Task.checkCancellation()
                    sleepPeriods = result
                    sleepError = nil
                    if let first = result.first, jumpToSleep || foods.isEmpty {
                        scrollPosition.scrollTo(id: day.slot(containing: max(first.start, day.interval.start)), anchor: .top)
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

    private func timeline(_ day: FoodTimelineDay, entries: [Date: [Entry]], initialSlot: Date) -> some View {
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
                        sleepBands(on: day, frames: frames, occupiedSlots: entries.keys.sorted())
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
                    Task {
                        defer { requestingWorkouts = false }
                        do { try await health.requestWorkoutAccess() }
                        catch { workoutError = error.localizedDescription }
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

    private func slot(_ time: Date, entries: [Entry], day: FoodTimelineDay) -> some View {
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
                ForEach(entries, id: \.id) { entry in
                    switch entry {
                    case .food(let log, let start):
                        foodCard(log, start: start)
                    case .workout(let workout, let start, let end):
                        workoutCard(workout, start: start, end: end)
                    }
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

    private func workoutCard(_ workout: DailyWorkoutSummary, start: Date, end: Date) -> some View {
        let detail = "\(start.formatted(date: .omitted, time: .shortened)) – \(end.formatted(date: .omitted, time: .shortened))"
        return card(name: workout.activity, detail: detail, icon: "figure.mixed.cardio", trailingIcon: "lock", tint: .teal)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Fixed workout")
    }

    @ViewBuilder
    private func sleepBands(on day: FoodTimelineDay, frames: [Date: CGRect], occupiedSlots: [Date]) -> some View {
        if let firstRow = frames[day.interval.start] {
            let left = firstRow.minX + min(timeGutter, 100) + 8
            let width = max(0, firstRow.maxX - left)
            let occupiedRows = occupiedSlots.compactMap { frames[$0] }
            ForEach(sleepPeriods, id: \.start) { period in
                if let span = day.verticalSpan(for: period, in: frames) {
                    sleepBand(period, day: day, span: span, width: width,
                              labelSpace: sleepLabelSpace(in: span, avoiding: occupiedRows))
                        .offset(x: left, y: span.lowerBound)
                }
            }
        }
    }

    private func sleepLabelSpace(in span: Range<CGFloat>, avoiding rows: [CGRect]) -> Range<CGFloat>? {
        // Keep the label clear of any meal or workout cards within the band.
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

    private func sleepBand(_ period: DateInterval, day: FoodTimelineDay, span: Range<CGFloat>, width: CGFloat,
                           labelSpace: Range<CGFloat>?) -> some View {
        let start = period.start.formatted(date: period.start < day.interval.start ? .abbreviated : .omitted, time: .shortened)
        let end = period.end.formatted(date: period.end >= day.interval.end ? .abbreviated : .omitted, time: .shortened)
        let detail = "\(start) – \(end)"
        let shape = RoundedRectangle(cornerRadius: 9)
        return shape.fill(.indigo.opacity(0.14))
            .overlay { shape.strokeBorder(.indigo.opacity(0.35)) }
            .frame(width: width, height: span.upperBound - span.lowerBound)
            .overlay(alignment: .topLeading) {
                if let labelSpace {
                    ViewThatFits(in: .vertical) {
                        cardContents(name: "Sleep", detail: detail, icon: "bed.double", trailingIcon: "lock", tint: .indigo)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                        Label("Sleep", systemImage: "bed.double")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                        Color.clear.frame(height: 0)
                    }
                    .frame(height: labelSpace.upperBound - labelSpace.lowerBound, alignment: .top)
                    .offset(y: labelSpace.lowerBound - span.lowerBound)
                }
            }
            .clipShape(shape)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sleep, \(detail)")
            .accessibilityHint("Recorded in Apple Health")
    }

    private func card(name: String, detail: String, icon: String, trailingIcon: String, tint: Color) -> some View {
        cardContents(name: name, detail: detail, icon: icon, trailingIcon: trailingIcon, tint: tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(minHeight: 44)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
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
