import SwiftUI
import WatchConnectivity
import WatchKit

/// NextStop on Apple Watch: next train (time, platform, delay, coach and seat),
/// on board the next stop and the trip progress, and the ticket's code for the gates.
/// Everything comes from the iPhone through WatchConnectivity.
@main
struct NextStopWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var delegate
    @StateObject private var model = WatchModel.shared
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup { WatchHome().environmentObject(model).environmentObject(WakeAlarm.shared) }
            .onChange(of: phase) { _, p in if p == .active { WakeAlarm.shared.rearm() } }
            .backgroundTask(.watchConnectivity) {
                // Context received while the app was not open: apply it (and arm the alarm).
                await WatchModel.shared.drain()
            }
    }
}

/// The scheduled alarm session is handed back here when the system starts it.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func handle(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        MainActor.assumeIsolated { WakeAlarm.shared.adopt(extendedRuntimeSession) }
    }
}

struct WatchTrip: Codable, Equatable {
    var label: String
    var origin: String
    var destination: String
    var departure: Date
    var arrival: Date
    var platform: String?
    var coach: String
    var seat: String
    var delay: Int
    var arrivalDelay: Int?
    var cancelled: Bool
    var nextStop: String?
    var nextStopTime: Date?
    var nextStopPlatform: String?
    var updatedAt: Date
}

@MainActor final class WatchModel: NSObject, ObservableObject, WCSessionDelegate {
    static let shared = WatchModel()
    @Published var trip: WatchTrip?
    @Published var barcode: Data?
    private let tripKey = "nextstop.watch.trip", codeKey = "nextstop.watch.code"

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: tripKey) { trip = try? JSONDecoder().decode(WatchTrip.self, from: data) }
        barcode = UserDefaults.standard.data(forKey: codeKey)
        if WCSession.isSupported() { WCSession.default.delegate = self; WCSession.default.activate() }
    }
    private func apply(_ context: [String: Any]) {
        if let data = context["trip"] as? Data {
            trip = try? JSONDecoder().decode(WatchTrip.self, from: data)
            UserDefaults.standard.set(data, forKey: tripKey)
        } else if context["trip"] is NSNull || context["empty"] != nil {
            trip = nil; UserDefaults.standard.removeObject(forKey: tripKey)
        }
        if let code = context["code"] as? Data { barcode = code; UserDefaults.standard.set(code, forKey: codeKey) }
        else if context["code"] != nil { barcode = nil; UserDefaults.standard.removeObject(forKey: codeKey) }
        if let wake = context["wake"] as? Double {
            WakeAlarm.shared.set(arrival: wake > 0 ? Date(timeIntervalSinceReferenceDate: wake) : nil,
                                 stop: context["wakeStop"] as? String ?? trip?.destination ?? "")
        }
    }
    /// Waits for pending WatchConnectivity content (background refresh task).
    func drain() async {
        let session = WCSession.default
        if session.activationState != .activated { session.delegate = self; session.activate() }
        for _ in 0..<20 where session.activationState != .activated || session.hasContentPending {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        if !session.receivedApplicationContext.isEmpty { apply(session.receivedApplicationContext) }
    }
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let context = session.receivedApplicationContext
        Task { @MainActor in if !context.isEmpty { self.apply(context) } }
    }
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.apply(applicationContext) }
    }
}

private let gold = Color(red: 0.90, green: 0.76, blue: 0.48)

// MARK: - Réveil haptique « Je dors »

/// Silent smart alarm: at −10 min the watch taps, more and more firmly,
/// then at −5 min a strong, fast pattern until dismissed. Haptics only
/// when the watch is in silent mode.
@MainActor final class WakeAlarm: NSObject, ObservableObject, WKExtendedRuntimeSessionDelegate {
    static let shared = WakeAlarm()
    @Published private(set) var arrival: Date?
    @Published private(set) var stop = ""
    @Published private(set) var armed = false
    private var session: WKExtendedRuntimeSession?
    private final class Counter { var n = 0 }
    private var strongTimer: DispatchWorkItem?
    private var endTimer: DispatchWorkItem?
    private let arrivalKey = "nextstop.watch.wake", stopKey = "nextstop.watch.wakeStop", armedKey = "nextstop.watch.armedFor"

    override init() {
        super.init()
        let saved = UserDefaults.standard.double(forKey: arrivalKey)
        if saved > 0 { arrival = Date(timeIntervalSinceReferenceDate: saved) }
        stop = UserDefaults.standard.string(forKey: stopKey) ?? ""
    }

    func set(arrival newArrival: Date?, stop newStop: String) {
        stop = newStop
        UserDefaults.standard.set(newStop, forKey: stopKey)
        let changed = (newArrival.map { a in arrival.map { abs($0.timeIntervalSince(a)) >= 30 } ?? true }) ?? (arrival != nil)
        arrival = newArrival
        UserDefaults.standard.set(newArrival?.timeIntervalSinceReferenceDate ?? 0, forKey: arrivalKey)
        if changed || !armed { rearm() }
    }

    /// (Re)schedules the session for −10 min. A running alarm is kept and only re-timed.
    func rearm() {
        guard let arrival, arrival > Date().addingTimeInterval(60) else {
            if session?.state != .running { session?.invalidate(); session = nil }
            armed = false; report(); return
        }
        if let s = session, s.state == .running { planTimers(); return }
        // After a relaunch, a session scheduled earlier for this same arrival is still valid.
        let armedFor = UserDefaults.standard.double(forKey: armedKey)
        if session == nil, armedFor > 0, abs(Date(timeIntervalSinceReferenceDate: armedFor).timeIntervalSince(arrival)) < 30,
           arrival.addingTimeInterval(-10 * 60) > Date() {
            armed = true; report(); return
        }
        session?.invalidate()
        let start = max(Date().addingTimeInterval(2), arrival.addingTimeInterval(-10 * 60))
        guard start.timeIntervalSinceNow < 36 * 3600 else { armed = false; report(); return }
        let s = WKExtendedRuntimeSession()
        s.delegate = self
        session = s
        s.start(at: start)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.session === s else { return }
            self.armed = s.state == .scheduled || s.state == .running
            if self.armed { UserDefaults.standard.set(arrival.timeIntervalSinceReferenceDate, forKey: self.armedKey) }
            self.report()
        }
    }

    func adopt(_ s: WKExtendedRuntimeSession) {
        session = s
        s.delegate = self
    }

    func cancel() { session?.invalidate(); session = nil; arrival = nil; armed = false
        UserDefaults.standard.set(0.0, forKey: arrivalKey); report() }

    /// Tells the iPhone, so its own notifications stay silent only when the watch will wake you.
    private func report() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo(["wakeArmed": armed ? (arrival?.timeIntervalSinceReferenceDate ?? 0) : 0])
    }

    private func planTimers() {
        strongTimer?.cancel(); endTimer?.cancel()
        guard let arrival else { return }
        let strong = DispatchWorkItem { [weak self] in self?.ring(strong: true) }
        let end = DispatchWorkItem { [weak self] in self?.session?.invalidate() }
        strongTimer = strong; endTimer = end
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, arrival.addingTimeInterval(-5 * 60).timeIntervalSinceNow), execute: strong)
        DispatchQueue.main.asyncAfter(deadline: .now() + max(60, arrival.addingTimeInterval(3 * 60).timeIntervalSinceNow), execute: end)
    }

    private func ring(strong: Bool) {
        guard let session, session.state == .running else { return }
        let counter = Counter()
        if strong {
            session.notifyUser(hapticType: .notification) { type in
                counter.n += 1; let n = counter.n
                type.pointee = n % 2 == 0 ? .failure : .notification
                return 1.2
            }
        } else {
            // Gentle at first, then firmer and closer together.
            session.notifyUser(hapticType: .click) { type in
                counter.n += 1; let n = counter.n
                type.pointee = n < 4 ? .click : (n < 8 ? .directionUp : (n < 14 ? .retry : .notification))
                return n < 4 ? 5 : (n < 8 ? 3.5 : 2)
            }
        }
    }

    nonisolated func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        Task { @MainActor in
            self.planTimers()
            // Started late (less than 5 min left): go straight to the strong pattern.
            if let a = self.arrival, a.timeIntervalSinceNow <= 5 * 60 { self.ring(strong: true) } else { self.ring(strong: false) }
        }
    }
    nonisolated func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {}
    nonisolated func extendedRuntimeSession(_ extendedRuntimeSession: WKExtendedRuntimeSession,
                                            didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason, error: Error?) {
        Task { @MainActor in
            guard self.session === extendedRuntimeSession else { return }
            self.strongTimer?.cancel(); self.endTimer?.cancel()
            self.session = nil
            // .sessionInProgress: an earlier scheduled session will still ring.
            if reason == .error { self.armed = false; self.report() }
            if let a = self.arrival, a < Date() { self.armed = false; self.report() }
        }
    }
}

/// Status row on the watch: armed or not, with a manual arm button.
struct WakeRow: View {
    @EnvironmentObject var alarm: WakeAlarm
    var body: some View {
        if let a = alarm.arrival, a > Date() {
            VStack(alignment: .leading, spacing: 4) {
                Label(alarm.armed ? "Réveil armé" : "Réveil non armé", systemImage: alarm.armed ? "bed.double.fill" : "exclamationmark.triangle")
                    .font(.caption.bold()).foregroundStyle(alarm.armed ? gold : .orange)
                Text("Vibrations à \(hhmm(a.addingTimeInterval(-600))) puis \(hhmm(a.addingTimeInterval(-300))), plus fortes à −5 min.")
                    .font(.caption2).foregroundStyle(.secondary)
                if !alarm.armed { Button("Armer le réveil") { alarm.rearm() }.tint(gold) }
                Text("Active le mode silencieux pour ne rien entendre.").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.top, 6)
        }
    }
}

private func hhmm(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
    f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
    return f.string(from: date)
}

struct WatchHome: View {
    @EnvironmentObject var model: WatchModel
    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                ScrollView {
                    if let t = model.trip, t.arrival.addingTimeInterval(Double(t.arrivalDelay ?? t.delay) * 60) > context.date.addingTimeInterval(-600) {
                        TripView(trip: t, now: context.date)
                        WakeRow()
                        if model.barcode != nil {
                            NavigationLink { CodeView() } label: { Label("Mon billet", systemImage: "qrcode") }
                                .tint(gold).padding(.top, 6)
                        }
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "tram").font(.title2).foregroundStyle(gold)
                            Text("Aucun train prévu").font(.headline)
                            Text("Ouvre NextStop sur l’iPhone pour actualiser.").font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }.padding(.top, 20)
                    }
                }
            }
            .navigationTitle("NextStop")
        }
    }
}

struct TripView: View {
    let trip: WatchTrip
    let now: Date
    var body: some View {
        let dep = trip.departure.addingTimeInterval(Double(trip.delay) * 60)
        let arr = trip.arrival.addingTimeInterval(Double(trip.arrivalDelay ?? trip.delay) * 60)
        let onBoard = now >= dep
        VStack(alignment: .leading, spacing: 6) {
            Text(trip.label).font(.caption2).foregroundStyle(gold)
            if trip.cancelled {
                Text("Train supprimé").font(.headline).foregroundStyle(.red)
            } else if onBoard {
                Text("Prochain arrêt").font(.caption2).foregroundStyle(.secondary)
                Text(trip.nextStop ?? trip.destination).font(.headline).lineLimit(2)
                HStack {
                    Text(hhmm(trip.nextStopTime ?? arr)).font(.title3.bold()).monospacedDigit()
                    if let voie = trip.nextStopPlatform {
                        Text("Voie \(voie)").font(.caption.bold()).foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1).background(gold, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                let ratio = min(1, max(0, now.timeIntervalSince(dep) / max(60, arr.timeIntervalSince(dep))))
                ProgressView(value: ratio).tint(gold)
                HStack {
                    Text("\(Int((ratio * 100).rounded())) %").monospacedDigit()
                    Spacer()
                    Text("Arrivée \(hhmm(arr))").monospacedDigit()
                }.font(.caption2)
            } else {
                Text("\(trip.origin) → \(trip.destination)").font(.caption).lineLimit(2)
                HStack(alignment: .firstTextBaseline) {
                    Text(hhmm(dep)).font(.title2.bold()).monospacedDigit()
                    if let voie = trip.platform {
                        Text("Voie \(voie)").font(.caption.bold()).foregroundStyle(.black)
                            .padding(.horizontal, 5).padding(.vertical, 1).background(gold, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                Text(dep, style: .relative).font(.caption2).foregroundStyle(.secondary)
            }
            if !trip.cancelled {
                Text(max(trip.delay, trip.arrivalDelay ?? 0) > 0 ? "+\(max(trip.delay, trip.arrivalDelay ?? 0)) min" : "À l’heure")
                    .font(.caption.bold()).foregroundStyle(max(trip.delay, trip.arrivalDelay ?? 0) > 0 ? .orange : .green)
            }
            if !trip.coach.isEmpty || !trip.seat.isEmpty {
                Text([trip.coach.isEmpty ? nil : "Voiture \(trip.coach)", trip.seat.isEmpty ? nil : "place \(trip.seat)"].compactMap { $0 }.joined(separator: ", "))
                    .font(.caption2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The ticket's own code, white background, as large as the screen allows.
struct CodeView: View {
    @EnvironmentObject var model: WatchModel
    var body: some View {
        if let data = model.barcode, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                .padding(6).background(.white, in: RoundedRectangle(cornerRadius: 8))
                .navigationTitle("Billet")
        } else {
            Text("Code indisponible").font(.caption)
        }
    }
}
