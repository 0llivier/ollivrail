import SwiftUI
import MapKit
import WebKit
import UserNotifications
import Security

struct HomeView: View {
    @EnvironmentObject var store: RailStore
    @State private var origin: Station?
    @State private var destination: Station?
    @State private var choosingOrigin = true
    @State private var picker = false
    @State private var results = false
    @State private var archivedResults = false
    @State private var sncfOffers = false
    @State private var trainlineBooking = false
    @State private var date = Date()
    private var matches: [Ticket] {
        store.tickets.filter {
            $0.origin.searchKey == origin?.name.searchKey && $0.destination.searchKey == destination?.name.searchKey &&
            Calendar.current.isDate($0.departureDate, inSameDayAs: date)
        }.sorted { $0.departure < $1.departure }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RailCard {
                    VStack(spacing: 14) {
                        stationButton("Départ", station: origin, icon: "scope", isOrigin: true)
                        HStack { Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
                            Button { swap(&origin, &destination) } label: { Image(systemName: "arrow.up.arrow.down").padding(9) }
                                .background(.white.opacity(0.06), in: Circle()).accessibilityLabel("Inverser le trajet")
                        }
                        stationButton("Arrivée", station: destination, icon: "circle.inset.filled", isOrigin: false)
                    }
                }
                DatePicker("Date du trajet", selection: $date, displayedComponents: [.date]).font(.subheadline)
                if let origin, let destination {
                    if origin.id == destination.id {
                        Text("Choisis deux gares différentes.").foregroundStyle(.secondary)
                    } else {
                        LiveRouteResultsView(origin: origin, destination: destination, date: date, embedded: true)
                            .id(origin.id + "|" + destination.id + "|" + railServiceDate(date))
                            .frame(minHeight: 420, idealHeight: 560, maxHeight: 640)
                    }
                } else {
                    Text("Choisis ton départ et ton arrivée : les trajets s’affichent automatiquement.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Button { sncfOffers = true } label: {
                    BookingEntryCard(origin: origin?.name, destination: destination?.name)
                }.buttonStyle(.plain)
                Button { trainlineBooking = true } label: {
                    TrainlineBookingCard()
                }.buttonStyle(.plain)
            }.padding(18)
        }
        .sheet(isPresented: $picker) {
            StationPicker { station in
                if choosingOrigin { origin = station } else { destination = station }
            }
        }
        .sheet(isPresented: $results) {
            if let origin, let destination { LiveRouteResultsView(origin: origin, destination: destination, date: date) }
        }
        .sheet(isPresented: $archivedResults) { SavedTicketsSheet(title: "Trajets enregistrés", tickets: matches) }
        .sheet(isPresented: $trainlineBooking) {
            TrainlineSheet(url: URL(string: "https://www.thetrainline.com/fr")!)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $sncfOffers) {
            BookingSheet(origin: origin?.name, destination: destination?.name, date: date)
                .presentationDragIndicator(.visible)
        }
    }
    private func stationButton(_ title: String, station: Station?, icon: String, isOrigin: Bool) -> some View {
        Button { choosingOrigin = isOrigin; picker = true } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption).foregroundStyle(.secondary)
                    Text(station?.name ?? "Choisir une gare").font(.headline)
                }
                Spacer()
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(.plain)
    }
}

struct StationTile: View {
    let station: Station
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Map(initialPosition: .region(MKCoordinateRegion(center: station.coordinate, latitudinalMeters: 1100, longitudinalMeters: 1100)), interactionModes: []) {
                Annotation(station.name, coordinate: station.coordinate) { Image(systemName: "tram.fill").foregroundStyle(.gray) }
            }.mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll)).saturation(0).allowsHitTesting(false)
                .environment(\.colorScheme, .light)
            LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.95)], startPoint: .top, endPoint: .bottom)
            Text(station.name).font(.subheadline.bold()).foregroundStyle(.black.opacity(0.8)).padding(10)
        }.frame(height: 93).clipShape(RoundedRectangle(cornerRadius: 15))
    }
}

struct StationPicker: View {
    @EnvironmentObject var store: RailStore
    @Environment(\.dismiss) var dismiss
    @State private var search = ""
    @State private var online: [Station] = []
    @State private var onlineError = false
    let onSelect: (Station) -> Void
    private var matches: [Station] {
        let local = store.stations.filter { search.isEmpty || $0.name.searchKey.contains(search.searchKey) }
        let ids = Set(local.map(\.id))
        return local + online.filter { !ids.contains($0.id) }
    }
    var body: some View {
        NavigationStack {
            List(matches) { station in
                Button { store.register(station); onSelect(station); dismiss() } label: {
                    Label(station.name, systemImage: "tram.fill")
                }
            }.searchable(text: $search, prompt: "Rechercher une gare")
                .navigationTitle("Choisir une gare")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } } }
                .safeAreaInset(edge: .bottom) { Text(onlineError ? "Recherche en ligne indisponible · gares locales affichées" : "Gares enregistrées et recherche en ligne à partir de 2 caractères").font(.caption).foregroundStyle(.secondary).padding() }
                .task(id: search) {
                    online = []; onlineError = false
                    guard search.trimmingCharacters(in: .whitespaces).count >= 2 else { return }
                    do {
                        try await Task.sleep(for: .milliseconds(350))
                        let results = try await RailAPI.search(search)
                        try Task.checkCancellation()
                        online = results
                    } catch {
                        if !Task.isCancelled { onlineError = true }
                    }
                }
        }
    }
}

struct StationsView: View {
    @EnvironmentObject var store: RailStore
    @State private var search = ""
    @State private var selection: Station?
    @State private var showMap = false
    @State private var online: [Station] = []
    @State private var onlineError = false
    @State private var editMode: EditMode = .inactive
    @State private var renaming: Station?
    @State private var newName = ""
    @State private var deleting: Station?
    var stations: [Station] {
        let local = store.stations.filter { search.isEmpty || $0.name.searchKey.contains(search.searchKey) }
        let ids = Set(local.map(\.id))
        return local + online.filter { !ids.contains($0.id) }
    }
    var body: some View {
        VStack(spacing: 15) {
            HStack {
                HStack { Image(systemName: "magnifyingglass"); TextField("Rechercher une gare", text: $search) }
                    .padding(13).background(RailTheme.card, in: RoundedRectangle(cornerRadius: 15))
                if !showMap && search.isEmpty {
                    Button { withAnimation { editMode = editMode.isEditing ? .inactive : .active } } label: {
                        Group {
                            if editMode.isEditing { Text("OK").font(.subheadline.bold()) }
                            else { Image(systemName: "arrow.up.arrow.down") }
                        }.frame(minWidth: 20).padding(13)
                    }
                    .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 15))
                    .accessibilityLabel(editMode.isEditing ? "Terminer" : "Modifier l’ordre des gares")
                }
                Button { showMap.toggle(); editMode = .inactive } label: { Image(systemName: showMap ? "list.bullet" : "map").padding(13) }
                    .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 15))
                    .accessibilityLabel(showMap ? "Liste des gares" : "Carte des gares")
            }.padding(.horizontal, 18)
            if showMap {
                Map {
                    ForEach(stations) { station in
                        Annotation(station.name, coordinate: station.coordinate) {
                            Button { store.register(station); selection = station } label: { Image(systemName: "tram.fill").padding(8).background(RailTheme.card, in: Circle()) }
                        }
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 20)).padding(.horizontal, 18)
            } else if search.isEmpty {
                List {
                    ForEach(store.stations) { station in
                        Button { if !editMode.isEditing { selection = station } } label: {
                            HStack {
                                Text(station.name); Spacer()
                                if store.favoriteIDs.contains(station.id) { Image(systemName: "star.fill").font(.caption).foregroundStyle(.secondary) }
                                if !editMode.isEditing { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
                            }.padding(.vertical, 8).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(.white.opacity(0.15))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) { deleting = station } label: { Label("Supprimer", systemImage: "trash") }
                            Button { newName = station.name; renaming = station } label: { Label("Modifier", systemImage: "pencil") }.tint(.gray)
                        }
                        .contextMenu {
                            Button { newName = station.name; renaming = station } label: { Label("Renommer", systemImage: "pencil") }
                            Button { store.toggleFavorite(station) } label: {
                                Label(store.favoriteIDs.contains(station.id) ? "Retirer des favoris" : "Ajouter aux favoris", systemImage: "star")
                            }
                            Button(role: .destructive) { deleting = station } label: { Label("Supprimer", systemImage: "trash") }
                        }
                    }
                    .onMove { store.moveStations(from: $0, to: $1) }
                    .onDelete { offsets in deleting = offsets.first.map { store.stations[$0] } }
                }
                .listStyle(.plain).scrollContentBackground(.hidden)
                .environment(\.editMode, $editMode)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(stations) { station in
                            Button { store.register(station); selection = station } label: {
                                HStack {
                                    Text(station.name); Spacer()
                                    if store.favoriteIDs.contains(station.id) { Image(systemName: "star.fill").font(.caption).foregroundStyle(.secondary) }
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 18)
                            }.buttonStyle(.plain)
                            Divider()
                        }
                    }.padding(.horizontal, 18)
                }
            }
            if onlineError { Text("Recherche en ligne indisponible · gares locales affichées").font(.caption).foregroundStyle(.secondary).padding(.horizontal) }
        }.sheet(item: $selection) { StationDetail(station: $0) }
            .alert("Renommer la gare", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Nom de la gare", text: $newName)
                Button("Annuler", role: .cancel) { renaming = nil }
                Button("Enregistrer") { if let station = renaming { store.renameStation(station.id, to: newName) }; renaming = nil }
            }
            .confirmationDialog("Supprimer \(deleting?.name ?? "cette gare") ?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button("Supprimer", role: .destructive) { if let station = deleting { store.deleteStations([station.id]) }; deleting = nil }
                Button("Annuler", role: .cancel) { deleting = nil }
            } message: {
                Text("La gare disparaît de la liste. Tu pourras la retrouver avec la recherche.")
            }
            .task(id: search) {
                online = []; onlineError = false
                guard search.trimmingCharacters(in: .whitespaces).count >= 2 else { return }
                do {
                    try await Task.sleep(for: .milliseconds(350))
                    let results = try await RailAPI.search(search)
                    try Task.checkCancellation()
                    online = results
                } catch { if !Task.isCancelled { onlineError = true } }
            }
    }
}

struct StationDetail: View {
    let station: Station
    var startAtNow = false
    @EnvironmentObject var store: RailStore
    @Environment(\.dismiss) var dismiss
    @State private var ticket: Ticket?
    @State private var section = 0
    private var departures: [Ticket] {
        store.tickets.filter { $0.origin.searchKey == station.name.searchKey }.sorted { $0.departure > $1.departure }
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Dans cette gare", selection: $section) {
                    Text("Trains").tag(0); Text("Plan").tag(1)
                }.pickerStyle(.segmented).padding(.horizontal)
                if section == 0 { LiveStationBoardView(station: station, startAtNow: startAtNow) }
                if section == 1 {
                    Map(initialPosition: .region(.init(center: station.coordinate, latitudinalMeters: 1500, longitudinalMeters: 1500))) {
                        Marker(station.name, coordinate: station.coordinate)
                    }.mapControls { MapCompass(); MapScaleView() }.clipShape(RoundedRectangle(cornerRadius: 18)).padding()
                }
            }.background(RailTheme.background).navigationTitle(station.name).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { store.toggleFavorite(station) } label: { Image(systemName: store.favoriteIDs.contains(station.id) ? "star.fill" : "star") }
                            .accessibilityLabel(store.favoriteIDs.contains(station.id) ? "Retirer des favoris" : "Ajouter aux favoris")
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Fermer") { dismiss() } }
                }
                .sheet(item: $ticket) { TicketDetail(ticket: $0) }
        }
    }
}

struct SavedTicketsSheet: View {
    let title: String
    let tickets: [Ticket]
    @Environment(\.dismiss) var dismiss
    @State private var selection: Ticket?
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if tickets.isEmpty { EmptyState(title: "Aucun trajet conservé", message: "Aucun billet enregistré ne correspond à cette gare, cette destination et cette date.") }
                    ForEach(tickets) { ticket in
                        Button { selection = ticket } label: { TicketCard(ticket: ticket) }.buttonStyle(.plain)
                    }
                }.padding()
            }.background(RailTheme.background).navigationTitle(title).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fermer") { dismiss() } } }
                .sheet(item: $selection) { TicketDetail(ticket: $0) }
        }
    }
}



// MARK: - Réservation SNCF Connect

/// Entry card on the home screen: dark card with a champagne-gold accent.
struct BookingEntryCard: View {
    let origin: String?
    let destination: String?
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(RailTheme.gold).frame(width: 44, height: 44)
                Image(systemName: "qrcode").font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.82))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Réserver un billet").font(.system(size: 17, weight: .semibold))
                if let origin, let destination {
                    Text("\(origin) → \(destination)").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text("Prix SNCF Connect avec vos cartes").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "arrow.up.right").font(.system(size: 14, weight: .bold))
                .foregroundStyle(RailTheme.gold)
                .frame(width: 32, height: 32)
                .background(.white.opacity(0.06), in: Circle())
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 21)
                .fill(LinearGradient(colors: [Color(red: 0.13, green: 0.11, blue: 0.07), RailTheme.card],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .overlay(RoundedRectangle(cornerRadius: 21).stroke(Color(red: 0.88, green: 0.74, blue: 0.47).opacity(0.45), lineWidth: 1))
    }
}

/// Booking sheet: OllivRail header, then the official SNCF Connect search.
struct BookingSheet: View {
    let origin: String?
    let destination: String?
    let date: Date
    @Environment(\.dismiss) private var dismiss
    @State private var loaded = false
    @StateObject private var navigator = WebNavigator()
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    OllivRailWordmark()
                    Spacer()
                    HStack(spacing: 8) {
                        navButton("chevron.left", label: "Page précédente", enabled: navigator.canGoBack) { navigator.back() }
                        navButton("chevron.right", label: "Page suivante", enabled: navigator.canGoForward) { navigator.forward() }
                        navButton("arrow.clockwise", label: "Actualiser", enabled: loaded) { navigator.reload() }
                    }
                    .padding(.trailing, 4)
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.system(size: 14, weight: .bold))
                            .foregroundStyle(RailTheme.ink)
                            .frame(width: 34, height: 34)
                            .background(.white.opacity(0.10), in: Circle())
                    }.accessibilityLabel("Fermer")
                }
                Text("Réserver").font(.system(size: 30, weight: .bold))
            }
            .padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 16)

            ZStack {
                SNCFOffersWebContent(navigator: navigator) { withAnimation(.easeOut(duration: 0.3)) { loaded = true } }
                    .opacity(loaded ? 1 : 0)
                if !loaded {
                    VStack(spacing: 12) {
                        ProgressView().tint(Color(red: 0.90, green: 0.76, blue: 0.48))
                        Text("Connexion à SNCF Connect…").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .background(Color(red: 0.957, green: 0.961, blue: 0.969))
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26))
            .overlay(alignment: .bottom) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                    Text("Paiement sécurisé sur le site officiel SNCF Connect")
                }
                .font(.caption2.weight(.medium)).foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(.black.opacity(0.72), in: Capsule())
                .padding(.bottom, 10)
                .opacity(loaded ? 1 : 0)
                .allowsHitTesting(false)
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .background(RailTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
    private func navButton(_ icon: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .bold))
                .foregroundStyle(enabled ? Color(red: 0.90, green: 0.76, blue: 0.48) : RailTheme.ink.opacity(0.25))
                .frame(width: 34, height: 34)
                .background(.white.opacity(enabled ? 0.10 : 0.05), in: Circle())
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
    private func chip(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.semibold)).lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(.white.opacity(0.08), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.10)))
    }
}


// MARK: - Raccourci Trainline

enum TrainlineShortcut {
    static let defaultLink = "https://www.thetrainline.com/book/results?journeySearchType=single&origin=urn%3Atrainline%3Ageneric%3Aloc%3A4924&destination=urn%3Atrainline%3Ageneric%3Aloc%3A33317&outwardDate=2026-12-05T11%3A00%3A00&outwardDateType=departAfter&selectedTab=train&splitSave=true&lang=fr&transportModes%5B%5D=mixed&directSearch=true&dpiCookieId=ZP65MK74292IWWT4VIOIEKK3A&partnershipType=accommodation&partnershipSelection=false"
    /// Same search the other way round (Montpellier → Paris), to be adjusted by long press.
    static let defaultReturnLink = "https://www.thetrainline.com/book/results?journeySearchType=single&origin=urn%3Atrainline%3Ageneric%3Aloc%3A33317&destination=urn%3Atrainline%3Ageneric%3Aloc%3A4924&outwardDate=2026-12-05T17%3A00%3A00&outwardDateType=departAfter&selectedTab=train&lang=fr&transportModes%5B%5D=mixed&directSearch=true"
    /// « sam. 5 déc. · 11:00 » read from outwardDate.
    static func when(_ link: String) -> String? {
        guard let raw = URLComponents(string: link)?.queryItems?.first(where: { $0.name == "outwardDate" })?.value else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        guard let date = f.date(from: raw) else { return nil }
        let out = DateFormatter(); out.locale = Locale(identifier: "fr_FR")
        out.timeZone = TimeZone(identifier: "Europe/Paris"); out.dateFormat = "EEE d MMM · HH:mm"
        return out.string(from: date)
    }
    static func route(_ link: String) -> String {
        let items = URLComponents(string: link)?.queryItems ?? []
        let names = ["4924": "Paris Gare de Lyon", "33317": "Montpellier Sud-de-France"]
        func name(_ key: String) -> String? {
            guard let v = items.first(where: { $0.name == key })?.value, let id = v.split(separator: ":").last else { return nil }
            return names[String(id)]
        }
        if let o = name("origin"), let d = name("destination") { return o + " → " + d }
        return "Recherche enregistrée"
    }
}

struct TrainlineShortcutCard: View {
    var title = "Mon trajet sur Trainline"
    let link: String
    var watch: TrainlineWatch.State? = nil
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(Color(red: 0.0, green: 0.78, blue: 0.67)).frame(width: 44, height: 44)
                Image(systemName: "magnifyingglass").font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 17, weight: .semibold))
                Text(TrainlineShortcut.route(link) + (TrainlineShortcut.when(link).map { " · " + $0 } ?? ""))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let watch {
                    Label(watch.text, systemImage: watch.zeros.isEmpty ? "bell.fill" : "bell.badge.fill")
                        .font(.caption.weight(.semibold)).lineLimit(1)
                        .foregroundStyle(watch.zeros.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.green))
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "arrow.up.right").font(.system(size: 14, weight: .bold)).foregroundStyle(.secondary)
        }
        .padding(16)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 21))
        .overlay(RoundedRectangle(cornerRadius: 21).stroke(.white.opacity(0.10)))
    }
}


/// Trainline inside OllivRail with its own persistent web storage:
/// cookies and sign-in are kept between openings.
struct TrainlineSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var navigator = WebNavigator()
    @State private var loaded = false
    private let teal = Color(red: 0.0, green: 0.78, blue: 0.67)
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Trainline").font(.system(size: 22, weight: .bold))
                Spacer()
                nav("chevron.left", "Page précédente", navigator.canGoBack) { navigator.back() }
                nav("chevron.right", "Page suivante", navigator.canGoForward) { navigator.forward() }
                nav("arrow.clockwise", "Actualiser", loaded) { navigator.reload() }
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .bold)).foregroundStyle(RailTheme.ink)
                        .frame(width: 34, height: 34).background(.white.opacity(0.10), in: Circle())
                }.accessibilityLabel("Fermer")
            }
            .padding(.horizontal, 18).padding(.top, 20).padding(.bottom, 12)
            ZStack {
                TrainlineWebContent(url: url, navigator: navigator) {
                    withAnimation(.easeOut(duration: 0.3)) { loaded = true }
                }
                .opacity(loaded ? 1 : 0)
                if !loaded { ProgressView().tint(teal) }
            }
            .background(Color.white)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24))
            .ignoresSafeArea(edges: .bottom)
        }
        .background(RailTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onDisappear { Task { await TrainlineBrowser.shared.saveCookies() } }
    }
    static let storeID = UUID(uuidString: "6B1F2C3D-7A44-4E61-9C2E-5D0A7B3E9F11")!
    private func nav(_ icon: String, _ label: String, _ enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .bold))
                .foregroundStyle(enabled ? teal : RailTheme.ink.opacity(0.25))
                .frame(width: 34, height: 34).background(.white.opacity(enabled ? 0.10 : 0.05), in: Circle())
        }.disabled(!enabled).accessibilityLabel(label)
    }
}

struct PersistentWebContent: UIViewRepresentable {
    let url: URL
    let storeID: UUID
    var navigator: WebNavigator? = nil
    var onLoaded: () -> Void = {}
    func makeCoordinator() -> Coordinator { Coordinator(onLoaded: onLoaded) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: storeID)   // persistent
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.customUserAgent = nil
        navigator?.attach(view)
        view.load(URLRequest(url: url))
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let onLoaded: () -> Void
        init(onLoaded: @escaping () -> Void) { self.onLoaded = onLoaded }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onLoaded() }
        // Sign-in pop-ups (Apple, Google…) open in the same view, sharing its cookies.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.targetFrame == nil { webView.load(action.request) }
            return nil
        }
    }
}


/// One Trainline web view for the whole life of the app (the sign-in stays in
/// memory between openings), plus a copy of its cookies in the Keychain so the
/// session survives when iOS closes OllivRail. Session cookies are kept 30 days.
@MainActor final class TrainlineBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = TrainlineBrowser()
    let webView: WKWebView
    private var restored = false
    private var loadedURL: URL?
    var onLoaded: () -> Void = {}
    private static let account = "ollivrail.trainline.cookies"

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: TrainlineSheet.storeID)
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await TrainlineBrowser.shared.saveCookies() }
        }
    }

    func open(_ url: URL) async {
        await ensureRestored()
        if loadedURL != url || webView.url == nil {
            loadedURL = url
            webView.load(URLRequest(url: url))
        } else {
            onLoaded()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onLoaded()
        Task { await saveCookies() }
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }

    func saveCookies() async {
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let list: [[String: Any]] = cookies.filter { $0.domain.contains("trainline") }.compactMap { cookie in
            guard let props = cookie.properties else { return nil }
            var out: [String: Any] = [:]
            for (k, v) in props { out[k.rawValue] = v is Date || v is String || v is NSNumber ? v : "\(v)" }
            return out
        }
        guard !list.isEmpty, let data = try? PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0) else { return }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: Self.account]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    func ensureRestored() async { if !restored { await restoreCookies(); restored = true } }
    private func restoreCookies() async {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: Self.account,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else { return }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for entry in list {
            var props: [HTTPCookiePropertyKey: Any] = [:]
            for (k, v) in entry { props[HTTPCookiePropertyKey(rawValue: k)] = v }
            if let expires = props[.expires] as? Date, expires < Date() { continue }
            if props[.expires] == nil { props[.expires] = Date().addingTimeInterval(30 * 86_400); props[.discard] = nil }
            if let cookie = HTTPCookie(properties: props) { await store.setCookie(cookie) }
        }
    }
}

struct TrainlineWebContent: UIViewRepresentable {
    let url: URL
    var navigator: WebNavigator? = nil
    var onLoaded: () -> Void = {}
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        let web = TrainlineBrowser.shared.webView
        web.removeFromSuperview()
        web.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            web.topAnchor.constraint(equalTo: container.topAnchor),
            web.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        navigator?.attach(web)
        TrainlineBrowser.shared.onLoaded = onLoaded
        Task { await TrainlineBrowser.shared.open(url) }
        return container
    }
    func updateUIView(_ view: UIView, context: Context) {}
}


// MARK: - Surveillance Trainline (billets à 0 €)

/// Opens the saved Trainline searches in a hidden page (same sign-in as the
/// Trainline window), reads each train's 2nd and 1st class price, and
/// notifies when a train is offered at 0 €.
@MainActor final class TrainlineWatch: NSObject, ObservableObject, WKNavigationDelegate {
    static let shared = TrainlineWatch()
    struct Train: Codable, Hashable { let dep, arr, price: String }
    struct State: Codable {
        var on = true
        var zeros: [Train] = []
        var checkedAt: Date?
        var error: String?
        var text: String {
            if !zeros.isEmpty { return "0 € : " + zeros.map { "\($0.dep) → \($0.arr)" }.joined(separator: ", ") }
            if let error { return "Surveillance 0 € : \(error)" }
            if let checkedAt { return "Surveillance 0 € · aucun · vérifié à \(hour(checkedAt))" }
            return "Surveillance 0 € activée"
        }
    }
    @Published private(set) var states: [String: State] = {
        guard let data = UserDefaults.standard.data(forKey: "ollivrail.trainlineWatch") else { return [:] }
        return (try? JSONDecoder().decode([String: State].self, from: data)) ?? [:]
    }()
    private var webView: WKWebView?
    private var finished: CheckedContinuation<Void, Never>?
    private var running = false
    private var lastRun = Date.distantPast

    func state(_ id: String) -> State? { states[id].flatMap { $0.on ? $0 : nil } }
    func isOn(_ id: String) -> Bool { states[id]?.on == true }
    func toggle(_ id: String) {
        if isOn(id) { states[id] = nil } else { states[id] = State() }
        save()
        if isOn(id) {
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
            Task { await checkAll(force: true) }
        }
    }
    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(states), forKey: "ollivrail.trainlineWatch") }

    private func link(_ id: String) -> URL? {
        let d = UserDefaults.standard
        let raw = id == "aller" ? (d.string(forKey: "ollivrail.trainlineLink.v2") ?? TrainlineShortcut.defaultLink)
                                : (d.string(forKey: "ollivrail.trainlineLink.return") ?? TrainlineShortcut.defaultReturnLink)
        return URL(string: raw)
    }

    /// At most every 5 minutes (unless forced).
    func checkAll(force: Bool = false) async {
        let ids = states.filter { $0.value.on }.map(\.key).sorted()
        guard !ids.isEmpty, !running, force || Date().timeIntervalSince(lastRun) > 5 * 60 else { return }
        running = true; defer { running = false; lastRun = Date() }
        await TrainlineBrowser.shared.ensureRestored()
        for id in ids {
            guard let url = link(id) else { continue }
            var state = states[id] ?? State()
            do {
                let trains = try await read(url)
                var seen = Set<String>()
                let zeros = trains.filter { Self.isZero($0.price) && seen.insert($0.dep + $0.arr).inserted }
                let before = Set(state.zeros.map { $0.dep + $0.arr })
                let fresh = zeros.filter { !before.contains($0.dep + $0.arr) }
                state.zeros = zeros; state.error = nil
                if !fresh.isEmpty { await notify(id, url: url, fresh) }
            } catch {
                state.error = error.localizedDescription
            }
            state.checkedAt = Date()
            if states[id]?.on == true { states[id] = state }
        }
        save()
    }

    static func isZero(_ price: String) -> Bool {
        let digits = price.replacingOccurrences(of: "\u{a0}", with: " ").filter { $0.isNumber || $0 == "," || $0 == "." }
        guard let value = Double(digits.replacingOccurrences(of: ",", with: ".")) else { return false }
        return value == 0
    }

    private func read(_ url: URL) async throws -> [Train] {
        if webView == nil {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = WKWebsiteDataStore(forIdentifier: TrainlineSheet.storeID)
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 1600), configuration: config)
            view.navigationDelegate = self
            webView = view
        }
        let web = webView!
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            finished = c
            web.load(URLRequest(url: url))
            Task { try? await Task.sleep(for: .seconds(25)); self.resumeLoad() }
        }
        let script = """
        for (let i = 0; i < 12; i++) {
          const rows = [...document.querySelectorAll('[data-test]')].filter(e => /^eu-journey-row-\\d+-container$/.test(e.getAttribute('data-test')));
          if (rows.length) {
            return JSON.stringify(rows.map(r => {
              const t = (r.querySelector('[data-test="journey-times"]')?.innerText || '').match(/\\d{2}:\\d{2}/g) || [];
              const std = r.querySelector('[data-test$="-standard-ticket-price"]')?.innerText || '';
              const first = r.querySelector('[data-test$="-first-class-ticket-price"]')?.innerText || '';
              return {dep: t[0] || '', arr: t[t.length - 1] || '', std, first};
            }));
          }
          await new Promise(r => setTimeout(r, 1500));
        }
        return 'NORESULTS';
        """
        let result = (try await web.callAsyncJavaScript(script, arguments: [:], contentWorld: .page) as? String) ?? ""
        guard result.hasPrefix("[") else {
            throw NSError(domain: "Trainline", code: 1, userInfo: [NSLocalizedDescriptionKey: "page non lue"])
        }
        struct Row: Decodable { let dep, arr, std, first: String }
        let rows = try JSONDecoder().decode([Row].self, from: Data(result.utf8))
        return rows.flatMap { row -> [Train] in
            [Train(dep: row.dep, arr: row.arr, price: row.std), Train(dep: row.dep, arr: row.arr, price: row.first)]
                .filter { !$0.price.isEmpty }
        }
    }
    private func resumeLoad() { let c = finished; finished = nil; c?.resume() }
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.resumeLoad() }
    }
    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.resumeLoad() }
    }
    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.resumeLoad() }
    }

    private func notify(_ id: String, url: URL, _ trains: [Train]) async {
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = "🎟️ Billet à 0 € sur Trainline"
        let route = TrainlineShortcut.route(url.absoluteString)
        let list = trains.prefix(3).map { "\($0.dep) → \($0.arr)" }.joined(separator: ", ")
        content.body = "\(id == "aller" ? "Aller" : "Retour") \(route) : \(list). Réserve vite depuis OllivRail."
        content.sound = .default
        content.threadIdentifier = "trainline-" + id
        try? await center.add(UNNotificationRequest(identifier: "trainline-\(id)-\(Date().timeIntervalSince1970)", content: content, trigger: nil))
    }
}


/// « Réserver un billet » with Trainline, same look as the SNCF Connect card.
struct TrainlineBookingCard: View {
    private let teal = Color(red: 0.0, green: 0.78, blue: 0.67)
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(teal).frame(width: 44, height: 44)
                Image(systemName: "qrcode").font(.system(size: 20, weight: .semibold)).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Réserver un billet").font(.system(size: 17, weight: .semibold))
                Text("Trainline, avec votre compte").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Image(systemName: "arrow.up.right").font(.system(size: 14, weight: .bold))
                .foregroundStyle(teal)
                .frame(width: 32, height: 32)
                .background(.white.opacity(0.06), in: Circle())
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 21)
                .fill(LinearGradient(colors: [Color(red: 0.03, green: 0.13, blue: 0.12), RailTheme.card],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .overlay(RoundedRectangle(cornerRadius: 21).stroke(teal.opacity(0.45), lineWidth: 1))
    }
}
