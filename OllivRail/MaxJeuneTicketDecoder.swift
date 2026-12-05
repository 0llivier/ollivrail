import Foundation
import CoreFoundation
import ImageIO

/// Decodes only the three reservation query contracts in the official MAX JEUNE
/// frontend. It never initiates requests, reads credentials, or infers a complete account snapshot.
final class MaxJeuneTicketDecoder {
    private struct Record {
        var fields: [String: Any]
        var detail: [String: Any] = [:]
        var barcodePNG = ""
        let reservationID: String
        let itemID: String
        var listObservedAt: Date
        var detailObservedAt: Date?
        var barcodeObservedAt: Date?
        var detailNotBefore: Date
        var barcodeNotBefore: Date
    }
    private var records: [String: Record] = [:]
    private struct SavedCode {
        let png: String
        let context: MaxJeuneBarcodeContext
        let listObservedAt: Date
    }
    private var savedCodes: [String: SavedCode] = [:]
    private let now: () -> Date
    private let diagnosticsDirectory: URL?
    private(set) var lastSkippedCount = 0
    private(set) var lastMessage: String?
    private static let prefix = "/api/public/reservation/"

    init(now: @escaping () -> Date = Date.init, diagnosticsDirectory: URL? = nil) {
        self.now = now; self.diagnosticsDirectory = diagnosticsDirectory
    }

    /// Rehydrate only previously validated, explicitly confirmed MAX codes.
    /// Old snapshots without source provenance deliberately cannot supply a code.
    func hydrateCodes(from tickets: [SyncedTicket]) {
        savedCodes.removeAll()
        for ticket in tickets where ticket.providerID == "maxJeune" && ticket.status == .confirmed {
            guard let context = ticket.maxJeuneBarcodeContext, context.confirmation == "CONFIRMED",
                  let captured = context.capturedAt, captured <= now(),
                  let observed = ticket.observedAt, observed <= now(),
                  let png = Self.validPNG(ticket.ticket.barcodePNG) else { continue }
            savedCodes[Self.key(ticket.reservationID, ticket.itemID)] = SavedCode(png: png, context: context, listObservedAt: observed)
        }
    }

    enum DecodeError: LocalizedError {
        case unsupportedEndpoint, invalidResponse, tooLarge
        var errorDescription: String? {
            switch self {
            case .unsupportedEndpoint: return "Cette réponse ne correspond pas à une consultation de billets MAX JEUNE."
            case .invalidResponse: return "La réponse MAX JEUNE n’a pas le format attendu. Les billets précédents sont conservés."
            case .tooLarge: return "La réponse MAX JEUNE est trop volumineuse pour être importée."
            }
        }
    }

    func ingest(path: String, requestFields: [String: String], data: Data) throws -> [SyncedTicket] {
        lastSkippedCount = 0; lastMessage = nil
        let receivedAt = now()
        guard data.count <= 16 * 1024 * 1024 else { throw DecodeError.tooLarge }
        guard ["travel-consultation", "get-travel", "print-travel"].contains(where: { path == Self.prefix + $0 }) else {
            throw DecodeError.unsupportedEndpoint
        }
        let observedAt: Date
        if let rawTimestamp = requestFields["_requestStartedAt"] {
            guard let timestamp = Double(rawTimestamp), timestamp.isFinite,
                  timestamp >= 946_684_800,
                  timestamp <= receivedAt.addingTimeInterval(300).timeIntervalSince1970 else { throw DecodeError.invalidResponse }
            observedAt = Date(timeIntervalSince1970: timestamp)
        } else { observedAt = receivedAt }
        let object = try JSONSerialization.jsonObject(with: data)
        // Temporary, value-free contract diagnostics for the first real MAX
        // connection. No request body, header, credential, ticket value or image
        // is written. Each of the three allowed endpoints replaces its own file.
        defer {
            Self.writeStructureDiagnostic(path: path, object: object,
                                          requestFields: requestFields,
                                          records: records, skipped: lastSkippedCount,
                                          directoryOverride: diagnosticsDirectory)
        }
        switch path {
        case Self.prefix + "travel-consultation":
            guard let list = object as? [Any], list.count <= 10_000 else { throw DecodeError.invalidResponse }
            var changed: [String: SyncedTicket] = [:]
            var staleCount = 0
            for element in list {
                guard let fields = element as? [String: Any],
                      let reservation = Self.text(fields["dvNumber"]) ?? Self.text(fields["orderId"]),
                      let item = Self.text(fields["serviceItemId"]) else { lastSkippedCount += 1; continue }
                let key = Self.key(reservation, item)
                var record = Record(fields: Self.filteredTravel(fields), reservationID: reservation, itemID: item,
                                    listObservedAt: observedAt, detailNotBefore: observedAt, barcodeNotBefore: observedAt)
                if let previous = records[key] {
                    // Compare request start times per booking, never response arrival
                    // order: a slow older refresh must not revive an obsolete seat/code.
                    guard observedAt >= previous.listObservedAt else {
                        lastSkippedCount += 1; staleCount += 1; continue
                    }
                    // A newer list wins for travel/seat/status. Details and the barcode
                    // belong to the exact same order item and may be retained locally.
                    let oldFingerprint = Self.codeFingerprint(previous)
                    let newFingerprint = Self.codeFingerprint(record)
                    let sameTravel = oldFingerprint != nil && oldFingerprint == newFingerprint
                    if sameTravel {
                        record.detail = previous.detail; record.detailObservedAt = previous.detailObservedAt
                        record.detailNotBefore = previous.detailNotBefore
                        record.barcodePNG = previous.barcodePNG; record.barcodeObservedAt = previous.barcodeObservedAt
                        record.barcodeNotBefore = previous.barcodeNotBefore
                    } else {
                        // An in-flight detail/code request may have started after this
                        // list request but still refer to the prior seat or itinerary.
                        record.detailNotBefore = receivedAt; record.barcodeNotBefore = receivedAt
                    }
                    if Self.text(previous.fields["travelConfirmed"]) != Self.text(fields["travelConfirmed"]) {
                        record.barcodePNG = ""; record.barcodeObservedAt = nil; record.barcodeNotBefore = receivedAt
                    }
                }
                // Only a newly encountered record can use disk hydration. Once
                // this session has observed an invalidation, an older disk state
                // cannot restore its code even if a later response reverts fields.
                if records[key] == nil, let saved = savedCodes[key],
                   Self.text(fields["travelConfirmed"])?.uppercased() == "CONFIRMED",
                   Self.codeFingerprint(record) == saved.context.fingerprint,
                   observedAt >= saved.listObservedAt {
                    record.barcodePNG = saved.png
                    record.barcodeObservedAt = saved.context.capturedAt
                }
                if Self.hidesBarcode(record.fields) { record.barcodePNG = ""; record.barcodeObservedAt = nil }
                guard let ticket = Self.ticket(record) else { lastSkippedCount += 1; continue }
                records[key] = record; changed[key] = ticket
            }
            if list.isEmpty { lastMessage = "Le site a renvoyé une liste vide. Les billets déjà enregistrés sont conservés." }
            else if staleCount == lastSkippedCount, staleCount > 0 { lastMessage = "\(staleCount) réponse(s) plus ancienne(s) ignorée(s). Les billets plus récents sont conservés." }
            else if lastSkippedCount > 0 { lastMessage = "\(lastSkippedCount) billet(s) incomplet(s) ou plus ancien(s) ignoré(s). Les données précédentes sont conservées." }
            return changed.values.sorted { $0.id < $1.id }

        case Self.prefix + "get-travel":
            guard let detail = object as? [String: Any] else { throw DecodeError.invalidResponse }
            guard let reference = Self.clean(requestFields["marketingCarrierRef"]),
                  let train = Self.clean(requestFields["trainNumber"]),
                  let departure = Self.date(requestFields["departureDateTime"]) else { return skipped("Détail reçu sans référence de rapprochement fiable.") }
            let matches = records.filter { _, record in
                Self.text(record.fields["dvNumber"]) == reference &&
                Self.text(record.fields["trainNumber"]) == train &&
                Self.date(Self.text(record.fields["departureDateTime"])) == departure
            }
            guard matches.count == 1, let match = matches.first else { return skipped("Détail reçu sans billet correspondant unique.") }
            guard observedAt >= match.value.listObservedAt,
                  observedAt >= match.value.detailNotBefore,
                  observedAt >= (match.value.detailObservedAt ?? .distantPast) else { return skipped("Détail plus ancien ignoré. Le billet plus récent est conservé.") }
            if let responseReference = Self.text(detail["dvNumber"]), responseReference != reference {
                return skipped("La référence du détail ne correspond pas au billet.")
            }
            var record = match.value
            record.detail = Self.filteredDetail(detail)
            record.detailObservedAt = observedAt
            records[match.key] = record
            return Self.ticket(record).map { [$0] } ?? []

        case Self.prefix + "print-travel":
            guard let response = object as? [String: Any] else { throw DecodeError.invalidResponse }
            guard let order = Self.clean(requestFields["orderId"]),
                  let item = Self.clean(requestFields["serviceItemId"]) else { return skipped("Code reçu sans référence de billet fiable.") }
            let matches = records.filter { _, record in
                Self.text(record.fields["orderId"]) == order && record.itemID == item
            }
            guard matches.count == 1, let match = matches.first else { return skipped("Code reçu sans billet correspondant unique.") }
            guard observedAt >= match.value.listObservedAt,
                  observedAt >= match.value.barcodeNotBefore,
                  observedAt >= (match.value.barcodeObservedAt ?? .distantPast) else { return skipped("Code plus ancien ignoré. Le billet plus récent est conservé.") }
            guard let image = response["barcodeImageData"] as? String, let png = Self.validPNG(image) else {
                return skipped("Le code du billet n’est pas une image PNG exploitable.")
            }
            var record = match.value
            record.barcodePNG = Self.hidesBarcode(record.fields) ? "" : png
            record.barcodeObservedAt = observedAt
            records[match.key] = record
            return Self.ticket(record).map { [$0] } ?? []
        default: throw DecodeError.unsupportedEndpoint
        }
    }

    private func skipped(_ message: String) -> [SyncedTicket] {
        lastSkippedCount += 1; lastMessage = message; return []
    }

    private static func writeStructureDiagnostic(path: String, object: Any,
                                                requestFields: [String: String],
                                                records: [String: Record], skipped: Int,
                                                directoryOverride: URL?) {
        func type(_ value: Any?) -> String {
            guard let value else { return "absent" }
            if value is NSNull { return "null" }
            if value is String { return "string" }
            if let number = value as? NSNumber {
                return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number"
            }
            if value is [Any] { return "array" }
            if value is [String: Any] { return "object" }
            return "other"
        }
        func dateShape(_ raw: Any?) -> [String: Any] {
            let value = raw as? String
            return ["type": type(raw),
                    "acceptedByCurrentDecoder": date(value) != nil,
                    "hasExplicitOffset": value?.range(of: #"(?:Z|[+-]\d{2}:?\d{2})$"#, options: .regularExpression) != nil,
                    "localDateTimeShape": value?.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?$"#, options: .regularExpression) != nil]
        }
        let allowed = ["dvNumber", "orderId", "serviceItemId", "departureDateTime", "arrivalDateTime",
                       "origin", "destination", "trainNumber", "travelClass", "coachNumber", "seatNumber",
                       "avantage", "travelStatus", "travelConfirmed", "amount", "transportationServiceOffer",
                       "seat", "bikeRackNumber", "bikeCoachNumber", "barcodeImageData"]
        func rowShape(_ row: [String: Any]) -> [String: Any] {
            var shape: [String: Any] = ["types": Dictionary(uniqueKeysWithValues: allowed.map { ($0, type(row[$0])) })]
            shape["departureDateTime"] = dateShape(row["departureDateTime"])
            shape["arrivalDateTime"] = dateShape(row["arrivalDateTime"])
            for key in ["origin", "destination"] {
                let station = row[key] as? [String: Any] ?? [:]
                // Only established station field names, never station values.
                let stationFields = ["label", "code", "stationCode", "uic", "uicCode", "countryCode", "country", "id"]
                shape[key] = Dictionary(uniqueKeysWithValues: stationFields.map { ($0, type(station[$0])) })
            }
            shape["hasUsableReservationIdentity"] = text(row["dvNumber"]) != nil || text(row["orderId"]) != nil
            shape["hasUsableItemIdentity"] = text(row["serviceItemId"]) != nil
            shape["hasUsableStationLabels"] = text((row["origin"] as? [String: Any])?["label"]) != nil
                && text((row["destination"] as? [String: Any])?["label"]) != nil
            return shape
        }
        var diagnostic: [String: Any] = ["format": "ollivrail-max-jeune-structure", "version": 1,
                                        "endpoint": String(path.dropFirst(prefix.count)), "rootType": type(object),
                                        "cachedRecordCount": records.count, "skippedCount": skipped]
        if let rows = object as? [Any] {
            diagnostic["rowCount"] = rows.count
            diagnostic["sampleShapes"] = rows.prefix(3).map { item -> [String: Any] in
                if let row = item as? [String: Any] { return rowShape(row) }
                return ["type": type(item)]
            }
        } else if let row = object as? [String: Any] { diagnostic["responseShape"] = rowShape(row) }
        let requestKeys = ["marketingCarrierRef", "trainNumber", "departureDateTime", "orderId", "serviceItemId"]
        diagnostic["requestTypes"] = Dictionary(uniqueKeysWithValues: requestKeys.map { ($0, type(requestFields[$0])) })
        diagnostic["requestDepartureDateTime"] = dateShape(requestFields["departureDateTime"])
        if let order = clean(requestFields["orderId"]), let item = clean(requestFields["serviceItemId"]) {
            diagnostic["printJoinMatchCount"] = records.values.filter { text($0.fields["orderId"]) == order && $0.itemID == item }.count
        }
        do {
            guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
            let directory = directoryOverride ?? base.appendingPathComponent("OllivRailDiagnostics", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let filename = "max-jeune-" + String(path.dropFirst(prefix.count)) + ".json"
            let data = try JSONSerialization.data(withJSONObject: diagnostic, options: [.sortedKeys, .prettyPrinted])
            try data.write(to: directory.appendingPathComponent(filename), options: .atomic)
        } catch {
            // Diagnostics must never interrupt ticket ingestion or account login.
        }
    }
    private static func hidesBarcode(_ fields: [String: Any]) -> Bool {
        let confirmation = text(fields["travelConfirmed"])?.uppercased()
        return ["CANCELED", "WILL_BE_CANCELED", "TO_BE_CONFIRMED", "TOO_EARLY_TO_CONFIRM", "UNKNOWN_DURING_CONFIRMATION"].contains(confirmation ?? "")
    }

    private static func codeFingerprint(_ record: Record) -> String? {
        let fields = record.fields
        let required = ["orderId", "serviceItemId", "departureDateTime", "arrivalDateTime", "trainNumber",
                        "travelClass", "coachNumber", "seatNumber", "travelStatus", "travelConfirmed"]
        guard required.allSatisfy({ text(fields[$0]) != nil }),
              let origin = fields["origin"] as? [String: Any], let destination = fields["destination"] as? [String: Any],
              text(origin["label"]) != nil, text(destination["label"]) != nil,
              let avantage = fields["avantage"] as? NSNumber, CFGetTypeID(avantage) == CFBooleanGetTypeID() else { return nil }
        // Source fields, not translated display text: any route, seat, status,
        // order or product change invalidates both the disk and memory association.
        var context = Dictionary(uniqueKeysWithValues: required.map { ($0, fields[$0]!) })
        context["origin"] = origin; context["destination"] = destination; context["avantage"] = avantage
        context["reservationID"] = record.reservationID; context["itemID"] = record.itemID
        guard let data = try? JSONSerialization.data(withJSONObject: context, options: [.sortedKeys]) else { return nil }
        return TicketImportCodec.digest(data)
    }
    private static func filteredDetail(_ detail: [String: Any]) -> [String: Any] {
        var output: [String: Any] = [:]
        for key in ["amount", "transportationServiceOffer", "seat", "bikeRackNumber", "bikeCoachNumber"] {
            if let value = detail[key] { output[key] = value }
        }
        return output
    }
    private static func filteredTravel(_ fields: [String: Any]) -> [String: Any] {
        var output: [String: Any] = [:]
        for key in ["dvNumber", "orderId", "serviceItemId", "departureDateTime", "arrivalDateTime", "origin", "destination", "trainNumber", "travelClass", "coachNumber", "seatNumber", "avantage", "travelStatus", "travelConfirmed"] {
            if let value = fields[key] { output[key] = value }
        }
        return output
    }
    private static func ticket(_ record: Record) -> SyncedTicket? {
        let fields = record.fields
        guard let from = fields["origin"] as? [String: Any], let to = fields["destination"] as? [String: Any],
              let origin = text(from["label"]), let destination = text(to["label"]),
              let train = text(fields["trainNumber"]),
              let departure = date(text(fields["departureDateTime"])),
              let arrival = date(text(fields["arrivalDateTime"])),
              departure >= Date(timeIntervalSince1970: 946_684_800),
              arrival >= departure, arrival <= Date().addingTimeInterval(10 * 365.25 * 86_400) else { return nil }
        let confirmation = text(fields["travelConfirmed"])?.uppercased()
        let travelStatus = text(fields["travelStatus"])?.uppercased()
        let status: SyncedTicketStatus
        let cancelledWords = ["CANCEL", "ANNUL", "REFUND", "REMBOURS"]
        if confirmation == "CANCELED" || confirmation == "CANCELLED"
            || cancelledWords.contains(where: { (travelStatus ?? "").contains($0) }) { status = .cancelled }
        else if confirmation == "CONFIRMED" { status = .confirmed }
        else { status = .unknown }
        var conditions: [String] = []
        switch confirmation {
        case "CONFIRMED": conditions.append("Voyage confirmé sur MAX JEUNE.")
        case "CANCELED": conditions.append("Voyage annulé sur MAX JEUNE.")
        case "WILL_BE_CANCELED": conditions.append("Annulation annoncée par MAX JEUNE : délai de confirmation dépassé.")
        case "TO_BE_CONFIRMED": conditions.append("Voyage à confirmer dans votre espace MAX JEUNE.")
        case "TOO_EARLY_TO_CONFIRM": conditions.append("La confirmation de ce voyage n’est pas encore ouverte.")
        case "UNKNOWN_DURING_CONFIRMATION", "UNKNOWN_AFTER_CONFIRMATION": conditions.append("La confirmation du voyage est indisponible sur MAX JEUNE.")
        case "TOO_LATE_TO_CONFIRM": conditions.append("La période de confirmation est terminée.")
        default:
            if let confirmation, confirmation != "NULL" { conditions.append("État de confirmation communiqué : \(confirmation).") }
            else { conditions.append("État de confirmation non communiqué.") }
        }
        if let travelStatus { conditions.append("Statut du voyage communiqué : \(travelStatus).") }
        let avantage = fields["avantage"] as? Bool == true
        let fareName = avantage ? "MAX AVANTAGE JEUNE" : "MAX JEUNE"
        let service = text(record.detail["transportationServiceOffer"]) ?? "Train"
        let rawClass = text(fields["travelClass"])
        let comfort = rawClass == "1" ? "1re classe" : rawClass == "2" ? "2de classe" : rawClass ?? ""
        let seat = text(fields["seatNumber"]) ?? ""
        let coach = text(fields["coachNumber"]) ?? ""
        let descriptions = seatDescription(record.detail["seat"] as? [String: Any])
        // Cancellation and announced cancellation never retain an actionable code.
        let barcode = status == .cancelled || confirmation == "WILL_BE_CANCELED" ? "" : record.barcodePNG
        let ticket = Ticket(id: "pending", barcodePNG: barcode, source: "maxJeune",
                            trainLabel: "\(service) \(train)", fareName: fareName, trainNumber: train,
                            destination: destination, origin: origin, comfortClass: comfort,
                            fareConditions: conditions.joined(separator: " "),
                            priceLabel: text(record.detail["amount"])?.replacingOccurrences(of: "EUR", with: "€") ?? "",
                            passenger: "", seat: seat, coach: coach, seatDescription: descriptions,
                            departure: departure.timeIntervalSince1970, arrival: arrival.timeIntervalSince1970)
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "yyyy-MM-dd"
        let codeContext = codeFingerprint(record).map {
            MaxJeuneBarcodeContext(fingerprint: $0, confirmation: confirmation ?? "",
                                   capturedAt: barcode.isEmpty ? nil : record.barcodeObservedAt)
        }
        return SyncedTicket(providerID: "maxJeune", reservationID: record.reservationID, itemID: record.itemID,
                            travelDate: f.string(from: departure), status: status, ticket: ticket, observedAt: record.listObservedAt,
                            maxJeuneBarcodeContext: codeContext)
    }
    private static func seatDescription(_ seat: [String: Any]?) -> String {
        guard let seat else { return "" }
        var values: [String] = []
        if seat["wheelchair"] as? Bool == true { values.append("Emplacement fauteuil roulant") }
        // Preserve provider values rather than inventing translations of unknown codes.
        for key in ["seatPosition", "spaceType", "tgvDeck", "spaceComfort"] {
            if let value = text(seat[key]) { values.append(value) }
        }
        // MAX also describes the seat group ("club 4", "duo"…) under other keys;
        // keep every short label except numbers and identifiers.
        let ignored: Set<String> = ["seatPosition", "spaceType", "tgvDeck", "spaceComfort", "wheelchair", "facingForward",
                                    "coachNumber", "seatNumber", "coach", "number", "id", "code"]
        for key in seat.keys.sorted() where !ignored.contains(key) {
            guard let value = seat[key] as? String else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 40, !trimmed.allSatisfy(\.isNumber),
                  trimmed.uppercased() != "NULL", trimmed.uppercased() != "UNKNOWN" else { continue }
            values.append(trimmed)
        }
        if seat["facingForward"] as? Bool == true { values.append("Sens de la marche") }
        return values.joined(separator: " · ")
    }
    private static func key(_ reservation: String, _ item: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [reservation, item])) ?? Data()
        return data.base64EncodedString()
    }
    private static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned.count > 500 ? nil : cleaned
    }
    private static func text(_ value: Any?) -> String? {
        if let value = value as? String { return clean(value) }
        if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { return clean(value.stringValue) }
        return nil
    }
    private static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let result = f.date(from: value) { return result }
        f.formatOptions = [.withInternetDateTime]
        if let result = f.date(from: value) { return result }
        // Verified MAX account responses use local ISO date-times without an
        // offset. MAX's French/Swiss journeys use the Europe/Paris civil clock;
        // never let the device's current timezone reinterpret these values.
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?$"#, options: .regularExpression) != nil,
              let zone = TimeZone(identifier: "Europe/Paris") else { return nil }
        let parts = value.prefix(19).split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard parts.count == 6 else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let requested = DateComponents(year: parts[0], month: parts[1], day: parts[2],
                                       hour: parts[3], minute: parts[4], second: parts[5])
        guard let candidate = calendar.date(from: requested) else { return nil }
        let units: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        func matches(_ date: Date) -> Bool {
            let actual = calendar.dateComponents(units, from: date)
            return actual.year == requested.year && actual.month == requested.month && actual.day == requested.day
                && actual.hour == requested.hour && actual.minute == requested.minute && actual.second == requested.second
        }
        // Reject invalid calendar dates, spring-forward gaps and repeated
        // autumn hours. The latter need an explicit offset to choose an instant.
        guard matches(candidate), !matches(candidate.addingTimeInterval(-3600)),
              !matches(candidate.addingTimeInterval(3600)) else { return nil }
        let fraction = value.dropFirst(19)
        return candidate.addingTimeInterval(fraction.isEmpty ? 0 : Double("0" + fraction) ?? 0)
    }
    private static func validPNG(_ image: String) -> String? {
        guard image.count <= 12 * 1024 * 1024 else { return nil }
        let payload: String
        if image.hasPrefix("data:image/png;base64,") { payload = String(image.dropFirst(22)) }
        else if image.hasPrefix("data:") || image.contains("://") { return nil }
        else { payload = image }
        guard let data = Data(base64Encoded: payload), data.count <= 8 * 1024 * 1024,
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 4096, height <= 4096,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { return nil }
        return data.base64EncodedString()
    }
}
