import SwiftUI
import MapKit
import Charts
import WebKit

/// OnWay laid out like the original app: map first, then "Horaires" with
/// Carte / Vitesse / Retard, and the train's stops underneath.
struct OnWayWorkspace: View {
    @EnvironmentObject var tracker: LiveJourneyService
    @EnvironmentObject var store: RailStore
    @ObservedObject private var portal = OnboardPortal.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var mode = 0
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var showSetup = false
    @State private var showFullMap = false
    @State private var showHistory = false
    @State private var selectedTicket: Ticket?
    @State private var showNight = false
    @State private var showExtras = false
    @State private var schedule: TrainSchedule?
    @State private var scheduleError: String?
    @State private var scheduleTicketID: String?
    @State private var stopDelays: [String: Double] = [:]
    @State private var trainCancelled = false
    @State private var liveUpdatedAt: Date?
    @State private var fittedRoute = ""
    @State private var railPath: [CLLocationCoordinate2D] = []
    @State private var railDebug = ""
    @State private var clock = Date()
    @State private var showMyPosition = false
    @State private var routeRetryAt = Date.distantFuture

    private struct StopRow: Identifiable {
        let id: Int; let name: String; let time: String; let delay: Double?; let removed: Bool
        var arrival: Date? = nil; var departure: Date? = nil
        var code: String? = nil
    }
    /// Ticket followed automatically: the trip under way or the next one within 12 h.
    private var followedTicket: Ticket? { tracker.isRunning ? nil : currentTicket }

    /// Trip under way first, then the next departure within 12 h, then the one
    /// that has just arrived (30 min): a finished leg never hides the next train.
    private var currentTicket: Ticket? {
        let now = clock.timeIntervalSince1970
        let tickets = store.tickets
        if let running = tickets.filter({ $0.departure <= now && $0.arrival >= now }).max(by: { $0.departure < $1.departure }) {
            return running
        }
        if let next = tickets.filter({ $0.departure > now && $0.departure <= now + 12 * 3600 }).min(by: { $0.departure < $1.departure }) {
            return next
        }
        return tickets.filter { $0.arrival < now && $0.arrival >= now - 1800 }.max { $0.arrival < $1.arrival }
    }

    private var rows: [StopRow] {
        if !tracker.stops.isEmpty {
            return tracker.stops.enumerated().map { i, stop in
                StopRow(id: i, name: stop.label,
                        time: parsedDate(stop.realDate ?? stop.theoricDate).map(hour) ?? "—",
                        delay: stop.delay, removed: stop.isRemoved == true)
            }
        }
        return (schedule?.stops ?? []).enumerated().map { i, stop in
            let raw = stop.departureTime ?? stop.arrivalTime
            return StopRow(id: i, name: stop.name, time: parsedDate(raw).map(hour) ?? raw ?? "—",
                           delay: stopDelays[stop.name.searchKey], removed: false,
                           arrival: railISODate(stop.arrivalTime), departure: railISODate(stop.departureTime),
                           code: stop.code)
        }
    }

    var body: some View {
        ScrollViewReader { onwayProxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Color.clear.frame(height: 0).id("onway-top")
                HStack(spacing: 10) {
                    Text("NEXTSTOP").font(.headline.weight(.bold))
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let fresh = tracker.latest?.isFresh(at: context.date) == true
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(fresh ? tracker.latest?.speedKmh.map { String(Int($0.rounded())) } ?? "—" : "—")
                                .font(.title2.bold()).monospacedDigit()
                            Text("km/h").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    squareButton("clock.arrow.circlepath") { showHistory = true }
                        .accessibilityLabel("Historique des trajets")
                    squareButton("sparkles") { showExtras = true }
                        .accessibilityLabel("Fenêtre, guide sonore et ambiance")
                    squareButton("moon.fill") { showNight = true }
                        .disabled(currentTicket == nil).opacity(currentTicket == nil ? 0.4 : 1)
                        .accessibilityLabel("Mode nuit à bord")
                    squareButton("qrcode") { selectedTicket = currentTicket }
                        .disabled(currentTicket == nil).opacity(currentTicket == nil ? 0.4 : 1)
                        .accessibilityLabel("Billet du trajet")
                }
                if let ticket = followedTicket, scheduleTicketID == ticket.id {
                    HStack(alignment: .firstTextBaseline) {
                        Text(trainHeadline(ticket)).font(.title3.weight(.bold))
                        Spacer()
                        if trainCancelled {
                            Text("Supprimé").font(.caption.bold()).foregroundStyle(.red)
                        } else if let late = stopDelays.values.max(), late > 0 {
                            Text("+\(Int(late)) min").font(.caption.bold()).foregroundStyle(.orange)
                        } else {
                            Text("À l’heure").font(.caption.bold()).foregroundStyle(.green)
                        }
                    }
                }
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                if !railDebug.isEmpty { Text("Tracé : " + railDebug).font(.caption2).foregroundStyle(.secondary) }
                if mode == 0 { mapControlsRow }
                topPanel
                if let trip = currentTicket, trip.departure <= clock.timeIntervalSince1970 + 60, trip.arrival >= clock.timeIntervalSince1970 - 1800 {
                    TripProgressCard(ticket: trip)
                    OfflineTripCard(ticket: trip)
                }
                OnboardPortalCard()
                if tracker.isRunning { runningBar }
                HStack {
                    Text("Horaires").font(.headline)
                    Spacer()
                    Picker("Affichage", selection: $mode) {
                        Text("Carte").tag(0); Text("Vitesse").tag(1); Text("Retard").tag(2)
                    }.pickerStyle(.segmented).frame(width: 230)
                }
                Divider()
                stopsSection
                Color.clear.frame(height: 1).id("onway-bottom")
            }.padding(18)
        }
        .scrollIndicators(.visible)
        .overlay(alignment: .bottomTrailing) {
            ScrollNudgeButtons(
                up: { withAnimation(.easeInOut) { onwayProxy.scrollTo("onway-top", anchor: .top) } },
                down: { withAnimation(.easeInOut) { onwayProxy.scrollTo("onway-bottom", anchor: .bottom) } })
            .padding(.trailing, 12).padding(.bottom, 12)
        }
        }
        .sheet(isPresented: $showSetup) {
            OnWaySetupSheet { number in Task { await loadSchedule(number) } }
        }
        .sheet(isPresented: $showHistory) {
            NavigationStack {
                OnWayHistorySheet()
                    .navigationTitle("Historique").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { showHistory = false } } }
            }
        }
        .sheet(item: $selectedTicket) { TicketDetail(ticket: $0) }
        .sheet(isPresented: $showExtras) { OnboardExtrasSheet(ticket: currentTicket) }
        .fullScreenCover(isPresented: $showNight) {
            if let ticket = currentTicket { NightBoardView(ticket: ticket) }
        }
        .fullScreenCover(isPresented: $showFullMap) {
            ZStack(alignment: .topTrailing) {
                liveMap.ignoresSafeArea(edges: .bottom)
                HStack(spacing: 10) {
                    locateButton
                    squareButton("arrow.down.right.and.arrow.up.left") { showFullMap = false }
                }.padding(.horizontal, 20).padding(.top, 70)
            }
        }
        .task(id: tracker.trainNumber) {
            if !tracker.trainNumber.isEmpty, schedule?.trainNo != tracker.trainNumber { await loadSchedule(tracker.trainNumber) }
        }
        // Automatic, real-time follow-up of the current ticket (every 30 s).
        .task(id: followedTicket?.id) {
            while !Task.isCancelled {
                if let ticket = followedTicket { await follow(ticket) }
                try? await Task.sleep(for: .seconds(30))
                clock = Date() // re-evaluates which ticket to follow (next train after arrival)
            }
        }
        .onAppear { clock = Date() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { tracker.sceneBecameActive(false) }
            if phase == .active { tracker.sceneBecameActive(true); clock = Date() }
        }
    }

    private var title: String {
        if let ticket = followedTicket, scheduleTicketID == ticket.id {
            return "\(ticket.origin) → \(ticket.destination)"
        }
        if !tracker.trainNumber.isEmpty { return "Votre trajet · Train \(tracker.trainNumber)" }
        if let schedule { return "Votre trajet · Train \(schedule.trainNo)" }
        return "Votre trajet"
    }

    private func squareButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
                .frame(width: 46, height: 46)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.08)))
        }.buttonStyle(.plain)
    }

    private struct RouteStop: Identifiable {
        let name: String; let coordinate: CLLocationCoordinate2D; let index: Int
        var id: Int { index }
    }
    private var routeStops: [RouteStop] {
        (schedule?.stops ?? []).enumerated().compactMap { i, stop in
            guard let lat = stop.lat, let lon = stop.lon else { return nil }
            return RouteStop(name: stop.name, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon), index: i)
        }
    }
    /// Estimated train position from the timetable and live delays.
    private func estimatedPosition(at now: Date) -> CLLocationCoordinate2D? {
        let points = routeStops.compactMap { stop -> (CLLocationCoordinate2D, Date, Date)? in
            let row = rows.first { $0.id == stop.index }
            let delay = (row?.delay ?? 0) * 60
            guard let arr = (row?.arrival ?? row?.departure), let dep = (row?.departure ?? row?.arrival) else { return nil }
            return (stop.coordinate, arr.addingTimeInterval(delay), dep.addingTimeInterval(delay))
        }
        guard let first = points.first, let last = points.last else { return nil }
        if now <= first.2 { return first.0 }
        if now >= last.1 { return last.0 }
        for (a, b) in zip(points, points.dropFirst()) {
            if now >= a.1 && now <= a.2 { return a.0 }
            if now > a.2 && now < b.1 {
                let t = now.timeIntervalSince(a.2) / max(1, b.1.timeIntervalSince(a.2))
                return CLLocationCoordinate2D(latitude: a.0.latitude + (b.0.latitude - a.0.latitude) * t,
                                              longitude: a.0.longitude + (b.0.longitude - a.0.longitude) * t)
            }
        }
        return nil
    }
    /// Train number shown on the Trayn live map (followed ticket, then manual tracking).
    private var traynTrainNumber: String? {
        let number = followedTicket?.trainNumber ?? (tracker.trainNumber.isEmpty ? schedule?.trainNo : tracker.trainNumber)
        guard let number, !number.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return number.trimmingCharacters(in: .whitespaces)
    }

    /// Real-time position on the real track from trayn.fr; Apple Plans when
    /// "Ma position" is on, or when no train is known.
    @ViewBuilder private var liveMap: some View {
        if let number = traynTrainNumber, !showMyPosition {
            TraynLiveMap(trainNumber: number)
        } else {
            map
        }
    }

    /// Buttons kept outside the map so they never cover the site's own controls.
    private var mapControlsRow: some View {
        HStack(spacing: 10) {
            Label(showMyPosition || traynTrainNumber == nil ? "Ma position" : "Train en direct",
                  systemImage: showMyPosition || traynTrainNumber == nil ? "location" : "dot.radiowaves.left.and.right")
                .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            locateButton
            Button { showFullMap = true } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 15, weight: .semibold))
                    .frame(width: 40, height: 40).background(.ultraThinMaterial, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel("Plein écran")
        }
    }

    /// Round button like MaxRail: jumps to my live position, tap again to come back to the train.
    private var locateButton: some View {
        Button {
            LocationPermission.shared.ask()
            withAnimation {
                showMyPosition.toggle()
                if showMyPosition { camera = .userLocation(followsHeading: false, fallback: .automatic) }
            }
        } label: {
            Image(systemName: showMyPosition ? (traynTrainNumber == nil ? "location.fill" : "tram.fill") : "location.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(showMyPosition ? .blue : .primary)
                .frame(width: 40, height: 40).background(.ultraThinMaterial, in: Circle())
        }.buttonStyle(.plain)
        .accessibilityLabel(showMyPosition ? "Revenir au train" : "Ma position")
    }

    private var map: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
        Map(position: $camera) {
            UserAnnotation()
            let stops = routeStops
            if stops.count > 1 {
                MapPolyline(coordinates: railPath.count > 1 ? railPath : stops.map(\.coordinate))
                    .stroke(.white.opacity(0.9), lineWidth: 4)
            }
            ForEach(stops) { stop in
                Annotation(stop.name, coordinate: stop.coordinate, anchor: .center) {
                    Circle().fill(.black).frame(width: 9, height: 9).overlay(Circle().stroke(.white, lineWidth: 2.5))
                }
            }
            // Real position sent by the train's Wi-Fi (TGV, Lyria), without starting the recording.
            if let lat = portal.latitude, let lon = portal.longitude, tracker.latest?.source != .onboard {
                Annotation("Train", coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)) {
                    Image(systemName: "tram.fill").font(.callout).foregroundStyle(.black)
                        .padding(8).background(RailTheme.gold, in: Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                }
            } else if let position = estimatedPosition(at: context.date), tracker.latest?.source != .onboard {
                Annotation("Train", coordinate: position) {
                    Image(systemName: "tram.fill").font(.callout).foregroundStyle(.black)
                        .padding(7).background(RailTheme.gold, in: Circle())
                }
            }
            if tracker.displayPoints.count > 1 {
                MapPolyline(coordinates: tracker.displayPoints.map(\.coordinate)).stroke(.mint, lineWidth: 4)
            }
            if let latest = tracker.latest, latest.source == .onboard {
                Annotation("Train", coordinate: latest.coordinate) {
                    Image(systemName: "tram.fill").font(.title3).padding(10).background(.ultraThinMaterial, in: Circle())
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .including([.airport, .publicTransport, .park, .stadium])))
        .mapControls {
            MapUserLocationButton()
            MapCompass()
        }
        }
    }

    @ViewBuilder private var topPanel: some View {
        Group {
            switch mode {
            case 1:
                if tracker.displayPoints.contains(where: { $0.speedKmh != nil }) {
                    Chart(tracker.displayPoints) { point in
                        if let speed = point.speedKmh {
                            LineMark(x: .value("Heure", point.measuredAt), y: .value("km/h", speed)).foregroundStyle(.mint)
                        }
                    }.chartYAxisLabel("km/h").padding()
                } else if portal.speedSamples.count > 1 {
                    let top = portal.speedSamples.map(\.kmh).max() ?? 0
                    Chart(portal.speedSamples) { sample in
                        LineMark(x: .value("Heure", sample.date), y: .value("km/h", sample.kmh)).foregroundStyle(RailTheme.gold)
                        AreaMark(x: .value("Heure", sample.date), y: .value("km/h", sample.kmh))
                            .foregroundStyle(RailTheme.gold.opacity(0.25))
                    }
                    .chartYAxisLabel("km/h")
                    .overlay(alignment: .topLeading) {
                        Text("Max \(top) km/h").font(.caption.bold()).padding(6)
                            .background(.ultraThinMaterial, in: Capsule()).padding(8)
                    }
                    .padding()
                } else {
                    placeholder("gauge.with.dots.needle.33percent", "Vitesse indisponible", "La vitesse s’affiche avec le Wi-Fi du train ou pendant le suivi du trajet.")
                }
            case 2:
                let delays = tracker.stops.enumerated().compactMap { i, s in s.delay.map { (i, s.label, $0) } }
                if delays.isEmpty {
                    placeholder("clock.badge.exclamationmark", "Retard indisponible", "Le retard s’affiche lorsque le train le communique.")
                } else {
                    Chart(delays, id: \.0) { item in
                        BarMark(x: .value("Arrêt", item.1), y: .value("min", item.2)).foregroundStyle(item.2 > 0 ? .orange : .mint)
                    }.chartYAxisLabel("min").padding()
                }
            default:
                liveMap
            }
        }
        .frame(maxWidth: .infinity).aspectRatio(mode == 0 && traynTrainNumber != nil && !showMyPosition ? 0.85 : 1.39, contentMode: .fit)
        .background(RailTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    private func placeholder(_ symbol: String, _ title: String, _ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var runningBar: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let fresh = tracker.latest?.isFresh(at: context.date) == true
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(fresh ? "\(tracker.latest?.speedKmh.map { String(Int($0.rounded())) } ?? "—") km/h" : "—")
                        .font(.title3.bold()).monospacedDigit()
                    Text(tracker.status(at: context.date)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(role: .destructive) { tracker.stop() } label: { Label("Arrêter", systemImage: "stop.fill") }
                    .buttonStyle(.bordered)
            }.padding(14).background(RailTheme.card, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    @ViewBuilder private var stopsSection: some View {
        if rows.isEmpty {
            VStack(spacing: 8) {
                Text("Trajet indisponible").font(.headline)
                Text(scheduleError ?? "Saisissez le numéro du train pour charger les arrêts.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Saisir le numéro du train") { showSetup = true }.font(.body).padding(.top, 4)
            }.frame(maxWidth: .infinity).padding(.vertical, 26)
        } else {
            TimelineView(.periodic(from: .now, by: 30)) { context in
            let segment: ClosedRange<Int> = {
                guard let ticket = followedTicket, scheduleTicketID == ticket.id else { return 0...max(0, rows.count - 1) }
                return travelledRange(rows.map(\.name), origin: ticket.origin, destination: ticket.destination)
            }()
            let nextIndex = rows.first { row in
                let delay = (row.delay ?? 0) * 60
                return ((row.departure ?? row.arrival)?.addingTimeInterval(delay) ?? .distantPast) > context.date
            }?.id
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    let delay = (row.delay ?? 0) * 60
                    let passed = ((row.departure ?? row.arrival)?.addingTimeInterval(delay) ?? .distantFuture) <= context.date
                    let isNext = row.id == nextIndex
                    HStack(spacing: 12) {
                        Rectangle().fill(isNext ? RailTheme.ink : .clear).frame(width: 3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name).fontWeight(isNext ? .semibold : .regular).strikethrough(row.removed)
                            if isNext { Text("Prochain arrêt").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Text(row.arrival.map(hour) ?? "—").frame(width: 46).monospacedDigit()
                        Text(row.departure.map(hour) ?? "—").frame(width: 46).monospacedDigit()
                        Group {
                            if row.removed { Text("supprimé").foregroundStyle(.red) }
                            else if let d = row.delay, d > 0 { Text("+\(Int(d)) min").foregroundStyle(.orange) }
                            else { Text("à l’heure").foregroundStyle(.secondary) }
                        }.font(.caption).frame(width: 62, alignment: .trailing)
                    }
                    .font(.subheadline)
                    .padding(.vertical, 11)
                    .background(isNext ? Color.white.opacity(0.06) : .clear)
                    .opacity(segment.contains(row.id) && !passed ? 1 : 0.4)
                    Divider()
                }
            }
            }
            if !tracker.isRunning {
                Button("Changer de train") { showSetup = true }.font(.subheadline).padding(.top, 6)
            }
        }
    }

    private func trainHeadline(_ ticket: Ticket) -> String {
        let raw = ticket.trainLabel.trimmingCharacters(in: .whitespaces)
        let brand = raw.replacingOccurrences(of: ticket.trainNumber, with: "").trimmingCharacters(in: .whitespaces)
        return (brand.isEmpty ? "TRAIN" : brand.uppercased()) + " " + ticket.trainNumber
    }

    /// Loads the timetable once, then live delays at every pass; centres the map on the route.
    @MainActor private func follow(_ ticket: Ticket) async {
        if scheduleTicketID != ticket.id || schedule == nil {
            if let loaded = try? await RailAPI.train(ticket.trainNumber, date: railServiceDate(ticket.departureDate)) {
                schedule = loaded; scheduleTicketID = ticket.id; scheduleError = nil
            } else {
                scheduleError = "Horaires du train \(ticket.trainNumber) indisponibles pour le moment."
                return
            }
        }
        if let live = try? await LiveRailService.trainDisruptions(number: ticket.trainNumber, date: ticket.departureDate) {
            trainCancelled = live.summary.isCancelled
            var delays: [String: Double] = [:]
            for event in live.disruptions {
                for stop in event.impactedStops ?? [] {
                    let delay = max(stop.arrivalDelayMin ?? 0, stop.departureDelayMin ?? 0)
                    if delay > 0 { delays[stop.label.searchKey] = max(delay, delays[stop.label.searchKey] ?? 0) }
                }
            }
            stopDelays = delays
        }
        liveUpdatedAt = Date()
        let key = ticket.id
        if routeStops.count > 1, fittedRoute == key, Date() >= routeRetryAt {
            // A rail server failed last time: try the real track again.
            routeRetryAt = .distantFuture
            launchRailRoute(key)
        }
        if fittedRoute != key, routeStops.count > 1 {
            fittedRoute = key
            railPath = []
            launchRailRoute(key)
            let coords = routeStops.map(\.coordinate)
            let lats = coords.map(\.latitude), lons = coords.map(\.longitude)
            let center = CLLocationCoordinate2D(latitude: (lats.min()! + lats.max()!) / 2, longitude: (lons.min()! + lons.max()!) / 2)
            let span = MKCoordinateSpan(latitudeDelta: max(0.05, (lats.max()! - lats.min()!) * 1.4),
                                        longitudeDelta: max(0.05, (lons.max()! - lons.min()!) * 1.4))
            withAnimation { camera = .region(MKCoordinateRegion(center: center, span: span)) }
        }
    }

    @MainActor private func launchRailRoute(_ key: String) {
        let stopsForRoute = routeStops.map(\.coordinate)
        Task { @MainActor in
            let path = await RailGeometry.shared.route(through: stopsForRoute)
            let complete = await RailGeometry.shared.lastRouteComplete
            if scheduleTicketID == key { railPath = path }
            routeRetryAt = complete ? .distantFuture : Date().addingTimeInterval(60)
            railDebug = complete ? "" : "voie réelle indisponible (" + (await RailGeometry.shared.lastStatus) + "), nouvel essai dans 1 min"
        }
    }

    @MainActor private func loadSchedule(_ number: String) async {
        let trimmed = number.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        scheduleError = nil
        do { schedule = try await RailAPI.train(trimmed, date: railServiceDate(Date())) }
        catch { schedule = nil; scheduleError = "Arrêts introuvables pour le train \(trimmed) aujourd’hui." }
    }
}

/// Saved histories and this device's own recordings, each deletable.
struct OnWayHistorySheet: View {
    @EnvironmentObject var tracker: LiveJourneyService
    @State private var section = 0
    @State private var selectedRecording: Journey?
    @State private var confirmClearRecordings = false
    var body: some View {
        VStack(spacing: 12) {
            Picker("Historique", selection: $section) {
                Text("Trajets").tag(0); Text("Enregistrements").tag(1)
            }.pickerStyle(.segmented).padding(.horizontal, 18)
            if section == 0 { OnWayView() } else { recordings }
        }
        .sheet(item: $selectedRecording) { JourneyDetail(journey: $0) }
        .confirmationDialog("Supprimer tous les enregistrements ?", isPresented: $confirmClearRecordings, titleVisibility: .visible) {
            Button("Supprimer les enregistrements", role: .destructive) { tracker.deleteAllRecordings() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les trajets enregistrés seront effacés de cet iPhone. Un enregistrement en cours est conservé.")
        }
    }
    private var recordings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Vos enregistrements").font(.headline)
                    Spacer()
                    if !tracker.savedJourneys.isEmpty {
                        Button(role: .destructive) { confirmClearRecordings = true } label: {
                            Label("Supprimer", systemImage: "trash").font(.subheadline)
                        }
                    }
                }
                if tracker.savedJourneys.isEmpty {
                    Text("Aucun enregistrement sur cet iPhone.").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(tracker.savedJourneys) { journey in
                    Button { selectedRecording = journey } label: {
                        RailCard { HStack { Label(journey.title, systemImage: "tram"); Spacer(); Text(journey.date).font(.caption).foregroundStyle(.secondary) } }
                    }.buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) { tracker.deleteRecordings([journey.id]) } label: {
                            Label("Supprimer cet enregistrement", systemImage: "trash")
                        }
                    }
                }
            }.padding(18)
        }
    }
}

/// Number entry and tracking options, opened from "Saisir le numéro du train".
struct OnWaySetupSheet: View {
    @EnvironmentObject var tracker: LiveJourneyService
    @Environment(\.dismiss) private var dismiss
    let onNumber: (String) -> Void
    @State private var number = ""
    @State private var trainWiFi = true
    @State private var deviceLocation = true
    @State private var background = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Numéro du train", text: $number).keyboardType(.numberPad)
                }
                Section("Suivi") {
                    Toggle("Utiliser le Wi-Fi du train SNCF", isOn: $trainWiFi)
                    Toggle("Utiliser la localisation de l’appareil", isOn: $deviceLocation)
                    if LiveJourneyService.backgroundLocationConfigured {
                        Toggle("Continuer lorsque l’écran est verrouillé", isOn: $background).disabled(!deviceLocation)
                    }
                }
                Section {
                    Button("Charger les arrêts") { onNumber(number); dismiss() }
                        .disabled(number.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button {
                        onNumber(number)
                        tracker.start(number: number, trainWiFi: trainWiFi, deviceLocation: deviceLocation, background: background)
                        dismiss()
                    } label: { Label("Démarrer et enregistrer", systemImage: "record.circle") }
                        .disabled(tracker.isRunning || (!trainWiFi && !deviceLocation))
                } footer: {
                    Text("Le suivi conserve les positions et la vitesse sur cet appareil. Il ne démarre qu’après votre appui.")
                }
            }
            .navigationTitle("Votre train").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } } }
        }
    }
}

struct OnWayView: View {
    @EnvironmentObject var store: RailStore
    @State private var mode = 0
    @State private var confirmClearOnWay = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Votre trajet").font(.headline)
                    Spacer()
                    Menu {
                        ForEach(store.journeys) { journey in
                            Button("\(journey.title) · \(journey.date)") { store.selectedJourney = journey }
                        }
                        if !store.journeys.isEmpty {
                            Divider()
                            if let selected = store.selectedJourney {
                                Button(role: .destructive) { store.deleteJourneys([selected.id]) } label: {
                                    Label("Supprimer ce trajet", systemImage: "trash")
                                }
                            }
                            Button(role: .destructive) { confirmClearOnWay = true } label: {
                                Label("Supprimer tout l’historique", systemImage: "trash")
                            }
                        }
                    } label: { Label("Historique", systemImage: "clock.arrow.circlepath") }
                }
                if let journey = store.selectedJourney {
                    Text("\(journey.title) · \(journey.date)").font(.subheadline)
                    Text("Historique enregistré · aucune position en direct").font(.caption).foregroundStyle(.secondary)
                    Picker("Vue du trajet", selection: $mode) {
                        Text("Carte").tag(0); Text("Vitesse").tag(1); Text("Retard").tag(2)
                    }.pickerStyle(.segmented)
                    JourneyVisualization(journey: journey, mode: mode).id(journey.id + String(mode))
                    Text("Horaires enregistrés").font(.headline)
                    StopsList(stops: journey.stops)
                } else {
                    EmptyState(title: "Aucun trajet disponible", message: "Vous n’avez pas encore de trajet enregistré.")
                }
            }.padding(18)
        }
        .confirmationDialog("Supprimer tout l’historique des trajets ?", isPresented: $confirmClearOnWay, titleVisibility: .visible) {
            Button("Supprimer l’historique", role: .destructive) { store.deleteAllJourneys() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les trajets disparaîtront de NextStop sur cet iPhone. Tes billets ne sont pas touchés.")
        }
    }
}

struct JourneyVisualization: View {
    let journey: Journey
    let mode: Int
    var body: some View {
        Group {
            switch mode {
            case 1:
                VStack(alignment: .leading, spacing: 14) {
                    Text("Maximum enregistré : \(Int(journey.maxSpeed.rounded())) km/h").font(.headline)
                    Chart(Array(journey.mapPoints.enumerated()), id: \.offset) { entry in
                        if let speed = entry.element.vKmh {
                            LineMark(x: .value("Heure", entry.element.date), y: .value("km/h", max(0, speed)))
                                .foregroundStyle(.mint)
                        }
                    }.chartYAxisLabel("km/h").frame(height: 245)
                }.padding().background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
            case 2:
                VStack(alignment: .leading, spacing: 16) {
                    Text("Retards déduits des horaires enregistrés").font(.headline)
                    ForEach(Array(journey.stops.enumerated()), id: \.offset) { _, stop in
                        HStack {
                            Text(stop.label); Spacer()
                            if let minutes = delayMinutes(stop) { Text(minutes <= 0 ? "À l’heure" : "+\(minutes) min") }
                            else { Text("Non renseigné").foregroundStyle(.secondary) }
                        }.font(.subheadline)
                    }
                    if journey.stops.isEmpty { Text("Aucun arrêt enregistré.").foregroundStyle(.secondary) }
                }.padding().background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
            default:
                if journey.points.isEmpty {
                    EmptyState(title: "Tracé absent", message: "Cet historique ne contient pas de positions.")
                } else {
                    Map {
                        MapPolyline(coordinates: journey.mapPoints.map(\.coordinate)).stroke(.mint, lineWidth: 4)
                        ForEach(Array(journey.stops.enumerated()), id: \.offset) { _, stop in
                            if let latitude = stop.latitude, let longitude = stop.longitude {
                                Marker(stop.label, coordinate: .init(latitude: latitude, longitude: longitude))
                            }
                        }
                    }.frame(height: 285).clipShape(RoundedRectangle(cornerRadius: 18))
                }
            }
        }
    }
    private func delayMinutes(_ stop: TrainStop) -> Int? {
        guard let real = parsedDate(stop.realDate), let expected = parsedDate(stop.theoricDate) else { return nil }
        return Int((real.timeIntervalSince(expected) / 60).rounded())
    }
}

func parsedDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = f.date(from: value) { return date }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: value)
}

struct StopsList: View {
    let stops: [TrainStop]
    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(stops.enumerated()), id: \.offset) { _, stop in
                HStack(spacing: 14) {
                    Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(.mint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(stop.label).strikethrough(stop.isRemoved == true)
                        if stop.isRemoved == true { Text("Arrêt supprimé dans l’historique").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Text(parsedDate(stop.realDate).map(hour) ?? "—").monospacedDigit()
                }.padding(.vertical, 13)
                Divider()
            }
            if stops.isEmpty { Text("Aucun arrêt renseigné pour cet historique.").foregroundStyle(.secondary).padding() }
        }
    }
}

struct TrainSearchView: View {
    @EnvironmentObject var store: RailStore
    @State private var number = ""
    @State private var date = Date()
    @State private var searched = false
    @State private var selectedJourney: Journey?
    @State private var selectedTicket: Ticket?
    @State private var onlineSchedule: TrainSchedule?
    @State private var loading = false
    @State private var onlineError: String?
    @State private var showLiveDetails = false
    @State private var confirmClearHistory = false
    private var matchingTickets: [Ticket] {
        store.tickets.filter { $0.trainNumber == number.trimmingCharacters(in: .whitespaces) && Calendar.current.isDate($0.departureDate, inSameDayAs: date) }
    }
    private var matchingJourneys: [Journey] {
        store.journeys.filter { $0.trainNumber == number.trimmingCharacters(in: .whitespaces) && $0.date == dateKey(date) }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("Par numéro de train").font(.headline)
                TextField("Numéro du train", text: $number).keyboardType(.numberPad)
                    .padding(17).background(RailTheme.card, in: RoundedRectangle(cornerRadius: 20))
                DatePicker("Date de circulation", selection: $date, displayedComponents: .date)
                Button { Task { await searchTrain() } } label: {
                    HStack { if loading { ProgressView() }; Text("Rechercher le train") }.padding(.horizontal, 22).padding(.vertical, 13)
                        .background(.white.opacity(0.12), in: Capsule())
                }.disabled(number.trimmingCharacters(in: .whitespaces).isEmpty || loading)
                Text("Horaires en ligne et données enregistrées sur cet appareil.").font(.caption).foregroundStyle(.secondary)
                if let onlineError { Text(onlineError).font(.caption).foregroundStyle(.orange) }
                if let onlineSchedule {
                    Button { showLiveDetails = true } label: {
                        RailCard {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("Train \(onlineSchedule.trainNo)", systemImage: "tram.fill").font(.headline)
                                Text("\(onlineSchedule.primaryOrigin ?? "Départ") → \(onlineSchedule.primaryDestination ?? "Arrivée")")
                                Label("Voir les horaires, la carte et les perturbations", systemImage: "arrow.up.right").font(.caption)
                            }
                        }
                    }.buttonStyle(.plain)
                }
                if searched {
                    ForEach(matchingJourneys) { journey in
                        Button { selectedJourney = journey } label: {
                            RailCard { Label("\(journey.title) · \(journey.date)", systemImage: "map") }
                        }.buttonStyle(.plain)
                    }
                    ForEach(matchingTickets) { ticket in
                        Button { selectedTicket = ticket } label: { TicketCard(ticket: ticket) }.buttonStyle(.plain)
                    }
                    if matchingTickets.isEmpty && matchingJourneys.isEmpty && onlineSchedule == nil && !loading {
                        EmptyState(title: "Aucun train trouvé", message: "Aucune donnée disponible pour ce numéro et cette date.")
                    }
                }
            }.padding(18)
        }
        .sheet(item: $selectedTicket) { TicketDetail(ticket: $0) }
        .sheet(item: $selectedJourney) { JourneyDetail(journey: $0) }
        .sheet(isPresented: $showLiveDetails) { LiveTrainDetailView(number: number.trimmingCharacters(in: .whitespaces), date: date) }
        .confirmationDialog("Supprimer tout l’historique des trains ?", isPresented: $confirmClearHistory, titleVisibility: .visible) {
            Button("Supprimer l’historique", role: .destructive) { store.deleteAllJourneys() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les historiques disparaîtront de NextStop sur cet iPhone. Tes billets ne sont pas touchés.")
        }
        .onChange(of: number) { _, _ in searched = false; onlineSchedule = nil; onlineError = nil }
        .onChange(of: date) { _, _ in searched = false; onlineSchedule = nil; onlineError = nil }
    }
    @MainActor private func searchTrain() async {
        let requestedNumber = number.trimmingCharacters(in: .whitespaces)
        let requestedDate = dateKey(date)
        loading = true; searched = true; onlineSchedule = nil; onlineError = nil
        defer { loading = false }
        do {
            let result = try await RailAPI.train(requestedNumber, date: requestedDate)
            guard number.trimmingCharacters(in: .whitespaces) == requestedNumber, dateKey(date) == requestedDate else { return }
            onlineSchedule = result
        } catch {
            guard number.trimmingCharacters(in: .whitespaces) == requestedNumber, dateKey(date) == requestedDate else { return }
            onlineError = "Service en ligne indisponible ou train introuvable. Les données locales restent accessibles."
        }
    }
    private func dateKey(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}

struct OnlineTrainCard: View {
    let schedule: TrainSchedule
    var body: some View {
        RailCard {
            VStack(alignment: .leading, spacing: 16) {
                Label("Train \(schedule.trainNo) · \(schedule.date)", systemImage: "network").font(.headline)
                Text("Horaires en ligne · retards non inclus").font(.caption).foregroundStyle(.secondary)
                if schedule.stops.isEmpty { Text("Aucun arrêt communiqué pour cette date.") }
                ForEach(Array(schedule.stops.enumerated()), id: \.offset) { _, stop in
                    HStack(alignment: .top) {
                        Image(systemName: "circle.fill").font(.system(size: 7)).padding(.top, 5)
                        Text(stop.name)
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            if let arrival = parsedDate(stop.arrivalTime) { Text("Arr. \(hour(arrival))") }
                            if let departure = parsedDate(stop.departureTime) { Text("Dép. \(hour(departure))") }
                        }.font(.caption).monospacedDigit()
                    }
                    Divider()
                }
            }
        }
    }
}

struct JourneyDetail: View {
    let journey: Journey
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Historique du \(journey.date)").foregroundStyle(.secondary)
                    JourneyVisualization(journey: journey, mode: 0)
                    JourneyVisualization(journey: journey, mode: 1)
                    StopsList(stops: journey.stops)
                }.padding()
            }.background(RailTheme.background).navigationTitle(journey.title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fermer") { dismiss() } } }
        }
    }
}


/// Asks once for "when in use" location so the blue dot can be shown.
final class LocationPermission {
    static let shared = LocationPermission()
    private let manager = CLLocationManager()
    func ask() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
    }
}

/// trayn.fr live map, focused on one train (official public page, real track,
/// position and speed refreshed by the site itself).
/// Scrolls the trayn.fr page from native buttons: the page's own panel
/// (largest scrollable block) or the document itself.
final class WebScroller {
    weak var webView: WKWebView?
    func scroll(_ direction: Int) {
        let js = """
        (function(d){var best=null,bh=0;document.querySelectorAll('*').forEach(function(e){var s=getComputedStyle(e);\
        if(/(auto|scroll)/.test(s.overflowY)&&e.scrollHeight>e.clientHeight+20&&e.clientHeight>bh){best=e;bh=e.clientHeight;}});\
        var t=best||document.scrollingElement;t.scrollBy({top:d*t.clientHeight*0.6,behavior:'smooth'});})(\(direction))
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }
}

/// Two small round buttons to go up and down, shown over long pages.
struct ScrollNudgeButtons: View {
    let up: () -> Void
    let down: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            button("chevron.up", label: "Monter", action: up)
            button("chevron.down", label: "Descendre", action: down)
        }
        .padding(5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.12)))
    }
    private func button(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15, weight: .bold))
                .foregroundStyle(Color(red: 0.90, green: 0.76, blue: 0.48))
                .frame(width: 38, height: 38)
                .background(.black.opacity(0.55), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct TraynLiveMap: UIViewRepresentable {
    let trainNumber: String?
    var scroller: WebScroller? = nil
    private var url: URL {
        var parts = URLComponents(string: "https://trayn.fr/carte-trains-temps-reel/")!
        if let trainNumber { parts.queryItems = [URLQueryItem(name: "train", value: trainNumber)] }
        return parts.url!
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        scroller?.webView = view
        view.scrollView.isScrollEnabled = false
        view.allowsBackForwardNavigationGestures = trainNumber == nil
        view.scrollView.bounces = false
        view.isOpaque = false
        view.backgroundColor = .clear
        context.coordinator.loadedTrain = trainNumber ?? ""
        view.load(URLRequest(url: url))
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.loadedTrain != (trainNumber ?? "") else { return }
        context.coordinator.loadedTrain = trainNumber ?? ""
        view.load(URLRequest(url: url))
    }
    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedTrain = ""
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if action.targetFrame?.isMainFrame == false || url.scheme == "about" || url.scheme == "blob" {
                decisionHandler(.allow); return
            }
            if url.scheme == "https", let host = url.host, host == "trayn.fr" || host.hasSuffix(".trayn.fr") {
                decisionHandler(.allow)
            } else {
                // Any other link (store, social…) opens outside the app.
                if url.scheme == "https" { UIApplication.shared.open(url) }
                decisionHandler(.cancel)
            }
        }
    }
}


/// Vertical line with dots, like Trayn: endpoints filled, next stop ringed.
struct StopTimelineMark: View {
    let first, last, endpoint, next, passed: Bool
    private let accent = Color(red: 0.95, green: 0.82, blue: 0.52)
    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                Rectangle().fill(first ? .clear : Color.white.opacity(0.25)).frame(width: 2, height: 9)
                Rectangle().fill(last ? .clear : Color.white.opacity(0.25)).frame(width: 2)
            }
            Group {
                if next {
                    Circle().stroke(accent, lineWidth: 3).frame(width: 13, height: 13).background(Circle().fill(.black))
                } else if endpoint {
                    Circle().fill(accent).frame(width: 11, height: 11)
                } else {
                    Circle().fill(passed ? accent : Color.gray).frame(width: 8, height: 8)
                }
            }.padding(.top, endpoint || next ? 4 : 6)
        }
        .frame(width: 16)
        .frame(maxHeight: .infinity)
    }
}

/// Type of train, deduced only from what the tickets say (brand, two-level coaches).
struct TrainTypeCard: View {
    let ticket: Ticket
    let seats: [String]
    private var label: String { (ticket.trainLabel + " " + ticket.fareName).uppercased() }
    private var twoLevels: Bool {
        seats.contains { $0.localizedCaseInsensitiveContains("salle haute") || $0.localizedCaseInsensitiveContains("salle basse") }
    }
    private var written: String? { RollingStockStore.value(train: ticket.trainNumber, departure: ticket.departureDate) }
    private var title: String {
        if let written { return written }
        if label.contains("OUIGO") { return "OUIGO — TGV Duplex" }
        if label.contains("LYRIA") { return "TGV Lyria" }
        if label.contains("TER") { return "TER" }
        if label.contains("INTERCIT") { return "INTERCITÉS" }
        if label.contains("EUROSTAR") { return "Eurostar" }
        return "TGV INOUI" + (twoLevels ? " — TGV Duplex" : "")
    }
    private var detail: String {
        if written != nil { return "Indiqué sur ton billet SNCF Connect" }
        if twoLevels || label.contains("OUIGO") { return "Rame à deux niveaux (salle haute et salle basse)" }
        if label.contains("TER") { return "Train régional" }
        return "Type de rame non précisé sur le billet"
    }
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: label.contains("TER") ? "tram.fill" : "train.side.front.car")
                .font(.title2).foregroundStyle(Color(red: 0.95, green: 0.82, blue: 0.52))
                .frame(width: 46, height: 46).background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
        .padding(.top, 10)
    }
}


/// Rolling stock written on the SNCF Connect ticket (e.g. "TGV INOUI Duplex"),
/// kept per train and day.
enum RollingStockStore {
    private static let key = "ollivrail.rollingStock"
    private static func id(_ train: String, _ departure: Date) -> String {
        train + "|" + railServiceDate(departure)
    }
    static func save(_ value: String, train: String, departure: Date) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        all[id(train, departure)] = value
        if all.count > 300 { all = Dictionary(uniqueKeysWithValues: all.suffix(200).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(all, forKey: key)
    }
    static func value(train: String, departure: Date) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[id(train, departure)]
    }
    /// Looks for the rolling-stock wording in the ticket's train objects.
    static func extract(from objects: [[String: Any]]) -> String? {
        let keyPattern = try! NSRegularExpression(pattern: "(rolling|material|materiel|equipment|vehicle|traintype|stock|rame|engin|composition|carriagetype|levels?)", options: .caseInsensitive)
        let valuePattern = try! NSRegularExpression(pattern: "(duplex|2 ?niveaux|deux niveaux|à étage|a etage|oc[ée]ane|avelia|tgv ?m\\b|regio ?2n|r[ée]giolis|r[ée]gio ?2n|omneo|coradia|z ?2n|corail|euroduplex|velaro|e320|eurostar)", options: .caseInsensitive)
        var byKey: String?, byValue: String?
        func walk(_ value: Any, key: String, depth: Int) {
            guard depth < 6 else { return }
            if let dict = value as? [String: Any] {
                for (k, v) in dict { walk(v, key: k, depth: depth + 1) }
            } else if let list = value as? [Any] {
                for v in list.prefix(30) { walk(v, key: key, depth: depth + 1) }
            } else if let text = value as? String {
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty, t.count <= 80 else { return }
                let r = NSRange(t.startIndex..., in: t), kr = NSRange(key.startIndex..., in: key)
                if byValue == nil, valuePattern.firstMatch(in: t, range: r) != nil { byValue = t }
                if byKey == nil, keyPattern.firstMatch(in: key, range: kr) != nil,
                   t.rangeOfCharacter(from: .letters) != nil, !t.hasPrefix("http") { byKey = t }
            }
        }
        for object in objects { walk(object, key: "", depth: 0) }
        return byValue ?? byKey
    }
}
