//
//  OpenVPNConfig.swift
//  Latch
//
//  SPEC §16, « Configuration assainie ». Le `.ovpn` appartient à
//  l'utilisateur : tout programme qui tourne en son nom peut le réécrire. Lu
//  tel quel par un `openvpn` root, il suffirait d'y glisser `up /n/importe/quoi`
//  pour obtenir root. Latch le relit donc à chaque montée, refuse ce qui peut
//  exécuter du code ou écrire là où root écrit, et intègre lui-même les
//  fichiers référencés : root n'ouvre aucun chemin choisi par le profil.
//
//  Refuser, jamais corriger en silence : un profil qui contient `up` a été
//  écrit pour qu'un script tourne. L'enlever sans le dire donnerait un tunnel
//  qui marche à moitié.
//

import Foundation

enum OpenVPNConfig {

    /// Le profil, prêt à partir dans la commande root.
    struct Sanitized: Equatable {
        var text: String
        /// `auth-user-pass` présent : il faudra un identifiant et un mot de
        /// passe, fournis par l'interface de pilotage.
        var needsCredentials: Bool
    }

    struct Refusal: Error, Equatable, CustomStringConvertible {
        enum Reason: Equatable {
            /// La directive peut exécuter du code, charger une bibliothèque ou
            /// écrire un fichier en root.
            case forbidden(String)
            /// Un fichier référencé est illisible.
            case unreadableFile(String)
            /// Une forme que Latch ne sait pas intégrer sans laisser root
            /// ouvrir un chemin du profil.
            case unsupported(String)
            /// Un bloc `<…>` inconnu ou jamais refermé.
            case malformedBlock(String)
        }

        var line: Int
        var reason: Reason

        var description: String {
            switch reason {
            case .forbidden(let directive):
                return "ligne \(line) : « \(directive) » peut exécuter du code en root, Latch refuse ce profil"
            case .unreadableFile(let path):
                return "ligne \(line) : fichier illisible « \(path) »"
            case .unsupported(let detail):
                return "ligne \(line) : \(detail)"
            case .malformedBlock(let tag):
                return "ligne \(line) : bloc « <\(tag)> » inconnu ou non refermé"
            }
        }
    }

    // MARK: - Ce qui est refusé

    /// Directives qui lancent un programme, chargent du code ou écrivent un
    /// fichier choisi par le profil. `management*` est traité à part : Latch
    /// pose sa propre interface de pilotage.
    static let forbiddenDirectives: Set<String> = [
        // Scripts
        "up", "down", "route-up", "route-pre-down", "ipchange", "tls-verify",
        "auth-user-pass-verify", "client-connect", "client-disconnect",
        "learn-address", "script-security", "up-restart", "dns-updown",
        "iproute",
        // Code chargé dans le processus
        "plugin", "engine", "providers", "pkcs11-providers",
        // Fichiers écrits, processus détaché, répertoire de travail
        "daemon", "log", "log-append", "writepid", "status", "cd", "chroot",
        "tls-export-cert", "replay-persist", "ifconfig-pool-persist", "inetd",
        // Inclusion d'un autre fichier, qui échapperait à la relecture
        "config",
    ]

    /// Directives dont le premier argument est un fichier, intégré tel quel
    /// sous forme de bloc `<nom>…</nom>`.
    static let fileDirectives: Set<String> = [
        "ca", "cert", "key", "extra-certs", "dh", "tls-auth", "tls-crypt",
        "tls-crypt-v2", "secret", "crl-verify", "pkcs12", "peer-fingerprint",
    ]

    /// Blocs acceptés dans le profil. `connection` contient des directives,
    /// relues comme le reste.
    static let inlineBlocks: Set<String> = fileDirectives.union([
        "connection", "auth-user-pass", "http-proxy-user-pass",
    ])

    // MARK: - Assainissement

    /// - Parameters:
    ///   - text: le contenu du `.ovpn`.
    ///   - directory: le dossier du profil, pour les chemins relatifs.
    ///   - readFile: lecture d'un fichier référencé, avec les droits de
    ///     l'utilisateur. Injectée pour les tests.
    static func sanitize(
        _ text: String,
        relativeTo directory: URL,
        readFile: (URL) -> Data? = { try? Data(contentsOf: $0) }
    ) -> Result<Sanitized, Refusal> {
        var output: [String] = []
        var needsCredentials = false
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")

        var index = 0
        while index < lines.count {
            let raw = lines[index]
            let number = index + 1
            index += 1

            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
                output.append(raw)
                continue
            }

            // Un bloc `<tag>` : recopié jusqu'à `</tag>`. Son contenu n'est
            // pas une directive, sauf dans `<connection>`.
            if trimmed.hasPrefix("<") {
                guard trimmed.hasSuffix(">"), !trimmed.hasPrefix("</") else {
                    return .failure(Refusal(line: number, reason: .malformedBlock(trimmed)))
                }
                let tag = String(trimmed.dropFirst().dropLast())
                guard inlineBlocks.contains(tag) else {
                    return .failure(Refusal(line: number, reason: .malformedBlock(tag)))
                }
                guard let end = lines[index...].firstIndex(where: {
                    $0.trimmingCharacters(in: .whitespaces) == "</\(tag)>"
                }) else {
                    return .failure(Refusal(line: number, reason: .malformedBlock(tag)))
                }
                let body = Array(lines[index..<end])
                if tag == "connection" {
                    switch sanitize(body.joined(separator: "\n"), relativeTo: directory, readFile: readFile) {
                    case .success(let inner):
                        output.append("<connection>")
                        output.append(inner.text)
                        output.append("</connection>")
                        needsCredentials = needsCredentials || inner.needsCredentials
                    case .failure(var refusal):
                        refusal.line += number
                        return .failure(refusal)
                    }
                } else {
                    if tag == "auth-user-pass" { needsCredentials = true }
                    output.append("<\(tag)>")
                    output += body
                    output.append("</\(tag)>")
                }
                index = end + 1
                continue
            }

            let tokens = tokenize(trimmed)
            guard var name = tokens.first else {
                output.append(raw)
                continue
            }
            // `--up` vaut `up` aux yeux d'OpenVPN dans certains contextes :
            // on compare toujours sans les tirets.
            while name.hasPrefix("-") { name.removeFirst() }
            let arguments = Array(tokens.dropFirst())

            if forbiddenDirectives.contains(name) || name.hasPrefix("management") {
                return .failure(Refusal(line: number, reason: .forbidden(name)))
            }

            switch name {
            case "auth-user-pass":
                // Les identifiants viennent du trousseau, par le pilotage.
                needsCredentials = true
                if let first = arguments.first, first != "[inline]" {
                    output.append("auth-user-pass")
                } else {
                    output.append(raw)
                }

            case "setenv":
                // Les variables arrivent dans l'environnement du script DNS,
                // lancé en root. Avec le `/bin/sh` de macOS — bash —, une
                // variable `BASH_FUNC_…` y remplacerait une commande.
                // `setenv opt …` ne pose aucune variable : il marque une
                // option facultative. `setenv-safe` préfixe tout par
                // `OPENVPN_` et reste permis.
                guard arguments.first == "opt" else {
                    return .failure(Refusal(line: number, reason: .forbidden("setenv")))
                }
                output.append(raw)

            case "askpass":
                // Sans argument, la phrase de passe est demandée : par le
                // pilotage, donc par Latch. Avec un fichier, root le lirait.
                guard arguments.isEmpty || arguments.first == "[inline]" else {
                    return .failure(Refusal(line: number, reason: .unsupported(
                        "« askpass » avec un fichier : la phrase de passe vient du trousseau"
                    )))
                }
                output.append(raw)

            case "http-proxy":
                // Troisième argument : un fichier d'identifiants, sauf
                // `auto` et `auto-nct`.
                if arguments.count >= 3, !["auto", "auto-nct"].contains(arguments[2]) {
                    return .failure(Refusal(line: number, reason: .unsupported(
                        "« http-proxy » avec un fichier d'identifiants : utiliser un bloc <http-proxy-user-pass>"
                    )))
                }
                output.append(raw)

            case "capath":
                return .failure(Refusal(line: number, reason: .unsupported(
                    "« capath » désigne un dossier, que Latch ne peut pas intégrer : utiliser « ca »"
                )))

            case _ where fileDirectives.contains(name):
                guard let path = arguments.first else {
                    output.append(raw)
                    continue
                }
                if path == "[inline]" {
                    output.append(raw)
                    continue
                }
                if name == "crl-verify", arguments.dropFirst().first == "dir" {
                    return .failure(Refusal(line: number, reason: .unsupported(
                        "« crl-verify … dir » désigne un dossier, que Latch ne peut pas intégrer"
                    )))
                }
                if name == "peer-fingerprint" {
                    // Une empreinte en ligne n'est pas un fichier.
                    output.append(raw)
                    continue
                }
                let url = resolve(path, relativeTo: directory)
                guard let data = readFile(url) else {
                    return .failure(Refusal(line: number, reason: .unreadableFile(url.path)))
                }
                let body: String
                if name == "pkcs12" {
                    // Seul fichier binaire : OpenVPN l'attend en base64 dans
                    // un bloc.
                    body = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
                } else {
                    guard let decoded = String(data: data, encoding: .utf8) else {
                        return .failure(Refusal(line: number, reason: .unreadableFile(url.path)))
                    }
                    body = decoded
                }
                output.append("<\(name)>")
                output.append(body.hasSuffix("\n") ? String(body.dropLast()) : body)
                output.append("</\(name)>")
                // La direction d'une clé statique suit le chemin sur la ligne
                // d'origine ; en bloc, elle devient sa propre directive.
                if ["tls-auth", "secret"].contains(name), let direction = arguments.dropFirst().first {
                    output.append("key-direction \(direction)")
                }

            default:
                output.append(raw)
            }
        }

        return .success(Sanitized(text: output.joined(separator: "\n"), needsCredentials: needsCredentials))
    }

    /// Lit un profil sur disque et l'assainit.
    static func sanitize(contentsOf url: URL) -> Result<Sanitized, Refusal> {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            return .failure(Refusal(line: 0, reason: .unreadableFile(url.path)))
        }
        return sanitize(text, relativeTo: url.deletingLastPathComponent())
    }

    // MARK: - Lecture d'une ligne

    /// Découpe une ligne comme OpenVPN : blancs, guillemets simples ou
    /// doubles, barre oblique inverse. Assez fidèle pour que `"up"` ou `u\p`
    /// soient reconnus pour ce qu'ils sont.
    static func tokenize(_ line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasToken = false
        var quote: Character?
        var escaped = false

        for character in line {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if character == "\\", quote != "'" {
                escaped = true
                hasToken = true
                continue
            }
            if let open = quote {
                if character == open {
                    quote = nil
                } else {
                    current.append(character)
                }
                continue
            }
            if character == "\"" || character == "'" {
                quote = character
                hasToken = true
                continue
            }
            if character.isWhitespace {
                if hasToken { tokens.append(current) }
                current = ""
                hasToken = false
                continue
            }
            current.append(character)
            hasToken = true
        }
        if hasToken { tokens.append(current) }
        return tokens
    }

    private static func resolve(_ path: String, relativeTo directory: URL) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        return directory.appendingPathComponent(expanded)
    }
}
