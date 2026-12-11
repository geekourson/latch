//
//  VPNController.swift
//  Latch
//
//  SPEC §16 : monte les tunnels, les pilote et les coupe. Un tunnel par VPN,
//  partagé par tous les terminaux des serveurs qui le référencent.
//
//  Le seul passage en root est la fenêtre d'administration de macOS, une fois
//  par montée. Tout le reste — identifiants, état, coupure — passe par le
//  socket de pilotage, qui appartient à l'utilisateur.
//

import AppKit
import Foundation

enum VPNError: LocalizedError, Equatable {
    case refused(String)
    case notEmbedded
    case cancelled
    case modifiedBinary
    case launchFailed(String)
    case timedOut
    case stopped(String)

    var errorDescription: String? {
        switch self {
        case .refused(let reason):
            return "Profil OpenVPN refusé — \(reason)."
        case .notEmbedded:
            return "Cette version de Latch n'embarque pas openvpn."
        case .cancelled:
            return "Autorisation refusée : le VPN n'a pas été monté."
        case .modifiedBinary:
            return "openvpn ou le script DNS de Latch a été modifié : le VPN n'a pas été monté. Réinstallez Latch."
        case .launchFailed(let message):
            return "openvpn n'a pas démarré : \(message)"
        case .timedOut:
            return "Le VPN ne s'est pas connecté à temps."
        case .stopped(let message):
            return "Le VPN s'est arrêté : \(message)"
        }
    }
}

/// Une question à poser à l'utilisateur : identifiant, mot de passe, code.
struct VPNQuestion: Equatable {
    var title: String
    var message: String
    var secure: Bool
    /// Proposer de ranger la réponse au trousseau.
    var offerToSave: Bool
}

@MainActor
protocol VPNPrompting {
    /// La réponse, et si elle doit être rangée ; `nil` si l'utilisateur
    /// annule.
    func ask(_ question: VPNQuestion) -> (value: String, save: Bool)?
}

@MainActor
final class VPNController: ObservableObject {

    enum Status: Equatable {
        case idle
        case authorizing
        case connecting(String)
        case connected
        case failed(String)

        var label: String {
            switch self {
            case .idle: return "arrêté"
            case .authorizing: return "autorisation demandée…"
            case .connecting(let step): return step.isEmpty ? "connexion…" : "connexion… (\(step))"
            case .connected: return "connecté"
            case .failed(let message): return "échec : \(message)"
            }
        }
    }

    @Published private(set) var statuses: [VPN.ID: Status] = [:]
    /// Les dernières lignes du journal d'openvpn, par VPN.
    @Published private(set) var logs: [VPN.ID: [String]] = [:]

    var prompter: VPNPrompting = AlertVPNPrompter()

    /// Sans nouvelle d'openvpn pendant ce temps, la montée échoue.
    var progressTimeout: TimeInterval = 60
    /// Délai entre la fermeture du dernier terminal et la coupure.
    var gracePeriod: Duration = .seconds(30)
    /// Où trouver le socket de pilotage d'un VPN. Ne change que dans les
    /// tests, qui font parler un faux openvpn.
    var socketPath: (VPN.ID) -> String = { VPNLaunch.socketPath(for: $0) }

    private var vpns: [VPN.ID: VPN] = [:]
    private var clients: [VPN.ID: OpenVPNManagementClient] = [:]
    private var waiters: [VPN.ID: [CheckedContinuation<Void, Error>]] = [:]
    private var launching: Set<VPN.ID> = []
    private var stopping: Set<VPN.ID> = []
    private var lastProgress: [VPN.ID: Date] = [:]
    private var authFailures: [VPN.ID: Int] = [:]
    /// Réponse à un défi dynamique, à donner à la prochaine demande.
    private var pendingDynamic: [VPN.ID: (username: String, password: String)] = [:]
    /// Secrets saisis, rangés au trousseau seulement une fois acceptés.
    private var pendingSave: [VPN.ID: [Keychain.VPNSecret: String]] = [:]
    private var usage = VPNUsage()
    private var graceTasks: [VPN.ID: Task<Void, Never>] = [:]

    init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.disconnectAll() }
        }
    }

    func status(of vpn: VPN.ID) -> Status {
        statuses[vpn] ?? .idle
    }

    // MARK: - Montée

    /// Rend la main quand le tunnel est connecté : monté par Latch, retrouvé
    /// d'une session précédente, ou déjà là.
    func ensureConnected(_ vpn: VPN) async throws {
        vpns[vpn.id] = vpn
        if statuses[vpn.id] == .connected, clients[vpn.id] != nil { return }

        if clients[vpn.id] == nil, !launching.contains(vpn.id) {
            if !attach(vpn.id) {
                launching.insert(vpn.id)
                defer { launching.remove(vpn.id) }
                do {
                    try await launch(vpn)
                } catch {
                    // Ceux qui attendaient la même montée apprennent l'échec.
                    resolve(vpn.id, with: error)
                    throw error
                }
            }
        }
        try await waitUntilConnected(vpn.id)
    }

    /// Les tunnels d'une session précédente de Latch — un plantage, une
    /// mise à jour — sont retrouvés et suivis comme les autres.
    func adoptRunningTunnels(_ known: [VPN]) {
        for vpn in known {
            vpns[vpn.id] = vpn
            guard clients[vpn.id] == nil,
                  FileManager.default.fileExists(atPath: socketPath(vpn.id)),
                  attach(vpn.id)
            else { continue }
            // Personne ne s'en sert encore : sans terminal rouvert, il sera
            // coupé après le délai de grâce.
            scheduleGraceDisconnect(vpn.id)
        }
    }

    private func launch(_ vpn: VPN) async throws {
        statuses[vpn.id] = .authorizing
        authFailures[vpn.id] = 0

        let sanitized: OpenVPNConfig.Sanitized
        switch OpenVPNConfig.sanitize(contentsOf: vpn.configURL) {
        case .success(let value): sanitized = value
        case .failure(let refusal):
            statuses[vpn.id] = .failed(refusal.description)
            throw VPNError.refused(refusal.description)
        }

        guard let openvpn = Bundle.main.url(forAuxiliaryExecutable: "openvpn"),
              let dns = Bundle.main.url(forResource: "latch-vpn-dns", withExtension: "sh"),
              let openvpnHash = Bundle.main.object(forInfoDictionaryKey: "LatchOpenVPNSHA256") as? String,
              let dnsHash = Bundle.main.object(forInfoDictionaryKey: "LatchVPNDNSScriptSHA256") as? String,
              FileManager.default.isExecutableFile(atPath: openvpn.path)
        else {
            statuses[vpn.id] = .failed(VPNError.notEmbedded.localizedDescription)
            throw VPNError.notEmbedded
        }

        let payload = VPNLaunch.Payload(
            vpnID: vpn.id,
            user: NSUserName(),
            bundledOpenVPN: openvpn.path,
            bundledDNSScript: dns.path,
            openVPNSHA256: openvpnHash,
            dnsScriptSHA256: dnsHash,
            config: sanitized.text
        )
        let source = VPNLaunch.appleScript(
            for: VPNLaunch.rootCommand(payload),
            prompt: "Latch doit monter le VPN « \(vpn.name) »."
        )

        // Laisse la barre latérale afficher « autorisation demandée » avant
        // que la fenêtre de macOS ne prenne la main.
        try? await Task.sleep(for: .milliseconds(50))
        if let error = runAsAdministrator(source) {
            statuses[vpn.id] = .failed(error.localizedDescription)
            throw error
        }

        statuses[vpn.id] = .connecting("démarrage")
        lastProgress[vpn.id] = Date()
        // openvpn s'est détaché ; son socket arrive dans la foulée.
        for _ in 0..<50 {
            if attach(vpn.id) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        statuses[vpn.id] = .failed("socket de pilotage absent")
        throw VPNError.launchFailed("le socket de pilotage n'est pas apparu")
    }

    /// `NSAppleScript` ne s'utilise que sur le fil principal. La fenêtre
    /// d'administration est modale de toute façon ; la commande, elle, rend
    /// la main dès qu'openvpn s'est détaché.
    private func runAsAdministrator(_ source: String) -> VPNError? {
        guard let script = NSAppleScript(source: source) else {
            return .launchFailed("script d'élévation invalide")
        }
        var error: NSDictionary?
        script.executeAndReturnError(&error)
        guard let error else { return nil }
        let number = error[NSAppleScript.errorNumber] as? Int
        let message = (error[NSAppleScript.errorMessage] as? String) ?? "erreur inconnue"
        switch number {
        case -128: return .cancelled
        case Int(VPNLaunch.modifiedBinaryStatus): return .modifiedBinary
        case Int(VPNLaunch.unsafeDirectoryStatus):
            return .launchFailed("un dossier de Latch sous /Library ou /var/run est un lien symbolique")
        default: return .launchFailed(message)
        }
    }

    @discardableResult
    private func attach(_ id: VPN.ID) -> Bool {
        let client = OpenVPNManagementClient(path: socketPath(id))
        do { try client.connect() } catch { return false }
        client.onLine = { [weak self] line in self?.handle(line, from: id) }
        client.onClose = { [weak self] in self?.clientClosed(id) }
        clients[id] = client
        if statuses[id] == nil || statuses[id] == .idle { statuses[id] = .connecting("") }
        lastProgress[id] = Date()
        client.send(OpenVPNManagement.enableState)
        client.send(OpenVPNManagement.enableLog)
        client.send(OpenVPNManagement.currentState)
        return true
    }

    private func waitUntilConnected(_ id: VPN.ID) async throws {
        if statuses[id] == .connected { return }
        if case .failed(let message) = statuses[id], clients[id] == nil {
            throw VPNError.stopped(message)
        }
        if lastProgress[id] == nil { lastProgress[id] = Date() }
        startWatchdog(id)
        try await withCheckedThrowingContinuation { continuation in
            waiters[id, default: []].append(continuation)
        }
    }

    /// Sans nouvelle d'openvpn pendant `progressTimeout`, on abandonne : le
    /// serveur est injoignable, ou le profil ne mène nulle part.
    private func startWatchdog(_ id: VPN.ID) {
        Task { [weak self] in
            while let self, !(self.waiters[id]?.isEmpty ?? true) {
                try? await Task.sleep(for: .seconds(1))
                let last = self.lastProgress[id] ?? Date()
                if Date().timeIntervalSince(last) > self.progressTimeout {
                    self.fail(id, VPNError.timedOut, stop: true)
                    return
                }
            }
        }
    }

    // MARK: - Pilotage

    private func handle(_ line: String, from id: VPN.ID) {
        let event = OpenVPNManagement.parse(line)
        switch event {
        case .hold:
            clients[id]?.send(OpenVPNManagement.releaseHold)

        case .state(let state, let detail):
            lastProgress[id] = Date()
            switch state {
            case .connected:
                statuses[id] = .connected
                authFailures[id] = 0
                savePendingSecrets(id)
                resolve(id, with: nil)
            case .exiting:
                break
            case .reconnecting:
                statuses[id] = .connecting(detail.isEmpty ? "reconnexion" : detail)
            default:
                statuses[id] = .connecting(state == .unknown ? detail : state.rawValue.lowercased())
            }

        case .needCredential(let credential, let challenge):
            lastProgress[id] = Date()
            answer(credential, staticChallenge: challenge, for: id)

        case .verificationFailed(let credential, let challenge):
            lastProgress[id] = Date()
            if let challenge, let state = challenge.dynamicState {
                // Défi dynamique : la question arrive avec le refus, la
                // réponse part avec la demande suivante.
                guard let response = prompter.ask(VPNQuestion(
                    title: vpnName(id), message: challenge.prompt,
                    secure: !challenge.echo, offerToSave: false
                )) else {
                    fail(id, VPNError.cancelled, stop: true)
                    return
                }
                pendingDynamic[id] = (
                    challenge.dynamicUsername ?? vpns[id]?.username ?? "",
                    OpenVPNManagement.dynamicChallengeResponse(state: state, response: response.value)
                )
                return
            }
            // Un secret refusé ne reste pas au trousseau : il serait rejoué.
            let kind: Keychain.VPNSecret = credential == .privateKey ? .privateKey : .password
            Keychain.remove(kind, of: id)
            pendingSave[id]?[kind] = nil
            authFailures[id, default: 0] += 1
            if authFailures[id, default: 0] >= 3 {
                fail(id, VPNError.stopped("identifiants refusés trois fois"), stop: true)
            }

        case .log(let message):
            appendLog(message, to: id)

        case .fatal(let message):
            appendLog(message, to: id)
            fail(id, VPNError.stopped(message), stop: false)

        case .webAuth(let url):
            // Authentification par le navigateur : c'est à l'utilisateur de
            // la mener, Latch ne fait qu'ouvrir la page.
            lastProgress[id] = Date()
            if url.scheme == "https" { NSWorkspace.shared.open(url) }

        case .info, .success, .error, .other:
            break
        }
    }

    private func answer(_ credential: OpenVPNManagement.Credential,
                        staticChallenge: OpenVPNManagement.Challenge?, for id: VPN.ID) {
        guard let client = clients[id], let vpn = vpns[id] else { return }

        switch credential {
        case .auth:
            if let dynamic = pendingDynamic.removeValue(forKey: id) {
                send(username: dynamic.username, password: dynamic.password, credential, via: client, id)
                return
            }
            var username = vpn.username ?? ""
            if username.isEmpty {
                guard let typed = prompter.ask(VPNQuestion(
                    title: vpn.name, message: "Identifiant du VPN", secure: false, offerToSave: false
                )) else { return fail(id, VPNError.cancelled, stop: true) }
                username = typed.value
            }
            var password = Keychain.secret(.password, of: id)
            if password == nil {
                guard let typed = prompter.ask(VPNQuestion(
                    title: vpn.name, message: "Mot de passe de \(username)", secure: true, offerToSave: true
                )) else { return fail(id, VPNError.cancelled, stop: true) }
                password = typed.value
                if typed.save { pendingSave[id, default: [:]][.password] = typed.value }
            }
            var secret = password ?? ""
            if let staticChallenge {
                guard let response = prompter.ask(VPNQuestion(
                    title: vpn.name, message: staticChallenge.prompt,
                    secure: !staticChallenge.echo, offerToSave: false
                )) else { return fail(id, VPNError.cancelled, stop: true) }
                secret = OpenVPNManagement.staticChallengeResponse(password: secret, response: response.value)
            }
            send(username: username, password: secret, credential, via: client, id)

        case .privateKey, .other:
            let kind: Keychain.VPNSecret = .privateKey
            var secret = credential == .privateKey ? Keychain.secret(kind, of: id) : nil
            if secret == nil {
                let message = credential == .privateKey
                    ? "Phrase de passe de la clé privée"
                    : "Secret demandé : \(credential.type)"
                guard let typed = prompter.ask(VPNQuestion(
                    title: vpn.name, message: message, secure: true,
                    offerToSave: credential == .privateKey
                )) else { return fail(id, VPNError.cancelled, stop: true) }
                secret = typed.value
                if typed.save, credential == .privateKey { pendingSave[id, default: [:]][kind] = typed.value }
            }
            guard let command = OpenVPNManagement.password(credential, secret ?? "") else {
                return fail(id, VPNError.stopped("secret invalide"), stop: true)
            }
            client.send(command)
        }
    }

    private func send(username: String, password: String, _ credential: OpenVPNManagement.Credential,
                      via client: OpenVPNManagementClient, _ id: VPN.ID) {
        guard let user = OpenVPNManagement.username(credential, username),
              let pass = OpenVPNManagement.password(credential, password)
        else { return fail(id, VPNError.stopped("identifiants invalides"), stop: true) }
        client.send(user)
        client.send(pass)
    }

    private func savePendingSecrets(_ id: VPN.ID) {
        guard let secrets = pendingSave.removeValue(forKey: id) else { return }
        for (kind, value) in secrets {
            try? Keychain.store(value, as: kind, of: id, label: vpnName(id))
        }
    }

    private func appendLog(_ message: String, to id: VPN.ID) {
        var lines = logs[id] ?? []
        lines.append(message)
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        logs[id] = lines
    }

    private func vpnName(_ id: VPN.ID) -> String {
        vpns[id]?.name ?? "VPN"
    }

    // MARK: - Fin

    private func fail(_ id: VPN.ID, _ error: VPNError, stop: Bool) {
        statuses[id] = .failed(error.localizedDescription)
        if stop { disconnect(id, keepStatus: true) }
        resolve(id, with: error)
    }

    private func resolve(_ id: VPN.ID, with error: Error?) {
        let pending = waiters.removeValue(forKey: id) ?? []
        for continuation in pending {
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
    }

    private func clientClosed(_ id: VPN.ID) {
        clients[id] = nil
        pendingDynamic[id] = nil
        pendingSave[id] = nil
        if stopping.remove(id) != nil {
            if case .failed = statuses[id] {} else { statuses[id] = .idle }
        } else if case .failed = statuses[id] {
        } else {
            let last = logs[id]?.last ?? "openvpn s'est arrêté"
            statuses[id] = .failed(last)
        }
        resolve(id, with: VPNError.stopped(logs[id]?.last ?? "openvpn s'est arrêté"))
    }

    /// Coupe le tunnel par le socket : sans root, donc sans nouvelle fenêtre.
    func disconnect(_ id: VPN.ID, keepStatus: Bool = false) {
        graceTasks.removeValue(forKey: id)?.cancel()
        guard let client = clients[id] else {
            if !keepStatus { statuses[id] = .idle }
            return
        }
        stopping.insert(id)
        client.send(OpenVPNManagement.terminate)
        if !keepStatus { statuses[id] = .idle }
    }

    /// À la fermeture de Latch : les tunnels qu'il pilote sont coupés.
    func disconnectAll() {
        for id in clients.keys { disconnect(id) }
    }

    // MARK: - Utilisation

    func retain(_ vpn: VPN.ID, by session: UUID) {
        graceTasks.removeValue(forKey: vpn)?.cancel()
        usage.retain(vpn, by: session)
    }

    func release(session: UUID) {
        for vpn in usage.release(session: session) {
            scheduleGraceDisconnect(vpn)
        }
    }

    /// Les VPN dont se servent encore des terminaux.
    func vpnsInUse() -> [VPN] {
        vpns.values.filter { usage.isUsed($0.id) }
    }

    private func scheduleGraceDisconnect(_ id: VPN.ID) {
        graceTasks[id]?.cancel()
        let grace = gracePeriod
        graceTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self, !self.usage.isUsed(id) else { return }
            self.disconnect(id)
        }
    }
}

// MARK: - Questions

/// Une alerte modale, avec un champ — masqué pour un secret — et la case
/// « Garder dans le trousseau » quand c'est pertinent.
@MainActor
struct AlertVPNPrompter: VPNPrompting {
    func ask(_ question: VPNQuestion) -> (value: String, save: Bool)? {
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.addButton(withTitle: localized("Continuer"))
        alert.addButton(withTitle: localized("Annuler"))

        let field: NSTextField = question.secure ? NSSecureTextField() : NSTextField()
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 260, height: question.offerToSave ? 52 : 24))
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.addArrangedSubview(field)
        var checkbox: NSButton?
        if question.offerToSave {
            let box = NSButton(checkboxWithTitle: localized("Garder dans le trousseau"), target: nil, action: nil)
            box.state = .on
            stack.addArrangedSubview(box)
            checkbox = box
        }
        alert.accessoryView = stack
        alert.window.initialFirstResponder = field

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return (field.stringValue, checkbox?.state == .on)
    }
}
