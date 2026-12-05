import Foundation
import SwiftUI
import UserNotifications

// Verified public contracts of an external timetable provider; no account cookies are used.
enum LiveRailService {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    static func board(stationCode: String, date: Date) async throws -> LiveStationBoard {
        try validateCode(stationCode)
        return try await get("/api/station/\(stationCode)", query: dateQuery(date))
    }
    static func stationDisruptions(stationCode: String, date: Date) async throws -> LiveStationDisruptions {
        try validateCode(stationCode)
        return try await get("/api/disruptions/station/\(stationCode)", query: dateQuery(date))
    }
    static func trainDisruptions(number: String, date: Date) async throws -> LiveTrainDisruptions {
        guard !number.isEmpty, number.count <= 8, number.allSatisfy(\.isNumber) else { throw LiveRailError.invalidInput }
        return try await get("/api/train/\(number)/piv", query: dateQuery(date))
    }
    static func itineraries(origin: Station, destination: Station, date: Date) async throws -> LiveItineraryResponse {
        guard origin.id != destination.id else { throw LiveRailError.sameStation }
        try validateCode(origin.id); try validateCode(destination.id)
        return try await get("/api/itinerary/search", query: dateQuery(date) + [
            .init(name: "from", value: origin.id), .init(name: "to", value: destination.id)
        ])
    }
    static func activeDisruptions() async throws -> LiveActiveDisruptions {
        try await get("/api/disruptions/active", query: [])
    }
    private static func dateQuery(_ date: Date) -> [URLQueryItem] { [.init(name: "date", value: railServiceDate(date))] }
    private static func validateCode(_ code: String) throws {
        guard !code.isEmpty, code.count <= 80, code.allSatisfy({ $0.isLetter || $0.isNumber || "_:-".contains($0) }) else {
            throw LiveRailError.invalidInput
        }
    }
    private static func get<T: Decodable>(_ path: String, query: [URLQueryItem]) async throws -> T {
        var parts = URLComponents()
        parts.scheme = "https"; parts.host = "maxrail.app"; parts.path = path; parts.queryItems = query
        guard let url = parts.url else { throw LiveRailError.invalidInput }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch {
            // No network: last copy kept on the iPhone (stops, boards, disruptions).
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled,
               let cached = OfflineCache.load(url), let value = try? JSONDecoder().decode(T.self, from: cached) { return value }
            throw error
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw LiveRailError.unavailable }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 404 { throw LiveRailError.notFound }
            if http.statusCode == 429 { throw LiveRailError.rateLimited }
            throw LiveRailError.unavailable
        }
        do {
            let value = try JSONDecoder().decode(T.self, from: data)
            OfflineCache.store(data, for: url)
            return value
        } catch { throw LiveRailError.invalidResponse }
    }
}

enum LiveRailError: LocalizedError {
    case invalidInput, sameStation, notFound, rateLimited, unavailable, invalidResponse
    var errorDescription: String? {
        switch self {
        case .invalidInput: return "La gare ou le numéro de train n’est pas reconnu."
        case .sameStation: return "Choisissez deux gares différentes."
        case .notFound: return "Aucune donnée n’est disponible pour cette recherche et cette date."
        case .rateLimited: return "Le service reçoit trop de demandes. Réessayez dans un instant."
        case .unavailable: return "Le service d’horaires en ligne est momentanément indisponible."
        case .invalidResponse: return "Le service a renvoyé des données que cette version ne peut pas lire."
        }
    }
}

struct LiveStationBoard: Decodable {
    let date: String
    let stationCode: String
    let stationName: String?
    let trains: [BoardTrain]
    let nearbyStations: [NearbyStation]?
    struct NearbyStation: Decodable, Identifiable {
        let name, code: String
        var id: String { code }
    }
    struct BoardTrain: Decodable, Identifiable {
        let trainNo: String
        let axe, source, primaryOrigin, primaryDestination: String?
        let isDeparture: Bool?
        let stationTime, realArr, realDep: String?
        let delayMin: Double?
        let state, voie: RailScalarText?
        var id: String { trainNo + "|" + (stationTime ?? "") + "|" + String(isDeparture ?? true) }
        var scheduledDate: Date? { railISODate(stationTime) }
        var actualDate: Date? { railISODate(isDeparture == false ? realArr : realDep) }
        var serviceName: String {
            if axe?.hasPrefix("ouigo") == true { return "OUIGO" }
            if axe?.hasPrefix("ic_") == true { return "INTERCITÉS" }
            if axe == "ter" { return "TER" }
            // The endpoint does not consistently provide a commercial operator.
            return "Train"
        }
        var isCancelled: Bool {
            let normalized = state?.value.lowercased() ?? ""
            return ["cancelled", "canceled", "deleted", "supprimé", "no_service"].contains(normalized)
        }
    }
}

struct RailScalarText: Decodable {
    let value: String
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let n = try? c.decode(Int.self) { value = String(n) }
        else { value = String(try c.decode(Double.self)) }
    }
}

struct LiveTrainDisruptions: Decodable {
    let trainNo, date: String
    let disruptions: [LiveDisruption]
    let hasDisruptions: Bool
    let summary: Summary
    struct Summary: Decodable {
        let isCancelled, hasDelays, hasModifications: Bool
        let maxDelayMin: Double?
        let primaryEffect, primaryMessage: String?
    }
}
struct LiveStationDisruptions: Decodable {
    let stationCode, date: String
    let disruptions: [LiveDisruption]
    let hasDisruptions: Bool
}
struct LiveDisruption: Decodable, Identifiable {
    let id, trainNo: String
    let trainDate, effect, status, message, cause, updatedAt: String?
    let impactedStops: [ImpactedStop]?
    let stationImpact: ImpactedStop?
    var isCancelled: Bool { effect == "NO_SERVICE" }
    /// Reason given by the carrier: the "cause" field, otherwise the part of
    /// the message after « Cause : » or « en raison de/d' ».
    var motif: String? {
        func clean(_ text: String) -> String? {
            var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasSuffix(".") { t.removeLast() }
            guard !t.isEmpty else { return nil }
            return t.prefix(1).uppercased() + t.dropFirst()
        }
        if let cause, let value = clean(cause) { return value }
        guard let message else { return nil }
        for pattern in ["(?i)cause\\s*:\\s*(.+?)(?:\\.|$)", "(?i)en raison (?:de |d['’]|du |des )(.+?)(?:\\.|$)"] {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
               let range = Range(match.range(at: 1), in: message) {
                return clean(String(message[range]))
            }
        }
        return nil
    }
    var title: String {
        switch effect {
        case "NO_SERVICE": return "Train supprimé"
        case "SIGNIFICANT_DELAYS": return "Retard signalé"
        case "MODIFIED_SERVICE": return "Desserte modifiée"
        case "REDUCED_SERVICE": return "Service réduit"
        case "DETOUR": return "Train dévié"
        default: return "Circulation perturbée"
        }
    }
    struct ImpactedStop: Decodable {
        let stopName, stopLabel, uic8Sncf: String?
        let baseArrivalTime, baseDepartureTime, amendedArrivalTime, amendedDepartureTime: String?
        let arrivalDelayMin, departureDelayMin: Double?
        let stopTimeEffect, arrivalStatus, departureStatus: String?
        var label: String {
            if let stopName { return stopName }
            if let stopLabel { return stopLabel }
            if let uic8Sncf { return UICStationNames.name(uic8Sncf) ?? "Gare \(uic8Sncf)" }
            return "Arrêt concerné"
        }
        var isRemoved: Bool {
            let statuses: [String] = [stopTimeEffect, arrivalStatus, departureStatus].compactMap { $0 }
            return statuses.contains(where: { $0 == "deleted" || $0 == "cancelled" })
        }
        var isAdded: Bool {
            let statuses: [String] = [stopTimeEffect, arrivalStatus, departureStatus].compactMap { $0 }
            return statuses.contains("added")
        }
    }
}

struct LiveItineraryResponse: Decodable {
    let date, from, to, mode: String
    let itineraries: [Itinerary]
    struct Itinerary: Decodable, Identifiable {
        let legs: [Leg]
        let totalDurationMin, numTransfers: Int
        let isFullyEligible: Bool?
        let departureTime, arrivalTime: String
        var id: String { legs.map { "\($0.trainNo)-\($0.from)-\($0.to)-\($0.depMs)" }.joined(separator: "|") }
    }
    struct Leg: Decodable, Identifiable {
        let from, to, fromName, toName, dep, arr, trainNo: String
        let depMs, arrMs: Double
        let axe, trainType: String?
        let eligible: Bool?
        var id: String { "\(trainNo)-\(from)-\(to)-\(depMs)" }
        var departureDate: Date { Date(timeIntervalSince1970: depMs / 1000) }
        var arrivalDate: Date { Date(timeIntervalSince1970: arrMs / 1000) }
    }
}

struct LiveActiveDisruptions: Decodable {
    let date: String
    let cancelled, delayed, modified: [Item]
    var items: [Item] { cancelled + delayed + modified }
    struct Item: Decodable, Identifiable {
        let trainNo: String
        let effect, status, message, origin, destination, departureTime: String?
        let maxDelayMin: Double?
        var id: String { trainNo + "|" + (effect ?? "") }
    }
}

func railServiceDate(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "yyyy-MM-dd"
    return f.string(from: date)
}
func railISODate(_ value: String?) -> Date? {
    guard let value else { return nil }
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = f.date(from: value) { return date }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: value)
}
func railDuration(_ minutes: Int) -> String {
    if minutes < 60 { return "\(minutes) min" }
    return String(format: "%d h %02d", minutes / 60, minutes % 60)
}
func railDelay(_ minutes: Double) -> String { "\(Int(minutes.rounded())) min" }


/// Station names by UIC code, from SNCF open data (gares de voyageurs).
/// Downloaded once (≈150 Ko), kept 30 days in Caches, usable offline.
enum UICStationNames {
    private static let url = URL(string: "https://ressources.data.sncf.com/api/explore/v2.1/catalog/datasets/gares-de-voyageurs/exports/json?select=nom,codes_uic")!
    private static var file: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("ollivrail-uic-names.json")
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String]?
    private static func key(_ code: String) -> String {
        let digits = code.filter(\.isNumber)
        return digits.count > 8 ? String(digits.suffix(8)) : digits
    }
    static func name(_ code: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if cache == nil, let data = try? Data(contentsOf: file) {
            cache = (try? JSONSerialization.jsonObject(with: data)) as? [String: String]
        }
        return cache?[key(code)]
    }
    static func refreshIfNeeded() async {
        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        if let date = attrs?[.modificationDate] as? Date, Date().timeIntervalSince(date) < 30 * 86_400 { return }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
        var map: [String: String] = [:]
        for row in rows {
            guard let name = row["nom"] as? String, let codes = row["codes_uic"] as? String else { continue }
            for code in codes.split(separator: ";") { map[key(String(code))] = name }
        }
        guard map.count > 500, let out = try? JSONSerialization.data(withJSONObject: map) else { return }
        try? out.write(to: file, options: .atomic)
        lock.lock(); cache = map; lock.unlock()
    }
}


// MARK: - Info trafic SNCF Voyageurs (grandes lignes)

/// Public traffic messages of sncf-voyageurs.com by axis (Nord, Est, Sud-Est,
/// Ouest-Sud-Ouest): incidents, delays and works with their cause, read like
/// the official « Informations trafic » page. Cached 5 minutes.
enum SNCFTrafficInfo {
    struct Item: Decodable, Hashable, Identifiable {
        let type: String?
        let title: String
        let description: String?
        let updatedAt: String?
        var id: String { title + (updatedAt ?? "") }
        /// Description without HTML, paragraphs kept, links dropped.
        var text: String {
            var t = description ?? ""
            t = t.replacingOccurrences(of: "</p>", with: "\n").replacingOccurrences(of: "<br>", with: "\n")
            t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            for (a, b) in [("&nbsp;", " "), ("&amp;", "&"), ("&#39;", "’"), ("&quot;", "\""), ("&rsquo;", "’")] { t = t.replacingOccurrences(of: a, with: b) }
            let lines = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.lowercased().contains("cliquez ci-contre") }
            return lines.joined(separator: "\n")
        }
        var updated: Date? { ISO8601DateFormatter.fractional.date(from: updatedAt ?? "") ?? ISO8601DateFormatter().date(from: updatedAt ?? "") }
        var isWorks: Bool { (type ?? "").lowercased().contains("travaux") }
    }
    private struct Response: Decodable { let perturbation, retard, travaux, information: [Item]? }

    private static let axes: [(String, [String])] = [
        ("Sud-Est", ["gare de lyon", "lyon", "marseille", "montpellier", "nimes", "valence", "avignon", "grenoble", "geneve", "nice",
                     "toulon", "dijon", "bellegarde", "annecy", "chambery", "perpignan", "creusot", "macon", "aix-en-provence", "beziers",
                     "narbonne", "cannes", "antibes", "saint-etienne", "besancon", "lausanne", "milan", "turin", "modane"]),
        ("Est", ["paris est", "strasbourg", "metz", "nancy", "reims", "mulhouse", "champagne", "colmar", "luxembourg", "francfort", "stuttgart"]),
        ("Nord", ["paris nord", "lille", "arras", "douai", "dunkerque", "calais", "valenciennes", "amiens", "bruxelles", "londres", "tourcoing"]),
        ("Ouest-Sud-Ouest", ["montparnasse", "bordeaux", "rennes", "nantes", "brest", "tours", "poitiers", "toulouse", "angers", "le mans",
                             "la rochelle", "quimper", "hendaye", "bayonne", "saint-malo", "lorient", "vannes", "angouleme", "biarritz", "pau"]),
    ]
    private static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR")).lowercased()
    }
    static func axes(for stations: [String]) -> [String] {
        let names = stations.map(fold)
        return axes.filter { axis in names.contains { n in axis.1.contains { n.contains($0) } } }.map(\.0)
    }

    private static var cache: [String: (Date, [Item])] = [:]
    private static func fetch(_ axis: String) async -> [Item] {
        if let (at, items) = cache[axis], Date().timeIntervalSince(at) < 300 { return items }
        let now = ISO8601DateFormatter.fractional.string(from: Date())
        var c = URLComponents(string: "https://www.sncf-voyageurs.com/api/bff/informations/")!
        c.queryItems = [.init(name: "perimetreAffichage", value: axis), .init(name: "language", value: "fr"),
                        .init(name: "startDateRange", value: now), .init(name: "endDateRange", value: now)]
        guard let url = c.url, let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let r = try? JSONDecoder().decode(Response.self, from: data) else { return cache[axis]?.1 ?? [] }
        let items = (r.perturbation ?? []) + (r.retard ?? []) + (r.travaux ?? []) + (r.information ?? [])
        cache[axis] = (Date(), items)
        return items
    }

    /// Messages for a train: incidents of its axis first (those naming one of
    /// its stations at the top), works only when they name one of its stations.
    static func items(for stations: [String]) async -> [Item] {
        var all: [Item] = []
        for axis in axes(for: stations) { all += await fetch(axis) }
        let names = stations.map(fold).flatMap { n -> [String] in
            [n] + n.split(whereSeparator: { " -".contains($0) }).map(String.init).filter { $0.count >= 5 }
        }
        func concerns(_ i: Item) -> Bool { let hay = fold(i.title + " " + i.text); return names.contains { hay.contains($0) } }
        var seen = Set<String>()
        let unique = all.filter { seen.insert($0.title).inserted }
        let incidents = unique.filter { !$0.isWorks }.sorted { concerns($0) && !concerns($1) }
        let works = unique.filter { $0.isWorks && concerns($0) }
        return incidents + works
    }
}

extension ISO8601DateFormatter {
    static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
}

// MARK: - Portail Wi-Fi à bord (wifi.sncf, TGV Lyria)

/// Données du portail embarqué : cause du retard, qualité Wi-Fi, forfait data,
/// distance au prochain arrêt. Lyria est interrogé quand wifi.sncf ne répond pas.
@MainActor
final class OnboardPortal: ObservableObject {
    static let shared = OnboardPortal()

    enum Provider: String { case sncf = "Wi-Fi SNCF", lyria = "TGV Lyria", nomad = "Wi-Fi TER / Intercités" }

    struct NextStop { let name: String; let time: Date?; let remainingKm: Double?; let progress: Double? }

    @Published private(set) var provider: Provider?
    @Published private(set) var delayMinutes: Int?
    @Published private(set) var delayReason: String?
    @Published private(set) var wifiQuality: Int?
    @Published private(set) var connectedDevices: Int?
    @Published private(set) var dataConsumedMB: Double?
    @Published private(set) var dataTotalMB: Double?
    @Published private(set) var dataReset: Date?
    @Published private(set) var nextStop: NextStop?
    @Published private(set) var speedKmh: Int?
    @Published private(set) var vehicleID: String?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var latitude: Double?
    @Published private(set) var longitude: Double?
    @Published private(set) var trainNumber: String?
    /// Bar car attendance, read loosely (the format is not documented).
    @Published private(set) var barStatus: String?
    struct SpeedSample: Identifiable { let id = UUID(); let date: Date; let kmh: Int }
    @Published private(set) var speedSamples: [SpeedSample] = []

    private var lastNotifiedReason: String?

    func poll() async {
        if await pollSNCF() { provider = .sncf; updatedAt = Date(); notifyReason(); notifyData(); record(); return }
        if await pollLyria() { provider = .lyria; updatedAt = Date(); record(); return }
        if await pollNomad() { provider = .nomad; updatedAt = Date(); notifyData(); return }
        if let updatedAt, Date().timeIntervalSince(updatedAt) > 300 { reset() }
    }

    private func reset() {
        provider = nil; delayMinutes = nil; delayReason = nil; wifiQuality = nil; connectedDevices = nil
        dataConsumedMB = nil; dataTotalMB = nil; dataReset = nil; nextStop = nil; speedKmh = nil
        vehicleID = nil; updatedAt = nil; latitude = nil; longitude = nil; barStatus = nil
    }

    /// Speed curve of the trip and per-train maximum / data, for the end-of-trip summary.
    private func record() {
        guard let speed = speedKmh else { return }
        if let train = trainNumber, recordedTrain != train { speedSamples = []; recordedTrain = train }
        if speedSamples.last.map({ Date().timeIntervalSince($0.date) > 20 }) ?? true {
            speedSamples.append(SpeedSample(date: Date(), kmh: speed))
            if speedSamples.count > 900 { speedSamples.removeFirst(speedSamples.count - 900) }
        }
        if let train = trainNumber { OnboardStats.update(train: train, speed: speed, dataMB: dataConsumedMB) }
    }
    private var recordedTrain: String?

    // MARK: wifi.sncf

    private func pollSNCF() async -> Bool {
        guard let details = await Self.json("https://wifi.sncf/router/api/train/details"),
              details["stops"] is [[String: Any]] || details["number"] != nil else { return false }
        async let statsTask = Self.json("https://wifi.sncf/router/api/connection/statistics")
        async let statusTask = Self.json("https://wifi.sncf/router/api/connection/status")
        async let gpsTask = Self.json("https://wifi.sncf/router/api/train/gps")
        let (stats, status, gps) = await (statsTask, statusTask, gpsTask)

        let stops = (details["stops"] as? [[String: Any]]) ?? []
        var delay = Self.int(details["delay"]) ?? 0
        if delay == 0 { delay = Self.int(stops.last?["delay"]) ?? 0 }
        delayMinutes = delay
        let reason = (details["delayReason"] as? String)?.trimmed
            ?? stops.lazy.compactMap { ($0["delayReason"] as? String)?.trimmed }.first
        delayReason = reason

        // Prochain arrêt : premier segment dont la progression est < 100 %.
        if let index = stops.firstIndex(where: { (Self.double(($0["progress"] as? [String: Any])?["progressPercentage"]) ?? 0) < 100 }) {
            let target = stops.indices.contains(index + 1) ? stops[index + 1] : stops[index]
            let progress = stops[index]["progress"] as? [String: Any]
            let raw = (target["realDate"] as? String) ?? (target["theoricDate"] as? String)
            nextStop = NextStop(name: (target["label"] as? String) ?? "—",
                                time: raw.flatMap { ISO8601DateFormatter.fractional.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) },
                                remainingKm: Self.double(progress?["remainingDistance"]).map { $0 / 1000 },
                                progress: Self.double(progress?["progressPercentage"]).map { $0 / 100 })
        } else { nextStop = nil }

        if let stats {
            wifiQuality = Self.int(stats["quality"]).map { max(0, min(5, $0)) }
            connectedDevices = Self.int(stats["devices"])
        }
        if let status {
            let remaining = Self.double(status["remaining_data"]) ?? 0
            let consumed = Self.double(status["consumed_data"]) ?? 0
            if remaining + consumed > 0 {
                dataConsumedMB = consumed / 1000; dataTotalMB = (remaining + consumed) / 1000
            }
            dataReset = Self.double(status["next_reset"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        }
        if let speed = Self.double(gps?["speed"]) { speedKmh = Int((speed * 3.6).rounded()) }
        latitude = Self.double(gps?["latitude"]); longitude = Self.double(gps?["longitude"])
        let number = (details["number"] as? String ?? (details["number"] as? Int).map(String.init) ?? "").filter(\.isNumber)
        trainNumber = number.isEmpty ? nil : number
        barStatus = Self.barLabel(await Self.json("https://wifi.sncf/router/api/bar/attendance"))
        vehicleID = nil
        return true
    }

    // MARK: TGV Lyria (Next.js : slash final requis, réponses validées sur leur contenu)

    private func pollLyria() async -> Bool {
        let base = "https://wifi.tgv-lyria.com"
        guard let gps = await Self.json("\(base)/api/train/gps/position/"),
              Self.double(gps["latitude"]) != nil, Self.double(gps["longitude"]) != nil else { return false }
        async let travelTask = Self.json("\(base)/api/travel/")
        async let wifiTask = Self.json("\(base)/api/wifi/status/")
        async let vehicleTask = Self.text("\(base)/api/transport/current/")
        let (travel, wifi, vehicle) = await (travelTask, wifiTask, vehicleTask)

        speedKmh = Self.double(gps["speed"]).map { Int(($0 * 3.6).rounded()) }
        latitude = Self.double(gps["latitude"]); longitude = Self.double(gps["longitude"])
        trainNumber = (travel?["identification"] as? String).map { $0.filter(\.isNumber) }.flatMap { $0.isEmpty ? nil : $0 }
        barStatus = nil
        if let wifi, let quality = Self.double(wifi["quality"]) {
            wifiQuality = max(0, min(5, Int(quality)))
            connectedDevices = Self.double(wifi["nbConnectedDevices"]).map { Int($0) }
        }
        if let v = vehicle?.trimmed, v.count < 12, !v.contains("<") { vehicleID = v }

        let overs = ((travel?["stopOvers"] as? [[String: Any]]) ?? [])
            .sorted { (Self.int($0["order"]) ?? 0) < (Self.int($1["order"]) ?? 0) }
        let stops: [(name: String, planned: Date?, real: Date?)] = overs.compactMap { raw in
            guard let node = raw["node"] as? [String: Any] else { return nil }
            let metas = (node["metadatas"] as? [[String: Any]]) ?? []
            let fr = metas.first { ($0["locale"] as? String)?.hasPrefix("fr") == true } ?? metas.first
            guard let name = (fr?["title"] as? String)?.trimmed else { return nil }
            let s = raw["schedule"] as? [String: Any] ?? [:]
            let planned = Self.date(s["initialArrivalDate"]) ?? Self.date(s["initialDepartureDate"])
            let real = Self.date(s["realArrivalDate"]) ?? Self.date(s["realDepartureDate"])
            return (name, planned, real)
        }
        let now = Date()
        if let next = stops.first(where: { ($0.real ?? $0.planned ?? .distantPast) > now }) {
            nextStop = NextStop(name: next.name, time: next.real ?? next.planned, remainingKm: nil, progress: nil)
            if let r = next.real, let p = next.planned { delayMinutes = max(0, Int((r.timeIntervalSince(p) / 60).rounded())) }
        }
        delayReason = nil; dataConsumedMB = nil; dataTotalMB = nil; dataReset = nil
        return true
    }

    // MARK: Wi-Fi TER / Intercités (Nomad Digital, même hôte wifi.sncf)

    private func pollNomad() async -> Bool {
        guard let usage = await Self.json("https://wifi.sncf/api/v1/connection/data-usage"),
              usage["consumed_data"] != nil, usage["quota"] != nil else { return false }
        let used = Self.double(usage["consumed_data"]) ?? 0
        let quota = Self.double(usage["quota"]) ?? 0
        dataConsumedMB = used; dataTotalMB = quota > 0 ? quota : nil
        dataReset = nil; delayMinutes = nil; delayReason = nil; nextStop = nil; speedKmh = nil
        wifiQuality = nil; connectedDevices = nil; vehicleID = nil; latitude = nil; longitude = nil; barStatus = nil
        return true
    }

    // MARK: Alerte de consommation (80 % puis forfait épuisé)

    private var notifiedDataLevel = 0
    private func notifyData() {
        guard let used = dataConsumedMB, let total = dataTotalMB, total > 0 else { return }
        let ratio = used / total
        let level = ratio >= 1 ? 2 : (ratio >= 0.8 ? 1 : 0)
        if level < notifiedDataLevel { notifiedDataLevel = level }   // forfait renouvelé
        guard level > notifiedDataLevel else { return }
        notifiedDataLevel = level
        let content = UNMutableNotificationContent()
        content.title = level == 2 ? "Forfait Wi-Fi épuisé" : "Forfait Wi-Fi à 80 %"
        var body = "\(Int(max(0, total - used).rounded())) Mo restants sur \(Int(total.rounded())) Mo."
        if let reset = dataReset { body += " Renouvelé à \(reset.formatted(.dateTime.hour().minute()))." }
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.wifiData", content: content, trigger: nil))
    }

    // MARK: Notification de la cause du retard

    private func notifyReason() {
        guard let reason = delayReason, (delayMinutes ?? 0) >= 5, reason != lastNotifiedReason else { return }
        lastNotifiedReason = reason
        let content = UNMutableNotificationContent()
        content.title = "Retard de \(delayMinutes ?? 0) min"
        content.body = "Motif annoncé à bord : \(reason)"
        content.interruptionLevel = .timeSensitive
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.onboardReason", content: content, trigger: nil))
    }

    /// Looks for an attendance / occupancy value anywhere in the answer; nil if nothing readable.
    private static func barLabel(_ json: [String: Any]?) -> String? {
        guard let json else { return nil }
        var found: Any?
        func walk(_ v: Any, _ key: String) {
            if found != nil { return }
            if let d = v as? [String: Any] { for (k, x) in d { walk(x, k) } ; return }
            if let a = v as? [Any] { a.forEach { walk($0, key) }; return }
            if key.range(of: "attendance|affluence|occupancy|occupation|crowd|level|rate", options: [.regularExpression, .caseInsensitive]) != nil { found = v }
        }
        walk(json, "")
        if let n = found.flatMap({ double($0) }) {
            let pct = n <= 1 ? n * 100 : n
            guard (0...100).contains(pct) else { return nil }
            return pct < 34 ? "peu fréquenté" : (pct < 67 ? "fréquentation moyenne" : "très fréquenté")
        }
        if let t = found as? String, !t.isEmpty, t.count < 40 {
            switch t.lowercased() {
            case "low", "faible": return "peu fréquenté"
            case "medium", "moyenne", "moderate": return "fréquentation moyenne"
            case "high", "forte", "full": return "très fréquenté"
            default: return t
            }
        }
        return nil
    }

    // MARK: Outils

    private static func request(_ string: String) -> URLRequest? {
        guard let url = URL(string: string) else { return nil }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }
    private static func json(_ string: String) async -> [String: Any]? {
        guard let r = request(string), let result = try? await URLSession.shared.data(for: r),
              (result.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let data = result.0
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    private static func text(_ string: String) async -> String? {
        guard let r = request(string), let result = try? await URLSession.shared.data(for: r),
              (result.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let data = result.0
        if let obj = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) {
            if let s = obj as? String { return s }
            if let d = obj as? [String: Any] { return (d["id"] ?? d["identification"] ?? d["number"]).map { "\($0)" } }
        }
        return String(data: data, encoding: .utf8)
    }
    private static func double(_ v: Any?) -> Double? {
        if let d = v as? Double { return d.isFinite ? d : nil }
        if let i = v as? Int { return Double(i) }
        if let s = v as? String { return Double(s) }
        return nil
    }
    private static func int(_ v: Any?) -> Int? { double(v).map { Int($0.rounded()) } }
    private static func date(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        return ISO8601DateFormatter.fractional.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }
}

private extension String {
    var trimmed: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

/// Carte « À bord » : retard et motif, prochain arrêt, Wi-Fi et forfait data.
struct OnboardPortalCard: View {
    @ObservedObject var portal = OnboardPortal.shared
    @EnvironmentObject var store: RailStore
    @State private var refreshing = false
    @State private var lastTry: Date?

    private func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        await portal.poll()
        lastTry = Date()
        refreshing = false
    }
    /// Refresh button and time of the last successful read.
    private var syncRow: some View {
        HStack(spacing: 8) {
            if let at = portal.updatedAt {
                Text("Dernière synchro \(at.formatted(.dateTime.hour().minute().second()))")
            } else if let lastTry {
                Text("Wi-Fi du train introuvable · essai \(lastTry.formatted(.dateTime.hour().minute()))")
            } else {
                Text("Recherche du Wi-Fi du train…")
            }
            Spacer()
            Button { Task { await refresh() } } label: {
                if refreshing { ProgressView().controlSize(.small) }
                else { Label("Actualiser", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
            }
            .buttonStyle(.bordered).controlSize(.small).disabled(refreshing)
            .accessibilityLabel("Actualiser le Wi-Fi du train")
        }
        .font(.caption2).foregroundStyle(.secondary)
    }

    var body: some View {
        Group {
            if let provider = portal.provider {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("À bord · \(provider.rawValue)", systemImage: "tram.fill").font(.subheadline.bold())
                        Spacer()
                        if let id = portal.vehicleID { Text("Rame \(id)").font(.caption).foregroundStyle(.secondary) }
                        if let s = portal.speedKmh { Text("\(s) km/h").font(.caption.bold()).monospacedDigit() }
                    }
                    if let delay = portal.delayMinutes {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: delay > 0 ? "clock.badge.exclamationmark" : "checkmark.circle")
                                .foregroundStyle(delay > 0 ? .orange : .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(delay > 0 ? "Retard de \(delay) min" : "À l’heure").font(.subheadline.weight(.semibold))
                                if let reason = portal.delayReason {
                                    Text(reason).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if let next = portal.nextStop {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Prochain arrêt : \(next.name)").font(.subheadline)
                                Spacer()
                                if let t = next.time { Text(t, format: .dateTime.hour().minute()).font(.subheadline.bold()).monospacedDigit() }
                            }
                            if let p = next.progress { ProgressView(value: min(1, max(0, p))).tint(Color(red: 0.86, green: 0.71, blue: 0.43)) }
                            if let km = next.remainingKm { Text("Encore \(Int(km.rounded())) km").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    HStack(spacing: 14) {
                        if let q = portal.wifiQuality {
                            HStack(spacing: 4) {
                                Image(systemName: q >= 3 ? "wifi" : "wifi.exclamationmark").foregroundStyle(q >= 3 ? .green : .orange)
                                Text("\(q)/5").monospacedDigit()
                                if let d = portal.connectedDevices { Text("· \(d) connectés").foregroundStyle(.secondary) }
                            }.font(.caption)
                        }
                        Spacer()
                    }
                    if let bar = portal.barStatus {
                        Label("Bar : \(bar)", systemImage: "cup.and.saucer.fill").font(.caption)
                    }
                    if portal.speedSamples.count > 2, let top = portal.speedSamples.map(\.kmh).max() {
                        Label("Vitesse max du trajet : \(top) km/h", systemImage: "gauge.with.dots.needle.67percent").font(.caption)
                    }
                    if let used = portal.dataConsumedMB {
                        DataUsageBlock(used: used, total: portal.dataTotalMB, reset: portal.dataReset)
                    }
                    syncRow
                }
                .padding(14)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 14))
            } else if store.isTravelling {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Connecte-toi au Wi-Fi du train pour suivre ta consommation, le retard et la vitesse.",
                          systemImage: "wifi.slash")
                        .font(.caption).foregroundStyle(.secondary)
                    syncRow
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .task {
            // Every minute, plus the « Actualiser » button.
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
}


/// « Ma conso Wi-Fi » : restant en grand, jauge, détail et renouvellement.
struct DataUsageBlock: View {
    let used: Double
    let total: Double?
    let reset: Date?
    private func mb(_ v: Double) -> String {
        v >= 1000 ? String(format: "%.1f Go", v / 1000).replacingOccurrences(of: ".", with: ",") : "\(Int(v.rounded())) Mo"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().opacity(0.4)
            Text("Ma conso Wi-Fi").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if let total, total > 0 {
                let ratio = min(1, max(0, used / total))
                let tint: Color = ratio >= 1 ? .red : (ratio >= 0.8 ? .orange : .green)
                HStack(alignment: .firstTextBaseline) {
                    Text(mb(max(0, total - used))).font(.title3.bold()).monospacedDigit()
                    Text("restants").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((ratio * 100).rounded())) %").font(.subheadline.bold()).monospacedDigit().foregroundStyle(tint)
                }
                ProgressView(value: ratio).tint(tint)
                HStack {
                    Text("\(mb(used)) utilisés sur \(mb(total))").font(.caption).monospacedDigit()
                    Spacer()
                    if let reset {
                        Text("Renouvelé à \(reset.formatted(.dateTime.hour().minute()))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("\(mb(used)) utilisés").font(.subheadline.bold()).monospacedDigit()
            }
        }
    }
}

/// « Mon trajet » : pourcentage parcouru et restant, barre, temps restant et arrivée.
struct TripProgressCard: View {
    let ticket: Ticket
    @ObservedObject var portal = OnboardPortal.shared
    @State private var depDelay = 0
    @State private var arrDelay = 0
    private let gold = Color(red: 0.90, green: 0.76, blue: 0.48)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            let start = ticket.departureDate.addingTimeInterval(Double(depDelay) * 60)
            let end = max(start.addingTimeInterval(60), ticket.arrivalDate.addingTimeInterval(Double(arrDelay) * 60))
            let ratio = min(1, max(0, now.timeIntervalSince(start) / end.timeIntervalSince(start)))
            let left = max(0, end.timeIntervalSince(now))
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Mon trajet").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((ratio * 100).rounded())) % parcouru").font(.subheadline.bold()).monospacedDigit().foregroundStyle(gold)
                }
                ProgressView(value: ratio).tint(gold)
                HStack {
                    Text(ratio >= 1 ? "Arrivé" : "Reste \(Self.duration(left)) · \(Int(((1 - ratio) * 100).rounded())) %")
                        .font(.caption).monospacedDigit()
                    Spacer()
                    HStack(spacing: 4) {
                        Text("Arrivée \(end.formatted(.dateTime.hour().minute()))").font(.caption.bold()).monospacedDigit()
                        if arrDelay > 0 { Text("+\(arrDelay) min").font(.caption.bold()).foregroundStyle(.orange) }
                    }
                }
            }
            .padding(14)
            .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 14))
        }
        .task(id: ticket.id) {
            while !Task.isCancelled {
                let state = await TrainLiveActivityManager.liveState(for: ticket)
                depDelay = max(0, state.departureDelayMinutes)
                // On board, the train's Wi-Fi gives the most precise delay.
                arrDelay = max(0, portal.provider != nil ? (portal.delayMinutes ?? state.delayMinutes) : state.delayMinutes)
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
    static func duration(_ seconds: TimeInterval) -> String {
        let m = Int((seconds / 60).rounded())
        return m >= 60 ? "\(m / 60) h \(String(format: "%02d", m % 60))" : "\(m) min"
    }
}


/// Per-train maximum speed and Wi-Fi data, kept for the end-of-trip summary.
enum OnboardStats {
    struct Entry: Codable { var maxSpeed: Int; var dataMB: Double? }
    private static let key = "nextstop.onboardStats"
    private static func dayKey(_ train: String, _ day: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone(identifier: "Europe/Paris")
        return train + "|" + f.string(from: day)
    }
    private static func all() -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }
    static func update(train: String, speed: Int, dataMB: Double?) {
        var map = all()
        let k = dayKey(train, Date())
        var e = map[k] ?? Entry(maxSpeed: 0, dataMB: nil)
        e.maxSpeed = max(e.maxSpeed, speed)
        if let dataMB { e.dataMB = dataMB }
        map[k] = e
        if map.count > 60 { map = Dictionary(uniqueKeysWithValues: map.sorted { $0.key > $1.key }.prefix(60).map { ($0.key, $0.value) }) }
        if let data = try? JSONEncoder().encode(map) { UserDefaults.standard.set(data, forKey: key) }
    }
    static func load(train: String, day: Date) -> Entry? { all()[dayKey(train, day)] }
}
