//
//  VPNLaunch.swift
//  Latch
//
//  SPEC §16, « Montée du tunnel » : la commande que root exécute, après la
//  fenêtre d'administration de macOS. Fonction pure, testée comme le
//  `CommandBuilder` : c'est la seule ligne de Latch qui tourne en root.
//
//  Le binaire et le script DNS sont copiés dans un dossier qui appartient à
//  root, puis vérifiés **sur ces copies**. Vérifier dans le bundle puis lancer
//  depuis le bundle laisserait un intervalle pendant lequel le fichier peut
//  changer ; une copie de root, elle, ne bouge plus.
//

import Foundation

enum VPNLaunch {

    /// Où vivent les copies de root : binaire, script, profils assainis.
    static let supportDirectory = "/Library/Application Support/app.latch.Latch"
    /// Sockets de pilotage et fichiers de PID, effacés au redémarrage.
    static let runDirectory = "/var/run/app.latch.Latch"

    /// Code de sortie quand un hash ne correspond pas : le binaire ou le
    /// script a été modifié. Latch le dit, et ne relance pas.
    static let modifiedBinaryStatus: Int32 = 90
    /// Un des dossiers de root est un lien symbolique : quelqu'un a préparé
    /// le terrain, on s'arrête.
    static let unsafeDirectoryStatus: Int32 = 91

    static func socketPath(for id: UUID) -> String {
        "\(runDirectory)/\(id.uuidString.lowercased()).sock"
    }

    static func pidPath(for id: UUID) -> String {
        "\(runDirectory)/\(id.uuidString.lowercased()).pid"
    }

    struct Payload: Equatable {
        var vpnID: UUID
        /// L'utilisateur du Mac, seul admis sur le socket de pilotage.
        var user: String
        /// Les fichiers du bundle, copiés puis vérifiés.
        var bundledOpenVPN: String
        var bundledDNSScript: String
        var openVPNSHA256: String
        var dnsScriptSHA256: String
        /// Le profil assaini : exactement ce que root lira.
        var config: String
    }

    /// La commande shell complète, à exécuter en root.
    ///
    /// Les dossiers ne changent que dans les tests, qui font réellement
    /// tourner la commande dans un dossier temporaire.
    static func rootCommand(
        _ payload: Payload,
        supportDirectory: String = VPNLaunch.supportDirectory,
        runDirectory: String = VPNLaunch.runDirectory,
        socketWaitSteps: Int = 50
    ) -> String {
        let id = payload.vpnID.uuidString.lowercased()
        let support = ShellQuoting.singleQuoted(supportDirectory)
        let run = ShellQuoting.singleQuoted(runDirectory)
        let delimiter = heredocDelimiter(for: payload.config)
        let config = payload.config.hasSuffix("\n") ? payload.config : payload.config + "\n"

        return """
        set -e
        D=\(support)
        R=\(run)
        for d in "$D" "$D/vpn" "$R"; do
          [ -L "$d" ] && exit \(unsafeDirectoryStatus)
          install -d -o root -g wheel -m 755 "$d"
        done
        chmod 700 "$D/vpn"
        install -o root -g wheel -m 755 \(ShellQuoting.singleQuoted(payload.bundledOpenVPN)) "$D/openvpn"
        install -o root -g wheel -m 755 \(ShellQuoting.singleQuoted(payload.bundledDNSScript)) "$D/latch-vpn-dns.sh"
        [ "$(shasum -a 256 "$D/openvpn" | cut -d' ' -f1)" = \(ShellQuoting.singleQuoted(payload.openVPNSHA256.lowercased())) ] || exit \(modifiedBinaryStatus)
        [ "$(shasum -a 256 "$D/latch-vpn-dns.sh" | cut -d' ' -f1)" = \(ShellQuoting.singleQuoted(payload.dnsScriptSHA256.lowercased())) ] || exit \(modifiedBinaryStatus)
        rm -f "$D/vpn/\(id).ovpn"
        (
        umask 077
        cat > "$D/vpn/\(id).ovpn" <<'\(delimiter)'
        \(config)\(delimiter)
        )
        rm -f "$R/\(id).sock"
        "$D/openvpn" --config "$D/vpn/\(id).ovpn" \\
          --daemon latch-vpn-\(id) \\
          --writepid "$R/\(id).pid" \\
          --management "$R/\(id).sock" unix \\
          --management-client-user \(ShellQuoting.singleQuoted(payload.user)) \\
          --management-hold --management-query-passwords \\
          --auth-retry interact \\
          --script-security 2 \\
          --up "$D/latch-vpn-dns.sh" --down "$D/latch-vpn-dns.sh" --up-restart
        # openvpn s'est détaché. Son socket naît avec les droits de root : on
        # le donne à l'utilisateur, seul à pouvoir s'y connecter. openvpn
        # vérifie en plus l'identité de qui s'y connecte.
        i=0
        while [ ! -S "$R/\(id).sock" ] && [ $i -lt \(socketWaitSteps) ]; do sleep 0.1; i=$((i + 1)); done
        if [ -S "$R/\(id).sock" ]; then
          chown \(ShellQuoting.singleQuoted(payload.user)) "$R/\(id).sock"
          chmod 700 "$R/\(id).sock"
        fi
        """
    }

    /// Un délimiteur de heredoc qui n'apparaît dans aucune ligne du profil :
    /// sinon, la ligne qui le contient fermerait le bloc, et la suite du
    /// profil serait exécutée comme du shell — en root.
    static func heredocDelimiter(for text: String) -> String {
        let lines = Set(text.components(separatedBy: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        })
        var delimiter = "LATCH_OVPN"
        while lines.contains(where: { $0.contains(delimiter) }) {
            delimiter += "_X"
        }
        return delimiter
    }

    /// Le script AppleScript qui fait apparaître la fenêtre d'administration
    /// de macOS et exécute la commande en root. `prompt` est le texte de la
    /// fenêtre : il dit pourquoi Latch demande les droits.
    static func appleScript(for command: String, prompt: String? = nil) -> String {
        let withPrompt = prompt.map { " with prompt \"\(appleScriptEscaped($0))\"" } ?? ""
        return "do shell script \"\(appleScriptEscaped(command))\"\(withPrompt) with administrator privileges"
    }

    private static func appleScriptEscaped(_ text: String) -> String {
        var escaped = ""
        for character in text {
            switch character {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            default: escaped.append(character)
            }
        }
        return escaped
    }
}
