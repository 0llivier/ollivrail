import SwiftUI
import MapKit
import Charts

struct LiveJourneyView: View {
    @EnvironmentObject var tracker: LiveJourneyService
    @Environment(\.scenePhase) private var scenePhase
    @State private var number = ""
    @State private var trainWiFi = true
    @State private var deviceLocation = true
    @State private var background = false
    @State private var displayMode = 0
    @State private var selectedRecording: Journey?
    @State private var confirmClearRecordings = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if tracker.isRunning { runningControls } else { startControls }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    statusCard(now: context.date)
                }
                if !tracker.points.isEmpty {
                    Picker("Affichage", selection: $displayMode) {
                        Text("Carte").tag(0); Text("Vitesse").tag(1); Text("Arrêts").tag(2)
                    }.pickerStyle(.segmented)
                    visualization
                    HStack {
                        Label(String(format: "%.1f km observés", tracker.distanceMeters / 1000), systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                        Spacer()
                        Text("\(tracker.points.count) points")
                    }.font(.caption).foregroundStyle(.secondary)
                    Text("La distance ne comprend pas les périodes sans signal.").font(.caption2).foregroundStyle(.secondary)
                    if let message = tracker.saveMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
                    if let url = tracker.recordingURL {
                        ShareLink(item: url) { Label("Exporter cet enregistrement", systemImage: "square.and.arrow.up") }
                    }
                }
                if !tracker.savedJourneys.isEmpty {
                    HStack {
                        Text("Vos nouveaux enregistrements").font(.headline)
                        Spacer()
                        Button(role: .destructive) { confirmClearRecordings = true } label: {
                            Label("Supprimer", systemImage: "trash").font(.subheadline)
                        }
                    }
                    ForEach(tracker.savedJourneys) { journey in
                        Button { selectedRecording = journey } label: {
                            RailCard {
                                HStack {
                                    Label(journey.title, systemImage: "tram")
                                    Spacer()
                                    Text(journey.date).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }.buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) { tracker.deleteRecordings([journey.id]) } label: {
                                Label("Supprimer cet enregistrement", systemImage: "trash")
                            }
                        }
                    }
                }
            }.padding(18)
        }
        .sheet(item: $selectedRecording) { JourneyDetail(journey: $0) }
        .confirmationDialog("Supprimer tous les enregistrements ?", isPresented: $confirmClearRecordings, titleVisibility: .visible) {
            Button("Supprimer les enregistrements", role: .destructive) { tracker.deleteAllRecordings() }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les trajets enregistrés seront effacés de cet iPhone. Un enregistrement en cours est conservé.")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { tracker.sceneBecameActive(false) }
            if phase == .active { tracker.sceneBecameActive(true) }
        }
    }

    private var startControls: some View {
        RailCard {
            VStack(alignment: .leading, spacing: 15) {
                Text("Suivre votre trajet").font(.headline)
                TextField("Numéro du train (facultatif)", text: $number).keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                Toggle("Utiliser le Wi-Fi du train SNCF", isOn: $trainWiFi)
                Toggle("Utiliser la localisation de l’appareil", isOn: $deviceLocation)
                if LiveJourneyService.backgroundLocationConfigured {
                    Toggle("Continuer lorsque l’écran est verrouillé", isOn: $background).disabled(!deviceLocation)
                }
                Text("Le suivi conserve les positions et la vitesse sur cet appareil. Il ne démarre qu’après votre appui. Le Wi-Fi embarqué SNCF est prioritaire lorsqu’il fournit un signal récent.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Le suivi OUIGO par son portail Wi-Fi reste à vérifier ; la localisation de l’iPhone peut être utilisée à bord.")
                    .font(.caption).foregroundStyle(.secondary)
                Button {
                    tracker.start(number: number, trainWiFi: trainWiFi, deviceLocation: deviceLocation, background: background)
                } label: {
                    Label("Démarrer et enregistrer", systemImage: "record.circle")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 12)
                }.buttonStyle(.borderedProminent).tint(RailTheme.accent).foregroundStyle(.black)
                    .disabled(!trainWiFi && !deviceLocation)
            }
        }
    }

    private var runningControls: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(tracker.trainNumber.isEmpty ? "Votre trajet" : "Train \(tracker.trainNumber)").font(.headline)
                Text(tracker.allowBackground ? "Suivi et enregistrement · arrière-plan autorisé" : "Suivi et enregistrement · app ouverte")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(role: .destructive) { tracker.stop() } label: { Label("Arrêter", systemImage: "stop.fill") }
                .buttonStyle(.bordered)
        }
    }

    private func statusCard(now: Date) -> some View {
        let fresh = tracker.isRunning && tracker.latest?.isFresh(at: now) == true
        return RailCard {
            VStack(alignment: .leading, spacing: 12) {
                Label(tracker.status(at: now), systemImage: fresh ? "dot.radiowaves.left.and.right" : "location.slash")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(fresh ? .mint : RailTheme.ink)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(fresh ? tracker.latest?.speedKmh.map { String(Int($0.rounded())) } ?? "—" : "—")
                        .font(.system(size: 52, weight: .bold, design: .rounded)).monospacedDigit()
                    Text("km/h").font(.title3).foregroundStyle(.secondary)
                    Spacer()
                }
                if let latest = tracker.latest {
                    Text("Dernière mesure : \(latest.measuredAt.formatted(date: .omitted, time: .standard)) · \(latest.source.rawValue)")
                        .font(.caption).foregroundStyle(.secondary)
                    if !fresh { Text("La vitesse n’est pas affichée comme actuelle lorsque le suivi est arrêté ou le signal ancien.").font(.caption).foregroundStyle(.secondary) }
                }
                if tracker.isRunning {
                    Text(tracker.onboardMessage).font(.caption).foregroundStyle(.secondary)
                    Text(tracker.locationMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var visualization: some View {
        if displayMode == 0 {
            Map {
                MapPolyline(coordinates: tracker.displayPoints.map(\.coordinate)).stroke(.mint, lineWidth: 4)
                if let latest = tracker.latest {
                    Annotation(latest.source.rawValue, coordinate: latest.coordinate) {
                        Image(systemName: latest.source == .onboard ? "tram.fill" : "location.fill")
                            .font(.title3).padding(10).background(.ultraThinMaterial, in: Circle())
                    }
                }
            }.frame(height: 300).clipShape(RoundedRectangle(cornerRadius: 20))
        } else if displayMode == 1 {
            Chart(tracker.displayPoints) { point in
                if let speed = point.speedKmh {
                    LineMark(x: .value("Heure", point.measuredAt), y: .value("km/h", speed))
                        .foregroundStyle(.mint)
                }
            }.chartYAxisLabel("km/h").frame(height: 260).padding()
                .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 20))
        } else {
            if tracker.stops.isEmpty {
                EmptyState(title: "Arrêts non disponibles", message: "Les arrêts s’afficheront si le Wi-Fi embarqué SNCF fournit les informations du train.")
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Arrêts communiqués par le train").font(.headline)
                    if let date = tracker.detailsUpdatedAt {
                        Text("Dernière réception : \(date.formatted(date: .omitted, time: .standard))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    StopsList(stops: tracker.stops)
                }
            }
        }
    }
}
