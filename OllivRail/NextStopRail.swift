import SwiftUI
import MapKit
import UserNotifications
import WidgetKit
import WebKit

private let railGold = Color(red: 0.90, green: 0.76, blue: 0.48)
private func railHHmm(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
    f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
    return f.string(from: date)
}

// MARK: - Voie probable (relevés de voies)

/// Every platform seen for a train at a station is kept on this iPhone; the most
/// frequent one is shown as « voie probable » before the official display.
enum PlatformHistory {
    private static let key = "nextstop.platformHistory"
    private static func all() -> [String: [String: Int]] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Int]] ?? [:]
    }
    private static func id(_ train: String, _ station: String) -> String { train + "|" + station.searchKey }
    /// One observation per train, station and day.
    static func record(train: String, station: String, platform: String, day: Date) {
        guard !train.isEmpty, !platform.isEmpty else { return }
        let seenKey = "nextstop.platformSeen." + id(train, station) + "|" + railServiceDate(day)
        guard !UserDefaults.standard.bool(forKey: seenKey) else { return }
        UserDefaults.standard.set(true, forKey: seenKey)
        var map = all()
        var counts = map[id(train, station)] ?? [:]
        counts[platform, default: 0] += 1
        map[id(train, station)] = counts
        UserDefaults.standard.set(map, forKey: key)
    }
    static func predict(train: String, station: String) -> (platform: String, count: Int, total: Int)? {
        guard let counts = all()[id(train, station)], let best = counts.max(by: { $0.value < $1.value }) else { return nil }
        let total = counts.values.reduce(0, +)
        guard total >= 2, Double(best.value) / Double(total) >= 0.5 else { return nil }
        return (best.key, best.value, total)
    }
}

// MARK: - Ponctualité relevée

/// Delay of every train seen on station boards and in tracking (one value per day).
enum PunctualityLog {
    private static let key = "nextstop.punctuality"
    private static func all() -> [String: Int] { UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:] }
    static func record(train: String, day: Date, delay: Int) {
        guard !train.isEmpty else { return }
        var map = all()
        let k = train + "|" + railServiceDate(day)
        map[k] = max(map[k] ?? 0, delay)
        if map.count > 4000 { map = Dictionary(uniqueKeysWithValues: map.sorted { $0.key.suffix(10) > $1.key.suffix(10) }.prefix(3000).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(map, forKey: key)
    }
    static func history(train: String) -> [(date: String, delay: Int)] {
        all().filter { $0.key.hasPrefix(train + "|") }.map { (String($0.key.dropFirst(train.count + 1)), $0.value) }.sorted { $0.date > $1.date }
    }
}

struct PunctualityView: View {
    @State private var number = ""
    @State private var rows: [(date: String, delay: Int)] = []
    @State private var today: String?
    var body: some View {
        List {
            Section {
                TextField("Numéro du train (ex. 6206)", text: $number).keyboardType(.numberPad)
                Button("Voir la ponctualité") { Task { await load() } }.disabled(number.filter(\.isNumber).isEmpty)
            }
            if let today { Section("Aujourd’hui") { Text(today) } }
            if !rows.isEmpty {
                let late = rows.filter { $0.delay >= 5 }.count
                Section("Relevés (\(rows.count) jours)") {
                    Text("\(Int((Double(rows.count - late) / Double(rows.count) * 100).rounded())) % à l’heure (moins de 5 min)")
                        .font(.headline).foregroundStyle(railGold)
                    ForEach(rows.indices, id: \.self) { i in
                        HStack { Text(rows[i].date); Spacer(); Text(rows[i].delay > 0 ? "+\(rows[i].delay) min" : "à l’heure").foregroundStyle(rows[i].delay >= 5 ? .orange : .secondary) }
                    }
                }
            } else if !number.isEmpty {
                Text("Pas encore de relevé pour ce train. NextStop note les retards des trains vus sur les tableaux des gares et pendant tes trajets.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Ponctualité d’un train")
    }
    private func load() async {
        let n = number.filter(\.isNumber)
        rows = PunctualityLog.history(train: n)
        if let live = try? await LiveRailService.trainDisruptions(number: n, date: Date()) {
            let d = Int((live.summary.maxDelayMin ?? 0).rounded())
            PunctualityLog.record(train: n, day: Date(), delay: d)
            today = live.summary.isCancelled ? "Supprimé" : (d > 0 ? "Retard de \(d) min" : "À l’heure")
            rows = PunctualityLog.history(train: n)
        }
    }
}

// MARK: - État du réseau

struct NetworkStatusCard: View {
    let ticket: Ticket?
    @State private var data: LiveActiveDisruptions?
    var body: some View {
        Group {
            if let data {
                let mine = lineItems(data)
                let level = severity(mine)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Circle().fill(level == 2 ? Color.red : (level == 1 ? Color.orange : Color.green)).frame(width: 10, height: 10)
                        Text("État du réseau").font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(data.delayed.count) retards · \(data.cancelled.count) suppressions en France").font(.caption2).foregroundStyle(.secondary)
                    }
                    if ticket != nil {
                        Text(mine.isEmpty ? "Rien à signaler sur ta ligne." : "\(mine.count) train\(mine.count > 1 ? "s" : "") perturbé\(mine.count > 1 ? "s" : "") sur ta ligne")
                            .font(.subheadline)
                        ForEach(mine.prefix(3)) { item in
                            Text("Train \(item.trainNo) · \(item.origin ?? "") → \(item.destination ?? "")" + (item.maxDelayMin.map { " · +\(Int($0)) min" } ?? ""))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .task {
            data = try? await LiveRailService.activeDisruptions()
            for item in data?.items ?? [] { PunctualityLog.record(train: item.trainNo, day: Date(), delay: Int(item.maxDelayMin ?? 0)) }
        }
    }
    private func severity(_ items: [LiveActiveDisruptions.Item]) -> Int {
        let cancelled = items.contains { item in
            let text = ((item.effect ?? "") + " " + (item.status ?? "")).lowercased()
            return text.contains("cancel") || text.contains("supprim")
        }
        if cancelled || items.count >= 6 { return 2 }
        return items.count >= 2 ? 1 : 0
    }
    /// Trains whose origin or destination shares a city with the traveller's trip.
    private func lineItems(_ d: LiveActiveDisruptions) -> [LiveActiveDisruptions.Item] {
        guard let ticket else { return [] }
        let words = [ticket.origin, ticket.destination].flatMap { $0.searchKey.split(separator: " ").map(String.init) }
            .filter { $0.count >= 4 && !["gare", "saint", "centre", "ville"].contains($0) }
        return d.items.filter { item in
            let hay = ((item.origin ?? "") + " " + (item.destination ?? "")).searchKey
            return words.contains { hay.contains($0) }
        }
    }
}

// MARK: - Trains en circulation sur ma ligne

struct LineTrainsMapView: View {
    let ticket: Ticket
    struct Moving: Identifiable { let id: String; let coordinate: CLLocationCoordinate2D; let delay: Int; let label: String }
    @State private var trains: [Moving] = []
    @State private var loading = true
    @State private var camera: MapCameraPosition = .automatic

    var body: some View {
        Map(position: $camera) {
            ForEach(trains) { t in
                Annotation(t.label, coordinate: t.coordinate) {
                    Image(systemName: "tram.fill").font(.caption).foregroundStyle(.black)
                        .padding(6).background(t.id == ticket.trainNumber ? railGold : (t.delay >= 5 ? Color.orange : Color.white), in: Circle())
                }
            }
        }
        .overlay(alignment: .top) {
            Text(loading ? "Recherche des trains…" : "\(trains.count) train\(trains.count > 1 ? "s" : "") en circulation · position estimée")
                .font(.caption).padding(8).background(.ultraThinMaterial, in: Capsule()).padding(.top, 8)
        }
        .navigationTitle("Trains sur ma ligne").navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        defer { loading = false }
        let day = railServiceDate(Date())
        guard let schedule = try? await RailAPI.train(ticket.trainNumber, date: railServiceDate(ticket.departureDate)) else { return }
        let points = legPoints(ticket, schedule: schedule)
        guard let first = points.first, let last = points.last else { return }
        var numbers: [String: Int] = [:]
        for code in [first.code, last.code] where !code.isEmpty {
            if let board = try? await LiveRailService.board(stationCode: code, date: Date()) {
                for t in board.trains {
                    numbers[t.trainNo] = Int(t.delayMin ?? 0)
                    PunctualityLog.record(train: t.trainNo, day: Date(), delay: Int(t.delayMin ?? 0))
                }
            }
        }
        var found: [Moving] = []
        let now = Date()
        for (number, delay) in numbers.prefix(16) {
            guard let s = try? await RailAPI.train(number, date: day) else { continue }
            let stops = s.stops.compactMap { stop -> (CLLocationCoordinate2D, Date)? in
                guard let lat = stop.lat, let lon = stop.lon, let t = railISODate(stop.departureTime ?? stop.arrivalTime) else { return nil }
                return (CLLocationCoordinate2D(latitude: lat, longitude: lon), t.addingTimeInterval(Double(delay) * 60))
            }
            guard let a = zip(stops, stops.dropFirst()).first(where: { $0.0.1 <= now && $0.1.1 > now }) else { continue }
            let f = now.timeIntervalSince(a.0.1) / a.1.1.timeIntervalSince(a.0.1)
            let c = CLLocationCoordinate2D(latitude: a.0.0.latitude + (a.1.0.latitude - a.0.0.latitude) * f,
                                           longitude: a.0.0.longitude + (a.1.0.longitude - a.0.0.longitude) * f)
            found.append(Moving(id: number, coordinate: c, delay: delay, label: number + (delay > 0 ? " +\(delay)" : "")))
            trains = found
        }
    }
}

// MARK: - Recherche de trajets et favoris

struct FavoriteRoute: Codable, Identifiable, Hashable {
    let from: Station
    let to: Station
    var id: String { from.id + ">" + to.id }
}

@MainActor enum FavoriteRoutes {
    private static let key = "nextstop.favoriteRoutes"
    static func all() -> [FavoriteRoute] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([FavoriteRoute].self, from: data)) ?? []
    }
    static func toggle(_ r: FavoriteRoute) {
        var list = all()
        if let i = list.firstIndex(of: r) { list.remove(at: i) } else { list.append(r) }
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
        Task { await refreshWidget(force: true) }
    }
    private static var lastRefresh = Date.distantPast
    /// Next 3 departures of each favourite route, saved for the widget.
    static func refreshWidget(force: Bool = false) async {
        guard force || Date().timeIntervalSince(lastRefresh) > 900 else { return }
        lastRefresh = Date()
        var out: [FavoriteRoutesSnapshot.Route] = []
        for r in all().prefix(3) {
            var deps: [FavoriteRoutesSnapshot.Departure] = []
            if let res = try? await LiveRailService.itineraries(origin: r.from, destination: r.to, date: Date()) {
                for it in res.itineraries where (it.legs.first?.departureDate ?? .distantPast) > Date() {
                    guard let leg = it.legs.first else { continue }
                    deps.append(.init(departure: leg.departureDate, arrival: it.legs.last?.arrivalDate ?? leg.arrivalDate,
                                      train: it.legs.map(\.trainNo).joined(separator: "+"), eligible: it.isFullyEligible == true))
                    if deps.count == 3 { break }
                }
            }
            out.append(.init(from: r.from.name, to: r.to.name, departures: deps))
        }
        FavoriteRoutesSnapshot.save(FavoriteRoutesSnapshot(routes: out, updatedAt: Date()))
        WidgetCenter.shared.reloadTimelines(ofKind: "NextStopFavorites")
    }
}

struct TripSearchView: View {
    @State private var from: Station?
    @State private var to: Station?
    @State private var date = Date()
    @State private var picking: Int?
    @State private var results: [LiveItineraryResponse.Itinerary] = []
    @State private var loading = false
    @State private var error: String?
    @State private var onlyMax = false
    @State private var favorites = FavoriteRoutes.all()

    var body: some View {
        List {
            Section {
                Button { picking = 0 } label: { row("Départ", from?.name) }
                Button { picking = 1 } label: { row("Arrivée", to?.name) }
                Button { let t = from; from = to; to = t } label: { Label("Inverser", systemImage: "arrow.up.arrow.down") }
                DatePicker("Date et heure", selection: $date)
                Toggle("Éligibles MAX JEUNE seulement", isOn: $onlyMax)
                Button { Task { await search() } } label: {
                    HStack { Spacer(); if loading { ProgressView() } else { Text("Rechercher").bold() }; Spacer() }
                }.disabled(from == nil || to == nil || loading)
            }
            if let from, let to {
                let fav = FavoriteRoute(from: from, to: to)
                Button { FavoriteRoutes.toggle(fav); favorites = FavoriteRoutes.all() } label: {
                    Label(favorites.contains(fav) ? "Retirer des favoris" : "Ajouter aux trajets favoris (widget)", systemImage: favorites.contains(fav) ? "star.slash" : "star")
                }
            }
            if !favorites.isEmpty {
                Section("Favoris") {
                    ForEach(favorites) { f in
                        Button { from = f.from; to = f.to; Task { await search() } } label: { Text("\(f.from.name) → \(f.to.name)") }
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.orange).font(.caption) }
            Section(results.isEmpty ? "" : "Trains") {
                ForEach(results.filter { !onlyMax || $0.isFullyEligible == true }) { it in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(it.departureTime) → \(it.arrivalTime)").font(.headline).monospacedDigit()
                            Spacer()
                            if it.isFullyEligible == true {
                                Text("MAX JEUNE").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(railGold.opacity(0.2), in: Capsule()).foregroundStyle(railGold)
                            }
                        }
                        Text("\(it.totalDurationMin / 60) h \(String(format: "%02d", it.totalDurationMin % 60)) · " +
                             (it.numTransfers == 0 ? "direct" : "\(it.numTransfers) correspondance\(it.numTransfers > 1 ? "s" : "")") +
                             " · " + it.legs.map(\.trainNo).joined(separator: " + "))
                            .font(.caption).foregroundStyle(.secondary)
                        if let leg = it.legs.first, let p = PlatformHistory.predict(train: leg.trainNo, station: leg.fromName) {
                            Text("Voie probable \(p.platform)").font(.caption2).foregroundStyle(railGold)
                        }
                    }
                }
                if !results.isEmpty {
                    Link(destination: URL(string: "https://www.sncf-connect.com/app/home/search")!) {
                        Label("Réserver dans SNCF Connect", systemImage: "arrow.up.right.square")
                    }
                }
            }
        }
        .navigationTitle("Rechercher un trajet")
        .sheet(isPresented: Binding(get: { picking != nil }, set: { if !$0 { picking = nil } })) {
            StationPicker { station in if picking == 0 { from = station } else { to = station } }
        }
    }
    private func row(_ title: String, _ value: String?) -> some View {
        HStack { Text(title).foregroundStyle(.secondary); Spacer(); Text(value ?? "Choisir").foregroundStyle(value == nil ? .secondary : .primary) }
    }
    private func search() async {
        guard let from, let to else { return }
        loading = true; error = nil
        defer { loading = false }
        do { results = try await LiveRailService.itineraries(origin: from, destination: to, date: date).itineraries }
        catch { results = []; self.error = "Recherche indisponible pour le moment." }
    }
}

// MARK: - Résumé du matin

@MainActor enum MorningBrief {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "nextstop.morningBrief") as? Bool ?? true }
    static var hour: Int { UserDefaults.standard.object(forKey: "nextstop.morningHour") as? Int ?? 7 }
    private static var lastPlan = Date.distantPast
    /// Plans (and refreshes) the summary of today's or tomorrow's trips at the chosen hour.
    static func plan(_ tickets: [Ticket], now: Date) async {
        guard enabled, now.timeIntervalSince(lastPlan) > 1800 else { return }
        lastPlan = now
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Paris")!
        for offset in 0...1 {
            guard let day = cal.date(byAdding: .day, value: offset, to: now),
                  let fire = cal.date(bySettingHour: hour, minute: 0, second: 0, of: day), fire > now else { continue }
            let trips = tickets.filter { cal.isDate($0.departureDate, inSameDayAs: day) && $0.departureDate > fire }
                .sorted { $0.departure < $1.departure }
            let id = "nextstop.morning." + railServiceDate(day)
            guard !trips.isEmpty else { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id]); continue }
            var lines: [String] = []
            for t in trips.prefix(3) {
                var line = "\(railHHmm(t.departureDate)) \(t.origin) → \(t.destination) (train \(t.trainNumber))"
                if let p = PlatformHistory.predict(train: t.trainNumber, station: t.origin) { line += ", voie probable \(p.platform)" }
                lines.append(line)
            }
            if let first = trips.first {
                let news = await SNCFTrafficInfo.announced(for: [first.origin, first.destination], on: first.departureDate)
                if !news.isEmpty { lines.append("⚠️ " + news[0].title) }
            }
            let c = UNMutableNotificationContent()
            c.title = trips.count > 1 ? "☀️ Tes \(trips.count) trains du jour" : "☀️ Ton train du jour"
            c.body = lines.joined(separator: "\n")
            c.userInfo = ["ticketID": trips[0].id]
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c,
                trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)))
        }
    }
}

// MARK: - Cartes du billet : voie probable, échange, réseau

struct TicketRailCards: View {
    let ticket: Ticket
    @State private var official: String?
    @State private var showMap = false
    var body: some View {
        VStack(spacing: 12) {
            if ticket.departureDate > Date(), official == nil, let p = PlatformHistory.predict(train: ticket.trainNumber, station: ticket.origin) {
                HStack(spacing: 10) {
                    Text(p.platform).font(.title2.bold()).frame(minWidth: 44, minHeight: 44)
                        .background(railGold.opacity(0.2), in: RoundedRectangle(cornerRadius: 10)).foregroundStyle(railGold)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Voie probable").font(.subheadline.weight(.semibold))
                        Text("Vue \(p.count) fois sur \(p.total) pour ce train, en attendant l’affichage officiel.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
            }
            if ticket.departureDate > Date() {
                NetworkStatusCard(ticket: ticket)
                Button { showMap = true } label: {
                    Label("Trains en circulation sur ma ligne", systemImage: "map.fill")
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
                }.buttonStyle(.plain)
                Link(destination: URL(string: "https://www.sncf-connect.com/app/trips")!) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Échanger ou annuler", systemImage: "arrow.left.arrow.right").font(.subheadline.weight(.semibold))
                        Text(exchangeHint).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                    .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
                }.buttonStyle(.plain)
            }
        }
        .task(id: ticket.id) {
            if ticket.departureDate > Date() { official = await TrainLiveActivityManager.liveState(for: ticket).platform }
        }
        .sheet(isPresented: $showMap) {
            NavigationStack {
                LineTrainsMapView(ticket: ticket)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { showMap = false } } }
            }
        }
    }
    /// Short hint drawn from the ticket's own conditions, if it mentions an exchange.
    private var exchangeHint: String {
        let text = ticket.fareConditions
        if let range = text.range(of: "[^.]*([ée]chang|annul|rembours)[^.]*\\.?", options: [.regularExpression, .caseInsensitive]) {
            return String(text[range]).trimmingCharacters(in: .whitespaces)
        }
        return "Ouvre tes voyages dans SNCF Connect pour échanger ou annuler ce billet."
    }
}

// MARK: - Alertes MAX JEUNE (MAX PLANNER)

/// Reads the official MAX PLANNER (free MAX JEUNE seats per train) inside the
/// traveller's own MAX JEUNE session, in a hidden page of the official site.
@MainActor final class MaxPlanner: NSObject, WKNavigationDelegate {
    static let shared = MaxPlanner()
    struct Proposal: Decodable, Identifiable, Hashable {
        let arr, dep, num: String
        let count: Int
        let orig, dest: String?
        let type: String?
        var id: String { num + dep }
        var departure: Date? { MaxPlanner.parse(dep) }
        var arrival: Date? { MaxPlanner.parse(arr) }
    }
    struct StationRef: Codable, Hashable, Identifiable { let codeStation: String; let station: String; var id: String { codeStation } }
    private static let origin = "https://www.maxjeune-tgvinoui.sncf"
    private var ready = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    private lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: TicketAccountProvider.maxJeune.dataStoreID)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        view.navigationDelegate = self
        return view
    }()

    nonisolated static func parse(_ s: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd'T'HH:mm"; f.timeZone = TimeZone(identifier: "Europe/Paris")
        return f.date(from: s)
    }

    private func prepare() async -> Bool {
        if ready, webView.url?.host?.hasSuffix("maxjeune-tgvinoui.sncf") == true { return true }
        webView.load(URLRequest(url: URL(string: Self.origin + "/sncf-connect/max-planner")!))
        return await withCheckedContinuation { c in
            waiters.append(c)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(25))
                self?.finish(false)
            }
        }
    }
    private func finish(_ ok: Bool) {
        ready = ok
        let w = waiters; waiters = []
        w.forEach { $0.resume(returning: ok) }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(webView.url?.host?.hasSuffix("maxjeune-tgvinoui.sncf") == true)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(false) }

    private func get(_ path: String) async -> Data? {
        guard await prepare() else { return nil }
        let js = "const r = await fetch(url, {credentials: 'include', headers: {accept: 'application/json'}}); if (!r.ok) return ''; return await r.text();"
        guard let text = try? await webView.callAsyncJavaScript(js, arguments: ["url": Self.origin + path], contentWorld: .page) as? String,
              !text.isEmpty else { ready = false; return nil }
        return Data(text.utf8)
    }

    func stations(_ label: String) async -> [StationRef] {
        let q = label.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? label
        struct R: Decodable { let stations: [StationRef] }
        guard let data = await get("/api/public/refdata/freeplaces-stations?label=" + q) else { return [] }
        return (try? JSONDecoder().decode(R.self, from: data))?.stations ?? []
    }

    /// Trains of one day with their number of free MAX JEUNE seats; nil if the session is not available.
    func proposals(from: String, to: String, day: Date) async -> [Proposal]? {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Paris")!
        let start = cal.startOfDay(for: day)
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = iso.string(from: start)
        struct R: Decodable { let proposals: [Proposal] }
        guard let data = await get("/api/public/refdata/search-freeplaces-proposals?destination=\(to)&origin=\(from)&departureDateTime=\(stamp)") else { return nil }
        return (try? JSONDecoder().decode(R.self, from: data))?.proposals.sorted { $0.dep < $1.dep }
    }
}

struct MaxAlert: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    let from: MaxPlanner.StationRef
    let to: MaxPlanner.StationRef
    let day: String          // yyyy-MM-dd
    var train: String?       // nil: any train of the day
    var lastCount: Int = 0
}

@MainActor enum MaxAlerts {
    private static let key = "nextstop.maxAlerts"
    static func all() -> [MaxAlert] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([MaxAlert].self, from: data)) ?? []
    }
    static func save(_ list: [MaxAlert]) {
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
    }
    private static var lastCheck = Date.distantPast
    /// Notifies when a watched train goes from 0 to at least one free MAX JEUNE seat.
    static func check(force: Bool = false) async {
        guard force || Date().timeIntervalSince(lastCheck) > 600 else { return }
        lastCheck = Date()
        let today = railServiceDate(Date())
        var list = all().filter { $0.day >= today }
        for i in list.indices {
            let a = list[i]
            guard let day = ISO8601DateFormatter().date(from: a.day + "T12:00:00Z"),
                  let proposals = await MaxPlanner.shared.proposals(from: a.from.codeStation, to: a.to.codeStation, day: day) else { continue }
            let matching = proposals.filter { a.train == nil || $0.num == a.train }
            let count = matching.map(\.count).reduce(0, +)
            if count > 0 && a.lastCount == 0, let best = matching.first(where: { $0.count > 0 }) {
                let c = UNMutableNotificationContent()
                c.title = "🎟️ Place MAX JEUNE disponible"
                c.body = "Train \(best.num) \(best.departure.map(railHHmm) ?? "") \(a.from.station) → \(a.to.station) : \(best.count) place\(best.count > 1 ? "s" : "") à 0 €. Réserve vite sur MAX JEUNE."
                c.sound = .default
                c.interruptionLevel = .timeSensitive
                try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.max." + a.id + "." + String(Int(Date().timeIntervalSince1970)), content: c, trigger: nil))
            }
            list[i].lastCount = count
        }
        save(list)
    }
}

struct MaxPlannerView: View {
    @State private var fromText = ""
    @State private var toText = ""
    @State private var from: MaxPlanner.StationRef?
    @State private var to: MaxPlanner.StationRef?
    @State private var suggestions: [MaxPlanner.StationRef] = []
    @State private var editing = 0
    @State private var day = Date()
    @State private var proposals: [MaxPlanner.Proposal] = []
    @State private var loading = false
    @State private var error: String?
    @State private var alerts = MaxAlerts.all()

    var body: some View {
        List {
            Section("Trajet") {
                TextField("Gare de départ", text: $fromText).onChange(of: fromText) { _, v in editing = 0; Task { await suggest(v) } }
                TextField("Gare d’arrivée", text: $toText).onChange(of: toText) { _, v in editing = 1; Task { await suggest(v) } }
                ForEach(suggestions) { s in
                    Button(s.station) {
                        if editing == 0 { from = s; fromText = s.station } else { to = s; toText = s.station }
                        suggestions = []
                    }
                }
                DatePicker("Date", selection: $day, in: Date()...Date().addingTimeInterval(30 * 86400), displayedComponents: .date)
                Button { Task { await search() } } label: {
                    HStack { Spacer(); if loading { ProgressView() } else { Text("Voir les places MAX").bold() }; Spacer() }
                }.disabled(from == nil || to == nil || loading)
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            }
            if !proposals.isEmpty {
                Section("Places à 0 €") {
                    ForEach(proposals) { p in
                        HStack {
                            VStack(alignment: .leading) {
                                Text("\(p.departure.map(railHHmm) ?? p.dep) → \(p.arrival.map(railHHmm) ?? p.arr)").font(.headline).monospacedDigit()
                                Text("\(p.type ?? "Train") \(p.num)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(p.count > 0 ? "\(p.count) place\(p.count > 1 ? "s" : "")" : "Complet").font(.subheadline.bold())
                                .foregroundStyle(p.count > 0 ? .green : .red)
                            Button { addAlert(train: p.num) } label: { Image(systemName: "bell.badge") }.buttonStyle(.borderless)
                        }
                    }
                    Button { addAlert(train: nil) } label: { Label("M’alerter dès qu’une place se libère ce jour-là", systemImage: "bell") }
                    Link("Réserver sur MAX JEUNE", destination: URL(string: "https://www.maxjeune-tgvinoui.sncf/sncf-connect/mes-voyages")!)
                }
            }
            Section("Mes alertes") {
                if alerts.isEmpty { Text("Touche la cloche d’un train complet pour être prévenu quand une place se libère.").font(.caption).foregroundStyle(.secondary) }
                ForEach(alerts) { a in
                    VStack(alignment: .leading) {
                        Text("\(a.from.station) → \(a.to.station)").font(.subheadline.weight(.semibold))
                        Text("\(a.day) · " + (a.train.map { "train \($0)" } ?? "tous les trains") + " · " + (a.lastCount > 0 ? "\(a.lastCount) place(s)" : "complet"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onDelete { alerts.remove(atOffsets: $0); MaxAlerts.save(alerts) }
            }
        }
        .navigationTitle("Places MAX JEUNE")
    }

    private func suggest(_ text: String) async {
        guard text.count >= 3, text != from?.station, text != to?.station else { suggestions = []; return }
        try? await Task.sleep(for: .milliseconds(350))
        suggestions = Array(await MaxPlanner.shared.stations(text).prefix(5))
    }
    private func search() async {
        guard let from, let to else { return }
        loading = true; error = nil
        defer { loading = false }
        if let r = await MaxPlanner.shared.proposals(from: from.codeStation, to: to.codeStation, day: day) { proposals = r }
        else { error = "MAX PLANNER indisponible : reconnecte-toi à MAX JEUNE dans Billets › Gérer." }
    }
    private func addAlert(train: String?) {
        guard let from, let to else { return }
        let count = proposals.filter { train == nil || $0.num == train }.map(\.count).reduce(0, +)
        alerts.append(MaxAlert(from: from, to: to, day: railServiceDate(day), train: train, lastCount: count))
        MaxAlerts.save(alerts)
    }
}
