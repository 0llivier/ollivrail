import Foundation
import CoreLocation
import SwiftUI

struct Ticket: Codable, Identifiable {
    let id: String
    let barcodePNG, source, trainLabel, fareName, trainNumber: String
    let destination, origin, comfortClass, fareConditions, priceLabel: String
    let passenger, seat, coach, seatDescription: String
    let departure, arrival: Double
    var departureDate: Date { Date(timeIntervalSince1970: departure) }
    var arrivalDate: Date { Date(timeIntervalSince1970: arrival) }
    var hasBarcode: Bool { !barcodePNG.isEmpty }
}

struct Station: Codable, Identifiable, Hashable {
    let id, name: String
    let latitude, longitude: Double
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

struct Journey: Codable, Identifiable {
    let id, date, trainNumber: String
    let points: [TrackPoint]
    let stops: [TrainStop]
    var title: String { trainNumber.hasPrefix("unknown") ? "Trajet sans numéro" : "Train \(trainNumber)" }
    var maxSpeed: Double { points.compactMap(\.vKmh).max() ?? 0 }
    var mapPoints: [TrackPoint] {
        let step = max(1, points.count / 800)
        return stride(from: 0, to: points.count, by: step).map { points[$0] }
    }
}

struct TrackPoint: Codable, Identifiable {
    let lat, lon: Double
    let t: Double
    let vKmh: Double?
    var id: Double { t }
    var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    var date: Date { Date(timeIntervalSince1970: t > 10_000_000_000 ? t / 1000 : t) }
}

struct TrainStop: Codable {
    let code, label: String
    let latitude, longitude: Double?
    let delay: Double?
    let isRemoved: Bool?
    let realDate, theoricDate: String?
}

@MainActor final class RailStore: ObservableObject {
    /// Store of the running app, used by background wake-ups from the server.
    static weak var current: RailStore?
    lazy var ticketLibrary = TicketLibrary()
    let syncStore = TicketSyncStore()
    lazy var accountSync = TicketAccountSync(store: syncStore) { [weak self] in self?.refreshTickets() }
    @Published var tickets: [Ticket] = []
    /// Tab asked by a deep link or a shortcut ("tickets", "onway").
    @Published var requestedTab: String?
    /// Ticket to open once the Billets tab is shown, and whether to show its code full screen.
    @Published var requestedTicketID: String?
    @Published var requestedTicketScan = false
    /// Grand Voyageur Le Club card asked from the Live Activity.
    @Published var requestedLoyaltyCard = false

    /// Trip under way, otherwise the next departure within 3 hours.
    var currentTrip: Ticket? {
        let now = Date().timeIntervalSince1970
        if let running = tickets.filter({ $0.departure <= now && $0.arrival >= now }).max(by: { $0.departure < $1.departure }) { return running }
        return tickets.filter { $0.departure > now && $0.departure <= now + 3 * 3600 }.min { $0.departure < $1.departure }
    }
    var isTravelling: Bool {
        guard let trip = currentTrip else { return false }
        let now = Date().timeIntervalSince1970
        return trip.departure <= now && trip.arrival >= now
    }

    /// ollivrail://trip/<id> (Live Activity, notifications): OnWay during the
    /// trip, otherwise the ticket — straight to its code when boarding is near.
    func handleDeepLink(_ url: URL) {
        guard url.scheme == "ollivrail" else { return }
        if url.host == "onway" { requestedTab = "onway"; return }
        if url.host == "card" { requestedLoyaltyCard = true; requestedTab = "tickets"; return }
        if url.host == "ticket" {
            // Next ticket, opened straight in full-screen code for the gates.
            let now = Date().timeIntervalSince1970
            guard let next = tickets.filter({ $0.arrival > now && $0.hasBarcode }).min(by: { $0.departure < $1.departure }) else {
                requestedTab = "tickets"; return
            }
            requestedTicketScan = true
            requestedTicketID = next.id
            requestedTab = "tickets"
            return
        }
        guard url.host == "trip" else { return }
        let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let now = Date().timeIntervalSince1970
        guard let ticket = tickets.first(where: { $0.id == id }) else { requestedTab = "onway"; return }
        if ticket.departure <= now && ticket.arrival >= now { requestedTab = "onway"; return }
        requestedTicketScan = ticket.departure > now && ticket.departure <= now + 3 * 3600
        requestedTicketID = id
        requestedTab = "tickets"
    }
    @Published var stations: [Station] = []
    @Published var journeys: [Journey] = []
    @Published var errors: [String] = []
    @Published var selectedJourney: Journey?
    @Published var favoriteIDs: Set<String> = []

    init() {
        defer { RailStore.current = self }
        tickets = ticketLibrary.tickets
        refreshTickets()
        stations = read("stations", as: [Station].self) ?? []
        let defaults = UserDefaults.standard
        // Explicit legacy-key compatibility; all subsequent writes use OllivRail.
        if defaults.object(forKey: "ollivrail.extraStations") == nil,
           let previous = defaults.data(forKey: "reconstruction.extraStations") {
            defaults.set(previous, forKey: "ollivrail.extraStations")
        }
        if defaults.object(forKey: "ollivrail.favorites") == nil,
           let previous = defaults.stringArray(forKey: "reconstruction.favorites") {
            defaults.set(previous, forKey: "ollivrail.favorites")
        }
        if let data = defaults.data(forKey: "ollivrail.extraStations"),
           let extra = try? JSONDecoder().decode([Station].self, from: data) {
            let existing = Set(stations.map(\.id))
            stations.append(contentsOf: extra.filter { !existing.contains($0.id) })
        }
        applyStationEdits()
        applyStationPreset()
        if stations.contains(where: { $0.id.hasPrefix("preset-") }) {
            Task { await resolvePresetStations() }
        }
        let hiddenJourneys = Set(defaults.stringArray(forKey: "ollivrail.hiddenJourneys") ?? [])
        journeys = (read("journeys", as: [Journey].self) ?? []).filter { !hiddenJourneys.contains($0.id) }
        selectedJourney = journeys.last(where: { !$0.stops.isEmpty })
        // One-time reset requested by the owner; future favorites remain editable.
        if !defaults.bool(forKey: "ollivrail.favoritesReset20261130") {
            defaults.set([String](), forKey: "ollivrail.favorites")
            defaults.set(true, forKey: "ollivrail.favoritesReset20261130")
        }
        if let saved = defaults.stringArray(forKey: "ollivrail.favorites") {
            favoriteIDs = Set(saved)
        } else {
            favoriteIDs = []
        }
    }

    private func read<T: Decodable>(_ name: String, as: T.Type) -> T? {
        do {
            guard let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "SeedData") else {
                throw CocoaError(.fileNoSuchFile)
            }
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        } catch {
            errors.append("Impossible de lire \(name) : \(error.localizedDescription)")
            return nil
        }
    }

    var favorites: [Station] { stations.filter { favoriteIDs.contains($0.id) } }
    func refreshTickets() {
        tickets = syncStore.displayTickets(archives: ticketLibrary.tickets)
        ConfirmationReminders.update(tickets)
        TrainLiveActivityManager.refresh(with: tickets)
    }
    func register(_ station: Station) {
        guard !stations.contains(where: { $0.id == station.id }) else { return }
        // A station searched again after deletion comes back at the end of the list.
        var hidden = Set(UserDefaults.standard.stringArray(forKey: "ollivrail.hiddenStations") ?? [])
        if hidden.remove(station.id) != nil { UserDefaults.standard.set(Array(hidden), forKey: "ollivrail.hiddenStations") }
        let names = UserDefaults.standard.dictionary(forKey: "ollivrail.stationNames") as? [String: String] ?? [:]
        stations.append(Station(id: station.id, name: names[station.id] ?? station.name,
                                latitude: station.latitude, longitude: station.longitude))
        if let data = try? JSONEncoder().encode(stations) {
            UserDefaults.standard.set(data, forKey: "ollivrail.extraStations")
        }
        saveStationOrder()
    }

    // MARK: Station list edits (delete, rename, reorder), kept on this device.
    private func applyStationEdits() {
        let defaults = UserDefaults.standard
        let hidden = Set(defaults.stringArray(forKey: "ollivrail.hiddenStations") ?? [])
        let names = defaults.dictionary(forKey: "ollivrail.stationNames") as? [String: String] ?? [:]
        let order = defaults.stringArray(forKey: "ollivrail.stationOrder") ?? []
        var list = stations.filter { !hidden.contains($0.id) }.map { station in
            names[station.id].map { Station(id: station.id, name: $0, latitude: station.latitude, longitude: station.longitude) } ?? station
        }
        if !order.isEmpty {
            let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
            let original = Dictionary(list.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            list.sort { a, b in
                let ra = rank[a.id] ?? Int.max, rb = rank[b.id] ?? Int.max
                return ra != rb ? ra < rb : (original[a.id] ?? 0) < (original[b.id] ?? 0)
            }
        }
        stations = list
    }
    /// The owner's station list, in the order of the reference app (30 Nov 2026).
    /// Known IDs come from the bundled stations; the others are resolved online.
    private static let stationPreset: [(id: String?, name: String, query: String, lat: Double, lon: Double)] = [
        ("FRPMO", "Paris - Montparnasse - Hall 1 & 2", "Paris Montparnasse", 48.841172, 2.320514),
        ("FRPLY", "Paris - Gare de Lyon - Hall 1 & 2", "Paris Gare de Lyon", 48.84494535, 2.37348139),
        ("FRPNO", "Paris Nord", "Paris Gare du Nord", 48.880185, 2.355151),
        ("FRPST", "Paris Est", "Paris Est", 48.87679325, 2.35929552),
        ("FRPAZ", "Paris Austerlitz", "Paris Austerlitz", 48.842285, 2.364891),
        (nil, "Aéroport Charles de Gaulle 2 TGV", "Aéroport Charles de Gaulle 2 TGV", 49.004, 2.571),
        (nil, "Marne-la-Vallée - Chessy", "Marne-la-Vallée Chessy", 48.8696, 2.7826),
        (nil, "Massy TGV", "Massy TGV", 48.7256, 2.2614),
        ("FRLPD", "Lyon Part Dieu", "Lyon Part-Dieu", 45.76059597, 4.85940903),
        (nil, "Lyon Saint-Exupéry TGV", "Lyon Saint-Exupéry TGV", 45.7208, 5.0759),
        (nil, "Lyon Perrache", "Lyon Perrache", 45.7487, 4.8259),
        ("FRBOJ", "Bordeaux Saint-Jean", "Bordeaux Saint-Jean", 44.825873, -0.556697),
        ("FRXYT", "Toulouse Matabiau", "Toulouse Matabiau", 43.611206, 1.453616),
        ("FRMPL", "Montpellier Saint-Roch", "Montpellier Saint-Roch", 43.604738, 3.880674),
        ("FRLLE", "Lille Europe", "Lille Europe", 50.639224, 3.075796),
        ("FRADJ", "Lille Flandres", "Lille Flandres", 50.636577, 3.06987),
        ("FRVLA", "Valence TGV Rhône-Alpes Sud", "Valence TGV", 44.9919069, 4.978652),
        ("FRMSC", "Marseille Saint-Charles", "Marseille Saint-Charles", 43.302666, 5.380407),
        ("FRFNI", "Nîmes Centre", "Nîmes Centre", 43.832313, 4.365872),
        (nil, "Dax", "Dax", 43.7208, -1.0517),
    ]
    private static func presetID(_ name: String) -> String {
        "preset-" + name.searchKey.replacingOccurrences(of: " ", with: "-")
    }
    private func applyStationPreset() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "ollivrail.stationPreset20261130") else { return }
        let byID = Dictionary(stations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let list = Self.stationPreset.map { entry -> Station in
            if let id = entry.id, let known = byID[id] {
                return Station(id: id, name: entry.name, latitude: known.latitude, longitude: known.longitude)
            }
            return Station(id: entry.id ?? Self.presetID(entry.name), name: entry.name, latitude: entry.lat, longitude: entry.lon)
        }
        let keep = Set(list.map(\.id))
        var hidden = Set(defaults.stringArray(forKey: "ollivrail.hiddenStations") ?? [])
        hidden.formUnion(stations.map(\.id).filter { !keep.contains($0) })
        hidden.subtract(keep)
        defaults.set(Array(hidden), forKey: "ollivrail.hiddenStations")
        var names = defaults.dictionary(forKey: "ollivrail.stationNames") as? [String: String] ?? [:]
        for station in list { names[station.id] = station.name }
        defaults.set(names, forKey: "ollivrail.stationNames")
        stations = list
        persistStations()
        defaults.set(true, forKey: "ollivrail.stationPreset20261130")
    }
    /// Replaces temporary entries with the online station (real ID for live boards).
    func resolvePresetStations() async {
        for entry in Self.stationPreset where entry.id == nil {
            let temporary = Self.presetID(entry.name)
            guard stations.contains(where: { $0.id == temporary }) else { continue }
            guard let found = try? await RailAPI.search(entry.query).first,
                  let index = stations.firstIndex(where: { $0.id == temporary }) else { continue }
            if stations.contains(where: { $0.id == found.id }) { stations.remove(at: index); continue }
            stations[index] = Station(id: found.id, name: entry.name, latitude: found.latitude, longitude: found.longitude)
            var names = UserDefaults.standard.dictionary(forKey: "ollivrail.stationNames") as? [String: String] ?? [:]
            names[found.id] = entry.name
            UserDefaults.standard.set(names, forKey: "ollivrail.stationNames")
            var hidden = Set(UserDefaults.standard.stringArray(forKey: "ollivrail.hiddenStations") ?? [])
            if hidden.remove(found.id) != nil { UserDefaults.standard.set(Array(hidden), forKey: "ollivrail.hiddenStations") }
        }
        persistStations()
    }
    private func persistStations() {
        if let data = try? JSONEncoder().encode(stations) {
            UserDefaults.standard.set(data, forKey: "ollivrail.extraStations")
        }
        saveStationOrder()
    }
    private func saveStationOrder() {
        UserDefaults.standard.set(stations.map(\.id), forKey: "ollivrail.stationOrder")
    }
    func moveStations(from source: IndexSet, to destination: Int) {
        stations.move(fromOffsets: source, toOffset: destination)
        saveStationOrder()
    }
    func deleteStations(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let defaults = UserDefaults.standard
        let hidden = Set(defaults.stringArray(forKey: "ollivrail.hiddenStations") ?? []).union(ids)
        defaults.set(Array(hidden), forKey: "ollivrail.hiddenStations")
        stations.removeAll { ids.contains($0.id) }
        favoriteIDs.subtract(ids)
        defaults.set(Array(favoriteIDs), forKey: "ollivrail.favorites")
        saveStationOrder()
    }
    func renameStation(_ id: String, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = stations.firstIndex(where: { $0.id == id }) else { return }
        let old = stations[index]
        stations[index] = Station(id: old.id, name: name, latitude: old.latitude, longitude: old.longitude)
        var names = UserDefaults.standard.dictionary(forKey: "ollivrail.stationNames") as? [String: String] ?? [:]
        names[id] = name
        UserDefaults.standard.set(names, forKey: "ollivrail.stationNames")
    }
    /// Seed histories are bundled read-only; deletion hides them on this device.
    func deleteJourneys(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let defaults = UserDefaults.standard
        let hidden = Set(defaults.stringArray(forKey: "ollivrail.hiddenJourneys") ?? []).union(ids)
        defaults.set(Array(hidden), forKey: "ollivrail.hiddenJourneys")
        journeys.removeAll { ids.contains($0.id) }
        if let selected = selectedJourney, ids.contains(selected.id) {
            selectedJourney = journeys.last(where: { !$0.stops.isEmpty })
        }
    }
    func deleteAllJourneys() { deleteJourneys(Set(journeys.map(\.id))) }
    func toggleFavorite(_ station: Station) {
        if favoriteIDs.contains(station.id) { favoriteIDs.remove(station.id) }
        else { favoriteIDs.insert(station.id) }
        UserDefaults.standard.set(Array(favoriteIDs), forKey: "ollivrail.favorites")
    }
}

struct StationSearchResponse: Decodable {
    let results: [Match]
    struct Match: Decodable {
        let type: String
        let id, label: String
        let lat, lon: Double?
        var station: Station? {
            guard type == "station", let lat, let lon else { return nil }
            return Station(id: id, name: label, latitude: lat, longitude: lon)
        }
    }
}

struct TrainSchedule: Decodable {
    let date, trainNo: String
    let primaryOrigin, primaryDestination: String?
    let stops: [Stop]
    struct Stop: Decodable {
        let name, code: String
        let lat, lon: Double?
        let arrivalTime, departureTime: String?
    }
}

enum RailAPI {
    // Public endpoints observed in the original app's local network cache.
    // Ephemeral sessions do not reuse the original app's authentication data.
    private static let session = URLSession(configuration: .ephemeral)
    static func search(_ term: String) async throws -> [Station] {
        let response: StationSearchResponse = try await get(path: "/api/search", query: [.init(name: "q", value: term)])
        return response.results.compactMap(\.station)
    }
    static func train(_ number: String, date: String) async throws -> TrainSchedule {
        guard !number.isEmpty, number.count <= 8, number.allSatisfy(\.isNumber) else { throw URLError(.badURL) }
        return try await get(path: "/api/train/" + number, query: [.init(name: "date", value: date)])
    }
    private static func get<T: Decodable>(path: String, query: [URLQueryItem]) async throws -> T {
        var parts = URLComponents()
        parts.scheme = "https"; parts.host = "maxrail.app"; parts.path = path; parts.queryItems = query
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            let value = try JSONDecoder().decode(T.self, from: data)
            OfflineCache.store(data, for: url)
            return value
        } catch {
            // No network: last copy kept on the iPhone.
            if let data = OfflineCache.load(url), let value = try? JSONDecoder().decode(T.self, from: data) { return value }
            throw error
        }
    }
}

extension String {
    var searchKey: String { folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR")) }
}

func hour(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
    return f.string(from: date)
}

func day(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "d MMM yyyy"
    return f.string(from: date)
}


/// Offline copies of timetables and train pictures (Caches/OllivRailOffline),
/// kept 14 days, so stops and the train picture stay visible without network.
enum OfflineCache {
    private static let maxAge: TimeInterval = 14 * 86_400
    private static var directory: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OllivRailOffline", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static func file(for url: URL) -> URL {
        let name = Data(url.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        return directory.appendingPathComponent(String(name.suffix(200)))
    }
    static func store(_ data: Data, for url: URL) {
        try? data.write(to: file(for: url), options: .atomic)
    }
    static func load(_ url: URL) -> Data? {
        let f = file(for: url)
        guard let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              Date().timeIntervalSince(date) < maxAge else { return nil }
        return try? Data(contentsOf: f)
    }
    static func purge() {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               Date().timeIntervalSince(d) > maxAge { try? fm.removeItem(at: f) }
        }
    }
    /// Image data: network first, offline copy otherwise.
    static func imageData(_ url: URL) async -> Data? {
        if let (data, response) = try? await URLSession.shared.data(from: url),
           (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
           UIImage(data: data) != nil {
            store(data, for: url); return data
        }
        return load(url)
    }

    private static var lastPrefetch = Date.distantPast
    /// Downloads, while online, what upcoming trips will need offline:
    /// stop list and train pictures for the next 3 days.
    @MainActor static func prefetch(_ tickets: [Ticket]) {
        guard Date().timeIntervalSince(lastPrefetch) > 10 * 60 else { return }
        lastPrefetch = Date()
        let now = Date().timeIntervalSince1970
        let upcoming = tickets.filter { $0.arrival > now && $0.departure < now + 3 * 86_400 }
        Task.detached(priority: .background) {
            purge()
            for ticket in upcoming {
                _ = try? await RailAPI.train(ticket.trainNumber, date: railServiceDate(ticket.departureDate))
                let pictures = await MainActor.run {
                    (TrainCompositionStore.composition(train: ticket.trainNumber, departure: ticket.departureDate)?
                        .vehiclesComposition ?? []).compactMap { TrainCompositionCard.pictureURL($0.pictureUrl) }
                }
                for url in pictures { _ = await imageData(url) }
            }
        }
    }
}

/// Remote picture that stays visible offline (see OfflineCache).
struct OfflineImage<Content: View, Placeholder: View, Failure: View>: View {
    let url: URL
    @ViewBuilder let content: (Image) -> Content
    @ViewBuilder let placeholder: () -> Placeholder
    @ViewBuilder let failure: () -> Failure
    @State private var image: UIImage?
    @State private var failed = false
    var body: some View {
        Group {
            if let image { content(Image(uiImage: image)) }
            else if failed { failure() }
            else { placeholder() }
        }
        .task(id: url) {
            if let data = OfflineCache.load(url), let cached = UIImage(data: data) { image = cached }
            if let data = await OfflineCache.imageData(url), let fresh = UIImage(data: data) { image = fresh }
            else if image == nil { failed = true }
        }
    }
}
