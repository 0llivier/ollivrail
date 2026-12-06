import CoreSpotlight
import EventKit
import SwiftUI
import Network
import Charts
import MapKit
import CoreLocation

/// Visual themes chosen in the account screen.
enum AppTheme: String, CaseIterable, Identifiable {
    case gold = "Doré", bordeaux = "Bordeaux", retro = "Rétro Corail"
    var id: String { rawValue }
    static var current: AppTheme { AppTheme(rawValue: UserDefaults.standard.string(forKey: "nextstop.theme") ?? "") ?? .gold }
}

enum RailTheme {
    static var background: Color {
        switch AppTheme.current {
        case .gold: return .black
        case .bordeaux: return Color(red: 0.09, green: 0.02, blue: 0.05)
        case .retro: return Color(red: 0.10, green: 0.07, blue: 0.04)
        }
    }
    static var card: Color {
        switch AppTheme.current {
        case .gold: return Color(white: 0.065)
        case .bordeaux: return Color(red: 0.17, green: 0.05, blue: 0.10)
        case .retro: return Color(red: 0.20, green: 0.13, blue: 0.07)
        }
    }
    static let ink = Color(white: 0.96)
    static var accent: Color {
        switch AppTheme.current {
        case .gold: return .white
        case .bordeaux: return Color(red: 0.98, green: 0.66, blue: 0.78)
        case .retro: return Color(red: 1, green: 0.66, blue: 0.28)
        }
    }
    /// Switch colour when on.
    static var switchTint: Color {
        switch AppTheme.current {
        case .gold: return Color(red: 0.90, green: 0.76, blue: 0.48)
        case .bordeaux: return Color(red: 0.85, green: 0.35, blue: 0.55)
        case .retro: return Color(red: 0.95, green: 0.50, blue: 0.15)
        }
    }
}

@main struct OllivRailApp: App {
    @StateObject private var store = RailStore()
    @StateObject private var liveJourney = LiveJourneyService()
    @UIApplicationDelegateAdaptor(OllivRailAppDelegate.self) private var appDelegate
    @AppStorage("nextstop.theme") private var theme = AppTheme.gold.rawValue
    init() { TrainLiveActivityManager.registerBackgroundRefresh() }
    var body: some Scene {
        WindowGroup {
            MainView().environmentObject(store).environmentObject(liveJourney)
                .id(theme)   // a new theme redraws the whole app
                .background(RailTheme.background)
                .preferredColorScheme(.dark)
                .tint(RailTheme.accent)
                // Switches coloured when on: white on black was hard to read.
                .toggleStyle(SwitchToggleStyle(tint: RailTheme.switchTint))
                .environment(\.locale, Locale(identifier: "fr_FR"))
        }
        // Mac: a separate window for a station's departure board (Fenêtre › Tableau des départs, ⌘⇧D).
        WindowGroup("Tableau des départs", id: "board") {
            DepartureBoardWindow().environmentObject(store).environmentObject(liveJourney)
                .background(RailTheme.background).preferredColorScheme(.dark).tint(RailTheme.accent)
                .environment(\.locale, Locale(identifier: "fr_FR"))
        }
    }
}

enum RailTab: String, CaseIterable {
    case home = "Accueil", tickets = "Billets", onway = "OnWay", map = "Carte", train = "Train", station = "En gare"
    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .tickets: return "qrcode"
        case .onway: return "location.fill"
        case .map: return "map.fill"
        case .train: return "tram.fill"
        case .station: return "building.2.fill"
        }
    }
}

struct MainView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var store: RailStore
    @EnvironmentObject var tracker: LiveJourneyService
    @State private var tab: RailTab = .home
    @ObservedObject private var network = NetworkStatus.shared
    @State private var account = false
    @Environment(\.openWindow) private var openWindow
    private var isMac: Bool { ProcessInfo.processInfo.isMacCatalystApp }
    private var tabContent: some View {
        Group {
            switch tab {
            case .home: HomeView()
            case .tickets: TicketsView()
            case .onway: OnWayWorkspace()
            case .map: LiveTrainsMapView()
            case .train: TrainSearchView()
            case .station: StationsView()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                OllivRailWordmark()
                Text(tab.rawValue).font(.headline).foregroundStyle(.secondary)
                if !network.online {
                    Label("Hors ligne", systemImage: "wifi.slash")
                        .font(.caption2.weight(.bold)).foregroundStyle(.orange)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                        .accessibilityLabel("Hors ligne : les données affichées sont celles enregistrées")
                }
                Spacer()
                if tracker.isRunning {
                    Button { tab = .onway } label: { Image(systemName: "record.circle.fill").foregroundStyle(.red) }
                        .accessibilityLabel("Enregistrement en cours — ouvrir OnWay")
                } else if store.isTravelling {
                    Button { RailHaptics.selection(); tab = .onway } label: {
                        Label("En voyage", systemImage: "tram.fill")
                            .font(.caption.weight(.bold)).foregroundStyle(RailTheme.gold)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color(red: 0.95, green: 0.82, blue: 0.52).opacity(0.14), in: Capsule())
                    }.buttonStyle(.plain).accessibilityLabel("Trajet en cours — ouvrir OnWay")
                }
                Button { account = true } label: { Image(systemName: "person.crop.circle").font(.title2) }
                    .accessibilityLabel("Compte NextStop")
            }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8)
            if isMac {
                // Mac: sidebar on the left, content on the right; ⌘1…⌘6 switch sections.
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(RailTab.allCases.enumerated()), id: \.element) { index, item in
                            Button { tab = item } label: {
                                Label(item.rawValue, systemImage: item.icon).frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12).padding(.vertical, 9)
                                    .background(tab == item ? Color.white.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9))
                            }
                            .buttonStyle(.plain)
                            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                        }
                        Divider().padding(.vertical, 6)
                        Button { openWindow(id: "board") } label: {
                            Label("Tableau des départs", systemImage: "rectangle.split.3x1").padding(.horizontal, 12)
                        }.buttonStyle(.plain).keyboardShortcut("d", modifiers: [.command, .shift])
                        Button { TrainLiveActivityManager.refresh(with: store.tickets) } label: {
                            Label("Actualiser", systemImage: "arrow.clockwise").padding(.horizontal, 12)
                        }.buttonStyle(.plain).keyboardShortcut("r", modifiers: .command)
                        Spacer()
                    }
                    .padding(10).frame(width: 230)
                    .background(RailTheme.card)
                    tabContent
                }
            } else {
            tabContent
            HStack(spacing: 0) {
                ForEach(RailTab.allCases, id: \.self) { item in
                    Button { if tab != item { RailHaptics.selection(); tab = item } } label: {
                        VStack(spacing: 5) {
                            Image(systemName: item.icon).font(.system(size: 23, weight: .semibold))
                            Text(item.rawValue).font(.caption2)
                        }.frame(maxWidth: .infinity).padding(.vertical, 11)
                            .foregroundStyle(tab == item ? Color.black : RailTheme.ink.opacity(0.60))
                            .background(tab == item ? Color.white : .clear, in: Capsule())
                    }.buttonStyle(.plain).accessibilityAddTraits(tab == item ? [.isSelected] : [])
                }
            }.padding(5).background(RailTheme.card, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.10)))
                .padding(.horizontal, 18).padding(.bottom, 4)
            }
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            // Spotlight: open the trip that was tapped.
            if let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
               let url = URL(string: "ollivrail://trip/" + id) { store.handleDeepLink(url) }
        }
        .foregroundStyle(RailTheme.ink)
        .background(RailTheme.background.ignoresSafeArea())
        .sheet(isPresented: $account) { AccountView() }
        .task {
            store.accountSync.refreshConnectedAccounts()
            Task.detached(priority: .utility) { await UICStationNames.refreshIfNeeded() }
            TrainLiveActivityManager.refresh(with: store.tickets)
            // Keep the Live Activity current while the app is open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(120))
                TrainLiveActivityManager.refresh(with: store.tickets)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                store.accountSync.refreshConnectedAccounts()
                TrainLiveActivityManager.refresh(with: store.tickets)
                openOnBoardIfTravelling()
            }
        }
        .onOpenURL { store.handleDeepLink($0) }
        .onAppear { openOnBoardIfTravelling() }
        .onChange(of: store.requestedTab) { _, name in
            guard let name else { return }
            if name == "tickets" { tab = .tickets } else if name == "onway" { tab = .onway }
            store.requestedTab = nil
        }
        .alert("Données indisponibles", isPresented: Binding(get: { !store.errors.isEmpty }, set: { if !$0 { store.errors = [] } })) {
            Button("Fermer") { store.errors = [] }
        } message: { Text(store.errors.joined(separator: "\n")) }
    }
}

extension MainView {
    /// On board, NextStop opens on the live trip (speed, next stop) instead of
    /// the home screen. Can be turned off in the account screen.
    func openOnBoardIfTravelling() {
        let enabled = UserDefaults.standard.object(forKey: "nextstop.autoOnboard") as? Bool ?? true
        guard enabled, store.isTravelling, store.requestedTicketID == nil else { return }
        tab = .onway
    }
}

struct RailCard<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 21))
            .overlay(RoundedRectangle(cornerRadius: 21).stroke(.white.opacity(0.10)))
    }
}

struct EmptyState: View {
    let title, message: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "tram").font(.largeTitle).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(.vertical, 45).padding(.horizontal)
    }
}

struct AccountView: View {
    @EnvironmentObject var store: RailStore
    @EnvironmentObject var tracker: LiveJourneyService
    @Environment(\.dismiss) var dismiss
    @State private var ticketManager = false
    @State private var selectedAccount: TicketAccountProvider?
    @StateObject private var profile = OwnerProfile()
    @State private var calendarOn = CalendarSync.enabled
    @State private var calendarChoice = CalendarSync.choice
    @State private var calendars: [EKCalendar] = []
    @AppStorage("nextstop.leaveReminder") private var leaveReminder = true
    @AppStorage("nextstop.stopAlerts") private var stopAlerts = true
    @AppStorage("nextstop.lostItems") private var lostItems = true
    @AppStorage("nextstop.morningBrief") private var morningBrief = true
    @AppStorage("nextstop.morningHour") private var morningHour = 7
    @AppStorage("nextstop.autoOnboard") private var autoOnboard = true
    @AppStorage("nextstop.arrivalAlertMinutes") private var arrivalMinutes = 5
    @AppStorage("nextstop.bookingReminder") private var bookingReminder = true
    @AppStorage("nextstop.connectionAlerts.on") private var connectionAlerts = true
    @AppStorage(CodeGuard.key) private var protectCodes = true
    @AppStorage("nextstop.favoriteWatch") private var favoriteWatch = true
    @AppStorage("nextstop.icloud") private var icloud = true
    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 4) {
                        ProfilePhoto(image: profile.photo).frame(width: 84, height: 84).padding(.bottom, 6)
                        Text(profile.name).font(.subheadline.weight(.semibold))
                        Text(profile.birthDate.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: "fr_FR"))))
                            .font(.subheadline).foregroundStyle(RailTheme.ink.opacity(0.8))
                        if !profile.status.isEmpty { Text(profile.status).font(.subheadline).foregroundStyle(RailTheme.ink.opacity(0.8)) }
                    }.frame(maxWidth: .infinity).padding(.vertical, 4)
                } header: { Text("Mon profil").font(.headline).foregroundStyle(RailTheme.ink).textCase(nil) }
                Section("Comptes de billets") {
                    if let error = store.syncStore.startupError { Text(error).foregroundStyle(.orange).font(.caption) }
                    ForEach(TicketAccountProvider.allCases) { provider in
                        Button { selectedAccount = provider } label: {
                            HStack(spacing: 14) {
                                Image(provider == .sncfConnect ? "SNCFConnectIcon" : "MaxJeuneIcon")
                                    .resizable().scaledToFit().frame(width: 38, height: 38)
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(provider.title).font(.headline)
                                    Text(store.syncStore.snapshots[provider.rawValue] != nil
                                         ? "Billets disponibles hors ligne."
                                         : "Connectez-vous pour confirmer vos réservations.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    Button { ticketManager = true } label: {
                        Label("Importer ou exporter des billets", systemImage: "square.and.arrow.down").font(.subheadline)
                    }
                }
                Section("Mes voyages") {
                    NavigationLink { TripJournalView() } label: { Label("Journal de mes trajets", systemImage: "book.closed") }
                    NavigationLink { TravelStatsView() } label: { Label("Mes statistiques de voyage", systemImage: "chart.bar.xaxis") }
                    NavigationLink { PassportView() } label: { Label("Passeport ferroviaire", systemImage: "seal") }
                    NavigationLink { LivingMapView() } label: { Label("Carte vivante de mes voyages", systemImage: "map") }
                    NavigationLink { Journey3DView() } label: { Label("Mes voyages en 3D", systemImage: "globe.europe.africa") }
                    NavigationLink { BadgesView() } label: { Label("Badges et CO₂ évité", systemImage: "rosette") }
                    NavigationLink { G30ClaimsView() } label: { Label("Mes demandes G30", systemImage: "eurosign.circle") }
                    NavigationLink { YearReportView() } label: { Label("Bilan annuel et dépenses", systemImage: "chart.pie") }
                }
                Section("Outils") {
                    NavigationLink { TripSearchView() } label: { Label("Rechercher un trajet", systemImage: "magnifyingglass") }
                    NavigationLink { PunctualityView() } label: { Label("Ponctualité d’un train", systemImage: "chart.line.uptrend.xyaxis") }
                    NavigationLink { FollowedTrainsView() } label: { Label("Suivre le train d’un proche", systemImage: "person.2.wave.2") }
                }
                Section("MAX JEUNE") {
                    NavigationLink { MaxPlannerView() } label: { Label("Places MAX JEUNE et alertes", systemImage: "ticket") }
                    Toggle(isOn: $bookingReminder) { Label("Me rappeler de réserver mes trajets habituels", systemImage: "calendar.badge.exclamationmark") }
                }
                Section {
                    Picker(selection: $arrivalMinutes) {
                        Text("5 min").tag(5); Text("10 min").tag(10); Text("15 min").tag(15)
                    } label: { Label("Rappel avant l’arrivée", systemImage: "bell.badge") }
                    .onChange(of: arrivalMinutes) { _, _ in OllivRailServer.syncTrips(TrainLiveActivityManager.lastTickets) }
                    Toggle(isOn: $stopAlerts) { Label("Alerte 5 min avant chaque arrêt", systemImage: "mappin.and.ellipse") }
                    Toggle(isOn: $connectionAlerts) { Label("Correspondance en danger et plan B", systemImage: "arrow.triangle.branch") }
                    Toggle(isOn: $favoriteWatch) { Label("Perturbations sur mes trajets favoris", systemImage: "star.circle") }
                    Toggle(isOn: $leaveReminder) { Label("Me prévenir quand partir à la gare", systemImage: "figure.walk.departure") }
                        .onChange(of: leaveReminder) { _, on in if on { LeaveReminder.requestPermission() } }
                    Toggle(isOn: $morningBrief) { Label("Résumé du matin les jours de train", systemImage: "sun.horizon") }
                    if morningBrief {
                        Picker(selection: $morningHour) {
                            ForEach(5..<11) { Text("\($0) h").tag($0) }
                        } label: { Label("Heure du résumé", systemImage: "clock") }
                    }
                } header: { Text("Alertes") } footer: {
                    Text("Le rappel de départ utilise votre position et le temps de trajet jusqu’à la gare, avec 15 min de marge.")
                }
                Section {
                    Toggle(isOn: $autoOnboard) { Label("Ouvrir le suivi du trajet à bord", systemImage: "tram.fill") }
                    Toggle(isOn: $lostItems) { Label("Rappel « as-tu bien tout pris ? »", systemImage: "bag") }
                } header: { Text("À bord et sommeil") } footer: {
                    Text("Le mode « Je dors » s’active sur chaque billet. Avec l’Apple Watch, le réveil se fait par vibrations : ouvre l’app NextStop sur la montre une fois pour l’armer.")
                }
                Section("Calendrier") {
                    Toggle(isOn: Binding(get: { calendarOn }, set: { on in
                        Task { calendarOn = await CalendarSync.setEnabled(on) }
                    })) { Label("Ajouter mes trajets au Calendrier", systemImage: "calendar.badge.plus") }
                    if calendarOn {
                        Picker(selection: $calendarChoice) {
                            Text("NextStop (créé par l’app)").tag("")
                            ForEach(calendars, id: \.calendarIdentifier) { cal in
                                Text(cal.title).tag(cal.calendarIdentifier)
                            }
                        } label: { Label("Calendrier", systemImage: "calendar") }
                        .onAppear { calendars = CalendarSync.writableCalendars() }
                        .onChange(of: calendarChoice) { _, id in CalendarSync.choice = id }
                    }
                }
                Section("Apparence") {
                    Picker(selection: Binding(get: { UserDefaults.standard.string(forKey: "nextstop.theme") ?? AppTheme.gold.rawValue },
                                              set: { UserDefaults.standard.set($0, forKey: "nextstop.theme") })) {
                        ForEach(AppTheme.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    } label: { Label("Thème", systemImage: "paintpalette") }
                }
                Section {
                    Toggle(isOn: $protectCodes) { Label("Protéger les codes avec Face ID", systemImage: "faceid") }
                        .onChange(of: protectCodes) { _, _ in CodeGuard.shared.lock() }
                    NavigationLink { BackupView() } label: { Label("Sauvegarde et restauration", systemImage: "externaldrive.badge.icloud") }
                    Toggle(isOn: $icloud) { Label("Synchroniser avec iCloud (iPhone et Mac)", systemImage: "icloud") }
                } header: { Text("Confidentialité et sauvegarde") } footer: {
                    Text("Les codes sont masqués dès que l’app passe en arrière-plan, puis affichés après Face ID. iCloud synchronise favoris, notes, alertes, demandes G30 et réglages ; les connexions aux comptes SNCF restent sur chaque appareil.")
                }
                Section("Assistance") {
                    NavigationLink { DiagnosticView() } label: { Label("Diagnostic", systemImage: "stethoscope") }
                }
                Section {
                    PhoneLineCard(logo: "ClubGoldLogo", logoHeight: 56, title: nil, number: "0 808 808 330", dial: "0808808330",
                                  openHour: 7, closeHour: 22, color: Color(red: 0.85, green: 0.71, blue: 0.42), textColor: .black)
                } header: { Text("Ligne Grand Voyageur Le Club") }
                Section {
                    PhoneLineCard(logo: "MaxJeuneLogo", logoHeight: 28, title: nil, number: "09 80 98 01 76", dial: "0980980176",
                                  openHour: 9, closeHour: 19, color: Color(red: 0.80, green: 0.16, blue: 0.29), textColor: .white)
                } header: { Text("Ligne MAX JEUNE") }
                Section {
                    SNCFAlertCard()
                } header: { Text("Numéro d’alerte SNCF") }
            }.navigationTitle("Mon Espace Grand Voyageur").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fermer") { dismiss() } } }
                .sheet(isPresented: $ticketManager) { TicketImportView(library: store.ticketLibrary) { _ in store.refreshTickets() } }
                .sheet(item: $selectedAccount) { TicketAccountConnectionView(session: store.accountSync.session(for: $0)) }
        }
    }
}


/// The owner's profile shown in the account screen, kept on this device only.
@MainActor final class OwnerProfile: ObservableObject {
    @Published var name: String { didSet { defaults.set(name, forKey: "ollivrail.profile.name") } }
    @Published var birthDate: Date { didSet { defaults.set(birthDate, forKey: "ollivrail.profile.birthDate") } }
    @Published var status: String { didSet { defaults.set(status, forKey: "ollivrail.profile.status") } }
    @Published var photo: UIImage?
    private let defaults = UserDefaults.standard
    private var photoURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("OllivRail/profile-photo.jpg")
    }
    init() {
        var parts = DateComponents(); parts.year = 2000; parts.month = 9; parts.day = 7; parts.hour = 12
        let fallbackBirth = Calendar(identifier: .gregorian).date(from: parts) ?? Date()
        name = UserDefaults.standard.string(forKey: "ollivrail.profile.name") ?? "Ollivier BOUTEBBA"
        birthDate = UserDefaults.standard.object(forKey: "ollivrail.profile.birthDate") as? Date ?? fallbackBirth
        status = UserDefaults.standard.string(forKey: "ollivrail.profile.status") ?? "Grand Voyageur Le Club"
        if let url = photoURL, let data = try? Data(contentsOf: url) { photo = UIImage(data: data) }
        else { photo = UIImage(named: "ProfilePhoto") }
    }
    func setPhoto(_ data: Data?) {
        guard let url = photoURL else { return }
        if let data, let image = UIImage(data: data) {
            let side: CGFloat = 600
            let scale = side / min(image.size.width, image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let resized = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
                image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
            }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? resized.jpegData(compressionQuality: 0.85)?.write(to: url, options: [.atomic, .completeFileProtection])
            photo = resized
        } else {
            try? FileManager.default.removeItem(at: url)
            photo = nil
        }
    }
}

struct ProfilePhoto: View {
    let image: UIImage?
    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { Image(systemName: "person.crop.circle.fill").resizable().scaledToFit().foregroundStyle(.white.opacity(0.35)) }
        }.clipShape(Circle()).overlay(Circle().stroke(.white.opacity(0.12)))
    }
}


/// A dedicated SNCF customer line, open every day between two hours (Paris time).
struct PhoneLineCard: View {
    let logo: String
    let logoHeight: CGFloat
    let title: String?
    let number: String
    let dial: String
    let openHour: Int
    let closeHour: Int
    let color: Color
    let textColor: Color
    private var isOpen: Bool {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        let hour = cal.component(.hour, from: Date())
        return hour >= openHour && hour < closeHour
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(logo).resizable().scaledToFit().frame(height: logoHeight)
                    if let title { Text(title).font(.headline.weight(.heavy)) }
                    Spacer()
                    HStack(spacing: 6) {
                        Circle().fill(isOpen ? Color.green : Color.red).frame(width: 8, height: 8)
                        Text(isOpen ? "Ouvert" : "Fermé").font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.white.opacity(0.08), in: Capsule())
                }
                Text("Tous les jours, de \(openHour) h à \(closeHour) h").font(.subheadline.weight(.semibold))
                Button {
                    if let url = URL(string: "tel://" + dial) { UIApplication.shared.open(url) }
                } label: {
                    Label(number, systemImage: "phone.fill")
                        .font(.headline).monospacedDigit()
                        .foregroundStyle(textColor)
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                        .background(color, in: RoundedRectangle(cornerRadius: 14))
                }.buttonStyle(.plain)
                if !isOpen {
                    Text("La ligne rouvre à \(openHour) h.").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 6)
        }
    }
}


/// SNCF safety alert line: 3117 (call, free) and 31177 (SMS), 24 h/24, 7 j/7.
struct SNCFAlertCard: View {
    private static let red = Color(red: 0.80, green: 0.16, blue: 0.29)
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.bubble.fill").font(.title2).foregroundStyle(Self.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sécurité à bord et en gare").font(.headline)
                    Text("24 h/24 · 7 j/7").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                Spacer()
            }
            Text("Témoin d’une situation qui présente un risque pour ta sécurité ou celle des autres voyageurs ? Alerte la SNCF.")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                alertButton(title: "3117", subtitle: "Appel gratuit", symbol: "phone.fill", url: "tel://3117")
                alertButton(title: "31177", subtitle: "Par SMS", symbol: "message.fill", url: "sms:31177")
            }
        }.padding(.vertical, 6)
    }
    /// Icon and text sit in fixed columns so both numbers line up.
    private func alertButton(title: String, subtitle: String, symbol: String, url: String) -> some View {
        Button {
            if let link = URL(string: url) { UIApplication.shared.open(link) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.headline).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).monospacedDigit()
                    Text(subtitle).font(.caption2).opacity(0.85)
                }.frame(width: 84, alignment: .leading)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).padding(.vertical, 11)
            .background(Self.red, in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain)
    }
}


/// iOS only lists "Réseau local" in Settings once the app has tried to reach
/// the local network. This row triggers that request on demand.
struct LocalNetworkRequestRow: View {
    @StateObject private var probe = LocalNetworkProbe()
    var body: some View {
        Button { probe.request() } label: {
            HStack {
                Label("Autoriser le réseau local", systemImage: "wifi")
                Spacer()
                switch probe.state {
                case .idle: EmptyView()
                case .asking: ProgressView().controlSize(.small)
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
        }.foregroundStyle(RailTheme.ink)
        if probe.state == .done {
            Text("Si iOS a affiché une demande, accepte-la. Le réglage « Réseau local » apparaît ensuite dans Réglages › NextStop.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor final class LocalNetworkProbe: ObservableObject {
    enum State { case idle, asking, done }
    @Published var state: State = .idle
    private var browser: NWBrowser?
    func request() {
        guard state != .asking else { return }
        state = .asking
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_http._tcp", domain: nil), using: parameters)
        browser.stateUpdateHandler = { _ in }
        browser.browseResultsChangedHandler = { _, _ in }
        browser.start(queue: .main)
        self.browser = browser
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            self.browser?.cancel(); self.browser = nil
            self.state = .done
        }
    }
}


/// Live map of every train running (positions, incidents, train cards),
/// from trayn.fr, kept loaded while switching tabs.
struct LiveTrainsMapView: View {
    @State private var scroller = WebScroller()
    var body: some View {
        TraynLiveMap(trainNumber: nil, scroller: scroller)
            .overlay(alignment: .bottomTrailing) {
                ScrollNudgeButtons(up: { scroller.scroll(-1) }, down: { scroller.scroll(1) })
                    .padding(.trailing, 12).padding(.bottom, 12)
            }
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 10).padding(.bottom, 6)
    }
}


// MARK: - Statistiques de voyage

/// Trips of a year from the tickets kept on this iPhone: count, time on board,
/// 0 € tickets, favourite destinations and trains, trips per month.
struct TravelStatsView: View {
    @EnvironmentObject var store: RailStore
    @State private var year = Calendar.current.component(.year, from: Date())
    private let gold = Color(red: 0.90, green: 0.76, blue: 0.48)
    private let paris: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Europe/Paris")!; return c }()

    /// One entry per train and departure (copies from several sources count once).
    private var allTrips: [Ticket] {
        var seen = Set<String>()
        return store.tickets
            .filter { !$0.trainNumber.isEmpty && $0.departure < Date().timeIntervalSince1970 }
            .sorted { $0.departure < $1.departure }
            .filter { seen.insert($0.trainNumber + "|" + String(Int($0.departure / 60))).inserted }
    }
    private var years: [Int] {
        let list = Set(allTrips.map { paris.component(.year, from: $0.departureDate) })
        return list.isEmpty ? [year] : list.sorted(by: >)
    }
    private var trips: [Ticket] { allTrips.filter { paris.component(.year, from: $0.departureDate) == year } }
    private var hoursOnBoard: Double { trips.reduce(0) { $0 + max(0, $1.arrival - $1.departure) } / 3600 }
    private func isFree(_ t: Ticket) -> Bool {
        let digits = t.priceLabel.filter(\.isNumber)
        return t.source == "maxJeune" || (!digits.isEmpty && digits.allSatisfy { $0 == "0" })
    }
    private func top(_ key: (Ticket) -> String, _ n: Int = 3) -> [(String, Int)] {
        var counts: [String: Int] = [:]
        for t in trips {
            let k = key(t)
            if !k.isEmpty { counts[k, default: 0] += 1 }
        }
        let sorted: [(String, Int)] = counts.map { (key: String, value: Int) -> (String, Int) in (key, value) }
            .sorted { (a: (String, Int), b: (String, Int)) -> Bool in
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0 < b.0
            }
        return Array(sorted.prefix(n))
    }
    private struct MonthCount: Identifiable { let month: Int; let count: Int; var id: Int { month } }
    private var perMonth: [MonthCount] {
        (1...12).map { m in MonthCount(month: m, count: trips.filter { paris.component(.month, from: $0.departureDate) == m }.count) }
    }
    private func monthName(_ m: Int) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
        return String(f.shortMonthSymbols[m - 1].prefix(3)).capitalized
    }

    var body: some View {
        List {
            if years.count > 1 { yearPicker }
            summarySection
            if !trips.isEmpty {
                NavigationLink { TravelMapView(trips: trips, year: year) } label: {
                    Label("Carte de mes voyages", systemImage: "map")
                }
            }
            if trips.isEmpty {
                Text("Aucun trajet passé pour " + String(year) + ".").foregroundStyle(.secondary)
            } else {
                chartSection
                punctualitySection
                rankingSection(title: "Destinations favorites", rows: destinationRows)
                rankingSection(title: "Trains les plus pris", rows: trainRows)
            }
        }
        .navigationTitle("Statistiques " + String(year))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if !years.contains(year), let first = years.first { year = first } }
    }

    private var yearPicker: some View {
        Picker("Année", selection: $year) {
            ForEach(years, id: \.self) { y in Text(String(y)).tag(y) }
        }.pickerStyle(.segmented)
    }
    private var summarySection: some View {
        let count = trips.count
        let free = trips.filter { isFree($0) }.count
        let hours = String(format: "%.0f h", hoursOnBoard)
        return Section {
            HStack(spacing: 10) {
                tile(String(count), count > 1 ? "trajets" : "trajet")
                tile(hours, "à bord")
                tile(String(free), "billets à 0 €")
            }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
        }
    }
    private var chartSection: some View {
        let data: [MonthCount] = perMonth
        return Section("Trajets par mois") {
            Chart(data) { item in
                BarMark(x: .value("Mois", monthName(item.month)), y: .value("Trajets", item.count))
                    .foregroundStyle(gold)
            }
            .frame(height: 170).padding(.vertical, 6)
        }
    }
    /// Delays seen on this iPhone for the trains of the year.
    @ViewBuilder private var punctualitySection: some View {
        let seen = DelayHistory.all().filter { $0.date.hasPrefix(String(year)) && $0.plannedArrival < Date().timeIntervalSince1970 }
        if !seen.isEmpty {
            let ran = seen.filter { !$0.cancelled }
            let onTime = ran.filter { $0.arrivalDelay < 5 }.count
            let average = ran.isEmpty ? 0 : Double(ran.reduce(0) { $0 + $1.arrivalDelay }) / Double(ran.count)
            let total = ran.reduce(0) { $0 + $1.arrivalDelay }
            let worst = ran.max { $0.arrivalDelay < $1.arrivalDelay }
            Section("Ponctualité") {
                HStack(spacing: 10) {
                    tile(ran.isEmpty ? "–" : "\(Int((Double(onTime) / Double(ran.count) * 100).rounded())) %", "à l’heure")
                    tile(String(format: "%.0f min", average), "retard moyen")
                    tile("\(total / 60) h \(total % 60)", "perdus")
                }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                if let worst, worst.arrivalDelay > 0 {
                    HStack { Text("Pire retard : train \(worst.train)").lineLimit(1); Spacer(); Text("+\(worst.arrivalDelay) min").monospacedDigit().foregroundStyle(.orange) }
                }
                if seen.contains(where: { $0.cancelled }) {
                    row("Trains supprimés", seen.filter { $0.cancelled }.count)
                }
            }
        }
    }

    private struct RankRow: Identifiable { let id: String; let title: String; let count: Int }
    private var destinationRows: [RankRow] {
        top({ $0.destination }).map { RankRow(id: $0.0, title: $0.0, count: $0.1) }
    }
    private var trainRows: [RankRow] {
        top({ $0.trainNumber }).map { item -> RankRow in
            let label = trips.first(where: { $0.trainNumber == item.0 })?.trainLabel ?? ""
            let title: String = label.isEmpty ? "Train " + item.0 : (label.contains(item.0) ? label : label + " " + item.0)
            return RankRow(id: item.0, title: title, count: item.1)
        }
    }
    private func rankingSection(title: String, rows: [RankRow]) -> some View {
        Section(title) {
            ForEach(rows) { r in row(r.title, r.count) }
        }
    }

    private func tile(_ value: String, _ label: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit().foregroundStyle(gold)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 14)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 14))
    }
    private func row(_ title: String, _ count: Int) -> some View {
        HStack {
            Text(title).lineLimit(1)
            Spacer()
            Text("\(count)×").monospacedDigit().foregroundStyle(.secondary)
        }
    }
}


// MARK: - Réseau (mode hors ligne)

@MainActor final class NetworkStatus: ObservableObject {
    static let shared = NetworkStatus()
    @Published private(set) var online = true
    private let monitor = NWPathMonitor()
    private init() {
        monitor.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            Task { @MainActor in NetworkStatus.shared.online = up }
        }
        monitor.start(queue: DispatchQueue(label: "nextstop.network"))
    }
}

// MARK: - Carte de mes voyages

/// Every trip of the year drawn on a map, with an estimate of the distance.
struct TravelMapView: View {
    let trips: [Ticket]
    let year: Int
    @State private var coords: [String: CLLocationCoordinate2D] = [:]
    @State private var loading = true
    private let gold = Color(red: 0.90, green: 0.76, blue: 0.48)
    private struct Leg: Identifiable { let id: String; let a: CLLocationCoordinate2D; let b: CLLocationCoordinate2D; let count: Int }
    private struct Point: Identifiable { let id: String; let coordinate: CLLocationCoordinate2D }
    private var points: [Point] { coords.map { Point(id: $0.key, coordinate: $0.value) }.sorted { $0.id < $1.id } }

    private var legs: [Leg] {
        var counts: [String: (String, String, Int)] = [:]
        for t in trips {
            let pair = [t.origin, t.destination].sorted()
            let k = pair.joined(separator: "|")
            counts[k] = (pair[0], pair[1], (counts[k]?.2 ?? 0) + 1)
        }
        return counts.compactMap { k, v in
            guard let a = coords[v.0], let b = coords[v.1] else { return nil }
            return Leg(id: k, a: a, b: b, count: v.2)
        }
    }
    /// Straight-line distance × 1.2 (rail is rarely straight): an estimate.
    private var kilometres: Int {
        let metres = trips.reduce(0.0) { sum, t in
            guard let a = coords[t.origin], let b = coords[t.destination] else { return sum }
            return sum + CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        }
        return Int((metres * 1.2 / 1000).rounded())
    }
    var body: some View {
        VStack(spacing: 0) {
            Map {
                ForEach(legs) { leg in
                    MapPolyline(coordinates: [leg.a, leg.b]).stroke(gold, lineWidth: min(2 + Double(leg.count), 7))
                }
                ForEach(points) { p in
                    Annotation(p.id, coordinate: p.coordinate) {
                        Circle().fill(gold).frame(width: 9, height: 9).overlay(Circle().stroke(.black, lineWidth: 1.5))
                    }
                }
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll))
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("≈ \(kilometres.formatted(.number.locale(Locale(identifier: "fr_FR")))) km en \(String(year))").font(.headline)
                    Text("\(trips.count) trajets · estimation d’après la distance entre les gares").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if loading { ProgressView() }
            }.padding(16).background(RailTheme.card)
        }
        .navigationTitle("Carte \(String(year))").navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }
    private func load() async {
        var cache = (UserDefaults.standard.dictionary(forKey: "nextstop.stationCoords") as? [String: [Double]]) ?? [:]
        var found: [String: CLLocationCoordinate2D] = [:]
        for (k, v) in cache where v.count == 2 { found[k] = CLLocationCoordinate2D(latitude: v[0], longitude: v[1]) }
        coords = found
        let names = Set(trips.flatMap { [$0.origin, $0.destination] }).filter { found[$0] == nil }
        for name in names.prefix(25) {
            let geocoder = CLGeocoder()
            if let c = try? await geocoder.geocodeAddressString("Gare " + name).first?.location?.coordinate {
                found[name] = c; cache[name] = [c.latitude, c.longitude]
                coords = found
            }
        }
        UserDefaults.standard.set(cache, forKey: "nextstop.stationCoords")
        loading = false
    }
}
