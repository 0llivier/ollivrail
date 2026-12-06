import Foundation
import Combine
import CryptoKit
import CoreFoundation

struct TicketImportSummary: Equatable {
    var added = 0
    var enriched = 0
    var duplicates = 0
    var documents = 0
    var message: String {
        var parts: [String] = []
        if added > 0 { parts.append("\(added) billet\(added > 1 ? "s" : "") ajouté\(added > 1 ? "s" : "")") }
        if enriched > 0 { parts.append("\(enriched) billet\(enriched > 1 ? "s" : "") complété\(enriched > 1 ? "s" : "")") }
        if documents > 0 { parts.append("\(documents) document\(documents > 1 ? "s" : "") conservé\(documents > 1 ? "s" : "")") }
        if duplicates > 0 { parts.append("\(duplicates) doublon\(duplicates > 1 ? "s" : "") ignoré\(duplicates > 1 ? "s" : "")") }
        return parts.isEmpty ? "Aucun nouveau billet dans ce fichier." : parts.joined(separator: ", ") + "."
    }
}

enum TicketLibraryError: LocalizedError {
    case unsupportedFormat, tooLarge, tooManyTickets, invalidTicket(Int, String), noTickets, readOnly, invalidDocument
    var errorDescription: String? {
        switch self {
        case .unsupportedFormat: return "Format non reconnu. Choisissez un export JSON NextStop, un PDF ou une image de billet."
        case .tooLarge: return "Ce fichier dépasse la limite de 32 Mo."
        case .tooManyTickets: return "Ce fichier contient plus de 10 000 billets."
        case .invalidTicket(let index, let reason): return "Le billet \(index + 1) est invalide : \(reason). Aucun billet de ce fichier n’a été ajouté."
        case .noTickets: return "Ce fichier ne contient aucun billet."
        case .readOnly: return "Les imports sont suspendus car la bibliothèque ne peut pas être ouverte ou enregistrée. Vos fichiers ont été conservés."
        case .invalidDocument: return "Le contenu du document ne correspond pas à un PDF ou à une image pris en charge."
        }
    }
}

struct TicketDocument: Codable, Identifiable, Equatable {
    let id: UUID
    let title: String
    let filename: String
    let sha256: String
    let importedAt: Date
}

struct TicketLibrarySnapshot: Codable {
    let format: String
    let version: Int
    let dateEncoding: String
    let savedAt: Date
    let tickets: [Ticket]
    let documents: [TicketDocument]
    let historyResetVersion: Int?

    init(tickets: [Ticket], documents: [TicketDocument], savedAt: Date = Date()) {
        format = "ollivrail-ticket-library"; version = 1; dateEncoding = "unixSeconds"
        self.savedAt = savedAt; self.tickets = tickets; self.documents = documents
        historyResetVersion = 1
    }
}

/// Strict import boundary: original legacy exports use Apple reference-date seconds;
/// normalized arrays and this library's versioned exports use Unix seconds.
enum TicketImportCodec {
    static let maximumBytes = 32 * 1024 * 1024
    static let referenceDateOffset = 978_307_200.0

    static func decode(_ data: Data) throws -> [Ticket] {
        guard data.count <= maximumBytes else { throw TicketLibraryError.tooLarge }
        let object = try JSONSerialization.jsonObject(with: data)
        let result: [Ticket]
        if let array = object as? [[String: Any]] {
            guard array.allSatisfy({ $0["id"] is String }) else { throw TicketLibraryError.unsupportedFormat }
            result = try JSONDecoder().decode([Ticket].self, from: data)
        } else if let envelope = object as? [String: Any],
                  ["ollivrail-ticket-library", "maxrail-ticket-library"].contains(envelope["format"] as? String ?? "") {
            // Explicit legacy format compatibility for exports already held by the user.
            guard envelope["version"] as? Int == 1, envelope["dateEncoding"] as? String == "unixSeconds",
                  let array = envelope["tickets"] as? [[String: Any]] else { throw TicketLibraryError.unsupportedFormat }
            result = try JSONDecoder().decode([Ticket].self, from: JSONSerialization.data(withJSONObject: array))
        } else if let envelope = object as? [String: Any], let array = envelope["tickets"] as? [[String: Any]] {
            // An unknown envelope with IDs may already use Unix dates. Never guess.
            guard envelope["format"] == nil, envelope["lastSync"] is NSNumber,
                  array.allSatisfy({ $0["id"] == nil }) else { throw TicketLibraryError.unsupportedFormat }
            result = try array.enumerated().map { index, value in try originalTicket(value, index: index) }
        } else { throw TicketLibraryError.unsupportedFormat }
        guard !result.isEmpty else { throw TicketLibraryError.noTickets }
        guard result.count <= 10_000 else { throw TicketLibraryError.tooManyTickets }
        try result.enumerated().forEach { try validate($0.element, index: $0.offset) }
        return result
    }

    static func export(_ tickets: [Ticket]) throws -> Data {
        let snapshot = TicketLibrarySnapshot(tickets: tickets, documents: [])
        return try encoder().encode(snapshot)
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder
    }

    static func identity(_ ticket: Ticket) -> String {
        // No reservation identifier survived the original export. Travel + passenger
        // + seating distinguish tickets without depending on a generated row ID.
        let values = [ticket.source, ticket.trainNumber, ticket.origin, ticket.destination,
                      String(ticket.departure), String(ticket.arrival), ticket.passenger,
                      ticket.coach, ticket.seat, ticket.comfortClass]
        let payload = (try? JSONSerialization.data(withJSONObject: values)) ?? Data()
        return digest(payload)
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func merge(existing: [Ticket], incoming: [Ticket]) -> (tickets: [Ticket], summary: TicketImportSummary) {
        var merged = existing
        var indexByIdentity: [String: Int] = [:]
        for (index, ticket) in merged.enumerated() { indexByIdentity[identity(ticket)] = index }
        var usedIDs = Set(merged.map(\.id))
        var summary = TicketImportSummary()
        for new in incoming {
            let key = identity(new)
            if let index = indexByIdentity[key] {
                let old = merged[index]
                let improved = enrich(old, using: new)
                if !sameContent(old, improved) { merged[index] = improved; summary.enriched += 1 }
                else { summary.duplicates += 1 }
            } else {
                var candidate = new
                if usedIDs.contains(candidate.id) { candidate = withID(candidate, id: "import-" + key) }
                // Retain distinct content even if a previous imported file reused an ID.
                if usedIDs.contains(candidate.id) { candidate = withID(candidate, id: UUID().uuidString) }
                indexByIdentity[key] = merged.count; usedIDs.insert(candidate.id)
                merged.append(candidate); summary.added += 1
            }
        }
        return (merged, summary)
    }

    private static func originalTicket(_ raw: [String: Any], index: Int) throws -> Ticket {
        func text(_ key: String) -> String { raw[key] as? String ?? "" }
        guard let departure = raw["departure"] as? NSNumber, let arrival = raw["arrival"] as? NSNumber,
              CFGetTypeID(departure) != CFBooleanGetTypeID(), CFGetTypeID(arrival) != CFBooleanGetTypeID() else {
            throw TicketLibraryError.invalidTicket(index, "dates absentes ou non numériques")
        }
        let ticket = Ticket(id: "temporary", barcodePNG: text("barcodePNG"), source: text("source"),
                            trainLabel: text("trainLabel"), fareName: text("fareName"), trainNumber: text("trainNumber"),
                            destination: text("destination"), origin: text("origin"), comfortClass: text("comfortClass"),
                            fareConditions: text("fareConditions"), priceLabel: text("priceLabel"), passenger: text("passenger"),
                            seat: text("seat"), coach: text("coach"), seatDescription: text("seatDescription"),
                            departure: departure.doubleValue + referenceDateOffset, arrival: arrival.doubleValue + referenceDateOffset)
        return withID(ticket, id: "import-" + identity(ticket))
    }
    private static func validate(_ ticket: Ticket, index: Int) throws {
        guard !ticket.origin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !ticket.destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TicketLibraryError.invalidTicket(index, "gare de départ ou d’arrivée absente")
        }
        let earliest = Date(timeIntervalSince1970: 946_684_800).timeIntervalSince1970 // 2000
        let latest = Date().addingTimeInterval(10 * 365.25 * 86_400).timeIntervalSince1970
        guard ticket.departure.isFinite, ticket.arrival.isFinite,
              (earliest..<latest).contains(ticket.departure), (earliest..<latest).contains(ticket.arrival),
              ticket.arrival >= ticket.departure else {
            throw TicketLibraryError.invalidTicket(index, "dates incohérentes")
        }
        guard !ticket.id.isEmpty, ticket.id.count <= 500 else { throw TicketLibraryError.invalidTicket(index, "identifiant invalide") }
        if !ticket.barcodePNG.isEmpty {
            let payload = ticket.barcodePNG.hasPrefix("data:image/png;base64,") ? String(ticket.barcodePNG.dropFirst(22)) : ticket.barcodePNG
            guard let png = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
                  png.starts(with: [137,80,78,71,13,10,26,10]), png.count <= 8 * 1024 * 1024 else {
                throw TicketLibraryError.invalidTicket(index, "image du code illisible")
            }
        }
    }
    private static func enrich(_ old: Ticket, using new: Ticket) -> Ticket {
        func fill(_ old: String, _ new: String) -> String { old.isEmpty ? new : old }
        // Existing nonempty data wins. Re-import never silently replaces a code,
        // passenger, itinerary or fare with an unverified newer value.
        return Ticket(id: old.id, barcodePNG: fill(old.barcodePNG, new.barcodePNG), source: old.source,
                      trainLabel: fill(old.trainLabel, new.trainLabel), fareName: fill(old.fareName, new.fareName),
                      trainNumber: old.trainNumber, destination: old.destination, origin: old.origin,
                      comfortClass: old.comfortClass, fareConditions: fill(old.fareConditions, new.fareConditions),
                      priceLabel: fill(old.priceLabel, new.priceLabel), passenger: old.passenger,
                      seat: old.seat, coach: old.coach, seatDescription: fill(old.seatDescription, new.seatDescription),
                      departure: old.departure, arrival: old.arrival)
    }
    private static func sameContent(_ a: Ticket, _ b: Ticket) -> Bool {
        // Sorted encoding compares values, including the preserved barcode payload.
        (try? encoder().encode(a)) == (try? encoder().encode(b))
    }
    private static func withID(_ t: Ticket, id: String) -> Ticket {
        Ticket(id: id, barcodePNG: t.barcodePNG, source: t.source, trainLabel: t.trainLabel, fareName: t.fareName,
               trainNumber: t.trainNumber, destination: t.destination, origin: t.origin, comfortClass: t.comfortClass,
               fareConditions: t.fareConditions, priceLabel: t.priceLabel, passenger: t.passenger, seat: t.seat,
               coach: t.coach, seatDescription: t.seatDescription, departure: t.departure, arrival: t.arrival)
    }
}

@MainActor final class TicketLibrary: ObservableObject {
    @Published private(set) var tickets: [Ticket]
    @Published private(set) var documents: [TicketDocument] = []
    @Published private(set) var startupError: String?
    @Published private(set) var lastSaved: Date?
    private(set) var isReadOnly = false
    private let directory: URL
    private var manifestURL: URL { directory.appendingPathComponent("library.json") }

    init(seed _: [Ticket] = [], directory: URL? = nil, legacyDirectory: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? support.appendingPathComponent("OllivRailLibrary", isDirectory: true)
        let legacy = legacyDirectory ?? (directory == nil ? support.appendingPathComponent("MaxRailLibrary", isDirectory: true) : nil)
        // OllivRail starts without recovered ticket seeds. The account store has
        // its own migration and preserves the newly synchronized bookings.
        tickets = []
        do {
            try OllivRailStorageMigration.prepare(directory: self.directory, legacy: legacy, manifest: "library.json")
            guard FileManager.default.fileExists(atPath: manifestURL.path) else {
                try persist(tickets: [], documents: [], resettingHistory: true)
                return
            }
            let data = try Data(contentsOf: manifestURL)
            let snapshot = try TicketImportCodec.decoder().decode(TicketLibrarySnapshot.self, from: data)
            guard ["ollivrail-ticket-library", "maxrail-ticket-library"].contains(snapshot.format),
                  snapshot.version == 1, snapshot.dateEncoding == "unixSeconds",
                  snapshot.historyResetVersion == nil || snapshot.historyResetVersion == 1 else {
                throw TicketLibraryError.unsupportedFormat
            }
            if snapshot.format != "ollivrail-ticket-library" || snapshot.historyResetVersion != 1 {
                // One user-authorized reset: all prior imported/recovered tickets
                // are removed, including future-dated ones. Original documents stay.
                // Marker and empty list are committed in the same atomic manifest.
                try persist(tickets: [], documents: snapshot.documents, resettingHistory: true)
                documents = snapshot.documents
            } else {
                let validated = snapshot.tickets.isEmpty ? [] : try TicketImportCodec.decode(data)
                tickets = validated; documents = snapshot.documents; lastSaved = snapshot.savedAt
            }
        } catch {
            isReadOnly = true
            startupError = "La bibliothèque NextStop n’a pas pu être préparée ou lue. Aucun ancien billet n’est affiché et les imports sont suspendus. Vos fichiers sont conservés : \(error.localizedDescription)"
        }
    }

    func importJSON(_ data: Data) throws -> TicketImportSummary {
        guard !isReadOnly else { throw TicketLibraryError.readOnly }
        let imported = try TicketImportCodec.decode(data)
        let merged = TicketImportCodec.merge(existing: tickets, incoming: imported)
        if merged.summary.added > 0 || merged.summary.enriched > 0 {
            try persist(tickets: merged.tickets, documents: documents)
            tickets = merged.tickets
        }
        return merged.summary
    }

    func importFile(_ url: URL) throws -> TicketImportSummary {
        guard !isReadOnly else { throw TicketLibraryError.readOnly }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= TicketImportCodec.maximumBytes else { throw TicketLibraryError.tooLarge }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= TicketImportCodec.maximumBytes else { throw TicketLibraryError.tooLarge }
        if url.pathExtension.lowercased() == "json" { return try importJSON(data) }
        return try importDocument(data, originalName: url.lastPathComponent)
    }

    func exportData(includingCodes: Bool = true) throws -> Data {
        guard !includingCodes else { return try TicketImportCodec.export(tickets) }
        return try TicketImportCodec.export(tickets.map { t in
            Ticket(id: t.id, barcodePNG: "", source: t.source, trainLabel: t.trainLabel, fareName: t.fareName,
                   trainNumber: t.trainNumber, destination: t.destination, origin: t.origin, comfortClass: t.comfortClass,
                   fareConditions: t.fareConditions, priceLabel: t.priceLabel, passenger: t.passenger, seat: t.seat,
                   coach: t.coach, seatDescription: t.seatDescription, departure: t.departure, arrival: t.arrival)
        })
    }
    func documentURL(_ document: TicketDocument) -> URL? {
        // Even a hand-edited manifest cannot cause paths outside Documents to be opened.
        guard document.filename == URL(fileURLWithPath: document.filename).lastPathComponent,
              !document.filename.contains("..") else { return nil }
        let url = directory.appendingPathComponent("Documents", isDirectory: true).appendingPathComponent(document.filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func importDocument(_ data: Data, originalName: String) throws -> TicketImportSummary {
        let ext: String
        if data.starts(with: Array("%PDF-".utf8)) { ext = "pdf" }
        else if data.starts(with: [137,80,78,71,13,10,26,10]) { ext = "png" }
        else if data.starts(with: [0xff,0xd8,0xff]) { ext = "jpg" }
        else if data.count >= 12, String(data: data[4..<12], encoding: .ascii).map({ $0.hasPrefix("ftypheic") || $0.hasPrefix("ftypheix") || $0.hasPrefix("ftypmif1") }) == true { ext = "heic" }
        else { throw TicketLibraryError.invalidDocument }
        let hash = TicketImportCodec.digest(data)
        if documents.contains(where: { $0.sha256 == hash }) { var summary = TicketImportSummary(); summary.duplicates = 1; return summary }
        let document = TicketDocument(id: UUID(), title: originalName, filename: UUID().uuidString + "." + ext, sha256: hash, importedAt: Date())
        let docsDirectory = directory.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDirectory, withIntermediateDirectories: true)
        // Keep the original document intact; no OCR guesses are turned into tickets.
        try data.write(to: docsDirectory.appendingPathComponent(document.filename), options: .atomic)
        let next = documents + [document]
        try persist(tickets: tickets, documents: next)
        documents = next
        var summary = TicketImportSummary(); summary.documents = 1; return summary
    }

    private func persist(tickets: [Ticket], documents: [TicketDocument], resettingHistory: Bool = false) throws {
        guard !isReadOnly else { throw TicketLibraryError.readOnly }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let now = Date()
        let data = try TicketImportCodec.encoder().encode(TicketLibrarySnapshot(tickets: tickets, documents: documents, savedAt: now))
        if resettingHistory {
            // Do not retain the cleared ticket history in the rolling backup.
            try data.write(to: directory.appendingPathComponent("library.previous.json"), options: .atomic)
        } else if FileManager.default.fileExists(atPath: manifestURL.path) {
            let previous = try Data(contentsOf: manifestURL)
            try previous.write(to: directory.appendingPathComponent("library.previous.json"), options: .atomic)
        }
        try data.write(to: manifestURL, options: .atomic)
        lastSaved = now
    }
}

/// The new names are used for all writes. Renaming an existing directory keeps
/// imported documents intact and lets an interrupted manifest migration retry.
enum OllivRailStorageMigration {
    static func prepare(directory: URL, legacy: URL?, manifest: String) throws {
        guard let legacy, directory.standardizedFileURL != legacy.standardizedFileURL else { return }
        let files = FileManager.default
        guard !files.fileExists(atPath: directory.appendingPathComponent(manifest).path),
              files.fileExists(atPath: legacy.path) else { return }
        if files.fileExists(atPath: directory.path) {
            // An unexpected second store must not silently replace the user's data.
            throw CocoaError(.fileWriteFileExists)
        }
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.moveItem(at: legacy, to: directory)
    }
}
