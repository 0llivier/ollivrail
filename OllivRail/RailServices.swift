import Foundation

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
