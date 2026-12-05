import Foundation
import CoreFoundation

enum SNCFTicketDecodingError: LocalizedError {
    case unsupportedResponse, malformedTicket, ambiguousIdentity, responseTooLarge
    var errorDescription: String? {
        switch self {
        case .unsupportedResponse:
            return "Cette réponse SNCF Connect ne contient pas une liste de billets reconnue. Les billets précédents sont conservés."
        case .malformedTicket:
            return "Un billet SNCF Connect contient des données illisibles. Les billets précédents sont conservés."
        case .ambiguousIdentity:
            return "Plusieurs billets SNCF Connect portent la même référence de voyageur. Ils n’ont pas été fusionnés."
        case .responseTooLarge:
            return "La réponse SNCF Connect est trop volumineuse pour être importée."
        }
    }
}

/// Reads the documented-by-frontend v3 trip envelopes only. It never requests
/// credentials, invokes an endpoint, retains raw responses, or infers cancellation
/// from the ambiguous SNCF `isPassedOrCanceled` flag. Every result is a partial
/// upsert: neither a tab response nor an empty list proves account completeness.
final class SNCFTicketDecoder {
    private(set) var lastWarning: String?
    private(set) var skippedJourneyCount = 0
    /// Trips with at least one journey or segment that could not be decoded.
    private(set) var incompleteTripIDs = Set<String>()
    private var skipEvents = 0
    private(set) var lastSkipReasons: [String] = []

    func ingest(path: String, requestFields: [String: String], data: Data) throws -> [SyncedTicket] {
        lastWarning = nil; skippedJourneyCount = 0; lastSkipReasons = []; incompleteTripIDs = []
        let expectedTripID = try allowedPath(path)
        if expectedTripID == nil, let filter = requestFields["statusFilter"],
           !["ALL", "UPCOMING", "PASSED"].contains(filter) {
            throw SNCFTicketDecodingError.unsupportedResponse
        }
        guard data.count <= 32 * 1024 * 1024 else { throw SNCFTicketDecodingError.responseTooLarge }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["trips"] != nil || root["passedTrips"] != nil else {
            throw SNCFTicketDecodingError.unsupportedResponse
        }
        var entries: [[String: Any]] = []
        for key in ["trips", "passedTrips"] {
            guard let value = root[key] else { continue }
            guard let array = value as? [[String: Any]] else { throw SNCFTicketDecodingError.unsupportedResponse }
            entries += array
        }
        guard entries.count <= 10_000 else { throw SNCFTicketDecodingError.responseTooLarge }
        var output: [SyncedTicket] = []
        var identities: [String: Data] = [:]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        for entry in entries {
            // Passes/subscriptions and unpurchased options use other schemas.
            guard let trip = entry["trip"] as? [String: Any] else {
                skippedJourneyCount += 1
                continue
            }
            guard let tripID = text(trip["id"], maximum: 500),
                  let content = trip["tripContent"] as? [String: Any],
                  content["outwardJourneys"] != nil || content["inwardJourneys"] != nil else {
                throw SNCFTicketDecodingError.malformedTicket
            }
            if let expectedTripID, expectedTripID != tripID { throw SNCFTicketDecodingError.unsupportedResponse }
            for direction in ["outwardJourneys", "inwardJourneys"] {
                guard let value = content[direction] else { continue }
                guard let journeys = value as? [[String: Any]], journeys.count <= 10_000 else {
                    throw SNCFTicketDecodingError.malformedTicket
                }
                for journey in journeys {
                    let skipsBefore = skipEvents
                    let decoded = try decode(journey: journey, tripID: tripID)
                    if decoded.isEmpty { skippedJourneyCount += 1 }
                    if decoded.isEmpty || skipEvents != skipsBefore { incompleteTripIDs.insert(tripID) }
                    for ticket in decoded {
                        let encoded = try encoder.encode(ticket)
                        if let previous = identities[ticket.id] {
                            guard previous == encoded else { throw SNCFTicketDecodingError.ambiguousIdentity }
                            continue
                        }
                        identities[ticket.id] = encoded
                        output.append(ticket)
                        guard output.count <= 10_000 else { throw SNCFTicketDecodingError.responseTooLarge }
                    }
                }
            }
        }
        if skippedJourneyCount > 0 || !lastSkipReasons.isEmpty {
            lastWarning = "Certains trajets ou titres ne peuvent pas encore être importés fidèlement. Consultez-les dans SNCF Connect ; vos billets précédents sont conservés."
        }
        return output.sorted { $0.ticket.departure < $1.ticket.departure }
    }

    private func decode(journey: [String: Any], tripID: String) throws -> [SyncedTicket] {
        guard let journeyID = text(journey["id"], maximum: 500),
              let detail = journey["detail"] as? [String: Any],
              let summary = detail["journeySummary"] as? [String: Any],
              let tickets = detail["ticketing"] as? [[String: Any]] else {
            throw SNCFTicketDecodingError.malformedTicket
        }
        guard !tickets.isEmpty else { return skipped("ticketing_empty") }
        guard tickets.count <= 1000 else { throw SNCFTicketDecodingError.responseTooLarge }
        let timeline = detail["timeline"] as? [String: Any]
        let trains = (timeline?["steps"] as? [[String: Any]] ?? []).compactMap { $0["train"] as? [String: Any] }
        let firstDeparture = trains.first?["departure"] as? [String: Any]
        let lastArrival = trains.last?["arrival"] as? [String: Any]
        guard let departure = date(summary["departureDate"], zone: stationZone(firstDeparture?["stationCode"])),
              let arrival = date(summary["arrivalDate"], zone: stationZone(lastArrival?["stationCode"])),
              arrival >= departure, arrival.timeIntervalSince(departure) <= 14 * 86_400 else {
            return skipped("journey_date_or_station_zone_unverified")
        }
        guard let journeyOrigin = label(summary["originLabel"]),
              let journeyDestination = label(summary["destinationLabel"]) else { return skipped("journey_stations_missing") }
        let numbers = Set(tickets.compactMap { transporter($0).number })
        var output: [SyncedTicket] = []
        for raw in tickets {
            guard let reference = text(raw["reference"], maximum: 500),
                  let traveler = raw["travelerIdentity"] as? [String: Any],
                  let passenger = text(traveler["fullName"], maximum: 500),
                  let origin = text(raw["origin"]), let destination = text(raw["destination"]),
                  let number = transporter(raw).number else { throw SNCFTicketDecodingError.malformedTicket }
            let matches = trains.filter { train in
                guard transporter(train).number == number,
                      let from = train["departure"] as? [String: Any], let to = train["arrival"] as? [String: Any],
                      let fromLabel = text(from["stationLabel"]), let toLabel = text(to["stationLabel"]) else { return false }
                return stationKey(fromLabel) == stationKey(origin) && stationKey(toLabel) == stationKey(destination)
            }
            let direct = numbers.count == 1 && stationKey(origin) == stationKey(journeyOrigin)
                && stationKey(destination) == stationKey(journeyDestination) && trains.count <= 1
            let timing: (departure: Date, arrival: Date)
            if matches.count == 1,
               let segmentTiming = segmentDates(ticket: raw, train: matches[0], lowerBound: departure, upperBound: arrival) {
                timing = segmentTiming
            } else if direct && raw["departureDate"] == nil && (trains.isEmpty || matches.count == 1) {
                // Absolute direct-journey times remain useful for older payloads
                // without the per-ticket departureDate field.
                timing = (departure, arrival)
            } else {
                _ = skipped(matches.count > 1 ? "segment_match_ambiguous" : "segment_times_or_match_unverified")
                continue
            }
            let fare = segmentFare(detail: detail, traveler: traveler, number: number)
            let identity: [String]
            if let providerID = text(raw["providerTicketId"], maximum: 500) {
                // Actual provider-issued ticket ID observed in the account schema.
                identity = [journeyID, "provider", reference, providerID, text(traveler["travelerId"]) ?? passenger]
            } else if let segmentID = text(fare?["segmentId"], maximum: 500),
                      let travelerID = text(traveler["travelerId"], maximum: 500) {
                identity = [journeyID, "segment", segmentID, travelerID]
            } else if direct {
                identity = [journeyID, reference, passenger]
            } else {
                _ = skipped("segment_identity_missing")
                continue
            }
            let identityData = try JSONSerialization.data(withJSONObject: identity)
            let itemID = TicketImportCodec.digest(identityData)
            let info = raw["information"] as? [String: Any]
            let unavailable = (info?["unavailableTicket"] as? Bool) == true
            let barcode = try png(raw["barcode"])
            let ter = raw["terDetails"] as? [String: Any]
            let placementLabel = text(raw["placementLabel"]) ?? text(ter?["placementLabel"]) ?? ""
            let placement = assignedSeat(placementLabel)
            let ticket = Ticket(id: "pending", barcodePNG: unavailable ? "" : barcode,
                                source: "SNCF Connect", trainLabel: transporter(raw).description ?? "",
                                fareName: text(fare?["fareName"]) ?? "", trainNumber: number, destination: destination, origin: origin,
                                comfortClass: text(raw["spaceComfort"]) ?? text(fare?["comfort"]) ?? text(ter?["classLabel"]) ?? "",
                                fareConditions: text(fare?["fareConditions"], maximum: 20_000) ?? "",
                                // The journey's total price is not a per-person fare.
                                priceLabel: text(fare?["price"]) ?? text(ter?["priceLabel"])
                                    ?? (tickets.count == 1 ? label(detail["priceLabel"]) ?? "" : ""),
                                passenger: passenger, seat: placement.seat, coach: placement.coach,
                                seatDescription: placementLabel,
                                departure: timing.departure.timeIntervalSince1970, arrival: timing.arrival.timeIntervalSince1970)
            let leg = matches.first
            TrainCompositionStore.saveKeys(train: number, departure: timing.departure,
                                           origin: TrainCompositionStore.uic(in: leg?["departure"]) ?? TrainCompositionStore.uic(in: raw["originStation"]),
                                           destination: TrainCompositionStore.uic(in: leg?["arrival"]) ?? TrainCompositionStore.uic(in: raw["destinationStation"]))
            if let stock = RollingStockStore.extract(from: [matches.first ?? [:], raw]) {
                RollingStockStore.save(stock, train: number, departure: timing.departure)
            }
            output.append(SyncedTicket(providerID: "sncfConnect", reservationID: tripID, itemID: itemID,
                                       travelDate: parisDay(timing.departure), status: .unknown, ticket: ticket))
        }
        return output
    }

    private func skipped(_ reason: String) -> [SyncedTicket] {
        skipEvents += 1
        if !lastSkipReasons.contains(reason) { lastSkipReasons.append(reason) }
        return []
    }

    /// The real account response carries local ticket departure dates and only
    /// clock labels for timeline arrivals. Match train + both stations first,
    /// then accept an arrival only when exactly one date fits the journey bounds.
    private func segmentDates(ticket: [String: Any], train: [String: Any], lowerBound: Date,
                              upperBound: Date) -> (departure: Date, arrival: Date)? {
        guard let from = train["departure"] as? [String: Any], let to = train["arrival"] as? [String: Any],
              let fromZone = stationZone(from["stationCode"]), let toZone = stationZone(to["stationCode"]),
              let departure = date(ticket["departureDate"], zone: fromZone),
              departure >= lowerBound, departure <= upperBound,
              clock(departure, zone: fromZone) == text(from["timeLabel"]),
              let arrivalClock = text(to["timeLabel"]),
              arrivalClock.range(of: #"^\d{2}:\d{2}$"#, options: .regularExpression) != nil else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = toZone
        let firstDay = calendar.startOfDay(for: departure)
        var possible: [Date] = []
        for offset in 0...14 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: firstDay), day <= upperBound else { break }
            let components = calendar.dateComponents([.year, .month, .day], from: day)
            let local = String(format: "%04d-%02d-%02dT%@:%@", components.year!, components.month!, components.day!, arrivalClock, "00")
            if let candidate = date(local, zone: toZone), candidate >= departure, candidate <= upperBound {
                possible.append(candidate)
            }
        }
        guard possible.count == 1 else { return nil }
        return (departure, possible[0])
    }

    private func segmentFare(detail: [String: Any], traveler: [String: Any], number: String) -> [String: Any]? {
        guard let travelerID = text(traveler["travelerId"]),
              let fares = detail["travelersFares"] as? [[String: Any]] else { return nil }
        let candidates = fares.filter { text($0["id"]) == travelerID }
            .flatMap { $0["segmentFares"] as? [[String: Any]] ?? [] }
            .filter { trainNumber($0["transporterDescription"]) == number }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// The observed individual ticket label has the form "Voiture 12, salle haute, place 123"
    /// (with nonbreaking spaces). Only explicit, unique numeric components are
    /// extracted. Train-wide seatAssignments have no passenger link and are not used.
    private func assignedSeat(_ label: String) -> (coach: String, seat: String) {
        let parts = label.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let coaches = parts.filter { $0.lowercased().hasPrefix("voiture") }
        let seats = parts.filter { $0.lowercased().hasPrefix("place") }
        guard coaches.count == 1, seats.count == 1 else { return ("", "") }
        func number(_ component: String, prefix: String, maximumDigits: Int) -> String? {
            guard let expression = try? NSRegularExpression(pattern: "^" + prefix + "\\s+([0-9]{1," + String(maximumDigits) + "})$", options: .caseInsensitive),
                  let match = expression.firstMatch(in: component, range: NSRange(component.startIndex..., in: component)),
                  let range = Range(match.range(at: 1), in: component) else { return nil }
            return String(component[range])
        }
        guard let coach = number(coaches[0], prefix: "voiture", maximumDigits: 3),
              let seat = number(seats[0], prefix: "place", maximumDigits: 4) else { return ("", "") }
        return (coach, seat)
    }

    private func stationZone(_ value: Any?) -> TimeZone? {
        guard let code = text(value), code.range(of: #"^(FR|CH)[A-Z]{3}$"#, options: .regularExpression) != nil else { return nil }
        return TimeZone(identifier: code.hasPrefix("FR") ? "Europe/Paris" : "Europe/Zurich")
    }

    private func clock(_ date: Date, zone: TimeZone) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone; formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private func allowedPath(_ path: String) throws -> String? {
        let prefix = path.hasPrefix("/bff/") ? "/bff" : ""
        let local = String(path.dropFirst(prefix.count))
        if local == "/api/v3/trips" { return nil }
        let detailPrefix = "/api/v3/trip/"
        guard local.hasPrefix(detailPrefix) else { throw SNCFTicketDecodingError.unsupportedResponse }
        let id = String(local.dropFirst(detailPrefix.count))
        guard !id.isEmpty, !id.contains("/"), !id.contains("?"), !id.contains("#"),
              let decoded = id.removingPercentEncoding, text(decoded, maximum: 500) != nil else {
            throw SNCFTicketDecodingError.unsupportedResponse
        }
        return decoded
    }

    private func transporter(_ ticket: [String: Any]) -> (number: String?, description: String?) {
        let primary = ticket["transporter"] as? [String: Any]
        let information = ticket["ticketTransporterInformation"] as? [String: Any]
        return (trainNumber(primary?["number"]) ?? trainNumber(information?["number"]),
                text(primary?["description"]) ?? text(information?["description"]))
    }

    private func trainNumber(_ value: Any?) -> String? {
        guard let string = text(value, maximum: 80) else { return nil }
        // The verified timeline uses "n° 1234" while ticketing uses "1234".
        let number = string.replacingOccurrences(of: #"(?i)^n[°º]\s*"#, with: "", options: .regularExpression)
        guard !number.isEmpty, number.count <= 12, number.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return number
    }

    private func text(_ value: Any?, maximum: Int = 2000) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maximum else { return nil }
        return trimmed
    }

    private func label(_ value: Any?) -> String? {
        text(value) ?? (value as? [String: Any]).flatMap { text($0["label"]) }
    }

    private func stationKey(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    private func png(_ value: Any?) throws -> String {
        guard let value, !(value is NSNull) else { return "" }
        guard let encoded = value as? String else { throw SNCFTicketDecodingError.malformedTicket }
        if encoded.isEmpty { return "" }
        guard encoded.utf8.count <= 12 * 1024 * 1024,
              let data = Data(base64Encoded: encoded), data.count <= 8 * 1024 * 1024,
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw SNCFTicketDecodingError.malformedTicket
        }
        return encoded
    }

    private func date(_ value: Any?, zone: TimeZone? = nil) -> Date? {
        var result: Date?
        if let string = value as? String,
           string.range(of: #"T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$"#, options: .regularExpression) != nil {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            result = parser.date(from: string)
            if result == nil { parser.formatOptions = [.withInternetDateTime]; result = parser.date(from: string) }
        } else if let string = value as? String, let zone {
            result = unambiguousLocalDate(string, zone: zone)
        } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            // JavaScript new Date(number), as used by SNCF, takes milliseconds.
            result = Date(timeIntervalSince1970: number.doubleValue / 1000)
        }
        guard let result, result.timeIntervalSince1970.isFinite,
              result >= Date(timeIntervalSince1970: 946_684_800),
              result < Date().addingTimeInterval(10 * 365.25 * 86_400) else { return nil }
        return result
    }

    private func unambiguousLocalDate(_ string: String, zone: TimeZone) -> Date? {
        guard string.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?$"#, options: .regularExpression) != nil else { return nil }
        let whole = String(string.prefix(19))
        let numbers = whole.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard numbers.count == 6 else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let components = DateComponents(year: numbers[0], month: numbers[1], day: numbers[2],
                                        hour: numbers[3], minute: numbers[4], second: numbers[5])
        guard let candidate = calendar.date(from: components) else { return nil }
        let units: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        func matches(_ date: Date) -> Bool {
            let actual = calendar.dateComponents(units, from: date)
            return actual.year == components.year && actual.month == components.month && actual.day == components.day
                && actual.hour == components.hour && actual.minute == components.minute && actual.second == components.second
        }
        // FR/CH spring gaps must not normalize forward; repeated autumn clock
        // readings cannot choose one of two instants without a supplied offset.
        guard matches(candidate), !matches(candidate.addingTimeInterval(-3600)),
              !matches(candidate.addingTimeInterval(3600)) else { return nil }
        let fraction = string.dropFirst(19)
        return candidate.addingTimeInterval(fraction.isEmpty ? 0 : Double("0" + fraction) ?? 0)
    }

    private func parisDay(_ date: Date) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Paris"); formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
