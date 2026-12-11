//
//  VPNUsage.swift
//  Latch
//
//  SPEC §16, « Cycle de vie » : un VPN est utilisé tant qu'un terminal ouvert
//  vise un serveur qui le référence. Le compte est tenu ici, à part, pour être
//  testé sans tunnel ni terminal.
//

import Foundation

struct VPNUsage: Equatable {
    /// Pour chaque VPN, les terminaux qui s'en servent.
    private(set) var users: [VPN.ID: Set<UUID>] = [:]

    mutating func retain(_ vpn: VPN.ID, by session: UUID) {
        users[vpn, default: []].insert(session)
    }

    /// Le terminal se ferme. Rend les VPN dont il était le dernier
    /// utilisateur : ceux-là peuvent être coupés, après le délai de grâce.
    @discardableResult
    mutating func release(session: UUID) -> [VPN.ID] {
        var unused: [VPN.ID] = []
        for (vpn, sessions) in users where sessions.contains(session) {
            var remaining = sessions
            remaining.remove(session)
            if remaining.isEmpty {
                users[vpn] = nil
                unused.append(vpn)
            } else {
                users[vpn] = remaining
            }
        }
        return unused
    }

    func isUsed(_ vpn: VPN.ID) -> Bool {
        !(users[vpn]?.isEmpty ?? true)
    }
}
