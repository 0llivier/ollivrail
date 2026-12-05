import Foundation
import CoreLocation
import Combine
#if canImport(UIKit)
import UIKit
#endif

enum LivePositionSource: String, Codable {
    case onboard = "Wi-Fi du train"
    case device = "Position de l’appareil"
}

struct LivePosition: Identifiable, Codable {
    let id: UUID
    let latitude, longitude: Double
    let measuredAt: Date
    let receivedAt: Date
    let speedKmh: Double?
    let source: LivePositionSource
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    func isFresh(at date: Date = Date()) -> Bool {
        let age = date.timeIntervalSince(measuredAt)
        return age >= -15 && age <= 30
    }
}

// Contract recovered from the original app's own cache. SNCF reports speed in
// metres/second; saved original events contain both v and vKmh = v * 3.6.
struct SNCFOnboardGPS: Decodable {
    let success: Bool
    let fix: Int
    let timestamp: Double
    let latitude, longitude: Double
    let speed: Double?

    enum ValidationError: Error { case noFix, invalidCoordinate, staleMeasurement }

    func position(receivedAt now: Date = Date()) throws -> LivePosition {
        guard success, fix > 0 else { throw ValidationError.noFix }
        guard latitude.isFinite, longitude.isFinite,
              (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw ValidationError.invalidCoordinate
        }
        // Seconds are the observed contract; accepting milliseconds also avoids
        // a false future position if a newer gateway changes timestamp precision.
        let seconds = timestamp > 10_000_000_000 ? timestamp / 1000 : timestamp
        let measuredAt = Date(timeIntervalSince1970: seconds)
        guard seconds.isFinite, now.timeIntervalSince(measuredAt) <= 30,
              now.timeIntervalSince(measuredAt) >= -15 else { throw ValidationError.staleMeasurement }
        let kmh = speed.flatMap { $0.isFinite && $0 >= 0 && $0 <= 180 ? $0 * 3.6 : nil }
        return LivePosition(id: UUID(), latitude: latitude, longitude: longitude,
                            measuredAt: measuredAt, receivedAt: now, speedKmh: kmh, source: .onboard)
    }
}

struct SNCFOnboardDetails: Decodable {
    let number: String
    let stops: [Stop]
    struct Stop: Decodable {
        let code, label: String
        let coordinates: Coordinates?
        let theoricDate, realDate: String?
        let isRemoved: Bool?
        let delay: Double?
        struct Coordinates: Decodable { let latitude, longitude: Double }
    }
    var recordedStops: [TrainStop] {
        stops.map { stop in
            let validCoordinates = stop.coordinates.flatMap { coordinates -> Stop.Coordinates? in
                guard coordinates.latitude.isFinite, coordinates.longitude.isFinite,
                      (-90...90).contains(coordinates.latitude),
                      (-180...180).contains(coordinates.longitude) else { return nil }
                return coordinates
            }
            return TrainStop(code: stop.code, label: stop.label,
                      latitude: validCoordinates?.latitude, longitude: validCoordinates?.longitude,
                      delay: stop.delay, isRemoved: stop.isRemoved,
                      realDate: stop.realDate, theoricDate: stop.theoricDate)
        }
    }
}

/// Kept alive by the App/MainView, independent of the selected tab. No location
/// or onboard request begins until start() is explicitly invoked by the user.
@MainActor final class LiveJourneyService: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var isRunning = false
    @Published private(set) var latest: LivePosition?
    @Published private(set) var points: [LivePosition] = []
    @Published private(set) var trainNumber = ""
    @Published private(set) var stops: [TrainStop] = []
    @Published private(set) var detailsUpdatedAt: Date?
    @Published private(set) var onboardMessage = "Suivi à l’arrêt"
    @Published private(set) var locationMessage = "La localisation sera demandée au démarrage."
    @Published private(set) var saveMessage: String?
    @Published private(set) var savedJourneys: [Journey] = []
    @Published private(set) var recordingURL: URL?
    @Published private(set) var allowBackground = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var distanceMeters: Double = 0
    @Published private(set) var authorization: CLAuthorizationStatus = .notDetermined

    private let manager = CLLocationManager()
    private let session: URLSession
    private var polling: Task<Void, Never>?
    private var generation = UUID()
    private var recordingID = UUID()
    private var lastOnboardPosition: LivePosition?
    private var lastPersistedAt = Date.distantPast
    private var lastDetailsAt = Date.distantPast
    private var isBackground = false
    private var useDeviceLocation = true
    private var useTrainWiFi = true
    private var confirmedOnboardTrainNumber: String?
    private var lifecycleObservers = Set<AnyCancellable>()

    static var backgroundLocationConfigured: Bool {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("location") == true
        #else
        return false
        #endif
    }

    override init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 5
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 10
        manager.activityType = .otherNavigation
        authorization = manager.authorizationStatus
        #if canImport(UIKit)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.sceneBecameActive(false) } }
            .store(in: &lifecycleObservers)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.sceneBecameActive(true) } }
            .store(in: &lifecycleObservers)
        #endif
        loadSavedJourneys()
    }

    func start(number: String, trainWiFi: Bool, deviceLocation: Bool, background: Bool) {
        guard !isRunning, trainWiFi || deviceLocation else { return }
        // Preserve a stopped session in memory if its final write failed.
        // Starting another session must never discard those points.
        guard points.isEmpty || persistRecording() else { return }
        generation = UUID()
        recordingID = UUID()
        trainNumber = number.trimmingCharacters(in: .whitespacesAndNewlines).filter(\.isNumber)
        stops = []; detailsUpdatedAt = nil; points = []; latest = nil; lastOnboardPosition = nil
        saveMessage = nil; recordingURL = nil; distanceMeters = 0
        startedAt = Date(); lastPersistedAt = .distantPast; lastDetailsAt = .distantPast
        confirmedOnboardTrainNumber = nil
        useDeviceLocation = deviceLocation; useTrainWiFi = trainWiFi
        allowBackground = background && deviceLocation && Self.backgroundLocationConfigured
        isRunning = true
        onboardMessage = trainWiFi ? "Recherche d’un signal sur le Wi-Fi du train…" : "Wi-Fi du train désactivé pour ce suivi."
        if deviceLocation { configureLocation() }
        else { locationMessage = "Localisation de l’appareil désactivée pour ce suivi." }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.isRunning && self.useTrainWiFi && (!self.isBackground || self.allowBackground) {
                    await self.pollOnboard()
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false; generation = UUID()
        polling?.cancel(); polling = nil
        manager.stopUpdatingLocation()
        #if os(iOS) && !targetEnvironment(macCatalyst)
        manager.allowsBackgroundLocationUpdates = false
        #endif
        persistRecording()
        loadSavedJourneys()
        onboardMessage = "Suivi arrêté"
        locationMessage = "Localisation arrêtée"
        allowBackground = false
    }

    func sceneBecameActive(_ active: Bool) {
        isBackground = !active
        guard isRunning else { return }
        if !active {
            persistRecording()
            if !allowBackground { manager.stopUpdatingLocation() }
        } else if useDeviceLocation {
            configureLocation()
        }
    }

    func saveNow() { persistRecording(); loadSavedJourneys() }

    var displayPoints: [LivePosition] {
        let step = max(1, points.count / 800)
        var reduced = stride(from: 0, to: points.count, by: step).map { points[$0] }
        if let last = points.last, reduced.last?.id != last.id { reduced.append(last) }
        return reduced
    }

    func status(at date: Date) -> String {
        if !isRunning { return points.isEmpty ? "Prêt à démarrer" : "Trajet terminé" }
        guard let latest else { return "En attente d’une position" }
        return latest.isFresh(at: date) ? "Signal récent · \(latest.source.rawValue)" : "Signal interrompu · dernière position conservée"
    }

    private func configureLocation() {
        #if targetEnvironment(macCatalyst)
        locationMessage = "Le suivi GPS de l’appareil sera disponible sur iPhone."
        return
        #else
        guard isRunning, useDeviceLocation, !isBackground || allowBackground else { return }
        authorization = manager.authorizationStatus
        switch authorization {
        case .notDetermined:
            locationMessage = "Autorisez la localisation pour mesurer votre position et votre vitesse."
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            #if os(iOS)
            manager.allowsBackgroundLocationUpdates = allowBackground
            manager.showsBackgroundLocationIndicator = allowBackground
            #endif
            manager.pausesLocationUpdatesAutomatically = false
            manager.startUpdatingLocation()
            locationMessage = manager.accuracyAuthorization == .reducedAccuracy
                ? "Position approximative : la précision peut limiter le suivi."
                : "Localisation de l’appareil active."
        case .denied, .restricted:
            locationMessage = "Localisation non autorisée. Le Wi-Fi du train peut encore fournir sa position."
        @unknown default:
            locationMessage = "Autorisation de localisation indisponible."
        }
        #endif
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorization = self.manager.authorizationStatus
            if self.isRunning && self.useDeviceLocation { self.configureLocation() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let latitude = location.coordinate.latitude, longitude = location.coordinate.longitude
        let accuracy = location.horizontalAccuracy, speed = location.speed, timestamp = location.timestamp
        Task { @MainActor [weak self] in
            self?.receiveDevicePosition(latitude: latitude, longitude: longitude, accuracy: accuracy, speed: speed, timestamp: timestamp)
        }
    }

    private func receiveDevicePosition(latitude: Double, longitude: Double, accuracy: Double, speed: Double, timestamp: Date) {
        guard isRunning, useDeviceLocation, !isBackground || allowBackground,
              accuracy >= 0, accuracy <= 200,
              CLLocationCoordinate2DIsValid(.init(latitude: latitude, longitude: longitude)),
              abs(timestamp.timeIntervalSinceNow) <= 20 else { return }
        locationMessage = "Localisation de l’appareil active."
        // A fresh onboard position takes priority; do not replace it with a
        // phone fix that may be less accurate inside the train.
        if let onboard = lastOnboardPosition, onboard.isFresh(),
           Date().timeIntervalSince(onboard.receivedAt) < 15 { return }
        let speedKmh = speed >= 0 && speed <= 180 ? speed * 3.6 : nil
        let position = LivePosition(id: UUID(), latitude: latitude,
                                    longitude: longitude, measuredAt: timestamp,
                                    receivedAt: Date(), speedKmh: speedKmh, source: .device)
        accept(position)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let denied = (error as? CLError)?.code == .denied
        Task { @MainActor [weak self] in
            guard let self, self.isRunning else { return }
            self.locationMessage = denied
                ? "Localisation refusée. Vous pouvez l’autoriser dans Réglages."
                : "Position de l’appareil temporairement indisponible."
        }
    }

    private func pollOnboard() async {
        let token = generation
        do {
            let gps: SNCFOnboardGPS = try await get("/router/api/train/gps")
            let position = try gps.position()
            guard isRunning, generation == token, !Task.isCancelled, !isBackground || allowBackground else { return }
            lastOnboardPosition = position
            onboardMessage = "Position fournie par le Wi-Fi du train SNCF."
            accept(position)
            if Date().timeIntervalSince(lastDetailsAt) >= 30 {
                lastDetailsAt = Date()
                do {
                    let details: SNCFOnboardDetails = try await get("/router/api/train/details")
                    guard isRunning, generation == token, !Task.isCancelled, !isBackground || allowBackground else { return }
                    let actualNumber = details.number.filter(\.isNumber)
                    if !actualNumber.isEmpty {
                        if let confirmed = confirmedOnboardTrainNumber, confirmed != actualNumber, !points.isEmpty {
                            guard persistRecording() else {
                                stop()
                                onboardMessage = "Le train a changé. Suivi arrêté pour conserver le trajet précédent."
                                return
                            }
                            loadSavedJourneys()
                            points = []; distanceMeters = 0; recordingID = UUID(); recordingURL = nil; startedAt = Date()
                        }
                        trainNumber = actualNumber
                        confirmedOnboardTrainNumber = actualNumber
                    }
                    stops = details.recordedStops
                    detailsUpdatedAt = Date()
                } catch {
                    guard isRunning, generation == token, !Task.isCancelled, !isBackground || allowBackground else { return }
                    onboardMessage = "Position du train reçue ; les arrêts ne sont pas actualisés."
                }
            }
        } catch {
            guard isRunning, generation == token, !Task.isCancelled, !isBackground || allowBackground else { return }
            if error is SNCFOnboardGPS.ValidationError {
                onboardMessage = "Le train ne fournit pas de position récente exploitable."
            } else {
                onboardMessage = "Wi-Fi du train indisponible. Connectez l’iPhone au réseau du train ou utilisez sa localisation."
            }
        }
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        var parts = URLComponents(); parts.scheme = "https"; parts.host = "wifi.sncf"; parts.path = path
        guard let url = parts.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func accept(_ position: LivePosition) {
        guard position.isFresh() else { return }
        if let previous = latest, position.measuredAt <= previous.measuredAt { return }
        latest = position
        if let previous = points.last {
            let seconds = position.measuredAt.timeIntervalSince(previous.measuredAt)
            if seconds < 3 { return }
            if seconds <= 60, previous.source == position.source {
                let first = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                let second = CLLocation(latitude: position.latitude, longitude: position.longitude)
                let delta = second.distance(from: first)
                if delta / seconds < 180 { distanceMeters += delta }
            }
        }
        points.append(position)
        if Date().timeIntervalSince(lastPersistedAt) >= 15 { persistRecording() }
    }

    private var recordingsDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("OllivRail/RecordedJourneys", isDirectory: true)
    }

    @discardableResult
    private func persistRecording() -> Bool {
        guard !points.isEmpty else { return true }
        guard let directory = recordingsDirectory else {
            saveMessage = "Le dossier d’enregistrement est indisponible. Le trajet reste en mémoire."
            return false
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let start = startedAt ?? points[0].measuredAt
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "Europe/Paris"); f.dateFormat = "yyyy-MM-dd"
            let date = f.string(from: start)
            let number = trainNumber.isEmpty ? "unknown_\(recordingID.uuidString)" : trainNumber
            let journey = Journey(id: "live-\(recordingID.uuidString)", date: date, trainNumber: number,
                                  points: points.map { TrackPoint(lat: $0.latitude, lon: $0.longitude, t: $0.measuredAt.timeIntervalSince1970, vKmh: $0.speedKmh) }, stops: stops)
            let url = directory.appendingPathComponent("\(recordingID.uuidString).json")
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(journey).write(to: url, options: .atomic)
            recordingURL = url; lastPersistedAt = Date(); saveMessage = "Enregistrement conservé sur cet appareil."
            return true
        } catch {
            saveMessage = "L’enregistrement n’a pas pu être sauvegardé. Vérifiez l’espace disponible."
            return false
        }
    }

    /// Deletes saved recordings from this device. A recording still in
    /// progress is kept until the user stops it.
    func deleteRecordings(_ ids: Set<String>) {
        guard let directory = recordingsDirectory else { return }
        let current = "live-\(recordingID.uuidString)"
        for journey in savedJourneys where ids.contains(journey.id) {
            if isRunning && journey.id == current { continue }
            let name = journey.id.hasPrefix("live-") ? String(journey.id.dropFirst(5)) : journey.id
            let url = directory.appendingPathComponent(name + ".json")
            try? FileManager.default.removeItem(at: url)
            if recordingURL == url { recordingURL = nil }
        }
        loadSavedJourneys()
    }
    func deleteAllRecordings() { deleteRecordings(Set(savedJourneys.map(\.id))) }

    private func loadSavedJourneys() {
        guard let directory = recordingsDirectory else { return }
        do {
            // Retain existing recordings when upgrading the installed application.
            let previous = directory.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("MaxRailReconstruction/RecordedJourneys", isDirectory: true)
            if !FileManager.default.fileExists(atPath: directory.path),
               FileManager.default.fileExists(atPath: previous.path) {
                try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: previous, to: directory)
            }
            let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
            let decoder = JSONDecoder()
            savedJourneys = urls.compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(Journey.self, from: data)
            }.sorted { ($0.points.first?.t ?? 0) > ($1.points.first?.t ?? 0) }
        } catch {
            // A missing directory is expected before the first recording.
            if (error as NSError).code != NSFileReadNoSuchFileError {
                saveMessage = "Les enregistrements locaux n’ont pas pu être chargés."
            }
        }
    }
}
