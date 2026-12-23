//
//  HookStream.swift
//  Latch
//
//  La connexion ssh secondaire du §10 : elle ne sert qu'à suivre le journal
//  d'événements, sans TTY et sans rien envoyer. Si elle tombe, la session de
//  travail n'en sait rien — c'est tout l'intérêt de la garder séparée.
//
//  Sur le Mac, il n'y a pas de connexion : le journal est un fichier d'ici, et
//  `tail -F` suffit. Claude Code tourne aussi bien en local, et l'indicateur
//  n'a aucune raison de s'éteindre pour autant.
//

import Combine
import Foundation

/// Les lignes que la commande de suivi ajoute aux événements : l'heure de
/// l'hôte en ouvrant, puis la fin du rattrapage.
enum HookStreamMarker: Equatable {
    case clock(TimeInterval)
    case live

    static func parse(line: String) -> HookStreamMarker? {
        // Elles sont courtes ; un événement ne passe pas deux fois au JSON.
        guard line.utf8.count < 64, let object = try? JSONSerialization.jsonObject(
            with: Data(line.utf8)) as? [String: Any]
        else { return nil }
        if let clock = object["latch_clock"] as? TimeInterval { return .clock(clock) }
        return object["latch_live"] != nil ? .live : nil
    }
}

@MainActor
final class HookStream: ObservableObject {

    /// L'alias ssh de l'hôte, ou une chaîne vide pour le Mac lui-même.
    let alias: String

    var isLocal: Bool { alias.isEmpty }
    /// `-R port:127.0.0.1:port` : c'est par ce tunnel que Claude Code, sur le
    /// serveur, atteint le serveur MCP de Latch (§10). La connexion des hooks
    /// le porte parce qu'elle existe déjà, et pour tous les transports —
    /// y compris mosh, qui n'est pas du ssh.
    var remoteForward: String?

    /// Une entrée par session Claude : un hôte peut en faire tourner plusieurs.
    @Published private(set) var roster = ClaudeRoster()
    /// Vrai quand la connexion secondaire tient. Faux ne veut pas dire que la
    /// session principale est tombée.
    @Published private(set) var isFollowing = false

    /// Appelé pour chaque événement en direct, après mise à jour de `roster`.
    var onEvent: ((HookEvent) -> Void)?
    /// Appelé une fois les attentes en cours relues : elles s'affichent, mais
    /// elles ne sont pas des nouvelles à annoncer.
    var onCaughtUp: (() -> Void)?

    private var isCatchingUp = false
    /// Ce qu'il faut ajouter à l'heure de l'hôte pour avoir celle du Mac.
    private var clockOffset: TimeInterval = 0
    private var newestStamp: TimeInterval?

    private var process: Process?
    private var buffer = Data()
    private var retryTask: Task<Void, Never>?
    private var attempt = 0
    private var isStopped = false

    private let policy = ReconnectionPolicy(base: 2, cap: 30, maxAttempts: .max)

    init(alias: String, remoteForward: String? = nil) {
        self.alias = alias
        self.remoteForward = remoteForward
    }

    deinit {
        process?.terminate()
    }

    // MARK: - Cycle de vie

    func start() {
        guard process == nil, !isStopped else { return }
        launch()
    }

    func stop() {
        isStopped = true
        retryTask?.cancel()
        retryTask = nil
        process?.terminate()
        process = nil
        isFollowing = false
    }

    private func launch() {
        let task = Process()

        if isLocal {
            // Rien à joindre, et rien à tunneler : Claude Code écrit son
            // journal ici même.
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = ["-c", HookInstaller.followCommand]
        } else {
            task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            var arguments = [
                // Pas de TTY, pas d'agent, pas d'interaction : cette connexion
                // doit vivre en arrière-plan sans jamais réclamer quoi que ce
                // soit.
                "-o", "BatchMode=yes",
                "-o", "ServerAliveInterval=30",
                "-o", "ServerAliveCountMax=3",
                "-o", "ConnectTimeout=10",
                "-o", "ExitOnForwardFailure=no",
            ]
            if let remoteForward { arguments += ["-R", remoteForward] }
            arguments += [alias, HookInstaller.followCommand]
            task.arguments = arguments
        }

        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice

        out.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else { return }
            Task { @MainActor [weak self] in self?.consume(chunk) }
        }

        task.terminationHandler = { _ in
            Task { @MainActor [weak self] in self?.handleTermination() }
        }

        do {
            try task.run()
            process = task
            isFollowing = true
            attempt = 0
        } catch {
            process = nil
            isFollowing = false
            scheduleRetry()
        }
    }

    private func handleTermination() {
        process?.standardOutput.map { ($0 as? Pipe)?.fileHandleForReading.readabilityHandler = nil }
        process = nil
        isFollowing = false
        buffer.removeAll()
        guard !isStopped else { return }
        scheduleRetry()
    }

    /// Le flux de hooks se rattrape indéfiniment, contrairement à une session :
    /// il n'y a rien à perdre à réessayer, et un serveur qui revient doit
    /// retrouver son indicateur sans intervention.
    private func scheduleRetry() {
        retryTask?.cancel()
        attempt += 1
        let delay = policy.delay(forAttempt: attempt)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.isStopped else { return }
            self.launch()
        }
    }

    // MARK: - Lecture

    private func consume(_ chunk: Data) {
        buffer.append(chunk)

        // Une ligne peut arriver en deux morceaux : on ne traite que ce qui est
        // complet, et on garde le reste pour la prochaine fois.
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)

            receive(line: String(decoding: line, as: UTF8.self))
        }

        // Une ligne démesurée est une ligne corrompue : on ne garde pas un
        // tampon qui grossit sans fin.
        if buffer.count > 1 << 20 { buffer.removeAll() }
    }

    func receive(line: String, now: Date = Date()) {
        switch HookStreamMarker.parse(line: line) {
        case .clock(let seconds):
            isCatchingUp = true
            clockOffset = now.timeIntervalSince1970 - seconds
            newestStamp = nil
            roster.forgetRetainedWaits()
            return
        case .live:
            isCatchingUp = false
            onCaughtUp?()
            return
        case nil:
            break
        }

        guard var event = HookEvent.parse(line: line, at: now) else { return }
        if let stamp = event.stamp {
            if !isCatchingUp {
                // Quand le hook raccourcit son journal, `tail -F` relit le
                // nouveau fichier en entier : ces événements-là ont déjà été
                // vus. Deux secondes de marge pour deux hooks simultanés.
                if let newestStamp, stamp < newestStamp - 2 { return }
                newestStamp = max(newestStamp ?? stamp, stamp)
            }
            event.receivedAt = min(now, Date(timeIntervalSince1970: stamp + clockOffset))
        }
        roster.apply(event)
        if !isCatchingUp { onEvent?(event) }
    }
}
