//
//  OpenVPNManagement.swift
//  Latch
//
//  SPEC §16 : l'interface de pilotage d'OpenVPN, sur un socket Unix réservé à
//  l'utilisateur. Par là, Latch suit l'état du tunnel, lui donne les
//  identifiants du trousseau et le coupe — sans root, donc sans nouvelle
//  fenêtre d'administration.
//
//  Ce fichier ne fait qu'analyser et formater : la partie réseau est dans
//  `VPNController`. Les formats viennent de `doc/management-notes.txt`
//  d'OpenVPN 2.6.
//

import Foundation

enum OpenVPNManagement {

    /// Les états annoncés par `>STATE:`.
    enum TunnelState: String, Equatable {
        case connecting = "CONNECTING"
        case wait = "WAIT"
        case auth = "AUTH"
        case authPending = "AUTH_PENDING"
        case getConfig = "GET_CONFIG"
        case assignIP = "ASSIGN_IP"
        case addRoutes = "ADD_ROUTES"
        case connected = "CONNECTED"
        case reconnecting = "RECONNECTING"
        case exiting = "EXITING"
        case resolve = "RESOLVE"
        case tcpConnect = "TCP_CONNECT"
        case unknown
    }

    /// Ce que demande `>PASSWORD:Need '…'`.
    enum Credential: Equatable {
        /// `'Auth'` : identifiant et mot de passe.
        case auth
        /// `'Private Key'` : la phrase de passe de la clé.
        case privateKey
        case other(String)

        init(_ type: String) {
            switch type {
            case "Auth": self = .auth
            case "Private Key": self = .privateKey
            default: self = .other(type)
            }
        }

        var type: String {
            switch self {
            case .auth: return "Auth"
            case .privateKey: return "Private Key"
            case .other(let type): return type
            }
        }
    }

    /// Une question posée par le serveur VPN : code à usage unique, jeton…
    struct Challenge: Equatable {
        var prompt: String
        /// La réponse peut s'afficher en clair pendant la saisie.
        var echo: Bool
        /// Défi dynamique (`CRV1`) : l'état à renvoyer, et l'identifiant que
        /// le serveur a retenu.
        var dynamicState: String?
        var dynamicUsername: String?
    }

    enum Event: Equatable {
        case info(String)
        /// `--management-hold` : le tunnel attend `hold release`.
        case hold
        case state(TunnelState, detail: String)
        case needCredential(Credential, staticChallenge: Challenge?)
        /// Identifiants refusés. Porte un défi dynamique s'il y en a un.
        case verificationFailed(Credential, challenge: Challenge?)
        case log(String)
        case fatal(String)
        /// Authentification par le navigateur : l'URL à ouvrir.
        case webAuth(URL)
        case success(String)
        case error(String)
        case other(String)
    }

    // MARK: - Analyse

    static func parse(_ line: String) -> Event {
        if line.hasPrefix("SUCCESS:") {
            return .success(line.dropFirst("SUCCESS:".count).trimmingCharacters(in: .whitespaces))
        }
        if line.hasPrefix("ERROR:") {
            return .error(line.dropFirst("ERROR:".count).trimmingCharacters(in: .whitespaces))
        }
        // Réponse à la commande `state` : `horodatage,ÉTAT,…`, sans préfixe.
        if line.first?.isNumber == true {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            if fields.count >= 2, let state = TunnelState(rawValue: fields[1]) {
                return .state(state, detail: fields.count > 2 ? fields[2] : "")
            }
            return .other(line)
        }
        guard line.hasPrefix(">"), let colon = line.firstIndex(of: ":") else {
            return .other(line)
        }
        let kind = line[line.index(after: line.startIndex)..<colon]
        let body = String(line[line.index(after: colon)...])

        switch kind {
        case "INFO":
            return .info(body)
        case "HOLD":
            return .hold
        case "STATE":
            // `horodatage,ÉTAT,détail,ip locale,ip distante,…`
            let fields = body.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 2 else { return .other(line) }
            let state = TunnelState(rawValue: fields[1]) ?? .unknown
            return .state(state, detail: fields.count > 2 ? fields[2] : "")
        case "PASSWORD":
            return parsePassword(body) ?? .other(line)
        case "LOG":
            // `horodatage,drapeaux,message` — le message peut contenir des
            // virgules.
            let fields = body.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
            return .log(fields.count == 3 ? String(fields[2]) : body)
        case "FATAL":
            return .fatal(body)
        case "INFOMSG":
            if body.hasPrefix("WEB_AUTH:"), let url = webAuthURL(body) { return .webAuth(url) }
            if body.hasPrefix("OPEN_URL:"), let url = URL(string: String(body.dropFirst("OPEN_URL:".count))) {
                return .webAuth(url)
            }
            return .info(body)
        default:
            return .other(line)
        }
    }

    /// `WEB_AUTH:drapeaux:url`
    private static func webAuthURL(_ body: String) -> URL? {
        let parts = body.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        return URL(string: String(parts[2]))
    }

    private static func parsePassword(_ body: String) -> Event? {
        if body.hasPrefix("Need ") {
            guard let type = quoted(in: body) else { return nil }
            var challenge: Challenge?
            // `SC:echo,texte` — défi statique, la réponse part avec le mot de
            // passe.
            if let range = body.range(of: " SC:") {
                let rest = body[range.upperBound...]
                let parts = rest.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 {
                    challenge = Challenge(prompt: String(parts[1]), echo: parts[0] == "1")
                }
            }
            return .needCredential(Credential(type), staticChallenge: challenge)
        }
        if body.hasPrefix("Verification Failed: ") {
            guard let type = quoted(in: body) else { return nil }
            var challenge: Challenge?
            // `['CRV1:drapeaux:état:identifiant en base64:texte']`
            if let range = body.range(of: "['CRV1:"), body.hasSuffix("']") {
                let inner = body[range.upperBound..<body.index(body.endIndex, offsetBy: -2)]
                let parts = inner.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
                if parts.count == 4 {
                    let flags = parts[0].split(separator: ",")
                    let username = Data(base64Encoded: String(parts[2]))
                        .flatMap { String(data: $0, encoding: .utf8) }
                    challenge = Challenge(
                        prompt: String(parts[3]),
                        echo: flags.contains("E"),
                        dynamicState: String(parts[1]),
                        dynamicUsername: username
                    )
                }
            }
            return .verificationFailed(Credential(type), challenge: challenge)
        }
        return nil
    }

    /// Le premier texte entre apostrophes.
    private static func quoted(in text: String) -> String? {
        guard let open = text.firstIndex(of: "'") else { return nil }
        let rest = text[text.index(after: open)...]
        guard let close = rest.firstIndex(of: "'") else { return nil }
        return String(rest[..<close])
    }

    // MARK: - Commandes

    /// Une valeur entre guillemets, comme l'attend le pilotage : `\` et `"`
    /// échappés. Un retour à la ligne terminerait la commande : refusé.
    static func quote(_ value: String) -> String? {
        guard !value.contains("\n"), !value.contains("\r") else { return nil }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func username(_ credential: Credential, _ value: String) -> String? {
        guard let type = quote(credential.type), let value = quote(value) else { return nil }
        return "username \(type) \(value)"
    }

    static func password(_ credential: Credential, _ value: String) -> String? {
        guard let type = quote(credential.type), let value = quote(value) else { return nil }
        return "password \(type) \(value)"
    }

    /// Défi statique : `SCRV1:<mot de passe en base64>:<réponse en base64>`.
    static func staticChallengeResponse(password: String, response: String) -> String {
        "SCRV1:\(Data(password.utf8).base64EncodedString()):\(Data(response.utf8).base64EncodedString())"
    }

    /// Défi dynamique : `CRV1::<état>::<réponse>`.
    static func dynamicChallengeResponse(state: String, response: String) -> String {
        "CRV1::\(state)::\(response)"
    }

    static let enableState = "state on"
    static let enableLog = "log on"
    static let releaseHold = "hold release"
    /// L'état courant, une fois : utile pour un tunnel qu'on retrouve.
    static let currentState = "state"
    static let terminate = "signal SIGTERM"
}
