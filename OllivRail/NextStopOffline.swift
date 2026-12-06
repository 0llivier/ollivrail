import SwiftUI
import MapKit
import Network

// MARK: - Pack hors ligne du trajet

/// Network reachability (path) as seen by the iPhone.
@MainActor final class Connectivity: ObservableObject {
    static let shared = Connectivity()
    @Published private(set) var online = true
    private let monitor = NWPathMonitor()
    private init() {
        monitor.pathUpdateHandler = { path in
            let ok = path.status == .satisfied
            Task { @MainActor in if Connectivity.shared.online != ok { Connectivity.shared.online = ok } }
        }
        monitor.start(queue: DispatchQueue(label: "nextstop.connectivity"))
    }
}

/// What a trip needs without network: the timetable (kept by RailAPI's own
/// offline cache), a map of the line drawn in advance, the last known delay,
/// and the ticket itself (already stored on the iPhone).
struct OfflineTripPack: Codable {
    var ticketID: String
    var preparedAt: Date
    var stops: [String]
    /// Position of each stop on the map image, in pixels (same order as `stops`).
    var pixels: [[Double]]
    var imageSize: [Double]
    var lastDelay = 0
    var lastDepartureDelay = 0
    var lastLive: Date?
}

@MainActor enum OfflinePack {
    private static var cache: [String: OfflineTripPack] = [:]
    private static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NextStopOffline", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static func safe(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber ? $0 : "_" }.suffix(120))
    }
    static func imageURL(_ id: String) -> URL { directory.appendingPathComponent(safe(id) + ".png") }
    private static func jsonURL(_ id: String) -> URL { directory.appendingPathComponent(safe(id) + ".json") }

    static func load(_ id: String) -> OfflineTripPack? {
        if let p = cache[id] { return p }
        guard let data = try? Data(contentsOf: jsonURL(id)),
              let p = try? JSONDecoder().decode(OfflineTripPack.self, from: data) else { return nil }
        cache[id] = p
        return p
    }
    private static func save(_ p: OfflineTripPack) {
        cache[p.ticketID] = p
        if let data = try? JSONEncoder().encode(p) { try? data.write(to: jsonURL(p.ticketID), options: .atomic) }
    }

    /// True when live data has not come through for a while during the trip.
    static func isOffline(_ id: String, now: Date = Date()) -> Bool {
        if !Connectivity.shared.online { return true }
        guard let last = load(id)?.lastLive else { return false }
        return now.timeIntervalSince(last) > 5 * 60
    }

    /// Called each time live delays came through.
    static func recordLive(_ id: String, delay: Int, departureDelay: Int, now: Date = Date()) {
        guard var p = load(id) else { return }
        p.lastDelay = delay; p.lastDepartureDelay = departureDelay; p.lastLive = now
        save(p)
    }

    /// Before departure (and while online), prepares the trips of the next 24 h:
    /// timetable into the offline cache and a map of the line.
    private static var preparing = Set<String>()
    static func prepare(_ tickets: [Ticket], now: Date, purgeOld: Bool = true) async {
        guard !tickets.isEmpty else { return }
        let soon = tickets.filter { !$0.trainNumber.isEmpty && $0.arrival > now.timeIntervalSince1970 && $0.departure < now.timeIntervalSince1970 + 24 * 3600 }
        for ticket in soon where load(ticket.id) == nil && !preparing.contains(ticket.id) {
            guard Connectivity.shared.online else { return }
            preparing.insert(ticket.id); defer { preparing.remove(ticket.id) }
            guard let schedule = try? await RailAPI.train(ticket.trainNumber, date: railServiceDate(ticket.departureDate)) else { continue }
            let points = legPoints(ticket, schedule: schedule)
            guard points.count >= 2, let drawn = await drawMap(points) else { continue }
            guard (try? drawn.png.write(to: imageURL(ticket.id), options: .atomic)) != nil else { continue }
            save(OfflineTripPack(ticketID: ticket.id, preparedAt: now, stops: points.map(\.name),
                                 pixels: drawn.pixels, imageSize: [drawn.size.width, drawn.size.height]))
        }
        if purgeOld { purge(keeping: Set(tickets.filter { $0.arrival > now.timeIntervalSince1970 - 86_400 }.map(\.id))) }
    }

    private static func purge(keeping ids: Set<String>) {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            let base = f.deletingPathExtension().lastPathComponent
            if !ids.contains(where: { safe($0) == base }) { try? fm.removeItem(at: f); cache = cache.filter { safe($0.key) != base } }
        }
    }

    private static func drawMap(_ points: [LegPoint]) async -> (png: Data, pixels: [[Double]], size: CGSize)? {
        var rect = MKMapRect.null
        for p in points { rect = rect.union(MKMapRect(origin: MKMapPoint(p.coordinate), size: MKMapSize(width: 1, height: 1))) }
        let size = CGSize(width: 720, height: 480)
        // Same aspect ratio as the image, with a margin around the line.
        var w = rect.width * 1.25 + 4000, h = rect.height * 1.25 + 4000
        if w / h > size.width / size.height { h = w * size.height / size.width } else { w = h * size.width / size.height }
        let framed = MKMapRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
        let options = MKMapSnapshotter.Options()
        options.mapRect = framed
        options.size = size
        options.traitCollection = UITraitCollection(userInterfaceStyle: .dark)
        options.pointOfInterestFilter = .excludingAll
        guard let shot = try? await MKMapSnapshotter(options: options).start() else { return nil }
        let pixels = points.map { shot.point(for: $0.coordinate) }
        let gold = UIColor(red: 0.90, green: 0.76, blue: 0.48, alpha: 1)
        let image = UIGraphicsImageRenderer(size: shot.image.size).image { ctx in
            shot.image.draw(at: .zero)
            let line = UIBezierPath()
            for (i, p) in pixels.enumerated() { i == 0 ? line.move(to: p) : line.addLine(to: p) }
            gold.withAlphaComponent(0.9).setStroke(); line.lineWidth = 4; line.lineJoinStyle = .round; line.stroke()
            for (i, p) in pixels.enumerated() {
                let r: CGFloat = (i == 0 || i == pixels.count - 1) ? 7 : 4.5
                let dot = UIBezierPath(ovalIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r))
                UIColor.black.setFill(); dot.fill(); gold.setStroke(); dot.lineWidth = 2.5; dot.stroke()
            }
            _ = ctx
        }
        guard let png = image.pngData() else { return nil }
        return (png, pixels.map { [Double($0.x), Double($0.y)] }, shot.image.size)
    }

    struct Estimate {
        var coordinate: CLLocationCoordinate2D
        var pixel: CGPoint?
        var previous: String
        var next: String
        var nextTime: Date
        var ratio: Double
        var atStation: Bool
    }

    /// Position from the timetable shifted by the last known delay: linear between
    /// the two stops around « now », recalibrated as soon as live data returns.
    static func estimate(_ ticket: Ticket, schedule: TrainSchedule?, now: Date) -> Estimate? {
        let points = legPoints(ticket, schedule: schedule)
        guard points.count >= 2 else { return nil }
        let pack = load(ticket.id)
        let shift = Double(pack?.lastDelay ?? 0) * 60
        let times = points.map { ($0.time ?? .distantPast).addingTimeInterval(shift) }
        let pixelAt: (Int) -> CGPoint? = { i in
            guard let px = pack?.pixels, px.count == points.count, px[i].count == 2 else { return nil }
            return CGPoint(x: px[i][0], y: px[i][1])
        }
        if now <= times[0] {
            return Estimate(coordinate: points[0].coordinate, pixel: pixelAt(0), previous: points[0].name, next: points[1].name,
                            nextTime: times[1], ratio: 0, atStation: true)
        }
        guard let j = times.firstIndex(where: { $0 > now }) else {
            let last = points.count - 1
            return Estimate(coordinate: points[last].coordinate, pixel: pixelAt(last), previous: points[last].name, next: points[last].name,
                            nextTime: times[last], ratio: 1, atStation: true)
        }
        let i = j - 1
        let span = max(1, times[j].timeIntervalSince(times[i]))
        let f = min(1, max(0, now.timeIntervalSince(times[i]) / span))
        let a = points[i].coordinate, b = points[j].coordinate
        let c = CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * f, longitude: a.longitude + (b.longitude - a.longitude) * f)
        var px: CGPoint?
        if let pa = pixelAt(i), let pb = pixelAt(j) { px = CGPoint(x: pa.x + (pb.x - pa.x) * f, y: pa.y + (pb.y - pa.y) * f) }
        let total = max(1, times[times.count - 1].timeIntervalSince(times[0]))
        return Estimate(coordinate: c, pixel: px, previous: points[i].name, next: points[j].name, nextTime: times[j],
                        ratio: min(1, max(0, now.timeIntervalSince(times[0]) / total)), atStation: f < 0.02)
    }
}

/// OnWay card: « prêt hors ligne » while connected; in a tunnel or a white zone,
/// the line map with the estimated position, next stop and the ticket.
struct OfflineTripCard: View {
    let ticket: Ticket
    @ObservedObject private var net = Connectivity.shared
    @State private var schedule: TrainSchedule?
    @State private var image: UIImage?
    @State private var pack: OfflineTripPack?
    private let gold = Color(red: 0.90, green: 0.76, blue: 0.48)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 20)) { context in
            let now = context.date
            let offline = OfflinePack.isOffline(ticket.id, now: now)
            Group {
                if offline, let e = OfflinePack.estimate(ticket, schedule: schedule, now: now) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Hors ligne · position estimée", systemImage: "wifi.slash").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                            Spacer()
                            Text("\(Int((e.ratio * 100).rounded())) %").font(.subheadline.bold()).monospacedDigit().foregroundStyle(gold)
                        }
                        if let image {
                            GeometryReader { geo in
                                let scale = geo.size.width / max(1, pack?.imageSize.first ?? image.size.width)
                                ZStack(alignment: .topLeading) {
                                    Image(uiImage: image).resizable().scaledToFit()
                                    if let p = e.pixel {
                                        Circle().fill(.orange).frame(width: 14, height: 14)
                                            .overlay(Circle().stroke(.white, lineWidth: 2))
                                            .shadow(color: .orange, radius: 6)
                                            .position(x: p.x * scale, y: p.y * scale)
                                    }
                                }
                            }
                            .aspectRatio(image.size.width / max(1, image.size.height), contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        Text(e.atStation ? "En gare de \(e.previous)" : "Entre \(e.previous) et \(e.next)").font(.subheadline.bold())
                        if e.ratio < 1 {
                            Text("Prochain arrêt : \(e.next) vers \(e.nextTime.formatted(.dateTime.hour().minute()))").font(.caption).monospacedDigit()
                        }
                        if let last = pack?.lastLive {
                            Text("Dernier retard connu " + ((pack?.lastDelay ?? 0) > 0 ? "+\(pack?.lastDelay ?? 0) min" : "nul")
                                 + " à \(last.formatted(.dateTime.hour().minute())). Recalage dès le retour du réseau.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if ticket.hasBarcode, let url = URL(string: "ollivrail://ticket") {
                            Link(destination: url) { Label("Mon billet (disponible hors ligne)", systemImage: "qrcode") }
                                .font(.caption.bold()).tint(gold)
                        }
                    }
                    .padding(12)
                    .background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                } else if pack != nil {
                    Label("Prêt hors ligne : carte, arrêts, horaires et billet", systemImage: "checkmark.icloud")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Button {
                        Task { await OfflinePack.prepare([ticket], now: Date(), purgeOld: false); await reload() }
                    } label: {
                        Label("Préparer ce trajet hors ligne", systemImage: "arrow.down.circle")
                    }
                    .font(.caption.bold()).tint(gold)
                }
            }
        }
        .task { await reload() }
        .onChange(of: net.online) { _, _ in Task { await reload() } }
    }

    private func reload() async {
        schedule = try? await RailAPI.train(ticket.trainNumber, date: railServiceDate(ticket.departureDate))
        pack = OfflinePack.load(ticket.id)
        if pack != nil { image = UIImage(contentsOfFile: OfflinePack.imageURL(ticket.id).path) }
    }
}
