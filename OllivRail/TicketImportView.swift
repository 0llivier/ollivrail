import SwiftUI
import UniformTypeIdentifiers
import QuickLook

struct TicketJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// A self-contained library manager. The parent supplies its shared TicketLibrary
/// and updates RailStore.tickets via onChange after a successful merge.
struct TicketImportView: View {
    @EnvironmentObject var store: RailStore
    @ObservedObject var library: TicketLibrary
    var onChange: ([Ticket]) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var importer = false
    @State private var scanning = false
    @State private var exporter = false
    @State private var exportedDocument = TicketJSONDocument(data: Data())
    @State private var notice: String?
    @State private var previewURL: URL?
    @State private var isImporting = false
    @State private var account: TicketAccountProvider?
    @State private var exportCodes = false

    var body: some View {
        NavigationStack {
            List {
                TicketAccountSyncSection { account = $0 }
                ServerStatusSection()
                Section("Votre bibliothèque") {
                    LabeledContent("Billets", value: String(library.tickets.count))
                    LabeledContent("Documents originaux", value: String(library.documents.count))
                    if let saved = library.lastSaved {
                        LabeledContent("Enregistrée sur cet appareil") {
                            Text(saved, format: .dateTime.day().month().year().hour().minute()).font(.caption)
                        }
                    }
                    Text("Cette bibliothèque contient vos billets et documents enregistrés. Les billets synchronisés s’affichent directement dans Mes billets.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = library.startupError {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                Section("Ajouter des billets") {
                    Button { importer = true } label: {
                        Label("Importer un fichier", systemImage: "square.and.arrow.down")
                    }.disabled(library.isReadOnly || isImporting)
                    if isImporting { ProgressView("Import en cours…") }
                    Text("Exports JSON NextStop, PDF, PNG, JPEG et HEIC, jusqu’à 32 Mo. Les billets déjà présents sont conservés ; les doublons ne sont pas ajoutés. Un PDF ou une image est conservé comme document original.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Scanner") {
                    Button { scanning = true } label: { Label("Scanner un billet papier (appareil photo)", systemImage: "camera") }
                }
                Section("Sauvegarder mes billets") {
                    Toggle("Inclure les codes des billets", isOn: $exportCodes)
                    Button {
                        Task {
                            if exportCodes { guard await CodeGuard.shared.unlock(reason: "Exporter tes billets avec leurs codes") else { return } }
                            do {
                                exportedDocument = TicketJSONDocument(data: try library.exportData(includingCodes: exportCodes))
                                exporter = true
                            } catch { notice = error.localizedDescription }
                        }
                    } label: { Label("Exporter les billets en JSON", systemImage: "square.and.arrow.up") }
                    Text(exportCodes ? "L’export contiendra les codes des billets : toute personne qui a le fichier peut les présenter. Pour changer d’appareil, préfère la sauvegarde chiffrée (Mon espace › Sauvegarde)."
                                     : "Les codes des billets sont exclus. Les PDF et images ajoutés restent des documents séparés.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !library.documents.isEmpty {
                    Section("Documents originaux") {
                        ForEach(library.documents.sorted { $0.importedAt > $1.importedAt }) { document in
                            Button {
                                if let url = library.documentURL(document) { previewURL = url }
                                else { notice = "Ce document ne peut pas être ouvert. Sa référence a été conservée dans la bibliothèque." }
                            } label: {
                                HStack {
                                    Image(systemName: document.filename.hasSuffix(".pdf") ? "doc.richtext" : "photo")
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(document.title).lineLimit(2)
                                        Text(document.importedAt, format: .dateTime.day().month().year()).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                }
                OfficialTicketAccountsSection()
            }
            .navigationTitle("Mes billets et documents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fermer") { dismiss() } } }
            .fileImporter(isPresented: $importer, allowedContentTypes: [.json, .pdf, .png, .jpeg, .heic], allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    isImporting = true
                    // Security-scoped access remains open for the complete read/copy.
                    do {
                        let summary = try library.importFile(url)
                        onChange(library.tickets)
                        notice = summary.message
                    } catch { notice = error.localizedDescription }
                    isImporting = false
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError { notice = error.localizedDescription }
                }
            }
            .fileExporter(isPresented: $exporter, document: exportedDocument, contentType: .json, defaultFilename: "NextStop-billets") { result in
                switch result {
                case .success: notice = "L’export de vos billets a été enregistré."
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError { notice = error.localizedDescription }
                }
            }
            .quickLookPreview($previewURL)
            .fullScreenCover(isPresented: $scanning) {
                CameraCapture { image in
                    guard let data = image.jpegData(compressionQuality: 0.92) else { return }
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("billet-\(Int(Date().timeIntervalSince1970)).jpg")
                    do {
                        try data.write(to: url)
                        let summary = try library.importFile(url)
                        onChange(library.tickets)
                        notice = summary.message
                    } catch { notice = error.localizedDescription }
                }.ignoresSafeArea()
            }
            .sheet(item: $account) { TicketAccountConnectionView(session: store.accountSync.session(for: $0)) }
            .alert("Bibliothèque NextStop", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("OK") { notice = nil }
            } message: { Text(notice ?? "") }
        }
    }
}

struct OfficialTicketAccountsSection: View {
    var body: some View {
        Section("Comptes de billets") {
            Link(destination: URL(string: "https://www.sncf-connect.com/app/trips")!) {
                Label("Ouvrir mes billets SNCF Connect", systemImage: "arrow.up.forward.app")
            }
            Link(destination: URL(string: "https://www.maxjeune-tgvinoui.sncf/")!) {
                Label("Ouvrir mon espace MAX JEUNE", systemImage: "arrow.up.forward.app")
            }
            Text("Ces liens ouvrent votre navigateur. Pour synchroniser les billets dans NextStop, utilisez les boutons Synchroniser mes comptes en haut de cet écran.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}


/// Link with the OllivRail server: state and a test notification.
private struct ServerStatusSection: View {
    @State private var result: String?
    @State private var testing = false
    @State private var accounts: [String: String] = [:]
    var body: some View {
        Section("Serveur NextStop") {
            LabeledContent("État", value: !OllivRailServer.isConfigured ? "Non configuré"
                           : OllivRailServer.deviceToken == nil ? "En attente d’Apple" : "Connecté")
            Button {
                testing = true
                Task {
                    let ok = await OllivRailServer.test()
                    result = ok ? "Notification envoyée par le serveur." : "Le serveur n’a pas répondu."
                    testing = false
                }
            } label: {
                Label(testing ? "Envoi…" : "Tester une notification", systemImage: "bell.badge")
            }.disabled(testing || OllivRailServer.deviceToken == nil)
            if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
            LabeledContent("SNCF Connect", value: accounts["sncfConnect"] ?? (UserDefaults.standard.string(forKey: "ollivrail.upload.sncfConnect") ?? "Pas encore transmis au serveur"))
                .font(.caption)
            LabeledContent("MAX JEUNE", value: accounts["maxJeune"] ?? (UserDefaults.standard.string(forKey: "ollivrail.upload.maxJeune") ?? "Pas encore transmis au serveur"))
                .font(.caption)
        }
        .task { accounts = await OllivRailServer.accountsStatus() }
    }
}
