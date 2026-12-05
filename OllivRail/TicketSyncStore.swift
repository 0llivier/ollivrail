import Foundation
import Combine

enum SyncedTicketStatus: String, Codable {
    case confirmed, cancelled, unknown, removed
}

struct MaxJeuneBarcodeContext: Codable, Equatable {
    let fingerprint: String
    let confirmation: String
    let capturedAt: Date?
}

/// The provider's reservation/item identifiers are authoritative. A changed
/// departure, seat or cancellation must update the same booking, not add a copy.
struct SyncedTicket: Codable, Identifiable {
    let providerID: String
    let reservationID: String
    let itemID: String
    let travelDate: String
    let status: SyncedTicketStatus
    let ticket: Ticket
    let observedAt: Date?
    let maxJeuneBarcodeContext: MaxJeuneBarcodeContext?

    var id: String { Self.identity(providerID, reservationID, itemID) }

    init(providerID: String, reservationID: String, itemID: String, travelDate: String,
         status: SyncedTicketStatus, ticket: Ticket, observedAt: Date? = nil,
         maxJeuneBarcodeContext: MaxJeuneBarcodeContext? = nil) {
        self.providerID = providerID; self.reservationID = reservationID; self.itemID = itemID
        self.travelDate = travelDate; self.status = status; self.observedAt = observedAt
        self.maxJeuneBarcodeContext = maxJeuneBarcodeContext
        self.ticket = Self.copy(ticket, id: Self.identity(providerID, reservationID, itemID))
    }

    func observed(at date: Date) -> SyncedTicket {
        SyncedTicket(providerID: providerID, reservationID: reservationID, itemID: itemID,
                     travelDate: travelDate, status: status, ticket: ticket, observedAt: date,
                     maxJeuneBarcodeContext: maxJeuneBarcodeContext)
    }

    private static func identity(_ provider: String, _ reservation: String, _ item: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [provider, reservation, item])) ?? Data()
        return "sync-" + TicketImportCodec.digest(data)
    }

    private static func copy(_ t: Ticket, id: String) -> Ticket {
        Ticket(id: id, barcodePNG: t.barcodePNG, source: t.source, trainLabel: t.trainLabel,
               fareName: t.fareName, trainNumber: t.trainNumber, destination: t.destination,
               origin: t.origin, comfortClass: t.comfortClass, fareConditions: t.fareConditions,
               priceLabel: t.priceLabel, passenger: t.passenger, seat: t.seat, coach: t.coach,
               seatDescription: t.seatDescription, departure: t.departure, arrival: t.arrival)
    }
}

struct TicketSyncSnapshot: Codable {
    let providerID: String
    let fetchedAt: Date
    let tickets: [SyncedTicket]
    let isComplete: Bool
    let emptyConfirmed: Bool

    init(providerID: String, fetchedAt: Date = Date(), tickets: [SyncedTicket],
         isComplete: Bool, emptyConfirmed: Bool = false) {
        self.providerID = providerID; self.fetchedAt = fetchedAt; self.tickets = tickets
        self.isComplete = isComplete; self.emptyConfirmed = emptyConfirmed
    }
}

enum TicketSyncError: LocalizedError {
    case readOnly, invalidSnapshot, incompleteSnapshot, unconfirmedEmpty, staleSnapshot
    var errorDescription: String? {
        switch self {
        case .readOnly: return "La synchronisation locale ne peut pas être ouverte ou enregistrée. Ses fichiers ont été conservés."
        case .invalidSnapshot: return "Les billets reçus sont incomplets ou incohérents. Les données précédentes sont conservées."
        case .incompleteSnapshot: return "La réponse ne contient pas toute la liste des billets. Les données précédentes sont conservées."
        case .unconfirmedEmpty: return "La liste vide n’a pas été confirmée par le service. Les données précédentes sont conservées."
        case .staleSnapshot: return "Une réponse plus récente a déjà été enregistrée."
        }
    }
}

/// Local account snapshots are separate from imported/recovered archives. This
/// store never writes TicketLibrary, and never treats an absent item as cancelled.
@MainActor final class TicketSyncStore: ObservableObject {
    /// Full available history requested by the user; retain the validity floor.
    static let historyStartDate = Date(timeIntervalSince1970: 946_684_800)
    static func accepts(_ record: SyncedTicket) -> Bool {
        record.ticket.departure.isFinite && record.ticket.departure >= historyStartDate.timeIntervalSince1970
    }
    @Published private(set) var snapshots: [String: TicketSyncSnapshot] = [:]
    @Published private(set) var startupError: String?
    private(set) var isReadOnly = false
    private let directory: URL
    private var manifestURL: URL { directory.appendingPathComponent("sync.json") }
    private static let providers: Set<String> = ["sncfConnect", "maxJeune"]

    private struct Manifest: Codable {
        let format: String
        let version: Int
        let snapshots: [String: TicketSyncSnapshot]
        let historyResetVersion: Int?
    }

    init(directory: URL? = nil, legacyDirectory: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? support.appendingPathComponent("OllivRailAccountSync", isDirectory: true)
        // Explicit compatibility with the reconstruction's existing local store.
        let legacy = legacyDirectory ?? (directory == nil ? support.appendingPathComponent("MaxRailAccountSync", isDirectory: true) : nil)
        do {
            try OllivRailStorageMigration.prepare(directory: self.directory, legacy: legacy, manifest: "sync.json")
            guard FileManager.default.fileExists(atPath: manifestURL.path) else {
                try persist([:], resettingHistory: true)
                return
            }
            let data = try Data(contentsOf: manifestURL)
            guard data.count <= 64 * 1024 * 1024 else { throw TicketSyncError.invalidSnapshot }
            let manifest = try TicketImportCodec.decoder().decode(Manifest.self, from: data)
            guard ["ollivrail-account-sync", "maxrail-account-sync"].contains(manifest.format),
                  manifest.version == 1, manifest.historyResetVersion == nil || manifest.historyResetVersion == 1 else {
                throw TicketSyncError.invalidSnapshot
            }
            var retained: [String: TicketSyncSnapshot] = [:]
            var removedHistory = false
            for (provider, snapshot) in manifest.snapshots {
                guard provider == snapshot.providerID else { throw TicketSyncError.invalidSnapshot }
                try Self.validate(snapshot)
                let tickets = snapshot.tickets.filter(Self.accepts)
                let removed = tickets.count != snapshot.tickets.count
                removedHistory = removedHistory || removed
                retained[provider] = TicketSyncSnapshot(providerID: provider, fetchedAt: snapshot.fetchedAt,
                                                        tickets: tickets, isComplete: removed ? false : snapshot.isComplete,
                                                        emptyConfirmed: removed ? false : snapshot.emptyConfirmed)
            }
            if manifest.format != "ollivrail-account-sync" || manifest.historyResetVersion != 1 || removedHistory {
                try persist(retained, resettingHistory: true)
            }
            snapshots = retained
        } catch {
            isReadOnly = true
            startupError = "Les billets synchronisés OllivRail n’ont pas pu être préparés ou lus. Les fichiers sont conservés : \(error.localizedDescription)"
        }
    }

    var currentTickets: [SyncedTicket] {
        snapshots.values.flatMap(\.tickets).sorted {
            if $0.ticket.departure == $1.ticket.departure { return $0.id < $1.id }
            return $0.ticket.departure < $1.ticket.departure
        }
    }

    func metadata(forTicketID id: String) -> SyncedTicket? {
        currentTickets.first { $0.ticket.id == id }
    }

    /// A complete capture still cannot erase the history retained since the
    /// fixed start date. A valid empty response needs explicit confirmation.
    func apply(_ snapshot: TicketSyncSnapshot) throws {
        guard !isReadOnly else { throw TicketSyncError.readOnly }
        guard snapshot.isComplete else { throw TicketSyncError.incompleteSnapshot }
        guard !snapshot.tickets.isEmpty || snapshot.emptyConfirmed else { throw TicketSyncError.unconfirmedEmpty }
        try Self.validate(snapshot)
        try checkFreshness(provider: snapshot.providerID, at: snapshot.fetchedAt)
        try applyPartial(providerID: snapshot.providerID, fetchedAt: snapshot.fetchedAt,
                         tickets: snapshot.tickets.map { $0.observed(at: snapshot.fetchedAt) })
    }

    /// Captured reservation/detail responses may be partial. Upsert their stable
    /// identifiers but preserve every unseen item and its original observedAt.
    @discardableResult
    func applyPartial(providerID: String, fetchedAt: Date = Date(), tickets: [SyncedTicket]) throws -> Int {
        guard !isReadOnly else { throw TicketSyncError.readOnly }
        let incoming = TicketSyncSnapshot(providerID: providerID, fetchedAt: fetchedAt, tickets: tickets, isComplete: false)
        try Self.validate(incoming)
        let eligible = tickets.filter(Self.accepts)
        guard !eligible.isEmpty else { return 0 }
        var merged = Dictionary(uniqueKeysWithValues: (snapshots[providerID]?.tickets ?? []).map { ($0.id, $0) })
        var accepted = 0
        for ticket in eligible {
            let observed = ticket.observedAt ?? fetchedAt
            if let existing = merged[ticket.id],
               let previousDate = existing.observedAt ?? snapshots[providerID]?.fetchedAt,
               observed < previousDate { continue }
            var next = ticket.observed(at: observed)
            // A list that omits the printable code must not erase a known one.
            if let existing = merged[ticket.id], existing.ticket.hasBarcode, !next.ticket.hasBarcode,
               next.status != .cancelled, next.status != .removed,
               !next.ticket.fareConditions.contains("Annulation annoncée") {
                let t = next.ticket
                let kept = Ticket(id: t.id, barcodePNG: existing.ticket.barcodePNG, source: t.source, trainLabel: t.trainLabel,
                                  fareName: t.fareName, trainNumber: t.trainNumber, destination: t.destination, origin: t.origin,
                                  comfortClass: t.comfortClass, fareConditions: t.fareConditions, priceLabel: t.priceLabel,
                                  passenger: t.passenger, seat: t.seat, coach: t.coach, seatDescription: t.seatDescription,
                                  departure: t.departure, arrival: t.arrival)
                next = SyncedTicket(providerID: next.providerID, reservationID: next.reservationID, itemID: next.itemID,
                                    travelDate: next.travelDate, status: next.status, ticket: kept, observedAt: observed,
                                    maxJeuneBarcodeContext: next.maxJeuneBarcodeContext ?? existing.maxJeuneBarcodeContext)
            }
            merged[ticket.id] = next
            accepted += 1
        }
        guard accepted > 0 else { return 0 }
        let receiptDate = max(fetchedAt, snapshots[providerID]?.fetchedAt ?? fetchedAt)
        let updated = TicketSyncSnapshot(providerID: providerID, fetchedAt: receiptDate,
                                         tickets: merged.values.sorted { $0.id < $1.id }, isComplete: false)
        try Self.validate(updated)
        var next = snapshots; next[providerID] = updated
        try persist(next)
        snapshots = next
        return accepted
    }

    func reconcileSNCFList(present: Set<String>, filter: String, observedAt: Date) throws {
        let missing = (snapshots["sncfConnect"]?.tickets ?? []).filter {
            let inScope = filter == "ALL" || (filter == "UPCOMING" && $0.ticket.departure >= observedAt.timeIntervalSince1970)
            return inScope && !present.contains($0.reservationID) && ($0.observedAt ?? .distantPast) <= observedAt
        }.map {
            SyncedTicket(providerID: $0.providerID, reservationID: $0.reservationID,
                         itemID: $0.itemID, travelDate: $0.travelDate, status: .removed,
                         ticket: $0.ticket, observedAt: observedAt)
        }
        if !missing.isEmpty { try applyPartial(providerID: "sncfConnect", fetchedAt: observedAt, tickets: missing) }
    }

    /// After an exchange, SNCF Connect keeps the same trip ID but replaces its
    /// segments. For every trip fully read in the list, hide the old segments
    /// that the fresh version no longer contains.
    func reconcileSNCFSegments(fresh: [SyncedTicket], observedAt: Date) throws {
        let current = Dictionary(grouping: fresh, by: \.reservationID).mapValues { Set($0.map(\.itemID)) }
        let obsolete = (snapshots["sncfConnect"]?.tickets ?? []).filter {
            guard let items = current[$0.reservationID] else { return false }
            return !items.contains($0.itemID) && $0.status != .removed &&
                ($0.observedAt ?? .distantPast) <= observedAt
        }.map {
            SyncedTicket(providerID: $0.providerID, reservationID: $0.reservationID,
                         itemID: $0.itemID, travelDate: $0.travelDate, status: .removed,
                         ticket: $0.ticket, observedAt: observedAt)
        }
        if !obsolete.isEmpty { try applyPartial(providerID: "sncfConnect", fetchedAt: observedAt, tickets: obsolete) }
    }

    /// MAX's consultation returns the reservation list from its requested start date.
    /// Keep absent bookings locally, but remove them from the displayed active list.
    func reconcileMaxList(present: Set<String>, since: Date, observedAt: Date) throws {
        let old = snapshots["maxJeune"]?.tickets ?? []
        let missing = old.filter {
            $0.ticket.departure >= since.timeIntervalSince1970 &&
            !present.contains($0.reservationID + "|" + $0.itemID) &&
            ($0.observedAt ?? .distantPast) <= observedAt
        }.map {
            SyncedTicket(providerID: $0.providerID, reservationID: $0.reservationID,
                         itemID: $0.itemID, travelDate: $0.travelDate, status: .removed,
                         ticket: $0.ticket, observedAt: observedAt)
        }
        if !missing.isEmpty { try applyPartial(providerID: "maxJeune", fetchedAt: observedAt, tickets: missing) }
    }

    /// The personal MAX account is authoritative for MAX JEUNE fares. Connect
    /// may keep a printable copy after that reservation disappeared from MAX.
    func reconcileMaxCopies(active: [SyncedTicket], since: Date, observedAt: Date) throws {
        func sameJourney(_ a: Ticket, _ b: Ticket) -> Bool {
            a.trainNumber == b.trainNumber && a.departure == b.departure && a.arrival == b.arrival
        }
        let obsolete = (snapshots["sncfConnect"]?.tickets ?? []).filter { record in
            let ticket = record.ticket
            return ticket.fareName.uppercased().contains("MAX JEUNE") &&
                ticket.departure >= since.timeIntervalSince1970 &&
                (record.observedAt ?? .distantPast) <= observedAt &&
                !active.contains { sameJourney($0.ticket, ticket) && $0.status != .cancelled && $0.status != .removed }
        }.map {
            SyncedTicket(providerID: $0.providerID, reservationID: $0.reservationID,
                         itemID: $0.itemID, travelDate: $0.travelDate, status: .removed,
                         ticket: $0.ticket, observedAt: observedAt)
        }
        if !obsolete.isEmpty { try applyPartial(providerID: "sncfConnect", fetchedAt: observedAt, tickets: obsolete) }
    }

    /// The fresh account version wins in the combined view, including cancelled
    /// records. Archives remain untouched on disk and can be shown separately.
    func displayTickets(archives: [Ticket]) -> [Ticket] {
        let live = currentTickets
        let archived = Self.deduplicatedArchives(archives).filter { archive in
            liveMatch(for: archive, in: live) == nil
        }
        // MAX JEUNE is authoritative for its own bookings: when MAX reports a train
        // as cancelled or no longer lists it, hide the SNCF Connect copy too,
        // unless MAX still holds an active booking for that same train.
        func sameTrain(_ a: Ticket, _ b: Ticket) -> Bool {
            a.trainNumber == b.trainNumber && abs(a.departure - b.departure) < 120
        }
        // Several bookings can exist on the same train: when both copies carry a
        // seat, only the copy with the same coach and seat is the same booking.
        func sameBooking(_ a: Ticket, _ b: Ticket) -> Bool {
            guard sameTrain(a, b) else { return false }
            let seatA = a.coach + "|" + a.seat, seatB = b.coach + "|" + b.seat
            if a.seat.isEmpty || b.seat.isEmpty { return true }
            return seatA == seatB
        }
        let maxRecords = live.filter { $0.providerID == "maxJeune" }
        let maxInactive = maxRecords.filter { $0.status == .cancelled || $0.status == .removed }
        let maxActive = maxRecords.filter { $0.status != .cancelled && $0.status != .removed }
        // A MAX JEUNE fare only exists while MAX holds it: once MAX has been read,
        // an SNCF Connect copy of an upcoming MAX JEUNE trip with no active MAX
        // booking is a leftover of a cancelled reservation.
        let active = live.filter { record in
            guard record.status != .cancelled && record.status != .removed else { return false }
            guard record.providerID != "maxJeune" else { return true }
            let stillOnMax = maxActive.contains { sameTrain($0.ticket, record.ticket) }
            if stillOnMax { return true }
            // A booking SNCF Connect still lists is shown, unless MAX reports
            // that very booking (same train and seat) as cancelled.
            if maxInactive.contains(where: { sameBooking($0.ticket, record.ticket) }) { return false }
            return true
        }
        return (Self.deduplicatedLive(active).map(\.ticket) + archived).sorted {
            if $0.departure == $1.departure { return $0.id < $1.id }
            return $0.departure < $1.departure
        }
    }

    /// Recovered exports have no reservation IDs. Only match a unique live
    /// booking with the same provider, passenger, train, route and Paris date.
    /// Seat and exact times may have changed. Ambiguous matches stay archived.
    func liveMatch(for archive: Ticket) -> SyncedTicket? { liveMatch(for: archive, in: currentTickets) }

    /// Match only uniquely paired records across accounts with the same train,
    /// departure and assigned seat. Two passengers or bookings in one account stay separate.
    static func deduplicatedLive(_ records: [SyncedTicket]) -> [SyncedTicket] {
        // List and detail responses can assign different item IDs to the same
        // passenger/segment. Collapse those only within the same reservation.
        func segmentIdentity(_ r: SyncedTicket) -> String {
            let t = r.ticket
            guard !t.passenger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return r.id }
            return [r.providerID, r.reservationID, t.passenger.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR")),
                    t.trainNumber, String(t.departure), String(t.arrival), t.origin.lowercased(), t.destination.lowercased(),
                    t.coach, t.seat].joined(separator: "|")
        }
        let segments = Dictionary(grouping: records, by: segmentIdentity)
        let retained = Set(segments.values.compactMap { group in
            group.sorted {
                if $0.ticket.hasBarcode != $1.ticket.hasBarcode { return $0.ticket.hasBarcode }
                if $0.observedAt != $1.observedAt { return ($0.observedAt ?? .distantPast) > ($1.observedAt ?? .distantPast) }
                return $0.id < $1.id
            }.first?.id
        })
        let records = records.filter { retained.contains($0.id) }
        func key(_ record: SyncedTicket) -> String? {
            let t = record.ticket
            guard !t.trainNumber.isEmpty, !t.coach.isEmpty, !t.seat.isEmpty else { return nil }
            return [t.trainNumber, String(t.departure), String(t.arrival), t.coach, t.seat].joined(separator: "|")
        }
        let grouped = Dictionary(grouping: records.compactMap { r in key(r).map { ($0, r) } }, by: { $0.0 })
        var hidden = Set<String>()
        for group in grouped.values {
            let values = group.map { $0.1 }
            guard values.count == 2, Set(values.map(\.providerID)).count == 2 else { continue }
            let ordered = values.sorted {
                if $0.ticket.hasBarcode != $1.ticket.hasBarcode { return $0.ticket.hasBarcode }
                if $0.ticket.passenger.isEmpty != $1.ticket.passenger.isEmpty { return !$0.ticket.passenger.isEmpty }
                return $0.providerID == "sncfConnect"
            }
            hidden.insert(ordered[1].id)
        }
        return mergedJourneys(records.filter { !hidden.contains($0.id) })
    }

    /// One traveller cannot ride the same train twice. SNCF Connect and MAX may
    /// describe the same booking with a different seat, an empty seat or a
    /// differently written name (e.g. after an exchange). Keep a single record
    /// per train run and traveller; groups with distinct named travellers stay separate.
    static func mergedJourneys(_ records: [SyncedTicket]) -> [SyncedTicket] {
        func train(_ t: Ticket) -> String {
            let digits = t.trainNumber.filter(\.isNumber)
            let trimmed = digits.drop { $0 == "0" }
            return trimmed.isEmpty ? normalized(t.trainNumber) : String(trimmed)
        }
        func journeyKey(_ r: SyncedTicket) -> String? {
            let t = r.ticket
            guard t.departure.isFinite, !train(t).isEmpty else { return nil }
            return train(t) + "|" + String(Int((t.departure / 60).rounded()))
        }
        func travellerTokens(_ t: Ticket) -> Set<String> {
            Set(t.passenger.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR"))
                .split { !$0.isLetter }.map(String.init).filter { $0.count > 1 })
        }
        func better(_ a: SyncedTicket, _ b: SyncedTicket) -> Bool {
            if a.ticket.hasBarcode != b.ticket.hasBarcode { return a.ticket.hasBarcode }
            let maxFare = a.ticket.fareName.uppercased().contains("MAX") || b.ticket.fareName.uppercased().contains("MAX")
            if maxFare && a.providerID != b.providerID { return a.providerID == "maxJeune" }
            let aSeat = !a.ticket.seat.isEmpty && !a.ticket.coach.isEmpty
            let bSeat = !b.ticket.seat.isEmpty && !b.ticket.coach.isEmpty
            if aSeat != bSeat { return aSeat }
            if a.observedAt != b.observedAt { return (a.observedAt ?? .distantPast) > (b.observedAt ?? .distantPast) }
            return a.id < b.id
        }
        var hidden = Set<String>()
        let groups = Dictionary(grouping: records.compactMap { r in journeyKey(r).map { ($0, r) } }, by: { $0.0 })
        for group in groups.values where group.count > 1 {
            let values = group.map { $0.1 }
            // Cluster named travellers; one name may be a subset of the other
            // ("BOUTEBBA" vs "Ollivier Boutebba"). Unnamed records join a sole cluster.
            var clusters: [(tokens: Set<String>, members: [SyncedTicket])] = []
            var unnamed: [SyncedTicket] = []
            for record in values {
                let tokens = travellerTokens(record.ticket)
                guard !tokens.isEmpty else { unnamed.append(record); continue }
                if let i = clusters.firstIndex(where: { $0.tokens.isSubset(of: tokens) || tokens.isSubset(of: $0.tokens) }) {
                    clusters[i].tokens.formUnion(tokens); clusters[i].members.append(record)
                } else { clusters.append((tokens, [record])) }
            }
            if clusters.count == 1 { clusters[0].members += unnamed; unnamed = [] }
            if clusters.isEmpty {
                // Nobody named: only merge when no two distinct seats are known.
                let seats = Set(unnamed.compactMap { $0.ticket.seat.isEmpty ? nil : $0.ticket.coach + "|" + $0.ticket.seat })
                if seats.count <= 1 { clusters = [([], unnamed)] }
            }
            for cluster in clusters where cluster.members.count > 1 {
                let keep = cluster.members.sorted(by: better)[0]
                for member in cluster.members where member.id != keep.id { hidden.insert(member.id) }
            }
        }
        return records.filter { !hidden.contains($0.id) }
    }

    static func deduplicatedArchives(_ tickets: [Ticket]) -> [Ticket] {
        var output: [Ticket] = []
        var indexes: [String: Int] = [:]
        for ticket in tickets {
            let key = archiveIdentity(ticket)
            if let index = indexes[key] {
                if !output[index].hasBarcode && ticket.hasBarcode { output[index] = ticket }
            } else { indexes[key] = output.count; output.append(ticket) }
        }
        return output
    }

    private func liveMatch(for archive: Ticket, in live: [SyncedTicket]) -> SyncedTicket? {
        guard let key = Self.matchKey(archive, provider: Self.providerAlias(archive.source)) else { return nil }
        let matches = live.filter { Self.matchKey($0.ticket, provider: $0.providerID) == key }
        return matches.count == 1 ? matches[0] : nil
    }

    private func checkFreshness(provider: String, at date: Date) throws {
        if let old = snapshots[provider], date < old.fetchedAt { throw TicketSyncError.staleSnapshot }
    }

    private static func validate(_ snapshot: TicketSyncSnapshot) throws {
        if snapshot.isComplete && snapshot.tickets.isEmpty && !snapshot.emptyConfirmed {
            throw TicketSyncError.unconfirmedEmpty
        }
        guard providers.contains(snapshot.providerID), snapshot.fetchedAt.timeIntervalSince1970.isFinite,
              snapshot.fetchedAt >= Date(timeIntervalSince1970: 946_684_800),
              snapshot.fetchedAt <= Date().addingTimeInterval(300), snapshot.tickets.count <= 10_000 else {
            throw TicketSyncError.invalidSnapshot
        }
        var ids = Set<String>()
        let dateFormatter = DateFormatter(); dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(secondsFromGMT: 0); dateFormatter.dateFormat = "yyyy-MM-dd"
        for entry in snapshot.tickets {
            guard entry.providerID == snapshot.providerID,
                  !entry.reservationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !entry.itemID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entry.reservationID.count <= 500, entry.itemID.count <= 500,
                  ids.insert(entry.id).inserted, entry.ticket.id == entry.id,
                  let date = dateFormatter.date(from: entry.travelDate),
                  dateFormatter.string(from: date) == entry.travelDate else { throw TicketSyncError.invalidSnapshot }
            if let observed = entry.observedAt {
                guard observed.timeIntervalSince1970.isFinite, observed <= snapshot.fetchedAt,
                      observed >= Date(timeIntervalSince1970: 946_684_800) else { throw TicketSyncError.invalidSnapshot }
            }
            if let context = entry.maxJeuneBarcodeContext {
                guard entry.providerID == "maxJeune", context.fingerprint.count == 64,
                      context.fingerprint.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                      !context.confirmation.isEmpty, context.confirmation.count <= 500 else { throw TicketSyncError.invalidSnapshot }
                if let captured = context.capturedAt {
                    guard captured.timeIntervalSince1970.isFinite, captured <= snapshot.fetchedAt,
                          captured >= Date(timeIntervalSince1970: 946_684_800), entry.ticket.hasBarcode else {
                        throw TicketSyncError.invalidSnapshot
                    }
                }
            }
        }
        if !snapshot.tickets.isEmpty {
            let normalized = try TicketImportCodec.encoder().encode(snapshot.tickets.map(\.ticket))
            _ = try TicketImportCodec.decode(normalized)
        }
    }

    private func persist(_ next: [String: TicketSyncSnapshot], resettingHistory: Bool = false) throws {
        let manifest = Manifest(format: "ollivrail-account-sync", version: 1, snapshots: next, historyResetVersion: 1)
        let data = try TicketImportCodec.encoder().encode(manifest)
        guard data.count <= 64 * 1024 * 1024 else { throw TicketSyncError.invalidSnapshot }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if resettingHistory {
            try data.write(to: directory.appendingPathComponent("sync.previous.json"), options: .atomic)
        } else if FileManager.default.fileExists(atPath: manifestURL.path) {
            let previous = try Data(contentsOf: manifestURL)
            try previous.write(to: directory.appendingPathComponent("sync.previous.json"), options: .atomic)
        }
        try data.write(to: manifestURL, options: .atomic)
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func providerAlias(_ source: String) -> String {
        switch normalized(source).replacingOccurrences(of: " ", with: "") {
        case "sncfconnect", "sncf": return "sncfConnect"
        case "maxjeune", "tgvmax", "max": return "maxJeune"
        default: return source
        }
    }

    private static func matchKey(_ ticket: Ticket, provider: String) -> String? {
        guard providers.contains(provider), ticket.departure.isFinite else { return nil }
        let values = [ticket.trainNumber, ticket.origin, ticket.destination, ticket.passenger].map(normalized)
        guard values.allSatisfy({ !$0.isEmpty }) else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "yyyy-MM-dd"
        return digest([provider] + values + [f.string(from: ticket.departureDate)])
    }

    private static func archiveIdentity(_ ticket: Ticket) -> String {
        let values = [providerAlias(ticket.source), ticket.trainNumber, ticket.origin, ticket.destination,
                      ticket.passenger, ticket.coach, ticket.seat, ticket.comfortClass].map(normalized)
        return digest(values + [String(ticket.departure), String(ticket.arrival)])
    }

    private static func digest(_ values: [String]) -> String {
        TicketImportCodec.digest((try? JSONSerialization.data(withJSONObject: values)) ?? Data())
    }
}
