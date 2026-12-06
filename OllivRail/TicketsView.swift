import SwiftUI
import CoreLocation
import UserNotifications
import UIKit
import MessageUI

struct TicketsView: View {
    @EnvironmentObject var store: RailStore
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var loyaltyCards = LoyaltyCardStore()
    @State private var category = 0
    @State private var selection: Ticket?
    @State private var search = ""
    @State private var syncMessage: String?
    @State private var importTickets = false
    @State private var openScan = false
    /// « Carte » button of the Live Activity: Cartes tab, code shown full screen.
    private func openLoyaltyIfRequested() {
        guard store.requestedLoyaltyCard else { return }
        store.requestedLoyaltyCard = false
        category = 2
        loyaltyCards.requestOpen = true
    }
    private var tickets: [Ticket] {
        let now = Date().timeIntervalSince1970
        let filtered = store.tickets.filter { ticket in
            (category == 0 ? ticket.arrival >= now : ticket.arrival < now) &&
            (search.isEmpty || "\(ticket.origin) \(ticket.destination) \(ticket.trainNumber)".searchKey.contains(search.searchKey))
        }
        return filtered.sorted { category == 0 ? $0.departure < $1.departure : $0.departure > $1.departure }
    }
    private func openRequestedTicket() {
        guard let id = store.requestedTicketID, let ticket = store.tickets.first(where: { $0.id == id }) else { return }
        category = 0
        openScan = store.requestedTicketScan
        selection = ticket
        store.requestedTicketID = nil; store.requestedTicketScan = false
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 15) {
                HStack(spacing: 14) { Text("Mes billets").font(.headline); Spacer()
                    MaxQuotaRing(count: store.maxJeuneActiveReservations)
                    Button { importTickets = true } label: { Label("Gérer", systemImage: "square.and.arrow.down") }
                }
                HStack(spacing: 8) {
                    ForEach(0..<3) { index in
                        Button { category = index } label: {
                            Text(["À venir", "Passés", "Cartes"][index])
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity).padding(.vertical, 14)
                                .background(.white.opacity(category == index ? 0.16 : 0.06), in: Capsule())
                                .overlay(Capsule().stroke(.white.opacity(category == index ? 0.8 : 0.2)))
                        }.buttonStyle(.plain)
                        .accessibilityAddTraits(category == index ? .isSelected : [])
                    }
                }
                if category == 0 {
                    NetworkStatusCard(ticket: store.tickets.filter { $0.arrival > Date().timeIntervalSince1970 }.min { $0.departure < $1.departure })
                }
                if category == 2 {
                    LoyaltyCardsView(store: loyaltyCards)
                } else {
                    if let syncMessage {
                        Text(syncMessage).font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if store.syncStore.startupError != nil || store.ticketLibrary.startupError != nil {
                        EmptyState(title: "Lecture des billets interrompue", message: "Tous vos billets n’ont pas pu être chargés. Ouvrez Gérer pour consulter le problème ; vos fichiers sont conservés.")
                    } else if tickets.isEmpty {
                        EmptyState(title: "Aucun billet", message: "Aucun billet enregistré ne correspond à cette sélection.")
                    }
                    LazyVStack(spacing: 14) {
                        ForEach(Array(tickets.enumerated()), id: \.element.id) { index, ticket in
                            if index == 0 || !Calendar.current.isDate(ticket.departureDate, inSameDayAs: tickets[index - 1].departureDate) {
                                Text(ticket.departureDate.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(Locale(identifier: "fr_FR"))))
                                    .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                            }
                            Button { selection = ticket } label: { TicketCard(ticket: ticket) }.buttonStyle(.plain)
                        }
                    }
                }
            }.padding(18)
        }.sheet(item: $selection, onDismiss: { openScan = false }) { TicketDetail(ticket: $0, startInScan: openScan) }
            .onChange(of: store.requestedTicketID) { _, _ in openRequestedTicket() }
            .onAppear { openRequestedTicket() }
            .sheet(isPresented: $importTickets) { TicketImportView(library: store.ticketLibrary) { _ in store.refreshTickets() } }
            .refreshable {
                if category == 2 { loyaltyCards.reload() }
                else {
                    syncMessage = "Actualisation de SNCF Connect et MAX JEUNE…"
                    let refresh = Task { await store.accountSync.refreshManually() }
                    syncMessage = await refresh.value
                }
            }
            .task(id: category) { if category == 2 { loyaltyCards.reload() } }
            .onAppear { openLoyaltyIfRequested() }
            .onChange(of: store.requestedLoyaltyCard) { _, _ in openLoyaltyIfRequested() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active && category == 2 { loyaltyCards.reload() }
            }
    }
}

struct TicketCard: View {
    let ticket: Ticket
    @EnvironmentObject var store: RailStore
    var body: some View {
        RailCard {
            VStack(alignment: .leading, spacing: 15) {
                if store.syncStore.metadata(forTicketID: ticket.id)?.status == .cancelled {
                    Label("Réservation annulée", systemImage: "xmark.circle.fill").font(.caption).foregroundStyle(.red)
                }
                // Components that have nothing to show are left out entirely,
                // so they never leave an empty gap in the card.
                let hasBadge = MaxConfirmation.state(for: ticket, related: store.maxTwins(of: ticket)) != nil
                if hasBadge || BoardingCountdown.isVisible(for: ticket) || TicketLiveLine.isActive(ticket) {
                    VStack(alignment: .leading, spacing: 6) {
                        if hasBadge { MaxConfirmationBadge(ticket: ticket) }
                        if BoardingCountdown.isVisible(for: ticket) { BoardingCountdown(ticket: ticket) }
                        if TicketLiveLine.isActive(ticket) { TicketLiveLine(ticket: ticket) }
                    }
                }
                HStack(alignment: .top) {
                    TicketCarrierMark(label: ticket.trainLabel, trainNumber: ticket.trainNumber, fareName: ticket.fareName)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(ticket.trainNumber) · \(day(ticket.departureDate))").font(.subheadline.weight(.semibold))
                        Text("Vers \(ticket.destination)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 13) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(hour(ticket.departureDate)); Text(hour(ticket.arrivalDate))
                    }.font(.system(size: 25, weight: .semibold, design: .rounded)).monospacedDigit()
                    VStack(spacing: 0) {
                        Circle().frame(width: 7, height: 7)
                        Rectangle().frame(width: 2, height: 29)
                        Circle().frame(width: 7, height: 7)
                    }.foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 17) {
                        Text(ticket.origin); Text(ticket.destination)
                    }.font(.subheadline)
                }
                HStack(alignment: .center) {
                    FlowLayout(spacing: 6) {
                        ForEach(TicketSeatDetails.pills(for: ticket, extra: store.seatDescriptionsOfTwins(of: ticket)), id: \.self) { SeatPill(text: $0) }
                    }
                    Spacer(minLength: 0)
                }.font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

struct TicketDetail: View {
    let ticket: Ticket
    var startInScan = false
    @State private var scanMode = false
    @EnvironmentObject var store: RailStore
    @Environment(\.dismiss) var dismiss
    @State private var trainDetails = false
    @State private var detailsExpanded = true
    @State private var cancellationInfo = false
    @State private var openManagementAfterDismiss = false
    @State private var managementAccount: TicketAccountProvider?
    @State private var confirmOnMax = false
    @State private var revealCode = false
    @AppStorage("ollivrail.ticketDrawerOpen") private var drawerOpen = true
    @Environment(\.scenePhase) private var detailScenePhase
    @State private var schedule: TrainSchedule?
    @State private var liveDepDelay = 0
    @State private var liveArrDelay = 0
    private var resolvedTicket: Ticket { store.syncStore.metadata(forTicketID: ticket.id)?.ticket ?? ticket }
    private var barcode: UIImage? {
        let ticket = resolvedTicket
        guard ![SyncedTicketStatus.cancelled, .removed].contains(store.syncStore.metadata(forTicketID: ticket.id)?.status ?? .unknown) else { return nil }
        let payload = ticket.barcodePNG.contains(",") ? String(ticket.barcodePNG.split(separator: ",", maxSplits: 1)[1]) : ticket.barcodePNG
        guard let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else { return nil }
        return UIImage(data: data)
    }
    var body: some View {
        let ticket = resolvedTicket
        return NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    HStack(spacing: 16) {
                        TicketCarrierMark(label: ticket.trainLabel, trainNumber: ticket.trainNumber, fareName: ticket.fareName)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(ticket.trainNumber) · \(day(ticket.departureDate))").font(.subheadline.weight(.semibold))
                            Text("Vers " + ticket.destination).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if barcode != nil {
                            Button { RailHaptics.soft(); scanMode = true } label: {
                                Image(systemName: "qrcode.viewfinder").frame(width: 40, height: 40)
                                    .background(.white.opacity(0.10), in: Circle())
                            }.buttonStyle(.plain).foregroundStyle(RailTheme.ink)
                                .accessibilityLabel("Afficher le billet en plein écran pour le portique")
                        }
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").frame(width: 40, height: 40)
                                .background(.white.opacity(0.10), in: Circle())
                        }.buttonStyle(.plain).foregroundStyle(RailTheme.ink)
                            .accessibilityLabel("Fermer")
                    }
                    if MaxConfirmation.state(for: ticket, related: store.maxTwins(of: ticket)) != nil {
                        MaxConfirmationBanner(ticket: ticket) { confirmOnMax = true }
                    }
                    if BoardingCountdown.isVisible(for: ticket) { BoardingCountdown(ticket: ticket) }
                    HStack(alignment: .top) {
                        VStack(spacing: 8) {
                            Text(hour(ticket.departureDate.addingTimeInterval(Double(liveDepDelay) * 60)))
                                .font(.system(size: 30, weight: .medium)).monospacedDigit()
                                .foregroundStyle(liveDepDelay > 0 ? Color.orange : RailTheme.ink)
                            if liveDepDelay > 0 { delayLine(liveDepDelay, planned: ticket.departureDate) }
                            Text(ticket.origin).font(.subheadline)
                        }.frame(maxWidth: .infinity)
                        VStack(spacing: 8) {
                            Text(hour(ticket.arrivalDate.addingTimeInterval(Double(liveArrDelay) * 60)))
                                .font(.system(size: 30, weight: .medium)).monospacedDigit()
                                .foregroundStyle(liveArrDelay > 0 ? Color.orange : RailTheme.ink)
                            if liveArrDelay > 0 { delayLine(liveArrDelay, planned: ticket.arrivalDate) }
                            Text(ticket.destination).font(.subheadline)
                        }.frame(maxWidth: .infinity)
                    }.multilineTextAlignment(.center).padding(.vertical, 12)
                    .task(id: ticket.id) {
                        let now = Date().timeIntervalSince1970
                        guard ticket.arrival >= now - 6 * 3600, ticket.departure <= now + 24 * 3600 else { return }
                        while !Task.isCancelled {
                            let state = await TrainLiveActivityManager.liveState(for: ticket)
                            liveDepDelay = max(0, state.departureDelayMinutes)
                            liveArrDelay = max(0, state.delayMinutes)
                            try? await Task.sleep(for: .seconds(60))
                        }
                    }
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { drawerOpen.toggle(); revealCode = false }
                    } label: {
                        HStack {
                            Label("Mon billet", systemImage: "qrcode").font(.subheadline.weight(.semibold))
                            Spacer()
                            Image(systemName: "chevron.down").font(.footnote.weight(.bold))
                                .rotationEffect(.degrees(drawerOpen ? 0 : -90))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 11)
                        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
                    }.buttonStyle(.plain)
                    .accessibilityLabel(drawerOpen ? "Replier le billet" : "Déplier le billet")
                    if drawerOpen {
                    HStack(spacing: 0) {
                        VStack(spacing: 18) {
                            if let barcode {
                                Image(uiImage: barcode).resizable().interpolation(.none).scaledToFit()
                                    .frame(maxWidth: .infinity).padding(12)
                                    .codeGuarded()
                            } else {
                                Label("Code indisponible", systemImage: "qrcode").padding(.vertical, 50)
                            }
                            if !ticket.passenger.isEmpty {
                                Text(ticket.passenger).font(.caption).multilineTextAlignment(.center)
                            }
                        }.padding(16).frame(maxWidth: .infinity).background(.white).foregroundStyle(.black)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Voiture").font(.caption).foregroundStyle(.secondary)
                            Text(ticket.coach.isEmpty ? "—" : ticket.coach).font(.system(size: 28, weight: .medium))
                            if ["1", "2", "1ère", "2de"].contains(ticket.comfortClass) {
                                Text(ticket.comfortClass).font(.caption).foregroundStyle(.secondary)
                            }
                            Text("Place").font(.caption).foregroundStyle(.secondary).padding(.top, 16)
                            Text(ticket.seat.isEmpty ? "—" : ticket.seat).font(.system(size: 28, weight: .medium))
                            if !ticket.seatDescription.isEmpty {
                                Text(ticket.seatDescription).font(.caption2).foregroundStyle(.secondary)
                            }
                        }.padding(12).frame(width: 110, alignment: .leading)
                    }.background(.white.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 18))
                    // Whole block hidden from onlookers until touched.
                    .blur(radius: revealCode ? 0 : 18)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .overlay {
                        if !revealCode {
                            Label("Touchez pour afficher", systemImage: "eye.slash")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(.black)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(.white.opacity(0.92), in: Capsule())
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { revealCode.toggle() } }
                    .accessibilityLabel(revealCode ? "Billet affiché, touchez pour masquer" : "Billet masqué, touchez pour afficher")
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    if let schedule {
                        TicketStopsTimeline(schedule: schedule, ticket: ticket)
                    }
                    TrainCompositionCard(ticket: ticket)
                    TrafficInfoCard(ticket: ticket, stops: schedule?.stops.map(\.name) ?? [])
                    ArrivalWeatherCard(ticket: ticket)
                    if ticket.hasBarcode && ticket.arrivalDate > Date() { AddTicketToWallet(ticket: ticket) }
                    TripExtrasCard(ticket: ticket)
                    ConnectionCard(ticket: ticket)
                    if ticket.arrivalDate > Date() {
                        CalendarAddButton(ticket: ticket)
                        ComfortCard(ticket: ticket)
                        AccessibleStationCard(station: ticket.origin)
                    }
                    TicketRailCards(ticket: ticket)
                    TicketPlusCards(ticket: ticket)
                    Button { trainDetails = true } label: {
                        HStack {
                            Label("Informations du train", systemImage: "tram.fill")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }.font(.subheadline).padding(16)
                            .background(RailTheme.card, in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.15)))
                    }.buttonStyle(.plain).foregroundStyle(RailTheme.ink)
                    Button { cancellationInfo = true } label: {
                        HStack {
                            Label("Annulation", systemImage: "xmark.circle")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }.font(.subheadline).padding(16)
                            .background(RailTheme.card, in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.15)))
                    }.buttonStyle(.plain)
                    DisclosureGroup("Détails du billet", isExpanded: $detailsExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            if !ticket.passenger.isEmpty { LabeledContent("Voyageur", value: ticket.passenger) }
                            LabeledContent("Train", value: ticket.trainNumber)
                            LabeledContent("Date", value: day(ticket.departureDate))
                            if !ticket.coach.isEmpty { LabeledContent("Voiture", value: ticket.coach) }
                            if !ticket.seat.isEmpty { LabeledContent("Place", value: ticket.seat) }
                            if !ticket.comfortClass.isEmpty { LabeledContent("Classe / placement", value: ticket.comfortClass) }
                            if !ticket.fareName.isEmpty { LabeledContent("Tarif", value: ticket.fareName) }
                            if !ticket.priceLabel.isEmpty { LabeledContent("Prix enregistré", value: ticket.priceLabel) }
                            if !ticket.seatDescription.isEmpty { Text(ticket.seatDescription) }
                            if !ticket.fareConditions.isEmpty { Text(ticket.fareConditions).font(.caption).foregroundStyle(.secondary) }
                        }.padding(.top, 12)
                    }.font(.subheadline).tint(RailTheme.ink).padding(16)
                        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
                }.padding(.horizontal, 18).padding(.top, 24).padding(.bottom, 20)
            }.background(RailTheme.background).toolbar(.hidden, for: .navigationBar)
                .task { schedule = try? await RailAPI.train(ticket.trainNumber, date: railServiceDate(ticket.departureDate)) }
                .onChange(of: detailScenePhase) { _, phase in if phase != .active { revealCode = false } }
                .onDisappear { revealCode = false }
                .onAppear { if startInScan && barcode != nil { scanMode = true } }
                .fullScreenCover(isPresented: $scanMode) {
                    if let barcode { TicketScanView(ticket: ticket, image: barcode) }
                }
                .sheet(isPresented: $trainDetails) { LiveTrainDetailView(number: ticket.trainNumber, date: ticket.departureDate) }
                .sheet(isPresented: $confirmOnMax) {
                    MaxConfirmSheet(session: store.accountSync.session(for: .maxJeune), ticket: ticket)
                }
                .sheet(item: $managementAccount) { provider in
                    TicketAccountConnectionView(session: store.accountSync.session(for: provider))
                }
                .sheet(isPresented: $cancellationInfo, onDismiss: {
                    if openManagementAfterDismiss {
                        openManagementAfterDismiss = false
                        managementAccount = ticket.fareName.localizedCaseInsensitiveContains("MAX") || ticket.source.localizedCaseInsensitiveContains("maxJeune") ? .maxJeune : .sncfConnect
                    }
                }) {
                    NavigationStack {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 20) {
                                Text("Conditions d’annulation").font(.title2.bold())
                                Text(ticket.fareConditions.isEmpty ? "Les conditions d’annulation ne sont pas présentes dans ce billet. Consultez le compte officiel pour connaître les possibilités et le remboursement éventuel." : ticket.fareConditions)
                                Text("L’annulation se confirme sur le compte officiel. Ouvrir ce compte n’annule pas votre billet.")
                                    .font(.subheadline).foregroundStyle(.secondary)
                                Button {
                                    openManagementAfterDismiss = true
                                    cancellationInfo = false
                                } label: {
                                    Label("Ouvrir mon compte officiel", systemImage: "arrow.up.right.square")
                                        .frame(maxWidth: .infinity).padding(16)
                                        .background(.white.opacity(0.12), in: Capsule())
                                }.buttonStyle(.plain)
                            }.padding(22)
                        }.background(RailTheme.background)
                            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fermer") { cancellationInfo = false } } }
                    }.foregroundStyle(RailTheme.ink).presentationDragIndicator(.visible)
                }
        }
        .foregroundStyle(RailTheme.ink)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(28)
        .presentationBackground(RailTheme.background)
    }
}

extension TicketDetail {
    /// « +20 min · prévu 20:18 », planned time struck through.
    func delayLine(_ minutes: Int, planned: Date) -> some View {
        HStack(spacing: 4) {
            Text("+\(minutes) min").font(.caption.bold()).foregroundStyle(.orange)
            Text(hour(planned)).font(.caption).strikethrough().foregroundStyle(.secondary)
        }
    }
}

struct TicketFreshnessLabel: View {
    let metadata: SyncedTicket?
    var body: some View {
        if let metadata {
            VStack(alignment: .leading, spacing: 3) {
                Label(metadata.status == .cancelled ? "Annulation signalée par le compte" : "Reçu du compte \(metadata.providerID == "maxJeune" ? "MAX JEUNE" : "SNCF Connect")",
                      systemImage: metadata.status == .cancelled ? "xmark.circle.fill" : "arrow.triangle.2.circlepath")
                    .foregroundStyle(metadata.status == .cancelled ? Color.red : Color.mint)
                if let date = metadata.observedAt { Text("Consulté le \(day(date)) à \(hour(date))").foregroundStyle(.secondary) }
            }.font(.caption2)
        } else {
            Label("Billet enregistré · état actuel non vérifié", systemImage: "archivebox").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

private struct TicketCarrierMark: View {
    let label: String
    var trainNumber: String = ""
    var fareName: String = ""

    private enum Carrier { case lyria, inoui, ouigo, fluo, ter, other }

    var body: some View {
        Group {
            switch Self.carrier(label: label, train: trainNumber, fare: fareName) {
            case .lyria: Image("LyriaMark").resizable().scaledToFit()
            case .inoui: Image("InouiWhiteMark").resizable().scaledToFit().padding(.vertical, 2)
            case .ouigo: Image("OuigoMark").resizable().scaledToFit().padding(.vertical, 1)
            case .fluo: Image("FluoMark").resizable().scaledToFit()
            case .ter: Image("TERMark").resizable().scaledToFit().padding(.vertical, 2)
            case .other:
                Text(label.isEmpty ? "TRAIN" : label).font(.system(size: 13, weight: .bold)).minimumScaleFactor(0.6)
            }
        }.frame(width: 74, height: 32).accessibilityLabel(label)
    }

    /// Same marks as the official apps. SNCF Connect gives the commercial
    /// brand; MAX JEUNE often only gives "Train", so its number decides.
    private static func carrier(label: String, train: String, fare: String) -> Carrier {
        let upper = label.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR")).uppercased()
        let words = upper.split { !$0.isLetter }.map(String.init)
        let number = Int(train.filter(\.isNumber)) ?? -1
        if upper.contains("LYRIA") { return .lyria }
        if upper.contains("OUIGO") { return .ouigo }
        if upper.contains("FLUO") { return .fluo }
        if words.contains("TER") {
            return train.hasPrefix("88") || train.hasPrefix("83") ? .fluo : .ter
        }
        if upper.contains("INOUI") || words.contains("TGV") { return .inoui }
        if fare.uppercased().contains("MAX"), !upper.contains("INTERCITE") {
            if (9200...9299).contains(number) || (9700...9799).contains(number) { return .lyria }
            if number > 0 { return .inoui }
        }
        return .other
    }
}


// MARK: - MAX JEUNE confirmation
/// MAX JEUNE bookings at 0 € must be confirmed from J-2 until 17:00 the day
/// before departure (Paris time); otherwise MAX cancels them automatically.
enum MaxConfirmation: Equatable {
    case confirmed, open(deadline: Date), notYetOpen(opens: Date, deadline: Date), willBeCancelled, closed

    static var paris: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        return calendar
    }
    static func window(for departure: Date) -> (opens: Date, deadline: Date) {
        let cal = paris
        let dayStart = cal.startOfDay(for: departure)
        // MAX JEUNE opens confirmation 48 h before departure (not at midnight J-2).
        let opens = departure.addingTimeInterval(-48 * 3600)
        let dayBefore = cal.date(byAdding: .day, value: -1, to: dayStart) ?? dayStart
        let deadline = cal.date(bySettingHour: 17, minute: 0, second: 0, of: dayBefore) ?? dayBefore
        return (opens, deadline)
    }
    static func state(for ticket: Ticket, now: Date = Date(), related: [Ticket] = []) -> MaxConfirmation? {
        let fare = ticket.fareName.uppercased()
        guard fare.contains("MAX JEUNE"), !fare.contains("AVANTAGE"), ticket.departureDate > now else { return nil }
        // The MAX account is authoritative: a displayed SNCF Connect copy takes
        // the confirmation status of the matching MAX booking.
        let twins = related.filter { $0.trainNumber == ticket.trainNumber && abs($0.departure - ticket.departure) < 120 }
        let conditions = ([ticket] + twins).map(\.fareConditions).joined(separator: " ")
        if conditions.contains("Voyage confirmé") { return .confirmed }
        if conditions.contains("Annulation annoncée") { return .willBeCancelled }
        if conditions.contains("période de confirmation est terminée") { return .closed }
        let w = window(for: ticket.departureDate)
        // The status read on MAX JEUNE wins over the computed window.
        if conditions.contains("pas encore ouverte") && now < w.deadline {
            return .notYetOpen(opens: max(w.opens, now), deadline: w.deadline)
        }
        if conditions.contains("Voyage à confirmer") && now < w.deadline { return .open(deadline: w.deadline) }
        if now < w.opens { return .notYetOpen(opens: w.opens, deadline: w.deadline) }
        if now < w.deadline { return .open(deadline: w.deadline) }
        return .closed
    }
    static func describe(_ date: Date, now: Date = Date()) -> String {
        let cal = paris
        var timeStyle = Date.FormatStyle(date: .omitted, time: .shortened).locale(Locale(identifier: "fr_FR"))
        timeStyle.timeZone = cal.timeZone
        let time = date.formatted(timeStyle)
        if cal.isDate(date, inSameDayAs: now) { return "aujourd’hui à \(time)" }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: now), cal.isDate(date, inSameDayAs: tomorrow) { return "demain à \(time)" }
        var dayStyle = Date.FormatStyle().weekday(.wide).day().month(.wide).locale(Locale(identifier: "fr_FR"))
        dayStyle.timeZone = cal.timeZone
        let dayText = date.formatted(dayStyle)
        return "le \(dayText) à \(time)"
    }
}

struct MaxConfirmationBadge: View {
    let ticket: Ticket
    @EnvironmentObject var store: RailStore
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            if let state = MaxConfirmation.state(for: ticket, now: context.date, related: store.maxTwins(of: ticket)) {
                label(state, now: context.date).font(.caption.weight(.semibold))
            }
        }
    }
    @ViewBuilder private func label(_ state: MaxConfirmation, now: Date) -> some View {
        switch state {
        case .confirmed:
            Label("Réservation confirmée", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
        case .open(let deadline):
            Label("À confirmer avant \(MaxConfirmation.describe(deadline, now: now))", systemImage: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
        case .notYetOpen(let opens, _):
            Label("À confirmer à partir \(MaxConfirmation.describe(opens, now: now))", systemImage: "clock")
                .foregroundStyle(.secondary)
        case .willBeCancelled:
            Label("Non confirmé : annulation annoncée par MAX JEUNE", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
        case .closed:
            Label("Délai de confirmation dépassé", systemImage: "xmark.circle").foregroundStyle(.red)
        }
    }
}

struct MaxConfirmationBanner: View {
    let ticket: Ticket
    let openMaxAccount: () -> Void
    @EnvironmentObject var store: RailStore
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            if let state = MaxConfirmation.state(for: ticket, now: context.date, related: store.maxTwins(of: ticket)) {
                VStack(alignment: .leading, spacing: 10) {
                    MaxConfirmationBadge(ticket: ticket)
                    switch state {
                    case .open:
                        Text("Sans confirmation, MAX JEUNE annule ce voyage automatiquement.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button(action: openMaxAccount) {
                            Label("Confirmer sur MAX JEUNE", systemImage: "checkmark.circle")
                                .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 11)
                                .background(.white.opacity(0.12), in: Capsule())
                        }.buttonStyle(.plain)
                    case .notYetOpen(_, let deadline):
                        Text("Tu auras jusqu’à \(MaxConfirmation.describe(deadline, now: context.date)) pour confirmer. NextStop te le rappellera.")
                            .font(.caption).foregroundStyle(.secondary)
                    default:
                        EmptyView()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14).background(RailTheme.card, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }
}

/// Local reminders: when confirmation opens (48 h before departure) and the day before at 14 h.
enum ConfirmationReminders {
    @MainActor static func update(_ tickets: [Ticket]) {
        let now = Date()
        var plans: [(id: String, date: Date, title: String, body: String)] = []
        for ticket in tickets {
            let twins = tickets.filter { $0.id != ticket.id && $0.trainNumber == ticket.trainNumber }
            guard let state = MaxConfirmation.state(for: ticket, now: now, related: twins) else { continue }
            switch state { case .open, .notYetOpen: break; default: continue }
            let w = MaxConfirmation.window(for: ticket.departureDate)
            let route = "\(ticket.trainNumber) \(ticket.origin) → \(ticket.destination)"
            let deadlineText = MaxConfirmation.describe(w.deadline, now: w.deadline.addingTimeInterval(-3600))
            let opening = w.opens  // 48 h before departure, as on MAX JEUNE
            let lastCall = w.deadline.addingTimeInterval(-3 * 3600)
            if opening > now {
                plans.append(("maxconfirm-open-" + ticket.id, opening, "Voyage MAX JEUNE à confirmer",
                              "Train \(route) du \(day(ticket.departureDate)) : la confirmation est ouverte, jusqu’à \(deadlineText)."))
            }
            if lastCall > now {
                plans.append(("maxconfirm-last-" + ticket.id, lastCall, "Dernier rappel MAX JEUNE",
                              "Confirme le train \(route) avant 17 h, sinon il sera annulé."))
            }
        }
        Task {
            let center = UNUserNotificationCenter.current()
            let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("maxconfirm-") }
            center.removePendingNotificationRequests(withIdentifiers: pending)
            guard !plans.isEmpty else { return }
            let allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard allowed else { return }
            let paris = MaxConfirmation.paris
            for plan in plans {
                let content = UNMutableNotificationContent()
                content.title = plan.title; content.body = plan.body; content.sound = .default
                var parts = paris.dateComponents([.year, .month, .day, .hour, .minute], from: plan.date)
                parts.timeZone = paris.timeZone
                let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
                try? await center.add(UNNotificationRequest(identifier: plan.id, content: content, trigger: trigger))
            }
        }
    }
}


extension RailStore {
    /// Live MAX JEUNE records for the same train, including copies hidden by deduplication.
    func maxTwins(of ticket: Ticket) -> [Ticket] {
        syncStore.currentTickets
            .filter { $0.providerID == "maxJeune" && $0.status != .removed && $0.status != .cancelled && $0.ticket.id != ticket.id
                && $0.ticket.trainNumber == ticket.trainNumber }
            .map(\.ticket)
    }
}


// MARK: - MAX JEUNE quota
/// MAX JEUNE allows at most six 0 € reservations held at the same time.
struct MaxQuotaRing: View {
    let count: Int
    static let limit = 6
    private var color: Color { count >= Self.limit ? .red : count == Self.limit - 1 ? .orange : .green }
    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().stroke(.white.opacity(0.15), lineWidth: 4)
                Circle().trim(from: 0, to: min(1, CGFloat(count) / CGFloat(Self.limit)))
                    .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.4), value: count)
                Text("\(count)").font(.subheadline.weight(.bold)).monospacedDigit()
            }.frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 0) {
                Text("MAX").font(.caption2.weight(.heavy))
                Text("\(count)/\(Self.limit)").font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Réservations MAX JEUNE : \(count) sur \(Self.limit)")
    }
}

extension RailStore {
    /// Upcoming MAX JEUNE 0 € bookings from the MAX account, cancelled ones excluded.
    var maxJeuneActiveReservations: Int {
        let now = Date().timeIntervalSince1970
        let active = syncStore.currentTickets.filter { record in
            let fare = record.ticket.fareName.uppercased()
            return record.providerID == "maxJeune" && record.status != .cancelled && record.status != .removed
                && fare.contains("MAX JEUNE") && !fare.contains("AVANTAGE")
                && record.ticket.departure > now
                && !record.ticket.fareConditions.contains("Annulation annoncée")
        }
        return Set(active.map { $0.reservationID + "|" + $0.itemID }).count
    }
}


/// White label used for the seat information on ticket cards.
struct SeatPill: View {
    let text: String
    var body: some View {
        Text(text).font(.caption2.weight(.medium)).foregroundStyle(.black)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 6))
    }
}


/// Train, class and seat attributes shown as labels, like the official app:
/// Voiture 18 · Salle haute · Place 877 · Club quatre · Couloir.
struct TicketSeatDetails: View {
    let ticket: Ticket
    var extraDescriptions: [String] = []
    private var trainTitle: String {
        let label = ticket.trainLabel.trimmingCharacters(in: .whitespaces)
        let brand = label.replacingOccurrences(of: ticket.trainNumber, with: "").trimmingCharacters(in: .whitespaces)
        return (brand.isEmpty ? "TRAIN" : brand.uppercased()) + " n°" + ticket.trainNumber
    }
    private var classText: String? {
        switch ticket.comfortClass.lowercased() {
        case "1", "1re classe", "1ère", "1ère classe", "first": return "1re classe"
        case "2", "2de classe", "2de", "second": return "2de classe"
        default:
            let lower = ticket.comfortClass.lowercased()
            if lower.contains("1") && lower.contains("classe") { return "1re classe" }
            if lower.contains("2") && lower.contains("classe") { return "2de classe" }
            return nil
        }
    }
    /// Extra seat attributes from the provider label, without coach and seat numbers.
    private static let knownLabels: [String: String] = {
        var map: [String: String] = [:]
        let pairs: [(String, String)] = [
            ("COULOIR", "Couloir"), ("ACOU", "Couloir"), ("AISLE", "Couloir"),
            ("FENETRE", "Fenêtre"), ("FENÊTRE", "Fenêtre"), ("AFEN", "Fenêtre"), ("WINDOW", "Fenêtre"),
            ("ISOLE", "Isolé"), ("AISO", "Isolé"),
            ("HAUT", "Salle haute"), ("HAUTE", "Salle haute"), ("UPPER", "Salle haute"), ("UPPER_DECK", "Salle haute"), ("SALLE HAUTE", "Salle haute"),
            ("BAS", "Salle basse"), ("BASSE", "Salle basse"), ("LOWER", "Salle basse"), ("LOWER_DECK", "Salle basse"), ("SALLE BASSE", "Salle basse"),
            ("CLUB4", "Club quatre"), ("CLUB_4", "Club quatre"), ("CLUB 4", "Club quatre"), ("CLUB QUATRE", "Club quatre"),
            ("CLUB_QUATRE", "Club quatre"), ("CLUB", "Club quatre"), ("CARRE", "Club quatre"), ("CARRÉ", "Club quatre"),
            ("SQUARE", "Club quatre"), ("ACQT", "Club quatre"), ("DUO", "Duo")
        ]
        for (code, label) in pairs { map[code] = label }
        return map
    }()
    private static func isUntranslatedCode(_ value: String) -> Bool {
        value.count >= 2 && value.count <= 5 && value == value.uppercased() && value.allSatisfy(\.isLetter)
    }
    /// Extra seat attributes from the provider labels, without coach and seat numbers.
    private var attributes: [String] {
        let extra: String = classText == nil ? ticket.comfortClass : ""
        let sources: [String] = [ticket.seatDescription] + extraDescriptions + [extra]
        var seen = Set<String>()
        var result: [String] = []
        for part in sources.joined(separator: ",").components(separatedBy: CharacterSet(charactersIn: ",·;")) {
            let value = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { continue }
            let lower = value.lowercased()
            if lower.hasPrefix("voiture") || lower.hasPrefix("place") || lower.contains("classe") { continue }
            let label: String
            if let mapped = Self.knownLabels[value.uppercased()] {
                label = mapped
            } else if Self.isUntranslatedCode(value) {
                continue
            } else {
                let spaced = value.replacingOccurrences(of: "_", with: " ").lowercased()
                label = spaced.prefix(1).uppercased() + spaced.dropFirst()
            }
            if seen.insert(label.lowercased()).inserted { result.append(label) }
        }
        return result
    }
    /// Card labels in the official order: Voiture, Salle, Place, then the rest.
    static func pills(for ticket: Ticket, extra: [String] = []) -> [String] {
        // SNCF Connect's placement label is the richest ("…, club 4, couloir");
        // merge it with the displayed copy, as SNCF Connect shows after a sync.
        let details = TicketSeatDetails(ticket: ticket, extraDescriptions: extra)
        let attributes = details.attributes
        if ticket.coach.isEmpty && ticket.seat.isEmpty { return ["Placement libre"] + attributes }
        var result: [String] = []
        if !ticket.coach.isEmpty { result.append("Voiture \(ticket.coach)") }
        result += attributes.filter { $0.hasPrefix("Salle") }
        if !ticket.seat.isEmpty { result.append("Place \(ticket.seat)") }
        // Same order as SNCF Connect: group (Club quatre, Duo) before position (Couloir, Fenêtre…).
        let rest = attributes.filter { !$0.hasPrefix("Salle") }
        let groups = ["Club quatre", "Duo"]
        result += rest.filter { groups.contains($0) } + rest.filter { !groups.contains($0) }
        return result
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(trainTitle).font(.subheadline.weight(.bold))
                if let classText { Text(classText).font(.caption).foregroundStyle(.secondary) }
            }
            FlowLayout(spacing: 8) {
                if ticket.coach.isEmpty && ticket.seat.isEmpty {
                    DetailPill(label: "Placement libre", value: nil)
                } else {
                    if !ticket.coach.isEmpty { DetailPill(label: "Voiture", value: ticket.coach) }
                    ForEach(attributes.filter { $0.hasPrefix("Salle") }, id: \.self) { DetailPill(label: $0, value: nil) }
                    if !ticket.seat.isEmpty { DetailPill(label: "Place", value: ticket.seat) }
                }
                ForEach(attributes.filter { !(($0.hasPrefix("Salle")) && !(ticket.coach.isEmpty && ticket.seat.isEmpty)) }, id: \.self) { DetailPill(label: $0, value: nil) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
    }
}

struct DetailPill: View {
    let label: String
    let value: String?
    var body: some View {
        HStack(spacing: 4) {
            Text(label)
            if let value { Text(value).fontWeight(.bold) }
        }
        .font(.subheadline)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Wraps its children onto several lines.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing; rowHeight = max(rowHeight, size.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + rowHeight)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing; rowHeight = max(rowHeight, size.height)
        }
    }
}


extension RailStore {
    /// Seat labels of the other account's copy of the same train (same departure).
    func seatDescriptionsOfTwins(of ticket: Ticket) -> [String] {
        syncStore.currentTickets
            .filter { $0.ticket.id != ticket.id && $0.status != .removed && $0.status != .cancelled
                && $0.ticket.trainNumber == ticket.trainNumber && abs($0.ticket.departure - ticket.departure) < 120 }
            .map(\.ticket.seatDescription)
            .filter { !$0.isEmpty }
    }
}


// MARK: - Boarding countdown
/// Boarding closes 2 min before departure (TGV INOUI, INTERCITÉS, TER) and 5 min on OUIGO.
struct BoardingCountdown: View {
    let ticket: Ticket
    private static let blue = Color(red: 0.20, green: 0.47, blue: 0.70)
    private static let red = Color(red: 0.80, green: 0.16, blue: 0.22)

    /// SNCF Connect rule: access to the train is guaranteed until 2 minutes before
    /// departure for TGV INOUI, INTERCITÉS and TER (and Renfe-SNCF); OUIGO closes
    /// 5 minutes before. Eurostar has its own check-in, so no banner.
    static func closingMinutes(for ticket: Ticket) -> Int? {
        let label = (ticket.trainLabel + " " + ticket.fareName).uppercased()
        if label.contains("EUROSTAR") { return nil }
        if label.contains("OUIGO") { return 5 }
        return 2
    }
    /// Shown only within 72 h of departure (otherwise it must take no room).
    static func isVisible(for ticket: Ticket, now: Date = Date()) -> Bool {
        guard closingMinutes(for: ticket) != nil else { return false }
        let left = ticket.departureDate.timeIntervalSince(now)
        return left > 0 && left <= 72 * 3600
    }
    private static func remaining(_ seconds: Int) -> String {
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        if h > 0 { return String(format: "%d h %02d min %02d s", h, m, s) }
        if m > 0 { return String(format: "%d min %02d s", m, s) }
        return "\(s) s"
    }
    var body: some View {
        if let minutes = Self.closingMinutes(for: ticket) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let now = context.date
                let departure = ticket.departureDate
                let closing = departure.addingTimeInterval(-Double(minutes) * 60)
                if departure > now && departure.timeIntervalSince(now) <= 72 * 3600 {
                    let open = now < closing
                    // Last 5 minutes before boarding closes: red and blinking.
                    let urgent = open && closing.timeIntervalSince(now) <= 5 * 60
                    let blinkOn = Int(now.timeIntervalSince1970) % 2 == 0
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(hour(departure)).fontWeight(.bold).monospacedDigit()
                            Text("Départ de").opacity(0.9)
                            Text(ticket.origin).fontWeight(.bold)
                        }.font(.subheadline)
                        if urgent {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text("Dépêche-toi : l’embarquement ferme bientôt").fontWeight(.bold)
                            }.font(.caption)
                            HStack(spacing: 6) {
                                Image(systemName: "timer")
                                Text("Fin de l’embarquement dans")
                                Text(Self.remaining(Int(closing.timeIntervalSince(now).rounded(.down))))
                                    .font(.title3.weight(.heavy)).monospacedDigit()
                            }.font(.caption)
                        } else if open {
                            Text("Embarquement jusqu’à \(minutes) minutes avant le départ.").font(.caption)
                            HStack(spacing: 6) {
                                Image(systemName: "timer")
                                Text("Fin de l’embarquement dans")
                                Text(Self.remaining(Int(closing.timeIntervalSince(now).rounded(.down))))
                                    .fontWeight(.bold).monospacedDigit()
                            }.font(.caption)
                        } else {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.octagon.fill")
                                Text("Fin de l’embarquement").fontWeight(.bold)
                            }.font(.subheadline)
                            Text("Départ dans \(Self.remaining(Int(departure.timeIntervalSince(now).rounded(.down)))). L’accès au train est fermé.")
                                .font(.caption).monospacedDigit()
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background((open && !urgent) ? Self.blue : Self.red, in: RoundedRectangle(cornerRadius: 12))
                    .opacity(urgent && !blinkOn ? 0.45 : 1)
                    .animation(.easeInOut(duration: 0.45), value: blinkOn)
                    .animation(.easeInOut(duration: 0.3), value: open)
                }
            }
        }
    }
}


/// Index range of the stops between the ticket's origin and destination.
/// Falls back to the whole line when a station name cannot be matched.
func travelledRange(_ names: [String], origin: String, destination: String) -> ClosedRange<Int> {
    guard !names.isEmpty else { return 0...0 }
    func key(_ value: String) -> String {
        value.searchKey.replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "gare de ", with: "").replacingOccurrences(of: "gare ", with: "")
            .split(separator: " ").joined(separator: " ")
    }
    func matches(_ a: String, _ b: String) -> Bool {
        let x = key(a), y = key(b)
        return x == y || x.contains(y) || y.contains(x)
    }
    let start = names.firstIndex { matches($0, origin) } ?? 0
    let end = names.lastIndex { matches($0, destination) } ?? names.count - 1
    return start <= end ? start...end : 0...(names.count - 1)
}


/// Stops of the ticket's train, Trayn style in gold: timeline, departure time,
/// stop duration and platform ("Voie") read live from each station's board.
struct TicketStopsTimeline: View {
    let schedule: TrainSchedule
    let ticket: Ticket
    @State private var platforms: [String: String] = [:]
    @State private var delays: [String: (arr: Double, dep: Double)] = [:]
    private let accent = Color(red: 0.95, green: 0.82, blue: 0.52)
    var body: some View {
        let stops = schedule.stops
        let range = travelledRange(stops.map(\.name), origin: ticket.origin, destination: ticket.destination)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Arrêts").font(.headline)
                Spacer()
                Text("Arrivée").frame(width: 52)
                Text("Départ").frame(width: 52)
            }.font(.caption).foregroundStyle(.secondary).padding(.bottom, 12)
            ForEach(Array(stops.enumerated()), id: \.offset) { index, stop in
                let arrival = railISODate(stop.arrivalTime), departure = railISODate(stop.departureTime)
                let isEnd = index == 0 || index == stops.count - 1
                let endpoint = index == range.lowerBound || index == range.upperBound
                HStack(alignment: .top, spacing: 12) {
                    StopTimelineMark(first: index == 0, last: index == stops.count - 1,
                                     endpoint: isEnd || endpoint, next: false, passed: true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(stop.name).font(.subheadline.weight(isEnd || endpoint ? .semibold : .regular))
                        if let voie = platforms[stop.code] {
                            Label("Voie " + voie, systemImage: "figure.walk")
                                .font(.caption.weight(.semibold)).foregroundStyle(accent)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 7))
                        }
                    }
                    Spacer(minLength: 8)
                    let late = delays[stop.name.searchKey]
                    Group {
                        timeCell(arrival, late?.arr ?? 0)
                        timeCell(departure, late?.dep ?? 0)
                    }
                    .font(.subheadline.weight(isEnd || endpoint ? .semibold : .regular)).monospacedDigit()
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 58, alignment: .top)
                .opacity(range.contains(index) ? 1 : 0.35)
            }
        }
        .padding(16)
        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
        .task(id: ticket.id) {
            if stops.indices.contains(range.lowerBound), stops.indices.contains(range.upperBound) {
                TrainCompositionStore.updateStations(train: ticket.trainNumber, departure: ticket.departureDate,
                                                     origin: stops[range.lowerBound].code, destination: stops[range.upperBound].code)
            }
            async let live = Self.loadDelays(train: ticket.trainNumber, date: ticket.departureDate)
            platforms = await Self.loadPlatforms(train: ticket.trainNumber, date: ticket.departureDate, codes: stops.map(\.code))
            delays = await live
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                delays = await Self.loadDelays(train: ticket.trainNumber, date: ticket.departureDate)
            }
        }
    }
    @ViewBuilder private func timeCell(_ date: Date?, _ late: Double) -> some View {
        if let date, late >= 1 {
            VStack(spacing: 1) {
                Text(hour(date.addingTimeInterval(late * 60))).foregroundStyle(.orange)
                Text(hour(date)).font(.caption2).strikethrough().foregroundStyle(.secondary)
            }.frame(width: 52)
        } else {
            Text(date.map(hour) ?? "—").frame(width: 52)
        }
    }
    /// Arrival and departure delays per stop (minutes), from SNCF's real-time feed.
    static func loadDelays(train: String, date: Date) async -> [String: (arr: Double, dep: Double)] {
        guard let live = try? await LiveRailService.trainDisruptions(number: train, date: date) else { return [:] }
        var result: [String: (arr: Double, dep: Double)] = [:]
        for event in live.disruptions {
            for stop in event.impactedStops ?? [] {
                let key = stop.label.searchKey
                let old = result[key] ?? (0, 0)
                result[key] = (max(old.arr, stop.arrivalDelayMin ?? 0), max(old.dep, stop.departureDelayMin ?? 0))
            }
        }
        return result
    }
    private func hour(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.locale = Locale(identifier: "fr_FR")
        style.timeZone = TimeZone(identifier: "Europe/Paris") ?? .current
        return date.formatted(style)
    }
    static func loadPlatforms(train: String, date: Date, codes: [String]) async -> [String: String] {
        await withTaskGroup(of: (String, String?).self) { group in
            for code in Set(codes) where !code.isEmpty {
                group.addTask {
                    guard let board = try? await LiveRailService.board(stationCode: code, date: date) else { return (code, nil) }
                    return (code, board.trains.first { $0.trainNo == train && $0.voie?.value.isEmpty == false }?.voie?.value)
                }
            }
            var result: [String: String] = [:]
            for await (code, voie) in group { if let voie { result[code] = voie } }
            return result
        }
    }
}

// MARK: - Train composition (SNCF Connect "Voir + de détails")

struct TrainComposition: Decodable {
    struct Info: Decodable { let description: String? }
    struct Header: Decodable {
        struct Icon: Decodable { let iconName: String? }
        let iconId: Icon?
        let label: String?
    }
    struct Car: Decodable {
        let number: String?
        let genericCarType: String?
        let numberLabelPositionInCm: Double?
    }
    struct Vehicle: Decodable {
        let pictureUrl: String?
        let cars: [Car]?
        let lengthInCm: Double?
    }
    let vehiclesInformationHeader: Header?
    let departurePositionInformation: Info?
    let arrivalPositionInformation: Info?
    let vehiclesComposition: [Vehicle]?
    let vehiclesCompositionLabel: String?
}

enum TrainCompositionStore {
    struct Request { let train, date: String; let origin, destination: String? }
    private static let keysKey = "ollivrail.compositionKeys"
    private static let dataKey = "ollivrail.compositions"

    /// UIC code of a station object (e.g. 87722025), wherever the payload puts it.
    static func uic(in value: Any?, depth: Int = 0) -> String? {
        guard depth < 4 else { return nil }
        if let dict = value as? [String: Any] {
            for (k, v) in dict where k.lowercased().contains("uic") {
                let t = (v as? String) ?? (v as? NSNumber)?.stringValue ?? ""
                if t.range(of: #"^\d{7,8}$"#, options: .regularExpression) != nil { return t.count == 7 ? "0" + t : t }
            }
            for v in dict.values { if let found = uic(in: v, depth: depth + 1) { return found } }
        } else if let t = value as? String, t.range(of: #"^8[57]\d{6}$"#, options: .regularExpression) != nil {
            return t
        }
        return nil
    }
    static func saveKeys(train: String, departure: Date, origin: String?, destination: String?) {
        var all = UserDefaults.standard.dictionary(forKey: keysKey) as? [String: [String: String]] ?? [:]
        var entry = ["train": train, "date": railServiceDate(departure), "departure": String(departure.timeIntervalSince1970)]
        if let origin { entry["origin"] = origin }
        if let destination { entry["destination"] = destination }
        all[train + "|" + entry["date"]!] = entry
        all = all.filter { (Double($0.value["departure"] ?? "") ?? 0) > Date().timeIntervalSince1970 - 2 * 86_400 }
        UserDefaults.standard.set(all, forKey: keysKey)
    }
    /// Upcoming trains (next 10 days) without a recent composition.
    static func pendingRequests() -> [Request] {
        let keys = UserDefaults.standard.dictionary(forKey: keysKey) as? [String: [String: String]] ?? [:]
        let stored = UserDefaults.standard.dictionary(forKey: dataKey) as? [String: [String: Any]] ?? [:]
        let now = Date().timeIntervalSince1970
        return keys.values.compactMap { e -> Request? in
            guard let train = e["train"], let date = e["date"], let dep = Double(e["departure"] ?? ""),
                  dep > now - 3 * 3600, dep < now + 10 * 86_400 else { return nil }
            if let saved = stored[train + "|" + date]?["at"] as? Double, now - saved < maxAge(departure: dep, now: now) { return nil }
            return Request(train: train, date: date, origin: e["origin"], destination: e["destination"])
        }.sorted { $0.date < $1.date }.prefix(8).map { $0 }
    }
    /// SNCF fixes the direction of the rame on the day of travel: refresh
    /// every 15 min close to departure, hourly that day, every 6 h before.
    static func maxAge(departure: Double, now: Double = Date().timeIntervalSince1970) -> Double {
        let until = departure - now
        if until < 6 * 3600 { return 15 * 60 }
        if until < 24 * 3600 { return 3600 }
        return 6 * 3600
    }
    static func isStale(train: String, departure: Date) -> Bool {
        let all = UserDefaults.standard.dictionary(forKey: dataKey) as? [String: [String: Any]] ?? [:]
        guard let at = all[train + "|" + railServiceDate(departure)]?["at"] as? Double else { return true }
        return Date().timeIntervalSince1970 - at > maxAge(departure: departure.timeIntervalSince1970)
    }
    /// Where the traveller's coach is in the train, in the direction of travel.
    static func coachPosition(train: String, departure: Date, coach: String) -> String? {
        let wanted = Int(coach.filter(\.isNumber))
        guard let wanted, let c = composition(train: train, departure: departure),
              let vehicles = c.vehiclesComposition, !vehicles.isEmpty else { return nil }
        var offset = 0.0, total = 0.0, mine: Double?
        for vehicle in vehicles {
            let length = max(vehicle.lengthInCm ?? 0, 1)
            if mine == nil, let car = vehicle.cars?.first(where: { Int($0.number ?? "") == wanted }),
               let x = car.numberLabelPositionInCm { mine = offset + x }
            offset += length
        }
        total = offset
        guard let mine, total > 1 else { return nil }
        var fraction = mine / total   // 0 = left of SNCF's picture
        let icon = c.vehiclesInformationHeader?.iconId?.iconName?.lowercased() ?? ""
        if icon.contains("right") { fraction = 1 - fraction }   // head on the right
        if fraction < 0.34 { return "en tête" }
        if fraction > 0.66 { return "en queue" }
        return "au milieu"
    }
    static func saveKeysIfMissing(train: String, departure: Date) {
        let all = UserDefaults.standard.dictionary(forKey: keysKey) as? [String: [String: String]] ?? [:]
        guard all[train + "|" + railServiceDate(departure)] == nil else { return }
        saveKeys(train: train, departure: departure, origin: nil, destination: nil)
    }
    /// Station codes of the timetable, when they are UIC codes (8 digits).
    static func updateStations(train: String, departure: Date, origin: String, destination: String) {
        guard origin.range(of: #"^\d{8}$"#, options: .regularExpression) != nil,
              destination.range(of: #"^\d{8}$"#, options: .regularExpression) != nil else { return }
        var all = UserDefaults.standard.dictionary(forKey: keysKey) as? [String: [String: String]] ?? [:]
        let key = train + "|" + railServiceDate(departure)
        var entry = all[key] ?? ["train": train, "date": railServiceDate(departure), "departure": String(departure.timeIntervalSince1970)]
        guard entry["origin"] == nil || entry["destination"] == nil else { return }
        entry["origin"] = origin; entry["destination"] = destination
        all[key] = entry
        UserDefaults.standard.set(all, forKey: keysKey)
    }
    @discardableResult
    static func save(response: Data, train: String, date: String) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let composition = root["composition"],
              let data = try? JSONSerialization.data(withJSONObject: composition),
              (try? JSONDecoder().decode(TrainComposition.self, from: data))?.vehiclesComposition?.isEmpty == false else { return false }
        var all = UserDefaults.standard.dictionary(forKey: dataKey) as? [String: [String: Any]] ?? [:]
        all[train + "|" + date] = ["at": Date().timeIntervalSince1970, "json": data]
        if all.count > 40 { all = Dictionary(uniqueKeysWithValues: all.sorted { ($0.value["at"] as? Double ?? 0) > ($1.value["at"] as? Double ?? 0) }.prefix(30).map { ($0.key, $0.value) }) }
        UserDefaults.standard.set(all, forKey: dataKey)
        NotificationCenter.default.post(name: .trainCompositionUpdated, object: nil)
        return true
    }
    static func composition(train: String, departure: Date) -> TrainComposition? {
        let all = UserDefaults.standard.dictionary(forKey: dataKey) as? [String: [String: Any]] ?? [:]
        guard let data = all[train + "|" + railServiceDate(departure)]?["json"] as? Data else { return nil }
        return try? JSONDecoder().decode(TrainComposition.self, from: data)
    }
    /// On-board services and special coaches (bar, bikes, accessible seats)
    /// read loosely from SNCF's composition, whatever its exact shape.
    static func extras(train: String, departure: Date) -> (services: [String], coaches: [String]) {
        let all = UserDefaults.standard.dictionary(forKey: dataKey) as? [String: [String: Any]] ?? [:]
        guard let data = all[train + "|" + railServiceDate(departure)]?["json"] as? Data,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ([], []) }
        var services: [String] = []
        func collect(_ v: Any?) {
            if let d = v as? [String: Any] {
                for key in ["label", "accessibilityLabel", "title", "description"] {
                    if let t = d[key] as? String, !t.isEmpty, t.count < 60, !services.contains(t) { services.append(t); break }
                }
                for (k, x) in d where !["label", "accessibilityLabel", "title", "description"].contains(k) { collect(x) }
            } else if let a = v as? [Any] { a.forEach(collect) }
            else if let t = v as? String, !t.isEmpty, t.count < 60, !services.contains(t) { services.append(t) }
        }
        collect(root["onBoardServices"])
        services = services
            .map { $0.replacingOccurrences(of: ": UNKNOWN", with: "") }
            .filter { s in
                let l = s.lowercased()
                return !s.hasPrefix("http") && s.range(of: "^[A-Za-z_]+$", options: .regularExpression) == nil
                    && !l.hasPrefix("services à bord") && l != "services" && !l.contains("unknown")
            }
        var coaches: [String] = []
        for vehicle in (root["vehiclesComposition"] as? [[String: Any]]) ?? [] {
            for car in (vehicle["cars"] as? [[String: Any]]) ?? [] {
                let text = ((car["genericCarType"] as? String ?? "") + " " + (car["accessibilityLabel"] as? String ?? "")).lowercased()
                let number = (car["number"] as? String).map { String(Int($0) ?? 0) } ?? ""
                guard !number.isEmpty, number != "0" else { continue }
                if text.contains("bar") || text.contains("restau") { coaches.append("Voiture-bar : voiture \(number)") }
                if text.contains("velo") || text.contains("vélo") || text.contains("bike") { coaches.append("Espace vélos : voiture \(number)") }
                if text.contains("pmr") || text.contains("fauteuil") || text.contains("wheelchair") { coaches.append("Places fauteuil : voiture \(number)") }
            }
        }
        return (services, Array(NSOrderedSet(array: coaches)) as? [String] ?? coaches)
    }
}

extension Notification.Name { static let trainCompositionUpdated = Notification.Name("ollivrail.trainCompositionUpdated") }

/// Rame picture with car numbers, like SNCF Connect; the traveller's coach in gold.
struct TrainCompositionCard: View {
    let ticket: Ticket
    @EnvironmentObject var store: RailStore
    @State private var composition: TrainComposition?
    private let accent = Color(red: 0.95, green: 0.82, blue: 0.52)
    private var myCoach: String {
        let digits = ticket.coach.filter(\.isNumber)
        return digits.isEmpty ? "" : String(Int(digits) ?? 0)
    }
    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if let composition, let vehicles = composition.vehiclesComposition, !vehicles.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(composition.vehiclesInformationHeader?.label ?? "Sens de circulation",
                              systemImage: directionSymbol(composition)).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                    }
                    ScrollViewReader { _ in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(vehicles.enumerated()), id: \.offset) { _, vehicle in
                                    if vehicle.pictureUrl != nil || (vehicle.cars ?? []).contains(where: { $0.number != nil }) {
                                        vehicleView(vehicle)
                                    }
                                }
                            }
                        }
                        .defaultScrollAnchor(UnitPoint(x: myCoachFraction(vehicles), y: 0.5))
                    }
                    if let label = composition.vehiclesCompositionLabel {
                        Text(label).font(.footnote.weight(.semibold))
                    }
                    let extras = TrainCompositionStore.extras(train: ticket.trainNumber, departure: ticket.departureDate)
                    if !extras.coaches.isEmpty || !extras.services.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(extras.coaches, id: \.self) { line in
                                Label(line, systemImage: line.hasPrefix("Voiture-bar") ? "cup.and.saucer.fill"
                                      : line.hasPrefix("Espace vélos") ? "bicycle" : "figure.roll")
                                    .font(.caption)
                            }
                            if !extras.services.isEmpty {
                                Text("À bord : " + extras.services.prefix(6).joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        if let dep = composition.departurePositionInformation?.description, !dep.isEmpty {
                            positionPill("Départ", dep)
                        }
                        if let arr = composition.arrivalPositionInformation?.description, !arr.isEmpty {
                            positionPill("Arrivée", arr)
                        }
                    }
                }
                .padding(16)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .onAppear {
            composition = TrainCompositionStore.composition(train: ticket.trainNumber, departure: ticket.departureDate)
            guard composition == nil || TrainCompositionStore.isStale(train: ticket.trainNumber, departure: ticket.departureDate),
                  ticket.arrivalDate > Date().addingTimeInterval(-3600) else { return }
            TrainCompositionStore.saveKeysIfMissing(train: ticket.trainNumber, departure: ticket.departureDate)
            // Ask SNCF Connect (signed-in official page) for this train's composition.
            let session = store.accountSync.session(for: .sncfConnect)
            Task {
                if !session.isPresented && !session.loading { session.refresh(inBackground: true) }
                await session.loadCompositions()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .trainCompositionUpdated)) { _ in
            composition = TrainCompositionStore.composition(train: ticket.trainNumber, departure: ticket.departureDate)
        }
    }
    /// Arrow given by SNCF Connect itself (double_arrow_left / _right).
    private func directionSymbol(_ composition: TrainComposition) -> String {
        let icon = composition.vehiclesInformationHeader?.iconId?.iconName?.lowercased() ?? ""
        return icon.contains("right") ? "chevron.right.2" : "chevron.left.2"
    }
    static func pictureURL(_ raw: String?) -> URL? {
        guard var raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw.hasPrefix("//") { raw = "https:" + raw }
        if raw.hasPrefix("/") { raw = "https://www.sncf-connect.com" + raw }
        if let url = URL(string: raw) { return url }
        return URL(string: raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw)
    }
    private func positionPill(_ title: String, _ value: String) -> some View {
        Label(title + " · " + value, systemImage: "figure.walk")
            .font(.caption.weight(.semibold)).foregroundStyle(accent)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 7))
    }
    /// Where my coach sits along the whole composition (0…1), to open the picture on it.
    private func myCoachFraction(_ vehicles: [TrainComposition.Vehicle]) -> CGFloat {
        let total = vehicles.reduce(0) { $0 + max($1.lengthInCm ?? 0, 1) }
        var offset = 0.0
        for vehicle in vehicles {
            let length = max(vehicle.lengthInCm ?? 0, 1)
            if let car = vehicle.cars?.first(where: { String(Int($0.number ?? "") ?? -1) == myCoach }),
               let x = car.numberLabelPositionInCm {
                return CGFloat((offset + x) / max(total, 1))
            }
            offset += length
        }
        return 0
    }
    @ViewBuilder private func vehicleView(_ vehicle: TrainComposition.Vehicle) -> some View {
        let length = max(vehicle.lengthInCm ?? 20_000, 1)
        let cars = (vehicle.cars ?? []).filter { $0.number != nil && $0.numberLabelPositionInCm != nil }
        if let url = Self.pictureURL(vehicle.pictureUrl) {
            OfflineImage(url: url) { image in
                image.resizable().aspectRatio(contentMode: .fit)
                    .frame(height: 74)
                    .overlay(alignment: .topLeading) {
                        GeometryReader { geo in
                            ForEach(Array(cars.enumerated()), id: \.offset) { _, car in
                                carBadge(car).position(x: CGFloat(car.numberLabelPositionInCm! / length) * geo.size.width, y: -18)
                            }
                        }
                    }
                    .padding(.top, 34)
            } placeholder: {
                RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)).frame(width: 300, height: 74).padding(.top, 34)
            } failure: {
                Text("Image indisponible").font(.caption2).foregroundStyle(.secondary).frame(height: 74)
            }
        } else if !cars.isEmpty {
            HStack(spacing: 6) { ForEach(Array(cars.enumerated()), id: \.offset) { _, car in carBadge(car) } }
        }
    }
    private func carBadge(_ car: TrainComposition.Car) -> some View {
        let number = car.number ?? ""
        let mine = String(Int(number) ?? -1) == myCoach
        return Text(number)
            .font(.caption.weight(.bold)).monospacedDigit()
            .foregroundStyle(mine ? .black : .primary)
            .frame(width: 28, height: 28)
            .background(Circle().fill(mine ? accent : Color.white.opacity(0.12)))
            .overlay(Circle().stroke(mine ? accent : Color.white.opacity(0.3), lineWidth: 1))
    }
}


// MARK: - Billet plein écran (portique)

/// White full-screen code for station gates: maximum brightness and no
/// screen lock while it is shown, previous settings restored afterwards.
struct TicketScanView: View {
    let ticket: Ticket
    let image: UIImage
    @Environment(\.dismiss) private var dismiss
    @State private var savedBrightness: CGFloat?
    @State private var savedIdle = false
    var body: some View {
        ZStack {
            Color.white.ignoresSafeArea()
            VStack(spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ticket.trainLabel.isEmpty ? "Train \(ticket.trainNumber)" : ticket.trainLabel)
                            .font(.headline.weight(.bold))
                        Text("\(ticket.origin) → \(ticket.destination)").font(.caption).opacity(0.6).lineLimit(1)
                    }
                    Spacer()
                    Button("Fermer") { dismiss() }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.black.opacity(0.07), in: Capsule())
                }
                Spacer(minLength: 0)
                Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                    .codeGuarded()
                    .frame(maxWidth: 420).padding(8)
                Spacer(minLength: 0)
                HStack(spacing: 28) {
                    stat("Départ", hour(ticket.departureDate))
                    stat("Voiture", ticket.coach.isEmpty ? "—" : ticket.coach)
                    stat("Place", ticket.seat.isEmpty ? "—" : ticket.seat)
                }
                if !ticket.passenger.isEmpty {
                    Text(ticket.passenger).font(.subheadline.weight(.semibold)).opacity(0.7)
                }
            }
            .foregroundStyle(.black)
            .padding(20)
        }
        .onAppear {
            savedBrightness = UIScreen.main.brightness
            savedIdle = UIApplication.shared.isIdleTimerDisabled
            UIScreen.main.brightness = 1
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            if let savedBrightness { UIScreen.main.brightness = savedBrightness }
            UIApplication.shared.isIdleTimerDisabled = savedIdle
        }
        .statusBarHidden()
    }
    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(title).font(.caption.weight(.semibold)).opacity(0.5)
            Text(value).font(.title3.weight(.bold)).monospacedDigit()
        }
    }
}


// MARK: - Voie et retard sur la carte du billet

/// For a train leaving within 3 hours (or under way): platform and delay,
/// refreshed every minute, last values kept on the iPhone for offline use.
struct TicketLiveLine: View {
    let ticket: Ticket
    @State private var platform: String?
    @State private var delay: Int?
    @State private var cancelled = false
    private struct Saved: Codable { var platform: String?; var delay: Int?; var cancelled: Bool }
    private var key: String { "ollivrail.liveLine." + ticket.id }
    static func isActive(_ ticket: Ticket) -> Bool {
        let now = Date().timeIntervalSince1970
        return ticket.arrival >= now && ticket.departure <= now + 3 * 3600
    }
    private var active: Bool { Self.isActive(ticket) }
    var body: some View {
        Group {
            if platform == nil && delay == nil && !cancelled {
                Label("Voie et retard en cours de chargement…", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    if cancelled {
                        Label("Train supprimé", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    } else {
                        if let platform {
                            Text("Voie \(platform)").font(.caption.weight(.bold))
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .background(Color(red: 0.90, green: 0.76, blue: 0.48).opacity(0.18), in: Capsule())
                                .foregroundStyle(Color(red: 0.90, green: 0.76, blue: 0.48))
                        }
                        if let delay, delay > 0 {
                            Label("+\(delay) min", systemImage: "clock.badge.exclamationmark").foregroundStyle(.orange)
                        } else if delay != nil {
                            Label("À l’heure", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption.weight(.semibold))
            }
        }
        .task(id: ticket.id) {
            guard active else { return }
            if let data = UserDefaults.standard.data(forKey: key), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
                platform = saved.platform; delay = saved.delay; cancelled = saved.cancelled
            }
            while !Task.isCancelled && active {
                let state = await TrainLiveActivityManager.liveState(for: ticket)
                let departed = Date() >= state.realDeparture
                platform = state.platform ?? platform
                delay = departed ? state.delayMinutes : max(state.departureDelayMinutes, 0)
                cancelled = state.cancelled
                UserDefaults.standard.set(try? JSONEncoder().encode(Saved(platform: platform, delay: delay, cancelled: cancelled)), forKey: key)
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }
}


// MARK: - Partager le trajet · Gare d'arrivée

/// Live tracking link to send to someone, and the arrival station's page with
/// where the traveller's coach stops (head or tail of the train).
struct TripExtrasCard: View {
    let ticket: Ticket
    @State private var shareItem: ShareItem?
    @State private var sharing = false
    @State private var shareError = false
    @State private var stationPage: URL?
    private struct ShareItem: Identifiable { let id = UUID(); let text: String }
    @State private var messageItem: ShareItem?
    @State private var wakeOn = false
    @State private var preparingMessage = false
    @State private var copied = false
    @State private var g30Done = false
    @State private var g30Dossier = false
    @State private var sharedTrips = Set(UserDefaults.standard.stringArray(forKey: "nextstop.sharedTrips") ?? [])

    private var dayText: String {
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.timeZone = TimeZone(identifier: "Europe/Paris")
        f.dateFormat = "d MMMM yyyy"; return f.string(from: ticket.departureDate)
    }
    private var isG30Train: Bool { ticket.trainLabel.range(of: "inoui|intercit", options: [.regularExpression, .caseInsensitive]) != nil }
    /// Arrival delay of 30 min or more, once the train has arrived.
    private var g30Delay: Int? {
        guard let entry = DelayHistory.entry(for: ticket), !entry.cancelled, entry.arrivalDelay >= 30,
              Date().timeIntervalSince1970 > ticket.arrival + Double(entry.arrivalDelay) * 60 else { return nil }
        return entry.arrivalDelay
    }
    private var arrivalMessageWindow: Bool {
        let now = Date().timeIntervalSince1970
        return now > ticket.departure - 2 * 3600 && now < ticket.arrival + 30 * 60
    }
    /// « J'arrive à … » with the live arrival time and platform, plus the tracking link.
    private func prepareArrivalMessage() async {
        preparingMessage = true
        defer { preparingMessage = false }
        let live = await TrainLiveActivityManager.liveState(for: ticket)
        let arrival = Date(timeIntervalSince1970: ticket.arrival).addingTimeInterval(Double(live.delayMinutes) * 60)
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH'h'mm"
        var text = "J’arrive à \(ticket.destination) à \(f.string(from: arrival))"
        if let voie = live.arrivalPlatform { text += ", voie \(voie)" }
        if live.delayMinutes > 0 { text += " (\(live.delayMinutes) min de retard)" }
        text += "."
        if !ticket.coach.isEmpty { text += " Je suis en voiture \(ticket.coach)." }
        if let link = await OllivRailServer.shareLink(tripID: ticket.id) { text += " Suivi en direct : " + link.absoluteString }
        messageItem = ShareItem(text: text)
    }

    private var position: String? {
        TrainCompositionStore.coachPosition(train: ticket.trainNumber, departure: ticket.departureDate, coach: ticket.coach)
    }
    private var positionHint: String? {
        guard let position, !ticket.coach.isEmpty else { return nil }
        switch position {
        case "en tête": return "Voiture \(ticket.coach) en tête : à l’arrivée, vous serez à l’avant du train, côté butoir en gare terminus."
        case "en queue": return "Voiture \(ticket.coach) en queue : à l’arrivée, vous serez à l’arrière du train, côté entrée du quai."
        default: return "Voiture \(ticket.coach) au milieu du train."
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            if ticket.arrivalDate > Date() {
                Button {
                    sharing = true
                    Task {
                        let link = await OllivRailServer.shareLink(tripID: ticket.id)
                        sharing = false
                        if let link {
                            shareItem = ShareItem(text: "Suis mon trajet en direct (\(ticket.origin) → \(ticket.destination)) : \(link.absoluteString) — le suivi s’arrête tout seul à mon arrivée.")
                            sharedTrips.insert(ticket.id)
                            UserDefaults.standard.set(Array(sharedTrips), forKey: "nextstop.sharedTrips")
                        } else { shareError = true }
                    }
                } label: {
                    row("Partager mon trajet en direct", "location.fill.viewfinder", busy: sharing)
                }.buttonStyle(.plain).disabled(sharing)
                if sharedTrips.contains(ticket.id) {
                    Button {
                        Task {
                            if await OllivRailServer.stopShare(tripID: ticket.id) {
                                sharedTrips.remove(ticket.id)
                                UserDefaults.standard.set(Array(sharedTrips), forKey: "nextstop.sharedTrips")
                            }
                        }
                    } label: { row("Arrêter le partage maintenant", "location.slash", busy: false) }
                    .buttonStyle(.plain)
                }
            }
            if let delay = g30Delay {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Retard de \(delay) min à l’arrivée", systemImage: "eurosign.circle.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                    Text(isG30Train ? "Ce retard ouvre droit à la Garantie G30 : demandez-la dans SNCF Connect, rubrique Mes voyages."
                                    : "Vérifiez si ce retard ouvre droit à une compensation dans SNCF Connect, rubrique Mes voyages.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle(isOn: Binding(get: { g30Done }, set: { g30Done = $0; TripSummary.setG30Done(ticket.id, $0) })) {
                        Text("Demande faite (plus de rappels)").font(.caption)
                    }
                    Button { g30Dossier = true } label: {
                        Label("Préparer mon dossier G30", systemImage: "doc.text.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).tint(.orange).font(.subheadline.weight(.semibold))
                    .sheet(isPresented: $g30Dossier) { G30DossierView(ticket: ticket, delay: delay) }
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = "Train \(ticket.trainNumber) du \(dayText) · \(ticket.origin) → \(ticket.destination) · retard constaté à l’arrivée : \(delay) min"
                            copied = true
                        } label: { Label(copied ? "Copié" : "Copier les infos", systemImage: copied ? "checkmark" : "doc.on.doc") }
                            .buttonStyle(.bordered)
                        Button { stationPage = URL(string: "https://www.sncf-connect.com/app/trips") } label: {
                            Label("Faire la demande", systemImage: "arrow.up.right")
                        }.buttonStyle(.borderedProminent).tint(.orange)
                    }.font(.caption.weight(.semibold))
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 18))
                .onAppear { g30Done = TripSummary.isG30Done(ticket.id) }
            }
            if ticket.departureDate > Date().addingTimeInterval(-3600) {
                Button {
                    let q = ("Gare " + ticket.origin).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
                    if let url = URL(string: "maps://?q=" + q) { UIApplication.shared.open(url) }
                } label: {
                    row("Plan de la gare de départ", "map", busy: false)
                }.buttonStyle(.plain)
            }
            if arrivalMessageWindow && ticket.arrivalDate > Date() {
                Button {
                    Task {
                        if wakeOn { await WakeAlarm.disable(); wakeOn = false }
                        else { wakeOn = await WakeAlarm.enable(for: ticket) }
                    }
                } label: {
                    HStack {
                        Label(wakeOn ? "Réveil activé · \(WakeAlarm.minutesBefore) min avant l’arrivée" : "Me réveiller avant mon arrêt",
                              systemImage: wakeOn ? "alarm.fill" : "alarm")
                        Spacer()
                        Image(systemName: wakeOn ? "checkmark.circle.fill" : "plus.circle").foregroundStyle(wakeOn ? .green : .secondary)
                    }.font(.subheadline).padding(16)
                        .background(RailTheme.card, in: Capsule())
                        .overlay(Capsule().stroke(wakeOn ? Color.green.opacity(0.5) : .white.opacity(0.15)))
                        .foregroundStyle(RailTheme.ink)
                }.buttonStyle(.plain)
                .onAppear { wakeOn = WakeAlarm.isOn(for: ticket) }
            }
            if arrivalMessageWindow {
                Button { Task { await prepareArrivalMessage() } } label: {
                    row("Prévenir de mon arrivée", "message.fill", busy: preparingMessage)
                }.buttonStyle(.plain).disabled(preparingMessage)
            }
            Button {
                let station = Station(id: "", name: ticket.destination, latitude: 0, longitude: 0)
                stationPage = garesEtConnexionsURL(for: station).deletingLastPathComponent()
            } label: {
                row("Gare d’arrivée : services et plan", "map", busy: false)
            }.buttonStyle(.plain)
            if let average = DelayHistory.average(train: ticket.trainNumber) {
                Label(average.minutes <= 1 ? "Ce train est en général à l’heure (\(average.count) trajets)."
                                           : "En moyenne, ce train arrive avec \(average.minutes) min de retard (\(average.count) trajets).",
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
            }
            if let positionHint {
                Label(positionHint, systemImage: "figure.walk")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6)
            }
        }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.text]).ignoresSafeArea() }
        .sheet(item: $messageItem) { item in
            if MFMessageComposeViewController.canSendText() { MessageComposer(body: item.text).ignoresSafeArea() }
            else { ShareSheet(items: [item.text]).ignoresSafeArea() }
        }
        .sheet(item: Binding(get: { stationPage.map { IdentifiedURL(url: $0) } }, set: { stationPage = $0?.url })) {
            SafariSheet(url: $0.url).ignoresSafeArea()
        }
        .alert("Partage indisponible", isPresented: $shareError) { Button("OK", role: .cancel) {} } message: {
            Text("Le serveur ne suit pas encore ce trajet. Réessayez dans les 3 jours avant le départ, avec une connexion internet.")
        }
    }

    private func row(_ title: String, _ icon: String, busy: Bool) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            if busy { ProgressView().controlSize(.small) } else { Image(systemName: "chevron.right").font(.caption) }
        }.font(.subheadline).padding(16)
            .background(RailTheme.card, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.15)))
            .foregroundStyle(RailTheme.ink)
    }
}

private struct IdentifiedURL: Identifiable { let url: URL; var id: String { url.absoluteString } }

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}


// MARK: - Info trafic officielle (SNCF Voyageurs)

/// Official traffic messages for the train's line, with their cause
/// (accident, weather, works…), shown in the two days before departure.
struct TrafficInfoCard: View {
    let ticket: Ticket
    let stops: [String]
    @State private var items: [SNCFTrafficInfo.Item] = []
    @State private var expanded: String?
    private let amber = Color(red: 1.0, green: 0.72, blue: 0.30)

    private var relevant: Bool {
        ticket.departure < Date().timeIntervalSince1970 + 2 * 86_400 && ticket.arrival > Date().timeIntervalSince1970 - 3600
    }
    var body: some View {
        Group {
            if relevant && !items.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Info trafic SNCF", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(amber)
                    ForEach(items.prefix(3)) { item in
                        Button { withAnimation(.easeInOut(duration: 0.2)) { expanded = expanded == item.id ? nil : item.id } } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .top) {
                                    Text(item.title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                                    Spacer(minLength: 6)
                                    Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                                        .rotationEffect(.degrees(expanded == item.id ? 0 : -90)).foregroundStyle(.secondary)
                                }
                                Text(item.text).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(expanded == item.id ? nil : 2).multilineTextAlignment(.leading)
                                if let d = item.updated {
                                    Text("Mis à jour " + d.formatted(.relative(presentation: .named).locale(Locale(identifier: "fr_FR"))))
                                        .font(.caption2).foregroundStyle(.tertiary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                .padding(16)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(amber.opacity(0.25)))
            }
        }
        .task(id: stops.count) {
            guard relevant else { return }
            items = await SNCFTrafficInfo.items(for: [ticket.origin, ticket.destination] + stops)
        }
    }
}


struct MessageComposer: UIViewControllerRepresentable {
    let body: String
    final class Coordinator: NSObject, MFMessageComposeViewControllerDelegate {
        func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
            controller.dismiss(animated: true)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> MFMessageComposeViewController {
        let c = MFMessageComposeViewController()
        c.body = body
        c.messageComposeDelegate = context.coordinator
        return c
    }
    func updateUIViewController(_ controller: MFMessageComposeViewController, context: Context) {}
}


// MARK: - Météo à l'arrivée (Open-Meteo, sans clé)

/// Weather expected at the destination at the arrival time, up to 7 days ahead.
struct ArrivalWeatherCard: View {
    let ticket: Ticket
    @State private var forecast: (temp: Int, rain: Int?, code: Int)?
    private var relevant: Bool {
        let now = Date().timeIntervalSince1970
        return ticket.arrival > now && ticket.arrival < now + 7 * 86_400
    }
    var body: some View {
        Group {
            if relevant, let f = forecast {
                HStack(spacing: 14) {
                    Image(systemName: Self.symbol(f.code)).symbolRenderingMode(.multicolor).font(.system(size: 30))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Météo à l’arrivée").font(.caption).foregroundStyle(.secondary)
                        Text("\(f.temp)° · \(Self.label(f.code))").font(.subheadline.weight(.semibold))
                        if let rain = f.rain, rain >= 20 {
                            Text("Risque de pluie \(rain) % — pensez au parapluie.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .task {
            guard relevant, forecast == nil else { return }
            forecast = await Self.load(ticket)
        }
    }

    private static var cache: [String: (temp: Int, rain: Int?, code: Int)] = [:]
    private static func load(_ ticket: Ticket) async -> (temp: Int, rain: Int?, code: Int)? {
        let paris = TimeZone(identifier: "Europe/Paris")!
        let f = DateFormatter(); f.timeZone = paris; f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let day = f.string(from: ticket.arrivalDate)
        let key = ticket.destination + "|" + day + "|" + String(Int(ticket.arrival / 3600))
        if let hit = cache[key] { return hit }
        var found: CLLocationCoordinate2D?
        for query in ["Gare " + ticket.destination + ", France", ticket.destination] {
            if let c = try? await CLGeocoder().geocodeAddressString(query).first?.location?.coordinate { found = c; break }
        }
        guard let place = found else { return nil }
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [.init(name: "latitude", value: String(place.latitude)), .init(name: "longitude", value: String(place.longitude)),
                        .init(name: "hourly", value: "temperature_2m,precipitation_probability,weather_code"),
                        .init(name: "timezone", value: "Europe/Paris"), .init(name: "start_date", value: day), .init(name: "end_date", value: day)]
        struct Response: Decodable {
            struct Hourly: Decodable {
                let time: [String]; let temperature_2m: [Double?]; let precipitation_probability: [Int?]?; let weather_code: [Int?]
            }
            let hourly: Hourly
        }
        guard let url = c.url, let (data, _) = try? await URLSession.shared.data(from: url),
              let r = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
        f.dateFormat = "yyyy-MM-dd'T'HH:00"
        let target = f.string(from: ticket.arrivalDate.addingTimeInterval(30 * 60))
        guard let i = r.hourly.time.firstIndex(of: target) ?? r.hourly.time.indices.last,
              let t = r.hourly.temperature_2m[i], let code = r.hourly.weather_code[i] else { return nil }
        let result = (temp: Int(t.rounded()), rain: r.hourly.precipitation_probability?[i] ?? nil, code: code)
        cache[key] = result
        return result
    }
    static func symbol(_ code: Int) -> String {
        switch code {
        case 0: return "sun.max.fill"
        case 1, 2: return "cloud.sun.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51...57: return "cloud.drizzle.fill"
        case 61...67, 80...82: return "cloud.rain.fill"
        case 71...77, 85, 86: return "cloud.snow.fill"
        case 95...99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }
    static func label(_ code: Int) -> String {
        switch code {
        case 0: return "Ensoleillé"
        case 1: return "Plutôt ensoleillé"
        case 2: return "Partiellement nuageux"
        case 3: return "Couvert"
        case 45, 48: return "Brouillard"
        case 51...57: return "Bruine"
        case 61, 80: return "Pluie faible"
        case 63, 81: return "Pluie"
        case 65, 82: return "Forte pluie"
        case 66, 67: return "Pluie verglaçante"
        case 71...77, 85, 86: return "Neige"
        case 95...99: return "Orage"
        default: return "Nuageux"
        }
    }
}
