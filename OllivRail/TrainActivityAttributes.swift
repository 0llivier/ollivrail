import Foundation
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
