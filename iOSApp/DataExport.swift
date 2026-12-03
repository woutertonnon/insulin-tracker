import Foundation

/// Everything the app knows, as one CSV, for analysis off the phone.
///
/// One file in long format — a row per sample, a column saying which series
/// it belongs to — rather than a file per series, because one file is one
/// attachment, one AirDrop and one `read_csv`, and the series are unevenly
/// spaced anyway: CGM every five minutes, doses when they happen, weight when
/// remembered. Energy, steps and heart rate come summarised into
/// five-minute buckets, the CGM's own spacing.
///
/// Fixed units whatever Health is set to — mmol/L, kg, kcal, U, steps, bpm — so files
/// exported either side of a change of unit line up. Times are ISO 8601 with
/// the UTC offset this phone's time zone had at that moment, which keeps both
/// the instant and the local clock time. Coordinates are left out: the
/// temperature they were used to look up is in the file instead.
enum DataExport {
    enum Series: String, Sendable, CaseIterable {
        case cgm
        case fingerprick
        case bolus
        case basal
        case weight
        case activeEnergy = "active_energy"
        case steps
        case heartRate = "heart_rate"
        case heartRateMax = "heart_rate_max"
        case workout

        var title: String {
            switch self {
            case .cgm: return "CGM readings"
            case .fingerprick: return "Finger-pricks"
            case .bolus: return "Bolus doses"
            case .basal: return "Basal doses"
            case .weight: return "Weights"
            case .activeEnergy: return "Active energy, 5 min"
            case .steps: return "Steps, 5 min"
            case .heartRate: return "Heart rate mean, 5 min"
            case .heartRateMax: return "Heart rate peak, 5 min"
            case .workout: return "Workouts"
            }
        }
    }

    /// One line of the file. Only `series`, `start` and `unit` are always set.
    struct Row: Sendable {
        var series: Series
        var start: Date
        /// For a workout or a five-minute bucket; nil for an instant.
        var end: Date? = nil
        var value: Double? = nil
        var unit: String = ""
        /// The app that wrote the sample to Health — "Dexcom G7", say — or
        /// "log" for this app's own entries.
        var source: String = ""
        /// A workout's kind, or "user entered" for a sample typed into Health
        /// by hand.
        var detail: String = ""
        /// Finger-pricks only: outside air, and the badge as saved.
        var temperature: Double? = nil
        var outdoors: Bool? = nil
        var moving: Bool? = nil
        var id: String = ""
    }

    static let header = "series,start,end,value,unit,source,detail,temperature_c,outdoors,moving,id"

    /// The log's own entries. On the main actor because they are SwiftData
    /// objects; what comes out is plain values.
    @MainActor
    static func rows(from entries: [LogEntry]) -> [Row] {
        entries.map { entry -> Row in
            switch entry.kind {
            case .glucose:
                return Row(series: .fingerprick, start: entry.timestamp, value: entry.amount,
                           unit: "mmol/L", source: "log", temperature: entry.temperature,
                           outdoors: entry.outdoors, moving: entry.moving, id: entry.id.uuidString)
            case .insulin:
                return Row(series: .bolus, start: entry.timestamp, value: entry.amount,
                           unit: "U", source: "log", id: entry.id.uuidString)
            case .basal:
                return Row(series: .basal, start: entry.timestamp, value: entry.amount,
                           unit: "U", source: "log", id: entry.id.uuidString)
            }
        }
    }

    static func counts(_ rows: [Row]) -> [Series: Int] {
        rows.reduce(into: [:]) { $0[$1.series, default: 0] += 1 }
    }

    /// The whole file, oldest row first.
    static func csv(_ rows: [Row], timeZone: TimeZone) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]

        let sorted = rows.sorted {
            $0.start != $1.start ? $0.start < $1.start : $0.series.rawValue < $1.series.rawValue
        }

        var out = header + "\n"
        out.reserveCapacity(sorted.count * 90)
        for row in sorted {
            let fields = [
                row.series.rawValue,
                formatter.string(from: row.start),
                row.end.map { formatter.string(from: $0) } ?? "",
                row.value.map(number) ?? "",
                row.unit,
                row.source,
                row.detail,
                row.temperature.map(number) ?? "",
                row.outdoors.map { $0 ? "true" : "false" } ?? "",
                row.moving.map { $0 ? "true" : "false" } ?? "",
                row.id,
            ]
            out += fields.map(escape).joined(separator: ",")
            out += "\n"
        }
        return out
    }

    /// Written to the temporary directory under a dated name, which is the
    /// name the share sheet, Mail and Files will show.
    static func write(_ csv: String, now: Date, timeZone: TimeZone) throws -> URL {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = timeZone
        day.dateFormat = "yyyy-MM-dd"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("insulin-export-\(day.string(from: now)).csv")
        try Data(csv.utf8).write(to: url, options: .atomic)
        return url
    }

    /// Four decimals are well past any of these instruments' precision, and
    /// keep a reading converted from mg/dL from trailing fifteen digits.
    private static func number(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        return String((value * 10_000).rounded() / 10_000)
    }

    /// RFC 4180 quoting, for the source and workout names that might carry a
    /// comma or a quote.
    private static func escape(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else {
            return field
        }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
