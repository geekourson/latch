//
//  SSHPasswordSource.swift
//  Latch
//
//  Ce qui répond quand ssh demande un mot de passe (§11). Le trousseau
//  d'abord ; sinon Latch le demande, avec la case « Garder dans le
//  trousseau ». Une invite qui revient après une réponse veut dire que la
//  réponse a été refusée : celle du trousseau est alors oubliée, et la
//  question posée à nouveau plutôt que de rejouer un mot de passe faux.
//

import Foundation

@MainActor
final class SSHPasswordSource {

    /// L'accès au trousseau, remplaçable dans les tests.
    struct Vault {
        var load: () -> String?
        var store: (String) throws -> Void
        var remove: () -> Void

        static func keychain(alias: String, account: String) -> Vault {
            Vault(
                load: { Keychain.password(alias: alias, account: account) },
                store: { try Keychain.store($0, alias: alias, account: account) },
                remove: { _ = Keychain.remove(alias: alias, account: account) }
            )
        }
    }

    let destination: String
    var prompter: VPNPrompting
    private let vault: Vault

    /// Une réponse est partie depuis le lancement de la commande.
    private var hasAnswered = false
    /// …et elle est (désormais) celle du trousseau.
    private var answeredFromVault = false

    init(destination: String, prompter: VPNPrompting? = nil, vault: Vault) {
        self.destination = destination
        self.prompter = prompter ?? AlertVPNPrompter()
        self.vault = vault
    }

    /// Une nouvelle commande, une nouvelle authentification.
    func reset() {
        hasAnswered = false
        answeredFromVault = false
    }

    /// Le mot de passe à taper, ou `nil` pour laisser l'utilisateur répondre
    /// lui-même dans le terminal.
    func answer() -> String? {
        if hasAnswered, answeredFromVault {
            vault.remove()
        }
        if !hasAnswered, let saved = vault.load() {
            hasAnswered = true
            answeredFromVault = true
            return saved
        }

        let refused = hasAnswered
        hasAnswered = true
        answeredFromVault = false
        let question = VPNQuestion(
            title: localized("Mot de passe ssh"),
            message: refused
                ? String(format: localized("%@ a refusé le mot de passe. Réessaie :"), destination)
                : String(format: localized("%@ demande un mot de passe."), destination),
            secure: true,
            offerToSave: true
        )
        guard let reply = prompter.ask(question) else { return nil }
        if reply.save, (try? vault.store(reply.value)) != nil {
            answeredFromVault = true
        }
        return reply.value
    }
}
