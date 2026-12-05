import SwiftUI
import WebKit

// Login stays on the provider's website. Only whitelisted ticket responses are
// passed to native code; authentication requests, headers and cookies are not.
enum TicketAccountProvider: String, CaseIterable, Identifiable {
    case sncfConnect, maxJeune
    var id: String { rawValue }
    var title: String { self == .sncfConnect ? "SNCF Connect" : "MAX JEUNE" }
    var host: String { self == .sncfConnect ? "www.sncf-connect.com" : "www.maxjeune-tgvinoui.sncf" }
    // MAX's official frontend registers /mes-voyages under its optional brand
    // route and protects it with its own account guard. The marketing homepage
    // does not load reservation data when the session is already signed in.
    var startURL: URL { URL(string: "https://" + host + (self == .sncfConnect ? "/trips" : "/mes-voyages"))! }
    var dataStoreID: UUID {
        UUID(uuidString: self == .sncfConnect ? "F5F1AA42-69C6-4F26-843F-1D287C674B01" : "F5F1AA42-69C6-4F26-843F-1D287C674B02")!
    }
    func permitsNavigation(_ url: URL) -> Bool {
        if url.absoluteString == "about:blank" { return true }
        guard url.scheme == "https", url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        // These domains are the official account and Mon Identifiant SNCF flow.
        let roots = ["sncf-connect.com", "monidentifiant.sncf", "maxjeune-tgvinoui.sncf"]
        return roots.contains { host == $0 || host.hasSuffix("." + $0) }
    }
    func permitsCapture(path: String) -> Bool {
        switch self {
        case .sncfConnect:
            let normalized = path.hasPrefix("/bff/") ? String(path.dropFirst(4)) : path
            return normalized == "/api/v3/trips" ||
                normalized.range(of: #"^/api/v3/trip/[^/]+$"#, options: .regularExpression) != nil
        case .maxJeune:
            return ["/api/public/reservation/travel-consultation", "/api/public/reservation/get-travel", "/api/public/reservation/print-travel"].contains(path)
        }
    }
}

struct TicketCaptureResult { let ids: [String]; let warning: String? }

@MainActor final class TicketAccountSync: ObservableObject {
    let store: TicketSyncStore
    private var sessions: [TicketAccountProvider: TicketAccountSession] = [:]
    private let sncf = SNCFTicketDecoder()
    private let maxJeune = MaxJeuneTicketDecoder()
    private let onUpdate: () -> Void
    private var lastAutomaticAttempt = Date.distantPast

    init(store: TicketSyncStore, onUpdate: @escaping () -> Void) {
        self.store = store; self.onUpdate = onUpdate
    }
    func session(for provider: TicketAccountProvider) -> TicketAccountSession {
        if let session = sessions[provider] { return session }
        let session = TicketAccountSession(provider: provider) { [weak self] path, fields, data in
            guard let self else { throw CocoaError(.userCancelled) }
            if provider == .maxJeune { self.maxJeune.hydrateCodes(from: self.store.currentTickets) }
            let records = try provider == .sncfConnect
                ? self.sncf.ingest(path: path, requestFields: fields, data: data)
                : self.maxJeune.ingest(path: path, requestFields: fields, data: data)
            let warning = provider == .sncfConnect ? self.sncf.lastWarning : self.maxJeune.lastMessage
            let observed = Date(timeIntervalSince1970: Double(fields["_requestStartedAt"] ?? "") ?? Date().timeIntervalSince1970)
            if provider == .maxJeune, path.hasSuffix("/travel-consultation"),
               let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: "Europe/Paris")
                formatter.dateFormat = "yyyy-MM-dd"
                let keys = list.compactMap { row -> String? in
                    guard let reservation = (row["dvNumber"] ?? row["orderId"]) as? String,
                          let item = row["serviceItemId"] as? String else { return nil }
                    return reservation + "|" + item
                }
                // An empty answer (expired session, glitch) is never taken as
                // proof that every booking vanished.
                if let since = formatter.date(from: fields["startDate"] ?? "2000-01-01"), !list.isEmpty, keys.count == list.count {
                    try self.store.reconcileMaxList(present: Set(keys), since: since, observedAt: observed)
                    // MAX can list a new booking several minutes after SNCF Connect:
                    // an SNCF Connect copy is no longer removed just for being absent.
                    self.onUpdate()
                }
            }
            if provider == .sncfConnect, path.contains("/api/v3/trip") {
                // An exchange keeps the trip ID but replaces its segments.
                let complete = records.filter { !self.sncf.incompleteTripIDs.contains($0.reservationID) }
                try self.store.reconcileSNCFSegments(fresh: complete, observedAt: observed)
            }
            if provider == .sncfConnect, path.hasSuffix("/api/v3/trips"),
               let filter = fields["statusFilter"], ["ALL", "UPCOMING"].contains(filter),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let trips = root["trips"] as? [[String: Any]] {
                let passed = root["passedTrips"] as? [[String: Any]] ?? []
                // Cards and passes have no "trip": they say nothing about bookings.
                let entries = (trips + passed).filter { $0["trip"] != nil }
                let ids = entries.compactMap { ($0["trip"] as? [String: Any])?["id"] as? String }
                if !ids.isEmpty, ids.count == entries.count {
                    try self.store.reconcileSNCFList(present: Set(ids), filter: filter, observedAt: observed)
                    self.onUpdate()
                }
            }
            let fresh = records.filter { record in
                guard TicketSyncStore.accepts(record) else { return false }
                guard let previous = self.store.metadata(forTicketID: record.id)?.observedAt else { return true }
                return (record.observedAt ?? observed) >= previous
            }
            let accepted = try self.store.applyPartial(providerID: provider.rawValue, fetchedAt: Date(), tickets: fresh.map { $0.observed(at: $0.observedAt ?? observed) })
            if accepted > 0 { self.onUpdate() }
            return TicketCaptureResult(ids: accepted > 0 ? fresh.map(\.id) : [], warning: warning)
        }
        sessions[provider] = session
        return session
    }
    private var manualRefreshMarker: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OllivRailAccountSync/wait-for-manual-refresh")
    }
    func refreshManually() async -> String {
        try? FileManager.default.removeItem(at: manualRefreshMarker)
        let connected = TicketAccountProvider.allCases.filter { store.snapshots[$0.rawValue] != nil }
        guard !connected.isEmpty else { return "Connectez SNCF Connect et MAX JEUNE depuis Gérer." }
        let active = connected.map { session(for: $0) }
        for session in active where !session.isPresented { session.refresh(inBackground: true) }
        while active.contains(where: { $0.loading }) {
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return "Synchronisation interrompue." }
        }
        // The official pages are sometimes slow to answer: retry once before reporting.
        let failed = active.filter { !$0.isPresented && $0.receivedCount == 0 && !$0.listAnswered && !$0.needsLogin }
        for session in failed { session.refresh(inBackground: true) }
        while failed.contains(where: { $0.loading }) {
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return "Synchronisation interrompue." }
        }
        onUpdate()
        return active.map { session in
            session.provider.title + " : " + (session.receivedCount > 0 || session.listAnswered ? "actualisé"
                : session.needsLogin ? "déconnecté, reconnecte-toi dans Gérer (billets enregistrés conservés)"
                : "pas de réponse du site, réessaie dans un instant (billets enregistrés conservés)")
        }.joined(separator: " · ")
    }

    func refreshConnectedAccounts() {
        guard !FileManager.default.fileExists(atPath: manualRefreshMarker.path) else { return }
        guard Date().timeIntervalSince(lastAutomaticAttempt) > 300 else { return }
        lastAutomaticAttempt = Date()
        for provider in TicketAccountProvider.allCases where store.snapshots[provider.rawValue] != nil {
            let session = session(for: provider)
            if !session.isPresented { session.refresh(inBackground: true) }
        }
    }
}

@MainActor final class TicketAccountSession: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let provider: TicketAccountProvider
    @Published private(set) var message = "Connectez-vous sur le site officiel pour récupérer vos billets."
    @Published private(set) var pageHost = ""
    @Published private(set) var loading = false
    @Published private(set) var receivedCount = 0
    /// True as soon as the official list of trips has answered, even when it
    /// contains nothing new: the refresh is then complete for the user.
    @Published private(set) var listAnswered = false
    /// The official site shows its sign-in page: the account session has expired.
    @Published private(set) var needsLogin = false
    @Published private(set) var lastReceipt: Date?
    @Published private(set) var needsAttention = false
    @Published private(set) var parseWarning: String?
    @Published private(set) var probes: [String] = []
    func recordProbe(_ body: [String: Any]) {
        if body["full"] as? Bool == true {
            // Discovery only: never keep request headers or responses on disk.
            UserDefaults.standard.removeObject(forKey: "ollivrail.vehicleProbe")
            return
        }
        guard let path = body["path"] as? String else { return }
        let hit = (body["hit"] as? String ?? "").prefix(420)
        let size = body["size"] as? Int ?? 0
        let line = path + " (\(size / 1024) Ko)" + (hit.isEmpty ? "" : "\n   " + hit)
        if !probes.contains(line) { probes.insert(line, at: 0); probes = Array(probes.prefix(30)) }
    }
    private(set) var isPresented = false
    private let receive: (String, [String: String], Data) throws -> TicketCaptureResult
    private var timeout: Task<Void, Never>?
    private var acceptsResponses = false
    private var capturedIDs = Set<String>()
    private var receivedIDs = Set<String>()
    private var generation = UUID().uuidString
    private var latestSequence: [String: Int] = [:]
    private var latestStartedAt: [String: Double] = [:]
    private var proxy: WeakTicketMessageHandler?

    lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: provider.dataStoreID)
        let proxy = WeakTicketMessageHandler(owner: self)
        self.proxy = proxy
        config.userContentController.add(proxy, name: "ollivrailTickets")
        config.userContentController.addUserScript(WKUserScript(source: Self.captureScript(provider, generation: generation), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        view.navigationDelegate = self; view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.isOpaque = false
        return view
    }()

    init(provider: TicketAccountProvider, receive: @escaping (String, [String: String], Data) throws -> TicketCaptureResult) {
        self.provider = provider; self.receive = receive; super.init()
    }
    func present() {
        isPresented = true
        refresh(inBackground: false)
    }
    func dismiss() {
        isPresented = false
        suspend()
    }
    func refresh(inBackground: Bool = false) {
        guard !loading else { return }
        timeout?.cancel(); acceptsResponses = true
        receivedCount = 0; listAnswered = false; needsLogin = false; receivedIDs = []; capturedIDs = []; latestSequence = [:]; latestStartedAt = [:]; parseWarning = nil; needsAttention = false; loading = true
        generation = UUID().uuidString
        webView.configuration.userContentController.removeAllUserScripts()
        webView.configuration.userContentController.addUserScript(WKUserScript(source: Self.captureScript(provider, generation: generation), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        message = "Ouverture de vos voyages sur le site officiel…"
        webView.load(URLRequest(url: provider.startURL))
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(inBackground ? 30 : 75)) } catch { return }
            guard let self else { return }
            self.loading = false
            if self.receivedCount == 0 && !self.listAnswered {
                self.needsAttention = true
                self.message = "Aucun billet lisible reçu. Connectez-vous puis ouvrez vos voyages sur le site ci-dessous."
            }
            if inBackground && !self.isPresented { self.suspend() }
        }
    }
    private var templates: [String: [String: Any]] = [:]
    private var lastSessionUpload = Date.distantPast
    private var lastCookieFingerprint = 0
    func recordTemplate(_ body: [String: Any]) {
        guard let kind = body["kind"] as? String, ["list", "refresh"].contains(kind),
              let path = body["path"] as? String, path.hasPrefix("/") else { return }
        let headers = (body["headers"] as? String)
            .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] } ?? [:]
        note("requête officielle repérée")
        templates[kind] = ["method": body["method"] as? String ?? "GET", "path": path,
                           "headers": headers.filter { $0.key.lowercased() != "cookie" },
                           "body": body["body"] as? String ?? ""]
    }
    /// Gives the server this signed-in session so it checks the tickets every 5 min.
    private func note(_ text: String) {
        UserDefaults.standard.set(text, forKey: "ollivrail.upload." + provider.rawValue)
    }
    func uploadSessionIfNeeded() async {
        guard OllivRailServer.isConfigured else { note("serveur non configuré"); return }
        guard templates["list"] != nil else { note("requête officielle pas encore repérée"); return }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        // Renvoyer aussitôt une session renouvelée par le site (nouveaux cookies),
        // sinon au plus toutes les 30 min.
        let fingerprint = cookies.filter { $0.domain.contains("sncf") }
            .map { $0.name + "=" + $0.value }.sorted().joined(separator: ";").hashValue
        guard fingerprint != lastCookieFingerprint || Date().timeIntervalSince(lastSessionUpload) > 1800 else { return }
        lastSessionUpload = Date(); lastCookieFingerprint = fingerprint
        let relevant: [[String: Any]] = cookies.filter { $0.domain.contains("sncf") }.map { cookie in
            var entry: [String: Any] = ["name": cookie.name, "value": cookie.value, "domain": cookie.domain]
            if let expires = cookie.expiresDate { entry["expires"] = expires.timeIntervalSince1970 }
            return entry
        }
        let agent = (try? await webView.evaluateJavaScript("navigator.userAgent") as? String) ?? ""
        let ok = await OllivRailServer.uploadSession(provider: provider.rawValue, cookies: relevant, templates: templates, userAgent: agent)
        note(ok ? "envoyé au serveur (\(relevant.count) cookies)" : "échec de l’envoi au serveur")
        if !ok { lastSessionUpload = .distantPast; lastCookieFingerprint = 0 }
    }
    /// Tickets list fetched by the server, decoded exactly like a capture.
    func ingestFromServer(path: String, requestBody: String, data: Data, fetchedAt: Double) {
        var fields: [String: String] = [:]
        if let object = try? JSONSerialization.jsonObject(with: Data(requestBody.utf8)) as? [String: Any] {
            for key in ["startDate", "statusFilter", "marketingCarrierRef", "trainNumber", "departureDateTime", "orderId", "serviceItemId"] {
                if let value = object[key] { fields[key] = "\(value)" }
            }
        }
        fields["_requestStartedAt"] = String(fetchedAt)
        guard let result = try? receive(path, fields, data) else { return }
        listAnswered = true; lastReceipt = Date()
        receivedCount = max(receivedCount, result.ids.count)
    }
    private var loadingCompositions = false
    /// Train composition (rame, voitures, picture) from SNCF Connect's own
    /// "Voir + de détails" request, made inside the signed-in official page.
    func loadCompositions() async {
        guard provider == .sncfConnect, !loadingCompositions else { return }
        loadingCompositions = true; defer { loadingCompositions = false }
        for request in TrainCompositionStore.pendingRequests() {
            var payload: [String: String] = ["number": request.train, "date": request.date]
            if let o = request.origin { payload["origin"] = o }
            if let d = request.destination { payload["destination"] = d }
            let script = """
            const h = window.__olBffHeaders;
            if (!h) return 'NOHEADERS';
            const headers = {...h}; delete headers['content-length'];
            headers['content-type'] = 'application/json'; headers['accept'] = 'application/json';
            const call = body => fetch('/bff/api/v1/vehicle/detail', {method: 'POST', credentials: 'include', headers, body: JSON.stringify(body)});
            let r = await call(payload);
            if (!r.ok && (payload.origin || payload.destination)) r = await call({number: payload.number, date: payload.date});
            if (!r.ok) return 'HTTP ' + r.status + ' ' + (await r.text()).slice(0, 160);
            return await r.text();
            """
            let result: String
            do { result = (try await webView.callAsyncJavaScript(script, arguments: ["payload": payload], contentWorld: .page) as? String) ?? "nil" }
            catch { result = "JS " + error.localizedDescription }
            let saved = result.hasPrefix("{") && TrainCompositionStore.save(response: Data(result.utf8), train: request.train, date: request.date)
            probes.insert("COMPO \(request.train) \(request.date) o=\(request.origin ?? "-") d=\(request.destination ?? "-") → " + (saved ? "OK" : String(result.prefix(200))), at: 0)
        }
    }
    private func suspend() {
        timeout?.cancel(); timeout = nil; acceptsResponses = false; loading = false
        webView.stopLoading()
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == false, let url = action.request.url, url.scheme == "https", url.port == nil || url.port == 443 {
            decisionHandler(.allow); return
        }
        guard let url = action.request.url, provider.permitsNavigation(url) else {
            // An optional app/deep link or auxiliary frame must not abort the
            // official page or the account refresh already in progress.
            decisionHandler(.cancel); return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageHost = webView.url?.host ?? ""
        if pageHost != provider.host && !pageHost.isEmpty && pageHost.contains("monidentifiant") {
            needsLogin = true
        }
        if pageHost == provider.host {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard let self, self.receivedCount == 0, !self.listAnswered else { return }
                let text = (try? await webView.evaluateJavaScript("document.body ? document.body.innerText.slice(0, 4000) : ''") as? String) ?? ""
                if text.contains("Connectez-vous à votre compte") || text.contains("Identifiez-vous") || text.contains("Me connecter") {
                    self.needsLogin = true
                    self.message = "Session expirée : connectez-vous ci-dessous pour reprendre la synchronisation."
                    if !self.isPresented { self.timeout?.cancel(); self.loading = false; self.needsAttention = true }
                }
            }
        }
        if pageHost == provider.host && receivedCount == 0 {
            message = "Connectez-vous, puis affichez vos voyages. Les billets reconnus seront ajoutés automatiquement."
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        timeout?.cancel(); loading = false; needsAttention = true
        message = "Le site ne s’est pas chargé. Vérifiez votre connexion puis réessayez."
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        timeout?.cancel(); loading = false; needsAttention = true
        message = "La page de connexion s’est fermée. Appuyez sur Synchroniser pour la rouvrir."
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, let url = action.request.url, provider.permitsNavigation(url) { webView.load(action.request) }
        return nil
    }
    fileprivate func handle(_ event: WKScriptMessage) {
        guard acceptsResponses, event.frameInfo.isMainFrame,
              event.frameInfo.securityOrigin.protocol == "https",
              [0, 443].contains(event.frameInfo.securityOrigin.port),
              event.frameInfo.securityOrigin.host.lowercased() == provider.host,
              let object = event.body as? [String: Any],
              object["generation"] as? String == generation,
              let documentID = object["documentID"] as? String, UUID(uuidString: documentID) != nil,
              let sequence = object["sequence"] as? Int, sequence > 0,
              let startedAt = object["startedAt"] as? Double, startedAt.isFinite,
              startedAt <= Date().timeIntervalSince1970 + 5,
              Date().timeIntervalSince1970 - startedAt < 300,
              let urlText = object["url"] as? String, let url = URL(string: urlText),
              url.scheme == "https", url.port == nil || url.port == 443, url.host?.lowercased() == provider.host,
              provider.permitsCapture(path: url.path),
              let body = object["body"] as? String, body.utf8.count <= 16 * 1024 * 1024,
              let data = body.data(using: .utf8) else { return }
        var fields = (object["requestFields"] as? [String: String] ?? [:]).filter {
            ["startDate", "statusFilter", "marketingCarrierRef", "trainNumber", "departureDateTime", "orderId", "serviceItemId"].contains($0.key)
        }
        let scope = url.path + String(data: (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data(), encoding: .utf8)!
        let documentScope = documentID + scope
        guard sequence >= (latestSequence[documentScope] ?? 0), startedAt >= (latestStartedAt[scope] ?? 0) else { return }
        latestSequence[documentScope] = sequence; latestStartedAt[scope] = startedAt
        fields["_requestStartedAt"] = String(startedAt)
        let key = generation + "|" + documentID + "|" + String(sequence) + "|" + url.path
        guard !capturedIDs.contains(key) else { return }
        do {
            let result = try receive(url.path, fields, data)
            parseWarning = result.warning
            let ids = result.ids
            let isList = url.path.hasSuffix("/api/v3/trips") || url.path.hasSuffix("/travel-consultation")
            if isList { Task { [weak self] in await self?.uploadSessionIfNeeded() } }
            if isList && provider == .sncfConnect {
                Task { [weak self] in await self?.loadCompositions() }
            }
            if isList {
                // The list is the source of truth: finish the refresh now. Detail
                // pages that keep loading still update tickets in the background.
                listAnswered = true; lastReceipt = Date(); loading = false; needsAttention = false
            }
            guard !ids.isEmpty else {
                if isList { message = "Vos voyages sont à jour."; return }
                if receivedCount == 0 { message = "Réponse reçue, sans nouveau billet lisible. Ouvrez le détail d’un voyage si nécessaire." }
                return
            }
            capturedIDs.insert(key)
            receivedIDs.formUnion(ids); receivedCount = receivedIDs.count
            lastReceipt = Date(); loading = false; needsAttention = false
            message = "\(receivedCount) billet(s) reçu(s) et enregistré(s) pendant cette ouverture."
        } catch {
            loading = false; needsAttention = true
            message = "La réponse n’a pas pu être enregistrée. Vos billets précédents sont conservés."
        }
    }

    static func captureScript(_ provider: TicketAccountProvider, generation: String) -> String {
        let host = provider.host
        let kind = provider.rawValue
        return #"""
        (() => {
          if (location.protocol !== 'https:' || location.hostname !== '\#(host)' || window.__ollivrailTicketCapture) return;
          window.__ollivrailTicketCapture = true;
          let nextSequence = 0;
          const documentID = crypto.randomUUID();
          const stamp = () => ({generation: '\#(generation)', documentID, sequence: ++nextSequence, startedAt: Date.now() / 1000});
          const match = input => {
            try {
              const u = new URL(input, location.href);
              if (u.protocol !== 'https:' || u.port !== '' || u.hostname !== '\#(host)') return null;
              const p = u.pathname;
              const allowed = '\#(kind)' === 'sncfConnect'
                ? /^(?:\/bff)?\/api\/v3\/(?:trips|trip\/[^/]+)$/.test(p)
                : ['/api/public/reservation/travel-consultation','/api/public/reservation/get-travel','/api/public/reservation/print-travel'].includes(p);
              return allowed ? u : null;
            } catch { return null; }
          };
          const fields = body => {
            try {
              const source = typeof body === 'string' ? JSON.parse(body) : {};
              const result = {};
              for (const key of ['startDate', 'statusFilter','marketingCarrierRef','trainNumber','departureDateTime','orderId','serviceItemId']) {
                if (typeof source[key] === 'string' || typeof source[key] === 'number') result[key] = String(source[key]);
              }
              return result;
            } catch { return {}; }
          };
          const send = (url, text, requestFields, capture) => {
            if (!text || text.length > 16000000) return;
            try {
              const value = JSON.parse(text);
              if (!value || typeof value !== 'object') return;
              window.webkit.messageHandlers.ollivrailTickets.postMessage({url: url.origin + url.pathname, body: text, requestFields, ...capture});
            } catch {}
          };
          // Expand only the official read-only list requests, preserving the
          // site's existing authentication and every other request unchanged.
          const historyBody = (target, body) => {
            if (!target || typeof body !== 'string') return body;
            try {
              const value = JSON.parse(body);
              if (target.pathname.endsWith('/api/v3/trips') && ['UPCOMING','PASSED','ALL'].includes(value.statusFilter)) {
                value.statusFilter = 'ALL';
              } else if (target.pathname === '/api/public/reservation/travel-consultation') {
                return body; // Preserve MAX's official history window; omitting it returns only recent bookings.
              } else return body;
              return JSON.stringify(value);
            } catch { return body; }
          };
          // Temporary discovery: report which same-site JSON answers mention the
          // train composition (rame, voitures), to wire it into the decoder.
          const headersOf = h => { try { return Object.fromEntries(new Headers(h || {}).entries()); } catch { return {}; } };
          const probe = (raw, pending, init, req) => {
            try {
              const u = new URL(raw, location.href);
              pending.then(async response => {
                if (!(response.headers.get('content-type') || '').includes('json')) return;
                const text = await response.clone().text();
                report(u, text);
                if (u.pathname.includes('/vehicle/')) {
                  let body = typeof init?.body === 'string' ? init.body : '';
                  let headers = headersOf(init?.headers);
                  if (req instanceof Request) { try { body = body || await req.clone().text(); headers = {...headersOf(req.headers), ...headers}; } catch {} }
                  window.webkit.messageHandlers.ollivrailTickets.postMessage({probe: true, full: true, path: u.pathname,
                    method: (init?.method || (req instanceof Request ? req.method : 'GET')), query: u.search, body, headers: JSON.stringify(headers), response: text});
                }
              }).catch(() => {});
            } catch {}
          };
          const report = (u, text) => {
            try {
              {
                const m = /(voiture|oceane|dasye|composition|rolling|coach|vehicle)/i.exec(text);
                window.webkit.messageHandlers.ollivrailTickets.postMessage({probe: true, path: u.hostname + u.pathname,
                  size: text.length, hit: m ? text.slice(Math.max(0, m.index - 160), m.index + 260) : ''});
              }
            } catch {}
          };
          const originalFetch = window.fetch;
          window.fetch = async function(input, init) {
            const target = match(typeof input === 'string' || input instanceof URL ? input : input.url);
            if (target) {
              if (typeof init?.body === 'string') init = {...init, body: historyBody(target, init.body)};
              else if (input instanceof Request && !init?.body && input.method === 'POST') {
                try { input = new Request(input, {body: historyBody(target, await input.clone().text())}); } catch {}
              }
            }
            const capture = target ? stamp() : null;
            let metadata = Promise.resolve(fields(init?.body));
            if (target && !init?.body && input instanceof Request) {
              try { metadata = input.clone().text().then(fields).catch(() => ({})); } catch {}
            }
            try {
              const tu = new URL(typeof input === 'string' || input instanceof URL ? String(input) : input.url, location.href);
              const kind = /(\/api\/v3\/trips|\/travel-consultation)$/.test(tu.pathname) ? 'list' : (/\/authenticate\/refresh$/.test(tu.pathname) ? 'refresh' : null);
              if (kind && tu.hostname === location.hostname) {
                let tb = typeof init?.body === 'string' ? init.body : '';
                if (!tb && input instanceof Request) { try { tb = await input.clone().text(); } catch {} }
                window.webkit.messageHandlers.ollivrailTickets.postMessage({template: true, kind,
                  method: String(init?.method || (input instanceof Request ? input.method : 'GET')).toUpperCase(),
                  path: tu.pathname + tu.search, body: tb,
                  headers: JSON.stringify({...headersOf(input instanceof Request ? input.headers : null), ...headersOf(init?.headers)})});
              }
            } catch {}
            const result = originalFetch.call(this, input, init);
            probe(typeof input === 'string' || input instanceof URL ? String(input) : input.url, result, init, input);
            try {
              const u = new URL(typeof input === 'string' || input instanceof URL ? String(input) : input.url, location.href);
              if (u.hostname === location.hostname && u.pathname.startsWith('/bff/')) {
                const h = {...headersOf(input instanceof Request ? input.headers : null), ...headersOf(init?.headers)};
                if (h['x-bff-key']) window.__olBffHeaders = h;
              }
            } catch {}
            if (target) result.then(async response => {
              const finalTarget = match(response.url);
              if (response.ok && finalTarget?.pathname === target.pathname && (response.headers.get('content-type') || '').includes('json')) {
                const text = await response.clone().text(); send(finalTarget, text, await metadata, capture);
              }
            }).catch(() => {});
            return result;
          };
          const open = XMLHttpRequest.prototype.open, sendXHR = XMLHttpRequest.prototype.send;
          const tracked = new WeakMap();
          const setHeader = XMLHttpRequest.prototype.setRequestHeader;
          XMLHttpRequest.prototype.setRequestHeader = function(k, v) { try { (this.__olHeaders = this.__olHeaders || {})[k] = v; } catch {} return setHeader.apply(this, arguments); };
          XMLHttpRequest.prototype.open = function(method, url) {
            try { this.__olMethod = method; this.__olURL = String(url); } catch {}
            const target = match(url);
            if (target) tracked.set(this, {target}); else tracked.delete(this);
            return open.apply(this, arguments);
          };
          XMLHttpRequest.prototype.send = function(body) {
            try {
              const tu = new URL(this.__olURL || '', location.href);
              const kind = /(\/api\/v3\/trips|\/travel-consultation)$/.test(tu.pathname) ? 'list' : (/\/authenticate\/refresh$/.test(tu.pathname) ? 'refresh' : null);
              if (kind && tu.hostname === location.hostname) {
                const tb = kind === 'list' && typeof historyBody === 'function' ? historyBody(match(tu.href), body) : body;
                window.webkit.messageHandlers.ollivrailTickets.postMessage({template: true, kind,
                  method: String(this.__olMethod || 'POST').toUpperCase(), path: tu.pathname + tu.search,
                  body: typeof tb === 'string' ? tb : '', headers: JSON.stringify(this.__olHeaders || {})});
              }
            } catch {}
            try {
              if ((this.__olURL || '').includes('/bff/') && this.__olHeaders && Object.keys(this.__olHeaders).some(k => k.toLowerCase() === 'x-bff-key')) {
                window.__olBffHeaders = Object.fromEntries(Object.entries(this.__olHeaders).map(([k, v]) => [k.toLowerCase(), v]));
              }
            } catch {}
            this.addEventListener('load', () => {
              try {
                if ((this.getResponseHeader('content-type') || '').includes('json')) {
                  const t = this.responseType === 'json' ? JSON.stringify(this.response) : (!this.responseType || this.responseType === 'text') ? this.responseText : '';
                  const u = new URL(this.responseURL);
                  report(u, t);
                  if (u.pathname.includes('/vehicle/')) {
                    window.webkit.messageHandlers.ollivrailTickets.postMessage({probe: true, full: true, path: u.pathname,
                      method: this.__olMethod || '', query: u.search, body: typeof body === 'string' ? body : '', headers: JSON.stringify(this.__olHeaders || {}), response: t});
                  }
                }
              } catch {}
            }, {once: true});
            const record = tracked.get(this);
            if (record) {
              body = historyBody(record.target, body);
              const requestFields = fields(body), capture = stamp();
              this.addEventListener('load', () => {
                if (tracked.get(this) !== record) return;
                try {
                  const finalTarget = match(this.responseURL);
                  if (this.status >= 200 && this.status < 300 && finalTarget?.pathname === record.target.pathname && (this.getResponseHeader('content-type') || '').includes('json')) {
                    const text = this.responseType === 'json' ? JSON.stringify(this.response) : (!this.responseType || this.responseType === 'text') ? this.responseText : '';
                    send(finalTarget, text, requestFields, capture);
                  }
                } catch {}
              }, {once: true});
            }
            return sendXHR.call(this, body);
          };
        })();
        """#
    }
}

@MainActor private final class WeakTicketMessageHandler: NSObject, WKScriptMessageHandler {
    weak var owner: TicketAccountSession?
    init(owner: TicketAccountSession) { self.owner = owner }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any], body["template"] as? Bool == true {
            owner?.recordTemplate(body); return
        }
        if let body = message.body as? [String: Any], body["probe"] as? Bool == true {
            owner?.recordProbe(body); return
        }
        owner?.handle(message)
    }
}

private struct AccountWebContent: UIViewRepresentable {
    let session: TicketAccountSession
    func makeUIView(context: Context) -> WKWebView { session.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct TicketAccountConnectionView: View {
    @ObservedObject var session: TicketAccountSession
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 7) {
                    Label(session.pageHost.isEmpty ? session.provider.host : session.pageHost, systemImage: "lock.fill")
                        .font(.caption).textSelection(.enabled)
                    HStack(alignment: .top) {
                        if session.loading { ProgressView().controlSize(.small) }
                        Text(session.message).font(.caption).foregroundStyle(session.needsAttention ? Color.orange : Color.secondary)
                    }
                    if let warning = session.parseWarning { Text(warning).font(.caption).foregroundStyle(.orange) }
                    Text("Connectez-vous dans l’espace officiel ci-dessous. NextStop conserve les billets reçus ; les réservations ne sont pas modifiées par la synchronisation.")
                        .font(.caption2).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                AccountWebContent(session: session)
            }.navigationTitle(session.provider.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Fermer") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Synchroniser") { session.refresh() }.disabled(session.loading)
                    }
                }
                .onAppear { session.present() }
                .onDisappear { session.dismiss() }
        }
    }
}

/// Opens the official MAX page on the trips list so one booking can be
/// confirmed in a single tap; the account is synchronised again on close.
struct MaxConfirmSheet: View {
    @ObservedObject var session: TicketAccountSession
    let ticket: Ticket
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Label("Touche « Confirmer » sur le train \(ticket.trainNumber) du \(day(ticket.departureDate)).", systemImage: "hand.tap")
                    .font(.footnote.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                if session.loading { ProgressView().controlSize(.small) }
                AccountWebContent(session: session)
            }
            .navigationTitle("Confirmer sur MAX JEUNE").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Terminé") { dismiss() } } }
            .onAppear { session.present() }
            .onDisappear { session.dismiss(); session.refresh(inBackground: true) }
        }
    }
}

struct TicketAccountSyncSection: View {
    @EnvironmentObject var store: RailStore
    let onSelect: (TicketAccountProvider) -> Void
    var body: some View {
        Section("Synchroniser mes comptes") {
            if let error = store.syncStore.startupError { Text(error).foregroundStyle(.orange).font(.caption) }
            ForEach(TicketAccountProvider.allCases) { provider in
                Button { onSelect(provider) } label: {
                    HStack {
                        Label(provider.title, systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if let date = store.syncStore.snapshots[provider.rawValue]?.fetchedAt {
                            Text(date, format: .dateTime.day().month().hour().minute()).font(.caption).foregroundStyle(.secondary)
                        } else { Text("Ouvrir").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            Text("Les voyages lus sur les sites officiels sont enregistrés dans NextStop. Une réservation absente d’une page n’est jamais considérée comme annulée.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}


// The official search owns fare calculation and traveler discounts.
// Its website data store is shared with the existing SNCF sign-in.
struct SNCFOffersView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Offres SNCF Connect", systemImage: "lock.fill")
                .font(.headline).padding(.horizontal, 18)
            Text("Prix et disponibilités du site officiel. Vérifiez vos cartes et abonnements dans le profil voyageur.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 18)
            SNCFOffersWebContent()
        }
    }
}

/// Back/forward state of an embedded web view, for native arrows.
final class WebNavigator: ObservableObject {
    @Published var canGoBack = false
    @Published var canGoForward = false
    weak var webView: WKWebView?
    private var observers: [NSKeyValueObservation] = []
    func attach(_ webView: WKWebView) {
        self.webView = webView
        observers = [
            webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] web, _ in
                DispatchQueue.main.async { self?.canGoBack = web.canGoBack } },
            webView.observe(\.canGoForward, options: [.initial, .new]) { [weak self] web, _ in
                DispatchQueue.main.async { self?.canGoForward = web.canGoForward } },
        ]
    }
    func back() { webView?.goBack() }
    func forward() { webView?.goForward() }
    func reload() { webView?.reload() }
}

struct SNCFOffersWebContent: UIViewRepresentable {
    var navigator: WebNavigator? = nil
    var onLoaded: () -> Void = {}
    func makeCoordinator() -> Coordinator { Coordinator(onLoaded: onLoaded) }
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: TicketAccountProvider.sncfConnect.dataStoreID)
        // Cosmetic only: hide the site's own header and footer inside OllivRail.
        let css = "header[role=banner],body>div header:first-of-type,footer{display:none!important}html,body{background:#f4f5f7!important}"
        configuration.userContentController.addUserScript(WKUserScript(
            source: "(function(){var s=document.createElement('style');s.textContent=\"\(css)\";(document.head||document.documentElement).appendChild(s);})();",
            injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false; webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        navigator?.attach(webView)
        webView.load(URLRequest(url: URL(string: "https://www.sncf-connect.com/home/search")!))
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let onLoaded: () -> Void
        init(onLoaded: @escaping () -> Void) { self.onLoaded = onLoaded }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onLoaded() }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url,
                  TicketAccountProvider.sncfConnect.permitsNavigation(url) else {
                decisionHandler(.cancel); return
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.targetFrame == nil, let url = action.request.url,
               TicketAccountProvider.sncfConnect.permitsNavigation(url) {
                webView.load(action.request)
            }
            return nil
        }
    }
}
