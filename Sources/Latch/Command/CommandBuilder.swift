//
//  CommandBuilder.swift
//  Latch
//
//  Le cœur du projet (SPEC §3.3, §5) : une fonction pure qui transforme un
//  `Shortcut` en une seule chaîne, exécutée localement par `/bin/sh -c`.
//
//  Règle générale :
//
//      <pré-vol> && <transport> <préfixe tmux> '<commande initiale>'
//
//  `tmux new -A -s <session>` attache si la session existe et la crée sinon :
//  aucune logique conditionnelle « la session existe-t-elle ? » nulle part.
//

import Foundation

// MARK: - Validation

struct ValidationIssue: Identifiable, Equatable {
    enum Field: Equatable {
        case host, jumpHost, tmuxSession, workingDirectory
        case controlMode, extraArgs, initialCommand, window, preflight
    }

    var id: String { "\(field)-\(message)" }
    var field: Field
    var message: String
}

enum CommandBuilderError: LocalizedError, Equatable {
    case invalid([ValidationIssue])

    var errorDescription: String? {
        guard case .invalid(let issues) = self else { return nil }
        return issues.map(\.message).joined(separator: "\n")
    }
}

// MARK: - Construction

enum CommandBuilder {

    /// La commande complète, pré-vol compris.
    ///
    /// Un raccourci mal formé n'est jamais exécuté : on préfère une erreur de
    /// validation à une commande approximative.
    static func build(
        _ shortcut: Shortcut,
        degradation: Degradation = .none,
        moshBinary: String = "mosh",
        toolPaths: [String: String] = [:]
    ) throws -> String {
        if let custom = shortcut.customCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }

        let issues = validate(shortcut)
        guard issues.isEmpty else { throw CommandBuilderError.invalid(issues) }

        let connection = try connectionCommand(
            shortcut, degradation: degradation, moshBinary: moshBinary, toolPaths: toolPaths
        )
        let steps = shortcut.preflight.map(preflightCommand) + [connection]
        return steps.joined(separator: " && ")
    }

    /// La commande de connexion seule, sans le pré-vol.
    ///
    /// `degradation` vient de la sonde du §6 et n'est jamais persistée : la
    /// connexion réussit toujours, quitte à perdre mosh ou tmux en route.
    static func connectionCommand(
        _ shortcut: Shortcut,
        degradation: Degradation = .none,
        moshBinary: String = "mosh",
        toolPaths: [String: String] = [:]
    ) throws -> String {
        let issues = validate(shortcut)
        guard issues.isEmpty else { throw CommandBuilderError.invalid(issues) }

        var connection = shortcut.connection

        // Cascade du §6. Sans mosh-server en face, mosh ne peut pas s'établir :
        // on bascule sur ssh plutôt que d'échouer.
        if degradation != .none, connection.transport == .mosh {
            connection.transport = .ssh
        }
        // Sans tmux, il ne reste qu'un shell nu — et un bandeau pour prévenir
        // que la session ne survivra pas à la fermeture de l'onglet.
        if degradation == .tmuxMissing {
            return bareShellCommand(connection)
        }

        let remote = tmuxInvocation(
            connection, windows: shortcut.windows, toolPaths: toolPaths
        )
        let host = ShellQuoting.quoted(connection.host)
        // Port et clé ne servent qu'aux cas où les valeurs par défaut de ssh ne
        // conviennent pas : sans eux, la commande reste celle du §5.
        let fragment = SSHOptions(connection).commandLineFragment
        let options = fragment.isEmpty ? "" : " " + fragment

        switch connection.transport {
        case .local:
            // Exécutée par le `/bin/sh -c` local : le tilde y est développé.
            return remote

        case .ssh:
            // `-t` est indispensable : sans allocation de TTY, tmux refuse de
            // démarrer. La commande distante passe par le shell de connexion,
            // qui développe `~` et `$SHELL`.
            return "ssh -t\(options) \(host) \(ShellQuoting.doubleQuoted(remote))"

        case .sshJump:
            let jump = ShellQuoting.quoted(connection.jumpHost ?? "")
            return "ssh -t\(options) -J \(jump) \(host) \(ShellQuoting.doubleQuoted(remote))"

        case .eternalTerminal:
            return "et \(host) -c \(ShellQuoting.doubleQuoted(remote))"

        case .mosh:
            // mosh ne comprend ni `-p` ni `-i` : il les passe au ssh qu'il
            // ouvre pour démarrer mosh-server, via `--ssh`.
            let mosh = SSHOptions(connection).moshArgument
                .map { " " + ShellQuoting.quoted($0) } ?? ""
            return "\(ShellQuoting.quoted(moshBinary))\(mosh) \(host) -- "
                + remoteInvocation(connection, remote: remote)
        }
    }

    /// La commande distante telle qu'un `mosh` — ou un `mosh-server new -- …` —
    /// doit la recevoir.
    ///
    /// mosh exécute cette commande **directement**, sans shell. Un chemin qui
    /// demande à être développé (`~`, `$`) n'a donc personne pour le faire de
    /// l'autre côté — et le shell local, lui, le développerait avec *son*
    /// répertoire personnel. D'où le `sh -c` explicite dans ce cas, et
    /// seulement dans ce cas.
    static func remoteInvocation(
        _ shortcut: Shortcut, toolPaths: [String: String] = [:]
    ) throws -> String {
        let issues = validate(shortcut)
        guard issues.isEmpty else { throw CommandBuilderError.invalid(issues) }
        let connection = shortcut.connection
        return remoteInvocation(
            connection,
            remote: tmuxInvocation(connection, windows: shortcut.windows, toolPaths: toolPaths)
        )
    }

    private static func remoteInvocation(_ connection: Connection, remote: String) -> String {
        needsRemoteShell(connection)
            ? "sh -c \(ShellQuoting.doubleQuoted(remote))"
            : remote
    }

    /// Dernier étage de la cascade : l'hôte n'a pas tmux, on ouvre un shell nu.
    /// Rien d'autre — pas de commande initiale, pas de fenêtres : sans tmux il
    /// n'y a ni session à retrouver ni fenêtre à créer, et prétendre le
    /// contraire ne ferait qu'égarer l'utilisateur.
    static func bareShellCommand(_ connection: Connection) -> String {
        let host = ShellQuoting.quoted(connection.host)
        let fragment = SSHOptions(connection).commandLineFragment
        let options = fragment.isEmpty ? "" : " " + fragment

        switch connection.transport {
        case .local:
            return "exec $SHELL"
        case .eternalTerminal:
            return "et \(host)"
        case .sshJump:
            return "ssh -t\(options) -J \(ShellQuoting.quoted(connection.jumpHost ?? "")) \(host)"
        case .ssh, .mosh:
            return "ssh -t\(options) \(host)"
        }
    }

    // MARK: Préfixe tmux

    /// `tmux [-CC] new -A -s <session> [-c <dir>] ['<commande>']`
    static func tmuxInvocation(
        _ connection: Connection,
        windows: [TmuxWindow],
        toolPaths: [String: String] = [:]
    ) -> String {
        if let view = connection.view {
            return viewInvocation(connection, view: view, toolPaths: toolPaths)
        }
        var parts = [resolve("tmux", in: toolPaths)]
        if connection.controlMode {
            parts.append("-CC")
        } else {
            parts += clientFeatures(connection)
        }
        parts += ["new", "-A", "-s", ShellQuoting.quoted(connection.tmuxSession)]

        if let directory = connection.workingDirectory?.trimmingCharacters(in: .whitespaces),
           !directory.isEmpty {
            parts += ["-c", ShellQuoting.remotePath(directory)]
        }

        if let command = sessionCommand(connection, windows: windows, toolPaths: toolPaths) {
            parts.append(ShellQuoting.singleQuoted(command))
        }
        if connection.reportsClient, !connection.controlMode {
            parts += clientReport(session: connection.tmuxSession)
        }
        return parts.joined(separator: " ")
    }

    /// `-T hyperlinks` : une option du client, pas du serveur. Elle ne vaut
    /// que pour ce terminal, ne touche pas la configuration de tmux sur
    /// l'hôte et n'a rien à défaire au détachement.
    private static func clientFeatures(_ connection: Connection) -> [String] {
        connection.declaresHyperlinks ? ["-T", "hyperlinks"] : []
    }

    /// tmux sait transmettre les liens OSC 8 depuis la 3.4. `-T` existe depuis
    /// la 3.2, mais une version plus ancienne refuserait l'option et la
    /// session ne s'ouvrirait pas : dans le doute — version inconnue ou
    /// illisible —, on s'abstient.
    ///
    /// Formats rencontrés : `3.4`, `3.3a`, `3.7c`, `next-3.6`, `openbsd-7.5`,
    /// `master`.
    static func tmuxSupportsHyperlinks(version: String?) -> Bool {
        guard var text = version?.trimmingCharacters(in: .whitespaces), !text.isEmpty else {
            return false
        }
        if text == "master" { return true }
        if text.hasPrefix("next-") { text.removeFirst("next-".count) }
        let numbers = text.split(separator: ".").prefix(2).map { part in
            Int(part.prefix(while: \.isNumber))
        }
        guard numbers.count == 2, let major = numbers[0], let minor = numbers[1] else {
            return false
        }
        return (major, minor) >= (3, 4)
    }

    /// L'option où le terminal laisse son nom de client — son tty, côté hôte.
    static let clientOption = "@latch-client"

    /// `';' set-option -t <session> -F @latch-client '#{client_tty}'` : chaîné
    /// après l'attachement, la commande s'exécute au nom du client qui vient
    /// d'arriver, et le format se développe en son tty. Rejoué à chaque
    /// reconnexion, il reste juste.
    private static func clientReport(session: String) -> [String] {
        ["';'", "set-option", "-t", ShellQuoting.quoted(session), "-F", clientOption,
         ShellQuoting.singleQuoted("#{client_tty}")]
    }

    /// `tmux new -A -s <vue> -t <session> ';' set-option … ';' select-window …`
    ///
    /// La vue rejoint le groupe de la session : rien n'est créé, ni fenêtre ni
    /// commande. `destroy-unattached` la fait disparaître dès que son
    /// terminal se détache — rien ne s'accumule sur l'hôte. Les options de
    /// session ne se partagent pas dans un groupe : la souris est rallumée
    /// ici. Le `;` est cité pour traverser le shell, pas pour tmux.
    static func viewInvocation(
        _ connection: Connection, view: TmuxView, toolPaths: [String: String] = [:]
    ) -> String {
        let name = ShellQuoting.quoted(view.name)
        var parts = [resolve("tmux", in: toolPaths)] + clientFeatures(connection) + [
            "new", "-A", "-s", name,
            "-t", ShellQuoting.quoted(connection.tmuxSession),
            "';'", "set-option", "-t", name, "destroy-unattached", "on",
            "';'", "set-option", "-t", name, "mouse", "on",
        ]
        if let window = view.window {
            parts += ["';'", "select-window", "-t", ShellQuoting.quoted("\(view.name):\(window)")]
        }
        if connection.reportsClient {
            parts += clientReport(session: view.name)
        }
        return parts.joined(separator: " ")
    }

    /// Ce que tmux lance dans la fenêtre 0, **à la création seulement**. Aux
    /// lancements suivants, `-A` attache et l'ignore : c'est voulu.
    ///
    /// Les fenêtres supplémentaires sont créées d'ici, et non enchaînées après
    /// un `\;` sur la ligne tmux : une commande chaînée rejoue à chaque
    /// réattache et empilerait un doublon de chaque fenêtre à chaque connexion.
    static func sessionCommand(
        _ connection: Connection,
        windows: [TmuxWindow],
        toolPaths: [String: String] = [:]
    ) -> String? {
        let tmux = resolve("tmux", in: toolPaths)
        var pieces: [String] = windows.map { window in
            "\(tmux) new-window -d -n \(ShellQuoting.quoted(window.name)) "
                + ShellQuoting.singleQuoted(window.command)
        }

        let initial = connection.initialCommand.executable.map { resolveFirstWord($0, in: toolPaths) }
        if var command = initial {
            if let extra = connection.extraArgs?.trimmingCharacters(in: .whitespaces),
               !extra.isEmpty {
                command += " " + extra
            }
            pieces.append(command)
        }

        guard !pieces.isEmpty else { return nil }

        // `exec $SHELL` garde la session en vie après la sortie de la commande
        // initiale. Sans commande initiale, il n'est pas optionnel : on vient
        // de remplacer le shell par défaut de la fenêtre 0 par la création des
        // fenêtres, il faut le rendre.
        if connection.keepShellOnExit || initial == nil {
            pieces.append("exec $SHELL")
        }
        return pieces.joined(separator: "; ")
    }

    // MARK: Pré-vol

    /// Un pré-vol fatal coupe la chaîne `&&`. Un pré-vol non fatal est enfermé
    /// dans un groupe qui réussit toujours, pour avertir sans rien empêcher.
    private static func preflightCommand(_ preflight: Preflight) -> String {
        let command = preflight.command.trimmingCharacters(in: .whitespacesAndNewlines)
        if preflight.failureIsFatal { return command }

        let warning = ShellQuoting.singleQuoted(
            "Latch : le pré-vol « \(preflight.label) » a échoué — on continue."
        )
        return "{ \(command) || echo \(warning) >&2; }"
    }

    // MARK: Outils hors PATH

    /// Un outil installé mais invisible d'un shell non interactif doit être
    /// appelé par son chemin absolu — sinon la commande échoue sur un
    /// « command not found » alors que le binaire est bien là (§6).
    private static func resolve(_ tool: String, in paths: [String: String]) -> String {
        paths[tool].map(ShellQuoting.quoted) ?? tool
    }

    /// Ne remplace que le nom du programme, pas ses arguments :
    /// `claude --continue` devient `/home/alex/.local/bin/claude --continue`.
    private static func resolveFirstWord(_ command: String, in paths: [String: String]) -> String {
        guard let space = command.firstIndex(of: " ") else {
            return resolve(command, in: paths)
        }
        let name = String(command[command.startIndex..<space])
        guard paths[name] != nil else { return command }
        return resolve(name, in: paths) + String(command[space...])
    }

    private static func needsRemoteShell(_ connection: Connection) -> Bool {
        guard let directory = connection.workingDirectory, !directory.isEmpty else { return false }
        return ShellQuoting.needsShellExpansion(directory)
    }

    // MARK: - Validation

    static func validate(_ shortcut: Shortcut) -> [ValidationIssue] {
        var issues: [ValidationIssue] = []
        let connection = shortcut.connection

        if connection.transport.isRemote,
           connection.host.trimmingCharacters(in: .whitespaces).isEmpty {
            issues.append(.init(field: .host, message: "Il manque l'hôte."))
        }

        let jump = connection.jumpHost?.trimmingCharacters(in: .whitespaces) ?? ""
        if connection.transport == .sshJump, jump.isEmpty {
            issues.append(.init(field: .jumpHost, message: "Il manque l'hôte de rebond."))
        }
        if connection.transport != .sshJump, !jump.isEmpty {
            issues.append(.init(
                field: .jumpHost,
                message: "Un hôte de rebond n'a de sens qu'avec le transport « ssh via rebond »."
            ))
        }

        let session = connection.tmuxSession.trimmingCharacters(in: .whitespaces)
        if session.isEmpty {
            issues.append(.init(field: .tmuxSession, message: "Il manque le nom de session tmux."))
        } else if session.contains(":") || session.contains(".") {
            issues.append(.init(
                field: .tmuxSession,
                message: "tmux refuse « : » et « . » dans un nom de session."
            ))
        }

        // Refusé au niveau du modèle, avec un message clair, plutôt qu'autorisé
        // puis échouant à l'exécution (SPEC §5).
        if connection.controlMode, connection.transport == .mosh {
            issues.append(.init(
                field: .controlMode,
                message: "Le mode contrôle (tmux -CC) est incompatible avec mosh. "
                    + "Choisis ssh, ou décoche le mode contrôle."
            ))
        }

        let extra = connection.extraArgs?.trimmingCharacters(in: .whitespaces) ?? ""
        if !extra.isEmpty, connection.initialCommand.executable == nil {
            issues.append(.init(
                field: .extraArgs,
                message: "Des arguments supplémentaires sans commande initiale à qui les passer."
            ))
        }

        if case .custom(let command) = connection.initialCommand,
           command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.init(field: .initialCommand, message: "La commande personnalisée est vide."))
        }

        for window in shortcut.windows {
            if window.name.trimmingCharacters(in: .whitespaces).isEmpty {
                issues.append(.init(field: .window, message: "Une fenêtre tmux n'a pas de nom."))
            }
            if window.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(.init(
                    field: .window,
                    message: "La fenêtre « \(window.name) » n'a pas de commande."
                ))
            }
        }

        for preflight in shortcut.preflight
        where preflight.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(.init(
                field: .preflight,
                message: "Le pré-vol « \(preflight.label) » n'a pas de commande."
            ))
        }

        return issues
    }
}
