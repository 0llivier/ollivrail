import Foundation
import ActivityKit
import BackgroundTasks
import CoreLocation
import UserNotifications

/// Starts a Live Activity about an hour before one of the user's trains leaves,
/// keeps it updated while the app runs, and ends it after arrival.
@MainActor enum TrainLiveActivityManager {
    static let leadTime: TimeInterval = 60 * 60
    private static var refreshing = false

    static let backgroundTaskID = "app.maxrail.reconstruction.trainrefresh"
    /// Last known tickets (without barcodes), so background wake-ups can refresh.
    static var lastTickets: [Ticket] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "ollivrail.liveTickets") else { return [] }
            return (try? JSONDecoder().decode([Ticket].self, from: data)) ?? []
        }
        set {
            let now = Date().timeIntervalSince1970
            let light = newValue.filter { $0.arrival > now - 3600 && $0.departure < now + 2 * 86_400 }.map {
                Ticket(id: $0.id, barcodePNG: "", source: $0.source, trainLabel: $0.trainLabel, fareName: $0.fareName,
                       trainNumber: $0.trainNumber, destination: $0.destination, origin: $0.origin, comfortClass: $0.comfortClass,
                       fareConditions: "", priceLabel: "", passenger: "", seat: $0.seat, coach: $0.coach,
                       seatDescription: $0.seatDescription, departure: $0.departure, arrival: $0.arrival)
            }
            UserDefaults.standard.set(try? JSONEncoder().encode(light), forKey: "ollivrail.liveTickets")
        }
    }

    /// Background wake-up (BGAppRefreshTask): refresh, notify, reschedule.
    static func registerBackgroundRefresh() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: nil) { task in
            let work = Task { @MainActor in
                await run(lastTickets)
                scheduleBackgroundRefresh()
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { work.cancel() }
        }
        UNUserNotificationCenter.current().delegate = TripAlerts.presenter
    }
    static func scheduleBackgroundRefresh() {
        let now = Date().timeIntervalSince1970
        guard lastTickets.contains(where: { $0.arrival > now && $0.departure < now + 12 * 3600 }) else { return }
        let request = BGAppRefreshTaskRequest(identifier: backgroundTaskID)
        request.earliestBeginDate = Date().addingTimeInterval(5 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// A refresh asked while another runs is kept and run right after
    /// (it used to be dropped, so a fresh ticket list could be ignored).
    private static var pending: [Ticket]?
    static func refresh(with tickets: [Ticket]) {
        if !tickets.isEmpty { lastTickets = tickets; OllivRailServer.syncTrips(tickets); OfflineCache.prefetch(tickets) }
        let list = tickets.isEmpty ? lastTickets : tickets
        guard !refreshing else { pending = list; return }
        refreshing = true
        Task { @MainActor in
            await run(list)
            refreshing = false
            if let next = pending { pending = nil; refresh(with: next) }
        }
    }

    private static func run(_ tickets: [Ticket]) async {
        let now = Date()
        // Every trip in its window gets its own Live Activity: with a
        // connection (Genève → Bellegarde, then Bellegarde → Paris) both legs
        // are shown at the same time. Duplicates of the same train count once.
        var seen = Set<String>()
        let candidates = tickets
            .filter { $0.departure - leadTime <= now.timeIntervalSince1970 && $0.arrival + 10 * 60 >= now.timeIntervalSince1970 }
            .sorted { $0.departure < $1.departure }
            .filter { seen.insert($0.trainNumber + "|" + String(Int($0.departure))).inserted }
        let ids = Set(candidates.map(\.id))

        // End activities that no longer match a current trip.
        for activity in Activity<TrainActivityAttributes>.activities where !ids.contains(activity.attributes.ticketID) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        TripBackgroundKeeper.shared.update(active: !candidates.isEmpty)
        scheduleBackgroundRefresh()
        for ticket in candidates { await show(ticket, now: now) }
    }

    private static func show(_ ticket: Ticket, now: Date) async {
        var state = TrainActivityAttributes.ContentState(
            departure: ticket.departureDate, arrival: Date(timeIntervalSince1970: ticket.arrival),
            delayMinutes: 0, nextStop: nil, nextStopTime: nil, status: nil, cancelled: false)
        await enrich(&state, ticket: ticket, now: now)
        await TripAlerts.process(ticket: ticket, state: state, label: label(for: ticket))
        // Re-render exactly when the display must change: 5 min before boarding
        // closes, at closing, at departure, then at arrival.
        let closing = state.realDeparture.addingTimeInterval(-Double(BoardingCountdown.closingMinutes(for: ticket) ?? 2) * 60)
        let arrivalDate = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        let transitions = [closing.addingTimeInterval(-5 * 60), closing, state.realDeparture, arrivalDate]
        let stale = transitions.filter { $0 > now }.min() ?? now.addingTimeInterval(15 * 60)
        let content = ActivityContent(state: state, staleDate: stale)

        if let activity = Activity<TrainActivityAttributes>.activities.first(where: { $0.attributes.ticketID == ticket.id }) {
            OllivRailServer.observe(activity)
            if now > arrivalDate.addingTimeInterval(5 * 60) {
                await activity.end(content, dismissalPolicy: .after(arrivalDate.addingTimeInterval(15 * 60)))
            } else {
                await activity.update(content)
            }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = TrainActivityAttributes(
            ticketID: ticket.id,
            trainLabel: label(for: ticket),
            trainNumber: ticket.trainNumber,
            origin: ticket.origin, destination: ticket.destination,
            coach: ticket.coach, seat: ticket.seat,
            boardingCloseMinutes: BoardingCountdown.closingMinutes(for: ticket) ?? 2)
        if let started = try? Activity.request(attributes: attributes, content: content,
                                               pushType: OllivRailServer.isConfigured ? .token : nil) {
            OllivRailServer.observe(started)
        }
    }

    private static func label(for ticket: Ticket) -> String {
        let raw = ticket.trainLabel.trimmingCharacters(in: .whitespaces)
        let brand = raw.replacingOccurrences(of: ticket.trainNumber, with: "").trimmingCharacters(in: .whitespaces)
        return (brand.isEmpty ? "Train" : brand) + " " + ticket.trainNumber
    }

    /// Next stop from the timetable, delay and cancellation from live disruptions.
    /// Live platform / delay of one ticket (same sources as the Live Activity).
    static func liveState(for ticket: Ticket) async -> TrainActivityAttributes.ContentState {
        var state = TrainActivityAttributes.ContentState(
            departure: ticket.departureDate, arrival: Date(timeIntervalSince1970: ticket.arrival),
            delayMinutes: 0, nextStop: nil, nextStopTime: nil, status: nil, cancelled: false)
        await enrich(&state, ticket: ticket, now: Date())
        return state
    }

    private static func enrich(_ state: inout TrainActivityAttributes.ContentState, ticket: Ticket, now: Date) async {
        let day = railServiceDate(ticket.departureDate)
        // Next stop time shown with the current delay once it is known.
        defer {
            if let time = state.nextStopTime {
                let departed = now >= state.realDeparture
                state.nextStopTime = time.addingTimeInterval(Double(departed ? state.delayMinutes : state.departureDelayMinutes) * 60)
            }
        }
        if let schedule = try? await RailAPI.train(ticket.trainNumber, date: day) {
            let stops = schedule.stops.compactMap { stop -> (String, Date)? in
                guard let time = parsedDate(stop.arrivalTime ?? stop.departureTime) else { return nil }
                return (stop.name, time)
            }
            // Only stops between the traveller's origin and destination.
            let originKey = ticket.origin.searchKey, destinationKey = ticket.destination.searchKey
            let startIndex = stops.firstIndex { $0.0.searchKey.contains(originKey) || originKey.contains($0.0.searchKey) } ?? 0
            let endIndex = stops.lastIndex { $0.0.searchKey.contains(destinationKey) || destinationKey.contains($0.0.searchKey) } ?? (stops.count - 1)
            // Departure platform, from the origin station's live board.
            let originStop = schedule.stops.first { $0.name.searchKey.contains(originKey) || originKey.contains($0.name.searchKey) }
            if let code = originStop?.code, !code.isEmpty,
               let board = try? await LiveRailService.board(stationCode: code, date: ticket.departureDate),
               let voie = board.trains.first(where: { $0.trainNo == ticket.trainNumber && $0.voie?.value.isEmpty == false })?.voie?.value {
                state.platform = voie
            }
            // Arrival platform, from the destination station's live board.
            let destinationStop = schedule.stops.last { $0.name.searchKey.contains(destinationKey) || destinationKey.contains($0.name.searchKey) }
            if let code = destinationStop?.code, !code.isEmpty,
               let board = try? await LiveRailService.board(stationCode: code, date: ticket.departureDate) {
                let matches = board.trains.filter { $0.trainNo == ticket.trainNumber && $0.voie?.value.isEmpty == false }
                state.arrivalPlatform = (matches.first { $0.isDeparture == false } ?? matches.first)?.voie?.value
            }
            if startIndex <= endIndex, !stops.isEmpty {
                let leg = stops[startIndex...endIndex]
                if let next = leg.first(where: { $0.1 > now }) { state.nextStop = next.0; state.nextStopTime = next.1 }
            }
        }
        state.coachPosition = TrainCompositionStore.coachPosition(train: ticket.trainNumber, departure: ticket.departureDate, coach: ticket.coach)
        if state.platform == nil,
           let info = TrainCompositionStore.composition(train: ticket.trainNumber, departure: ticket.departureDate)?.departurePositionInformation?.description {
            let voie = info.replacingOccurrences(of: "Voie", with: "").trimmingCharacters(in: .whitespaces)
            if !voie.isEmpty, voie.count <= 8 { state.platform = voie }
        }
        if let live = try? await LiveRailService.trainDisruptions(number: ticket.trainNumber, date: ticket.departureDate) {
            state.cancelled = live.summary.isCancelled
            state.delayMinutes = Int((live.summary.maxDelayMin ?? 0).rounded())
            // Delays at the traveller's own stops, like SNCF's display.
            let originKey = ticket.origin.searchKey, destinationKey = ticket.destination.searchKey
            var originDelay: Double?, destinationDelay: Double?
            for event in live.disruptions {
                for stop in event.impactedStops ?? [] {
                    let key = stop.label.searchKey
                    if key.contains(originKey) || originKey.contains(key) {
                        originDelay = max(originDelay ?? 0, stop.departureDelayMin ?? stop.arrivalDelayMin ?? 0)
                    }
                    if key.contains(destinationKey) || destinationKey.contains(key) {
                        destinationDelay = max(destinationDelay ?? 0, stop.arrivalDelayMin ?? stop.departureDelayMin ?? 0)
                    }
                }
            }
            state.departureDelayMinutes = Int((originDelay ?? live.summary.maxDelayMin ?? 0).rounded())
            if let destinationDelay { state.delayMinutes = Int(destinationDelay.rounded()) }
            state.status = live.summary.primaryMessage
        }
    }
}


/// Notifications like Trayn/Chouchou: delay gained or lost, cancellation,
/// platform announced or changed, and 5 minutes before arrival.
@MainActor enum TripAlerts {
    private struct Snapshot: Codable { var dep: Int; var arr: Int; var platform: String?; var cancelled: Bool; var arrivalPlatform: String? }
    final class Presenter: NSObject, UNUserNotificationCenterDelegate {
        /// Tapping a trip notification opens the trip (OnWay) or its ticket.
        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
            let info = response.notification.request.content.userInfo
            let id = (info["ticketID"] as? String) ?? (response.notification.request.content.threadIdentifier.hasPrefix("trip-")
                ? String(response.notification.request.content.threadIdentifier.dropFirst(5)) : nil)
            guard let id, !id.isEmpty, let url = URL(string: "ollivrail://trip/" + id) else { return }
            await MainActor.run { RailStore.current?.handleDeepLink(url) }
        }
        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
            [.banner, .list, .sound]
        }
    }
    static let presenter = Presenter()
    private static let key = "ollivrail.tripAlerts"

    private static func hhmm(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
        f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    static func process(ticket: Ticket, state: TrainActivityAttributes.ContentState, label: String) async {
        var all = (UserDefaults.standard.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: Snapshot].self, from: $0) } ?? [:]
        let now = Snapshot(dep: state.departureDelayMinutes, arr: state.delayMinutes, platform: state.platform, cancelled: state.cancelled,
                           arrivalPlatform: state.arrivalPlatform)
        let previous = all[ticket.id]
        let arrival = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        var messages: [(String, String)] = []
        let departed = Date() >= state.realDeparture

        if state.cancelled && previous?.cancelled != true {
            messages.append(("❌ Train supprimé", "\(label) de \(hhmm(state.departure)) est supprimé."))
        } else if !state.cancelled {
            let old = previous.map { departed ? $0.arr : max($0.dep, $0.arr) } ?? 0
            let new = departed ? now.arr : max(now.dep, now.arr)
            if new != old && (previous != nil || new > 0) {
                if new > old {
                    let title = departed ? "⏳ Arrivée retardée" : "⏳ Départ retardé"
                    let body = departed
                        ? "\(label) est maintenant retardé de \(new) min et arrivera à \(ticket.destination) à \(hhmm(arrival))."
                        : "\(label) est retardé de \(now.dep) min : départ de \(ticket.origin) à \(hhmm(state.realDeparture))."
                    messages.append((title, body))
                } else if new == 0 {
                    messages.append(("✅ Train à l’heure", "\(label) a rattrapé son retard : arrivée à \(ticket.destination) à \(hhmm(arrival))."))
                } else {
                    messages.append(("🕐 Retard réduit", "\(label) n’a plus que \(new) min de retard : arrivée à \(hhmm(arrival))."))
                }
            }
            if !departed, let platform = state.platform, platform != previous?.platform {
                let changed = previous?.platform != nil
                messages.append((changed ? "⚠️ Changement de voie" : "🚉 Voie affichée",
                                 "\(label) part de la voie \(platform) à \(hhmm(state.realDeparture))" + (changed ? " (au lieu de \(previous!.platform!))." : ".")))
            }
        }
        if !state.cancelled, let platform = state.arrivalPlatform, platform != previous?.arrivalPlatform {
            let old = previous?.arrivalPlatform
            messages.append((old != nil ? "⚠️ Changement de voie à l’arrivée" : "🚉 Voie d’arrivée",
                             "\(label) arrivera à \(ticket.destination) voie \(platform) à \(hhmm(arrival))" + (old != nil ? " (au lieu de \(old!))." : ".")))
        }
        all[ticket.id] = now
        UserDefaults.standard.set(try? JSONEncoder().encode(all.filter { $0.key == ticket.id || all.count < 20 }), forKey: key)

        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        // The server sends these alerts (even with the app closed): avoid duplicates.
        if OllivRailServer.handlesAlerts { center.removePendingNotificationRequests(withIdentifiers: ["trip-arrival-" + ticket.id]); return }
        for (i, message) in messages.enumerated() {
            let content = UNMutableNotificationContent()
            content.title = message.0; content.body = message.1; content.sound = .default
            content.threadIdentifier = "trip-" + ticket.id; content.userInfo = ["ticketID": ticket.id]
            try? await center.add(UNNotificationRequest(identifier: "trip-\(ticket.id)-\(Date().timeIntervalSince1970)-\(i)", content: content, trigger: nil))
        }
        // 5 minutes before the real arrival, rescheduled at every update.
        let arrivalID = "trip-arrival-" + ticket.id
        center.removePendingNotificationRequests(withIdentifiers: [arrivalID])
        let fire = arrival.addingTimeInterval(-5 * 60).timeIntervalSinceNow
        if !state.cancelled, fire > 5 {
            let content = UNMutableNotificationContent()
            content.title = "🚆 Arrivée dans 5 minutes"
            content.body = "\(label) arrive à \(ticket.destination) à \(hhmm(arrival)). Prépare tes affaires."
            content.sound = .default; content.threadIdentifier = "trip-" + ticket.id; content.userInfo = ["ticketID": ticket.id]
            try? await center.add(UNNotificationRequest(identifier: arrivalID, content: content,
                                                         trigger: UNTimeIntervalNotificationTrigger(timeInterval: fire, repeats: false)))
        }
    }
}

/// Keeps OllivRail awake in the background during a trip (low-precision
/// location, blue arrow shown by iOS) and refreshes the trip every minute.
@MainActor final class TripBackgroundKeeper: NSObject, CLLocationManagerDelegate {
    static let shared = TripBackgroundKeeper()
    private let manager = CLLocationManager()
    private var loop: Task<Void, Never>?
    private var running = false

    func update(active: Bool) {
        if active { start() } else { stop() }
    }
    private func start() {
        guard !running else { return }
        manager.delegate = self
        let status = manager.authorizationStatus
        if status == .notDetermined { manager.requestWhenInUseAuthorization() }
        guard status == .authorizedWhenInUse || status == .authorizedAlways else { return }
        running = true
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 2_000
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        loop = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                TrainLiveActivityManager.refresh(with: [])
            }
        }
    }
    private func stop() {
        guard running else { return }
        running = false
        loop?.cancel(); loop = nil
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in TrainLiveActivityManager.refresh(with: []) }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
}
