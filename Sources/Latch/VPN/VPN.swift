//
//  VPN.swift
//  Latch
//
//  SPEC §16 : un tunnel OpenVPN monté avant toute connexion aux hôtes qui
//  l'exigent. Le VPN est un objet à part, que les serveurs référencent :
//  plusieurs hôtes passent souvent par le même tunnel.
//

import Foundation

struct VPN: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    /// « Bureau »
    var name: String
    /// Le `.ovpn` de l'utilisateur, `~` accepté. Relu et assaini à chaque
    /// montée : ce qui part en root est ce que Latch vient de valider.
    var configPath: String
    /// Identifiant, si le profil exige `auth-user-pass`. Le mot de passe vit
    /// au trousseau, jamais ici (§4).
    var username: String?

    /// Le chemin, `~` développé.
    var configURL: URL {
        URL(fileURLWithPath: (configPath as NSString).expandingTildeInPath)
    }
}

extension VPN {
    enum CodingKeys: String, CodingKey { case id, name, configPath, username }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Sans profil, il n'y a rien à monter.
        configPath = try container.decode(String.self, forKey: .configPath)
        id = container.value(.id, or: UUID())
        name = container.value(.name, or: "VPN")
        username = container.optional(.username)
    }
}
