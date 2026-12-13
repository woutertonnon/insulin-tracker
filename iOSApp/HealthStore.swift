import Foundation
import HealthKit

/// Read-only access to the two Health data types that matter alongside insulin:
/// **workouts**, because exercise changes how insulin behaves, and **glucose**,
/// which the Dexcom G7 app writes into Health.
///
/// Nothing here is written back to Health, and nothing is copied into SwiftData.
/// Health stays the source of truth for both, which avoids having to
/// de-duplicate against samples the Dexcom or Fitness apps may revise later.
///
/// > Dexcom writes to Health in batches rather than continuously, so the newest
/// > reading here can lag the sensor. Treat it as context, not as something to
/// > dose from.
@MainActor
final class HealthStore: ObservableObject {

    struct Workout: Identifiable, Hashable, Sendable {
        let id: UUID
        let start: Date
        let end: Date
        let name: String
        /// Active energy Health attributes to this workout, in kcal. Nil when
        /// the workout was recorded without it — a manually added entry, say.
        let kilocalories: Double?
        /// Which side of the door — see `isOutdoors(_:)`.
        let outdoors: Bool

        var duration: TimeInterval { end.timeIntervalSince(start) }

        /// "32 min", "1 h 05 min"
        var durationText: String {
            let minutes = Int((duration / 60).rounded())
            if minutes < 60 { return "\(minutes) min" }
            return "\(minutes / 60) h \(String(format: "%02d", minutes % 60)) min"
        }
    }

    struct GlucoseSample: Identifiable, Hashable, Sendable {
        let id: UUID
        let date: Date
        /// In whatever unit Health is set to — see `glucoseUnitLabel`.
        let value: Double
    }

    struct DailyEnergy: Identifiable, Hashable, Sendable {
        let day: Date
        let kilocalories: Double
        var id: Date { day }
    }

    struct WeightSample: Identifiable, Hashable, Sendable {
        let id: UUID
        let date: Date
        /// In whatever unit Health is set to — see `weightUnitLabel`.
        let value: Double
    }

    @Published private(set) var workouts: [Workout] = []
    /// The whole query window — three months — oldest first. Empty until the
    /// long query lands; `recentGlucose` is what fills the screen meanwhile.
    @Published private(set) var glucose: [GlucoseSample] = []
    /// The last `recentWindow` of glucose, oldest first.
    ///
    /// Its own array because it is its own query on a cold start: a few hours
    /// of CGM is about a hundred samples and comes back at once, where the
    /// three months behind it are tens of thousands and take seconds. The
    /// glucose card needs only this, so it need not wait for the rest.
    @Published private(set) var recentGlucose: [GlucoseSample] = []
    /// Active energy per calendar day, summed by Health rather than by us.
    @Published private(set) var dailyEnergy: [DailyEnergy] = []
    @Published private(set) var weights: [WeightSample] = []
    /// Follows the unit chosen in Health, so mmol/L and mg/dL both read right
    /// without a setting of our own.
    @Published private(set) var glucoseUnitLabel = "mmol/L"
    /// Follows the unit chosen in Health, so kilograms and pounds both read
    /// right without a setting of our own.
    @Published private(set) var weightUnitLabel = "kg"
    @Published private(set) var didRequestAccess = false

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    private let store = HKHealthStore()
    private var glucoseUnit = HKUnit(from: "mmol/L")
    private var weightUnit = HKUnit.gramUnit(with: .kilo)

    private var glucoseType: HKQuantityType { HKQuantityType(.bloodGlucose) }
    private var energyType: HKQuantityType { HKQuantityType(.activeEnergyBurned) }
    private var weightType: HKQuantityType { HKQuantityType(.bodyMass) }
    /// Read only for the data export: intensity, which energy alone cannot
    /// tell apart, and the movement that never became a recorded workout.
    private var heartRateType: HKQuantityType { HKQuantityType(.heartRate) }
    private var stepType: HKQuantityType { HKQuantityType(.stepCount) }

    /// Ask once for read access to workouts and glucose.
    ///
    /// Health deliberately does not report whether *read* permission was
    /// granted — a denied type simply returns no samples, which is
    /// indistinguishable from having no data. So there is no "authorized"
    /// state to show; empty results are handled the same way either way.
    func requestAccess() async {
        guard Self.isAvailable else { return }
        let read: Set<HKObjectType> = [HKObjectType.workoutType(),
                                       glucoseType,
                                       energyType,
                                       weightType,
                                       heartRateType,
                                       stepType]
        do {
            try await store.requestAuthorization(toShare: [], read: read)
            didRequestAccess = true
            await refreshUnit()
        } catch {
            didRequestAccess = true
        }
    }

    private func refreshUnit() async {
        // Split rather than subscripting the awaited call directly: `try?` would
        // wrap the whole expression, leaving a doubly-optional result.
        let units = try? await store.preferredUnits(for: [glucoseType, weightType])
        if let unit = units?[glucoseType] {
            glucoseUnit = unit
            glucoseUnitLabel = unit.unitString
            // The watch dials readings in this unit too, and the editor here
            // takes them in it, so Health's choice is written down and sent.
            let preferred = GlucoseUnit(label: unit.unitString)
            if preferred != GlucoseUnit.current() {
                preferred.store()
                ConnectivityManager.shared.sendGlucoseUnit(preferred)
            }
        }
        if let unit = units?[weightType] {
            weightUnit = unit
            weightUnitLabel = unit.unitString
        }
    }

    /// Least time between Health queries.
    ///
    /// The view ticks every minute to slide the insulin curve, but Health is
    /// not worth re-querying that often: Dexcom uploads in batches and workouts
    /// land when they end, so a minute-by-minute query would mostly return the
    /// same samples.
    private static let minimumRefreshInterval: TimeInterval = 5 * 60
    private var lastRefresh: Date?

    /// How much glucose `recentGlucose` holds: what the glucose card plots.
    static let recentWindow: TimeInterval = 2 * InsulinMath.duration

    /// Counts the refreshes that brought the full window back. What is derived
    /// from the four series — the averages, the daily rows — is recomputed
    /// when this moves, rather than on every redraw of a view that reads them.
    private(set) var revision = 0

    /// Pull all four series over one window. Failures leave the previous values
    /// in place rather than blanking the UI.
    ///
    /// One window rather than one per series: the trends view plots all four
    /// day by day against each other, so a shorter span on any of them would
    /// leave a chart that stops early and reads as an absence of data rather
    /// than an absence of query. Consumers that want less filter at the point
    /// of use.
    ///
    /// - Parameter force: bypass the interval — used on first appearance, where
    ///   waiting five minutes for anything to show would be absurd.
    func refresh(since: Date, force: Bool = false) async {
        guard Self.isAvailable else { return }
        if !force,
           let last = lastRefresh,
           Date.now.timeIntervalSince(last) < Self.minimumRefreshInterval {
            return
        }
        lastRefresh = .now
        let recentStart = Date.now.addingTimeInterval(-Self.recentWindow)
        async let w = fetchWorkouts(since: since)
        async let g = Self.fetchGlucose(from: store, in: glucoseUnit, since: since)
        async let e = fetchDailyEnergy(since: since)
        async let m = fetchWeights(since: since)

        // With nothing on screen yet, ask for the last few hours on their own
        // and show them as soon as they are back; the long queries above are
        // already running behind this one.
        if glucose.isEmpty,
           let recent = await Self.fetchGlucose(from: store, in: glucoseUnit, since: recentStart) {
            recentGlucose = recent
        }

        let (fetchedWorkouts, fetchedGlucose, fetchedEnergy, fetchedWeights) = await (w, g, e, m)
        if let fetchedWorkouts { workouts = fetchedWorkouts }
        if let fetchedGlucose {
            glucose = fetchedGlucose
            // Oldest first, so the recent ones are a suffix.
            let first = fetchedGlucose.firstIndex { $0.date >= recentStart } ?? fetchedGlucose.endIndex
            recentGlucose = Array(fetchedGlucose[first...])
        }
        if let fetchedEnergy { dailyEnergy = fetchedEnergy }
        if let fetchedWeights { weights = fetchedWeights }
        revision += 1
    }

    /// - Parameter limit: the newest this many; nil for every one, which only
    ///   the export asks for.
    private func fetchWorkouts(since: Date, limit: Int? = 500) async -> [Workout]? {
        let predicate = HKSamplePredicate.workout(
            HKQuery.predicateForSamples(withStart: since, end: nil, options: .strictStartDate)
        )
        let descriptor = HKSampleQueryDescriptor(
            predicates: [predicate],
            sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)],
            // Three months of daily training, with headroom. The newest are
            // kept, so a very heavy log loses its oldest days rather than its
            // most recent ones.
            limit: limit
        )
        guard let samples = try? await descriptor.result(for: store) else { return nil }
        return samples.map {
            Workout(id: $0.uuid,
                    start: $0.startDate,
                    end: $0.endDate,
                    name: Self.name(for: $0.workoutActivityType),
                    kilocalories: $0.statistics(for: HKQuantityType(.activeEnergyBurned))?
                        .sumQuantity()?
                        .doubleValue(for: .kilocalorie()),
                    outdoors: Self.isOutdoors($0))
        }
    }

    /// Static and nonisolated so that turning tens of thousands of Health
    /// samples into values happens off the main actor, which this class is
    /// otherwise bound to.
    nonisolated private static func fetchGlucose(from store: HKHealthStore,
                                                 in unit: HKUnit,
                                                 since: Date) async -> [GlucoseSample]? {
        let predicate = HKSamplePredicate.quantitySample(
            type: HKQuantityType(.bloodGlucose),
            predicate: HKQuery.predicateForSamples(withStart: since, end: nil, options: .strictStartDate)
        )
        let descriptor = HKSampleQueryDescriptor(
            predicates: [predicate],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)],
            // Ninety days of CGM at five-minute intervals is ~26,000 samples;
            // leave headroom rather than silently truncating the oldest days,
            // which are exactly the ones the long windows are made of.
            limit: 40000
        )
        guard let samples = try? await descriptor.result(for: store) else { return nil }
        return samples.map {
            GlucoseSample(id: $0.uuid,
                          date: $0.startDate,
                          value: $0.quantity.doubleValue(for: unit))
        }
    }

    /// Active energy per calendar day.
    ///
    /// Summed by Health with a statistics collection rather than by pulling
    /// every sample and adding them up here: the watch writes active energy in
    /// small, frequent increments, so three months of raw samples runs to tens
    /// of thousands of rows to produce ninety numbers.
    private func fetchDailyEnergy(since: Date) async -> [DailyEnergy]? {
        let calendar = Calendar.current
        let anchor = calendar.startOfDay(for: since)
        let predicate = HKSamplePredicate.quantitySample(
            type: energyType,
            predicate: HKQuery.predicateForSamples(withStart: anchor, end: nil, options: .strictStartDate)
        )
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: predicate,
            options: .cumulativeSum,
            anchorDate: anchor,
            intervalComponents: DateComponents(day: 1)
        )
        guard let collection = try? await descriptor.result(for: store) else { return nil }
        return collection.statistics().compactMap { statistic in
            guard let sum = statistic.sumQuantity() else { return nil }
            return DailyEnergy(day: calendar.startOfDay(for: statistic.startDate),
                               kilocalories: sum.doubleValue(for: .kilocalorie()))
        }
    }

    /// Every weight reading in the window. Not one per day — people weigh
    /// themselves when they remember to, and the gaps are the honest picture.
    private func fetchWeights(since: Date) async -> [WeightSample]? {
        let predicate = HKSamplePredicate.quantitySample(
            type: weightType,
            predicate: HKQuery.predicateForSamples(withStart: since, end: nil, options: .strictStartDate)
        )
        let descriptor = HKSampleQueryDescriptor(
            predicates: [predicate],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)],
            limit: 2000
        )
        guard let samples = try? await descriptor.result(for: store) else { return nil }
        let unit = weightUnit
        return samples.map {
            WeightSample(id: $0.uuid,
                         date: $0.startDate,
                         value: $0.quantity.doubleValue(for: unit))
        }
    }

    // MARK: - Export

    /// Everything Health lets this app read, from the first sample on, as rows
    /// of the data export — see `DataExport`.
    ///
    /// Queried afresh rather than taken from the published arrays: those stop
    /// at the window the charts show, and an export that quietly stopped there
    /// would read as having no older data. A series whose query fails comes
    /// back empty, which the count beside the share button makes plain.
    ///
    /// - Parameter logStart: the oldest logged entry. Active energy, steps and
    ///   heart rate are summarised into buckets rather than listed, so they
    ///   need a start; they begin at whichever of this and the first CGM
    ///   reading is earlier.
    func exportRows(logStart: Date?) async -> [DataExport.Row] {
        guard Self.isAvailable else { return [] }
        // Fixed units, whatever Health is set to. Glucose needs its molar mass
        // to convert from mg/dL.
        let mmolPerLitre = HKUnit.moleUnit(with: .milli, molarMass: HKUnitMolarMassBloodGlucose)
            .unitDivided(by: .liter())
        let cgm = await exportSamples(of: glucoseType, in: mmolPerLitre, label: "mmol/L", series: .cgm) ?? []
        let weights = await exportSamples(of: weightType, in: .gramUnit(with: .kilo), label: "kg", series: .weight) ?? []

        var buckets: [DataExport.Row] = []
        if let first = [cgm.first?.start, logStart].compactMap({ $0 }).min() {
            buckets += await exportBuckets(of: energyType, since: first, options: .cumulativeSum) { s in
                s.sumQuantity().map {
                    [DataExport.Row(series: .activeEnergy, start: s.startDate, end: s.endDate,
                                    value: $0.doubleValue(for: .kilocalorie()), unit: "kcal",
                                    source: "Health")]
                } ?? []
            } ?? []
            buckets += await exportBuckets(of: stepType, since: first, options: .cumulativeSum) { s in
                s.sumQuantity().map {
                    [DataExport.Row(series: .steps, start: s.startDate, end: s.endDate,
                                    value: $0.doubleValue(for: .count()), unit: "steps",
                                    source: "Health")]
                } ?? []
            } ?? []
            let bpm = HKUnit.count().unitDivided(by: .minute())
            buckets += await exportBuckets(of: heartRateType, since: first,
                                           options: [.discreteAverage, .discreteMax]) { s in
                var rows: [DataExport.Row] = []
                if let mean = s.averageQuantity() {
                    rows.append(DataExport.Row(series: .heartRate, start: s.startDate, end: s.endDate,
                                               value: mean.doubleValue(for: bpm), unit: "bpm",
                                               source: "Health"))
                }
                if let peak = s.maximumQuantity() {
                    rows.append(DataExport.Row(series: .heartRateMax, start: s.startDate, end: s.endDate,
                                               value: peak.doubleValue(for: bpm), unit: "bpm",
                                               source: "Health"))
                }
                return rows
            } ?? []
        }

        let workouts = (await fetchWorkouts(since: .distantPast, limit: nil) ?? []).map {
            DataExport.Row(series: .workout, start: $0.start, end: $0.end, value: $0.kilocalories,
                           unit: "kcal", source: "Health", detail: $0.name,
                           outdoors: $0.outdoors, id: $0.id.uuidString)
        }
        return cgm + weights + buckets + workouts
    }

    private func exportSamples(of type: HKQuantityType, in unit: HKUnit, label: String,
                               series: DataExport.Series) async -> [DataExport.Row]? {
        let predicate = HKSamplePredicate.quantitySample(
            type: type,
            predicate: HKQuery.predicateForSamples(withStart: nil, end: nil, options: [])
        )
        let descriptor = HKSampleQueryDescriptor(
            predicates: [predicate],
            sortDescriptors: [SortDescriptor(\.startDate, order: .forward)],
            limit: nil
        )
        guard let samples = try? await descriptor.result(for: store) else { return nil }
        return samples.map { sample -> DataExport.Row in
            let typedIn = (sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool) == true
            return DataExport.Row(series: series, start: sample.startDate,
                                  value: sample.quantity.doubleValue(for: unit), unit: label,
                                  source: sample.sourceRevision.source.name,
                                  detail: typedIn ? "user entered" : "",
                                  id: sample.uuid.uuidString)
        }
    }

    /// A series summarised by Health into five-minute buckets, the CGM's own
    /// spacing, so each reading has one bucket to line up with.
    ///
    /// Buckets rather than raw samples: the watch writes energy and steps in
    /// small, frequent increments, and heart rate every few seconds during a
    /// workout, so the raw samples run to millions. Health's statistics also
    /// settle the overlap between what the watch and the phone each counted.
    private func exportBuckets(of type: HKQuantityType, since: Date, options: HKStatisticsOptions,
                               rows: (HKStatistics) -> [DataExport.Row]) async -> [DataExport.Row]? {
        let anchor = Calendar.current.startOfDay(for: since)
        let predicate = HKSamplePredicate.quantitySample(
            type: type,
            predicate: HKQuery.predicateForSamples(withStart: anchor, end: nil, options: .strictStartDate)
        )
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: predicate,
            options: options,
            anchorDate: anchor,
            intervalComponents: DateComponents(minute: 5)
        )
        guard let collection = try? await descriptor.result(for: store) else { return nil }
        return collection.statistics().flatMap(rows)
    }

    /// Three kilograms expressed in whatever unit Health is set to — the pad
    /// the weight chart leaves either side of the range it plots.
    ///
    /// Converted through `HKQuantity` rather than by matching the unit label,
    /// so pounds and stones get a band of the same physical size rather than
    /// the same number.
    var weightAxisPadding: Double {
        HKQuantity(unit: .gramUnit(with: .kilo), doubleValue: 3)
            .doubleValue(for: weightUnit)
    }

    /// Most recent reading, if any. From the recent hours when there are any,
    /// which is also what is there first on a cold start; otherwise the newest
    /// of the long window, however old.
    var latestGlucose: GlucoseSample? { recentGlucose.last ?? glucose.last }

    /// Health's unit as the app's own type, for readings logged by hand.
    var glucoseUnitPreference: GlucoseUnit { GlucoseUnit(label: glucoseUnitLabel) }

    /// Formatted for the unit in use: mmol/L wants a decimal, mg/dL does not.
    func format(_ sample: GlucoseSample) -> String {
        glucoseUnitLabel.contains("mol")
            ? String(format: "%.1f", sample.value)
            : String(Int(sample.value.rounded()))
    }

    // MARK: - Indoors or out

    /// Whether a workout happened outside, which decides whether a finger-
    /// prick reading taken during it is adjusted for the weather.
    ///
    /// The Workout app says so outright for the kinds that come in both
    /// flavours — Indoor Cycle against Outdoor Cycle, treadmill against the
    /// road — and that word is taken first. Swims say pool or open water.
    /// Otherwise the kind decides: the ones that only happen outside are
    /// outside, and everything else — the gym, the court, the rink, which
    /// might be either — is treated as inside, where being wrong costs least.
    private static func isOutdoors(_ workout: HKWorkout) -> Bool {
        if let indoor = workout.metadata?[HKMetadataKeyIndoorWorkout] as? Bool {
            return !indoor
        }
        switch workout.workoutActivityType {
        case .swimming:
            guard let raw = workout.metadata?[HKMetadataKeySwimmingLocationType] as? NSNumber,
                  let location = HKWorkoutSwimmingLocationType(rawValue: raw.intValue) else { return false }
            return location == .openWater
        case .running, .walking, .cycling, .wheelchairRunPace, .wheelchairWalkPace,
             .hiking, .trackAndField,
             .paddleSports, .sailing, .surfingSports, .waterSports,
             .snowSports, .downhillSkiing, .crossCountrySkiing, .snowboarding,
             .golf, .fishing, .hunting, .equestrianSports, .discSports,
             .soccer, .rugby, .americanFootball, .australianFootball,
             .baseball, .softball, .lacrosse, .cricket:
            return true
        default:
            return false
        }
    }

    /// The workouts as the temperature rule wants them.
    var outings: [Temperature.Outing] {
        workouts.compactMap {
            $0.start <= $0.end ? Temperature.Outing(span: $0.start...$0.end, outdoors: $0.outdoors) : nil
        }
    }

    // MARK: - Activity names

    /// HealthKit has no display names for activity types, so the common ones
    /// are spelled out and anything else falls back to "Workout".
    private static func name(for type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: return "Run"
        case .walking: return "Walk"
        case .cycling: return "Cycle"
        case .swimming: return "Swim"
        case .hiking: return "Hike"
        case .traditionalStrengthTraining,
             .functionalStrengthTraining: return "Strength"
        case .highIntensityIntervalTraining: return "HIIT"
        case .yoga: return "Yoga"
        case .rowing: return "Row"
        case .elliptical: return "Elliptical"
        case .stairClimbing: return "Stairs"
        case .dance: return "Dance"
        case .soccer: return "Football"
        case .tennis: return "Tennis"
        case .basketball: return "Basketball"
        case .climbing: return "Climbing"
        case .crossTraining: return "Cross-training"
        case .coreTraining: return "Core"
        case .flexibility: return "Stretching"
        case .skatingSports: return "Skating"
        case .snowSports, .downhillSkiing: return "Snow sports"
        case .paddleSports: return "Paddling"
        case .surfingSports: return "Surfing"
        case .golf: return "Golf"
        case .martialArts, .boxing: return "Martial arts"
        default: return "Workout"
        }
    }
}
