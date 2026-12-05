import SwiftUI
import Network

enum RailTheme {
    static let background = Color.black
    static let card = Color(white: 0.065)
    static let ink = Color(white: 0.96)
    static let accent = Color.white
}

@main struct OllivRailApp: App {
    @StateObject private var store = RailStore()
    @StateObject private var liveJourney = LiveJourneyService()
    @UIApplicationDelegateAdaptor(OllivRailAppDelegate.self) private var appDelegate
    init() { TrainLiveActivityManager.registerBackgroundRefresh() }
    var body: some Scene {
        WindowGroup {
            MainView().environmentObject(store).environmentObject(liveJourney)
                .preferredColorScheme(.dark)
                .tint(RailTheme.accent)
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
    @State private var account = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                OllivRailWordmark()
                Text(tab.rawValue).font(.headline).foregroundStyle(.secondary)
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
                    .accessibilityLabel("Compte OllivRail")
            }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 8)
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
            }
        }
        .onOpenURL { store.handleDeepLink($0) }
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
            Text("Si iOS a affiché une demande, accepte-la. Le réglage « Réseau local » apparaît ensuite dans Réglages › OllivRail.")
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
