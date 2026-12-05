import SwiftUI
import WatchConnectivity

/// NextStop on Apple Watch: next train (time, platform, delay, coach and seat),
/// on board the next stop and the trip progress, and the ticket's code for the gates.
/// Everything comes from the iPhone through WatchConnectivity.
@main
struct NextStopWatchApp: App {
    @StateObject private var model = WatchModel.shared
    var body: some Scene {
        WindowGroup { WatchHome().environmentObject(model) }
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
