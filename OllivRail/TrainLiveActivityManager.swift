import Foundation
import SwiftUI
import ActivityKit
import WidgetKit
import MapKit
import EventKit
import AppIntents
import AlarmKit
import BackgroundTasks
import CoreLocation
import UserNotifications
import WatchConnectivity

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
        // « Afficher mon billet » straight from a trip notification.
        let show = UNNotificationAction(identifier: "SHOW_TICKET", title: "Afficher mon billet", options: [.foreground], icon: UNNotificationActionIcon(systemImageName: "qrcode"))
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: "NEXTSTOP_TRIP", actions: [show], intentIdentifiers: [], options: [])
        ])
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
        if !tickets.isEmpty { lastTickets = tickets; OllivRailServer.syncTrips(tickets); OfflineCache.prefetch(tickets); SpotlightIndex.update(tickets) }
        let list = tickets.isEmpty ? lastTickets : tickets
        guard !refreshing else { pending = list; return }
        refreshing = true
        Task { @MainActor in
            await run(list)
            refreshing = false
            if let next = pending { pending = nil; refresh(with: next) }
        }
    }

    private static var lastFollowedCheck = Date.distantPast
    /// Last time the trips were refreshed (diagnostic screen).
    static var lastRunAt: Date?
    private static func run(_ tickets: [Ticket]) async {
        let now = Date()
        lastRunAt = now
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
        await ConnectionWatch.check(tickets, now: now, planBOnly: OllivRailServer.handlesAlerts)
        await TrafficWatch.check(tickets, now: now)
        await FavoriteWatch.check(tickets, now: now)
        await WeatherWatch.check(tickets, now: now)
        await MorningBrief.plan(tickets, now: now)
        await FavoriteRoutes.refreshWidget()
        await MaxAlerts.check()
        await OfflinePack.prepare(tickets, now: now)
        CloudSync.start(); CloudSync.push()
        MonthlyRecap.sendIfDue(now: now)
        if now.timeIntervalSince(lastFollowedCheck) > 600 { lastFollowedCheck = now; await FollowedTrains.check() }
        await updateWidget(tickets, now: now)
        await LeaveReminder.update(tickets, now: now)
        await BookingReminder.check(tickets, now: now)
        CalendarSync.sync(tickets)
    }

    /// Next train for the home-screen widget (live platform and delay in the last 3 h).
    private static var lastWidgetSnapshot: NextTrainSnapshot?
    private static var lastWake: Date?
    private static func updateWidget(_ tickets: [Ticket], now: Date) async {
        let next = tickets
            .filter { $0.arrival > now.timeIntervalSince1970 && !$0.trainNumber.isEmpty }
            .sorted { $0.departure < $1.departure }.first
        guard let next else {
            if lastWidgetSnapshot != nil { NextTrainSnapshot.save(nil); lastWidgetSnapshot = nil; WidgetCenter.shared.reloadAllTimelines() }
            WatchSync.send(nil, ticket: nil)
            return
        }
        var snapshot = NextTrainSnapshot(
            ticketID: next.id, trainLabel: label(for: next), origin: next.origin, destination: next.destination,
            departure: next.departureDate, arrival: next.arrivalDate, platform: nil,
            coach: next.coach, seat: next.seat, delayMinutes: 0, cancelled: false, updatedAt: now)
        if next.departure - now.timeIntervalSince1970 < 3 * 3600 {
            var live = await liveState(for: next)
            snapshot.platform = live.platform
            snapshot.delayMinutes = live.departureDelayMinutes
            snapshot.cancelled = live.cancelled
            if now >= live.realDeparture {
                await mergeOnboard(&live, ticket: next, now: now)
                await fillNextStopPlatform(&live, ticket: next)
                snapshot.arrivalDelay = live.delayMinutes
                snapshot.nextStop = live.nextStop
                snapshot.nextStopTime = live.nextStopTime.map { Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded() * 60) }
                snapshot.nextStopPlatform = live.nextStopPlatform
            }
        }
        var compared = snapshot; compared.updatedAt = lastWidgetSnapshot?.updatedAt ?? now
        let wake: Date? = SleepMode.isOn(next.id)
            ? next.arrivalDate.addingTimeInterval(Double(snapshot.arrivalDelay ?? snapshot.delayMinutes) * 60) : nil
        guard compared != lastWidgetSnapshot || wake != lastWake else { return }
        lastWake = wake
        WatchSync.send(snapshot, ticket: next, wake: wake)
        NextTrainSnapshot.save(snapshot)
        lastWidgetSnapshot = snapshot
        WidgetCenter.shared.reloadAllTimelines()
    }

    private static func show(_ ticket: Ticket, now: Date) async {
        var state = TrainActivityAttributes.ContentState(
            departure: ticket.departureDate, arrival: Date(timeIntervalSince1970: ticket.arrival),
            delayMinutes: 0, nextStop: nil, nextStopTime: nil, status: nil, cancelled: false)
        await enrich(&state, ticket: ticket, now: now)
        await mergeOnboard(&state, ticket: ticket, now: now)
        await fillNextStopPlatform(&state, ticket: ticket)
        await TripAlerts.process(ticket: ticket, state: state, label: label(for: ticket))
        DelayHistory.record(ticket: ticket, state: state, now: now)
        PunctualityLog.record(train: ticket.trainNumber, day: ticket.departureDate, delay: state.delayMinutes)
        await WakeAlarm.follow(ticket: ticket, state: state)
        // Re-render exactly when the display must change: 5 min before boarding
        // closes, at closing, at departure, then at arrival.
        let closing = state.realDeparture.addingTimeInterval(-Double(BoardingCountdown.closingMinutes(for: ticket) ?? 2) * 60)
        let arrivalDate = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        let transitions = [closing.addingTimeInterval(-5 * 60), closing, state.realDeparture, arrivalDate]
        let stale = transitions.filter { $0 > now }.min() ?? now.addingTimeInterval(15 * 60)
        let content = ActivityContent(state: state, staleDate: stale)

        scheduleStopNotification(state, ticket: ticket, now: now)
        SleepMode.plan(ticket: ticket, arrival: state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60), now: now)
        if let activity = Activity<TrainActivityAttributes>.activities.first(where: { $0.attributes.ticketID == ticket.id }) {
            OllivRailServer.observe(activity)
            if now > arrivalDate { TripSummary.sendIfNeeded(ticket: ticket, state: state, stops: schedules[ticket.id]) }
            if now > arrivalDate.addingTimeInterval(5 * 60) {
                await activity.end(content, dismissalPolicy: .after(arrivalDate.addingTimeInterval(15 * 60)))
            } else if let voie = state.platform, voie != shownPlatforms[ticket.id], now < state.realDeparture {
                // Platform just announced (or changed): the Dynamic Island expands with a sound.
                let changed = shownPlatforms[ticket.id] != nil
                shownPlatforms[ticket.id] = voie
                let alert = AlertConfiguration(title: LocalizedStringResource(stringLiteral: (changed ? "Changement de voie · " : "Voie ") + voie),
                                               body: LocalizedStringResource(stringLiteral: label(for: ticket) + " · départ " + hhmm(state.realDeparture)
                                                   + (ticket.coach.isEmpty ? "" : " · voiture \(ticket.coach)" + (state.coachPosition.map { " " + $0 } ?? ""))),
                                               sound: .default)
                await activity.update(content, alertConfiguration: alert)
            } else if let alert = stopAlert(state, ticket: ticket, now: now) {
                // 5 min before an intermediate stop: the Dynamic Island expands.
                await activity.update(content, alertConfiguration: alert)
            } else {
                if let voie = state.platform { shownPlatforms[ticket.id] = voie }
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

    /// On board, the train's own Wi-Fi portal is the most precise source:
    /// next stop, its real time, current delay and speed.
    private static func mergeOnboard(_ state: inout TrainActivityAttributes.ContentState, ticket: Ticket, now: Date) async {
        let arrival = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        guard now >= state.realDeparture.addingTimeInterval(-5 * 60), now < arrival else { return }
        let portal = OnboardPortal.shared
        await portal.poll()
        guard portal.provider != nil, let updated = portal.updatedAt, now.timeIntervalSince(updated) < 180 else { return }
        state.speedKmh = portal.speedKmh
        if let lat = portal.latitude, let lon = portal.longitude {
            OllivRailServer.sendPosition(tripID: ticket.id, lat: lat, lon: lon, speed: portal.speedKmh)
        }
        if let delay = portal.delayMinutes, delay >= 0 { state.delayMinutes = delay }
        if let next = portal.nextStop {
            state.nextStop = next.name
            if let time = next.time { state.nextStopTime = time }
        }
    }

    // MARK: Prochain arrêt dans 5 min (Dynamic Island + notification)

    private static var alertedStops: Set<String> = []
    static var stopAlertsEnabled: Bool { UserDefaults.standard.object(forKey: "nextstop.stopAlerts") as? Bool ?? true }

    /// Intermediate stop only: the destination has its own arrival reminder.
    private static func upcomingStop(_ state: TrainActivityAttributes.ContentState, ticket: Ticket, now: Date) -> (id: String, name: String, time: Date)? {
        guard stopAlertsEnabled, now >= state.realDeparture.addingTimeInterval(-60),
              let name = state.nextStop, let time = state.nextStopTime, time > now else { return nil }
        let key = name.searchKey, destination = ticket.destination.searchKey
        if key.contains(destination) || destination.contains(key) { return nil }
        return (ticket.id + "|" + key, name, time)
    }
    private static func stopBody(_ name: String, _ time: Date, _ state: TrainActivityAttributes.ContentState) -> String {
        name + " à " + hhmm(time) + (state.nextStopPlatform.map { " · voie " + $0 } ?? "")
    }
    /// Notification 5 min before the stop, re-planned each update with the latest delay.
    private static func scheduleStopNotification(_ state: TrainActivityAttributes.ContentState, ticket: Ticket, now: Date) {
        guard let stop = upcomingStop(state, ticket: ticket, now: now) else { return }
        let identifier = "nextstop.stop." + stop.id
        let fire = stop.time.addingTimeInterval(-5 * 60)
        let content = UNMutableNotificationContent()
        content.title = "Prochain arrêt dans 5 min"
        content.body = stopBody(stop.name, stop.time, state)
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = "NEXTSTOP_TRIP"
        content.userInfo = ["ticketID": ticket.id]
        if fire > now.addingTimeInterval(5) {
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fire.timeIntervalSince(now), repeats: false)
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
        }
    }
    private static func stopAlert(_ state: TrainActivityAttributes.ContentState, ticket: Ticket, now: Date) -> AlertConfiguration? {
        guard let stop = upcomingStop(state, ticket: ticket, now: now),
              stop.time.timeIntervalSince(now) <= 5 * 60, !alertedStops.contains(stop.id) else { return nil }
        alertedStops.insert(stop.id)
        let minutes = max(1, Int((stop.time.timeIntervalSince(now) / 60).rounded(.up)))
        return AlertConfiguration(title: LocalizedStringResource(stringLiteral: "Prochain arrêt dans \(minutes) min"),
                                  body: LocalizedStringResource(stringLiteral: stopBody(stop.name, stop.time, state)),
                                  sound: .default)
    }

    private static var schedules: [String: TrainSchedule] = [:]
    /// Platforms already found, per ticket and station (boards are not re-read each minute).
    private static var stopPlatforms: [String: String] = [:]

    /// Platform at the next stop, from that station's live board (arrival line first).
    private static func fillNextStopPlatform(_ state: inout TrainActivityAttributes.ContentState, ticket: Ticket) async {
        guard let name = state.nextStop else { return }
        let key = name.searchKey
        if key.contains(ticket.destination.searchKey) || ticket.destination.searchKey.contains(key), let voie = state.arrivalPlatform {
            state.nextStopPlatform = voie; return
        }
        let cacheKey = ticket.id + "|" + key
        if let voie = stopPlatforms[cacheKey] { state.nextStopPlatform = voie; return }
        guard let stop = schedules[ticket.id]?.stops.first(where: { $0.name.searchKey.contains(key) || key.contains($0.name.searchKey) }),
              !stop.code.isEmpty,
              let board = try? await LiveRailService.board(stationCode: stop.code, date: ticket.departureDate) else { return }
        let matches = board.trains.filter { $0.trainNo == ticket.trainNumber && $0.voie?.value.isEmpty == false }
        if let voie = (matches.first { $0.isDeparture == false } ?? matches.first)?.voie?.value {
            stopPlatforms[cacheKey] = voie
            state.nextStopPlatform = voie
            PlatformHistory.record(train: ticket.trainNumber, station: name, platform: voie, day: ticket.departureDate)
        }
    }

    private static var shownPlatforms: [String: String] = [:]
    private static func hhmm(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
        f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
        return f.string(from: date)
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
            schedules[ticket.id] = schedule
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
                PlatformHistory.record(train: ticket.trainNumber, station: ticket.origin, platform: voie, day: ticket.departureDate)
            }
            // Arrival platform, from the destination station's live board.
            let destinationStop = schedule.stops.last { $0.name.searchKey.contains(destinationKey) || destinationKey.contains($0.name.searchKey) }
            if let code = destinationStop?.code, !code.isEmpty,
               let board = try? await LiveRailService.board(stationCode: code, date: ticket.departureDate) {
                let matches = board.trains.filter { $0.trainNo == ticket.trainNumber && $0.voie?.value.isEmpty == false }
                state.arrivalPlatform = (matches.first { $0.isDeparture == false } ?? matches.first)?.voie?.value
                if let voie = state.arrivalPlatform {
                    PlatformHistory.record(train: ticket.trainNumber, station: ticket.destination, platform: voie, day: ticket.departureDate)
                }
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
            OfflinePack.recordLive(ticket.id, delay: state.delayMinutes, departureDelay: state.departureDelayMinutes, now: now)
        } else if let pack = OfflinePack.load(ticket.id), pack.lastLive != nil {
            // No network (tunnel, white zone): last known delay, and the next stop
            // estimated from the timetable until live data returns.
            state.delayMinutes = pack.lastDelay
            state.departureDelayMinutes = pack.lastDepartureDelay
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
            if response.actionIdentifier == "SHOW_TICKET", let url = URL(string: "ollivrail://ticket") {
                await MainActor.run { RailStore.current?.handleDeepLink(url) }
                return
            }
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
                                 "\(label) part de la voie \(platform) à \(hhmm(state.realDeparture))" + (changed ? " (au lieu de \(previous!.platform!))." : ".")
                                 + (ticket.coach.isEmpty ? "" : " Voiture \(ticket.coach)" + (state.coachPosition.map { ", " + $0 + " du train." } ?? "."))))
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
            content.interruptionLevel = .timeSensitive
            content.title = message.0; content.body = message.1; content.sound = .default
            content.categoryIdentifier = "NEXTSTOP_TRIP"; content.threadIdentifier = "trip-" + ticket.id; content.userInfo = ["ticketID": ticket.id]
            try? await center.add(UNNotificationRequest(identifier: "trip-\(ticket.id)-\(Date().timeIntervalSince1970)-\(i)", content: content, trigger: nil))
        }
        // Some minutes before the real arrival (5 by default), rescheduled at every update.
        let arrivalID = "trip-arrival-" + ticket.id
        center.removePendingNotificationRequests(withIdentifiers: [arrivalID])
        let lead = ArrivalReminder.minutes
        let fire = arrival.addingTimeInterval(-Double(lead) * 60).timeIntervalSinceNow
        if !state.cancelled, fire > 5 {
            let content = UNMutableNotificationContent()
            content.interruptionLevel = .timeSensitive
            content.title = "🚆 Arrivée dans \(lead) minutes"
            content.body = "\(label) arrive à \(ticket.destination) à \(hhmm(arrival)). Prépare tes affaires."
            content.sound = .default; content.categoryIdentifier = "NEXTSTOP_TRIP"; content.threadIdentifier = "trip-" + ticket.id; content.userInfo = ["ticketID": ticket.id]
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


// MARK: - Rappel « Il est temps de partir »

/// Local notification telling when to leave for the station: travel time to the
/// departure station (public transport, otherwise car or walking) from the last
/// known position, plus 15 min of margin, recomputed every 15 min.
@MainActor enum LeaveReminder {
    private static var lastRun = Date.distantPast
    private static var stationCache: [String: CLLocationCoordinate2D] = [:]
    static var enabled: Bool { UserDefaults.standard.object(forKey: "nextstop.leaveReminder") as? Bool ?? true }
    private static let locationManager = CLLocationManager()
    static func requestPermission() {
        if locationManager.authorizationStatus == .notDetermined { locationManager.requestWhenInUseAuthorization() }
    }

    private static var missWarned = Set<String>()
    static func update(_ tickets: [Ticket], now: Date) async {
        guard enabled, now.timeIntervalSince(lastRun) > 15 * 60 else { return }
        let next = tickets.filter { $0.departure > now.timeIntervalSince1970 + 10 * 60 && $0.departure < now.timeIntervalSince1970 + 5 * 3600 }
            .sorted { $0.departure < $1.departure }.first
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("leave-") }
        guard let next else { center.removePendingNotificationRequests(withIdentifiers: pending); return }
        lastRun = now
        let manager = locationManager
        guard [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus),
              let here = manager.location, now.timeIntervalSince(here.timestamp) < 3600,
              let station = await coordinate(of: next.origin) else { return }
        let stationLocation = CLLocation(latitude: station.latitude, longitude: station.longitude)
        let id = "leave-" + next.id
        center.removePendingNotificationRequests(withIdentifiers: pending)
        if here.distance(from: stationLocation) < 500 { return }   // already at the station
        guard let travel = await travelTime(from: here.coordinate, to: station) else { return }
        let live = await TrainLiveActivityManager.liveState(for: next)
        let leaveAt = live.realDeparture.addingTimeInterval(-travel - 15 * 60)
        // Already too late to arrive 5 min before departure: urgent warning, once.
        if live.realDeparture.addingTimeInterval(-travel - 5 * 60) < now, !missWarned.contains(next.id) {
            missWarned.insert(next.id)
            let warn = UNMutableNotificationContent()
            warn.title = "⏱️ Tu risques de rater ton train"
            warn.body = "Train \(next.trainNumber) à \(hhmm(live.realDeparture)) : il te faut environ \(Int((travel / 60).rounded())) min pour rejoindre \(next.origin). Pars tout de suite."
                + (live.platform.map { " Voie \($0)." } ?? "")
            warn.sound = .default
            warn.interruptionLevel = .timeSensitive
            warn.userInfo = ["ticketID": next.id]
            try? await center.add(UNNotificationRequest(identifier: "miss-" + next.id, content: warn, trigger: nil))
        }
        guard leaveAt > now.addingTimeInterval(60) else { return }
        let content = UNMutableNotificationContent()
        content.title = "🚶 C’est l’heure de partir"
        let voie = live.platform.map { " Voie \($0)." } ?? ""
        content.body = "Train \(next.trainNumber) à \(hhmm(live.realDeparture)) depuis \(next.origin) : environ \(Int((travel / 60).rounded())) min pour y aller.\(voie)"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = "NEXTSTOP_TRIP"
        content.threadIdentifier = "trip-" + next.id
        content.userInfo = ["ticketID": next.id]
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: leaveAt.timeIntervalSince(now), repeats: false)
        try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    private static func hhmm(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
        f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
    static func coordinate(of station: String) async -> CLLocationCoordinate2D? {
        if let known = stationCache[station] { return known }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = station.lowercased().hasPrefix("gare") ? station : "Gare " + station
        request.region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 46.6, longitude: 2.4),
                                            span: MKCoordinateSpan(latitudeDelta: 12, longitudeDelta: 14))
        guard let item = try? await MKLocalSearch(request: request).start().mapItems.first else { return nil }
        let c = item.placemark.coordinate
        stationCache[station] = c
        return c
    }
    static func travelTime(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) async -> TimeInterval? {
        let distance = CLLocation(latitude: from.latitude, longitude: from.longitude)
            .distance(from: CLLocation(latitude: to.latitude, longitude: to.longitude))
        let types: [MKDirectionsTransportType] = distance < 1500 ? [.walking] : [.transit, .automobile]
        for type in types {
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
            request.transportType = type
            if let eta = try? await MKDirections(request: request).calculateETA() { return eta.expectedTravelTime }
        }
        return nil
    }
}

// MARK: - Trajets dans le Calendrier

/// Optional: each upcoming trip becomes an event in a « NextStop » calendar,
/// updated when the ticket changes and removed when it disappears.
@MainActor enum CalendarSync {
    static let store = EKEventStore()
    private static let enabledKey = "nextstop.calendarSync"
    private static let calendarKey = "nextstop.calendarID"
    private static let eventsKey = "nextstop.calendarEvents"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    static func setEnabled(_ on: Bool) async -> Bool {
        if on {
            let granted = (try? await store.requestFullAccessToEvents()) ?? false
            UserDefaults.standard.set(granted, forKey: enabledKey)
            if granted { sync(TrainLiveActivityManager.lastTickets) }
            return granted
        }
        UserDefaults.standard.set(false, forKey: enabledKey)
        return false
    }

    /// Calendar picked by the user (empty: the « NextStop » calendar created by the app).
    private static let choiceKey = "nextstop.calendarChoice"
    static var choice: String {
        get { UserDefaults.standard.string(forKey: choiceKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: choiceKey); sync(TrainLiveActivityManager.lastTickets) }
    }
    /// Calendars that can receive events, by title.
    static func writableCalendars() -> [EKCalendar] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        let ownID = UserDefaults.standard.string(forKey: calendarKey)
        return store.calendars(for: .event)
            .filter { $0.allowsContentModifications && $0.calendarIdentifier != ownID }
            .sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
    }

    private static func calendar() -> EKCalendar? {
        if !choice.isEmpty, let picked = store.calendar(withIdentifier: choice), picked.allowsContentModifications { return picked }
        if let id = UserDefaults.standard.string(forKey: calendarKey), let found = store.calendar(withIdentifier: id) { return found }
        let calendar = EKCalendar(for: .event, eventStore: store)
        calendar.title = "NextStop"
        calendar.cgColor = CGColor(red: 0.90, green: 0.76, blue: 0.48, alpha: 1)
        guard let source = store.defaultCalendarForNewEvents?.source
                ?? store.sources.first(where: { $0.sourceType == .calDAV })
                ?? store.sources.first(where: { $0.sourceType == .local }) else { return nil }
        calendar.source = source
        guard (try? store.saveCalendar(calendar, commit: true)) != nil else { return nil }
        UserDefaults.standard.set(calendar.calendarIdentifier, forKey: calendarKey)
        return calendar
    }

    static func sync(_ tickets: [Ticket]) {
        guard enabled, EKEventStore.authorizationStatus(for: .event) == .fullAccess, let calendar = calendar() else { return }
        let now = Date().timeIntervalSince1970
        var seen = Set<String>()
        let upcoming = tickets.filter { $0.arrival > now && !$0.trainNumber.isEmpty }
            .sorted { $0.departure < $1.departure }
            .filter { seen.insert($0.trainNumber + "|" + String(Int($0.departure / 60))).inserted }
        var map = UserDefaults.standard.dictionary(forKey: eventsKey) as? [String: String] ?? [:]
        var keep = Set<String>()
        for t in upcoming {
            let key = t.trainNumber + "|" + String(Int(t.departure / 60))
            keep.insert(key)
            let event = map[key].flatMap { store.event(withIdentifier: $0) } ?? EKEvent(eventStore: store)
            let raw = t.trainLabel.trimmingCharacters(in: .whitespaces)
            let label = raw.contains(t.trainNumber) ? raw : (raw.isEmpty ? "Train" : raw) + " " + t.trainNumber
            let title = "🚆 \(label) · \(t.origin) → \(t.destination)"
            let notes = [t.coach.isEmpty ? nil : "Voiture \(t.coach)", t.seat.isEmpty ? nil : "Place \(t.seat)",
                         t.fareName.isEmpty ? nil : t.fareName].compactMap { $0 }.joined(separator: " · ")
            if event.title == title, event.startDate == t.departureDate, event.endDate == t.arrivalDate, event.notes == notes,
               event.calendar?.calendarIdentifier == calendar.calendarIdentifier { continue }
            event.calendar = calendar
            event.title = title
            event.startDate = t.departureDate
            event.endDate = t.arrivalDate
            event.location = t.origin
            event.notes = notes
            event.url = URL(string: "ollivrail://trip/" + t.id)
            if (try? store.save(event, span: .thisEvent, commit: false)) != nil { map[key] = event.eventIdentifier }
        }
        for (key, id) in map where !keep.contains(key) {
            // A trip no longer in the list (exchanged or cancelled) leaves the calendar; past trips stay.
            if let event = store.event(withIdentifier: id), event.startDate > Date() { try? store.remove(event, span: .thisEvent, commit: false) }
            map.removeValue(forKey: key)
        }
        try? store.commit()
        UserDefaults.standard.set(map, forKey: eventsKey)
    }
}

// MARK: - Siri et Raccourcis

struct NextTrainIntent: AppIntent {
    static var title: LocalizedStringResource = "Mon prochain train"
    static var description = IntentDescription("Heure, voie, voiture et retard de votre prochain train.")
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let t = NextTrainSnapshot.load(), t.arrival > Date() else {
            return .result(dialog: IntentDialog(stringLiteral: "Aucun train n’est prévu pour le moment."))
        }
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.timeZone = TimeZone(identifier: "Europe/Paris")
        f.dateFormat = Calendar.current.isDateInToday(t.departure) ? "HH'h'mm" : "EEEE d MMMM 'à' HH'h'mm"
        let dep = t.departure.addingTimeInterval(Double(t.delayMinutes) * 60)
        var text = "\(t.trainLabel) pour \(t.destination), départ \(Calendar.current.isDateInToday(t.departure) ? "à " : "le ")\(f.string(from: dep)) de \(t.origin)."
        if t.cancelled { text = "Attention, \(t.trainLabel) de \(f.string(from: t.departure)) est supprimé." }
        else {
            if t.delayMinutes > 0 { text += " Retard de \(t.delayMinutes) minutes." }
            if let p = t.platform { text += " Voie \(p)." }
            if !t.coach.isEmpty { text += " Voiture \(t.coach)" + (t.seat.isEmpty ? "." : ", place \(t.seat).") }
        }
        return .result(dialog: IntentDialog(stringLiteral: text))
    }
}

struct ShowTicketIntent: AppIntent {
    static var title: LocalizedStringResource = "Afficher mon billet"
    static var description = IntentDescription("Ouvre le billet du prochain train en plein écran, prêt pour le portique.")
    static var openAppWhenRun: Bool = true
    @MainActor func perform() async throws -> some IntentResult {
        if let url = URL(string: "ollivrail://ticket") { RailStore.current?.handleDeepLink(url) }
        return .result()
    }
}

struct NextStopShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ShowTicketIntent(),
                    phrases: ["Montre mon billet \(.applicationName)",
                              "Mon billet \(.applicationName)",
                              "Affiche mon billet sur \(.applicationName)"],
                    shortTitle: "Mon billet", systemImageName: "qrcode")
        AppShortcut(intent: NextTrainIntent(),
                    phrases: ["Mon prochain train sur \(.applicationName)",
                              "Prochain train \(.applicationName)",
                              "Quel est mon prochain train sur \(.applicationName)"],
                    shortTitle: "Prochain train", systemImageName: "tram.fill")
        AppShortcut(intent: PlatformIntent(),
                    phrases: ["Quelle voie pour mon train \(.applicationName)",
                              "Voie de mon train \(.applicationName)",
                              "À quelle voie est mon train sur \(.applicationName)"],
                    shortTitle: "Voie", systemImageName: "signpost.right")
        AppShortcut(intent: DelayIntent(),
                    phrases: ["Retard de mon train \(.applicationName)",
                              "Mon train est-il en retard \(.applicationName)",
                              "Quel est mon retard sur \(.applicationName)"],
                    shortTitle: "Retard", systemImageName: "clock.badge.exclamationmark")
        AppShortcut(intent: SleepModeIntent(),
                    phrases: ["Active le mode sommeil \(.applicationName)",
                              "Je dors dans le train \(.applicationName)",
                              "Réveille-moi avant l’arrivée \(.applicationName)"],
                    shortTitle: "Mode sommeil", systemImageName: "bed.double.fill")
        AppShortcut(intent: OnBoardIntent(),
                    phrases: ["Je suis à bord \(.applicationName)",
                              "Je monte dans le train \(.applicationName)"],
                    shortTitle: "Je suis à bord", systemImageName: "tram.fill")
    }
}


// MARK: - Historique des retards

/// Real delay of each train taken (departure and arrival), kept on this iPhone,
/// for the statistics and « en moyenne, ce train arrive avec … de retard ».
enum DelayHistory {
    struct Entry: Codable, Hashable {
        var train: String
        var date: String
        var origin: String
        var destination: String
        var departureDelay: Int
        var arrivalDelay: Int
        var cancelled: Bool
        var plannedArrival: Double
    }
    private static let key = "nextstop.delayHistory"
    static func all() -> [Entry] {
        let dict = (UserDefaults.standard.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        return Array(dict.values)
    }
    static func record(ticket: Ticket, state: TrainActivityAttributes.ContentState, now: Date) {
        var dict = (UserDefaults.standard.data(forKey: key)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        let date = railServiceDate(ticket.departureDate)
        let id = ticket.trainNumber + "|" + date
        var entry = dict[id] ?? Entry(train: ticket.trainNumber, date: date, origin: ticket.origin, destination: ticket.destination,
                                      departureDelay: 0, arrivalDelay: 0, cancelled: false, plannedArrival: ticket.arrival)
        // Only what was seen once the train ran: the last value before arrival wins.
        if now.timeIntervalSince1970 >= ticket.departure - 30 * 60 {
            entry.departureDelay = state.departureDelayMinutes
            if now.timeIntervalSince1970 <= ticket.arrival + Double(state.delayMinutes) * 60 + 20 * 60 { entry.arrivalDelay = state.delayMinutes }
            entry.cancelled = state.cancelled
            dict[id] = entry
        }
        if dict.count > 400 { dict = Dictionary(uniqueKeysWithValues: dict.sorted { $0.value.plannedArrival > $1.value.plannedArrival }.prefix(350).map { ($0.key, $0.value) }) }
        if let data = try? JSONEncoder().encode(dict) { UserDefaults.standard.set(data, forKey: key) }
    }
    static func entry(for ticket: Ticket) -> Entry? {
        all().first { $0.train == ticket.trainNumber && $0.date == railServiceDate(ticket.departureDate) }
    }
    /// Average arrival delay of a train number over past trips (at least 2).
    static func average(train: String) -> (minutes: Int, count: Int)? {
        let past = all().filter { $0.train == train && !$0.cancelled && $0.plannedArrival < Date().timeIntervalSince1970 }
        guard past.count >= 2 else { return nil }
        return (Int((Double(past.reduce(0) { $0 + $1.arrivalDelay }) / Double(past.count)).rounded()), past.count)
    }
}


enum ArrivalReminder {
    /// Minutes before arrival for the « Arrivée dans … » reminder (5, 10 or 15).
    static var minutes: Int {
        let m = UserDefaults.standard.integer(forKey: "nextstop.arrivalAlertMinutes")
        return [5, 10, 15].contains(m) ? m : 5
    }
}


// MARK: - Réveil à bord

struct NextStopAlarmData: AlarmMetadata {}

/// Alarm before the traveller's stop: a real alarm (AlarmKit, rings even in
/// silent mode) on iOS 26+, otherwise a time-sensitive notification.
/// Moved automatically when the train is late.
@MainActor enum WakeAlarm {
    private struct Saved: Codable { var ticketID: String; var alarmID: UUID; var fireAt: Date }
    private static let key = "nextstop.wakeAlarm"
    static var minutesBefore: Int {
        let m = UserDefaults.standard.integer(forKey: "nextstop.wakeMinutes"); return m > 0 ? m : 10
    }
    private static var saved: Saved? {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: key) }
    }
    static func isOn(for ticket: Ticket) -> Bool { saved?.ticketID == ticket.id && (saved?.fireAt ?? .distantPast) > Date() }

    @discardableResult
    static func enable(for ticket: Ticket) async -> Bool {
        let live = await TrainLiveActivityManager.liveState(for: ticket)
        let arrival = ticket.arrivalDate.addingTimeInterval(Double(live.delayMinutes) * 60)
        return await schedule(ticket: ticket, at: arrival.addingTimeInterval(-Double(minutesBefore) * 60))
    }
    static func disable() async {
        if let s = saved { await cancel(s) }
        saved = nil
    }
    /// Keeps the alarm in step with the live arrival time.
    static func follow(ticket: Ticket, state: TrainActivityAttributes.ContentState) async {
        guard let s = saved, s.ticketID == ticket.id else { return }
        let target = state.arrival.addingTimeInterval(Double(state.delayMinutes - minutesBefore) * 60)
        if abs(target.timeIntervalSince(s.fireAt)) >= 60, target > Date() { _ = await schedule(ticket: ticket, at: target) }
    }

    private static func schedule(ticket: Ticket, at date: Date) async -> Bool {
        guard date > Date().addingTimeInterval(30) else { return false }
        if let s = saved { await cancel(s) }
        let id = UUID()
        var ok = false
        if #available(iOS 26.0, *) {
            ok = await scheduleAlarm(id: id, ticket: ticket, at: date)
        }
        if !ok {
            let content = UNMutableNotificationContent()
            content.title = "⏰ Réveillez-vous, \(ticket.destination) dans \(minutesBefore) min"
            content.body = "Votre arrêt approche. Préparez vos affaires."
            content.sound = .defaultCritical
            content.interruptionLevel = .timeSensitive
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: date.timeIntervalSinceNow, repeats: false)
            ok = (try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "wake-" + id.uuidString, content: content, trigger: trigger))) != nil
        }
        if ok { saved = Saved(ticketID: ticket.id, alarmID: id, fireAt: date) }
        return ok
    }
    private static func cancel(_ s: Saved) async {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["wake-" + s.alarmID.uuidString])
        if #available(iOS 26.0, *) { try? AlarmManager.shared.cancel(id: s.alarmID) }
    }
    @available(iOS 26.0, *)
    private static func scheduleAlarm(id: UUID, ticket: Ticket, at date: Date) async -> Bool {
        guard (try? await AlarmManager.shared.requestAuthorization()) == .authorized else { return false }
        let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: "\(ticket.destination) dans \(minutesBefore) min"),
                                            stopButton: AlarmButton(text: "OK", textColor: .white, systemImageName: "checkmark"))
        let attributes = AlarmAttributes<NextStopAlarmData>(presentation: AlarmPresentation(alert: alert), metadata: NextStopAlarmData(),
                                                            tintColor: Color(red: 0.90, green: 0.76, blue: 0.48))
        let config = AlarmManager.AlarmConfiguration<NextStopAlarmData>(schedule: .fixed(date), attributes: attributes)
        return (try? await AlarmManager.shared.schedule(id: id, configuration: config)) != nil
    }
}


// MARK: - Rappel de réservation (trajets habituels)

/// For a route taken regularly (3 trips or more in 4 months), a reminder when
/// the usual date approaches and no ticket has been booked yet.
@MainActor enum BookingReminder {
    private static let sentKey = "nextstop.bookingReminders"
    static var enabled: Bool { UserDefaults.standard.object(forKey: "nextstop.bookingReminder") as? Bool ?? true }

    static func check(_ tickets: [Ticket], now: Date) async {
        guard enabled else { return }
        let hour = Calendar.current.component(.hour, from: now)
        guard (9...21).contains(hour) else { return }
        let t = now.timeIntervalSince1970
        var sent = Set(UserDefaults.standard.stringArray(forKey: sentKey) ?? [])
        let fold: (String) -> String = { $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased() }
        let groups = Dictionary(grouping: tickets.filter { !$0.trainNumber.isEmpty }) { fold($0.origin) + "→" + fold($0.destination) }
        for (route, list) in groups {
            let past = list.filter { $0.departure < t && $0.departure > t - 120 * 86_400 }.map(\.departure).sorted()
            var days: [Double] = []
            for (a, b) in zip(past, past.dropFirst()) { let d = (b - a) / 86_400; if d >= 1 { days.append(d) } }
            guard past.count >= 3, days.count >= 2, let last = past.last else { continue }
            let median = days.sorted()[days.count / 2]
            guard (5...40).contains(median) else { continue }
            if list.contains(where: { $0.departure > t }) { continue }
            let expected = last + median * 86_400
            guard t >= expected - 6 * 86_400, t <= expected + 2 * 86_400 else { continue }
            let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.dateFormat = "EEEE d MMMM"
            let when = f.string(from: Date(timeIntervalSince1970: expected))
            let id = route + "|" + String(Int(expected / 86_400))
            guard !sent.contains(id), let sample = list.first else { continue }
            let content = UNMutableNotificationContent()
            content.title = "🎫 Pas encore de billet ?"
            content.body = "Vous faites souvent \(sample.origin) → \(sample.destination) (environ tous les \(Int(median.rounded())) jours). Prochain trajet vers \(when) : pensez à réserver."
            content.sound = .default
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "booking-" + id, content: content, trigger: nil))
            sent.insert(id)
        }
        UserDefaults.standard.set(Array(sent.suffix(60)), forKey: sentKey)
    }
}


// MARK: - Résumé de fin de trajet et rappels G30

@MainActor enum TripSummary {
    private static let sentKey = "nextstop.tripSummaries"
    static let g30DoneKey = "nextstop.g30Done"

    static func sendIfNeeded(ticket: Ticket, state: TrainActivityAttributes.ContentState, stops: TrainSchedule?) {
        var sent = Set(UserDefaults.standard.stringArray(forKey: sentKey) ?? [])
        guard !sent.contains(ticket.id) else { return }
        sent.insert(ticket.id)
        UserDefaults.standard.set(Array(sent.suffix(200)), forKey: sentKey)

        let start = state.realDeparture
        let end = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        let minutes = max(0, Int(end.timeIntervalSince(start) / 60))
        var parts = [minutes >= 60 ? "\(minutes / 60) h \(String(format: "%02d", minutes % 60))" : "\(minutes) min"]
        if let km = distanceKm(ticket: ticket, schedule: stops) { parts.append("≈ \(km) km") }
        parts.append(state.delayMinutes > 0 ? "retard +\(state.delayMinutes) min" : "à l’heure")
        let onboard = OnboardStats.load(train: ticket.trainNumber, day: ticket.departureDate)
        if let top = onboard?.maxSpeed, top > 0 { parts.append("vitesse max \(top) km/h") }
        if let data = onboard?.dataMB, data > 0 { parts.append("\(Int(data.rounded())) Mo de Wi-Fi") }

        let content = UNMutableNotificationContent()
        content.title = "Trajet terminé · \(ticket.origin) → \(ticket.destination)"
        content.body = parts.joined(separator: " · ")
        content.categoryIdentifier = "NEXTSTOP_TRIP"
        content.userInfo = ["ticketID": ticket.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.summary." + ticket.id, content: content, trigger: nil))

        if state.delayMinutes >= 30 { scheduleG30Reminders(ticket: ticket, delay: state.delayMinutes) }
        TripJournal.save(ticket: ticket, state: state, km: distanceKm(ticket: ticket, schedule: stops), onboard: onboard)
    }

    /// Rail distance from the timetable's stop coordinates (×1.1 for curves).
    private static func distanceKm(ticket: Ticket, schedule: TrainSchedule?) -> Int? {
        guard let stops = schedule?.stops, !stops.isEmpty else { return nil }
        let names = stops.map(\.name)
        let range = travelledRange(names, origin: ticket.origin, destination: ticket.destination)
        var total = 0.0
        var previous: CLLocation?
        for stop in stops[range] {
            guard let lat = stop.lat, let lon = stop.lon else { continue }
            let here = CLLocation(latitude: lat, longitude: lon)
            if let previous { total += here.distance(from: previous) }
            previous = here
        }
        return total > 1000 ? Int((total * 1.1 / 1000).rounded()) : nil
    }

    /// Reminders the next day, at 3 days and at 7 days, until the claim is marked as made.
    static func scheduleG30Reminders(ticket: Ticket, delay: Int) {
        guard !isG30Done(ticket.id) else { return }
        for (i, days) in [1, 3, 7].enumerated() {
            var parts = Calendar.current.dateComponents([.year, .month, .day], from: Date().addingTimeInterval(Double(days) * 86400))
            parts.hour = 19; parts.minute = 0
            let content = UNMutableNotificationContent()
            content.title = "Garantie G30 · \(delay) min de retard"
            content.body = "Pense à demander ta compensation pour le train \(ticket.trainNumber) \(ticket.origin) → \(ticket.destination)."
            content.userInfo = ["ticketID": ticket.id]
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "nextstop.g30.\(ticket.id).\(i)", content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
    }
    static func isG30Done(_ id: String) -> Bool { (UserDefaults.standard.stringArray(forKey: g30DoneKey) ?? []).contains(id) }
    static func setG30Done(_ id: String, _ done: Bool) {
        var all = Set(UserDefaults.standard.stringArray(forKey: g30DoneKey) ?? [])
        if done { all.insert(id) } else { all.remove(id) }
        UserDefaults.standard.set(Array(all), forKey: g30DoneKey)
        if done {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: (0..<3).map { "nextstop.g30.\(id).\($0)" })
        }
    }
}

// MARK: - Correspondance menacée

@MainActor enum ConnectionWatch {
    private static let key = "nextstop.connectionAlerts"

    /// Connections between two legs: alert when the margin (walk included) gets tight, then when it is missed,
    /// with the next trains to take instead (« Plan B »). When the server already sends the
    /// connection alerts, only the Plan B is sent from here.
    static func check(_ tickets: [Ticket], now: Date, planBOnly: Bool = false) async {
        guard UserDefaults.standard.object(forKey: "nextstop.connectionAlerts.on") as? Bool ?? true else { return }
        var sent = UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:]
        for (first, second) in Connections.pairs(tickets) {
            // Only from 3 h before the first train until the second one leaves.
            guard now.timeIntervalSince1970 > first.departure - 3 * 3600, now.timeIntervalSince1970 < second.departure + 600 else { continue }
            let s = await Connections.status(first, second)
            let id = first.id + ">" + second.id
            guard s.level > (sent[id] ?? 0) else { continue }
            sent[id] = s.level
            let options = await Connections.alternatives(for: second, after: s.arrival.addingTimeInterval(Double(s.walk) * 60))
            let planB = options.first.map { it in
                "Plan B : \(it.legs.map(\.trainNo).joined(separator: " + ")) à \(it.departureTime), arrivée \(it.arrivalTime)."
            }
            if planBOnly && planB == nil { continue }
            let content = UNMutableNotificationContent()
            content.title = s.level == 2 ? "❌ Correspondance manquée à \(second.origin)" : "⚠️ Correspondance trop juste à \(second.origin)"
            var body = s.level == 2
                ? (s.secondCancelled ? "Le train \(second.trainNumber) est supprimé."
                   : "Arrivée à \(hhmm(s.arrival)), après le départ du \(second.trainNumber) (\(hhmm(s.departure))).")
                : "Plus que \(max(0, s.margin)) min après \(s.walk) min de marche pour le \(second.trainNumber) (départ \(hhmm(s.departure))\(s.departurePlatform.map { ", voie " + $0 } ?? ""))."
            if let planB { body += " " + planB }
            content.body = body
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.userInfo = ["ticketID": second.id]
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.connection." + id + (planBOnly ? ".b" : ""), content: content, trigger: nil))
        }
        UserDefaults.standard.set(sent, forKey: key)
    }
    private static func hhmm(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
        f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}


// MARK: - Journal de mes trajets

/// One finished trip: times, distance, delay, speed curve and track from the train's Wi-Fi.
struct JournalEntry: Codable, Identifiable {
    var id: String
    var train: String
    var origin: String
    var destination: String
    var departure: Date
    var minutes: Int
    var km: Int?
    var delay: Int
    var maxSpeed: Int?
    var dataMB: Double?
    var speeds: [[Double]]      // [time, km/h]
    var track: [[Double]]       // [lat, lon, time]
}

@MainActor enum TripJournal {
    private static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("nextstop-journal.json")
    }
    static func all() -> [JournalEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return ((try? JSONDecoder().decode([JournalEntry].self, from: data)) ?? []).sorted { $0.departure > $1.departure }
    }
    static func save(ticket: Ticket, state: TrainActivityAttributes.ContentState, km: Int?, onboard: OnboardStats.Entry?) {
        let portal = OnboardPortal.shared
        let mine = portal.recordedTrain == ticket.trainNumber
        let start = state.realDeparture
        let end = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        let entry = JournalEntry(
            id: ticket.id, train: ticket.trainNumber, origin: ticket.origin, destination: ticket.destination,
            departure: start, minutes: max(0, Int(end.timeIntervalSince(start) / 60)), km: km, delay: state.delayMinutes,
            maxSpeed: onboard?.maxSpeed, dataMB: onboard?.dataMB,
            speeds: mine ? portal.speedSamples.map { [$0.date.timeIntervalSince1970, Double($0.kmh)] } : [],
            track: mine ? portal.track : [])
        var list = all().filter { $0.id != entry.id }
        list.insert(entry, at: 0)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Array(list.prefix(300))) { try? data.write(to: url, options: .atomic) }
    }
}

// MARK: - Grèves et travaux annoncés

@MainActor enum TrafficWatch {
    private static let key = "nextstop.trafficAlerts"
    private static var lastCheck = Date.distantPast
    /// Trips in the next 36 h: a notification for each strike or works item naming them (once each).
    static func check(_ tickets: [Ticket], now: Date) async {
        guard now.timeIntervalSince(lastCheck) > 1800 else { return }
        lastCheck = now
        var sent = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        let soon = tickets.filter { $0.departure > now.timeIntervalSince1970 && $0.departure < now.timeIntervalSince1970 + 36 * 3600 }
        for ticket in soon {
            let items = await SNCFTrafficInfo.announced(for: [ticket.origin, ticket.destination], on: ticket.departureDate)
            for item in items.prefix(2) {
                let id = ticket.id + "|" + item.id
                guard sent.insert(id).inserted else { continue }
                let content = UNMutableNotificationContent()
                content.title = (item.isWorks ? "🚧 Travaux" : "⚠️ Perturbation annoncée") + " · train \(ticket.trainNumber)"
                content.body = item.title + (item.text.isEmpty ? "" : " — " + String(item.text.prefix(160)))
                content.userInfo = ["ticketID": ticket.id]
                content.categoryIdentifier = "NEXTSTOP_TRIP"
                try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.traffic." + id, content: content, trigger: nil))
            }
        }
        UserDefaults.standard.set(Array(sent.suffix(300)), forKey: key)
    }
}

// MARK: - Récapitulatif du mois

@MainActor enum MonthlyRecap {
    private static let key = "nextstop.monthlyRecap"
    /// From the 1st of the month, once: trips, km, delay and G30 of the previous month.
    static func sendIfDue(now: Date) {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Paris")!
        guard let previous = cal.date(byAdding: .month, value: -1, to: now) else { return }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM"; f.timeZone = cal.timeZone
        let month = f.string(from: previous)
        guard UserDefaults.standard.string(forKey: key) != month else { return }
        UserDefaults.standard.set(month, forKey: key)
        let entries = DelayHistory.all().filter { $0.date.hasPrefix(month) }
        guard !entries.isEmpty else { return }
        let journal = TripJournal.all().filter { f.string(from: $0.departure) == month }
        let km = journal.compactMap(\.km).reduce(0, +)
        let late = entries.map(\.arrivalDelay).reduce(0, +)
        let g30 = entries.filter { $0.arrivalDelay >= 30 && !$0.cancelled }.count
        let name = DateFormatter(); name.locale = Locale(identifier: "fr_FR"); name.dateFormat = "LLLL"; name.timeZone = cal.timeZone
        var parts = ["\(entries.count) trajet\(entries.count > 1 ? "s" : "")"]
        if km > 0 { parts.append("≈ \(km) km") }
        parts.append(late > 0 ? "\(late) min de retard cumulé" : "aucun retard")
        if g30 > 0 { parts.append("\(g30) G30 à réclamer") }
        let content = UNMutableNotificationContent()
        content.title = "Ton mois de \(name.string(from: previous)) en train"
        content.body = parts.joined(separator: " · ")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nextstop.recap." + month, content: content, trigger: nil))
    }
}

// MARK: - Siri : voie et retard

struct PlatformIntent: AppIntent {
    static var title: LocalizedStringResource = "Voie de mon train"
    static var description = IntentDescription("La voie de départ de votre prochain train, ou celle du prochain arrêt à bord.")
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let t = NextTrainSnapshot.load(), t.arrival > Date() else {
            return .result(dialog: IntentDialog(stringLiteral: "Aucun train n’est prévu pour le moment."))
        }
        let onBoard = Date() >= t.departure.addingTimeInterval(Double(t.delayMinutes) * 60)
        if onBoard, let stop = t.nextStop {
            return .result(dialog: IntentDialog(stringLiteral: t.nextStopPlatform.map { "Prochain arrêt \(stop), voie \($0)." }
                ?? "Prochain arrêt \(stop). La voie n’est pas encore affichée."))
        }
        return .result(dialog: IntentDialog(stringLiteral: t.platform.map { "\(t.trainLabel) part de la voie \($0)." }
            ?? "La voie de \(t.trainLabel) n’est pas encore affichée."))
    }
}

struct DelayIntent: AppIntent {
    static var title: LocalizedStringResource = "Retard de mon train"
    static var description = IntentDescription("Le retard actuel de votre prochain train.")
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let t = NextTrainSnapshot.load(), t.arrival > Date() else {
            return .result(dialog: IntentDialog(stringLiteral: "Aucun train n’est prévu pour le moment."))
        }
        if t.cancelled { return .result(dialog: IntentDialog(stringLiteral: "\(t.trainLabel) est supprimé.")) }
        let delay = max(t.delayMinutes, t.arrivalDelay ?? 0)
        return .result(dialog: IntentDialog(stringLiteral: delay > 0 ? "\(t.trainLabel) a \(delay) minutes de retard." : "\(t.trainLabel) est à l’heure."))
    }
}


// MARK: - Apple Watch

/// Sends the next train (and its ticket code) to the NextStop watch app.
@MainActor final class WatchSync: NSObject, WCSessionDelegate {
    static let shared = WatchSync()
    private var activated = false
    private var pending: [String: Any]?

    static func send(_ snapshot: NextTrainSnapshot?, ticket: Ticket?, wake: Date? = nil) {
        guard WCSession.isSupported() else { return }
        var context: [String: Any] = ["sentAt": Date().timeIntervalSince1970]
        // « Je dors » : arrival time for the watch's silent haptic alarm (0 = none).
        context["wake"] = wake?.timeIntervalSinceReferenceDate ?? 0
        if let ticket, wake != nil { context["wakeStop"] = ticket.destination }
        if let s = snapshot {
            let trip: [String: Any?] = ["label": s.trainLabel, "origin": s.origin, "destination": s.destination,
                                        "departure": s.departure.timeIntervalSinceReferenceDate, "arrival": s.arrival.timeIntervalSinceReferenceDate,
                                        "platform": s.platform, "coach": s.coach, "seat": s.seat, "delay": s.delayMinutes,
                                        "arrivalDelay": s.arrivalDelay, "cancelled": s.cancelled, "nextStop": s.nextStop,
                                        "nextStopTime": s.nextStopTime?.timeIntervalSinceReferenceDate, "nextStopPlatform": s.nextStopPlatform,
                                        "updatedAt": s.updatedAt.timeIntervalSinceReferenceDate]
            if let data = try? JSONSerialization.data(withJSONObject: trip.compactMapValues { $0 }) { context["trip"] = data }
        } else {
            context["empty"] = true
        }
        if let ticket, ticket.hasBarcode {
            let payload = ticket.barcodePNG.contains(",") ? String(ticket.barcodePNG.split(separator: ",", maxSplits: 1)[1]) : ticket.barcodePNG
            if let code = Data(base64Encoded: payload), code.count < 60_000 { context["code"] = code }
        } else {
            context["code"] = false
        }
        shared.deliver(context)
    }

    private func deliver(_ context: [String: Any]) {
        let session = WCSession.default
        if !activated {
            pending = context
            session.delegate = self
            session.activate()
            return
        }
        guard session.isPaired, session.isWatchAppInstalled else { return }
        do { try session.updateApplicationContext(context) }
        catch {
            var light = context; light.removeValue(forKey: "code")
            try? session.updateApplicationContext(light)
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            self.activated = state == .activated
            if let p = self.pending { self.pending = nil; self.deliver(p) }
        }
    }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    /// The watch confirms its haptic alarm is armed for this arrival (0 = none).
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        guard let armed = userInfo["wakeArmed"] as? Double else { return }
        UserDefaults.standard.set(armed, forKey: WatchSync.armedKey)
    }
    nonisolated static let armedKey = "nextstop.watchWakeArmed"
    /// True when the watch has armed its alarm for an arrival close to `arrival`.
    static func watchAlarmArmed(for arrival: Date) -> Bool {
        let armed = UserDefaults.standard.double(forKey: armedKey)
        guard armed > 0 else { return false }
        return abs(Date(timeIntervalSinceReferenceDate: armed).timeIntervalSince(arrival)) < 4 * 60
    }
}
