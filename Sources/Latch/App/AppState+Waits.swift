//
//  AppState+Waits.swift
//  Latch
//
//  « À toi » : les sessions Claude qui t'attendent, tous hôtes confondus. Les
//  pastilles disent laquelle attend quand on la regarde ; cette liste dit par
//  laquelle commencer.
//

import AppKit
import Combine

extension AppState {

    /// Ce qui t'attend, le plus pressant d'abord.
    var claudeWaits: [ClaudeWait] {
        ClaudeWait.ordered(claudeRosters.keys.flatMap { host in
            roster(on: host)?.waits(on: host, panes: livePanes[host]) ?? []
        }.filter { dismissedWaits[$0.id] != $0.attention })
    }

    /// Le nom de la fenêtre, puis celui de sa session : le premier est celui
    /// qu'on donne à la main, et la place manque pour le second. Une fenêtre
    /// seule ne donne le sien que s'il a été choisi — tmux la nomme sinon
    /// d'après ce qui y tourne, et ça n'apprend rien.
    func placeName(ofWindow id: String, on host: String) -> String {
        let session = TmuxInspector.session(ofWindow: id)
        let name = shortcut(forSession: session, on: host)?.displayName ?? session
        let windows = liveWindows(on: host, session: session)
        guard let window = windows.first(where: { $0.id == id }),
              !window.name.isEmpty, window.name != name
        else { return name }
        let isChosen = window.currentCommand.map { $0 != window.name } ?? false
        guard windows.count > 1 || isChosen else { return name }
        return "\(window.name) · \(name)"
    }

    /// Mène à la fenêtre. Une session sans raccourci ni terminal n'a rien à
    /// montrer : le builder s'ouvre dessus, comme depuis sa ligne.
    func openWindow(_ id: String, on host: String) {
        let session = TmuxInspector.session(ofWindow: id)
        if shortcut(forSession: session, on: host) == nil, tab(forSession: session, on: host) == nil {
            if let live = liveSessions[host]?.first(where: { $0.name == session }) {
                adopt(live, on: host)
            }
            return
        }
        guard let index = id.split(separator: ":").last.flatMap({ Int($0) }) else { return }
        let window = liveWindows(on: host, session: session).first { $0.index == index }
            ?? LiveWindow(session: session, index: index, name: "", isActive: false)
        select(window, on: host)
    }

    /// ⌘J : la première attente, ou la suivante quand on en regarde déjà une.
    func openNextWait() {
        let waits = claudeWaits
        let current = waits.first { wait in
            guard let index = wait.windowIndex else { return false }
            let window = LiveWindow(session: wait.session, index: index, name: "", isActive: true)
            return presence(ofWindow: window, on: wait.host) == .focused
        }
        guard let next = ClaudeWait.next(after: current?.id, in: waits) else { return }
        openWindow(next.window, on: next.host)
    }

    /// Un tour fini n'appelle pas toujours de réponse : on peut l'écarter.
    func dismiss(_ wait: ClaudeWait) {
        dismissedWaits[wait.id] = wait.attention
    }

    /// Claude a repris : sa prochaine attente sera une autre, à montrer.
    func forgetAnsweredDismissals(on host: String) {
        guard !dismissedWaits.isEmpty else { return }
        let waiting = Set((claudeRosters[host]?.activities ?? [:])
            .filter { $0.value.needsAttention }
            .map { "\(host)|\($0.key)" })
        let kept = dismissedWaits.filter { !$0.key.hasPrefix("\(host)|") || waiting.contains($0.key) }
        if kept.count != dismissedWaits.count { dismissedWaits = kept }
    }

    /// L'icône du Dock porte le nombre d'attentes, et une notification cliquée
    /// mène à la sienne.
    func observeWaits() -> AnyCancellable {
        Notifier.onOpen = { [weak self] host, window in self?.openWindow(window, on: host) }
        return Publishers.CombineLatest4($claudeRosters, $livePanes, $liveSessions, $dismissedWaits)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let count = self.claudeWaits.count
                let label = count == 0 ? nil : String(count)
                if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
            }
    }
}
