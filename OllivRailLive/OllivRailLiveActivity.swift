import SwiftUI
import WidgetKit
import ActivityKit

@main
struct OllivRailLiveBundle: WidgetBundle {
    var body: some Widget { TrainLiveActivity() }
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
            LockScreenView(attributes: context.attributes, state: context.state)
                .widgetURL(tripLink(context.attributes.ticketID))
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let a = context.attributes, s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(hhmm(s.realDeparture)).font(.headline).monospacedDigit()
                            .foregroundStyle(s.departureDelayMinutes > 0 ? .orange : .white)
                        Text(a.origin).font(.caption2).lineLimit(1)
                        if let voie = s.platform, Date() < s.realDeparture {
                            Text("Voie \(voie)").font(.caption2.weight(.bold)).foregroundStyle(gold)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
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
                DynamicIslandExpandedRegion(.center) {
                    Text("\(a.trainLabel)").font(.caption.weight(.semibold)).foregroundStyle(gold).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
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
