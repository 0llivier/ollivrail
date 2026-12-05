import SwiftUI
import WidgetKit
import ActivityKit
import AppIntents

@main
struct OllivRailLiveBundle: WidgetBundle {
    var body: some Widget {
        TrainLiveActivity()
        NextTrainWidget()
        DepartureBoardWidget()
        FavoritesWidget()
        TicketControl()
        ClubCardControl()
    }
}

private let gold = Color(red: 0.90, green: 0.76, blue: 0.48)
private let blue = Color(red: 0.27, green: 0.56, blue: 0.93)

/// Countdown aligned on SNCF's display: the system timer rounds the remaining
/// time up, which showed one second more than SNCF; the target is moved by 1 s.
private func countdownRange(to target: Date) -> ClosedRange<Date> {
    let now = Date()
    return now...max(now, target.addingTimeInterval(-1))
}

/// Opens the trip in OllivRail (OnWay during the trip, otherwise the ticket).
private func tripLink(_ id: String) -> URL { URL(string: "ollivrail://trip/\(id)")! }

/// Gold when on time, orange when late, red when cancelled.
private func trainTint(_ s: TrainActivityAttributes.ContentState) -> Color {
    s.cancelled ? .red : (s.departureDelayMinutes > 0 || s.delayMinutes > 0 ? .orange : gold)
}

private func hhmm(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR")
    f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "HH:mm"
    return f.string(from: date)
}

struct TrainLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TrainActivityAttributes.self) { context in
            TripLockScreen(attributes: context.attributes, state: context.state)
                .widgetURL(tripLink(context.attributes.ticketID))
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let a = context.attributes, s = context.state
            let onBoard = isOnBoard(s)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    if onBoard {
                        NextStopBlock(state: s, compact: true).padding(.leading, 6)
                    } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hhmm(s.realDeparture)).font(.headline).monospacedDigit()
                            .foregroundStyle(s.departureDelayMinutes > 0 ? .orange : .white)
                        Text(a.origin).font(.caption2).lineLimit(1)
                        if let voie = s.platform, Date() < s.realDeparture {
                            Text("Voie \(voie)").font(.caption2.weight(.bold)).foregroundStyle(gold)
                        }
                    }
                }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if onBoard {
                        VStack(alignment: .trailing, spacing: 4) {
                            Link(destination: URL(string: "ollivrail://card")!) {
                                Image(systemName: "qrcode").font(.system(size: 17, weight: .semibold))
                                    .frame(width: 36, height: 36).background(Circle().fill(Color.white.opacity(0.16)))
                            }
                            if let speed = s.speedKmh, speed > 0 {
                                Text("\(speed) km/h").font(.headline.bold()).monospacedDigit()
                            }
                        }.padding(.trailing, 6)
                    } else {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(hhmm(s.arrival.addingTimeInterval(Double(s.delayMinutes) * 60))).font(.headline).monospacedDigit()
                            .foregroundStyle(s.delayMinutes > 0 ? .orange : .white)
                        Text(a.destination).font(.caption2).lineLimit(1)
                        if s.cancelled {
                            Text("Supprimé").font(.caption2.weight(.bold)).foregroundStyle(.red)
                        } else if max(s.departureDelayMinutes, s.delayMinutes) > 0 {
                            Text("+\(max(s.departureDelayMinutes, s.delayMinutes)) min").font(.caption2.weight(.bold)).foregroundStyle(.orange)
                        }
                    }
                }
                }
                DynamicIslandExpandedRegion(.center) {
                    if onBoard { EmptyView() } else {
                    Text("\(a.trainLabel)").font(.caption.weight(.semibold)).foregroundStyle(gold).lineLimit(1)
                }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if onBoard {
                        HStack(spacing: 8) {
                            DelayPill(state: s)
                            Text(a.trainNumber).font(.caption).foregroundStyle(.white.opacity(0.7)).monospacedDigit()
                            Spacer(minLength: 0)
                            (Text("Arrivée ") + Text(hhmm(s.arrival.addingTimeInterval(Double(s.delayMinutes) * 60))).bold())
                                .font(.caption).monospacedDigit()
                        }.padding(.horizontal, 6)
                    } else {
                    VStack(spacing: 6) {
                        TripProgress(state: s)
                        HStack(spacing: 6) {
                            if let stop = s.nextStop {
                                Label(stop + (s.nextStopTime.map { " · " + hhmm($0) } ?? ""), systemImage: "smallcircle.filled.circle")
                                    .font(.caption2).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            if !a.coach.isEmpty || !a.seat.isEmpty {
                                Text([a.coach.isEmpty ? nil : "Voit. \(a.coach)" + (s.coachPosition.map { " (\($0))" } ?? ""), a.seat.isEmpty ? nil : "Pl. \(a.seat)"]
                                        .compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption2.weight(.semibold)).foregroundStyle(gold)
                            }
                        }
                        DepartureBar(state: s, attributes: a).clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                }
            } compactLeading: {
                HStack(spacing: 3) {
                    Image(systemName: "tram.fill").foregroundStyle(trainTint(s))
                    Text(a.trainNumber).font(.caption2.weight(.semibold)).monospacedDigit()
                }
            } compactTrailing: {
                CompactCountdown(state: s, attributes: a)
            } minimal: {
                Image(systemName: "tram.fill").foregroundStyle(trainTint(s))
            }
            .widgetURL(tripLink(a.ticketID))
            .keylineTint(gold)
        }
    }
}

/// Train under way, not yet arrived nor cancelled.
private func isOnBoard(_ s: TrainActivityAttributes.ContentState) -> Bool {
    let now = Date()
    return !s.cancelled && now >= s.realDeparture && now < s.arrival.addingTimeInterval(Double(s.delayMinutes) * 60)
}

/// Before departure: the usual card. On board: next stop, delay, speed.
private struct TripLockScreen: View {
    let attributes: TrainActivityAttributes
    let state: TrainActivityAttributes.ContentState
    var body: some View {
        if isOnBoard(state) {
            OnBoardLockView(attributes: attributes, state: state)
        } else {
            LockScreenView(attributes: attributes, state: state)
        }
    }
}

/// « +4 min » with a red dot, or « À l’heure » with a green one.
private struct DelayPill: View {
    let state: TrainActivityAttributes.ContentState
    var body: some View {
        let late = state.delayMinutes > 0
        HStack(spacing: 7) {
            Circle().fill(late ? Color(red: 1, green: 0.36, blue: 0.36) : Color.green).frame(width: 8, height: 8)
            Text(late ? "+\(state.delayMinutes) min" : "À l’heure").font(.subheadline.weight(.medium)).monospacedDigit()
        }
        .padding(.leading, 12).padding(.trailing, 18).padding(.vertical, 5)
        .background(Capsule().fill(late ? Color(red: 0.30, green: 0.12, blue: 0.11) : Color(red: 0.08, green: 0.22, blue: 0.12)))
    }
}

/// Next stop name, its time and the minutes left, on a vertical line.
private struct NextStopBlock: View {
    let state: TrainActivityAttributes.ContentState
    var compact = false
    var body: some View {
        let arrival = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        let time = state.nextStopTime ?? arrival
        let minutes = max(0, Int((time.timeIntervalSinceNow / 60).rounded(.up)))
        VStack(alignment: .leading, spacing: compact ? 1 : 2) {
            Text(state.nextStop ?? "Terminus").font(compact ? .caption : .subheadline).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(hhmm(time)).font(compact ? .title3.bold() : .system(size: 30, weight: .bold)).monospacedDigit()
                Text("\(minutes) min").font(compact ? .caption : .subheadline).foregroundStyle(.white.opacity(0.75)).monospacedDigit()
                if let voie = state.nextStopPlatform {
                    Text("Voie \(voie)").font((compact ? Font.caption : Font.subheadline).weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(gold, in: RoundedRectangle(cornerRadius: 6))
                        .fixedSize()
                }
            }
        }
    }
}

private struct OnBoardLockView: View {
    let attributes: TrainActivityAttributes
    let state: TrainActivityAttributes.ContentState
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            // Vertical line with the train's position.
            ZStack {
                Capsule().fill(Color.white.opacity(0.55)).frame(width: 2.5)
                Circle().fill(.white).frame(width: 12, height: 12)
            }
            .frame(width: 12).padding(.top, 6).padding(.bottom, 4)
            VStack(alignment: .leading, spacing: 8) {
                NextStopBlock(state: state)
                HStack(spacing: 10) {
                    DelayPill(state: state)
                    Text(attributes.trainNumber).font(.subheadline).foregroundStyle(.white.opacity(0.7)).monospacedDigit()
                }
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing) {
                Link(destination: URL(string: "ollivrail://card")!) {
                    Image(systemName: "qrcode").font(.system(size: 22, weight: .semibold))
                        .frame(width: 48, height: 48).background(Circle().fill(Color.white.opacity(0.16)))
                }
                Spacer(minLength: 4)
                // Speed only from the train's Wi-Fi; nothing otherwise.
                if let speed = state.speedKmh, speed > 0 {
                    Text("\(speed) km/h").font(.system(size: 28, weight: .bold)).monospacedDigit()
                        .minimumScaleFactor(0.7).lineLimit(1)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22).padding(.vertical, 16)
        .frame(minHeight: 140)
    }
}

/// Before departure: time left to board. After: time left to arrival.
private struct StatusText: View {
    let state: TrainActivityAttributes.ContentState
    let attributes: TrainActivityAttributes
    var body: some View {
        let closing = state.realDeparture.addingTimeInterval(-Double(attributes.boardingCloseMinutes) * 60)
        let arrival = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        if state.cancelled {
            Text("Train supprimé").foregroundStyle(.red)
        } else if Date() < closing {
            let urgent = closing.timeIntervalSinceNow <= 5 * 60
            HStack(spacing: 3) {
                Text(urgent ? "Fin d’embarquement" : "Embarquement")
                Text(timerInterval: countdownRange(to: closing), countsDown: true).monospacedDigit()
            }.foregroundStyle(urgent ? .red : .white)
        } else if Date() < state.realDeparture {
            HStack(spacing: 3) {
                Text("Départ dans").foregroundStyle(.red)
                Text(timerInterval: countdownRange(to: state.realDeparture), countsDown: true).monospacedDigit().foregroundStyle(.red)
            }
        } else {
            HStack(spacing: 3) {
                Text("Arrivée dans")
                Text(timerInterval: countdownRange(to: arrival), countsDown: true).monospacedDigit()
            }
        }
    }
}

private struct LockScreenView: View {
    let attributes: TrainActivityAttributes
    let state: TrainActivityAttributes.ContentState
    var body: some View {
        let arrival = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "tram.fill").font(.caption).foregroundStyle(gold)
                    Text("\(attributes.trainLabel) vers \(attributes.destination)")
                        .font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                    Spacer()
                }
                HStack {
                    Text(attributes.origin).font(.subheadline).lineLimit(1)
                    Spacer(minLength: 12)
                    Text(attributes.destination).font(.subheadline).lineLimit(1)
                }
                // Times at both ends, long line with the moving train in between (like Chouchou).
                HStack(spacing: 16) {
                    Text(hhmm(state.realDeparture)).font(.title2.bold()).monospacedDigit()
                        .foregroundStyle(state.departureDelayMinutes > 0 ? .orange : .white)
                        .fixedSize()
                    TripProgress(state: state).padding(.horizontal, 6)
                    Text(hhmm(arrival)).font(.title2.bold()).monospacedDigit()
                        .foregroundStyle(state.delayMinutes > 0 ? .orange : .white)
                        .fixedSize()
                }
                HStack {
                    statusLabel(state.departureDelayMinutes)
                    Spacer()
                    statusLabel(state.delayMinutes)
                }
            }
            .padding(.horizontal, 22).padding(.top, 12).padding(.bottom, 9)
            DepartureBar(state: state, attributes: attributes)
        }
        .foregroundStyle(.white)
    }
    @ViewBuilder private func statusLabel(_ delay: Int) -> some View {
        if state.cancelled {
            Text("Supprimé").font(.subheadline.weight(.semibold)).foregroundStyle(.red)
        } else if delay > 0 {
            Text("+\(delay) min").font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
        } else {
            Text("À l’heure").font(.subheadline.weight(.semibold)).foregroundStyle(.green)
        }
    }
}

/// Full-width bar at the bottom, like SNCF: departure countdown and platform.
/// Blue before boarding closes, red in the last 5 minutes and until departure,
/// dark gold on board (time to arrival, coach).
private struct DepartureBar: View {
    let state: TrainActivityAttributes.ContentState
    let attributes: TrainActivityAttributes
    var body: some View {
        let now = Date()
        let closing = state.realDeparture.addingTimeInterval(-Double(attributes.boardingCloseMinutes) * 60)
        let arrival = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        let onBoard = now >= state.realDeparture
        let urgent = !onBoard && closing.timeIntervalSince(now) <= 5 * 60
        let arrived = now >= arrival
        HStack(spacing: 8) {
            if state.cancelled {
                Text("Train supprimé").font(.headline)
            } else if arrived {
                Label("Arrivé à \(attributes.destination)", systemImage: "checkmark.circle.fill")
                    .font(.headline).lineLimit(1)
            } else if onBoard {
                (Text("Arrivée dans ") + Text(timerInterval: countdownRange(to: arrival), countsDown: true).monospacedDigit())
                    .font(.headline).lineLimit(1)
            } else if now >= closing {
                (Text("Embarquement terminé · départ ").font(.subheadline.weight(.semibold))
                 + Text(timerInterval: countdownRange(to: state.realDeparture), countsDown: true).font(.headline).monospacedDigit())
                    .lineLimit(1)
            } else if urgent {
                (Text("Fin d’embarquement dans ") + Text(timerInterval: countdownRange(to: closing), countsDown: true).monospacedDigit())
                    .font(.headline).lineLimit(1)
            } else {
                (Text("Départ dans ") + Text(timerInterval: countdownRange(to: state.realDeparture), countsDown: true).monospacedDigit())
                    .font(.headline).lineLimit(1)
            }
            Spacer(minLength: 6)
            if onBoard {
                if let voie = state.arrivalPlatform { badge("Arrivée · Voie", voie) }
                else if !attributes.coach.isEmpty { badge("Voiture", attributes.coach) }
            } else {
                badge("Voie", state.platform ?? "–")
            }
        }
        .foregroundStyle(arrived ? .white : (onBoard ? .black : .white))
        .padding(.horizontal, 22).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(arrived && !state.cancelled ? Color(red: 0.30, green: 0.72, blue: 0.40)
                    : onBoard ? gold : (urgent || now >= closing || state.cancelled ? Color.red : blue))
    }
    private func badge(_ title: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.subheadline)
            Text(value).font(.headline.bold())
                .foregroundStyle(blue)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(.white, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}


/// Compact Dynamic Island: boarding countdown, then departure countdown in red
/// once boarding has closed, then time left to arrival.
private struct CompactCountdown: View {
    let state: TrainActivityAttributes.ContentState
    let attributes: TrainActivityAttributes
    var body: some View {
        let closing = state.realDeparture.addingTimeInterval(-Double(attributes.boardingCloseMinutes) * 60)
        let arrival = state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60)
        let now = Date()
        Group {
            if now < closing {
                Text(timerInterval: countdownRange(to: closing), countsDown: true)
                    .foregroundStyle(closing.timeIntervalSince(now) <= 5 * 60 ? .red : .white)
            } else if now < state.realDeparture {
                Text(timerInterval: countdownRange(to: state.realDeparture), countsDown: true).foregroundStyle(.red)
            } else {
                Text(timerInterval: countdownRange(to: arrival), countsDown: true)
            }
        }
        .monospacedDigit().frame(width: 52).font(.caption2.weight(.semibold))
    }
}


/// Line between departure and arrival with the train moving along it
/// (like Chouchou); fully green once the train has arrived.
private struct TripProgress: View {
    let state: TrainActivityAttributes.ContentState
    private let green = Color(red: 0.30, green: 0.80, blue: 0.42)
    var body: some View {
        let now = Date()
        let start = state.realDeparture
        let end = max(start.addingTimeInterval(60), state.arrival.addingTimeInterval(Double(state.delayMinutes) * 60))
        let arrived = now >= end
        let fraction = min(1, max(0, now.timeIntervalSince(start) / end.timeIntervalSince(start)))
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18)).frame(height: 4)
                if arrived {
                    Capsule().fill(green).frame(height: 4)
                } else if now > start {
                    // Fills by itself every second, even between app updates.
                    ProgressView(timerInterval: start...end, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                        .progressViewStyle(.linear).tint(gold)
                        .frame(height: 4)
                }
                Circle().fill(arrived ? green : gold).frame(width: 7, height: 7)
                Circle().fill(arrived ? green : Color.white.opacity(0.4)).frame(width: 7, height: 7)
                    .offset(x: width - 7)
                Image(systemName: arrived ? "checkmark" : "tram.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(arrived ? green : gold))
                    .offset(x: max(0, min(width - 20, fraction * width - 10)))
            }
            .frame(height: 20)
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 20)
    }
}


// MARK: - Widget « Prochain train » (écran d'accueil)

struct NextTrainEntry: TimelineEntry {
    let date: Date
    let train: NextTrainSnapshot?
}

struct NextTrainProvider: TimelineProvider {
    func placeholder(in context: Context) -> NextTrainEntry {
        NextTrainEntry(date: Date(), train: NextTrainSnapshot(
            ticketID: "demo", trainLabel: "TGV INOUI 6275", origin: "Paris Gare de Lyon", destination: "Montpellier Sud de France",
            departure: Date().addingTimeInterval(3600), arrival: Date().addingTimeInterval(3 * 3600 + 720),
            platform: "9", coach: "8", seat: "848", delayMinutes: 0, cancelled: false, updatedAt: Date()))
    }
    func getSnapshot(in context: Context, completion: @escaping (NextTrainEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : NextTrainEntry(date: Date(), train: NextTrainSnapshot.load()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<NextTrainEntry>) -> Void) {
        let now = Date()
        let train = NextTrainSnapshot.load().flatMap { $0.arrival.addingTimeInterval(Double($0.delayMinutes) * 60) > now ? $0 : nil }
        var dates = [now]
        if let train {
            let dep = train.departure.addingTimeInterval(Double(train.delayMinutes) * 60)
            let arr = train.arrival.addingTimeInterval(Double(train.arrivalDelay ?? train.delayMinutes) * 60)
            dates += [dep, arr].filter { $0 > now }
            // On board: refresh the progress every 5 minutes.
            var t = max(now, dep).addingTimeInterval(300)
            while t < arr && dates.count < 60 { dates.append(t); t = t.addingTimeInterval(300) }
            dates.sort()
        }
        let entries = dates.map { NextTrainEntry(date: $0, train: train) }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(15 * 60))))
    }
}

struct NextTrainWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NextStopNextTrain", provider: NextTrainProvider()) { entry in
            NextTrainWidgetView(entry: entry)
                .containerBackground(for: .widget) { Color.black }
        }
        .configurationDisplayName("Prochain train")
        .description("L'heure, la voie, la voiture et le retard de votre prochain train.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline, .accessoryCircular])
    }
}

struct NextTrainWidgetView: View {
    let entry: NextTrainEntry
    @Environment(\.widgetFamily) private var family
    private let ivory = Color(red: 0.96, green: 0.94, blue: 0.89)

    private func dayLabel(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Aujourd’hui" }
        if cal.isDateInTomorrow(date) { return "Demain" }
        let f = DateFormatter(); f.locale = Locale(identifier: "fr_FR"); f.timeZone = TimeZone(identifier: "Europe/Paris")
        f.dateFormat = "EEE d MMM"
        return f.string(from: date).capitalized
    }
    private func short(_ station: String) -> String {
        station.replacingOccurrences(of: " Gare de ", with: " ")
               .replacingOccurrences(of: " Sud de France", with: " SdF")
    }

    var body: some View {
        switch family {
        case .accessoryInline, .accessoryRectangular, .accessoryCircular: lockScreen
        default: homeScreen
        }
    }

    /// Lock screen: departure time, platform and delay, readable at a glance.
    @ViewBuilder private var lockScreen: some View {
        if let t = entry.train {
            let realDep = t.departure.addingTimeInterval(Double(t.delayMinutes) * 60)
            let onBoard = entry.date >= realDep
            let time = hhmm(onBoard ? t.arrival.addingTimeInterval(Double(t.delayMinutes) * 60) : realDep)
            let extra = t.cancelled ? "Supprimé" : (t.delayMinutes > 0 ? "+\(t.delayMinutes) min" : nil)
            switch family {
            case .accessoryInline:
                Label((onBoard ? "Arrivée " : "") + time + (t.platform.map { " · Voie \($0)" } ?? "") + (extra.map { " · \($0)" } ?? ""),
                      systemImage: "tram.fill")
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 0) {
                        Text(onBoard ? "ARR" : (t.platform.map { "V\($0)" } ?? "DÉP")).font(.system(size: 10, weight: .bold))
                        Text(time).font(.system(size: 13, weight: .semibold)).monospacedDigit().minimumScaleFactor(0.7)
                    }
                }
            default:
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Image(systemName: "tram.fill")
                        Text(onBoard ? "Arrivée " + time : "Départ " + time).font(.headline).monospacedDigit()
                        if let extra { Text(extra).font(.caption.weight(.bold)) }
                    }
                    Text(onBoard ? short(t.destination) : short(t.origin) + " → " + short(t.destination)).font(.caption).lineLimit(1)
                    Text([t.platform.map { "Voie \($0)" }, t.coach.isEmpty ? nil : "Voit. \(t.coach)", t.seat.isEmpty ? nil : "Pl. \(t.seat)"]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).lineLimit(1)
                }
            }
        } else {
            Label("Aucun train prévu", systemImage: "tram")
        }
    }

    @ViewBuilder private var homeScreen: some View {
        if let t = entry.train {
            let realDep = t.departure.addingTimeInterval(Double(t.delayMinutes) * 60)
            let onBoard = entry.date >= realDep
            VStack(alignment: .leading, spacing: family == .systemSmall ? 4 : 6) {
                HStack(spacing: 6) {
                    Image(systemName: "tram.fill").font(.caption2).foregroundStyle(gold)
                    Text(onBoard ? "En route" : dayLabel(t.departure)).font(.caption2.weight(.semibold)).foregroundStyle(gold)
                    Spacer(minLength: 0)
                    if t.cancelled {
                        Text("Supprimé").font(.caption2.weight(.bold)).foregroundStyle(.red)
                    } else if t.delayMinutes > 0 {
                        Text("+\(t.delayMinutes) min").font(.caption2.weight(.bold)).foregroundStyle(.orange)
                    }
                }
                Text(onBoard ? hhmm(t.arrival.addingTimeInterval(Double(t.arrivalDelay ?? t.delayMinutes) * 60)) : hhmm(realDep))
                    .font(.system(size: family == .systemSmall ? 34 : 38, weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(t.cancelled ? .red : ivory)
                    .strikethrough(t.cancelled)
                Text(onBoard ? "Arrivée · " + short(t.destination) : short(t.origin) + " → " + short(t.destination))
                    .font(.caption.weight(.medium)).foregroundStyle(ivory.opacity(0.85)).lineLimit(family == .systemSmall ? 2 : 1)
                Spacer(minLength: 0)
                if onBoard && !t.cancelled {
                    let arr = t.arrival.addingTimeInterval(Double(t.arrivalDelay ?? t.delayMinutes) * 60)
                    let ratio = min(1, max(0, entry.date.timeIntervalSince(realDep) / max(60, arr.timeIntervalSince(realDep))))
                    if let stop = t.nextStop, family != .systemSmall {
                        HStack(spacing: 4) {
                            Text(short(stop) + (t.nextStopTime.map { " · " + hhmm($0) } ?? ""))
                                .font(.caption2).foregroundStyle(ivory.opacity(0.85)).lineLimit(1)
                            if let voie = t.nextStopPlatform { pill("Voie", voie) }
                        }
                    }
                    HStack(spacing: 6) {
                        ProgressView(value: ratio).tint(gold)
                        Text("\(Int((ratio * 100).rounded())) %").font(.caption2.weight(.bold)).monospacedDigit().foregroundStyle(gold)
                    }
                }
                HStack(spacing: 6) {
                    if !onBoard { pill("Voie", t.platform ?? "–") }
                    if !t.coach.isEmpty { pill("Voit.", t.coach) }
                    if family != .systemSmall, !t.seat.isEmpty { pill("Pl.", t.seat) }
                    if family != .systemSmall { Spacer(minLength: 0); Text(t.trainLabel).font(.caption2).foregroundStyle(ivory.opacity(0.6)).lineLimit(1) }
                }
            }
            .widgetURL(tripLink(t.ticketID))
        } else {
            VStack(spacing: 8) {
                Image(systemName: "tram").font(.title2).foregroundStyle(gold)
                Text("Aucun train prévu").font(.footnote.weight(.semibold)).foregroundStyle(ivory)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func pill(_ title: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(title).font(.system(size: 10, weight: .medium)).foregroundStyle(ivory.opacity(0.7))
            Text(value).font(.system(size: 12, weight: .bold)).monospacedDigit().foregroundStyle(.black)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(gold, in: RoundedRectangle(cornerRadius: 4))
        }
    }
}


// MARK: - Centre de contrôle et bouton Action : « Mon billet »

struct TicketControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "NextStopTicketControl") {
            ControlWidgetButton(action: OpenURLIntent(URL(string: "ollivrail://ticket")!)) {
                Label("Mon billet", systemImage: "qrcode")
            }
        }
        .displayName("Mon billet")
        .description("Ouvre le billet du prochain train en plein écran.")
    }
}


// MARK: - Centre de contrôle : « Ma carte Le Club »

struct ClubCardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "NextStopClubCardControl") {
            ControlWidgetButton(action: OpenURLIntent(URL(string: "ollivrail://card")!)) {
                Label("Carte Le Club", systemImage: "person.crop.square.filled.and.at.rectangle")
            }
        }
        .displayName("Carte Le Club")
        .description("Affiche le code de ta carte Grand Voyageur Le Club en plein écran.")
    }
}


// MARK: - Tableau des départs « à palettes »

struct DepartureBoardWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NextStopDepartureBoard", provider: NextTrainProvider()) { entry in
            DepartureBoardView(entry: entry).containerBackground(Color(red: 0.07, green: 0.07, blue: 0.08), for: .widget)
        }
        .configurationDisplayName("Tableau des départs")
        .description("Ton prochain train façon panneau à palettes.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

private struct FlapText: View {
    let text: String
    let width: Int
    var color: Color = Color(red: 1, green: 0.82, blue: 0.25)
    var body: some View {
        let folded = Array(text.uppercased().folding(options: .diacriticInsensitive, locale: nil).prefix(width))
        let chars: [Character] = folded + Array(repeating: Character(" "), count: max(0, width - folded.count))
        HStack(spacing: 1.5) {
            ForEach(Array(chars.enumerated()), id: \.offset) { _, ch in
                ZStack {
                    RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.13))
                    Rectangle().fill(Color.black.opacity(0.6)).frame(height: 0.8)
                    Text(String(ch)).font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundStyle(color)
                }
                .frame(width: 11, height: 17)
            }
        }
    }
}

struct DepartureBoardView: View {
    let entry: NextTrainEntry
    @Environment(\.widgetFamily) private var family
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("DÉPARTS").font(.system(size: 11, weight: .heavy)).foregroundStyle(.white.opacity(0.8)).tracking(2)
                Spacer()
                Text(entry.date, style: .time).font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(.white.opacity(0.8))
            }
            if let t = entry.train {
                let dep = t.departure.addingTimeInterval(Double(t.delayMinutes) * 60)
                HStack(spacing: 6) {
                    FlapText(text: hhmm(t.departure), width: 5, color: .white)
                    FlapText(text: t.destination, width: family == .systemLarge ? 16 : 13)
                }
                HStack(spacing: 6) {
                    FlapText(text: String(t.trainLabel.split(separator: " ").last ?? ""), width: 5, color: .white)
                    FlapText(text: t.cancelled ? "SUPPRIME" : (t.delayMinutes > 0 ? "RETARD \(t.delayMinutes) MN" : "A L HEURE"), width: 11,
                             color: t.cancelled ? .red : (t.delayMinutes > 0 ? .orange : Color(red: 1, green: 0.82, blue: 0.25)))
                    Spacer(minLength: 0)
                    VStack(spacing: 1) {
                        Text("VOIE").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.7))
                        FlapText(text: t.platform ?? "-", width: 2, color: .white)
                    }
                }
                if family == .systemLarge {
                    HStack(spacing: 6) {
                        FlapText(text: "DEP", width: 3, color: .white.opacity(0.7))
                        FlapText(text: t.origin, width: 18)
                    }
                    if !t.coach.isEmpty {
                        HStack(spacing: 6) {
                            FlapText(text: "VOIT", width: 4, color: .white.opacity(0.7))
                            FlapText(text: t.coach + (t.seat.isEmpty ? "" : " PL " + t.seat), width: 12)
                        }
                    }
                    if dep > entry.date {
                        Text(dep, style: .relative).font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(.white.opacity(0.8))
                    }
                }
            } else {
                FlapText(text: "AUCUN TRAIN", width: 13)
            }
            Spacer(minLength: 0)
        }
        .widgetURL(entry.train.map { tripLink($0.ticketID) })
    }
}


// MARK: - Trajets favoris

struct FavoritesEntry: TimelineEntry { let date: Date; let snapshot: FavoriteRoutesSnapshot? }

struct FavoritesProvider: TimelineProvider {
    func placeholder(in context: Context) -> FavoritesEntry {
        FavoritesEntry(date: Date(), snapshot: FavoriteRoutesSnapshot(routes: [.init(from: "Paris Gare de Lyon", to: "Montpellier Saint-Roch", departures: [
            .init(departure: Date().addingTimeInterval(1800), arrival: Date().addingTimeInterval(13000), train: "6205", eligible: true)])], updatedAt: Date()))
    }
    func getSnapshot(in context: Context, completion: @escaping (FavoritesEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : FavoritesEntry(date: Date(), snapshot: FavoriteRoutesSnapshot.load()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<FavoritesEntry>) -> Void) {
        let now = Date()
        let entries = stride(from: 0, to: 6, by: 1).map { FavoritesEntry(date: now.addingTimeInterval(Double($0) * 600), snapshot: FavoriteRoutesSnapshot.load()) }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(3600))))
    }
}

struct FavoritesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NextStopFavorites", provider: FavoritesProvider()) { entry in
            FavoritesView(entry: entry).containerBackground(Color.black, for: .widget)
        }
        .configurationDisplayName("Trajets favoris")
        .description("Les prochains départs de tes trajets favoris.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct FavoritesView: View {
    let entry: FavoritesEntry
    @Environment(\.widgetFamily) private var family
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let routes = entry.snapshot?.routes, !routes.isEmpty {
                ForEach(routes.prefix(family == .systemLarge ? 3 : 1), id: \.self) { r in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(r.from) → \(r.to)").font(.caption.weight(.semibold)).foregroundStyle(gold).lineLimit(1)
                        let next = r.departures.filter { $0.departure > entry.date }
                        if next.isEmpty { Text("Aucun départ proche").font(.caption2).foregroundStyle(.secondary) }
                        ForEach(next.prefix(3), id: \.self) { d in
                            HStack(spacing: 6) {
                                Text(hhmm(d.departure)).font(.subheadline.bold()).monospacedDigit()
                                Text("→ \(hhmm(d.arrival))").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                Text(d.train).font(.caption2).foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                if d.eligible { Text("MAX").font(.caption2.bold()).foregroundStyle(.black).padding(.horizontal, 4).background(gold, in: Capsule()) }
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            } else {
                Text("Ajoute un trajet favori dans NextStop › Rechercher un trajet.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.white)
    }
}
