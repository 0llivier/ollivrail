import SwiftUI
import MapKit
import CoreLocation

private let pGold = Color(red: 0.90, green: 0.76, blue: 0.48)

// MARK: - Réseau parcouru (données communes au passeport et à la carte)

struct TravelledLeg: Identifiable {
    var id: String
    var train: String
    var date: Date
    var carrier: String
    var origin: String
    var destination: String
    var coordinates: [CLLocationCoordinate2D]
    var stations: [String]
}

struct VisitedStation: Identifiable {
    var id: String { name }
    var name: String
    var coordinate: CLLocationCoordinate2D
    var firstVisit: Date
    var visits: Int
    var region: String?
}

@MainActor final class TravelledNetwork: ObservableObject {
    static let shared = TravelledNetwork()
    @Published private(set) var legs: [TravelledLeg] = []
    @Published private(set) var stations: [VisitedStation] = []
    @Published private(set) var loading = false
    private var loadedSignature = ""
    private let regionKey = "nextstop.stationRegions"

    static func carrier(_ t: Ticket) -> String {
        let l = (t.trainLabel + " " + t.fareName).uppercased()
        if l.contains("OUIGO") { return "OUIGO" }
        if l.contains("LYRIA") { return "TGV Lyria" }
        if l.contains("INTERCIT") { return "Intercités" }
        if l.contains("TER") { return "TER" }
        if l.contains("EUROSTAR") { return "Eurostar" }
        return "TGV INOUI"
    }

    /// Past trips (most recent 200): stops of each leg from the timetable (offline cache when possible).
    func load(_ tickets: [Ticket]) async {
        let now = Date().timeIntervalSince1970
        let past = tickets.filter { $0.arrival < now && !$0.trainNumber.isEmpty }
            .sorted { $0.departure > $1.departure }.prefix(200)
        let sig = past.map(\.id).joined()
        guard sig != loadedSignature, !loading else { return }
        loading = true; defer { loading = false }
        var out: [TravelledLeg] = []
        var visited: [String: VisitedStation] = [:]
        for t in past {
            guard let schedule = try? await RailAPI.train(t.trainNumber, date: railServiceDate(t.departureDate)) else { continue }
            let pts = legPoints(t, schedule: schedule)
            guard pts.count >= 2 else { continue }
            out.append(TravelledLeg(id: t.id, train: t.trainNumber, date: t.departureDate, carrier: Self.carrier(t),
                                    origin: t.origin, destination: t.destination, coordinates: pts.map(\.coordinate), stations: pts.map(\.name)))
            // Stamps: the stations where the traveller got on or off.
            for p in [pts.first!, pts.last!] {
                if var v = visited[p.name] {
                    v.visits += 1; v.firstVisit = min(v.firstVisit, t.departureDate); visited[p.name] = v
                } else {
                    visited[p.name] = VisitedStation(name: p.name, coordinate: p.coordinate, firstVisit: t.departureDate, visits: 1)
                }
            }
        }
        legs = out
        var cache = UserDefaults.standard.dictionary(forKey: regionKey) as? [String: String] ?? [:]
        var list = Array(visited.values).sorted { $0.firstVisit < $1.firstVisit }
        for i in list.indices { list[i].region = cache[list[i].name] }
        stations = list
        loadedSignature = sig
        // Regions, slowly (geocoder limits), cached for next time.
        let geocoder = CLGeocoder()
        for i in list.indices where list[i].region == nil {
            let c = list[i].coordinate
            if let region = try? await geocoder.reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)).first?.administrativeArea {
                cache[list[i].name] = region
                list[i].region = region
                stations = list
                UserDefaults.standard.set(cache, forKey: regionKey)
            }
            try? await Task.sleep(nanoseconds: 1_300_000_000)
        }
    }
}

// MARK: - Passeport ferroviaire

struct Milestone: Identifiable {
    var id: String
    var title: String
    var detail: String
    var done: Bool
    var icon: String
}

struct PassportView: View {
    @EnvironmentObject var store: RailStore
    @ObservedObject private var net = TravelledNetwork.shared
    @State private var selected: VisitedStation?

    private var milestones: [Milestone] {
        let n = net.stations.count
        let regions = Set(net.stations.compactMap(\.region)).count
        let km = TripJournal.all().compactMap(\.km).reduce(0, +)
        let carriers = Set(net.legs.map(\.carrier)).count
        let longest = TripJournal.all().compactMap(\.km).max() ?? 0
        let night = net.legs.contains { Calendar.current.component(.hour, from: $0.date) >= 21 || Calendar.current.component(.hour, from: $0.date) < 6 }
        return [
            Milestone(id: "first", title: "Premier tampon", detail: "Une gare visitée", done: n >= 1, icon: "seal"),
            Milestone(id: "10", title: "Globe-trotteur", detail: "10 gares différentes (\(min(n, 10))/10)", done: n >= 10, icon: "10.circle"),
            Milestone(id: "25", title: "Grand Voyageur", detail: "25 gares différentes (\(min(n, 25))/25)", done: n >= 25, icon: "25.circle"),
            Milestone(id: "regions", title: "Tour de France", detail: "5 régions (\(min(regions, 5))/5)", done: regions >= 5, icon: "map"),
            Milestone(id: "km", title: "10 000 km", detail: "\(min(km, 10_000).formatted()) km suivis", done: km >= 10_000, icon: "point.topleft.down.to.point.bottomright.curvepath"),
            Milestone(id: "long", title: "Long courrier", detail: "Un trajet de plus de 700 km", done: longest >= 700, icon: "arrow.left.and.right.circle"),
            Milestone(id: "carriers", title: "Éclectique", detail: "3 types de trains (\(min(carriers, 3))/3)", done: carriers >= 3, icon: "tram.circle"),
            Milestone(id: "night", title: "Oiseau de nuit", detail: "Un départ entre 21 h et 6 h", done: night, icon: "moon.stars"),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading) {
                        Text("PASSEPORT FERROVIAIRE").font(.caption.weight(.bold)).tracking(2).foregroundStyle(pGold)
                        Text("\(net.stations.count) gare\(net.stations.count > 1 ? "s" : "") tamponnée\(net.stations.count > 1 ? "s" : "")")
                            .font(.system(size: 26, weight: .semibold, design: .serif))
                    }
                    Spacer()
                    if net.loading { ProgressView() }
                }
                NavigationLink { LivingMapView() } label: {
                    Label("Voir le réseau parcouru sur la carte", systemImage: "map.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).tint(pGold).foregroundStyle(.black)
                Text("Étapes").font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                    ForEach(milestones) { m in
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: m.done ? m.icon + ".fill" : m.icon).font(.title2).foregroundStyle(m.done ? pGold : .secondary)
                            Text(m.title).font(.subheadline.bold())
                            Text(m.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 14))
                        .opacity(m.done ? 1 : 0.6)
                    }
                }
                Text("Tampons").font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 14)], spacing: 14) {
                    ForEach(net.stations) { s in
                        Button { selected = s } label: { StationStamp(station: s) }.buttonStyle(.plain)
                    }
                }
                if net.stations.isEmpty && !net.loading {
                    Text("Tes gares apparaîtront ici après tes premiers trajets.").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(18)
        }
        .navigationTitle("Passeport")
        .task { await net.load(store.tickets) }
        .sheet(item: $selected) { s in
            VStack(spacing: 16) {
                StationStamp(station: s).scaleEffect(1.8).padding(40)
                Text(s.name).font(.title3.bold())
                Text("Première visite le \(s.firstVisit.formatted(date: .long, time: .omitted))").font(.subheadline)
                Text("\(s.visits) passage\(s.visits > 1 ? "s" : "")" + (s.region.map { " · \($0)" } ?? "")).font(.subheadline).foregroundStyle(.secondary)
            }.presentationDetents([.medium])
        }
    }
}

/// A round ink stamp drawn from the station's name: colour and pattern vary per station.
struct StationStamp: View {
    let station: VisitedStation
    private var hue: Double {
        let h = station.name.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value }
        return Double(h % 360) / 360
    }
    private var short: String {
        let words = station.name.replacingOccurrences(of: "-", with: " ").split(separator: " ").filter { $0.count > 2 }
        return String(words.first ?? Substring(station.name)).uppercased()
    }
    private var year: String { String(Calendar.current.component(.year, from: station.firstVisit)) }
    var body: some View {
        let ink = Color(hue: hue, saturation: 0.55, brightness: 0.85)
        ZStack {
            Circle().stroke(ink, lineWidth: 3)
            Circle().stroke(ink, style: StrokeStyle(lineWidth: 1, dash: [3, 3])).padding(6)
            ForEach(0..<12, id: \.self) { i in
                Capsule().fill(ink.opacity(0.5)).frame(width: 2, height: 6)
                    .offset(y: -40).rotationEffect(.degrees(Double(i) * 30))
            }
            VStack(spacing: 2) {
                Image(systemName: ["tram.fill", "train.side.front.car", "building.columns.fill", "mountain.2.fill", "water.waves"][Int(hue * 5) % 5])
                    .font(.system(size: 18)).foregroundStyle(ink)
                Text(short).font(.system(size: 11, weight: .heavy, design: .serif)).lineLimit(1).minimumScaleFactor(0.5)
                    .foregroundStyle(ink).padding(.horizontal, 10)
                Text(year).font(.system(size: 9, weight: .bold)).foregroundStyle(ink.opacity(0.8))
            }
        }
        .frame(width: 96, height: 96)
        .rotationEffect(.degrees((hue - 0.5) * 16))
        .accessibilityLabel("Tampon \(station.name), \(year)")
    }
}

// MARK: - Carte vivante des voyages

struct LivingMapView: View {
    @EnvironmentObject var store: RailStore
    @ObservedObject private var net = TravelledNetwork.shared
    @State private var year = 0          // 0 = toutes
    @State private var carrier = ""      // "" = tous
    @State private var region = ""       // "" = toutes
    @State private var glow = false

    private var years: [Int] { Array(Set(net.legs.map { Calendar.current.component(.year, from: $0.date) })).sorted(by: >) }
    private var carriers: [String] { Array(Set(net.legs.map(\.carrier))).sorted() }
    private var regions: [String] { Array(Set(net.stations.compactMap(\.region))).sorted() }
    private var regionOf: [String: String] { Dictionary(net.stations.compactMap { s in s.region.map { (s.name, $0) } }, uniquingKeysWith: { a, _ in a }) }
    private var shown: [TravelledLeg] {
        net.legs.filter { leg in
            (year == 0 || Calendar.current.component(.year, from: leg.date) == year) &&
            (carrier.isEmpty || leg.carrier == carrier) &&
            (region.isEmpty || regionOf[leg.origin] == region || regionOf[leg.destination] == region ||
             leg.stations.contains { regionOf[$0] == region })
        }
    }

    var body: some View {
        let legs = shown
        ZStack(alignment: .bottom) {
            Map {
                ForEach(legs) { leg in
                    MapPolyline(coordinates: leg.coordinates).stroke(pGold.opacity(glow ? 0.35 : 0.15), lineWidth: 10)
                    MapPolyline(coordinates: leg.coordinates).stroke(pGold, lineWidth: 2.5)
                }
                ForEach(net.stations.filter { s in legs.contains { $0.origin == s.name || $0.destination == s.name || $0.stations.first == s.name || $0.stations.last == s.name } }) { s in
                    Annotation(s.name, coordinate: s.coordinate) {
                        Circle().fill(.white).frame(width: 7, height: 7).shadow(color: pGold, radius: glow ? 6 : 2)
                    }
                }
            }
            .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
            .preferredColorScheme(.dark)
            VStack(spacing: 8) {
                HStack {
                    Menu {
                        Button("Toutes les années") { year = 0 }
                        ForEach(years, id: \.self) { y in Button(String(y)) { year = y } }
                    } label: { chip(year == 0 ? "Années" : String(year)) }
                    Menu {
                        Button("Tous les trains") { carrier = "" }
                        ForEach(carriers, id: \.self) { c in Button(c) { carrier = c } }
                    } label: { chip(carrier.isEmpty ? "Transporteurs" : carrier) }
                    Menu {
                        Button("Toutes les régions") { region = "" }
                        ForEach(regions, id: \.self) { r in Button(r) { region = r } }
                    } label: { chip(region.isEmpty ? "Régions" : region) }
                }
                Text("\(legs.count) trajet\(legs.count > 1 ? "s" : "") · \(Set(legs.flatMap { [$0.origin, $0.destination] }).count) gares")
                    .font(.caption.bold()).padding(.horizontal, 10).padding(.vertical, 4).background(.black.opacity(0.6), in: Capsule())
            }
            .padding(.bottom, 16)
        }
        .navigationTitle("Carte de mes voyages")
        .navigationBarTitleDisplayMode(.inline)
        .task { await net.load(store.tickets) }
        .onAppear { withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { glow = true } }
    }

    private func chip(_ text: String) -> some View {
        Text(text).font(.caption.bold()).lineLimit(1).padding(.horizontal, 12).padding(.vertical, 7)
            .background(.black.opacity(0.7), in: Capsule()).overlay(Capsule().stroke(pGold.opacity(0.6)))
            .foregroundStyle(pGold)
    }
}
