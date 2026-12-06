import SwiftUI
import LocalAuthentication
import CryptoKit
import CommonCrypto
import UniformTypeIdentifiers

// MARK: - Codes des billets protégés par Face ID

/// Ticket codes are hidden as soon as the app leaves the foreground and shown again
/// after Face ID (or the device code). Switch in Mon espace › Confidentialité.
@MainActor final class CodeGuard: ObservableObject {
    static let shared = CodeGuard()
    nonisolated static let key = "nextstop.protectCodes"
    @Published private(set) var unlocked = false
    var enabled: Bool { UserDefaults.standard.object(forKey: Self.key) as? Bool ?? true }

    private init() {
        let center = NotificationCenter.default
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willResignActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { CodeGuard.shared.lockIfIdle() }
            }
        }
    }

    private var authenticating = false
    private func lockIfIdle() { if !authenticating { unlocked = false } }
    func lock() { unlocked = false }

    /// Asks for Face ID / Touch ID / device code. Returns true when the codes may be shown.
    @discardableResult
    func unlock(reason: String = "Afficher le code de ton billet") async -> Bool {
        guard enabled else { return true }
        if unlocked { return true }
        let context = LAContext()
        context.localizedCancelTitle = "Annuler"
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { unlocked = true; return true }
        authenticating = true
        defer { authenticating = false }
        let ok = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
        unlocked = ok
        return ok
    }
}

/// Blurs a ticket code until Face ID; tap to reveal.
struct CodeGuardModifier: ViewModifier {
    @ObservedObject private var guardian = CodeGuard.shared
    @AppStorage(CodeGuard.key) private var enabled = true
    func body(content: Content) -> some View {
        let hidden = enabled && !guardian.unlocked
        content
            .blur(radius: hidden ? 18 : 0)
            .overlay {
                if hidden {
                    Button { Task { await guardian.unlock() } } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "faceid").font(.title)
                            Text("Afficher le code").font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.black)
                        .padding(12)
                        .background(.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Afficher le code du billet avec Face ID")
                }
            }
            .animation(.easeInOut(duration: 0.2), value: hidden)
    }
}

extension View {
    /// Hides the ticket code behind Face ID when the protection is on.
    func codeGuarded() -> some View { modifier(CodeGuardModifier()) }
}

// MARK: - Sauvegarde complète chiffrée

enum BackupError: LocalizedError {
    case badFile, badPassword, tooLarge
    var errorDescription: String? {
        switch self {
        case .badFile: return "Ce fichier n’est pas une sauvegarde NextStop valide."
        case .badPassword: return "Mot de passe incorrect, ou fichier endommagé."
        case .tooLarge: return "La sauvegarde dépasse 200 Mo."
        }
    }
}

/// One encrypted file with everything needed to move to a new device:
/// synchronised and imported tickets with their documents, trip journal,
/// profile photo, notes, favourites, alerts and settings. Account sessions
/// (SNCF Connect, MAX JEUNE) are never included: you sign in again on the new device.
enum NextStopBackup {
    private static let magic = Data("NSBK1".utf8)
    private static let iterations: UInt32 = 210_000
    /// Folders and files of Application Support kept in the backup.
    private static let paths = ["OllivRailAccountSync", "OllivRailLibrary", "nextstop-journal.json", "OllivRail/profile-photo.jpg"]
    private static let defaultsPrefixes = ["nextstop.", "ollivrail."]
    private static var support: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }

    private struct Payload: Codable {
        var format = "nextstop-backup"
        var version = 1
        var createdAt: Date
        var device: String
        var files: [String: Data]
        var defaults: Data
    }

    struct Summary { var files: Int; var settings: Int; var bytes: Int; var createdAt: Date }

    static func makeArchive(password: String, device: String) throws -> Data {
        var files: [String: Data] = [:]
        let fm = FileManager.default
        for path in paths {
            let url = support.appendingPathComponent(path)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let items = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey])
                while let item = items?.nextObject() as? URL {
                    guard (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                    let relative = path + "/" + item.path.replacingOccurrences(of: url.path + "/", with: "")
                    files[relative] = try Data(contentsOf: item)
                }
            } else {
                files[path] = try Data(contentsOf: url)
            }
        }
        let all = UserDefaults.standard.dictionaryRepresentation()
        let kept = all.filter { key, _ in defaultsPrefixes.contains { key.hasPrefix($0) } }
        let defaults = try PropertyListSerialization.data(fromPropertyList: kept, format: .binary, options: 0)
        let payload = Payload(createdAt: Date(), device: device, files: files, defaults: defaults)
        let plain = try PropertyListEncoder().encode(payload)
        guard plain.count < 200 * 1024 * 1024 else { throw BackupError.tooLarge }
        let compressed = try (plain as NSData).compressed(using: .lzfse) as Data
        let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let key = try deriveKey(password, salt: salt)
        let sealed = try AES.GCM.seal(compressed, using: key)
        guard let combined = sealed.combined else { throw BackupError.badFile }
        return magic + salt + combined
    }

    static func inspect(_ data: Data, password: String) throws -> Summary {
        let p = try open(data, password: password)
        let settings = (try? PropertyListSerialization.propertyList(from: p.defaults, format: nil) as? [String: Any])?.count ?? 0
        return Summary(files: p.files.count, settings: settings, bytes: p.files.values.reduce(0) { $0 + $1.count }, createdAt: p.createdAt)
    }

    /// Writes everything back. The current data is kept in a « avant-restauration » folder first.
    static func restore(_ data: Data, password: String) throws {
        let p = try open(data, password: password)
        let fm = FileManager.default
        let safety = support.appendingPathComponent("avant-restauration-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
        try fm.createDirectory(at: safety, withIntermediateDirectories: true)
        for path in paths {
            let url = support.appendingPathComponent(path)
            guard fm.fileExists(atPath: url.path) else { continue }
            let dest = safety.appendingPathComponent(path)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: url, to: dest)
        }
        for (relative, content) in p.files {
            // Only the expected locations, never a path that climbs out of Application Support.
            guard !relative.contains(".."), paths.contains(where: { relative == $0 || relative.hasPrefix($0 + "/") }) else { continue }
            let url = support.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        if let values = try PropertyListSerialization.propertyList(from: p.defaults, format: nil) as? [String: Any] {
            for (key, value) in values where defaultsPrefixes.contains(where: { key.hasPrefix($0) }) {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
    }

    private static func open(_ data: Data, password: String) throws -> Payload {
        guard data.count > magic.count + 16 + 28, data.prefix(magic.count) == magic else { throw BackupError.badFile }
        let salt = data.subdata(in: magic.count..<(magic.count + 16))
        let body = data.subdata(in: (magic.count + 16)..<data.count)
        let key = try deriveKey(password, salt: salt)
        guard let box = try? AES.GCM.SealedBox(combined: body), let compressed = try? AES.GCM.open(box, using: key) else {
            throw BackupError.badPassword
        }
        let plain = try (compressed as NSData).decompressed(using: .lzfse) as Data
        let payload = try PropertyListDecoder().decode(Payload.self, from: plain)
        guard payload.format == "nextstop-backup", payload.version == 1 else { throw BackupError.badFile }
        return payload
    }

    private static func deriveKey(_ password: String, salt: Data) throws -> SymmetricKey {
        let pass = Array(password.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pass.map { Int8(bitPattern: $0) }, pass.count,
                                 saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &derived, derived.count)
        }
        guard Int(status) == kCCSuccess else { throw BackupError.badFile }
        return SymmetricKey(data: derived)
    }
}

struct BackupFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct BackupView: View {
    @State private var password = ""
    @State private var confirm = ""
    @State private var exporting = false
    @State private var document = BackupFileDocument(data: Data())
    @State private var importing = false
    @State private var pendingData: Data?
    @State private var restorePassword = ""
    @State private var summary: NextStopBackup.Summary?
    @State private var message: String?
    @State private var busy = false
    @State private var restored = false

    var body: some View {
        List {
            Section {
                SecureField("Mot de passe (8 caractères minimum)", text: $password).textContentType(.newPassword)
                SecureField("Confirmer le mot de passe", text: $confirm).textContentType(.newPassword)
                Button {
                    Task { await makeBackup() }
                } label: { Label("Créer la sauvegarde chiffrée", systemImage: "lock.doc") }
                .disabled(password.count < 8 || password != confirm || busy)
            } header: { Text("Sauvegarder") } footer: {
                Text("Contient tes billets (avec leurs codes) et documents, le journal des trajets, la photo de profil, les notes, favoris, alertes et réglages. Chiffrement AES-256 : sans le mot de passe, le fichier est illisible et irrécupérable. Les connexions SNCF Connect et MAX JEUNE ne sont pas incluses.")
            }
            Section {
                Button { importing = true } label: { Label("Choisir une sauvegarde…", systemImage: "folder") }
                if pendingData != nil {
                    SecureField("Mot de passe de la sauvegarde", text: $restorePassword)
                    Button("Vérifier la sauvegarde") { check() }.disabled(restorePassword.isEmpty)
                    if let s = summary {
                        Text("Sauvegarde du \(s.createdAt.formatted(date: .long, time: .shortened)) : \(s.files) fichiers (\(ByteCountFormatter.string(fromByteCount: Int64(s.bytes), countStyle: .file))), \(s.settings) réglages.")
                            .font(.caption)
                        Button(role: .destructive) { Task { await restore() } } label: {
                            Label("Remplacer les données de cet appareil", systemImage: "arrow.counterclockwise")
                        }.disabled(busy)
                    }
                }
            } header: { Text("Restaurer") } footer: {
                Text("Les données actuelles sont d’abord mises de côté sur l’appareil. L’app se ferme ensuite pour recharger la sauvegarde : rouvre-la.")
            }
            if let message { Section { Text(message).font(.callout) } }
            if busy { Section { ProgressView() } }
        }
        .navigationTitle("Sauvegarde et restauration")
        .fileExporter(isPresented: $exporting, document: document, contentType: .data,
                      defaultFilename: "NextStop-\(Date().formatted(.iso8601.year().month().day())).nextstopbackup") { result in
            if case .success = result { message = "Sauvegarde enregistrée. Garde le mot de passe en lieu sûr." }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .item]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            pendingData = try? Data(contentsOf: url)
            summary = nil
            message = pendingData == nil ? "Impossible de lire ce fichier." : nil
        }
        .alert("Restauration terminée", isPresented: $restored) {
            Button("Fermer l’app") { exit(0) }
        } message: { Text("Rouvre NextStop pour retrouver tes données.") }
    }

    private func makeBackup() async {
        guard await CodeGuard.shared.unlock(reason: "Créer une sauvegarde contenant tes billets") else { return }
        busy = true; defer { busy = false }
        let pass = password, device = UIDevice.current.name
        do {
            let data = try await Task.detached(priority: .userInitiated) { try NextStopBackup.makeArchive(password: pass, device: device) }.value
            document = BackupFileDocument(data: data)
            exporting = true
        } catch { message = error.localizedDescription }
    }
    private func check() {
        guard let data = pendingData else { return }
        do { summary = try NextStopBackup.inspect(data, password: restorePassword); message = nil }
        catch { summary = nil; message = error.localizedDescription }
    }
    private func restore() async {
        guard let data = pendingData else { return }
        guard await CodeGuard.shared.unlock(reason: "Restaurer une sauvegarde NextStop") else { return }
        busy = true; defer { busy = false }
        do {
            try NextStopBackup.restore(data, password: restorePassword)
            restored = true
            // Nothing in memory may overwrite the restored files: close soon.
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { exit(0) }
        }
        catch { message = error.localizedDescription }
    }
}
