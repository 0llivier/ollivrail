import Foundation
import UIKit
import ActivityKit

/// Link with the OllivRail server: sends only the device's push tokens and
/// the list of trains (number, date, stations, times). No account data.
@MainActor enum OllivRailServer {
    static var baseURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "OllivRailServerURL") as? String)
            .flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }
    static var token: String { Bundle.main.object(forInfoDictionaryKey: "OllivRailServerToken") as? String ?? "" }
    static var isConfigured: Bool { baseURL != nil && token.count >= 24 }

    static var deviceToken: String? {
        get { UserDefaults.standard.string(forKey: "ollivrail.apnsDeviceToken") }
        set { UserDefaults.standard.set(newValue, forKey: "ollivrail.apnsDeviceToken") }
    }
    private static var pushToStartToken: String? {
        get { UserDefaults.standard.string(forKey: "ollivrail.pushToStartToken") }
        set { UserDefaults.standard.set(newValue, forKey: "ollivrail.pushToStartToken") }
    }
    /// True once the server knows this iPhone: it then sends the alerts,
    /// so the app stops sending its own (no duplicates).
    static var handlesAlerts: Bool {
        isConfigured && deviceToken != nil && UserDefaults.standard.bool(forKey: "ollivrail.serverRegistered")
    }

    @discardableResult
    private static func call(_ method: String, _ path: String, _ body: [String: Any]) async -> Bool {
        await request(method, path, body) != nil
    }
    private static func request(_ method: String, _ path: String, _ body: [String: Any]) async -> Data? {
        guard let baseURL, isConfigured else { return nil }
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 25
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return data
    }

    /// Boarding pass for one ticket, kept up to date by the server (platform, delay).
    static func ticketPass(_ body: [String: Any]) async -> Data? {
        await request("POST", "v1/pass/ticket", body)
    }
    /// Train position from its Wi-Fi, for the live tracking page shared with someone.
    private static var lastPositionAt = Date.distantPast
    static func sendPosition(tripID: String, lat: Double, lon: Double, speed: Int?) {
        guard let deviceToken, Date().timeIntervalSince(lastPositionAt) > 55 else { return }
        lastPositionAt = Date()
        var body: [String: Any] = ["deviceToken": deviceToken, "tripId": tripID, "lat": lat, "lon": lon]
        if let speed { body["speed"] = speed }
        Task { _ = await request("POST", "v1/position", body) }
    }

    /// Signed Wallet card (.pkpass) for the Grand Voyageur Le Club card.
    static func clubPass(_ body: [String: Any]) async -> Data? {
        await request("POST", "v1/pass/club", body)
    }

    /// Public tracking link for one trip (no name, coach or seat on the page).
    static func shareLink(tripID: String) async -> URL? {
        guard let deviceToken,
              let data = await request("POST", "v1/share", ["deviceToken": deviceToken, "tripId": tripID]),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let link = json["url"] as? String else { return nil }
        return URL(string: link)
    }

    /// Stops sharing a trip at once (the link shows « Trajet terminé »).
    static func stopShare(tripID: String) async -> Bool {
        guard let deviceToken else { return false }
        return await call("POST", "v1/share/stop", ["deviceToken": deviceToken, "tripId": tripID])
    }

    static func didReceive(deviceToken data: Data) {
        deviceToken = data.map { String(format: "%02x", $0) }.joined()
        Task { await register() }
    }

    static func register() async {
        guard let deviceToken else { return }
        var body: [String: Any] = ["deviceToken": deviceToken]
        if let pushToStartToken { body["pushToStartToken"] = pushToStartToken }
        let ok = await call("POST", "v1/register", body)
        UserDefaults.standard.set(ok, forKey: "ollivrail.serverRegistered")
        if ok { lastTripsSync = .distantPast; syncTrips(TrainLiveActivityManager.lastTickets) }
    }

    /// iOS 17.2+: lets the server start the Live Activity an hour before departure.
    static func observePushToStart() {
        guard #available(iOS 17.2, *) else { return }
        Task {
            for await data in Activity<TrainActivityAttributes>.pushToStartTokenUpdates {
                pushToStartToken = data.map { String(format: "%02x", $0) }.joined()
                await register()
            }
        }
    }

    private static var lastTripsSync = Date.distantPast
    private static var lastTripsSignature = ""
    /// Sends upcoming trains (next 3 days) when they change, at most once a minute.
    static func syncTrips(_ tickets: [Ticket]) {
        guard isConfigured, let deviceToken else { return }
        let now = Date().timeIntervalSince1970
        let trips: [[String: Any]] = tickets
            .filter { $0.arrival > now - 3600 && $0.departure < now + 3 * 86_400 && !$0.trainNumber.isEmpty }
            .map { ticket in
                let raw = ticket.trainLabel.trimmingCharacters(in: .whitespaces)
                let brand = raw.replacingOccurrences(of: ticket.trainNumber, with: "").trimmingCharacters(in: .whitespaces)
                return ["id": ticket.id, "trainNumber": ticket.trainNumber,
                        "trainLabel": (brand.isEmpty ? "Train" : brand) + " " + ticket.trainNumber,
                        "origin": ticket.origin, "destination": ticket.destination,
                        "departure": ticket.departure, "arrival": ticket.arrival,
                        "coach": ticket.coach, "seat": ticket.seat,
                        "coachPosition": TrainCompositionStore.coachPosition(train: ticket.trainNumber, departure: ticket.departureDate, coach: ticket.coach) ?? "",
                        "boardingCloseMinutes": BoardingCountdown.closingMinutes(for: ticket) ?? 2,
                        "arrivalAlertMinutes": ArrivalReminder.minutes]
            }
        let signature = trips.map { "\($0["id"]!)|\($0["departure"]!)|\($0["coachPosition"]!)|\($0["arrivalAlertMinutes"]!)" }.sorted().joined(separator: ",")
        guard signature != lastTripsSignature || Date().timeIntervalSince(lastTripsSync) > 15 * 60 else { return }
        lastTripsSync = Date(); lastTripsSignature = signature
        Task { await call("PUT", "v1/trips", ["deviceToken": deviceToken, "trips": trips]) }
    }

    private static var observedActivities = Set<String>()
    /// Gives the server the update token of a running Live Activity.
    static func observe(_ activity: Activity<TrainActivityAttributes>) {
        guard isConfigured, !observedActivities.contains(activity.id) else { return }
        observedActivities.insert(activity.id)
        let tripID = activity.attributes.ticketID
        Task {
            for await data in activity.pushTokenUpdates {
                guard let deviceToken else { continue }
                let token = data.map { String(format: "%02x", $0) }.joined()
                await call("POST", "v1/activity", ["deviceToken": deviceToken, "tripId": tripID, "activityToken": token])
            }
        }
    }

    /// Hands the server this iPhone's signed-in session (cookies) and the official
    /// "my trips" request, so it can check the tickets every 5 minutes.
    @discardableResult
    static func uploadSession(provider: String, cookies: [[String: Any]], templates: [String: [String: Any]], userAgent: String) async -> Bool {
        guard let deviceToken else { return false }
        return await call("POST", "v1/session", ["deviceToken": deviceToken, "provider": provider, "cookies": cookies,
                                         "templates": templates, "userAgent": userAgent])
    }

    /// Silent push from the server: use its fresh copy of the tickets when it has
    /// one, otherwise synchronise directly from the iPhone (server blocked/expired).
    static func handleWake() async {
        let store = RailStore.current ?? RailStore()
        let connected = TicketAccountProvider.allCases.filter { store.syncStore.snapshots[$0.rawValue] != nil }
        var served = Set<TicketAccountProvider>()
        if let deviceToken, let data = await request("POST", "v1/tickets", ["deviceToken": deviceToken]),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for provider in connected {
                guard let entry = root[provider.rawValue] as? [String: Any],
                      let latest = entry["latest"] as? [String: Any],
                      let path = latest["path"] as? String, let response = latest["response"] as? String,
                      let fetchedAt = (latest["fetchedAt"] as? NSNumber)?.doubleValue,
                      Date().timeIntervalSince1970 - fetchedAt < 900 else { continue }
                store.accountSync.session(for: provider).ingestFromServer(
                    path: path, requestBody: latest["requestBody"] as? String ?? "",
                    data: Data(response.utf8), fetchedAt: fetchedAt)
                served.insert(provider)
            }
        }
        if served.count < connected.count { _ = await store.accountSync.refreshManually() }
        store.refreshTickets()
        TrainLiveActivityManager.refresh(with: store.tickets)
    }

    /// What the server knows of each ticket account (for the Gérer screen).
    static func accountsStatus() async -> [String: String] {
        guard let deviceToken, let data = await request("POST", "v1/tickets", ["deviceToken": deviceToken]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (provider, value) in root {
            guard let entry = value as? [String: Any] else { continue }
            let status = (entry["status"] as? NSNumber)?.intValue
            if entry["blocked"] as? Bool == true { out[provider] = "Bloqué par le site : l’iPhone synchronise à sa place" }
            else if entry["expired"] as? Bool == true { out[provider] = "Session expirée : reconnecte-toi" }
            else if let status, (200..<300).contains(status) {
                let at = (entry["checkedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                out[provider] = "Lu par le serveur" + (at.map { " à " + $0.formatted(date: .omitted, time: .shortened) } ?? "")
            } else if let status { out[provider] = "Réponse \(status) du site" }
            else { out[provider] = "Session reçue, première lecture en cours" }
        }
        return out
    }

    /// Sends a test notification through the server.
    static func test() async -> Bool {
        guard let deviceToken else { return false }
        return await call("POST", "v1/test", ["deviceToken": deviceToken])
    }
}

final class OllivRailAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Task { @MainActor in
            guard OllivRailServer.isConfigured else { return }
            application.registerForRemoteNotifications()
            OllivRailServer.observePushToStart()
            for activity in Activity<TrainActivityAttributes>.activities { OllivRailServer.observe(activity) }
        }
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in OllivRailServer.didReceive(deviceToken: deviceToken) }
    }
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard userInfo["ollivrail"] != nil else { return .noData }
        await OllivRailServer.handleWake()
        return .newData
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("APNs:", error.localizedDescription)
    }
}
