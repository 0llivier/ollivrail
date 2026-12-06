import SwiftUI
import MapKit
import CoreLocation

private let momentGold = Color(red: 0.90, green: 0.76, blue: 0.48)
private func momentHHmm(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
    f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
    return f.string(from: date)
}

// MARK: - Accueil qui s'adapte au moment (et écran déplié du Duo)

/// Before departure: ticket, countdown and when to leave. On board: next stop,
/// progress and connection. After arrival: the trip journal and the last mile.
/// Unfolded (wide screen): ticket and countdown on the left, map and trip on the right.
struct MomentCard: View {
    @EnvironmentObject var store: RailStore
    enum Phase { case before, onboard, after }
    @State private var width: CGFloat = 0
    @State private var live: TrainActivityAttributes.ContentState?
    @State private var schedule: TrainSchedule?
    @State private var leaveAt: Date?
    @State private var travelMinutes: Int?
    @State private var connection: Connections.Status?
    @State private var loadedFor = ""

    private func pick(_ now: Date) -> (Ticket, Phase)? {
        let t = now.timeIntervalSince1970
        let list = store.tickets.filter { !$0.trainNumber.isEmpty }
        if let on = list.filter({ $0.departure <= t && $0.arrival + 15 * 60 >= t }).max(by: { $0.departure < $1.departure }) { return (on, .onboard) }
        if let next = list.filter({ $0.departure > t && $0.departure <= t + 24 * 3600 }).min(by: { $0.departure < $1.departure }) { return (next, .before) }
        if let done = list.filter({ $0.arrival < t && $0.arrival > t - 3 * 3600 }).max(by: { $0.arrival < $1.arrival }) { return (done, .after) }
        return nil
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if let picked = pick(context.date) {
                let ticket = picked.0, phase = picked.1
                let wide = width >= 640
                Group {
                    if wide {
                        HStack(alignment: .top, spacing: 16) {
                            ticketPane(ticket, phase: phase, now: context.date, showCode: phase != .after).frame(maxWidth: .infinity)
                            VStack(spacing: 12) {
                                mapPane(ticket, now: context.date).frame(height: 260)
                                infoPane(ticket, phase: phase, now: context.date)
                            }.frame(maxWidth: .infinity)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            ticketPane(ticket, phase: phase, now: context.date, showCode: false)
                            infoPane(ticket, phase: phase, now: context.date)
                        }
                    }
                }
                .padding(16)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 20))
                .task(id: ticket.id + "\(phase)") { await load(ticket, phase: phase) }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    // Left: the ticket itself.
    @ViewBuilder private func ticketPane(_ t: Ticket, phase: Phase, now: Date, showCode: Bool) -> some View {
        let dep = live?.realDeparture ?? t.departureDate
        let arr = t.arrivalDate.addingTimeInterval(Double(live?.delayMinutes ?? 0) * 60)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(phase == .before ? "Prochain train" : (phase == .onboard ? "À bord" : "Trajet terminé"))
                    .font(.caption.weight(.semibold)).foregroundStyle(momentGold)
                Spacer()
                Text(t.trainLabel.isEmpty ? t.trainNumber : t.trainLabel).font(.caption).foregroundStyle(.secondary)
            }
            Text("\(t.origin) → \(t.destination)").font(.headline).lineLimit(2)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(momentHHmm(phase == .before ? dep : arr)).font(.system(size: 34, weight: .bold)).monospacedDigit()
                if phase == .before, let voie = live?.platform {
                    Text("Voie \(voie)").font(.subheadline.bold()).foregroundStyle(.black)
                        .padding(.horizontal, 8).padding(.vertical, 2).background(momentGold, in: RoundedRectangle(cornerRadius: 6))
                }
                if let d = live, max(d.departureDelayMinutes, d.delayMinutes) > 0 {
                    Text("+\(phase == .before ? d.departureDelayMinutes : d.delayMinutes) min").font(.subheadline.bold()).foregroundStyle(.orange)
                }
            }
            if phase == .before {
                Text("Départ \(dep.formatted(.relative(presentation: .named).locale(Locale(identifier: "fr_FR"))))")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else if phase == .onboard {
                Text("Arrivée \(arr.formatted(.relative(presentation: .named).locale(Locale(identifier: "fr_FR"))))")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if !t.coach.isEmpty || !t.seat.isEmpty {
                Text([t.coach.isEmpty ? nil : "Voiture \(t.coach)", t.seat.isEmpty ? nil : "place \(t.seat)"].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
            }
            if showCode, let image = code(t) {
                Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                    .padding(10).background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: 320)
                    .codeGuarded()
            } else if phase != .after, t.hasBarcode, let url = URL(string: "ollivrail://ticket") {
                Link(destination: url) { Label("Afficher mon billet", systemImage: "qrcode") }.font(.subheadline.bold()).tint(momentGold)
            }
        }
    }

    // Right (wide) : the line and the estimated position.
    @ViewBuilder private func mapPane(_ t: Ticket, now: Date) -> some View {
        let points = legPoints(t, schedule: schedule)
        let estimate = OfflinePack.estimate(t, schedule: schedule, now: now)
        Map {
            if points.count >= 2 {
                MapPolyline(coordinates: points.map(\.coordinate)).stroke(momentGold, lineWidth: 4)
            }
            ForEach(points.indices, id: \.self) { i in
                Annotation("", coordinate: points[i].coordinate) {
                    Circle().fill(.black).frame(width: 8, height: 8).overlay(Circle().stroke(momentGold, lineWidth: 2))
                }
            }
            if let e = estimate, e.ratio > 0, e.ratio < 1 {
                Annotation("Train", coordinate: e.coordinate) {
                    Image(systemName: "tram.fill").padding(6).background(momentGold, in: Circle()).foregroundStyle(.black)
                }
            }
        }
        .mapStyle(.standard(pointsOfInterest: .excludingAll))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private func infoPane(_ t: Ticket, phase: Phase, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch phase {
            case .before:
                if let leaveAt {
                    row("figure.walk.departure", leaveAt <= now ? "Pars maintenant" : "Pars à \(momentHHmm(leaveAt))",
                        travelMinutes.map { "environ \($0) min jusqu’à la gare, 15 min de marge comprises" } ?? "")
                }
                if let c = connection { connectionRow(c) }
            case .onboard:
                if let stop = live?.nextStop {
                    row("mappin.and.ellipse", "Prochain arrêt : \(stop)",
                        [live?.nextStopTime.map { momentHHmm($0) }, live?.nextStopPlatform.map { "voie \($0)" }].compactMap { $0 }.joined(separator: " · "))
                }
                let start = live?.realDeparture ?? t.departureDate
                let end = t.arrivalDate.addingTimeInterval(Double(live?.delayMinutes ?? 0) * 60)
                let ratio = min(1, max(0, now.timeIntervalSince(start) / max(60, end.timeIntervalSince(start))))
                ProgressView(value: ratio).tint(momentGold)
                Text("\(Int((ratio * 100).rounded())) % parcouru").font(.caption).monospacedDigit()
                if let c = connection { connectionRow(c) }
            case .after:
                if let j = TripJournal.all().first(where: { $0.id == t.id }) {
                    row("book.closed", "\(j.minutes / 60) h \(String(format: "%02d", j.minutes % 60)) de trajet" + (j.km.map { " · \($0) km" } ?? ""),
                        (j.delay > 0 ? "retard +\(j.delay) min" : "à l’heure") + (j.maxSpeed.map { " · max \($0) km/h" } ?? ""))
                }
                LastMileCard(station: t.destination)
            }
        }
    }

    private func row(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(momentGold).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    private func connectionRow(_ c: Connections.Status) -> some View {
        row("arrow.triangle.branch", "Correspondance à \(c.station) : " + (c.level == 2 ? "manquée" : (c.level == 1 ? "trop juste" : "OK")),
            "départ \(momentHHmm(c.departure))" + (c.departurePlatform.map { " voie \($0)" } ?? "") + " · marge \(max(0, c.margin)) min après \(c.walk) min de marche")
    }

    private func code(_ t: Ticket) -> UIImage? {
        guard t.hasBarcode else { return nil }
        let payload = t.barcodePNG.contains(",") ? String(t.barcodePNG.split(separator: ",", maxSplits: 1)[1]) : t.barcodePNG
        return Data(base64Encoded: payload, options: .ignoreUnknownCharacters).flatMap { UIImage(data: $0) }
    }

    private func load(_ t: Ticket, phase: Phase) async {
        schedule = try? await RailAPI.train(t.trainNumber, date: railServiceDate(t.departureDate))
        live = await TrainLiveActivityManager.liveState(for: t)
        if let pair = Connections.pair(for: t, in: store.tickets) {
            connection = await Connections.status(pair.0, pair.1)
        } else { connection = nil }
        if phase == .before {
            let manager = CLLocationManager()
            if let here = manager.location, let station = await LeaveReminder.coordinate(of: t.origin),
               let travel = await LeaveReminder.travelTime(from: here.coordinate, to: station) {
                travelMinutes = Int((travel / 60).rounded()) + 15
                leaveAt = (live?.realDeparture ?? t.departureDate).addingTimeInterval(-travel - 15 * 60)
            }
        }
    }
}

// MARK: - Dernier kilomètre

/// After arrival: how to reach where you are going from the station
/// (transit and walking times, with a link to Plans, which shows live disruptions).
struct LastMileCard: View {
    let station: String
    @AppStorage("nextstop.lastMile.address") private var address = ""
    @State private var draft = ""
    @State private var transit: MKDirections.ETAResponse?
    @State private var walking: TimeInterval?
    @State private var target: CLLocationCoordinate2D?
    @State private var origin: CLLocationCoordinate2D?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Et après la gare ?", systemImage: "figure.walk.arrival").font(.subheadline.weight(.semibold)).foregroundStyle(momentGold)
            if address.isEmpty {
                HStack {
                    TextField("Adresse où tu vas (domicile…)", text: $draft).textContentType(.fullStreetAddress)
                    Button("OK") { address = draft.trimmingCharacters(in: .whitespaces) }.disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }.font(.subheadline)
            } else {
                HStack {
                    Text(address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("Modifier") { draft = address; address = "" }.font(.caption)
                }
                if let transit {
                    Text("En transports : \(Int((transit.expectedTravelTime / 60).rounded())) min · arrivée vers \(momentHHmm(transit.expectedArrivalDate))")
                        .font(.subheadline.weight(.semibold))
                }
                if let walking {
                    Text("À pied : \(Int((walking / 60).rounded())) min").font(.subheadline)
                }
                if failed { Text("Temps de trajet indisponible pour le moment.").font(.caption).foregroundStyle(.secondary) }
                HStack(spacing: 12) {
                    Button { openPlans() } label: { Label("Itinéraire dans Plans", systemImage: "map") }
                    if station.searchKey.contains("paris") || station.searchKey.contains("marne") || station.searchKey.contains("versailles"),
                       let url = URL(string: "https://www.iledefrance-mobilites.fr/info-trafic") {
                        Link(destination: url) { Label("Info trafic", systemImage: "exclamationmark.triangle") }
                    }
                }.font(.caption.bold()).tint(momentGold)
            }
        }
        .task(id: address) { await load() }
    }

    private func load() async {
        transit = nil; walking = nil; failed = false
        guard !address.isEmpty, let from = await LeaveReminder.coordinate(of: station) else { return }
        origin = from
        guard let place = try? await CLGeocoder().geocodeAddressString(address).first?.location?.coordinate else { failed = true; return }
        target = place
        for type: MKDirectionsTransportType in [.transit, .walking] {
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: place))
            request.transportType = type
            request.departureDate = Date()
            if let eta = try? await MKDirections(request: request).calculateETA() {
                if type == .transit { transit = eta } else { walking = eta.expectedTravelTime }
            }
        }
        failed = transit == nil && walking == nil
    }

    private func openPlans() {
        guard let target else { return }
        let dest = MKMapItem(placemark: MKPlacemark(coordinate: target)); dest.name = address
        var items = [dest]
        if let origin {
            let src = MKMapItem(placemark: MKPlacemark(coordinate: origin)); src.name = "Gare " + station
            items.insert(src, at: 0)
        }
        MKMapItem.openMaps(with: items, launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeTransit])
    }
}
