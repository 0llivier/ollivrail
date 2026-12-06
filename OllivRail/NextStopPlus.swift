import SwiftUI
import MapKit
import Charts
import AVFoundation
import CoreLocation
import AppIntents
import UserNotifications

// MARK: - Outils communs

private let plusGold = Color(red: 0.90, green: 0.76, blue: 0.48)

private func plusHHmm(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
    f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
    return f.string(from: date)
}

/// Stops of the ticket's leg with coordinates and times (timetable).
struct LegPoint { let name: String; let coordinate: CLLocationCoordinate2D; let time: Date?; let code: String }

func legPoints(_ ticket: Ticket, schedule: TrainSchedule?) -> [LegPoint] {
    guard let stops = schedule?.stops, !stops.isEmpty else { return [] }
    let range = travelledRange(stops.map(\.name), origin: ticket.origin, destination: ticket.destination)
    return stops[range].compactMap { s in
        guard let lat = s.lat, let lon = s.lon else { return nil }
        return LegPoint(name: s.name, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                        time: railISODate(s.departureTime ?? s.arrivalTime), code: s.code)
    }
}

func bearing(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
    let p1 = a.latitude * .pi / 180, p2 = b.latitude * .pi / 180, dl = (b.longitude - a.longitude) * .pi / 180
    let y = sin(dl) * cos(p2), x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl)
    return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
}

/// Point at `meters` along `heading` from `c`.
func project(_ c: CLLocationCoordinate2D, heading: Double, meters: Double) -> CLLocationCoordinate2D {
    let r = 6_371_000.0, d = meters / r, h = heading * .pi / 180
    let la1 = c.latitude * .pi / 180, lo1 = c.longitude * .pi / 180
    let la2 = asin(sin(la1) * cos(d) + cos(la1) * sin(d) * cos(h))
    let lo2 = lo1 + atan2(sin(h) * sin(d) * cos(la1), cos(d) - sin(la1) * sin(la2))
    return CLLocationCoordinate2D(latitude: la2 * 180 / .pi, longitude: lo2 * 180 / .pi)
}

// MARK: - Soleil : de quel côté ?

enum SunSide {
    /// Sun azimuth (from north, clockwise) and elevation, in degrees.
    static func position(_ date: Date, _ c: CLLocationCoordinate2D) -> (azimuth: Double, elevation: Double) {
        let rad = Double.pi / 180
        let d = date.timeIntervalSince1970 / 86400 + 2440587.5 - 2451545.0
        let g = (357.529 + 0.98560028 * d) * rad
        let q = 280.459 + 0.98564736 * d
        let l = (q + 1.915 * sin(g) + 0.020 * sin(2 * g)) * rad
        let e = (23.439 - 0.00000036 * d) * rad
        let ra = atan2(cos(e) * sin(l), cos(l))
        let dec = asin(sin(e) * sin(l))
        let gmst = (18.697374558 + 24.06570982441908 * d).truncatingRemainder(dividingBy: 24)
        let ha = (gmst * 15 + c.longitude) * rad - ra
        let lat = c.latitude * rad
        let el = asin(sin(lat) * sin(dec) + cos(lat) * cos(dec) * cos(ha))
        let az = atan2(-sin(ha), tan(dec) * cos(lat) - sin(lat) * cos(ha))
        return ((az / rad + 360).truncatingRemainder(dividingBy: 360), el / rad)
    }

    /// Minutes of sunshine on the right / left of the direction of travel.
    static func split(_ points: [LegPoint], delay: Double = 0) -> (right: Int, left: Int, night: Int)? {
        let timed = points.filter { $0.time != nil }
        guard timed.count > 1 else { return nil }
        var right = 0, left = 0, night = 0
        for (a, b) in zip(timed, timed.dropFirst()) {
            guard let ta = a.time, let tb = b.time, tb > ta else { continue }
            let heading = bearing(a.coordinate, b.coordinate)
            var t = ta
            while t < tb {
                let f = t.timeIntervalSince(ta) / tb.timeIntervalSince(ta)
                let c = CLLocationCoordinate2D(latitude: a.coordinate.latitude + (b.coordinate.latitude - a.coordinate.latitude) * f,
                                               longitude: a.coordinate.longitude + (b.coordinate.longitude - a.coordinate.longitude) * f)
                let sun = position(t.addingTimeInterval(delay * 60), c)
                if sun.elevation < 3 { night += 1 }
                else {
                    let rel = (sun.azimuth - heading + 540).truncatingRemainder(dividingBy: 360) - 180
                    if abs(rel) < 15 || abs(rel) > 165 { } else if rel > 0 { right += 1 } else { left += 1 }
                }
                t = t.addingTimeInterval(60)
            }
        }
        return (right, left, night)
    }
}

// MARK: - Prédiction de retard

enum DelayForecast {
    /// Share of past trips (same train, else same route) that arrived less than 5 min late,
    /// lowered when strikes or works are announced for the day.
    static func estimate(_ ticket: Ticket) async -> (percent: Int, basis: String)? {
        let all = DelayHistory.all().filter { !$0.cancelled || true }
        var sample = all.filter { $0.train == ticket.trainNumber }
        var basis = "ce train"
        if sample.count < 3 {
            sample = all.filter { $0.origin == ticket.origin && $0.destination == ticket.destination }
            basis = "ce trajet"
        }
        if sample.count < 3 { sample = all; basis = "tes trajets" }
        guard sample.count >= 3 else { return nil }
        let onTime = sample.filter { !$0.cancelled && $0.arrivalDelay < 5 }.count
        var p = Double(onTime) / Double(sample.count)
        let announced = await SNCFTrafficInfo.announced(for: [ticket.origin, ticket.destination], on: ticket.departureDate)
        if !announced.isEmpty { p *= 0.7 }
        return (Int((p * 100).rounded()), "\(sample.count) trajets sur \(basis)" + (announced.isEmpty ? "" : ", perturbation annoncée"))
    }
}

// MARK: - Cartes du billet : soleil, porte-à-porte, prévision, profil, remplacement

struct TicketPlusCards: View {
    let ticket: Ticket
    @State private var schedule: TrainSchedule?
    @State private var sun: (right: Int, left: Int, night: Int)?
    @State private var forecast: (percent: Int, basis: String)?
    @State private var door: (minutes: Int, leaveAt: Date)?
    @State private var station: CLLocationCoordinate2D?
    @State private var coachPosition: String?
    @State private var cancelled = false
    @State private var bigDelay = 0

    var body: some View {
        VStack(spacing: 12) {
            if cancelled || bigDelay >= 60 { ReplacementCard(ticket: ticket, schedule: schedule, reason: cancelled ? "Train supprimé" : "Retard de \(bigDelay) min") }
            if ticket.departureDate > Date() {
                if let door { doorCard(door) }
                if let forecast { card("chart.bar.fill", "Prévision", "≈ \(forecast.percent) % de chances d’arriver à l’heure", forecast.basis) }
            }
            if let sun, sun.right + sun.left > 0 {
                let side = sun.right >= sun.left ? "droite" : "gauche"
                let share = Int((Double(max(sun.right, sun.left)) / Double(sun.right + sun.left) * 100).rounded())
                card("sun.max.fill", "Soleil", "Surtout à \(side) dans le sens de la marche (\(share) %)",
                     "Choisis une place côté \(side == "droite" ? "gauche" : "droite") pour l’ombre." + (sun.night > 0 ? " Trajet en partie de nuit." : ""))
            } else if let sun, sun.night > 0 {
                card("moon.stars.fill", "Soleil", "Trajet de nuit", "Pas de soleil direct pendant le trajet.")
            }
            if let schedule, legPoints(ticket, schedule: schedule).count > 1 {
                if ticket.arrivalDate > Date() { RouteWeatherCard(points: legPoints(ticket, schedule: schedule)) }
                LineProfileCard(points: legPoints(ticket, schedule: schedule), ticket: ticket)
            }
            if ticket.arrivalDate > Date().addingTimeInterval(-3600) { ArrivalStationCard(ticket: ticket) }
            if ticket.arrivalDate < Date() {
                Link(destination: URL(string: "https://www.garesetconnexions.sncf/fr/service-client/a-vos-cotes/objet-perdu-trouve")!) {
                    Label("Un objet oublié ? Déclarer une perte", systemImage: "bag.badge.questionmark")
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
                }
            }
            TripNotesCard(id: ticket.id)
        }
        .task(id: ticket.id) { await load() }
    }

    private func load() async {
        schedule = try? await RailAPI.train(ticket.trainNumber, date: railServiceDate(ticket.departureDate))
        let live = await TrainLiveActivityManager.liveState(for: ticket)
        cancelled = live.cancelled; bigDelay = live.delayMinutes; coachPosition = live.coachPosition
        sun = SunSide.split(legPoints(ticket, schedule: schedule), delay: Double(live.departureDelayMinutes))
        if ticket.departureDate > Date() {
            forecast = await DelayForecast.estimate(ticket)
            let manager = CLLocationManager()
            if let here = manager.location, let st = await LeaveReminder.coordinate(of: ticket.origin) {
                station = st
                if let travel = await LeaveReminder.travelTime(from: here.coordinate, to: st) {
                    door = (Int((travel / 60).rounded()), live.realDeparture.addingTimeInterval(-travel - 15 * 60))
                }
            }
        }
    }

    private func doorCard(_ d: (minutes: Int, leaveAt: Date)) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Porte-à-porte", systemImage: "figure.walk.departure").font(.subheadline.weight(.semibold))
            Text("≈ \(d.minutes) min jusqu’à \(ticket.origin) · pars avant \(plusHHmm(d.leaveAt))").font(.subheadline)
            if !ticket.coach.isEmpty {
                Text("Sur le quai : voiture \(ticket.coach)" + (coachPosition.map { ", \($0) du train" } ?? "")).font(.caption).foregroundStyle(.secondary)
            }
            if let station {
                Button {
                    if let url = URL(string: "maps://?daddr=\(station.latitude),\(station.longitude)&dirflg=r") { UIApplication.shared.open(url) }
                } label: { Label("Itinéraire en transports", systemImage: "tram.fill.tunnel") }.font(.caption.weight(.semibold))
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
    }

    private func card(_ icon: String, _ title: String, _ main: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold)).foregroundStyle(plusGold)
            Text(main).font(.subheadline)
            Text(sub).font(.caption).foregroundStyle(.secondary)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
    }
}

/// Next trains for the same trip when the train is cancelled or very late.
struct ReplacementCard: View {
    let ticket: Ticket
    let schedule: TrainSchedule?
    let reason: String
    @State private var options: [LiveItineraryResponse.Itinerary] = []
    @State private var loaded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("\(reason) · trains de remplacement", systemImage: "arrow.triangle.swap").font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
            if options.isEmpty {
                Text(loaded ? "Aucun autre train trouvé pour le moment." : "Recherche des prochains trains…").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(options.prefix(5)) { it in
                HStack {
                    Text("\(it.departureTime) → \(it.arrivalTime)").font(.subheadline.weight(.semibold)).monospacedDigit()
                    Text(it.legs.map(\.trainNo).joined(separator: " + ")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if it.isFullyEligible == true {
                        Text("MAX JEUNE").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(plusGold.opacity(0.2), in: Capsule()).foregroundStyle(plusGold)
                    }
                }
            }
            Link("Réserver dans SNCF Connect", destination: URL(string: "https://www.sncf-connect.com/app/home/search")!).font(.caption.weight(.semibold))
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 18))
        .task {
            let points = legPoints(ticket, schedule: schedule)
            guard let a = points.first, let b = points.last else { loaded = true; return }
            let from = Station(id: a.code, name: a.name, latitude: a.coordinate.latitude, longitude: a.coordinate.longitude)
            let to = Station(id: b.code, name: b.name, latitude: b.coordinate.latitude, longitude: b.coordinate.longitude)
            if let r = try? await LiveRailService.itineraries(origin: from, destination: to, date: max(Date(), ticket.departureDate)) {
                options = r.itineraries.filter { !$0.legs.contains { $0.trainNo == ticket.trainNumber } }
            }
            loaded = true
        }
    }
}

// MARK: - Profil d'altitude de la ligne

struct LineProfileCard: View {
    let points: [LegPoint]
    let ticket: Ticket
    @State private var profile: [(km: Double, alt: Double)] = []
    @ObservedObject private var portal = OnboardPortal.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Profil de la ligne", systemImage: "mountain.2.fill").font(.subheadline.weight(.semibold)).foregroundStyle(plusGold)
            if profile.count > 2 {
                let total = profile.last?.km ?? 1
                let now = Date()
                let ratio = min(1, max(0, now.timeIntervalSince(ticket.departureDate) / max(60, ticket.arrivalDate.timeIntervalSince(ticket.departureDate))))
                Chart {
                    ForEach(profile.indices, id: \.self) { i in
                        AreaMark(x: .value("km", profile[i].km), y: .value("m", profile[i].alt))
                            .foregroundStyle(plusGold.opacity(0.25))
                        LineMark(x: .value("km", profile[i].km), y: .value("m", profile[i].alt)).foregroundStyle(plusGold)
                    }
                    if ratio > 0 && ratio < 1 {
                        RuleMark(x: .value("Train", ratio * total)).foregroundStyle(.white)
                            .annotation(position: .top) { Image(systemName: "tram.fill").font(.caption2) }
                    }
                }
                .chartXAxisLabel("km").chartYAxisLabel("m").frame(height: 150)
                let alts = profile.map(\.alt)
                Text("De \(Int(alts.min() ?? 0)) à \(Int(alts.max() ?? 0)) m · tracé approché entre les gares").font(.caption2).foregroundStyle(.secondary)
            } else {
                Text("Chargement du relief…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
        .task { await load() }
    }

    private func load() async {
        // ~80 points along the stops, elevation from Open-Meteo (no key).
        var samples: [(CLLocationCoordinate2D, Double)] = []
        var km = 0.0
        for (a, b) in zip(points, points.dropFirst()) {
            let d = CLLocation(latitude: a.coordinate.latitude, longitude: a.coordinate.longitude)
                .distance(from: CLLocation(latitude: b.coordinate.latitude, longitude: b.coordinate.longitude)) / 1000
            let n = max(2, Int(d / 8))
            for i in 0..<n {
                let f = Double(i) / Double(n)
                samples.append((CLLocationCoordinate2D(latitude: a.coordinate.latitude + (b.coordinate.latitude - a.coordinate.latitude) * f,
                                                       longitude: a.coordinate.longitude + (b.coordinate.longitude - a.coordinate.longitude) * f), km + d * f))
            }
            km += d
        }
        if let last = points.last { samples.append((last.coordinate, km)) }
        let step = max(1, samples.count / 95)
        let picked = stride(from: 0, to: samples.count, by: step).map { samples[$0] }
        var c = URLComponents(string: "https://api.open-meteo.com/v1/elevation")!
        c.queryItems = [.init(name: "latitude", value: picked.map { String(format: "%.4f", $0.0.latitude) }.joined(separator: ",")),
                        .init(name: "longitude", value: picked.map { String(format: "%.4f", $0.0.longitude) }.joined(separator: ","))]
        guard let url = c.url, let result = try? await URLSession.shared.data(from: url),
              let json = (try? JSONSerialization.jsonObject(with: result.0)) as? [String: Any],
              let elev = json["elevation"] as? [Double], elev.count == picked.count else { return }
        profile = zip(picked, elev).map { ($0.0.1, $0.1) }
    }
}

// MARK: - Guide sonore et anecdotes

/// While enabled on board: every minute, looks ahead ~3 km along the train's
/// heading for remarkable places and says them (AirPods), and tells a short
/// Wikipedia anecdote when entering a new town.
@MainActor final class OnboardGuide: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = OnboardGuide()
    @Published private(set) var running = false
    @Published private(set) var lastSaid: String?
    @Published var anecdotes = UserDefaults.standard.object(forKey: "nextstop.guideAnecdotes") as? Bool ?? true {
        didSet { UserDefaults.standard.set(anecdotes, forKey: "nextstop.guideAnecdotes") }
    }
    private let manager = CLLocationManager()
    private let speech = AVSpeechSynthesizer()
    private var said = Set<String>()
    private var lastTown: String?
    private var lastPosition: CLLocation?
    private var heading: Double?
    private var loop: Task<Void, Never>?

    func toggle() { running ? stop() : start() }

    func start() {
        running = true
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers, .mixWithOthers])
        say("Guide du trajet activé.")
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
    func stop() {
        running = false; loop?.cancel(); manager.stopUpdatingLocation()
        speech.stopSpeaking(at: .word)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in
            if let prev = self.lastPosition, loc.distance(from: prev) > 300 { self.heading = bearing(prev.coordinate, loc.coordinate) }
            if self.lastPosition == nil || loc.distance(from: self.lastPosition!) > 300 { self.lastPosition = loc }
        }
    }

    private func currentPosition() -> CLLocationCoordinate2D? {
        if let lat = OnboardPortal.shared.latitude, let lon = OnboardPortal.shared.longitude { return CLLocationCoordinate2D(latitude: lat, longitude: lon) }
        return lastPosition?.coordinate
    }

    private func tick() async {
        guard let here = currentPosition() else { return }
        if let h = heading {
            let ahead = project(here, heading: h, meters: 3000)
            for query in ["château", "viaduc", "cathédrale", "abbaye", "lac"] {
                let request = MKLocalSearch.Request()
                request.naturalLanguageQuery = query
                request.region = MKCoordinateRegion(center: ahead, latitudinalMeters: 5000, longitudinalMeters: 5000)
                guard let items = try? await MKLocalSearch(request: request).start().mapItems else { continue }
                for item in items.prefix(2) {
                    guard let name = item.name, !said.contains(name) else { continue }
                    let c = item.placemark.coordinate
                    let dist = CLLocation(latitude: c.latitude, longitude: c.longitude).distance(from: CLLocation(latitude: here.latitude, longitude: here.longitude))
                    guard dist < 6000 else { continue }
                    said.insert(name)
                    let rel = (bearing(here, c) - h + 540).truncatingRemainder(dividingBy: 360) - 180
                    let side = abs(rel) < 20 ? "droit devant" : (rel > 0 ? "sur la droite" : "sur la gauche")
                    let speed = Double(OnboardPortal.shared.speedKmh ?? 150)
                    let minutes = max(1, Int((dist / 1000) / max(30, speed) * 60))
                    say("Dans environ \(minutes) minute\(minutes > 1 ? "s" : ""), \(name), \(side).")
                    return
                }
            }
        }
        // Anecdote when entering a new town.
        if anecdotes, let town = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: here.latitude, longitude: here.longitude)).first?.locality,
           town != lastTown {
            lastTown = town
            if let text = await Self.wikipedia(town) { say("Vous passez à \(town). \(text)") }
        }
    }

    static func wikipedia(_ title: String) async -> String? {
        let t = title.replacingOccurrences(of: " ", with: "_").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? title
        guard let url = URL(string: "https://fr.wikipedia.org/api/rest_v1/page/summary/" + t),
              let result = try? await URLSession.shared.data(from: url),
              let json = (try? JSONSerialization.jsonObject(with: result.0)) as? [String: Any],
              let extract = json["extract"] as? String, !extract.isEmpty else { return nil }
        let sentences = extract.split(separator: ".").prefix(2).joined(separator: ".")
        return sentences.count > 20 ? sentences + "." : nil
    }

    private func say(_ text: String) {
        lastSaid = text
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "fr-FR")
        u.rate = 0.5
        speech.speak(u)
    }
}

// MARK: - Ambiance sonore

@MainActor final class AmbientSound: ObservableObject {
    static let shared = AmbientSound()
    enum Kind: String, CaseIterable, Identifiable { case blanc = "Bruit blanc", rose = "Pluie douce", brun = "Roulement grave"; var id: String { rawValue } }
    @Published private(set) var playing: Kind?
    @Published var stopAt: Date?
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var timer: Task<Void, Never>?

    func play(_ kind: Kind, until: Date?) {
        stop()
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        var b0 = 0.0, b1 = 0.0, b2 = 0.0, brown = 0.0
        let k = kind
        let source = AVAudioSourceNode { _, _, frameCount, list -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            for frame in 0..<Int(frameCount) {
                let white = Double.random(in: -1...1)
                var v: Double
                switch k {
                case .blanc: v = white * 0.18
                case .rose:
                    b0 = 0.99765 * b0 + white * 0.0990460; b1 = 0.96300 * b1 + white * 0.2965164; b2 = 0.57000 * b2 + white * 1.0526913
                    v = (b0 + b1 + b2 + white * 0.1848) * 0.06
                case .brun:
                    brown = (brown + 0.02 * white) / 1.02
                    v = brown * 2.2
                }
                for buffer in buffers { buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = Float(v) }
            }
            return noErr
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try? engine.start()
        node = source; playing = kind; stopAt = until
        if let until {
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(1, until.timeIntervalSinceNow)))
                self?.stop()
            }
        }
    }
    func stop() {
        timer?.cancel(); timer = nil
        engine.stop()
        if let node { engine.detach(node) }
        node = nil; playing = nil; stopAt = nil
    }
}

struct OnboardExtrasSheet: View {
    let ticket: Ticket?
    @ObservedObject var guide = OnboardGuide.shared
    @ObservedObject var sound = AmbientSound.shared
    @State private var showWindow = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let ticket {
                    Section("Sommeil") {
                        SleepToggle(ticket: ticket)
                        Text("Notifications à 15, 10 puis 5 min de l’arrivée, relayées par vibrations sur l’Apple Watch, et rappel « as-tu bien tout pris ? ».")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Par la fenêtre") {
                    Button { showWindow = true } label: { Label("Vue fenêtre (caméra)", systemImage: "camera.viewfinder") }
                }
                Section("Guide sonore") {
                    Button { guide.toggle() } label: {
                        Label(guide.running ? "Arrêter le guide" : "Démarrer le guide (AirPods)", systemImage: guide.running ? "stop.circle" : "headphones")
                    }
                    Toggle("Anecdotes des villes traversées", isOn: $guide.anecdotes)
                    if let last = guide.lastSaid { Text(last).font(.caption).foregroundStyle(.secondary) }
                }
                Section("Ambiance sonore") {
                    ForEach(AmbientSound.Kind.allCases) { kind in
                        Button {
                            let end = ticket.map { $0.arrivalDate.addingTimeInterval(-5 * 60) }
                            sound.playing == kind ? sound.stop() : sound.play(kind, until: end)
                        } label: {
                            HStack {
                                Label(kind.rawValue, systemImage: "waveform")
                                Spacer()
                                if sound.playing == kind { Image(systemName: "speaker.wave.2.fill").foregroundStyle(plusGold) }
                            }
                        }
                    }
                    if let stopAt = sound.stopAt { Text("S’arrête à \(plusHHmm(stopAt)), 5 min avant l’arrivée.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("À bord").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } } }
            .fullScreenCover(isPresented: $showWindow) { WindowView() }
        }
    }
}

// MARK: - Vue fenêtre (caméra + boussole)

final class CameraPreview: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    let session = AVCaptureSession()
    func start() {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
        session.addInput(input)
        (layer as! AVCaptureVideoPreviewLayer).session = session
        (layer as! AVCaptureVideoPreviewLayer).videoGravity = .resizeAspectFill
        DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
    }
    func stop() { session.stopRunning() }
}

private struct CameraLayer: UIViewRepresentable {
    func makeUIView(context: Context) -> CameraPreview { let v = CameraPreview(); v.start(); return v }
    func updateUIView(_ uiView: CameraPreview, context: Context) {}
    static func dismantleUIView(_ uiView: CameraPreview, coordinator: ()) { uiView.stop() }
}

@MainActor final class WindowModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    struct Place: Identifiable { let id = UUID(); let name: String; let bearing: Double; let km: Double }
    @Published var heading: Double = 0
    @Published var places: [Place] = []
    private let manager = CLLocationManager()
    private var loadedAt: CLLocation?

    func start() {
        manager.delegate = self
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingHeading()
        manager.startUpdatingLocation()
    }
    func stop() { manager.stopUpdatingHeading(); manager.stopUpdatingLocation() }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let h = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in self.heading = h }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in await self.load(around: loc) }
    }
    private func load(around loc: CLLocation) async {
        if let lat = OnboardPortal.shared.latitude, let lon = OnboardPortal.shared.longitude, loadedAt == nil {
            loadedAt = CLLocation(latitude: lat, longitude: lon)
        }
        if let prev = loadedAt, loc.distance(from: prev) < 3000, !places.isEmpty { return }
        loadedAt = loc
        var found: [Place] = []
        for query in ["mairie", "château", "église", "lac", "viaduc"] {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            request.region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: 30_000, longitudinalMeters: 30_000)
            guard let items = try? await MKLocalSearch(request: request).start().mapItems else { continue }
            for item in items.prefix(6) {
                guard var name = item.name else { continue }
                if query == "mairie" { name = name.replacingOccurrences(of: "Mairie de ", with: "").replacingOccurrences(of: "Mairie d'", with: "").replacingOccurrences(of: "Mairie", with: "").trimmingCharacters(in: .whitespaces) }
                guard !name.isEmpty, !found.contains(where: { $0.name == name }) else { continue }
                let c = item.placemark.coordinate
                let km = CLLocation(latitude: c.latitude, longitude: c.longitude).distance(from: loc) / 1000
                found.append(Place(name: name, bearing: bearing(loc.coordinate, c), km: km))
            }
        }
        places = found.sorted { $0.km < $1.km }
    }
}

struct WindowView: View {
    @StateObject private var model = WindowModel()
    @Environment(\.dismiss) private var dismiss
    private let fov = 60.0
    var body: some View {
        GeometryReader { geo in
            ZStack {
                CameraLayer().ignoresSafeArea()
                ForEach(model.places) { place in
                    let rel = (place.bearing - model.heading + 540).truncatingRemainder(dividingBy: 360) - 180
                    if abs(rel) < fov / 2 {
                        VStack(spacing: 2) {
                            Text(place.name).font(.subheadline.weight(.semibold))
                            Text(String(format: "%.0f km", place.km)).font(.caption2)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .position(x: geo.size.width / 2 + rel / (fov / 2) * geo.size.width / 2,
                                  y: geo.size.height * (0.25 + min(0.5, place.km / 40)))
                    }
                }
                VStack {
                    HStack {
                        Text("Lève l’iPhone vers la vitre").font(.caption).padding(8).background(.ultraThinMaterial, in: Capsule())
                        Spacer()
                        Button { dismiss() } label: { Image(systemName: "xmark").font(.headline).padding(12).background(.ultraThinMaterial, in: Circle()) }
                    }.padding()
                    Spacer()
                }
            }
        }
        .foregroundStyle(.white)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }
}

// MARK: - « Je suis à bord » (raccourci, automatisation Concentration)

struct OnBoardIntent: AppIntent {
    static var title: LocalizedStringResource = "Je suis à bord"
    static var description = IntentDescription("Ouvre le suivi du trajet dans NextStop. Utilisable dans une automatisation de Raccourcis (par exemple pour activer un mode Concentration « Train »).")
    static var openAppWhenRun: Bool = true
    @MainActor func perform() async throws -> some IntentResult {
        if let url = URL(string: "ollivrail://onway") { RailStore.current?.handleDeepLink(url) }
        return .result()
    }
}

// MARK: - Badges et CO₂

enum TravelBadges {
    struct Badge: Identifiable { let id: String; let icon: String; let title: String; let detail: String; let earned: Bool }
    /// g CO2e per passenger-km (ADEME orders of magnitude): TGV, car alone, short-haul plane.
    static let co2 = (train: 2.4, car: 218.0, plane: 230.0)

    static func all(journal: [JournalEntry], history: [DelayHistory.Entry]) -> [Badge] {
        let km = journal.compactMap(\.km).reduce(0, +)
        let top = journal.compactMap(\.maxSpeed).max() ?? 0
        let night = journal.contains { Calendar.current.component(.hour, from: $0.departure) >= 21 || Calendar.current.component(.hour, from: $0.departure) < 6 }
        let trips = max(history.count, journal.count)
        let onTime = history.filter { !$0.cancelled && $0.arrivalDelay < 5 }.count
        return [
            Badge(id: "first", icon: "tram.fill", title: "Premier voyage", detail: "Un trajet enregistré", earned: trips >= 1),
            Badge(id: "ten", icon: "10.circle.fill", title: "Habitué", detail: "10 trajets", earned: trips >= 10),
            Badge(id: "fifty", icon: "star.circle.fill", title: "Grand voyageur", detail: "50 trajets", earned: trips >= 50),
            Badge(id: "1000km", icon: "point.topleft.down.to.point.bottomright.curvepath", title: "1 000 km", detail: "\(km) km parcourus", earned: km >= 1000),
            Badge(id: "10000km", icon: "globe.europe.africa.fill", title: "10 000 km", detail: "Le tour de l’Europe", earned: km >= 10000),
            Badge(id: "300", icon: "gauge.with.dots.needle.100percent", title: "300 km/h", detail: top > 0 ? "Record : \(top) km/h" : "Mesuré avec le Wi-Fi du train", earned: top >= 300),
            Badge(id: "night", icon: "moon.stars.fill", title: "Oiseau de nuit", detail: "Un départ après 21 h", earned: night),
            Badge(id: "punctual", icon: "clock.badge.checkmark.fill", title: "Ponctuel", detail: "10 trains à l’heure", earned: onTime >= 10),
        ]
    }
}

struct BadgesView: View {
    @State private var badges: [TravelBadges.Badge] = []
    @State private var km = 0
    var body: some View {
        List {
            Section("CO₂ évité") {
                let saved = Double(km) * (TravelBadges.co2.car - TravelBadges.co2.train) / 1000
                let savedPlane = Double(km) * (TravelBadges.co2.plane - TravelBadges.co2.train) / 1000
                VStack(alignment: .leading, spacing: 4) {
                    Text("≈ \(Int(saved)) kg de CO₂ évités par rapport à la voiture").font(.subheadline.weight(.semibold))
                    Text("≈ \(Int(savedPlane)) kg par rapport à l’avion, sur \(km) km (ordres de grandeur ADEME).").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Badges") {
                ForEach(badges) { b in
                    HStack(spacing: 12) {
                        Image(systemName: b.icon).font(.title3).frame(width: 34).foregroundStyle(b.earned ? plusGold : .secondary)
                        VStack(alignment: .leading) {
                            Text(b.title).font(.subheadline.weight(.semibold))
                            Text(b.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if b.earned { Image(systemName: "checkmark.seal.fill").foregroundStyle(plusGold) }
                    }.opacity(b.earned ? 1 : 0.5)
                }
            }
        }
        .navigationTitle("Badges et CO₂")
        .onAppear {
            let journal = TripJournal.all()
            km = journal.compactMap(\.km).reduce(0, +)
            badges = TravelBadges.all(journal: journal, history: DelayHistory.all())
        }
    }
}

// MARK: - Carte 3D de mes voyages, rejouable

struct Journey3DView: View {
    @State private var entries: [JournalEntry] = []
    @State private var coords: [String: CLLocationCoordinate2D] = [:]
    @State private var camera: MapCameraPosition = .automatic
    @State private var playing = false
    @State private var caption = ""

    var body: some View {
        Map(position: $camera) {
            ForEach(entries) { e in
                if e.track.count > 1 {
                    MapPolyline(coordinates: e.track.map { CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) }).stroke(plusGold, lineWidth: 4)
                } else if let a = coords[e.origin], let b = coords[e.destination] {
                    MapPolyline(coordinates: [a, b]).stroke(plusGold.opacity(0.8), lineWidth: 3)
                }
            }
        }
        .mapStyle(.hybrid(elevation: .realistic))
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if !caption.isEmpty { Text(caption).font(.subheadline.weight(.semibold)).padding(10).background(.ultraThinMaterial, in: Capsule()) }
                Button { Task { await replay() } } label: {
                    Label(playing ? "Lecture…" : "Rejouer mon année", systemImage: "play.fill").padding(.horizontal, 16).padding(.vertical, 10)
                        .background(plusGold, in: Capsule()).foregroundStyle(.black)
                }.disabled(playing || entries.isEmpty)
            }.padding(.bottom, 30)
        }
        .navigationTitle("Mes voyages en 3D").navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        let year = Calendar.current.component(.year, from: Date())
        entries = Array(TripJournal.all().filter { Calendar.current.component(.year, from: $0.departure) == year }.reversed())
        var cache = (UserDefaults.standard.dictionary(forKey: "nextstop.stationCoords") as? [String: [Double]]) ?? [:]
        for (k, v) in cache where v.count == 2 { coords[k] = CLLocationCoordinate2D(latitude: v[0], longitude: v[1]) }
        for name in Set(entries.flatMap { [$0.origin, $0.destination] }) where coords[name] == nil {
            if let c = try? await CLGeocoder().geocodeAddressString("Gare " + name).first?.location?.coordinate {
                coords[name] = c; cache[name] = [c.latitude, c.longitude]
            }
        }
        UserDefaults.standard.set(cache, forKey: "nextstop.stationCoords")
    }

    private func replay() async {
        playing = true
        defer { playing = false; caption = "" }
        for e in entries {
            guard let a = coords[e.origin], let b = coords[e.destination] else { continue }
            caption = "\(e.departure.formatted(.dateTime.day().month(.abbreviated))) · \(e.origin) → \(e.destination)"
            withAnimation(.easeInOut(duration: 1.5)) {
                camera = .camera(MapCamera(centerCoordinate: a, distance: 60_000, heading: bearing(a, b), pitch: 65))
            }
            try? await Task.sleep(for: .seconds(1.8))
            withAnimation(.easeInOut(duration: 3)) {
                camera = .camera(MapCamera(centerCoordinate: b, distance: 60_000, heading: bearing(a, b), pitch: 65))
            }
            try? await Task.sleep(for: .seconds(3.3))
        }
    }
}

// MARK: - Suivre le train d'un proche

struct FollowedTrain: Codable, Identifiable, Hashable { var id: String { number + "|" + date }; let number: String; let date: String; let label: String }

@MainActor enum FollowedTrains {
    private static let key = "nextstop.followedTrains"
    private static let stateKey = "nextstop.followedState"
    static func all() -> [FollowedTrain] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([FollowedTrain].self, from: data)) ?? []
    }
    static func save(_ list: [FollowedTrain]) {
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: key) }
    }
    /// Notifies delay changes and cancellations of followed trains (called with the trip loop).
    static func check() async {
        let today = railServiceDate(Date())
        var states = UserDefaults.standard.dictionary(forKey: stateKey) as? [String: Int] ?? [:]
        for t in all() where t.date >= today {
            guard let date = ISO8601DateFormatter().date(from: t.date + "T12:00:00Z"),
                  let live = try? await LiveRailService.trainDisruptions(number: t.number, date: date) else { continue }
            let delay = live.summary.isCancelled ? -1 : Int((live.summary.maxDelayMin ?? 0).rounded())
            let old = states[t.id] ?? 0
            guard delay != old, abs(delay - old) >= 5 || delay == -1 else { continue }
            states[t.id] = delay
            let content = UNMutableNotificationContent()
            content.title = "Train suivi \(t.number)" + (t.label.isEmpty ? "" : " · \(t.label)")
            content.body = delay == -1 ? "Le train est supprimé." : (delay > 0 ? "Retard de \(delay) min." : "Le train est de nouveau à l’heure.")
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.followed." + t.id, content: content, trigger: nil))
        }
        UserDefaults.standard.set(states, forKey: stateKey)
    }
}

struct FollowedTrainsView: View {
    @State private var list = FollowedTrains.all()
    @State private var number = ""
    @State private var label = ""
    @State private var date = Date()
    @State private var status: [String: String] = [:]
    var body: some View {
        List {
            Section("Ajouter") {
                TextField("Numéro du train (ex. 6206)", text: $number).keyboardType(.numberPad)
                TextField("Pour qui ? (facultatif)", text: $label)
                DatePicker("Date", selection: $date, displayedComponents: .date)
                Button("Suivre ce train") {
                    let n = number.filter(\.isNumber)
                    guard !n.isEmpty else { return }
                    list.append(FollowedTrain(number: n, date: railServiceDate(date), label: label))
                    FollowedTrains.save(list); number = ""; label = ""
                    Task { await refresh() }
                }
            }
            Section("Trains suivis") {
                if list.isEmpty { Text("Aucun train suivi.").foregroundStyle(.secondary) }
                ForEach(list) { t in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Train \(t.number)" + (t.label.isEmpty ? "" : " · \(t.label)")).font(.subheadline.weight(.semibold))
                        Text(t.date + (status[t.id].map { " · " + $0 } ?? "")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onDelete { list.remove(atOffsets: $0); FollowedTrains.save(list) }
            }
        }
        .navigationTitle("Suivre un train")
        .task { await refresh() }
    }
    private func refresh() async {
        for t in list {
            guard let d = ISO8601DateFormatter().date(from: t.date + "T12:00:00Z"),
                  let live = try? await LiveRailService.trainDisruptions(number: t.number, date: d) else { status[t.id] = "état indisponible"; continue }
            status[t.id] = live.summary.isCancelled ? "supprimé" : ((live.summary.maxDelayMin ?? 0) > 0 ? "retard \(Int(live.summary.maxDelayMin ?? 0)) min" : "à l’heure")
        }
    }
}

// MARK: - Scanner un billet papier

struct CameraCapture: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraCapture
        init(_ parent: CameraCapture) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

// MARK: - Mode « Je dors » et objets oubliés

@MainActor enum SleepMode {
    private static let key = "nextstop.sleepTrips"
    static var lostItemReminder: Bool { UserDefaults.standard.object(forKey: "nextstop.lostItems") as? Bool ?? true }
    static func isOn(_ id: String) -> Bool { (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(id) }
    static func set(_ id: String, _ on: Bool) {
        var all = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        if on { all.insert(id) } else {
            all.remove(id)
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [15, 10, 5].map { "nextstop.sleep.\(id).\($0)" })
        }
        UserDefaults.standard.set(Array(all), forKey: key)
    }

    /// Re-planned at each update with the latest arrival time: gentle at -15 min,
    /// (silent when the Apple Watch has armed its haptic alarm),
    /// firmer at -10, then « réveille-toi » at -5 (relayed with taps on the Apple Watch),
    /// and at arrival « as-tu bien tout pris ? ».
    static func plan(ticket: Ticket, arrival: Date, now: Date) {
        let center = UNUserNotificationCenter.current()
        if isOn(ticket.id) {
            let steps: [(Int, String, String)] = [
                (15, "🌙 Arrivée dans 15 min", "Tu arrives à \(ticket.destination) à \(plusHHmm(arrival)). Commence à te réveiller en douceur."),
                (10, "⏰ Arrivée dans 10 min", "Range tes affaires : arrivée à \(plusHHmm(arrival))."),
                (5, "🚨 Réveille-toi, arrivée dans 5 min", "Prochain arrêt : \(ticket.destination). Vérifie tes affaires.")]
            for (minutes, title, body) in steps {
                let fire = arrival.addingTimeInterval(-Double(minutes) * 60)
                guard fire > now.addingTimeInterval(5) else { continue }
                let c = UNMutableNotificationContent()
                c.title = title; c.body = body
                // Apple Watch alarm armed: silent on the iPhone, the watch wakes with taps only.
                let watch = WatchSync.watchAlarmArmed(for: arrival)
                c.sound = watch ? nil : (minutes == 5 ? .defaultCritical : .default)
                c.interruptionLevel = .timeSensitive
                c.userInfo = ["ticketID": ticket.id]
                center.add(UNNotificationRequest(identifier: "nextstop.sleep.\(ticket.id).\(minutes)", content: c,
                                                 trigger: UNTimeIntervalNotificationTrigger(timeInterval: fire.timeIntervalSince(now), repeats: false)))
            }
        }
        if lostItemReminder, arrival > now.addingTimeInterval(5) {
            let c = UNMutableNotificationContent()
            c.title = "🎒 As-tu bien tout pris ?"
            let place = [ticket.coach.isEmpty ? nil : "voiture \(ticket.coach)", ticket.seat.isEmpty ? nil : "place \(ticket.seat)"].compactMap { $0 }.joined(separator: ", ")
            c.body = (place.isEmpty ? "" : "Tu étais en \(place). ") + "Téléphone, sac, veste, chargeur… Un oubli ? Le billet propose de déclarer la perte."
            c.sound = .default
            c.userInfo = ["ticketID": ticket.id]
            center.add(UNNotificationRequest(identifier: "nextstop.lost.\(ticket.id)", content: c,
                                             trigger: UNTimeIntervalNotificationTrigger(timeInterval: arrival.timeIntervalSince(now), repeats: false)))
        }
    }
}

struct SleepToggle: View {
    let ticket: Ticket
    @State private var on = false
    var body: some View {
        Toggle(isOn: Binding(get: { on }, set: { on = $0; SleepMode.set(ticket.id, $0); TrainLiveActivityManager.refresh(with: []) })) {
            Label("Je dors : réveil progressif", systemImage: "bed.double.fill")
        }
        .onAppear { on = SleepMode.isOn(ticket.id) }
    }
}

// MARK: - Gare d'arrivée : transports, taxis, vélos

struct ArrivalStationCard: View {
    let ticket: Ticket
    struct Spot: Identifiable { let id = UUID(); let name: String; let meters: Int }
    @State private var station: CLLocationCoordinate2D?
    @State private var transit: [Spot] = []
    @State private var taxis: [Spot] = []
    @State private var bikes: [Spot] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("À l’arrivée · \(ticket.destination)", systemImage: "figure.walk.arrival").font(.subheadline.weight(.semibold)).foregroundStyle(plusGold)
            section("Transports en commun", "tram.fill", transit)
            section("Taxis", "car.fill", taxis)
            section("Vélos", "bicycle", bikes)
            if transit.isEmpty && taxis.isEmpty && bikes.isEmpty {
                Text(station == nil ? "Recherche autour de la gare…" : "Rien trouvé autour de la gare.").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                if let station {
                    Button {
                        if let url = URL(string: "maps://?saddr=\(station.latitude),\(station.longitude)&dirflg=r") { UIApplication.shared.open(url) }
                    } label: { Label("Itinéraire depuis la gare", systemImage: "map") }
                }
                Link(destination: URL(string: "https://m.uber.com/ul/?action=setPickup&pickup=my_location")!) { Label("VTC", systemImage: "car.side") }
            }.font(.caption.weight(.semibold))
            Text("Horaires des bus et métros : dans Plans, en touchant l’arrêt.").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
        .task(id: ticket.id) { await load() }
    }

    @ViewBuilder private func section(_ title: String, _ icon: String, _ spots: [Spot]) -> some View {
        if !spots.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: icon).font(.caption.weight(.semibold))
                ForEach(spots.prefix(4)) { s in
                    Text("\(s.name) · \(s.meters) m").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func load() async {
        guard let c = await LeaveReminder.coordinate(of: ticket.destination) else { return }
        station = c
        let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
        func spots(_ items: [MKMapItem]) -> [Spot] {
            items.compactMap { item in
                guard let name = item.name else { return nil }
                let p = item.placemark.coordinate
                let d = Int(CLLocation(latitude: p.latitude, longitude: p.longitude).distance(from: here))
                return d < 900 ? Spot(name: name, meters: d) : nil
            }.sorted { $0.meters < $1.meters }
        }
        let poi = MKLocalPointsOfInterestRequest(center: c, radius: 700)
        poi.pointOfInterestFilter = MKPointOfInterestFilter(including: [.publicTransport])
        if let items = try? await MKLocalSearch(request: poi).start().mapItems {
            transit = spots(items).filter { !$0.name.localizedCaseInsensitiveContains(ticket.destination) }
        }
        for (query, assign) in [("taxi", 0), ("location vélo", 1)] {
            let r = MKLocalSearch.Request()
            r.naturalLanguageQuery = query
            r.region = MKCoordinateRegion(center: c, latitudinalMeters: 1600, longitudinalMeters: 1600)
            let found = spots((try? await MKLocalSearch(request: r).start().mapItems) ?? [])
            if assign == 0 { taxis = found } else { bikes = found }
        }
    }
}

// MARK: - Météo du trajet

enum RouteWeather {
    struct Point: Identifiable { let id = UUID(); let name: String; let time: Date; let rain: Double; let snow: Double; let gust: Double }
    /// Forecast at ~5 points of the leg, at the time the train passes there (Open-Meteo, no key).
    static func forecast(_ points: [LegPoint]) async -> [Point] {
        let timed = points.filter { $0.time != nil }
        guard timed.count > 1 else { return [] }
        let step = max(1, timed.count / 5)
        var picked = stride(from: 0, to: timed.count, by: step).map { timed[$0] }
        if let last = timed.last, picked.last?.name != last.name { picked.append(last) }
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [.init(name: "latitude", value: picked.map { String(format: "%.3f", $0.coordinate.latitude) }.joined(separator: ",")),
                        .init(name: "longitude", value: picked.map { String(format: "%.3f", $0.coordinate.longitude) }.joined(separator: ",")),
                        .init(name: "hourly", value: "precipitation,snowfall,wind_gusts_10m"),
                        .init(name: "timezone", value: "UTC"), .init(name: "forecast_days", value: "3")]
        guard let url = c.url, let result = try? await URLSession.shared.data(from: url),
              let raw = try? JSONSerialization.jsonObject(with: result.0) else { return [] }
        let list = (raw as? [[String: Any]]) ?? ((raw as? [String: Any]).map { [$0] } ?? [])
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd'T'HH:mm"; f.timeZone = TimeZone(identifier: "UTC")
        var out: [Point] = []
        for (p, loc) in zip(picked, list) {
            guard let time = p.time, let hourly = loc["hourly"] as? [String: Any],
                  let times = hourly["time"] as? [String] else { continue }
            let dates = times.compactMap { f.date(from: $0) }
            guard let i = dates.indices.min(by: { abs(dates[$0].timeIntervalSince(time)) < abs(dates[$1].timeIntervalSince(time)) }),
                  abs(dates[i].timeIntervalSince(time)) < 5400 else { continue }
            func v(_ k: String) -> Double { ((hourly[k] as? [Any])?[i] as? Double) ?? 0 }
            out.append(Point(name: p.name, time: time, rain: v("precipitation"), snow: v("snowfall"), gust: v("wind_gusts_10m")))
        }
        return out
    }
    static func isSevere(_ p: Point) -> Bool { p.snow >= 0.5 || p.rain >= 4 || p.gust >= 80 }
}

struct RouteWeatherCard: View {
    let points: [LegPoint]
    @State private var forecast: [RouteWeather.Point] = []
    @State private var loaded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Météo le long du trajet", systemImage: "cloud.sun.rain.fill").font(.subheadline.weight(.semibold)).foregroundStyle(plusGold)
            if forecast.isEmpty {
                Text(loaded ? "Prévision disponible jusqu’à 3 jours avant le départ." : "Chargement…").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(forecast) { p in
                HStack {
                    Text(plusHHmm(p.time)).font(.caption.weight(.semibold)).monospacedDigit().frame(width: 44, alignment: .leading)
                    Text(p.name).font(.caption).lineLimit(1)
                    Spacer()
                    Image(systemName: p.snow > 0.1 ? "cloud.snow.fill" : (p.rain > 0.2 ? "cloud.rain.fill" : (p.gust >= 60 ? "wind" : "sun.max.fill")))
                        .foregroundStyle(RouteWeather.isSevere(p) ? .orange : .secondary)
                    Text(p.snow > 0.1 ? String(format: "%.1f cm", p.snow) : (p.rain > 0.2 ? String(format: "%.1f mm", p.rain) : (p.gust >= 60 ? "\(Int(p.gust)) km/h" : "sec")))
                        .font(.caption).monospacedDigit().frame(width: 62, alignment: .trailing)
                }
            }
            if forecast.contains(where: RouteWeather.isSevere) {
                Text("⚠️ Intempéries possibles sur la ligne : risque de retard.").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
        .task { forecast = await RouteWeather.forecast(points); loaded = true }
    }
}

@MainActor enum WeatherWatch {
    private static let key = "nextstop.weatherAlerts"
    private static var lastCheck = Date.distantPast
    /// Trips in the next 24 h: one alert if snow, heavy rain or strong wind is forecast on the line.
    static func check(_ tickets: [Ticket], now: Date) async {
        guard now.timeIntervalSince(lastCheck) > 3 * 3600 else { return }
        lastCheck = now
        var sent = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        for t in tickets where t.departure > now.timeIntervalSince1970 && t.departure < now.timeIntervalSince1970 + 24 * 3600 && !sent.contains(t.id) {
            guard let schedule = try? await RailAPI.train(t.trainNumber, date: railServiceDate(t.departureDate)) else { continue }
            let severe = await RouteWeather.forecast(legPoints(t, schedule: schedule)).filter(RouteWeather.isSevere)
            guard let worst = severe.first else { continue }
            sent.insert(t.id)
            let c = UNMutableNotificationContent()
            c.title = "🌨️ Intempéries sur ton trajet"
            c.body = "Train \(t.trainNumber) : " + (worst.snow >= 0.5 ? "neige" : (worst.rain >= 4 ? "fortes pluies" : "vent fort")) + " prévu vers \(worst.name) à \(plusHHmm(worst.time)). Risque de retard."
            c.userInfo = ["ticketID": t.id]
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.weather." + t.id, content: c, trigger: nil))
        }
        UserDefaults.standard.set(Array(sent.suffix(200)), forKey: key)
    }
}

// MARK: - Notes de voyage

@MainActor enum TripNotes {
    private static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("nextstop-notes", isDirectory: true)
    }
    static func text(_ id: String) -> String { (try? String(contentsOf: dir.appendingPathComponent(safe(id) + ".txt"), encoding: .utf8)) ?? "" }
    static func photo(_ id: String) -> UIImage? { (try? Data(contentsOf: dir.appendingPathComponent(safe(id) + ".jpg"))).flatMap { UIImage(data: $0) } }
    static func save(_ id: String, text: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? text.write(to: dir.appendingPathComponent(safe(id) + ".txt"), atomically: true, encoding: .utf8)
    }
    static func save(_ id: String, photo: UIImage?) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(safe(id) + ".jpg")
        if let photo, let data = photo.jpegData(compressionQuality: 0.8) { try? data.write(to: url) } else { try? FileManager.default.removeItem(at: url) }
    }
    private static func safe(_ id: String) -> String { String(id.map { $0.isLetter || $0.isNumber ? $0 : "_" }.prefix(120)) }
}

struct TripNotesCard: View {
    let id: String
    @State private var text = ""
    @State private var photo: UIImage?
    @State private var picking = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Notes de voyage", systemImage: "note.text").font(.subheadline.weight(.semibold)).foregroundStyle(plusGold)
            TextField("Une note sur ce trajet…", text: $text, axis: .vertical)
                .lineLimit(2...6).font(.subheadline)
                .onChange(of: text) { _, value in TripNotes.save(id, text: value) }
            if let photo {
                Image(uiImage: photo).resizable().scaledToFill().frame(maxWidth: .infinity).frame(height: 180).clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(alignment: .topTrailing) {
                        Button { self.photo = nil; TripNotes.save(id, photo: nil) } label: {
                            Image(systemName: "xmark.circle.fill").font(.title3).padding(6)
                        }.foregroundStyle(.white)
                    }
            }
            Button { picking = true } label: { Label(photo == nil ? "Ajouter une photo" : "Changer la photo", systemImage: "camera") }
                .font(.caption.weight(.semibold))
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
        .onAppear { text = TripNotes.text(id); photo = TripNotes.photo(id) }
        .fullScreenCover(isPresented: $picking) {
            CameraCapture { image in photo = image; TripNotes.save(id, photo: image) }.ignoresSafeArea()
        }
    }
}
