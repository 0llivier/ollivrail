import SwiftUI
import EventKit
import EventKitUI
import MapKit
import AppIntents
import CoreSpotlight
import AVFoundation
import UniformTypeIdentifiers

private let xGold = Color(red: 0.90, green: 0.76, blue: 0.48)
private func xHHmm(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
    f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
    return f.string(from: date)
}
private func xPrice(_ label: String) -> Double? {
    let digits = label.replacingOccurrences(of: ",", with: ".").filter { $0.isNumber || $0 == "." }
    return Double(digits)
}

// MARK: - Ajouter au Calendrier en un geste

/// One event for the whole journey (all legs of a connection), with an alert
/// when to leave for the station (travel time + 15 min) and one 24 h before.
struct CalendarAddButton: View {
    let ticket: Ticket
    @EnvironmentObject var store: RailStore
    @State private var box: EventBox?
    @State private var preparing = false
    private static let eventStore = EKEventStore()

    var body: some View {
        Button { Task { await prepare() } } label: {
            HStack {
                Label("Ajouter au Calendrier", systemImage: "calendar.badge.plus")
                Spacer()
                if preparing { ProgressView() }
            }
            .padding(14).background(RailTheme.card, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .disabled(preparing)
        .sheet(item: $box) { box in
            EventEditor(event: box.event, store: Self.eventStore).ignoresSafeArea()
        }
    }

    private struct EventBox: Identifiable { let id = UUID(); let event: EKEvent }

    private func prepare() async {
        preparing = true; defer { preparing = false }
        // Legs of the same journey: this ticket plus a connection right after or before it.
        var legs = [ticket]
        if let pair = Connections.pair(for: ticket, in: store.tickets) { legs = [pair.0, pair.1] }
        let first = legs[0], last = legs[legs.count - 1]
        let e = EKEvent(eventStore: Self.eventStore)
        e.title = "🚆 \(first.origin) → \(last.destination)"
        e.startDate = first.departureDate
        e.endDate = last.arrivalDate
        e.location = "Gare " + first.origin
        var lines: [String] = []
        for t in legs {
            var line = "\(xHHmm(t.departureDate)) \(t.origin) → \(xHHmm(t.arrivalDate)) \(t.destination) · \(t.trainLabel.isEmpty ? "Train" : t.trainLabel) \(t.trainNumber)"
            if !t.coach.isEmpty { line += " · voiture \(t.coach)" }
            if !t.seat.isEmpty { line += " place \(t.seat)" }
            lines.append(line)
        }
        if let station = await LeaveReminder.coordinate(of: first.origin) {
            e.structuredLocation = { let l = EKStructuredLocation(title: "Gare " + first.origin); l.geoLocation = CLLocation(latitude: station.latitude, longitude: station.longitude); return l }()
            if let here = CLLocationManager().location, let travel = await LeaveReminder.travelTime(from: here.coordinate, to: station) {
                let minutes = Int((travel / 60).rounded())
                e.addAlarm(EKAlarm(relativeOffset: -(travel + 15 * 60)))
                lines.append("Environ \(minutes) min pour rejoindre la gare depuis ta position actuelle (alerte avec 15 min de marge).")
            }
        }
        e.addAlarm(EKAlarm(relativeOffset: -24 * 3600))
        lines.append("Ajouté par NextStop.")
        e.notes = lines.joined(separator: "\n")
        box = EventBox(event: e)
    }
}

/// System event editor: the user checks and saves (no calendar permission needed).
struct EventEditor: UIViewControllerRepresentable {
    let event: EKEvent
    let store: EKEventStore
    @Environment(\.dismiss) private var dismiss
    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let vc = EKEventEditViewController()
        vc.eventStore = store
        vc.event = event
        vc.editViewDelegate = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: EKEventEditViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator { dismiss() } }
    final class Coordinator: NSObject, EKEventEditViewDelegate {
        let done: () -> Void
        init(_ done: @escaping () -> Void) { self.done = done }
        func eventEditViewController(_ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction) { done() }
    }
}

// MARK: - Bilan annuel : voyages, dépenses, retards, indemnisations

struct YearReportView: View {
    @EnvironmentObject var store: RailStore
    @ObservedObject private var points = ClubPoints.shared
    @State private var year = Calendar.current.component(.year, from: Date())
    @State private var shareImage: URL?
    @State private var csv: URL?

    private var trips: [Ticket] {
        let cal = Calendar(identifier: .gregorian)
        let now = Date().timeIntervalSince1970
        return store.tickets.filter { cal.component(.year, from: $0.departureDate) == year && $0.arrival < now }
    }
    private var years: [Int] {
        let cal = Calendar(identifier: .gregorian)
        return Array(Set(store.tickets.map { cal.component(.year, from: $0.departureDate) } + [year])).sorted(by: >)
    }
    private func carrier(_ t: Ticket) -> String {
        let l = (t.trainLabel + " " + t.fareName).uppercased()
        if l.contains("OUIGO") { return "OUIGO" }
        if l.contains("LYRIA") { return "TGV Lyria" }
        if l.contains("INTERCIT") { return "Intercités" }
        if l.contains("TER") { return "TER" }
        if l.contains("EUROSTAR") { return "Eurostar" }
        return "TGV INOUI"
    }

    struct Stats {
        var count = 0, minutes = 0, km = 0
        var spent = 0.0, freeTrips = 0
        var delays = 0, late30 = 0, delayMinutes = 0
        struct Carrier: Identifiable { var id: String; var trips: Int; var spent: Double }
        var byCarrier: [Carrier] = []
        var g30Received = 0.0, g30Count = 0
    }
    private var stats: Stats {
        var s = Stats()
        let journal = Dictionary(TripJournal.all().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let history = DelayHistory.all()
        var carriers: [String: (Int, Double)] = [:]
        for t in trips {
            s.count += 1
            s.minutes += max(0, Int((t.arrival - t.departure) / 60))
            if let km = journal[t.id]?.km { s.km += km }
            let price = xPrice(t.priceLabel) ?? 0
            s.spent += price
            if price == 0 { s.freeTrips += 1 }
            let c = carrier(t)
            carriers[c, default: (0, 0)].0 += 1; carriers[c, default: (0, 0)].1 += price
            if let h = history.first(where: { $0.train == t.trainNumber && $0.date == railServiceDate(t.departureDate) }), h.arrivalDelay > 0 {
                s.delays += 1; s.delayMinutes += h.arrivalDelay
                if h.arrivalDelay >= 30 { s.late30 += 1 }
            }
        }
        s.byCarrier = carriers.map { Stats.Carrier(id: $0.key, trips: $0.value.0, spent: $0.value.1) }.sorted { $0.trips > $1.trips }
        let claims = G30Claims.all().filter { Calendar(identifier: .gregorian).component(.year, from: $0.travelDate) == year }
        s.g30Count = claims.count
        s.g30Received = claims.compactMap(\.amount).reduce(0, +)
        return s
    }
    private func euros(_ v: Double) -> String { v.formatted(.currency(code: "EUR").locale(Locale(identifier: "fr_FR"))) }

    var body: some View {
        let s = stats
        List {
            Picker("Année", selection: $year) { ForEach(years, id: \.self) { Text(String($0)).tag($0) } }.pickerStyle(.segmented)
            Section("Voyages") {
                LabeledContent("Trajets", value: "\(s.count)")
                LabeledContent("Heures dans le train", value: "\(s.minutes / 60) h \(String(format: "%02d", s.minutes % 60))")
                LabeledContent("Kilomètres (trajets suivis)", value: s.km.formatted())
            }
            Section("Dépenses") {
                LabeledContent("Total payé", value: euros(s.spent))
                LabeledContent("Coût moyen par trajet", value: euros(s.count > 0 ? s.spent / Double(s.count) : 0))
                LabeledContent("Trajets à 0 € (MAX JEUNE, agent…)", value: "\(s.freeTrips)")
                ForEach(s.byCarrier) { c in
                    LabeledContent(c.id, value: "\(c.trips) trajet\(c.trips > 1 ? "s" : "") · \(euros(c.spent))")
                }
            }
            Section("Retards et indemnisations") {
                LabeledContent("Trajets en retard", value: "\(s.delays)")
                LabeledContent("Retards de 30 min ou plus", value: "\(s.late30)")
                LabeledContent("Minutes de retard cumulées", value: "\(s.delayMinutes)")
                LabeledContent("Demandes G30", value: "\(s.g30Count)")
                LabeledContent("Indemnisations reçues", value: euros(s.g30Received))
            }
            if let info = points.info {
                Section("Fidélité Grand Voyageur") {
                    LabeledContent("Points primes", value: "\(info.prime)")
                    if let st = info.status { LabeledContent("Points statut", value: "\(st)") }
                    if let name = info.statusName { LabeledContent("Statut", value: name + (info.until.map { " jusqu’au \($0)" } ?? "")) }
                }
            }
            Section {
                if let shareImage { ShareLink(item: shareImage) { Label("Partager l’image du bilan", systemImage: "photo") } }
                if let csv { ShareLink(item: csv) { Label("Exporter le détail (CSV)", systemImage: "tablecells") } }
            } footer: { Text("Prix lus sur les billets. Les kilomètres viennent des trajets suivis par l’app.") }
        }
        .navigationTitle("Bilan \(String(year))")
        .task(id: year) { render(s) }
    }

    @MainActor private func render(_ s: Stats) {
        let card = VStack(alignment: .leading, spacing: 14) {
            Text("NEXTSTOP").font(.caption.weight(.bold)).tracking(3).foregroundStyle(xGold)
            Text("Mon année \(String(year)) en train").font(.system(size: 30, weight: .semibold, design: .serif))
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                GridRow { big("\(s.count)", "trajets"); big("\(s.minutes / 60) h", "à bord") }
                GridRow { big(s.km.formatted(), "km suivis"); big("\(s.delays)", "retards") }
                GridRow { big(euros(s.spent), "dépensés"); big(euros(s.g30Received), "remboursés") }
            }
        }
        .padding(28).frame(width: 420).background(Color.black).foregroundStyle(.white)
        let renderer = ImageRenderer(content: card); renderer.scale = 3
        if let data = renderer.uiImage?.pngData() {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("NextStop-bilan-\(year).png")
            if (try? data.write(to: url)) != nil { shareImage = url }
        }
        var rows = ["date;train;transporteur;depart;arrivee;prix;retard_min"]
        let history = DelayHistory.all()
        for t in trips.sorted(by: { $0.departure < $1.departure }) {
            let d = history.first { $0.train == t.trainNumber && $0.date == railServiceDate(t.departureDate) }?.arrivalDelay ?? 0
            let clean: (String) -> String = { $0.replacingOccurrences(of: ";", with: ",") }
            rows.append([railServiceDate(t.departureDate), t.trainNumber, carrier(t), clean(t.origin), clean(t.destination),
                         String(format: "%.2f", xPrice(t.priceLabel) ?? 0), String(d)].joined(separator: ";"))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("NextStop-voyages-\(year).csv")
        if (try? rows.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)) != nil { csv = url }
    }
    private func big(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title2.bold()).foregroundStyle(xGold)
            Text(label).font(.caption).foregroundStyle(.white.opacity(0.7))
        }
    }
}

// MARK: - Siri et Spotlight

struct SleepModeIntent: AppIntent {
    static var title: LocalizedStringResource = "Activer le mode sommeil"
    static var description = IntentDescription("Active « Je dors » sur le trajet en cours ou le prochain : réveil progressif avant l’arrivée.")
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let now = Date().timeIntervalSince1970
        let tickets = TrainLiveActivityManager.lastTickets.filter { !$0.trainNumber.isEmpty && $0.arrival > now }
        guard let t = tickets.min(by: { $0.departure < $1.departure }) else {
            return .result(dialog: "Aucun trajet à venir.")
        }
        SleepMode.set(t.id, true)
        TrainLiveActivityManager.refresh(with: [])
        return .result(dialog: IntentDialog(stringLiteral: "Mode sommeil activé pour \(t.origin) → \(t.destination). Je te réveille avant l’arrivée de \(xHHmm(t.arrivalDate))."))
    }
}

/// Trips searchable from Spotlight (« Lyon », « 6617 »…); a tap opens the trip.
@MainActor enum SpotlightIndex {
    private static var signature = ""
    static func update(_ tickets: [Ticket]) {
        let now = Date().timeIntervalSince1970
        let recent = tickets.filter { $0.departure > now - 90 * 86_400 && !$0.trainNumber.isEmpty }
        let sig = recent.map { $0.id + String(Int($0.departure)) }.sorted().joined()
        guard sig != signature else { return }
        signature = sig
        let items = recent.map { t -> CSSearchableItem in
            let a = CSSearchableItemAttributeSet(contentType: .content)
            a.title = "\(t.origin) → \(t.destination)"
            let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.dateFormat = "EEEE d MMMM 'à' HH:mm"
            f.timeZone = TimeZone(identifier: "Europe/Paris")
            a.contentDescription = "Train \(t.trainNumber) · \(f.string(from: t.departureDate))" + (t.coach.isEmpty ? "" : " · voiture \(t.coach)")
            a.keywords = ["train", "billet", t.trainNumber, t.origin, t.destination, "NextStop"]
            return CSSearchableItem(uniqueIdentifier: t.id, domainIdentifier: "nextstop.trips", attributeSet: a)
        }
        let index = CSSearchableIndex.default()
        index.deleteSearchableItems(withDomainIdentifiers: ["nextstop.trips"]) { _ in
            index.indexSearchableItems(items) { _ in }
        }
    }
}

// MARK: - Fiche confort à bord

/// What is known for this seat and train: from the ticket (seat description,
/// bike space), the coach position, and the type of train. General equipment is
/// given as a guide, to be checked on board.
struct ComfortCard: View {
    let ticket: Ticket
    private var stock: String { (RollingStockStore.value(train: ticket.trainNumber, departure: ticket.departureDate) ?? "").lowercased() }
    private var label: String { (ticket.trainLabel + " " + ticket.fareName).uppercased() }
    private var seatHints: [String] {
        let d = ticket.seatDescription
        guard !d.isEmpty else { return [] }
        return d.split(whereSeparator: { ",;/·".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    private struct Equip: Identifiable { var icon: String; var id: String }
    private var general: [Equip] { generalPairs.map { Equip(icon: $0.0, id: $0.1) } }
    private var generalPairs: [(String, String)] {
        if stock.contains("avelia") || stock.contains("tgv m") {
            return [("powerplug", "Prises et USB à chaque place"), ("bicycle", "Emplacements vélo dédiés"), ("figure.roll", "Accès de plain-pied au niveau bas")]
        }
        if stock.contains("oc") && stock.contains("ane") {
            return [("powerplug", "Prises à chaque place"), ("cup.and.saucer", "Bar en salle haute")]
        }
        if label.contains("OUIGO") { return [("powerplug", "Prises selon les rames"), ("wifi.slash", "Pas de bar à bord")] }
        if label.contains("TER") { return [("bicycle", "Espace vélo dans la plupart des rames")] }
        if label.contains("INTERCIT") { return [("powerplug", "Prises selon les voitures")] }
        return [("powerplug", "Prises à la plupart des places (TGV rénovés)"), ("cup.and.saucer", "Bar dans la voiture centrale")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Confort à bord", systemImage: "sofa.fill").font(.subheadline.weight(.semibold)).foregroundStyle(xGold)
            if !seatHints.isEmpty {
                Text("Ta place").font(.caption.bold()).foregroundStyle(.secondary)
                ForEach(seatHints, id: \.self) { h in Label(h.capitalized, systemImage: icon(for: h)).font(.subheadline) }
            }
            if let pos = TrainCompositionStore.coachPosition(train: ticket.trainNumber, departure: ticket.departureDate, coach: ticket.coach) {
                Label("Voiture \(ticket.coach) \(pos)", systemImage: "train.side.middle.car").font(.subheadline)
            }
            Text("Équipements habituels de ce type de train").font(.caption.bold()).foregroundStyle(.secondary).padding(.top, 2)
            ForEach(general) { g in Label(g.id, systemImage: g.icon).font(.subheadline) }
            Text("Indications générales, à vérifier à bord : SNCF ne publie pas l’équipement voiture par voiture.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
    }
    private func icon(for hint: String) -> String {
        let h = hint.lowercased()
        if h.contains("fenêtre") || h.contains("fenetre") { return "window.vertical.open" }
        if h.contains("couloir") { return "figure.walk" }
        if h.contains("calme") || h.contains("zen") { return "speaker.slash" }
        if h.contains("vélo") || h.contains("velo") { return "bicycle" }
        if h.contains("haute") || h.contains("basse") { return "square.split.1x2" }
        if h.contains("prise") { return "powerplug" }
        return "chair"
    }
}

// MARK: - Parcours accessible en gare

/// Step-free option: longer connection walks, accessibility links of the station
/// and SNCF's free assistance service (Accès Plus).
struct AccessibleStationCard: View {
    let station: String
    @AppStorage(Connections.stepFreeKey) private var stepFree = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Parcours sans escaliers", systemImage: "figure.roll").font(.subheadline.weight(.semibold)).foregroundStyle(xGold)
            Toggle("Je voyage sans escaliers", isOn: $stepFree).font(.subheadline)
            Text(stepFree ? "Les temps de correspondance tiennent compte des ascenseurs et rampes (marche plus longue)."
                          : "Active-le pour allonger les temps de marche en correspondance.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 14) {
                if let url = URL(string: "https://www.garesetconnexions.sncf/fr/recherche?q=" + (station.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")) {
                    Link(destination: url) { Label("Accès et ascenseurs de la gare", systemImage: "arrow.up.right") }
                }
                if let url = URL(string: "https://www.accesplus.sncf.com") {
                    Link(destination: url) { Label("Assistance Accès Plus", systemImage: "person.fill.checkmark") }
                }
            }.font(.caption.bold()).tint(xGold)
            Text("L’état des ascenseurs en temps réel est affiché sur les pages de la gare.").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
    }
}

// MARK: - Replay du trajet (vidéo de 10 s)

/// Draws the trip on a map in 10 seconds: the line traces itself, stations appear,
/// then delay, top speed and sunrise / sunset. No ticket, no code, no name.
enum TripReplay {
    struct Input {
        var title: String
        var points: [CLLocationCoordinate2D]
        var stations: [(String, CLLocationCoordinate2D)]
        var facts: [String]
    }

    static func input(for entry: JournalEntry) async -> Input? {
        var pts = entry.track.compactMap { $0.count >= 2 ? CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) : nil }
        var stations: [(String, CLLocationCoordinate2D)] = []
        if let schedule = try? await RailAPI.train(entry.train, date: railServiceDate(entry.departure)) {
            let names = schedule.stops.map(\.name)
            let range = travelledRange(names, origin: entry.origin, destination: entry.destination)
            stations = schedule.stops[range].compactMap { s in
                guard let lat = s.lat, let lon = s.lon else { return nil }
                return (s.name, CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        }
        if pts.count < 2 { pts = stations.map(\.1) }
        guard pts.count >= 2 else { return nil }
        if pts.count > 400 { let step = pts.count / 400; pts = stride(from: 0, to: pts.count, by: step).map { pts[$0] } }
        var facts = [entry.delay > 0 ? "Retard : +\(entry.delay) min" : "Arrivé à l’heure"]
        if let v = entry.maxSpeed, v > 0 { facts.append("Vitesse max : \(v) km/h") }
        if let km = entry.km { facts.append("\(km) km en \(entry.minutes / 60) h \(String(format: "%02d", entry.minutes % 60))") }
        // Sunrise or sunset during the trip, from the sun's elevation along the way.
        let end = entry.departure.addingTimeInterval(Double(entry.minutes) * 60)
        var t = entry.departure, previous: Double?
        while t <= end {
            let f = end.timeIntervalSince(entry.departure) > 0 ? t.timeIntervalSince(entry.departure) / end.timeIntervalSince(entry.departure) : 0
            let c = pts[min(pts.count - 1, Int(Double(pts.count - 1) * f))]
            let e = SunSide.position(t, c).elevation
            if let p = previous, (p < 0) != (e < 0) {
                facts.append((e >= 0 ? "Lever du soleil" : "Coucher du soleil") + " vers \(xHHmm(t))")
                break
            }
            previous = e
            t = t.addingTimeInterval(120)
        }
        return Input(title: "\(entry.origin) → \(entry.destination)", points: pts, stations: stations, facts: facts)
    }

    static func render(_ input: Input) async throws -> URL {
        let size = CGSize(width: 1080, height: 1350)
        var rect = MKMapRect.null
        for p in input.points { rect = rect.union(MKMapRect(origin: MKMapPoint(p), size: MKMapSize(width: 1, height: 1))) }
        var w = rect.width * 1.3 + 6000, h = rect.height * 1.3 + 6000
        let mapArea = CGSize(width: size.width, height: size.height - 330)
        if w / h > mapArea.width / mapArea.height { h = w * mapArea.height / mapArea.width } else { w = h * mapArea.width / mapArea.height }
        let options = MKMapSnapshotter.Options()
        options.mapRect = MKMapRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
        options.size = CGSize(width: mapArea.width / 2, height: mapArea.height / 2)
        options.traitCollection = UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: .dark), UITraitCollection(displayScale: 2)])
        options.pointOfInterestFilter = .excludingAll
        let shot = try await MKMapSnapshotter(options: options).start()
        let px = input.points.map { p -> CGPoint in let q = shot.point(for: p); return CGPoint(x: q.x * 2, y: q.y * 2 + 230) }
        let st: [(String, CGPoint)] = input.stations.map { station in
            let q = shot.point(for: station.1)
            return (station.0, CGPoint(x: q.x * 2, y: q.y * 2 + 230))
        }
        let map = shot.image

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("NextStop-replay-\(UUID().uuidString.prefix(6)).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(videoInput)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let fps: Int32 = 30, frames = 300
        let gold = UIColor(red: 0.90, green: 0.76, blue: 0.48, alpha: 1)
        for i in 0..<frames {
            while !videoInput.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            let progress = min(1, Double(i) / Double(frames) / 0.7)        // line drawn in 7 s
            let reveal = max(0, (Double(i) / Double(frames) - 0.7) / 0.3)  // facts in the last 3 s
            let image = UIGraphicsImageRenderer(size: size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { ctx in
                UIColor.black.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
                map.draw(in: CGRect(x: 0, y: 230, width: mapArea.width, height: mapArea.height))
                let shown = max(2, Int(Double(px.count) * progress))
                let path = UIBezierPath()
                for (k, p) in px.prefix(shown).enumerated() { k == 0 ? path.move(to: p) : path.addLine(to: p) }
                path.lineWidth = 9; path.lineCapStyle = .round; path.lineJoinStyle = .round
                gold.setStroke(); path.stroke()
                if let head = px.prefix(shown).last {
                    UIColor.white.setFill(); UIBezierPath(ovalIn: CGRect(x: head.x - 14, y: head.y - 14, width: 28, height: 28)).fill()
                }
                // Stations reached so far.
                let reached = Int(Double(st.count) * progress + 0.5)
                for (name, p) in st.prefix(max(1, reached)) {
                    gold.setFill(); UIBezierPath(ovalIn: CGRect(x: p.x - 9, y: p.y - 9, width: 18, height: 18)).fill()
                    (name as NSString).draw(at: CGPoint(x: p.x + 14, y: p.y - 16), withAttributes: [
                        .font: UIFont.systemFont(ofSize: 30, weight: .semibold), .foregroundColor: UIColor.white,
                        .strokeColor: UIColor.black, .strokeWidth: -3])
                }
                ("NEXTSTOP" as NSString).draw(at: CGPoint(x: 60, y: 60), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 30, weight: .bold), .foregroundColor: gold, .kern: 6])
                (input.title as NSString).draw(in: CGRect(x: 60, y: 110, width: size.width - 120, height: 110), withAttributes: [
                    .font: UIFont(name: "Georgia", size: 52) ?? UIFont.systemFont(ofSize: 52), .foregroundColor: UIColor.white])
                for (k, fact) in input.facts.enumerated() {
                    let alpha = min(1, max(0, reveal * Double(input.facts.count) - Double(k)))
                    guard alpha > 0 else { continue }
                    (fact as NSString).draw(at: CGPoint(x: 60, y: size.height - 290 + CGFloat(k) * 62), withAttributes: [
                        .font: UIFont.systemFont(ofSize: 44, weight: .semibold), .foregroundColor: UIColor.white.withAlphaComponent(alpha)])
                }
            }
            guard let buffer = pixelBuffer(image, size: size, pool: adaptor.pixelBufferPool) else { continue }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps))
        }
        videoInput.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? URLError(.cannotCreateFile) }
        return url
    }

    private static func pixelBuffer(_ image: UIImage, size: CGSize, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        if let pool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
        else { CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &buffer) }
        guard let buffer, let cg = image.cgImage else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        return buffer
    }
}

struct ReplayButton: View {
    let entry: JournalEntry
    @State private var url: URL?
    @State private var busy = false
    @State private var failed = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let url {
                VideoPlayerView(url: url).frame(height: 420).clipShape(RoundedRectangle(cornerRadius: 14))
                ShareLink(item: url) { Label("Partager le replay", systemImage: "square.and.arrow.up") }.tint(xGold)
            } else {
                Button { Task { await make() } } label: {
                    HStack { Label("Créer le replay du trajet (10 s)", systemImage: "play.rectangle.fill"); Spacer(); if busy { ProgressView() } }
                }.disabled(busy).tint(xGold)
                if failed { Text("Replay impossible : tracé du trajet indisponible.").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    private func make() async {
        busy = true; defer { busy = false }
        guard let input = await TripReplay.input(for: entry), let made = try? await TripReplay.render(input) else { failed = true; return }
        url = made
    }
}

struct VideoPlayerView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PlayerUIView { PlayerUIView(url: url) }
    func updateUIView(_ v: PlayerUIView, context: Context) {}
    final class PlayerUIView: UIView {
        private let player: AVQueuePlayer
        private let looper: AVPlayerLooper
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        init(url: URL) {
            let item = AVPlayerItem(url: url)
            player = AVQueuePlayer(); looper = AVPlayerLooper(player: player, templateItem: item)
            super.init(frame: .zero)
            (layer as? AVPlayerLayer)?.player = player
            (layer as? AVPlayerLayer)?.videoGravity = .resizeAspect
            player.isMuted = true; player.play()
        }
        required init?(coder: NSCoder) { nil }
    }
}

// MARK: - Synchronisation iCloud (iPhone et Mac)

/// Favourites, notes, settings, alerts, G30 claims and the imported ticket library
/// through iCloud key-value storage. Account connections stay on each device.
/// Active only when the app has the iCloud capability.
@MainActor enum CloudSync {
    static let enabledKey = "nextstop.icloud"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    private static let syncedPrefixes = ["nextstop.favoriteRoutes", "nextstop.maxAlerts", "nextstop.g30Claims", "nextstop.theme",
                                         "nextstop.stopAlerts", "nextstop.lostItems", "nextstop.morningBrief", "nextstop.morningHour",
                                         "nextstop.leaveReminder", "nextstop.bookingReminder", "nextstop.connectionAlerts.on",
                                         "nextstop.favoriteWatch", "nextstop.protectCodes", "nextstop.lastMile.address",
                                         "nextstop.followedTrains", "nextstop.stepFree", "nextstop.arrivalAlertMinutes"]
    private static var started = false
    private static var lastPushed: [String: Data] = [:]

    static func start() {
        guard enabled, !started else { return }
        started = true
        let kvs = NSUbiquitousKeyValueStore.default
        NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: kvs, queue: .main) { note in
            let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            MainActor.assumeIsolated { pull(keys) }
        }
        kvs.synchronize()
        pull(kvs.dictionaryRepresentation.keys.map { $0 })
        push()
    }

    /// Local → iCloud for the synced keys (called after each refresh).
    static func push() {
        guard enabled, started else { return }
        let kvs = NSUbiquitousKeyValueStore.default
        for key in syncedPrefixes {
            guard let value = UserDefaults.standard.object(forKey: key),
                  let data = try? PropertyListSerialization.data(fromPropertyList: ["v": value], format: .binary, options: 0),
                  data != lastPushed[key], data.count < 200_000 else { continue }
            kvs.set(data, forKey: key); lastPushed[key] = data
        }
        for (id, text) in notesSnapshot() { kvs.set(text, forKey: "note." + id) }
        kvs.synchronize()
    }

    private static func pull(_ keys: [String]) {
        let kvs = NSUbiquitousKeyValueStore.default
        for key in keys {
            if key.hasPrefix("note.") {
                let id = String(key.dropFirst(5))
                if let text = kvs.string(forKey: key), TripNotes.text(id) != text { TripNotes.save(id, text: text) }
                continue
            }
            guard syncedPrefixes.contains(key), let data = kvs.data(forKey: key),
                  let wrapper = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let value = wrapper["v"] else { continue }
            lastPushed[key] = data
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    private static func notesSnapshot() -> [String: String] {
        var out: [String: String] = [:]
        for t in TrainLiveActivityManager.lastTickets.suffix(60) {
            let text = TripNotes.text(t.id)
            if !text.isEmpty { out[t.id] = String(text.prefix(4000)) }
        }
        return out
    }
}

// MARK: - Mac : fenêtre du tableau des départs

/// Dedicated window (Mac) showing the departure board of a chosen station.
struct DepartureBoardWindow: View {
    @EnvironmentObject var store: RailStore
    var body: some View {
        NavigationStack {
            StationsView()
                .navigationTitle("Tableau des départs")
        }
        .frame(minWidth: 520, minHeight: 600)
    }
}
