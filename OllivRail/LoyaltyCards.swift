import Foundation
import Combine
import ImageIO
import SwiftUI
import UIKit
import Vision
import PassKit

/// Only display values supplied with the user's original card image. This
/// record contains no login session, generated code, inferred number or expiry.
struct LoyaltyCardRecord: Codable {
    let version: Int
    let name: String
    let programTitle: String
    let membershipNumber: String?
    let birthDate: String?
    let barcodeFilename: String
    let savedAt: Date
}

struct StoredLoyaltyCard: Identifiable {
    let record: LoyaltyCardRecord
    let barcodeData: Data
    let artworkData: Data?
    let artworkUnavailable: Bool
    var id: String { "local-loyalty-card" }
}

enum LoyaltyCardError: LocalizedError {
    case incomplete, invalidRecord, invalidImage, unsafeFile, tooLarge
    var errorDescription: String? {
        switch self {
        case .incomplete: return "La carte est incomplète : ses informations ou son code sont absents. Les fichiers présents sont conservés."
        case .invalidRecord: return "Les informations de la carte sont illisibles. Le fichier est conservé."
        case .invalidImage: return "L’image originale du code ne peut pas être lue. Aucun code de remplacement n’a été créé."
        case .unsafeFile: return "Le fichier de la carte ne peut pas être ouvert à cet emplacement."
        case .tooLarge: return "Le fichier de la carte dépasse la taille prise en charge."
        }
    }
}

enum LoyaltyCardFiles {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OllivRailCards", isDirectory: true)
    }

    static func decodeRecord(_ data: Data) throws -> LoyaltyCardRecord {
        guard data.count <= 64 * 1024 else { throw LoyaltyCardError.tooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var date = formatter.date(from: text)
            if date == nil { formatter.formatOptions = [.withInternetDateTime]; date = formatter.date(from: text) }
            guard let date else { throw LoyaltyCardError.invalidRecord }
            return date
        }
        guard let value = try? decoder.decode(LoyaltyCardRecord.self, from: data),
              value.version == 1, value.barcodeFilename == "barcode.png",
              validText(value.name, maximum: 120), validText(value.programTitle, maximum: 120),
              value.savedAt.timeIntervalSince1970.isFinite,
              value.savedAt >= Date(timeIntervalSince1970: 946_684_800) else { throw LoyaltyCardError.invalidRecord }
        if let number = value.membershipNumber, !validText(number, maximum: 80) { throw LoyaltyCardError.invalidRecord }
        if let date = value.birthDate, !validText(date, maximum: 10) { throw LoyaltyCardError.invalidRecord }
        return value
    }

    static func load(directory: URL = defaultDirectory) throws -> StoredLoyaltyCard? {
        let manifest = directory.appendingPathComponent("card.json")
        let barcode = directory.appendingPathComponent("barcode.png")
        let files = FileManager.default
        let hasManifest = files.fileExists(atPath: manifest.path)
        let hasBarcode = files.fileExists(atPath: barcode.path)
        guard hasManifest || hasBarcode else { return nil }
        guard hasManifest && hasBarcode else { throw LoyaltyCardError.incomplete }
        let directoryValues = try directory.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard directoryValues.isSymbolicLink != true else { throw LoyaltyCardError.unsafeFile }
        let record = try decodeRecord(readRegularFile(manifest, maximum: 64 * 1024))
        let data = try readPNG(barcode)
        let artwork = directory.appendingPathComponent("artwork.png")
        var artworkData: Data?
        var artworkUnavailable = false
        if files.fileExists(atPath: artwork.path) {
            do { artworkData = try readPNG(artwork) }
            catch { artworkUnavailable = true }
        }
        return StoredLoyaltyCard(record: record, barcodeData: data, artworkData: artworkData,
                                 artworkUnavailable: artworkUnavailable)
    }

    private static func readPNG(_ url: URL) throws -> Data {
        let data = try readRegularFile(url, maximum: 8 * 1024 * 1024)
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (24...8000).contains(width), (24...8000).contains(height),
              width * height <= 16_000_000,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { throw LoyaltyCardError.invalidImage }
        return data
    }

    private static func validText(_ value: String, maximum: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.count <= maximum
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func readRegularFile(_ url: URL, maximum: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LoyaltyCardError.unsafeFile }
        guard let size = values.fileSize, size <= maximum else { throw LoyaltyCardError.tooLarge }
        let data = try Data(contentsOf: url)
        guard data.count <= maximum else { throw LoyaltyCardError.tooLarge }
        return data
    }
}

@MainActor final class LoyaltyCardStore: ObservableObject {
    @Published private(set) var card: StoredLoyaltyCard?
    @Published private(set) var errorMessage: String?
    /// Set to open the card's code full screen as soon as it is loaded.
    @Published var requestOpen = false
    private let directory: URL

    init(directory: URL = LoyaltyCardFiles.defaultDirectory) { self.directory = directory }

    func reload() {
        do {
            card = try LoyaltyCardFiles.load(directory: directory)
            errorMessage = nil
        } catch {
            card = nil
            errorMessage = (error as? LoyaltyCardError)?.errorDescription
                ?? "La carte enregistrée ne peut pas être lue pour le moment. Ses fichiers sont conservés."
        }
    }
}

struct LoyaltyCardsView: View {
    @ObservedObject var store: LoyaltyCardStore
    @State private var expandedCard: StoredLoyaltyCard?
    private let gold = Color.white

    var body: some View {
        VStack(spacing: 18) {
            if let card = store.card, let image = UIImage(data: card.barcodeData) {
                Text("Mes cartes").font(.title2.bold())
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { expandedCard = card } label: {
                    HStack(spacing: 14) {
                        VStack(spacing: 5) {
                            carrierMark("SNCFMark", width: 43, height: 23)
                            carrierMark("InouiMark", width: 53, height: 24)
                        }.frame(width: 58).accessibilityElement(children: .ignore).accessibilityLabel("SNCF TGV INOUI")
                        VStack(alignment: .leading, spacing: 6) {
                            Text(card.record.programTitle).font(.headline).foregroundStyle(.white)
                            Text(card.record.name).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    }.padding(18).frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
                        .background(RailTheme.card, in: RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.14)))
                }.buttonStyle(.plain)
                    .accessibilityLabel("Afficher ma carte Grand Voyageur Le Club")
                ClubPointsCard()

            } else {
                VStack(spacing: 12) {
                    Image(systemName: store.errorMessage == nil ? "creditcard" : "exclamationmark.triangle")
                        .font(.largeTitle).foregroundStyle(.secondary)
                    Text(store.errorMessage == nil ? "Aucune carte enregistrée" : "Carte indisponible").font(.headline)
                    Text(store.errorMessage ?? "Votre carte de fidélité apparaîtra ici lorsqu’elle sera enregistrée sur cet appareil.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if store.errorMessage != nil { Button("Réessayer") { store.reload() } }
                }.frame(maxWidth: .infinity).padding(.vertical, 36)
            }
        }.frame(maxWidth: .infinity)
            .onAppear(perform: openIfRequested)
            .onChange(of: store.requestOpen) { _, _ in openIfRequested() }
            .onChange(of: store.card != nil) { _, _ in openIfRequested() }
            .sheet(item: $expandedCard) { card in
                if let image = UIImage(data: card.barcodeData) {
                    LoyaltyCardCodeView(card: card.record, image: image, artworkData: card.artworkData)
                }
            }
    }

    private func openIfRequested() {
        guard store.requestOpen, let card = store.card else { return }
        store.requestOpen = false
        expandedCard = card
    }

    private func carrierMark(_ asset: String, width: CGFloat, height: CGFloat) -> some View {
        Color(red: 0.83, green: 0.72, blue: 0.43)
            .frame(width: width, height: height)
            .mask(Image(asset).resizable().scaledToFit()
                .contrast(3).brightness(-0.25).luminanceToAlpha())
    }

    private func cardIdentity(_ card: StoredLoyaltyCard, artworkWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let artworkData = card.artworkData, let artwork = UIImage(data: artworkData) {
                Image(uiImage: artwork).resizable().scaledToFit()
                    .frame(maxWidth: artworkWidth)
                    .clipShape(RoundedRectangle(cornerRadius: artworkWidth * 14 / 300, style: .continuous))
                    .accessibilityLabel(card.record.programTitle)
            } else {
                Text(card.record.programTitle)
                    .font(.system(.title2, design: .serif, weight: .medium))
                    .foregroundStyle(gold).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(card.record.name).font(.headline).foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                if let number = card.record.membershipNumber {
                    Text("N° \(number)").font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }.frame(maxWidth: artworkWidth, alignment: .leading)
    }

    private func barcodeButton(_ card: StoredLoyaltyCard, image: UIImage) -> some View {
        Button { expandedCard = card } label: {
            VStack(spacing: 10) {
                Image(uiImage: crispLoyaltyCode(image)).resizable().interpolation(.none).scaledToFit()
                    .frame(width: 208, height: 208)
                    .padding(16).background(.white, in: RoundedRectangle(cornerRadius: 12))
                Label("Afficher le code en grand", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(gold)
                    .fixedSize(horizontal: false, vertical: true)
            }.frame(width: 240)
        }.buttonStyle(.plain)
            .accessibilityLabel("Afficher le code original de la carte en grand")
    }
}

private struct LoyaltyCardCodeView: View {
    let card: LoyaltyCardRecord
    let image: UIImage
    let artworkData: Data?
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var previousScale: CGFloat = 1

    var body: some View {
        ScrollView {
            PremiumLoyaltyPass(card: card, image: image, artworkData: artworkData, expanded: true)
                .padding(.horizontal, 24).padding(.top, 64).padding(.bottom, 16)
                .frame(maxWidth: .infinity)
            AddClubCardToWallet(card: card, image: image).padding(.horizontal, 24).padding(.bottom, 24)
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).padding(12)
                    .background(.white.opacity(0.10), in: Circle())
            }.accessibilityLabel("Fermer").padding(16)
        }
        .foregroundStyle(.white)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(.black)
    }
}

private struct PremiumLoyaltyPass: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var numberVisible = false
    let card: LoyaltyCardRecord
    let image: UIImage
    let artworkData: Data?
    var expanded = false
    private let gold = Color(red: 0.83, green: 0.72, blue: 0.43)
    var body: some View {
        VStack(spacing: expanded ? 22 : 14) {
            Image("ClubLogo").resizable().scaledToFit().frame(width: 180, height: 78)
                .accessibilityLabel(card.programTitle)
            Image(uiImage: crispLoyaltyCode(image)).resizable().interpolation(.none).scaledToFit()
                .frame(width: expanded ? 208 : 160, height: expanded ? 208 : 160).padding(expanded ? 36 : 12)
                .background(.white, in: RoundedRectangle(cornerRadius: 18))
                .accessibilityLabel("Code original de la carte")
            VStack(spacing: 8) {
                Text(card.name).font(.system(size: expanded ? 17 : 14, weight: .medium))
                if let birthDate = card.birthDate {
                    Text(birthDate).font(.caption.monospacedDigit())
                }
                if let number = card.membershipNumber {
                    Button {
                        numberVisible.toggle()
                    } label: {
                        Text("N° " + number).font(.caption.monospacedDigit())
                            .blur(radius: numberVisible ? 0 : 5)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(numberVisible ? "Numéro de carte : " + number : "Numéro de carte masqué")
                    .accessibilityHint(numberVisible ? "Toucher pour masquer" : "Toucher pour afficher")
                }
            }.foregroundStyle(gold).frame(maxWidth: .infinity)
        }
        .padding(expanded ? 22 : 18).frame(maxWidth: expanded ? 360 : 280)
        .background(Color(red: 32.0 / 255, green: 33.0 / 255, blue: 26.0 / 255), in: RoundedRectangle(cornerRadius: 26))
        .onDisappear { numberVisible = false }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { numberVisible = false }
        }
    }
}


private func crispLoyaltyCode(_ image: UIImage) -> UIImage {
    guard let source = image.cgImage else { return image }
    let width = source.width, height = source.height
    var pixels = [UInt8](repeating: 255, count: width * height)
    let binary: CGImage? = pixels.withUnsafeMutableBytes { buffer in
        guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        for index in 0..<buffer.count { buffer[index] = buffer[index] < 128 ? 0 : 255 }
        return context.makeImage()
    }
    guard let binary else { return image }
    func payload(_ cgImage: CGImage) -> Data? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.aztec]
        guard (try? VNImageRequestHandler(cgImage: cgImage).perform([request])) != nil,
              let observation = request.results?.first,
              let descriptor = observation.barcodeDescriptor as? CIAztecCodeDescriptor else { return nil }
        return descriptor.errorCorrectedPayload
    }
    guard let originalPayload = payload(source), payload(binary) == originalPayload else { return image }
    guard let context = CGContext(data: nil, width: width * 8, height: height * 8,
        bitsPerComponent: 8, bytesPerRow: width * 8, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return image }
    context.interpolationQuality = .none
    context.draw(binary, in: CGRect(x: 0, y: 0, width: width * 8, height: height * 8))
    guard let enlarged = context.makeImage() else { return image }
    return UIImage(cgImage: enlarged)
}


// MARK: - Ajouter la carte à Cartes (Wallet)

/// Reads the card's own barcode (Vision), asks the NextStop server to sign a
/// Wallet store card with it, then offers it to Wallet. Nothing is invented:
/// if the code cannot be read exactly, no card is created.
struct AddClubCardToWallet: View {
    let card: LoyaltyCardRecord
    let image: UIImage
    @State private var pass: PKPass?
    @State private var busy = false
    @State private var error: String?
    @State private var presenting = false

    var body: some View {
        VStack(spacing: 8) {
            if PKAddPassesViewController.canAddPasses() {
                Button { Task { await prepare() } } label: {
                    HStack(spacing: 8) {
                        if busy { ProgressView().tint(.black) } else { Image(systemName: "wallet.pass.fill") }
                        Text("Ajouter à Cartes").fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 13)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.black)
                }.buttonStyle(.plain).disabled(busy)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.orange).multilineTextAlignment(.center) }
        }
        .sheet(isPresented: $presenting) {
            if let pass { AddPassSheet(pass: pass).ignoresSafeArea() }
        }
    }

    private func prepare() async {
        busy = true; error = nil
        defer { busy = false }
        guard let code = await Self.readBarcode(image) else {
            error = "Le code de la carte n’a pas pu être lu exactement : aucune carte n’a été créée."
            return
        }
        guard let token = OllivRailServer.deviceToken else { error = "Serveur NextStop non configuré."; return }
        guard let data = await OllivRailServer.clubPass([
            "deviceToken": token, "name": card.name, "number": card.membershipNumber ?? "",
            "programTitle": card.programTitle, "barcodeMessage": code.message, "barcodeFormat": code.format]
            .merging(Self.pointsFields(), uniquingKeysWith: { a, _ in a })) else {
            error = "Le serveur n’a pas pu créer la carte. Réessaie plus tard."
            return
        }
        guard let made = try? PKPass(data: data) else { error = "La carte reçue n’est pas valide."; return }
        pass = made; presenting = true
    }

    /// Le Club points read from the TGV INOUI space, shown on the back of the Wallet card.
    static func pointsFields() -> [String: Any] {
        guard let i = ClubPoints.shared.info else { return [:] }
        var out: [String: Any] = ["pointsPrime": i.prime]
        if let s = i.status { out["pointsStatus"] = s }
        if let n = i.statusName { out["status"] = n }
        if let u = i.until { out["statusUntil"] = u }
        return out
    }

    /// Exact payload and symbology of the card's barcode, or nil.
    static func readBarcode(_ image: UIImage) async -> (message: String, format: String)? {
        guard let cg = image.cgImage else { return nil }
        return await withCheckedContinuation { continuation in
            let request = VNDetectBarcodesRequest { request, _ in
                let found = (request.results as? [VNBarcodeObservation])?.first { $0.payloadStringValue?.isEmpty == false }
                guard let found, let message = found.payloadStringValue else { continuation.resume(returning: nil); return }
                let format: String?
                switch found.symbology {
                case .qr, .microQR: format = "qr"
                case .aztec: format = "aztec"
                case .pdf417, .microPDF417: format = "pdf417"
                case .code128: format = "code128"
                default: format = nil
                }
                continuation.resume(returning: format.map { (message, $0) })
            }
            do { try VNImageRequestHandler(cgImage: cg).perform([request]) } catch { continuation.resume(returning: nil) }
        }
    }
}

private struct AddPassSheet: UIViewControllerRepresentable {
    let pass: PKPass
    func makeUIViewController(context: Context) -> UIViewController {
        PKAddPassesViewController(pass: pass) ?? UIViewController()
    }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
