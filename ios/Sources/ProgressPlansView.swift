import Charts
import SwiftUI

struct ProgressPlansView: View {
    @Environment(FoodStore.self) private var store
    @Environment(\.foodUnits) private var units
    @AppStorage(ForecastCalibration.preferenceKey) private var calibrateForecasts = false

    // VoiceOver wording for chart marks. Projections are daily, so only the
    // first of each month is exposed to keep the chart navigable.
    private static func spokenDay(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }
    private static func spokenPercent(_ value: Double) -> String { "\(value.formatted(.number.precision(.fractionLength(1)))) percent" }
    private static func isMonthStart(_ date: Date) -> Bool { Calendar.current.component(.day, from: date) == 1 }
    @Environment(HealthEnergy.self) private var health
    @Environment(\.dismiss) private var dismiss
    @State private var showingPacePicker = false
    @State private var selectedDeficitPercent = DeficitLevel.gentle.rawValue
    @State private var calorieHistoryDays = 30

    private var profile: FoodProfile? { store.profile }
    private var compositionBaseline: BodyCompositionBaseline? {
        profile.flatMap { health.bodyCompositionBaseline(for: $0) }
    }
    private var firstDay: Date { store.accountStartedAt ?? Date() }
    private var aceObesityBoundary: ACEBodyFatBoundary? {
        ProgressProjection.aceBoundaries(for: profile?.estimateProfile ?? "").first
    }
    private func aceColor(for boundary: ACEBodyFatBoundary) -> Color {
        switch boundary.category {
        case "Obesity": .orange
        case "Average": .blue
        case "Fitness": .green
        case "Athletes": .purple
        case "Essential": .pink
        default: .gray
        }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !health.bodyFatRequested {
                        Button("Connect Apple Health for weight & body fat") {
                            Task { await health.connect() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    DelayedNotice(message: health.errorMessage, isRefreshing: health.isRefreshing) { error in
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                    if let profile {
                        PlanProjectionCard(profile: profile, firstDay: firstDay) {
                            selectedDeficitPercent = profile.deficitPercent
                            showingPacePicker = true
                        }
                        calorieHistoryCard(profile: profile)
                    }
                    fatCard
                }
                .padding(20)
            }
            .navigationTitle("Progress & plans")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .task {
                health.setHistoryStart(store.accountStartedAt)
                await health.refresh()
            }
            .refreshable { await health.refresh() }
            .sheet(isPresented: $showingPacePicker) {
                if let profile {
                    PaceSelectionView(profile: profile, deficitPercent: $selectedDeficitPercent,
                                      firstDay: firstDay, saveTitle: "Save plan",
                                      onCancel: { showingPacePicker = false }) { updated in
                        try await store.saveProfile(updated)
                        showingPacePicker = false
                    }
                }
            }
        }
    }

    private func calorieHistoryCard(profile: FoodProfile) -> some View {
        let points = dailyCalorieBalances(profile: profile)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Calories over time").font(.title3.bold())
                Spacer()
                InfoDisclosure(title: "Calories over time", message: "Orange shows logged food within the allowance. Green fills the remaining allowance; red shows food above it. Each bar reaches the allowance or the food total, whichever is higher.\n\nThe average covers the last seven completed calendar days, excluding today, or fewer days if you joined more recently. Remaining and over-allowance days offset each other. The percentage compares their combined remaining or excess calories with their combined allowance. The estimated deficit vs TDEE compares those days’ total logged food with their total resting + active energy, before the plan’s deficit is applied. Intake above TDEE is shown as a surplus. Unlogged food is not included.\n\nAllowance is (resting + active energy) × (1 − your current plan’s deficit percentage). Completed days use their recorded Health resting and active energy; missing resting energy falls back to the recent resting average or your details estimate, and missing active energy counts as zero. Today uses the resting estimate plus active energy so far. Earlier plan changes are not tracked. Food totals include only food logged in 00Food." + (calibrateForecasts ? "\n\nCalibrated plan forecast shows the same resulting pace as Developer settings, using the accepted history correction for your selected plan. It assumes you eat your selected allowance; the seven-day deficit above uses actual logged food. The calibrated line appears when sufficient consistent history is available and the correction passes validation. Calorie allowances and logged totals are unchanged." : ""), sources: HealthSource.energy)
            }
            Picker("Period", selection: $calorieHistoryDays) {
                Text("30 days").tag(30)
                Text("90 days").tag(90)
            }
            .pickerStyle(.segmented)
            if !points.isEmpty {
                Chart {
                    ForEach(points) { point in
                        BarMark(x: .value("Day", point.date, unit: .day),
                                yStart: .value("Calories", 0),
                                yEnd: .value("Calories", min(point.eaten, point.allowance)))
                            .foregroundStyle(Color.orange.opacity(0.75))
                            .accessibilityLabel(Self.spokenDay(point.date))
                            .accessibilityValue("\(point.eaten) calories logged of \(point.allowance) allowance; \(abs(point.allowance - point.eaten)) \(point.eaten > point.allowance ? "over allowance" : "remaining")")
                        // Explicit ranges keep excess calories part of the food
                        // total rather than adding them above that total again.
                        if point.eaten < point.allowance {
                            BarMark(x: .value("Day", point.date, unit: .day),
                                    yStart: .value("Calories", point.eaten),
                                    yEnd: .value("Calories", point.allowance))
                                .foregroundStyle(Color.green.opacity(0.45))
                                .accessibilityHidden(true)
                        } else if point.eaten > point.allowance {
                            BarMark(x: .value("Day", point.date, unit: .day),
                                    yStart: .value("Calories", point.allowance),
                                    yEnd: .value("Calories", point.eaten))
                                .foregroundStyle(Color.red.opacity(0.85))
                                .accessibilityHidden(true)
                        }
                    }
                }
                .frame(height: 190)
                .chartLegend(.hidden)
                .chartXScale(domain: calorieHistoryDomain)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3),
                          alignment: .leading, spacing: 8) {
                    Label("Logged food", systemImage: "square.fill").labelStyle(.tintedIcon(.orange))
                    Label("Remaining", systemImage: "square.fill").labelStyle(.tintedIcon(.green))
                    Label("Over allowance", systemImage: "square.fill").labelStyle(.tintedIcon(.red))
                }
                .font(.caption).foregroundStyle(.secondary)
                if let average = CalorieBalanceAverage.lastSevenCompletedDays(in: points) {
                    Text(average.label)
                        .font(.subheadline.weight(.medium))
                    Text(average.tdeeLabel)
                        .font(.subheadline.weight(.medium))
                    if calibrateForecasts,
                       let calibration = health.forecastCalibration(using: store),
                       let percent = calibration.projectionDeficitPercent(for: health.representativeBudget(for: profile)) {
                        Text("Calibrated plan forecast: \(percent.formatted(.number.precision(.fractionLength(1))))% deficit")
                            .font(.subheadline.weight(.medium))
                    }
                }
            } else {
                Text("No calorie history yet.").foregroundStyle(.secondary)
            }
            HealthSourcesButton(sources: HealthSource.energy)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private var calorieHistoryDomain: ClosedRange<Date> {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let start = calendar.date(byAdding: .day, value: 1 - calorieHistoryDays, to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)
        return start...end
    }

    private func dailyCalorieBalances(profile: FoodProfile) -> [DailyCalorieBalance] {
        health.calorieHistory(profile: profile, store: store, daysIncludingToday: calorieHistoryDays)
    }

    private var fatCard: some View {
        let projection = projectedBodyFat
        let chartRange = bodyFatChartRange(projection: projection)
        let bands = ProgressProjection.visibleACEBands(
            for: profile?.estimateProfile ?? "", chartRange: chartRange)
        let latestReading = health.latestBodyFatPercent ?? health.bodyFatHistory.last?.value
        let today = Calendar.current.startOfDay(for: Date())
        let sixMonths = Calendar.current.date(byAdding: .month, value: 6, to: today) ?? today
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Body fat over time").font(.title3.bold())
                Spacer()
                InfoDisclosure(title: "Body fat over time", message: bodyFatExplanation,
                    sources: HealthSource.bodyFat)
            }
            if let latestReading, let band = bands.first(where: { latestReading >= $0.boundary.percentage }) {
                Label("Latest reading · ACE \(band.boundary.category)", systemImage: "circle.fill")
                    .labelStyle(.tintedIcon(aceColor(for: band.boundary)))
                    .font(.subheadline.weight(.medium))
            }
            Chart {
                ForEach(bands) { band in
                    if band.plottedRange.lowerBound < band.plottedRange.upperBound {
                        RectangleMark(xStart: .value("Account start", firstDay),
                                      xEnd: .value("Six months", sixMonths),
                                      yStart: .value("Category band", band.plottedRange.lowerBound),
                                      yEnd: .value("Category band", band.plottedRange.upperBound))
                            .foregroundStyle(aceColor(for: band.boundary).opacity(0.18))
                            .accessibilityHidden(true)
                    }
                }
                ForEach(bands) { band in
                    let boundary = band.boundary
                    if chartRange.contains(boundary.percentage) {
                        RuleMark(y: .value("ACE category boundary", boundary.percentage))
                            .foregroundStyle(aceColor(for: boundary))
                            .lineStyle(StrokeStyle(lineWidth: boundary.isObesity ? 1.5 : 1, dash: [5, 4]))
                            .accessibilityLabel("ACE \(boundary.category) boundary")
                            .accessibilityValue("\(Int(boundary.percentage)) percent")
                    }
                }
                ForEach(health.bodyFatHistory) { point in
                    LineMark(x: .value("Date", point.date), y: .value("Body fat", point.value),
                             series: .value("Series", "Body fat"))
                        .foregroundStyle(.teal)
                        .accessibilityHidden(true)
                    PointMark(x: .value("Date", point.date), y: .value("Body fat", point.value))
                        .foregroundStyle(.teal)
                        .accessibilityLabel(Self.spokenDay(point.date))
                        .accessibilityValue("Recorded \(Self.spokenPercent(point.value)) body fat")
                }
                ForEach(projection) { point in
                    LineMark(x: .value("Date", point.date), y: .value("Illustrated body fat", point.value),
                             series: .value("Series", "Projected body fat"))
                        .foregroundStyle(.teal)
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: [2, 4]))
                        .accessibilityLabel(Self.spokenDay(point.date))
                        .accessibilityValue("Illustration \(Self.spokenPercent(point.value)) body fat")
                        .accessibilityHidden(!Self.isMonthStart(point.date))
                }
                if let baseline = compositionBaseline {
                    PointMark(x: .value("Date", baseline.date),
                              y: .value("Smoothed start", baseline.composition.bodyFatPercentage))
                        .symbol {
                            Circle().strokeBorder(.teal, lineWidth: 2).frame(width: 9, height: 9)
                        }
                        .accessibilityLabel("Smoothed starting body fat")
                        .accessibilityValue(Self.spokenPercent(baseline.composition.bodyFatPercentage))
                }
            }
            .frame(height: 180)
            .chartYAxisLabel("%")
            .chartYScale(domain: chartRange)
            .chartXScale(domain: firstDay...sixMonths)
            .chartXAxis {
                AxisMarks(values: .stride(by: .month, count: 1)) {
                    AxisGridLine()
                    AxisTick()
                    AxisValueLabel(format: .dateTime.month(.abbreviated))
                }
            }
            HStack(spacing: 14) {
                Label("Body fat", systemImage: "circle.fill").labelStyle(.tintedIcon(.teal))
                Label("Illustration", systemImage: "circle.dotted").labelStyle(.tintedIcon(.teal))
                if compositionBaseline != nil {
                    Label("Smoothed", systemImage: "circle").labelStyle(.tintedIcon(.teal))
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if !bands.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(bands) { band in
                        let color = aceColor(for: band.boundary)
                        HStack(alignment: .top, spacing: 7) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(color.opacity(0.18))
                                .strokeBorder(color, lineWidth: 1)
                                .frame(width: 16, height: 10)
                                .padding(.top, 3)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("ACE \(band.boundary.category) · \(aceRangeLabel(for: band))")
                                if chartRange.contains(band.boundary.percentage) {
                                    Text(aceForecastLabel(for: band.boundary, projection: projection))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .font(.caption)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            HealthSourcesButton(sources: HealthSource.bodyFat)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private var bodyFatExplanation: String {
        var paragraphs: [String] = []
        if health.bodyFatHistory.isEmpty {
            paragraphs.append("No body-fat readings since you joined. An illustration, if shown, uses your latest available Health reading.")
        }
        if projectedBodyFat.isEmpty {
            paragraphs.append("Add a body-fat reading in Apple Health to show an illustration.")
        } else {
            paragraphs.append("Recorded dots show each day’s last body-fat reading. The hollow starting marker uses a seven-day median of available body-fat and weight readings, with one reading per day. With less history it uses the available readings, then the latest earlier weight or saved weight if needed. New Health or scale readings recalibrate the starting point on each refresh.")
            paragraphs.append("The Forbes model starts with fat mass = weight × body-fat percentage / 100, and assigns FM / (FM + 10.4) of sustained weight loss to fat. It recalculates that fraction in small steps as fat mass falls. The rest is fat-free mass, which includes more than muscle. ACE target dates use the same changing body composition.")
            paragraphs.append("Only the plan’s projected sustained loss is partitioned; individual scale drops are not counted as fat loss. Smoothing reduces short-term noise, but Health and scale readings cannot separate water or glycogen fluctuations. The weight illustration still uses \(units.weightEnergyExplanation) and holds recent completed-day TDEE constant. It is a rough illustration, not a prediction.")
            if let baseline = compositionBaseline {
                let body = baseline.composition
                paragraphs.append("Smoothed start: \(units.weight(body.weightKg)), \(body.bodyFatPercentage.formatted(.number.precision(.fractionLength(1))))% body fat; \(units.weight(body.fatMassKg)) fat and \(units.weight(body.fatFreeMassKg)) fat-free mass. Starting fat-loss share: \((body.fatFraction * 100).formatted(.number.precision(.fractionLength(0))))%. Based on \(baseline.fatReadingDays) body-fat and \(baseline.weightReadingDays) weight days near \(baseline.date.formatted(date: .abbreviated, time: .omitted)).")
            }
        }
        if let aceObesityBoundary {
            paragraphs.append("Shaded bands show ACE’s \(profile?.estimateProfile == "female" ? "female" : "male") body-fat categories. Each dashed line marks where a category begins. The obesity boundary starts at \(Int(aceObesityBoundary.percentage))%.")
        } else {
            paragraphs.append("Choose Female or Male in Your details to show the corresponding ACE classification boundary.")
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private func aceRangeLabel(for band: ACEBodyFatBand) -> String {
        let minimum = Int(band.boundary.percentage)
        if let upperLimit = band.upperLimit {
            return "\(minimum)% to under \(Int(upperLimit))%"
        }
        return "\(minimum)% and above"
    }

    private func aceForecastLabel(for boundary: ACEBodyFatBoundary,
                                  projection: [HealthMeasurePoint]) -> String {
        guard let first = projection.first else { return "No projection" }
        let threshold = Int(boundary.percentage)
        if first.value < boundary.percentage { return "Already below \(threshold)%" }
        if first.value == boundary.percentage { return "Starts at \(threshold)%" }
        guard let date = ACEThresholdForecast.crossingDate(for: boundary.percentage, in: projection) else {
            return "\(threshold)% threshold not reached"
        }
        return "Estimated to reach \(threshold)% on \(date.formatted(.dateTime.day().month(.abbreviated).year()))"
    }

    private func bodyFatChartRange(projection: [HealthMeasurePoint]) -> ClosedRange<Double> {
        let values = health.bodyFatHistory.map(\.value) + projection.map(\.value)
        let marker = aceObesityBoundary?.percentage ?? 25
        return max(0, min(values.min() ?? marker, marker) - 5)...(max(values.max() ?? marker, marker) + 5)
    }

    private var projectedBodyFat: [HealthMeasurePoint] {
        guard let profile else { return [] }
        guard let baseline = compositionBaseline else { return [] }
        let anchor = HealthMeasurePoint(date: baseline.date, value: baseline.composition.bodyFatPercentage)
        let today = Calendar.current.startOfDay(for: Date())
        let sixMonths = Calendar.current.date(byAdding: .month, value: 6, to: today) ?? today
        if calibrateForecasts, let trend = health.compositionTrend {
            return trend.projection(from: baseline.composition, startingAt: baseline.date, until: sixMonths,
                gapKcal: health.gapForForecast(profile: profile, store: store, calibrationEnabled: true),
                minimumWeightKg: ProgressProjection.healthyWeightRange(for: profile.heightCm).lowerBound)
                .map { HealthMeasurePoint(date: $0.date, value: $0.body.bodyFatPercentage) }
        }
        return ProgressProjection.bodyFatProjection(anchor: anchor, startWeightKg: baseline.composition.weightKg,
            gapKcal: health.gapForForecast(profile: profile, store: store, calibrationEnabled: calibrateForecasts),
            minimumWeightKg: ProgressProjection.healthyWeightRange(for: profile.heightCm).lowerBound, until: sixMonths)
    }

}
