import Foundation

/// Next train shown by the home-screen widget, shared through the App Group.
struct NextTrainSnapshot: Codable, Hashable {
    var ticketID: String
    var trainLabel: String
    var origin: String
    var destination: String
    var departure: Date
    var arrival: Date
    var platform: String?
    var coach: String
    var seat: String
    var delayMinutes: Int
    var cancelled: Bool
    var updatedAt: Date
    /// On board: arrival delay, next stop, its time and platform (widget « Mon trajet »).
    var arrivalDelay: Int? = nil
    var nextStop: String? = nil
    var nextStopTime: Date? = nil
    var nextStopPlatform: String? = nil

    static let appGroup = "group.app.maxrail.reconstruction"
    private static let key = "nextstop.widget.nextTrain"
    static func save(_ snapshot: NextTrainSnapshot?) {
        guard let defaults = UserDefaults(suiteName: appGroup) else { return }
        if let snapshot, let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }
    static func load() -> NextTrainSnapshot? {
        guard let data = UserDefaults(suiteName: appGroup)?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(NextTrainSnapshot.self, from: data)
    }
}
#if canImport(ActivityKit)
import ActivityKit

/// Shared by the app and the Live Activity extension.
struct TrainActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var departure: Date
        var arrival: Date
        var delayMinutes: Int
        var nextStop: String?
        var nextStopTime: Date?
        var status: String?
        var cancelled: Bool
        var platform: String? = nil
        var departureDelayMinutes: Int = 0
        var arrivalPlatform: String? = nil
        /// "en tête", "au milieu" or "en queue", from SNCF's composition.
        var coachPosition: String? = nil
        /// Speed read from the train's Wi-Fi portal (km/h), only on board.
        var speedKmh: Int? = nil
        /// Platform at the next stop (station's live board).
        var nextStopPlatform: String? = nil
        /// Real departure (timetable + delay at the traveller's origin).
        var realDeparture: Date { departure.addingTimeInterval(Double(departureDelayMinutes) * 60) }
    }
    var ticketID: String
    var trainLabel: String
    var trainNumber: String
    var origin: String
    var destination: String
    var coach: String
    var seat: String
    var boardingCloseMinutes: Int
}
#endif


/// Next departures of the favourite routes, for the « Trajets favoris » widget.
struct FavoriteRoutesSnapshot: Codable {
    struct Departure: Codable, Hashable { var departure: Date; var arrival: Date; var train: String; var eligible: Bool }
    struct Route: Codable, Hashable { var from: String; var to: String; var departures: [Departure] }
    var routes: [Route]
    var updatedAt: Date
    private static let key = "nextstop.widget.favorites"
    static func save(_ s: FavoriteRoutesSnapshot) {
        if let data = try? JSONEncoder().encode(s) { UserDefaults(suiteName: NextTrainSnapshot.appGroup)?.set(data, forKey: key) }
    }
    static func load() -> FavoriteRoutesSnapshot? {
        guard let data = UserDefaults(suiteName: NextTrainSnapshot.appGroup)?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(FavoriteRoutesSnapshot.self, from: data)
    }
}
