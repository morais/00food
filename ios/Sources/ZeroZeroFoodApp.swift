import AppIntents
import SwiftUI

@main struct ZeroZeroFoodApp: App {
    @UIApplicationDelegateAdaptor(FoodAppDelegate.self) private var appDelegate
    @State private var store: FoodStore
    @State private var health: HealthEnergy
    @State private var watchBridge: PhoneWatchBridge
    @State private var replayOnboarding: Bool
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(MeasurementPreference.key) private var unitPreference = MeasurementPreference.system.rawValue
    @State private var measurementSystem = Locale.current.measurementSystem

    private var units: FoodUnitSystem {
        (MeasurementPreference(rawValue: unitPreference) ?? .system).resolved(measurementSystem: measurementSystem)
    }

    init() {
        let foodStore = FoodStore()
        AppDependencyManager.shared.add(dependency: foodStore)
        AgentResponsePush.shared.store = foodStore
        let healthData = HealthEnergy()
        _store = State(initialValue: foodStore)
        _health = State(initialValue: healthData)
        _watchBridge = State(initialValue: PhoneWatchBridge(store: foodStore, health: healthData))
        _replayOnboarding = State(initialValue: OnboardingReplay.consumeRequest())
    }

    var body: some Scene {
        WindowGroup {
            RootView(replayOnboarding: $replayOnboarding)
                .environment(store)
                .environment(health)
                .environment(\.foodUnits, units)
                .onChange(of: units) { _, _ in watchBridge.resume() }
                .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                    measurementSystem = Locale.current.measurementSystem
                    watchBridge.resume()
                }
                .onChange(of: watchBridge.content, initial: true) { _, _ in watchBridge.resume() }
                .task {
                    watchBridge.resume()
                    if scenePhase == .active { DailyFeedbackBackground.schedule(for: store) }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        measurementSystem = Locale.current.measurementSystem
                        watchBridge.resume()
                        DailyFeedbackBackground.schedule(for: store)
                    }
                }
                .onChange(of: store.dailyFeedbackEnabled) { _, _ in
                    if scenePhase == .active || !store.dailyFeedbackEnabled {
                        DailyFeedbackBackground.schedule(for: store)
                    }
                }
                .onChange(of: store.accountId) { _, _ in
                    if scenePhase == .active || !store.signedIn {
                        DailyFeedbackBackground.schedule(for: store)
                    }
                }
                .onChange(of: store.needsSignIn) { _, _ in
                    DailyFeedbackBackground.schedule(for: store)
                }
        }
        .backgroundTask(.appRefresh(DailyFeedbackBackground.identifier)) {
            await DailyFeedbackBackground.refresh(store: store, health: health)
        }
    }
}
