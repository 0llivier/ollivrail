import SwiftUI
import MapKit
import SafariServices

private struct LiveTrainSelection: Identifiable {
    let number: String
    let date: Date
    var id: String { number + railServiceDate(date) }
}

struct LiveStationBoardView: View {
    let station: Station
    @State private var date: Date
    @State private var arrivals = false
    @State private var board: LiveStationBoard?
    @State private var disruptions: LiveStationDisruptions?
    @State private var updated: Date?
    @State private var loading = false
    @State private var error: String?
    @State private var disruptionError: String?
    @State private var selection: LiveTrainSelection?
    @State private var requestID = UUID()
    @State private var loadedKey = ""
    @State private var scrollToNow: Bool
    @State private var officialBoard = false

    init(station: Station, date: Date = Date(), startAtNow: Bool = false) {
        self.station = station
        _date = State(initialValue: date)
        _scrollToNow = State(initialValue: startAtNow)
    }
    /// First train still to come (or that left in the last two minutes).
    private var nowTargetID: LiveStationBoard.BoardTrain.ID? {
        let limit = Date().addingTimeInterval(-120)
        return trains.first { (($0.actualDate ?? $0.scheduledDate) ?? .distantPast) >= limit }?.id
    }
    private var key: String { station.id + railServiceDate(date) }
    private var trains: [LiveStationBoard.BoardTrain] {
        (board?.trains ?? []).filter { ($0.isDeparture ?? true) != arrivals }
            .sorted { ($0.scheduledDate ?? .distantFuture) < ($1.scheduledDate ?? .distantFuture) }
    }
    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                Picker("Tableau des trains", selection: $arrivals) {
                    Text("Départs").tag(false); Text("Arrivées").tag(true)
                }.pickerStyle(.segmented)
                HStack {
                    DatePicker("Date", selection: $date, displayedComponents: .date).labelsHidden()
                        .environment(\.timeZone, TimeZone(identifier: "Europe/Paris")!)
                    Spacer()
                    Button {
                        let paris = TimeZone(identifier: "Europe/Paris") ?? .current
                        var cal = Calendar(identifier: .gregorian); cal.timeZone = paris
                        if !cal.isDate(date, inSameDayAs: Date()) { date = Date() }
                        scrollToNow = true
                    } label: {
                        Text("NOW").font(.subheadline.weight(.heavy)).padding(.horizontal, 14).padding(.vertical, 7)
                            .background(.white.opacity(0.14), in: Capsule())
                    }.buttonStyle(.plain).accessibilityLabel("Aller aux trains de maintenant")
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(loading).accessibilityLabel("Actualiser le tableau")
                }
                Button { officialBoard = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "rectangle.grid.1x2.fill").foregroundStyle(Color(red: 0.90, green: 0.76, blue: 0.48))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Tableau officiel de la gare").font(.subheadline.weight(.semibold))
                            Text("Gares & Connexions · voies, retards et motifs").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                }.buttonStyle(.plain)
                if loading { ProgressView("Actualisation…").frame(maxWidth: .infinity) }
                if let error { RailServiceNotice(message: error, isError: true) }
                if let disruptionError { RailServiceNotice(message: "Perturbations indisponibles : \(disruptionError)", isError: true) }
                if let board {
                    RailServiceNotice(message: "Horaires en ligne. Les voies et horaires actualisés s’affichent lorsqu’ils sont fournis.")
                    if trains.isEmpty {
                        EmptyState(title: arrivals ? "Aucune arrivée communiquée" : "Aucun départ communiqué", message: "Le service n’a pas renvoyé de train pour cette gare et cette date.")
                    }
                    ForEach(trains) { train in
                        Button { selection = .init(number: train.trainNo, date: date) } label: {
                            boardRow(train)
                        }.buttonStyle(.plain).id(train.id)
                        Divider()
                    }
                    if !board.trains.isEmpty { Text("\(trains.count) train(s) communiqué(s)").font(.caption).foregroundStyle(.secondary) }
                }
                RailServiceTimestamp(updated: updated)
            }.padding(18)
        }.refreshable { await load() }
            .onChange(of: scrollToNow) { _, _ in jumpToNow(proxy) }
            .onChange(of: loadedKey) { _, _ in jumpToNow(proxy) }
            .onChange(of: arrivals) { _, _ in if scrollToNow { jumpToNow(proxy) } }
        }
            .task(id: key) { await load() }
            .sheet(item: $selection) { LiveTrainDetailView(number: $0.number, date: $0.date) }
            .sheet(isPresented: $officialBoard) { SafariSheet(url: garesEtConnexionsURL(for: station)).ignoresSafeArea() }
    }
    private func jumpToNow(_ proxy: ScrollViewProxy) {
        guard scrollToNow, board != nil, loadedKey == key else { return }
        if let target = nowTargetID {
            DispatchQueue.main.async { withAnimation { proxy.scrollTo(target, anchor: .top) } }
        }
        scrollToNow = false
    }
    @ViewBuilder private func boardRow(_ train: LiveStationBoard.BoardTrain) -> some View {
        let events = disruptions?.disruptions.filter { $0.trainNo == train.trainNo } ?? []
        let cancelled = train.isCancelled || events.contains(where: \.isCancelled)
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(train.scheduledDate.map(hour) ?? "—").font(.title3.bold()).monospacedDigit().strikethrough(cancelled)
                if !cancelled, let actual = train.actualDate {
                    Text(hour(actual)).font(.subheadline.bold()).foregroundStyle(.orange).monospacedDigit()
                }
            }.frame(width: 58, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                Text((arrivals ? train.primaryOrigin : train.primaryDestination) ?? "Destination non communiquée").font(.headline)
                Text("\(train.serviceName) \(train.trainNo)").font(.subheadline).foregroundStyle(.secondary)
                if cancelled { Text("Supprimé").font(.caption.bold()).foregroundStyle(.red) }
                else if let delay = train.delayMin, delay > 0 { Text("Retard de \(railDelay(delay))").font(.caption.bold()).foregroundStyle(.orange) }
                else if let event = events.first { Text(event.title).font(.caption.bold()).foregroundStyle(.orange) }
                else if train.actualDate == nil { Text("Horaire théorique").font(.caption).foregroundStyle(.secondary) }
                if let motif = events.lazy.compactMap(\.motif).first {
                    Label(motif, systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            VStack(spacing: 4) {
                Text("Voie").font(.caption).foregroundStyle(.secondary)
                Text(train.voie?.value.isEmpty == false ? train.voie!.value : "—").font(.headline)
            }.accessibilityElement(children: .combine)
        }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
    }
    @MainActor private func load() async {
        let token = UUID(); requestID = token
        let requestedKey = key
        if loadedKey != requestedKey { board = nil; disruptions = nil; updated = nil }
        loading = true; error = nil; disruptionError = nil
        async let boardResult = railLoadResult { try await LiveRailService.board(stationCode: station.id, date: date) }
        async let disruptionResult = railLoadResult { try await LiveRailService.stationDisruptions(stationCode: station.id, date: date) }
        let (boardResponse, disruptionResponse) = await (boardResult, disruptionResult)
        guard requestID == token, !Task.isCancelled else { return }
        loading = false
        switch boardResponse {
        case .success(let value): board = value; updated = Date(); loadedKey = requestedKey
        case .failure(let failure): error = failure.localizedDescription
        }
        switch disruptionResponse {
        case .success(let value): disruptions = value
        case .failure(let failure): disruptions = nil; disruptionError = failure.localizedDescription
        }
    }
}

struct LiveRouteResultsView: View {
    let origin, destination: Station
    let embedded: Bool
    @State private var date: Date
    @Environment(\.dismiss) private var dismiss
    @State private var response: LiveItineraryResponse?
    @State private var updated: Date?
    @State private var error: String?
    @State private var loading = false
    @State private var directOnly = false
    @State private var selection: LiveTrainSelection?
    @State private var requestID = UUID()
    @State private var loadedKey = ""

    init(origin: Station, destination: Station, date: Date, embedded: Bool = false) {
        self.embedded = embedded
        self.origin = origin; self.destination = destination
        _date = State(initialValue: date)
    }
    private var key: String { origin.id + destination.id + railServiceDate(date) }
    private var itineraries: [LiveItineraryResponse.Itinerary] {
        (response?.itineraries ?? []).filter { !directOnly || $0.numTransfers == 0 }
            .sorted { ($0.legs.first?.depMs ?? 0) < ($1.legs.first?.depMs ?? 0) }
    }
    var body: some View {
        Group {
            if embedded { routeContent }
            else { NavigationStack { routeContent } }
        }
    }
    private var routeContent: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Text("\(origin.name) → \(destination.name)").font(.title2.bold())
                    if !embedded {
                        DatePicker("Date du trajet", selection: $date, displayedComponents: .date)
                            .environment(\.timeZone, TimeZone(identifier: "Europe/Paris")!)
                    }
                    Toggle("Trains directs seulement", isOn: $directOnly)
                    if loading { ProgressView("Recherche des trajets…").frame(maxWidth: .infinity) }
                    if let error { RailServiceNotice(message: error, isError: true) }
                    if let response {
                        RailServiceNotice(message: response.mode == "tgvmax" ? "Résultats TGVmax en ligne. L’éligibilité indiquée ne constitue pas une réservation." : "Résultats en ligne. La couverture dépend des données du service.")
                        if itineraries.isEmpty {
                            EmptyState(title: "Aucun trajet communiqué", message: "Essayez une autre date ou désactivez le filtre des trains directs.")
                        }
                        ForEach(itineraries) { itinerary in
                            itineraryCard(itinerary)
                        }
                    }
                    RailServiceTimestamp(updated: updated)
                }.padding(18)
            }.background(RailTheme.background)
                .navigationTitle("Itinéraires").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Fermer") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                            .disabled(loading).accessibilityLabel("Actualiser les itinéraires")
                    }
                }
                .refreshable { await load() }.task(id: key) { await load() }
                .sheet(item: $selection) { LiveTrainDetailView(number: $0.number, date: $0.date) }
    }
    private func itineraryCard(_ itinerary: LiveItineraryResponse.Itinerary) -> some View {
        RailCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(itinerary.departureTime) → \(itinerary.arrivalTime)").font(.title3.bold()).monospacedDigit()
                    Spacer()
                    Text(railDuration(itinerary.totalDurationMin)).font(.subheadline)
                }
                HStack {
                    Text(itinerary.numTransfers == 0 ? "Direct" : "\(itinerary.numTransfers) correspondance(s)")
                    Spacer()
                    if response?.mode == "tgvmax", let eligible = itinerary.isFullyEligible {
                        Text(eligible ? "Éligible TGVmax" : "Éligibilité partielle ou absente")
                            .foregroundStyle(eligible ? Color.green : Color.secondary)
                    }
                }.font(.caption)
                ForEach(itinerary.legs) { leg in
                    Button { selection = .init(number: leg.trainNo, date: leg.departureDate) } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text("\(leg.trainType ?? "Train") \(leg.trainNo)").font(.subheadline.bold())
                                Spacer(); Image(systemName: "chevron.right").font(.caption)
                            }
                            Text("\(hour(leg.departureDate))  \(leg.fromName)")
                            Text("\(hour(leg.arrivalDate))  \(leg.toName)")
                        }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                    if leg.id != itinerary.legs.last?.id { Divider() }
                }
                Text("Horaires théoriques · ouvrez un train pour ses perturbations").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    @MainActor private func load() async {
        let token = UUID(); requestID = token
        let requestedKey = key
        if loadedKey != requestedKey { response = nil; updated = nil }
        loading = true; error = nil
        do {
            let value = try await LiveRailService.itineraries(origin: origin, destination: destination, date: date)
            guard requestID == token, !Task.isCancelled else { return }
            response = value; updated = Date(); loadedKey = requestedKey
        } catch {
            guard requestID == token, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
}

struct LiveTrainDetailView: View {
    let number: String
    let date: Date
    var onFollow: ((TrainSchedule) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var schedule: TrainSchedule?
    @State private var disruptions: LiveTrainDisruptions?
    @State private var updated: Date?
    @State private var loading = false
    @State private var error: String?
    @State private var disruptionError: String?
    @State private var requestID = UUID()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(day(date)).foregroundStyle(.secondary)
                    if loading { ProgressView("Actualisation du train…").frame(maxWidth: .infinity) }
                    if let error { RailServiceNotice(message: error, isError: true) }
                    if let schedule {
                        Text("\(schedule.primaryOrigin ?? schedule.stops.first?.name ?? "Départ") → \(schedule.primaryDestination ?? schedule.stops.last?.name ?? "Arrivée")")
                            .font(.title2.bold())
                        if let onFollow {
                            Button { onFollow(schedule); dismiss() } label: {
                                Label("Suivre ce train", systemImage: "location.fill").frame(maxWidth: .infinity).padding(12)
                            }.buttonStyle(.borderedProminent)
                        }
                    }
                    if let disruptionError { RailServiceNotice(message: "Perturbations indisponibles : \(disruptionError)", isError: true) }
                    if let disruptions { disruptionsCard(disruptions) }
                    if let schedule {
                        if schedule.stops.contains(where: { $0.lat != nil && $0.lon != nil }) {
                            Text("Carte des arrêts").font(.headline)
                            Map {
                                ForEach(Array(schedule.stops.enumerated()), id: \.offset) { _, stop in
                                    if let latitude = stop.lat, let longitude = stop.lon,
                                       (-90...90).contains(latitude), (-180...180).contains(longitude) {
                                        Marker(stop.name, coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
                                    }
                                }
                            }.mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
                                .mapControls { MapCompass(); MapScaleView() }
                                .frame(height: 230).clipShape(RoundedRectangle(cornerRadius: 18))
                        }
                        Text("Arrêts et horaires théoriques").font(.headline)
                        RailCard {
                            VStack(spacing: 0) {
                                ForEach(Array(schedule.stops.enumerated()), id: \.offset) { index, stop in
                                    HStack(alignment: .top, spacing: 14) {
                                        VStack(alignment: .trailing, spacing: 3) {
                                            Text(railISODate(stop.departureTime ?? stop.arrivalTime).map(hour) ?? "—").font(.headline).monospacedDigit()
                                            if let arrival = railISODate(stop.arrivalTime), let departure = railISODate(stop.departureTime), arrival != departure {
                                                Text("arr. \(hour(arrival))").font(.caption).foregroundStyle(.secondary)
                                            }
                                        }.frame(width: 70, alignment: .trailing)
                                        Image(systemName: index == 0 || index == schedule.stops.count - 1 ? "circle.inset.filled" : "circle.fill").font(.caption).padding(.top, 3)
                                        Text(stop.name).font(.subheadline.weight(.medium))
                                        Spacer(minLength: 0)
                                    }.padding(.vertical, 12)
                                    if index < schedule.stops.count - 1 { Divider() }
                                }
                            }
                        }
                        if schedule.stops.isEmpty { EmptyState(title: "Arrêts indisponibles", message: "Le service ne communique pas les arrêts de ce train à cette date.") }
                    }
                    RailServiceTimestamp(updated: updated)
                }.padding(18)
            }.background(RailTheme.background)
                .navigationTitle("Train \(number)").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Fermer") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                            .disabled(loading).accessibilityLabel("Actualiser ce train")
                    }
                }.refreshable { await load() }.task { await load() }
        }
    }
    private func disruptionsCard(_ value: LiveTrainDisruptions) -> some View {
        RailCard {
            VStack(alignment: .leading, spacing: 12) {
                Label(value.summary.isCancelled ? "Train supprimé" : value.hasDisruptions ? "Circulation perturbée" : "Aucune perturbation signalée", systemImage: value.hasDisruptions ? "exclamationmark.triangle.fill" : "info.circle")
                    .font(.headline).foregroundStyle(value.summary.isCancelled ? Color.red : value.hasDisruptions ? Color.orange : RailTheme.ink)
                if let delay = value.summary.maxDelayMin, value.summary.hasDelays { Text("Retard maximal signalé : \(railDelay(delay))").foregroundStyle(.orange) }
                if let message = value.summary.primaryMessage, !message.isEmpty { Text(message).font(.subheadline) }
                if let motif = value.disruptions.lazy.compactMap(\.motif).first {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Motif").font(.caption.bold()).foregroundStyle(.secondary)
                            Text(motif).font(.subheadline.weight(.semibold))
                        }
                    }
                }
                ForEach(value.disruptions) { event in
                    VStack(alignment: .leading, spacing: 8) {
                        if event.message != value.summary.primaryMessage, let message = event.message { Text(message).font(.subheadline) }
                        if let updated = railISODate(event.updatedAt) { Text("Signalement mis à jour le \(day(updated)) à \(hour(updated))").font(.caption).foregroundStyle(.secondary) }
                        ForEach(Array((event.impactedStops ?? []).enumerated()), id: \.offset) { _, stop in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(stop.label).font(.subheadline.bold())
                                if stop.isRemoved { Text("Arrêt supprimé").foregroundStyle(.red) }
                                if stop.isAdded { Text("Arrêt ajouté").foregroundStyle(.orange) }
                                if let arrival = railISODate(stop.amendedArrivalTime) { Text("Arrivée annoncée : \(hour(arrival))") }
                                if let departure = railISODate(stop.amendedDepartureTime) { Text("Départ annoncé : \(hour(departure))") }
                                if let delay = stop.departureDelayMin ?? stop.arrivalDelayMin, delay > 0 { Text("Retard : \(railDelay(delay))").foregroundStyle(.orange) }
                            }.font(.caption).padding(.vertical, 3)
                        }
                    }
                }
                if !value.hasDisruptions { Text("L’absence de signalement ne garantit pas une circulation à l’heure.").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    @MainActor private func load() async {
        let token = UUID(); requestID = token
        loading = true; error = nil; disruptionError = nil
        async let scheduleResult = railLoadResult { try await RailAPI.train(number, date: railServiceDate(date)) }
        async let disruptionResult = railLoadResult { try await LiveRailService.trainDisruptions(number: number, date: date) }
        let (trainResponse, disruptionResponse) = await (scheduleResult, disruptionResult)
        guard requestID == token, !Task.isCancelled else { return }
        loading = false
        switch trainResponse {
        case .success(let value): schedule = value; updated = Date()
        case .failure(let failure): error = failure.localizedDescription
        }
        switch disruptionResponse {
        case .success(let value): disruptions = value
        case .failure(let failure): disruptions = nil; disruptionError = failure.localizedDescription
        }
    }
}

private struct RailServiceNotice: View {
    let message: String
    var isError = false
    var body: some View {
        Label(message, systemImage: isError ? "exclamationmark.triangle" : "info.circle")
            .font(.caption).foregroundStyle(isError ? Color.orange : Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
private struct RailServiceTimestamp: View {
    let updated: Date?
    var body: some View {
        if let updated {
            Text("Horaires en ligne · consulté le \(day(updated)) à \(hour(updated))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
private func railLoadResult<T>(_ operation: () async throws -> T) async -> Result<T, Error> {
    do { return .success(try await operation()) }
    catch { return .failure(error) }
}


/// Station page on garesetconnexions.sncf, e.g. « Lyon Part Dieu » → lyon-part-dieu.
func garesEtConnexionsURL(for station: Station) -> URL {
    var name = station.name
    if let range = name.range(of: " - Hall", options: .caseInsensitive) { name = String(name[..<range.lowerBound]) }
    let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR")).lowercased()
    let slug = folded.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        .split(separator: "-").joined(separator: "-")
    return URL(string: "https://www.garesetconnexions.sncf/fr/gares-services/\(slug)/horaires")
        ?? URL(string: "https://www.garesetconnexions.sncf/fr/gares-services")!
}

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.preferredControlTintColor = UIColor(red: 0.90, green: 0.76, blue: 0.48, alpha: 1)
        controller.preferredBarTintColor = .black
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
