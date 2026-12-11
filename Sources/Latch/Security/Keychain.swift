//
//  Keychain.swift
//  Latch
//
//  SPEC §11 : « Si un mot de passe est indispensable : lecture depuis le
//  trousseau (`kSecClassInternetPassword`) ».
//
//  Le fichier de configuration ne contient jamais de secret (§4). Quand un
//  hôte refuse obstinément les clés, le mot de passe vit ici et nulle part
//  ailleurs — pas dans le JSON, pas dans une variable d'environnement, pas sur
//  une ligne de commande.
//

import Foundation
import Security

enum Keychain {

    enum KeychainError: LocalizedError {
        case failed(status: OSStatus)

        var errorDescription: String? {
            guard case .failed(let status) = self else { return nil }
            let message = SecCopyErrorMessageString(status, nil) as String?
            return message ?? "Erreur du trousseau (\(status))."
        }
    }

    /// La requête qui identifie une entrée. `kSecAttrProtocolSSH` la range avec
    /// les autres secrets ssh du trousseau, là où l'utilisateur ira la chercher.
    private static func query(alias: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassInternetPassword,
            kSecAttrProtocol as String: kSecAttrProtocolSSH,
            kSecAttrServer as String: alias,
            kSecAttrAccount as String: account,
        ]
    }

    static func password(alias: String, account: String) -> String? {
        var request = query(alias: alias, account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func store(_ password: String, alias: String, account: String) throws {
        let request = query(alias: alias, account: account)
        let payload = Data(password.utf8)

        // Remplacer proprement plutôt qu'empiler des doublons.
        let update = SecItemUpdate(
            request as CFDictionary, [kSecValueData as String: payload] as CFDictionary
        )
        if update == errSecSuccess { return }

        guard update == errSecItemNotFound else { throw KeychainError.failed(status: update) }

        var creation = request
        creation[kSecValueData as String] = payload
        creation[kSecAttrLabel as String] = "Latch — \(alias)"
        let status = SecItemAdd(creation as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.failed(status: status) }
    }

    @discardableResult
    static func remove(alias: String, account: String) -> Bool {
        SecItemDelete(query(alias: alias, account: account) as CFDictionary) == errSecSuccess
    }

    static func hasPassword(alias: String, account: String) -> Bool {
        var request = query(alias: alias, account: account)
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(request as CFDictionary, nil) == errSecSuccess
    }
}

// MARK: - VPN (§16)

/// Les secrets d'un VPN : mot de passe et phrase de passe de la clé. Rangés
/// comme mots de passe génériques sous un service propre à Latch, un compte
/// par VPN — `<id>` pour le mot de passe, `<id>.key` pour la clé.
extension Keychain {

    static let vpnService = "app.latch.Latch.vpn"

    enum VPNSecret {
        case password, privateKey

        func account(for vpn: UUID) -> String {
            switch self {
            case .password: return vpn.uuidString
            case .privateKey: return vpn.uuidString + ".key"
            }
        }
    }

    private static func vpnQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: vpnService,
            kSecAttrAccount as String: account,
        ]
    }

    static func secret(_ kind: VPNSecret, of vpn: UUID) -> String? {
        var request = vpnQuery(kind.account(for: vpn))
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func store(_ value: String, as kind: VPNSecret, of vpn: UUID, label: String) throws {
        let request = vpnQuery(kind.account(for: vpn))
        let payload = Data(value.utf8)
        let update = SecItemUpdate(request as CFDictionary, [kSecValueData as String: payload] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.failed(status: update) }

        var creation = request
        creation[kSecValueData as String] = payload
        creation[kSecAttrLabel as String] = "Latch — VPN \(label)"
        let status = SecItemAdd(creation as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.failed(status: status) }
    }

    @discardableResult
    static func remove(_ kind: VPNSecret, of vpn: UUID) -> Bool {
        SecItemDelete(vpnQuery(kind.account(for: vpn)) as CFDictionary) == errSecSuccess
    }
}
