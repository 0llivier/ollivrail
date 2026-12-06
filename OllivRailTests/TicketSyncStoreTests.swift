import XCTest
@testable import OllivRail

/// Non-regression tests for the account ticket synchronisation:
/// exchanges, cancellations, incomplete responses, several travellers on one train,
/// MAX JEUNE copies and persistence. Run before every TestFlight upload.
@MainActor
final class TicketSyncStoreTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-tests-" + UUID().uuidString, isDirectory: true)
    }
    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func store() -> TicketSyncStore { TicketSyncStore(directory: dir, legacyDirectory: nil) }

    private let day: Double = 2_000_000_000 // 18 May 2033, in the future and after the history floor
    private func ticket(train: String = "6617", dep: Double? = nil, passenger: String = "OLLIVIER", coach: String = "5",
                        seat: String = "42", fare: String = "Tarif Agent", barcode: String = "", conditions: String = "") -> Ticket {
        let d = dep ?? day
        return Ticket(id: "x", barcodePNG: barcode, source: "test", trainLabel: "TGV INOUI \(train)", fareName: fare,
                      trainNumber: train, destination: "Lyon Part Dieu", origin: "Paris Gare de Lyon", comfortClass: "2",
                      fareConditions: conditions, priceLabel: "0,00 €", passenger: passenger, seat: seat, coach: coach,
                      seatDescription: "", departure: d, arrival: d + 7200)
    }
    private func record(_ provider: String = "sncfConnect", res: String = "R1", item: String = "I1",
                        status: SyncedTicketStatus = .confirmed, _ t: Ticket, at: Date? = nil) -> SyncedTicket {
        SyncedTicket(providerID: provider, reservationID: res, itemID: item, travelDate: "2033-05-18",
                     status: status, ticket: t, observedAt: at)
    }
    private func shown(_ s: TicketSyncStore) -> [Ticket] { s.displayTickets(archives: []) }

    func testSameBookingIsUpdatedNotDuplicated() throws {
        let s = store()
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100), tickets: [record(ticket(seat: "42"))])
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 200), tickets: [record(ticket(seat: "61"))])
        XCTAssertEqual(shown(s).count, 1)
        XCTAssertEqual(shown(s).first?.seat, "61")
    }

    func testExchangeReplacesOldSegment() throws {
        let s = store()
        let t0 = Date(timeIntervalSince1970: 100), t1 = Date(timeIntervalSince1970: 200)
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: t0, tickets: [record(item: "OLD", ticket(train: "6617"))])
        let fresh = [record(item: "NEW", ticket(train: "6621", dep: day + 3600), at: t1)]
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: t1, tickets: fresh)
        try s.reconcileSNCFSegments(fresh: fresh, observedAt: t1)
        let list = shown(s)
        XCTAssertEqual(list.count, 1, "l’ancien segment échangé ne doit plus apparaître")
        XCTAssertEqual(list.first?.trainNumber, "6621")
        XCTAssertEqual(s.currentTickets.count, 2, "l’ancien segment reste conservé localement")
    }

    func testCancellationHidesBookingWithoutDeletingIt() throws {
        let s = store()
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100), tickets: [record(ticket())])
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 200), tickets: [record(status: .cancelled, ticket())])
        XCTAssertTrue(shown(s).isEmpty)
        XCTAssertEqual(s.currentTickets.first?.status, .cancelled)
    }

    func testOlderResponseDoesNotOverwriteNewerOne() throws {
        let s = store()
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 200), tickets: [record(status: .cancelled, ticket())])
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100), tickets: [record(ticket())])
        XCTAssertEqual(s.currentTickets.first?.status, .cancelled)
    }

    func testIncompleteOrUnconfirmedEmptyResponsesAreRejected() throws {
        let s = store()
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100), tickets: [record(ticket())])
        XCTAssertThrowsError(try s.apply(TicketSyncSnapshot(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 200),
                                                            tickets: [], isComplete: false)))
        XCTAssertThrowsError(try s.apply(TicketSyncSnapshot(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 200),
                                                            tickets: [], isComplete: true, emptyConfirmed: false)))
        XCTAssertEqual(shown(s).count, 1, "les billets précédents sont conservés")
    }

    func testMissingCodeDoesNotEraseKnownCode() throws {
        let s = store()
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100), tickets: [record(ticket(barcode: "QUJD"))])
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 200), tickets: [record(ticket(barcode: ""))])
        XCTAssertEqual(shown(s).first?.barcodePNG, "QUJD")
    }

    func testTwoTravellersOnSameTrainStaySeparate() throws {
        let s = store()
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100), tickets: [
            record(item: "A", ticket(passenger: "OLLIVIER", seat: "42")),
            record(item: "B", ticket(passenger: "INVITE", seat: "43")),
        ])
        XCTAssertEqual(shown(s).count, 2)
        XCTAssertEqual(Set(shown(s).map(\.passenger)), ["OLLIVIER", "INVITE"])
    }

    func testSameTrainInTwoAccountsIsShownOnce() throws {
        let s = store()
        try s.applyPartial(providerID: "maxJeune", fetchedAt: Date(timeIntervalSince1970: 100),
                           tickets: [record("maxJeune", res: "M1", item: "1", ticket(fare: "MAX JEUNE"))])
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100),
                           tickets: [record(res: "C1", item: "1", ticket(fare: "MAX JEUNE"))])
        XCTAssertEqual(shown(s).count, 1)
    }

    func testMaxCancellationHidesConnectCopy() throws {
        let s = store()
        try s.applyPartial(providerID: "maxJeune", fetchedAt: Date(timeIntervalSince1970: 200),
                           tickets: [record("maxJeune", res: "M1", item: "1", status: .cancelled, ticket(fare: "MAX JEUNE"))])
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100),
                           tickets: [record(res: "C1", item: "1", ticket(fare: "MAX JEUNE"))])
        XCTAssertTrue(shown(s).isEmpty)
    }

    func testListReconciliationMarksMissingAsRemovedButKeepsThem() throws {
        let s = store()
        try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100), tickets: [
            record(res: "R1", item: "1", ticket(train: "6617")),
            record(res: "R2", item: "1", ticket(train: "6621", dep: day + 3600)),
        ])
        try s.reconcileSNCFList(present: ["R1"], filter: "ALL", observedAt: Date(timeIntervalSince1970: 200))
        XCTAssertEqual(shown(s).map(\.trainNumber), ["6617"])
        XCTAssertEqual(s.currentTickets.count, 2)
    }

    func testDataSurvivesReopening() throws {
        do {
            let s = store()
            try s.applyPartial(providerID: "sncfConnect", fetchedAt: Date(timeIntervalSince1970: 100), tickets: [record(ticket(seat: "77"))])
        }
        let reopened = store()
        XCTAssertNil(reopened.startupError)
        XCTAssertEqual(shown(reopened).first?.seat, "77")
    }
}
