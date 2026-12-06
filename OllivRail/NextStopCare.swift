import SwiftUI
import ActivityKit
import CoreLocation
import UserNotifications
import WatchConnectivity

private let careGold = Color(red: 0.90, green: 0.76, blue: 0.48)

private func careHHmm(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
    f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
    return f.string(from: date)
}

// MARK: - Correspondance en danger

@MainActor enum Connections {
    /// Two legs that meet at the same station within 3 h (first arrives, second leaves).
    static func pairs(_ tickets: [Ticket]) -> [(Ticket, Ticket)] {
        let sorted = tickets.filter { !$0.trainNumber.isEmpty }.sorted { $0.departure < $1.departure }
        guard sorted.count > 1 else { return [] }
        return zip(sorted, sorted.dropFirst()).compactMap { first, second -> (Ticket, Ticket)? in
            let gap = second.departure - first.arrival
            guard gap > 0, gap < 3 * 3600, first.trainNumber != second.trainNumber else { return nil }
            let a = first.destination.searchKey, b = second.origin.searchKey
            return a.contains(b) || b.contains(a) ? (first, second) : nil
        }
    }
    static func pair(for ticket: Ticket, in tickets: [Ticket]) -> (Ticket, Ticket)? {
        pairs(tickets).first { $0.0.id == ticket.id || $0.1.id == ticket.id }
    }

    private static let bigStations = ["paris", "lyon part", "lyon perrache", "marseille", "lille", "bordeaux", "montpellier",
                                      "toulouse", "nantes", "strasbourg", "rennes", "nice", "marne la vallee", "aeroport"]
    nonisolated static let stepFreeKey = "nextstop.stepFree"
    /// Estimated walk between the two platforms: same platform 2 min, otherwise 5 min, 8 min in a large station.
    /// Step-free (lifts, ramps): 60 % longer plus 3 min.
    static func walkMinutes(station: String, arrivalPlatform: String?, departurePlatform: String?) -> Int {
        let base: Int
        if let a = arrivalPlatform, let d = departurePlatform, a.lowercased() == d.lowercased() { base = 2 }
        else { let key = station.searchKey; base = bigStations.contains { key.contains($0.searchKey) } ? 8 : 5 }
        guard UserDefaults.standard.bool(forKey: stepFreeKey), base > 2 else { return base }
        return Int((Double(base) * 1.6).rounded()) + 3
    }

    struct Status {
        var station: String
        var arrival: Date
        var departure: Date
        var arrivalDelay: Int
        var departureDelay: Int
        var arrivalPlatform: String?
        var departurePlatform: String?
        var walk: Int
        var secondCancelled: Bool
        /// Minutes left once the walk is counted.
        var margin: Int { Int(departure.timeIntervalSince(arrival) / 60) - walk }
        /// 0 comfortable, 1 tight, 2 missed.
        var level: Int {
            if secondCancelled || departure < arrival { return 2 }
            return margin < 3 ? 1 : 0
        }
    }

    static func status(_ first: Ticket, _ second: Ticket) async -> Status {
        let leg1 = await TrainLiveActivityManager.liveState(for: first)
        let leg2 = await TrainLiveActivityManager.liveState(for: second)
        let arrival = leg1.arrival.addingTimeInterval(Double(leg1.delayMinutes) * 60)
        return Status(station: second.origin, arrival: arrival, departure: leg2.realDeparture,
                      arrivalDelay: leg1.delayMinutes, departureDelay: leg2.departureDelayMinutes,
                      arrivalPlatform: leg1.arrivalPlatform, departurePlatform: leg2.platform,
                      walk: walkMinutes(station: second.origin, arrivalPlatform: leg1.arrivalPlatform, departurePlatform: leg2.platform),
                      secondCancelled: leg2.cancelled)
    }

    /// Next trains from the connection station to the second leg's destination, catchable after the walk.
    static func alternatives(for second: Ticket, after: Date) async -> [LiveItineraryResponse.Itinerary] {
        guard let schedule = try? await RailAPI.train(second.trainNumber, date: railServiceDate(second.departureDate)) else { return [] }
        let o = second.origin.searchKey, d = second.destination.searchKey
        guard let a = schedule.stops.first(where: { $0.name.searchKey.contains(o) || o.contains($0.name.searchKey) }),
              let b = schedule.stops.last(where: { $0.name.searchKey.contains(d) || d.contains($0.name.searchKey) }),
              !a.code.isEmpty, !b.code.isEmpty else { return [] }
        let from = Station(id: a.code, name: a.name, latitude: a.lat ?? 0, longitude: a.lon ?? 0)
        let to = Station(id: b.code, name: b.name, latitude: b.lat ?? 0, longitude: b.lon ?? 0)
        guard let r = try? await LiveRailService.itineraries(origin: from, destination: to, date: after) else { return [] }
        return r.itineraries
            .filter { ($0.legs.first?.departureDate ?? .distantPast) >= after && !$0.legs.contains { $0.trainNo == second.trainNumber } }
            .sorted { ($0.legs.first?.depMs ?? 0) < ($1.legs.first?.depMs ?? 0) }
            .prefix(3).map { $0 }
    }
}

/// Live connection card on both tickets of a connection: arrival, departure, platforms,
/// walk and margin; when it gets tight, the next trains to take instead.
struct ConnectionCard: View {
    let ticket: Ticket
    @State private var pair: (Ticket, Ticket)?
    @State private var status: Connections.Status?
    @State private var options: [LiveItineraryResponse.Itinerary] = []

    var body: some View {
        Group {
            if let pair, let s = status {
                let color: Color = s.level == 2 ? .red : (s.level == 1 ? .orange : .green)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("Correspondance à \(s.station)", systemImage: "arrow.triangle.branch").font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(s.level == 2 ? "Manquée" : (s.level == 1 ? "Trop juste" : "OK"))
                            .font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
                            .background(color.opacity(0.2), in: Capsule()).foregroundStyle(color)
                    }
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Arrivée \(pair.0.trainNumber)").font(.caption2).foregroundStyle(.secondary)
                            Text(careHHmm(s.arrival)).font(.title3.bold()).monospacedDigit()
                            Text([s.arrivalDelay > 0 ? "+\(s.arrivalDelay) min" : nil, s.arrivalPlatform.map { "voie \($0)" }].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(s.arrivalDelay > 0 ? .orange : .secondary)
                        }
                        Spacer()
                        VStack(spacing: 2) {
                            Image(systemName: "figure.walk").foregroundStyle(careGold)
                            Text("\(s.walk) min").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("Départ \(pair.1.trainNumber)").font(.caption2).foregroundStyle(.secondary)
                            Text(careHHmm(s.departure)).font(.title3.bold()).monospacedDigit()
                            Text([s.departureDelay > 0 ? "+\(s.departureDelay) min" : nil, s.departurePlatform.map { "voie \($0)" }].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(s.departureDelay > 0 ? .orange : .secondary)
                        }
                    }
                    Text(s.secondCancelled ? "Le train \(pair.1.trainNumber) est supprimé."
                         : s.level == 2 ? "Tu arriveras après son départ."
                         : "Marge après la marche : \(max(0, s.margin)) min.")
                        .font(.caption.weight(.semibold)).foregroundStyle(color)
                    if s.level >= 1 {
                        Text("Plan B").font(.caption.bold()).foregroundStyle(careGold).padding(.top, 2)
                        if options.isEmpty {
                            Text("Recherche des trains suivants…").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(options) { it in
                            HStack {
                                Text("\(it.departureTime) → \(it.arrivalTime)").font(.subheadline.weight(.semibold)).monospacedDigit()
                                Text(it.legs.map(\.trainNo).joined(separator: " + ")).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if it.isFullyEligible == true {
                                    Text("MAX JEUNE").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(careGold.opacity(0.2), in: Capsule()).foregroundStyle(careGold)
                                }
                            }
                        }
                        Text("Un retard du premier train te couvre en principe sur le train suivant : demande à un agent en gare.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Text("Temps de marche estimé selon la gare et les voies.").font(.caption2).foregroundStyle(.secondary)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .task {
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    private func reload() async {
        guard let found = Connections.pair(for: ticket, in: TrainLiveActivityManager.lastTickets) else { pair = nil; return }
        let now = Date().timeIntervalSince1970
        guard now > found.0.departure - 6 * 3600, now < found.1.departure + 600 else { pair = nil; return }
        pair = found
        let s = await Connections.status(found.0, found.1)
        status = s
        if s.level >= 1, options.isEmpty {
            options = await Connections.alternatives(for: found.1, after: s.arrival.addingTimeInterval(Double(s.walk) * 60))
        }
    }
}

// MARK: - Écran de diagnostic

struct DiagnosticView: View {
    @EnvironmentObject var store: RailStore
    struct Row: Identifiable { let id = UUID(); let title: String; let detail: String; let state: Int; let icon: String }
    @State private var rows: [Row] = []
    @State private var loading = false
    @State private var testSent: Bool?

    var body: some View {
        List {
            Section {
                ForEach(rows) { r in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: r.icon).frame(width: 22).foregroundStyle(careGold)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title).font(.subheadline.weight(.semibold))
                            Text(r.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: r.state == 0 ? "checkmark.circle.fill" : (r.state == 1 ? "exclamationmark.triangle.fill" : "xmark.octagon.fill"))
                            .foregroundStyle(r.state == 0 ? .green : (r.state == 1 ? .orange : .red))
                    }
                }
                if loading { ProgressView() }
            } footer: { Text("Vert : fonctionne. Orange : à surveiller. Rouge : bloqué.") }
            Section {
                Button("Actualiser") { Task { await load() } }
                Button("Forcer la mise à jour des trains") { TrainLiveActivityManager.refresh(with: store.tickets); Task { try? await Task.sleep(nanoseconds: 3_000_000_000); await load() } }
                Button(testSent == nil ? "Envoyer une notification de test (serveur)" : (testSent == true ? "Notification envoyée" : "Échec de l’envoi")) {
                    Task { testSent = await OllivRailServer.test() }
                }
            }
        }
        .navigationTitle("Diagnostic")
        .task { await load() }
        .refreshable { await load() }
    }

    private func ago(_ date: Date?) -> String {
        guard let date else { return "jamais" }
        let m = Int(Date().timeIntervalSince(date) / 60)
        if m < 1 { return "à l’instant" }
        if m < 60 { return "il y a \(m) min" }
        if m < 48 * 60 { return "il y a \(m / 60) h" }
        return "le " + date.formatted(.dateTime.day().month().locale(Locale(identifier: "fr_FR")))
    }

    private func load() async {
        loading = true; defer { loading = false }
        var out: [Row] = []
        let online = Connectivity.shared.online
        out.append(Row(title: "Réseau", detail: online ? "Connecté" : "Hors ligne", state: online ? 0 : 1, icon: "antenna.radiowaves.left.and.right"))

        let server = OllivRailServer.isConfigured
        let accounts = server ? await OllivRailServer.accountsStatus() : [:]
        let pushOK = OllivRailServer.deviceToken != nil
        out.append(Row(title: "Serveur NextStop",
                       detail: !server ? "Non configuré" : (!pushOK ? "Notifications push non enregistrées" : (accounts.isEmpty ? "Pas de réponse ou aucun compte transmis" : "Joignable")),
                       state: !server ? 2 : (!pushOK || accounts.isEmpty ? 1 : 0), icon: "server.rack"))

        for provider in TicketAccountProvider.allCases {
            let local = store.syncStore.snapshots[provider.rawValue]?.fetchedAt
            let remote = accounts[provider.rawValue]
            let stale = local.map { Date().timeIntervalSince($0) > 24 * 3600 } ?? true
            let bad = remote.map { $0.contains("expirée") || $0.hasPrefix("Réponse") } ?? false
            out.append(Row(title: provider.title,
                           detail: "Billets lus sur l’iPhone \(ago(local))" + (remote.map { " · serveur : " + $0 } ?? ""),
                           state: bad ? 2 : (stale ? 1 : 0), icon: provider == .maxJeune ? "person.crop.circle.badge.checkmark" : "ticket"))
        }

        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let notifOK = settings.authorizationStatus == .authorized
        out.append(Row(title: "Notifications",
                       detail: notifOK ? (settings.timeSensitiveSetting == .enabled ? "Autorisées, urgentes comprises" : "Autorisées, mais pas les urgentes") : "Refusées dans Réglages",
                       state: notifOK ? (settings.timeSensitiveSetting == .enabled ? 0 : 1) : 2, icon: "bell.badge"))

        let live = ActivityAuthorizationInfo().areActivitiesEnabled
        out.append(Row(title: "Activités en direct", detail: live ? "Autorisées (Dynamic Island)" : "Désactivées dans Réglages",
                       state: live ? 0 : 2, icon: "platter.filled.top.iphone"))

        let bg = UIApplication.shared.backgroundRefreshStatus == .available
        out.append(Row(title: "Actualisation en arrière-plan", detail: bg ? "Active" : "Désactivée ou mode économie d’énergie",
                       state: bg ? 0 : 1, icon: "arrow.clockwise"))

        let loc = CLLocationManager().authorizationStatus
        out.append(Row(title: "Position",
                       detail: loc == .authorizedAlways ? "Toujours" : (loc == .authorizedWhenInUse ? "Pendant l’utilisation" : "Non autorisée"),
                       state: loc == .authorizedAlways ? 0 : (loc == .authorizedWhenInUse ? 1 : 2), icon: "location"))

        let last = TrainLiveActivityManager.lastRunAt
        out.append(Row(title: "Suivi des trains", detail: "Dernière mise à jour \(ago(last))",
                       state: last.map { Date().timeIntervalSince($0) < 30 * 60 } == true ? 0 : 1, icon: "tram"))

        if WCSession.isSupported() {
            let s = WCSession.default
            let paired = s.activationState == .activated && s.isPaired
            let installed = paired && s.isWatchAppInstalled
            let armed = UserDefaults.standard.double(forKey: WatchSync.armedKey)
            var detail = !paired ? "Aucune montre jumelée" : (installed ? "App installée" : "App NextStop non installée sur la montre")
            if armed > 0, Date(timeIntervalSinceReferenceDate: armed) > Date() {
                detail += " · réveil armé pour \(careHHmm(Date(timeIntervalSinceReferenceDate: armed)))"
            }
            out.append(Row(title: "Apple Watch", detail: detail, state: installed ? 0 : 1, icon: "applewatch"))
        }

        let now = Date().timeIntervalSince1970
        if let next = store.tickets.filter({ $0.arrival > now && !$0.trainNumber.isEmpty }).min(by: { $0.departure < $1.departure }) {
            let pack = OfflinePack.load(next.id)
            let soon = next.departure - now < 24 * 3600
            out.append(Row(title: "Pack hors ligne",
                           detail: pack.map { "Prêt pour \(next.trainNumber) (préparé \(ago($0.preparedAt)))" }
                               ?? (soon ? "Pas encore prêt pour \(next.trainNumber)" : "Préparé la veille du prochain train"),
                           state: pack != nil || !soon ? 0 : 1, icon: "arrow.down.circle"))
        }

        let portal = OnboardPortal.shared
        out.append(Row(title: "Wi-Fi à bord",
                       detail: portal.provider.map { "\($0.rawValue) · synchro \(ago(portal.updatedAt))" } ?? "Non connecté au Wi-Fi d’un train",
                       state: 0, icon: "wifi"))

        let alerts = MaxAlerts.all().count
        out.append(Row(title: "Alertes places MAX JEUNE", detail: alerts == 0 ? "Aucune alerte" : "\(alerts) alerte\(alerts > 1 ? "s" : "") active\(alerts > 1 ? "s" : "")",
                       state: 0, icon: "bell"))

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        out.append(Row(title: "Version", detail: "Build \(version)", state: 0, icon: "info.circle"))
        rows = out
    }
}

// MARK: - Dossier G30 pré-rempli

struct G30DossierView: View {
    let ticket: Ticket
    let delay: Int
    @Environment(\.dismiss) private var dismiss
    @State private var reason: String?
    @State private var copied = false
    @State private var claim: G30Claim?
    private static let formURL = URL(string: "https://www.sncf-voyageurs.com/fr/contactez-nous/en-cas-de-retard/tgv-inoui-intercites/")!

    private var isG30Train: Bool { ticket.trainLabel.range(of: "inoui|intercit", options: [.regularExpression, .caseInsensitive]) != nil }
    private var isMaxJeune: Bool { (ticket.fareName + " " + ticket.source).range(of: "max", options: .caseInsensitive) != nil }
    private var price: Double? {
        let digits = ticket.priceLabel.replacingOccurrences(of: ",", with: ".")
            .filter { $0.isNumber || $0 == "." }
        return Double(digits)
    }
    private var percent: Int { delay >= 180 ? 75 : (delay >= 120 ? 50 : 25) }
    private var deadline: Date { ticket.departureDate.addingTimeInterval(90 * 86_400) }
    private func day(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.timeZone = TimeZone(identifier: "Europe/Paris")
        f.dateFormat = "d MMMM yyyy"; return f.string(from: d)
    }

    private var estimate: String {
        guard isG30Train else {
            return "La G30 ne couvre que TGV INOUI et Intercités. OUIGO : 25 % dès 1 h de retard ; TER : règles de la région."
        }
        if isMaxJeune, (price ?? 0) == 0 {
            return "Billet MAX JEUNE : un bon d’achat de 5 € est prévu dès 30 min de retard sur TGV INOUI."
        }
        guard let price, price > 0 else {
            return "Billet à 0 € : la G30 rembourse un pourcentage du prix payé, donc rien au barème."
        }
        let amount = (price * Double(percent) / 100 * 100).rounded() / 100
        return "Barème G30 : \(percent) % du billet, soit environ \(String(format: "%.2f", amount).replacingOccurrences(of: ".", with: ",")) € (bon d’achat ou virement)."
    }

    private var dossier: String {
        let plannedArrival = ticket.arrivalDate
        let realArrival = plannedArrival.addingTimeInterval(Double(delay) * 60)
        var lines = [
            "Demande de compensation – Garantie G30",
            "",
            "Voyageur : \(ticket.passenger)",
            "Train : \(ticket.trainLabel.isEmpty ? ticket.trainNumber : ticket.trainLabel) n° \(ticket.trainNumber)",
            "Date : \(day(ticket.departureDate))",
            "Trajet : \(ticket.origin) → \(ticket.destination)",
            "Départ prévu : \(careHHmm(ticket.departureDate))",
            "Arrivée prévue : \(careHHmm(plannedArrival))",
            "Arrivée réelle : \(careHHmm(realArrival))",
            "Retard à l’arrivée : \(delay) min",
        ]
        if let reason, !reason.isEmpty { lines.append("Motif annoncé : \(reason)") }
        if !ticket.coach.isEmpty || !ticket.seat.isEmpty {
            lines.append("Placement : voiture \(ticket.coach), place \(ticket.seat)")
        }
        if !ticket.comfortClass.isEmpty { lines.append("Classe : \(ticket.comfortClass)") }
        if !ticket.fareName.isEmpty { lines.append("Tarif : \(ticket.fareName)") }
        if !ticket.priceLabel.isEmpty { lines.append("Prix payé : \(ticket.priceLabel)") }
        lines.append("")
        lines.append("Pièce jointe : billet (PDF ou capture du code).")
        return lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(dossier).font(.callout.monospaced()).textSelection(.enabled)
                } header: { Text("Dossier prêt à envoyer") }
                Section {
                    Label(estimate, systemImage: "eurosign.circle").font(.subheadline)
                    Label("À demander avant le \(day(deadline)) (90 jours).", systemImage: "calendar.badge.clock").font(.subheadline)
                } header: { Text("Ce que tu peux obtenir") } footer: {
                    Text("Barème SNCF Voyageurs pour TGV INOUI national et Intercités : 25 % de 30 min à 2 h, 50 % de 2 à 3 h, 75 % au-delà. Le montant final est fixé par SNCF.")
                }
                Section {
                    Button { UIPasteboard.general.string = dossier; copied = true } label: {
                        Label(copied ? "Dossier copié" : "Copier le dossier", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    ShareLink(item: dossier) { Label("Partager le dossier", systemImage: "square.and.arrow.up") }
                    Link(destination: Self.formURL) { Label("Ouvrir le formulaire G30", systemImage: "arrow.up.right.square") }
                    Link(destination: URL(string: "https://www.sncf-connect.com/app/trips")!) { Label("Ou passer par SNCF Connect (Mes voyages)", systemImage: "arrow.up.right") }
                }
                if let claim { G30TrackingSection(claim: claim) }
            }
            .navigationTitle("Dossier G30")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fermer") { dismiss() } } }
            .task {
                if let live = try? await LiveRailService.trainDisruptions(number: ticket.trainNumber, date: ticket.departureDate) {
                    reason = live.summary.primaryMessage
                }
                claim = G30Claims.upsert(ticket: ticket, delay: delay, dossier: dossier)
            }
        }
    }
}

// MARK: - Suivi des demandes G30

struct G30Claim: Codable, Identifiable {
    enum Status: String, Codable, CaseIterable, Identifiable {
        case toSend = "À envoyer", sent = "Envoyée", accepted = "Acceptée", paid = "Payée", refused = "Refusée"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .toSend: return "tray"
            case .sent: return "paperplane"
            case .accepted: return "checkmark.seal"
            case .paid: return "eurosign.circle.fill"
            case .refused: return "xmark.octagon"
            }
        }
    }
    var id: String            // ticket id
    var train: String
    var route: String
    var travelDate: Date
    var delay: Int
    var status: Status = .toSend
    var sentAt: Date?
    var amount: Double?       // received, in euros
    var reference: String = ""
    var dossier: String = ""
}

@MainActor enum G30Claims {
    private static let key = "nextstop.g30Claims"
    static func all() -> [G30Claim] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return ((try? JSONDecoder().decode([G30Claim].self, from: data)) ?? []).sorted { $0.travelDate > $1.travelDate }
    }
    static func get(_ id: String) -> G30Claim? { all().first { $0.id == id } }
    static func save(_ claim: G30Claim) {
        var list = all().filter { $0.id != claim.id }
        list.append(claim)
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
        // « Envoyée » or later: no more reminders.
        TripSummary.setG30Done(claim.id, claim.status != .toSend)
    }
    static func upsert(ticket: Ticket, delay: Int, dossier: String) -> G30Claim {
        var c = get(ticket.id) ?? G30Claim(id: ticket.id, train: ticket.trainNumber, route: "\(ticket.origin) → \(ticket.destination)",
                                           travelDate: ticket.departureDate, delay: delay)
        c.delay = delay; c.dossier = dossier
        if TripSummary.isG30Done(ticket.id), c.status == .toSend { c.status = .sent }
        save(c)
        return c
    }
    static var totalReceived: Double { all().compactMap(\.amount).reduce(0, +) }
}

/// Tracking block inside the G30 dossier: status, date sent, reference, amount received.
struct G30TrackingSection: View {
    @State var claim: G30Claim
    var body: some View {
        Section {
            Picker("Statut", selection: $claim.status) {
                ForEach(G30Claim.Status.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
            }
            if claim.status != .toSend {
                DatePicker("Envoyée le", selection: Binding(get: { claim.sentAt ?? Date() }, set: { claim.sentAt = $0 }), displayedComponents: .date)
                TextField("Référence du dossier SNCF", text: $claim.reference)
            }
            if claim.status == .paid || claim.status == .accepted {
                TextField("Montant reçu (€)", value: $claim.amount, format: .number.precision(.fractionLength(2)))
                    .keyboardType(.decimalPad)
            }
        } header: { Text("Suivi de la demande") }
        .onChange(of: claim.status) { _, s in
            if s != .toSend, claim.sentAt == nil { claim.sentAt = Date() }
            G30Claims.save(claim)
        }
        .onChange(of: claim.reference) { _, _ in G30Claims.save(claim) }
        .onChange(of: claim.amount) { _, _ in G30Claims.save(claim) }
        .onChange(of: claim.sentAt) { _, _ in G30Claims.save(claim) }
    }
}

/// All claims, with their dossier one tap away.
struct G30ClaimsView: View {
    @State private var claims: [G30Claim] = []
    @State private var open: G30Claim?
    var body: some View {
        List {
            if claims.isEmpty {
                Text("Aucune demande pour l’instant. Un dossier est proposé sur le billet dès 30 min de retard à l’arrivée.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Section {
                    LabeledContent("Demandes", value: "\(claims.count)")
                    LabeledContent("En attente", value: "\(claims.filter { $0.status == .toSend || $0.status == .sent }.count)")
                    LabeledContent("Reçu au total", value: G30Claims.totalReceived.formatted(.currency(code: "EUR").locale(Locale(identifier: "fr_FR"))))
                }
                Section("Demandes") {
                    ForEach(claims) { c in
                        Button { open = c } label: {
                            HStack {
                                Image(systemName: c.status.icon).foregroundStyle(careGold).frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Train \(c.train) · \(c.travelDate.formatted(date: .abbreviated, time: .omitted))").font(.subheadline.weight(.semibold))
                                    Text("\(c.route) · +\(c.delay) min").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(c.amount.map { $0.formatted(.currency(code: "EUR").locale(Locale(identifier: "fr_FR"))) } ?? c.status.rawValue)
                                    .font(.caption.bold())
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        .navigationTitle("Mes demandes G30")
        .onAppear { claims = G30Claims.all() }
        .sheet(item: $open, onDismiss: { claims = G30Claims.all() }) { c in
            NavigationStack {
                List {
                    Section("Dossier") { Text(c.dossier.isEmpty ? "Dossier non enregistré." : c.dossier).font(.callout.monospaced()).textSelection(.enabled) }
                    G30TrackingSection(claim: c)
                    if !c.dossier.isEmpty { ShareLink(item: c.dossier) { Label("Partager le dossier", systemImage: "square.and.arrow.up") } }
                }
                .navigationTitle("Train \(c.train)").navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}

// MARK: - Trajets favoris surveillés (même sans billet)

@MainActor enum FavoriteWatch {
    private static let key = "nextstop.favoriteWatch.sent"
    private static var lastCheck = Date.distantPast
    static var enabled: Bool { UserDefaults.standard.object(forKey: "nextstop.favoriteWatch") as? Bool ?? true }

    /// Every 30 min between 6 h and 22 h: trains of the next 3 h on each favourite route
    /// that are cancelled or 15 min late or more, plus strikes and works announced for the day.
    static func check(_ tickets: [Ticket], now: Date) async {
        guard enabled, now.timeIntervalSince(lastCheck) > 1800 else { return }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Paris")!
        let hour = cal.component(.hour, from: now)
        guard hour >= 6, hour < 22 else { return }
        lastCheck = now
        let routes = FavoriteRoutes.all()
        guard !routes.isEmpty else { return }
        var sent = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        let owned = Set(tickets.map(\.trainNumber))
        let day = railServiceDate(now)
        for route in routes {
            // Announced strikes / works on the route's stations (once a day).
            for item in await SNCFTrafficInfo.announced(for: [route.from.name, route.to.name], on: now).prefix(1) {
                let id = "fav|" + route.id + "|" + item.id
                guard sent.insert(id).inserted else { continue }
                await notify(title: (item.isWorks ? "🚧 " : "⚠️ ") + "\(route.from.name) → \(route.to.name)",
                             body: item.title + (item.text.isEmpty ? "" : " — " + String(item.text.prefix(140))), id: id)
            }
            guard let r = try? await LiveRailService.itineraries(origin: route.from, destination: route.to, date: now) else { continue }
            let trains = Set(r.itineraries.filter { it in
                guard let dep = it.legs.first?.departureDate else { return false }
                return dep > now && dep < now.addingTimeInterval(3 * 3600)
            }.flatMap { $0.legs.map(\.trainNo) }).subtracting(owned)
            guard !trains.isEmpty,
                  let board = try? await LiveRailService.stationDisruptions(stationCode: route.from.id, date: now) else { continue }
            for d in board.disruptions where trains.contains(d.trainNo) {
                let delay = Int((d.stationImpact?.departureDelayMin ?? d.impactedStops?.compactMap(\.departureDelayMin).max() ?? 0).rounded())
                guard d.isCancelled || delay >= 15 else { continue }
                let id = "fav|" + day + "|" + d.trainNo + (d.isCancelled ? "|x" : "|\(delay / 15)")
                guard sent.insert(id).inserted else { continue }
                await notify(title: "Trajet favori · \(route.from.name) → \(route.to.name)",
                             body: "Train \(d.trainNo) " + (d.isCancelled ? "supprimé" : "en retard de \(delay) min") + (d.motif.map { " (\($0))" } ?? "") + ".",
                             id: id)
            }
        }
        UserDefaults.standard.set(Array(sent.suffix(400)), forKey: key)
    }

    private static func notify(title: String, body: String, id: String) async {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop." + id, content: c, trigger: nil))
    }
}
