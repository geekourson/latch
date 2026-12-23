//
//  SidebarView.swift
//  Latch
//
//  SPEC §9.1 : ~180 px, **sans bordure** — la séparation se fait par le vide.
//  Serveurs en gras, sessions indentées en mono en dessous, une pastille d'état
//  par serveur.
//

import AppKit
import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(app.store.servers) { server in
                        ServerSection(server: server)
                    }

                    let loose = app.store.unattachedShortcuts
                    if !loose.isEmpty {
                            if !app.store.servers.isEmpty { Spacer().frame(height: 14) }
                        LocalSectionHeader()
                        ForEach(loose) { shortcut in
                            ShortcutRow(shortcut: shortcut)

                            ForEach(app.liveWindows(on: "",
                                                    session: shortcut.connection.tmuxSession)) { window in
                                WindowRow(window: window, host: "")
                            }
                        }

                        ForEach(app.orphanSessions(on: "")) { session in
                            OrphanRow(session: session, host: "")
                        }
                    }

                    let panels = app.panels
                    if !panels.isEmpty {
                        Spacer().frame(height: 14)
                        PanelsHeader()
                        ForEach(panels) { session in
                            PanelRow(session: session)
                        }
                    }

                    if app.store.servers.isEmpty && loose.isEmpty {
                        EmptySidebar()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 34)  // sous les feux de circulation
                .padding(.bottom, 12)
            }

            Spacer(minLength: 0)

            // Hors du défilement, et en bas : elle grandit vers le haut sans
            // décaler les sessions sous le pointeur, et reste toujours visible.
            WaitsSection()

            // 180 px tiennent tout juste les deux : espacements resserrés, et
            // jamais de retour à la ligne.
            HStack(spacing: 6) {
                // La version installée, toujours sous les yeux : c'est elle
                // qu'on cherche quand une release vient de sortir.
                if let version = Self.version {
                    Text(version)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color.latchTextFaint)
                        .fixedSize()
                        .textSelection(.enabled)

                    Rectangle()
                        .fill(Color.latchTextFaint.opacity(0.5))
                        .frame(width: 1, height: 10)
                }

                Button {
                    app.newShortcut()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                        Text("Nouvelle session")
                            .lineLimit(1)
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Color.latchTextDim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
        }
        .frame(width: 180)
        .background(Color.latchBackground)
    }

    private static let version = (Bundle.main.object(
        forInfoDictionaryKey: "CFBundleShortVersionString") as? String).map { "v" + $0 }
}

// MARK: - À toi

/// Les sessions Claude qui t'attendent, tous hôtes confondus. Absente quand
/// rien n'attend : la barre reste calme.
private struct WaitsSection: View {
    @EnvironmentObject private var app: AppState

    @State private var showsAll = false

    private static let rowHeight: CGFloat = 34

    var body: some View {
        let waits = app.claudeWaits
        let shown = showsAll ? waits.count : ClaudeWait.shownCount(of: waits.count)
        let hidden = waits.count - shown
        if !waits.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text("À toi")
                        .foregroundStyle(Color.latchText)
                    Text(verbatim: "\(waits.count)")
                        .foregroundStyle(Color.latchTextFaint)
                }
                .font(.system(size: 12, weight: .semibold))
                .padding(.vertical, 4)
                .help(localized("Aller à ce qui t'attend") + " — ⌘J")

                // Les âges avancent sans qu'aucun événement n'arrive.
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    // Dépliée, elle défile plutôt que de chasser les sessions.
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(waits.prefix(shown)) { wait in
                                WaitRow(wait: wait, now: context.date)
                                    .frame(height: Self.rowHeight)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: Self.rowHeight * CGFloat(min(shown, 8)))
                }

                if hidden > 0 || (showsAll && ClaudeWait.shownCount(of: waits.count) < waits.count) {
                    Button {
                        showsAll.toggle()
                    } label: {
                        Text(showsAll
                            ? localized("Réduire")
                            : String(format: localized("+ %d autres"), hidden))
                            .font(.system(size: 10))
                            .foregroundStyle(Color.latchTextDim)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 13)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)
        }
    }
}

private struct WaitRow: View {
    @EnvironmentObject private var app: AppState
    let wait: ClaudeWait
    let now: Date

    @State private var isHovering = false

    private var place: String { app.placeName(ofWindow: wait.window, on: wait.host) }

    private var reason: String {
        switch wait.attention {
        case .permission:
            return wait.tool.map { String(format: localized("autorisation : %@"), $0) }
                ?? localized("autorisation")
        case .reply:
            return wait.tool == HookEvent.questionTool ? localized("question") : localized("réponse")
        }
    }

    private var detail: String {
        // L'hôte d'abord : un nom d'outil MCP est long, et c'est lui qu'on
        // peut couper.
        "\(wait.host.isEmpty ? localized("ce Mac") : wait.host) · \(reason)"
    }

    var body: some View {
        Button {
            app.openWindow(wait.window, on: wait.host)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                ClaudeDot(activity: ClaudeActivity(isActive: true, attention: wait.attention), size: 6)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        MarqueeText(text: place, isActive: isHovering)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Color.latchText)
                        Spacer(minLength: 0)
                        if let since = wait.since {
                            Text(LiveSession.shortAge(since: since, now: now))
                                .font(.system(size: 10))
                                .foregroundStyle(Color.latchTextFaint)
                                .fixedSize()
                        }
                    }
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.latchTextDim)
                        .lineLimit(1)
                }
            }
            .padding(.trailing, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(place) — \(detail)")
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Écarter jusqu'à la prochaine demande") { app.dismiss(wait) }
        }
    }
}

// MARK: - Serveur

private struct ServerSection: View {
    @EnvironmentObject private var app: AppState
    let server: Server

    @State private var confirmsRemoval = false

    private var shortcutCount: Int { app.store.shortcuts(for: server).count }

    /// Le VPN à monter avant de joindre cet hôte (§16).
    private var vpnBinding: Binding<UUID?> {
        Binding(
            get: { server.vpnID },
            set: { id in
                var updated = server
                updated.vpnID = id
                app.store.update(updated)
            }
        )
    }

    /// Retirer un serveur ne touche **rien** sur la machine distante : ni les
    /// sessions tmux, ni les clés, ni les hooks. C'est une entrée de la barre
    /// latérale qui disparaît, et rien d'autre — les orphelines n'ont donc pas
    /// à être rangées avant.
    private var removalExplanation: String {
        var parts = [localized(
            "Rien n'est touché sur l'hôte : les sessions tmux, les clés et les hooks restent en place.")]
        let orphans = app.orphanSessions(on: server.sshAlias).count
        if orphans > 0 {
            parts.append(String(
                format: localized("Ses %d session(s) sans raccourci ne sont pas fermées."), orphans))
        }
        if shortcutCount > 0 {
            parts.append(String(
                format: localized("Ses %d raccourci(s) peuvent être gardés ou retirés avec lui."),
                shortcutCount))
        }
        parts.append(localized("Un serveur retiré revient dès qu'un raccourci le désigne à nouveau."))
        return parts.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 7) {
                StatusDot(status: app.status(of: server))
                Text(server.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.latchText)
                    .lineLimit(1)

                if let activity = app.claudeActivity(on: server.sshAlias) {
                    ClaudeDot(activity: activity)
                }

                Spacer(minLength: 0)
                if let vpn = app.store.vpn(id: server.vpnID) {
                    VPNBadge(vpn: vpn, status: app.vpn.status(of: vpn.id))
                }
                if needsUpgrade {
                    Button {
                        app.upgradingTarget = .server(server)
                    } label: {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(Color.latchAccent)
                    }
                    .buttonStyle(.plain)
                    .help(ServerCapabilities.degradation(for: server.probe).consequence)
                }
            }
            .padding(.vertical, 4)
            .contextMenu {
                Button("Sonder à nouveau") {
                    Task { await app.store.probe(serverID: server.id, force: true) }
                }
                Button("Améliorer cet hôte…") { app.upgradingTarget = .server(server) }
                Divider()
                Picker("VPN", selection: vpnBinding) {
                    Text("Aucun").tag(UUID?.none)
                    ForEach(app.store.vpns) { vpn in
                        Text(vpn.name).tag(UUID?.some(vpn.id))
                    }
                }
                if app.store.vpns.isEmpty {
                    Text("Les VPN s'ajoutent dans les Réglages.")
                }
                Divider()
                Button("Nouvelle session ici") { app.newShortcut(host: server.sshAlias) }
                Divider()
                Button("Retirer ce serveur…", role: .destructive) { confirmsRemoval = true }
            }
            .confirmationDialog(
                "Retirer « \(server.name) » de la barre latérale ?",
                isPresented: $confirmsRemoval,
                titleVisibility: .visible
            ) {
                if shortcutCount > 0 {
                    Button("Retirer avec ses \(shortcutCount) raccourci(s)", role: .destructive) {
                        app.removeServer(server, withShortcuts: true)
                    }
                }
                Button("Retirer le serveur seul") {
                    app.removeServer(server, withShortcuts: false)
                }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text(removalExplanation)
            }

            ForEach(app.store.shortcuts(for: server)) { shortcut in
                ShortcutRow(shortcut: shortcut)

                // Les vraies fenêtres tmux, telles que le serveur les voit.
                ForEach(app.liveWindows(on: server.sshAlias,
                                        session: shortcut.connection.tmuxSession)) { window in
                    WindowRow(window: window, host: server.sshAlias)
                }
            }

            ForEach(app.orphanSessions(on: server.sshAlias)) { session in
                OrphanRow(session: session, host: server.sshAlias)
            }
        }
        .padding(.top, 8)
    }

    private var needsUpgrade: Bool {
        guard !server.skipUpgradePrompt else { return false }
        return ServerCapabilities.degradation(for: server.probe).isDegraded
    }
}

// MARK: - Raccourci

private struct ShortcutRow: View {
    @EnvironmentObject private var app: AppState
    let shortcut: Shortcut

    @State private var isHovering = false

    private var openTab: TerminalSession? { app.tab(for: shortcut) }

    private var isSelected: Bool {
        app.selectedTab?.shortcutID == shortcut.id
    }

    private var isOnScreen: Bool {
        app.tabs(of: shortcut).contains { app.layout.zone(showing: $0.id) != nil }
    }

    private var item: SidebarItem { .shortcut(shortcut.id) }

    var body: some View {
        Button {
            // ⌥-clic : à côté, comme le bouton qui apparaît au survol.
            if NSEvent.modifierFlags.contains(.option) {
                app.showBeside(item)
            } else {
                Task { await app.open(shortcut) }
            }
        } label: {
            HStack(spacing: 6) {
                // Une ligne, toujours : les boutons du survol prennent leur
                // place au nom, qui se coupe au lieu de passer à la ligne —
                // et défile pour se lire en entier.
                MarqueeText(text: shortcut.displayName, isActive: isHovering)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(isSelected || isOnScreen ? Color.latchText : Color.latchTextDim)

                // Le témoin du serveur dit qu'une session veut quelque chose ;
                // celui-ci dit laquelle, quand ses fenêtres ne le disent pas
                // déjà.
                if let activity = app.claudeActivityOnRow(
                    ofSession: shortcut.connection.tmuxSession,
                    on: shortcut.connection.host
                ) {
                    ClaudeDot(activity: activity)
                }

                Spacer(minLength: 0)

                // Les boutons n'apparaissent qu'au survol : au repos, la barre
                // reste calme.
                if isHovering {
                    OpenBesideButton(item: item)
                    Button {
                        app.newWindow(in: shortcut)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(Color.latchTextDim)
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Nouvelle fenêtre")
                } else if let openTab {
                    // L'état de la connexion, que portait l'onglet.
                    ConnectionDot(session: openTab)
                }
            }
            .padding(.leading, 15)
            .padding(.trailing, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isSelected ? Color.latchSurfaceHigh : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // L'infobulle porte ce que la ligne ne montre pas : la session tmux
        // réelle, quand un libellé la remplace.
        .help(shortcut.displayName == shortcut.connection.tmuxSession
            ? shortcut.connection.host
            : shortcut.connection.tmuxSession)
        .onHover { hovering in
            isHovering = hovering
        }
        .onDrag {
            app.draggedItem = item
            return NSItemProvider(object: shortcut.displayName as NSString)
        }
        .contextMenu {
            Button("Ouvrir à côté") { app.showBeside(item) }
            Button("Nouvelle fenêtre") { app.newWindow(in: shortcut) }
            // Ferme le terminal, pas la session : tmux continue sur l'hôte.
            // Ses vues partent avec lui.
            if openTab != nil {
                Button("Déconnecter") {
                    app.tabs(of: shortcut).forEach { app.close(tabID: $0.id) }
                }
            }
            Divider()
            Button("Modifier…") { app.editedShortcut = shortcut }
            Button("Supprimer", role: .destructive) {
                app.store.remove(shortcutID: shortcut.id)
            }
        }
    }
}

/// Une fenêtre tmux réelle (§12, v0.4). Un clic l'affiche : dans sa zone si
/// elle est à l'écran, sinon dans la zone de sa session — qui bascule dessus.
/// Glissée sur une zone, ou ouverte « à côté », elle s'affiche à côté des
/// autres fenêtres de la même session (voir `AppState+Windows`).
private struct WindowRow: View {
    @EnvironmentObject private var app: AppState
    let window: LiveWindow
    let host: String

    private var item: SidebarItem? {
        app.shortcut(forSession: window.session, on: host).map { .window($0.id, index: window.index) }
    }

    private var presence: AppState.WindowPresence {
        app.presence(ofWindow: window, on: host)
    }

    @State private var isRenaming = false
    @State private var newName = ""
    @State private var confirmsClosing = false
    @State private var isHovering = false

    var body: some View {
        Group {
            if isRenaming {
                // Pas de bouton pendant la saisie : il avalerait les clics
                // destinés au champ.
                row
            } else {
                // Un `Button`, pas un `.onTapGesture` : dans la barre latérale,
                // qui défile, un geste de tap attend de perdre l'arbitrage
                // contre le défilement avant de se déclencher.
                Button {
                    if NSEvent.modifierFlags.contains(.option), let item {
                        app.showBeside(item)
                    } else {
                        app.select(window, on: host)
                    }
                } label: { row }
                    .buttonStyle(.plain)
            }
        }
        .onDrag {
            app.draggedItem = item
            return NSItemProvider(object: window.name as NSString)
        }
        .contextMenu {
            if let item {
                Button("Ouvrir à côté") { app.showBeside(item) }
            }
            Button("Renommer…") {
                newName = window.name
                isRenaming = true
            }
            Button("Nouvelle fenêtre ici") { app.newWindow(inSession: window.session, on: host) }
            if app.shortcut(forSession: window.session, on: host) != nil {
                Button("Ajouter au raccourci…") { app.rememberWindow(window, on: host) }
            }
            Divider()
            Button("Fermer la fenêtre…", role: .destructive, action: requestClose)
        }
        .confirmationDialog(
            "Fermer la fenêtre « \(window.name) » ?",
            isPresented: $confirmsClosing,
            titleVisibility: .visible
        ) {
            Button("Fermer", role: .destructive) { app.closeWindow(window, on: host) }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Ce qui y tourne sera interrompu.")
        }
    }

    /// Le contenu de la ligne, séparé pour pouvoir l'envelopper — ou non —
    /// dans un bouton selon qu'on la lit ou qu'on la renomme.
    private var row: some View {
        HStack(spacing: 5) {
            Text("\(window.index)")
                .foregroundStyle(Color.latchTextFaint)

            if isRenaming {
                TextField("nom", text: $newName)
                    .textFieldStyle(.plain)
                    .foregroundStyle(Color.latchText)
                    .onSubmit { commitRename() }
            } else {
                MarqueeText(text: window.name, isActive: isHovering)
                    .foregroundStyle(presence == .hidden ? Color.latchTextDim : Color.latchText)
                    .layoutPriority(1)
                // Le témoin le plus précis : celui du Claude de cette fenêtre.
                if let activity = app.claudeActivity(in: window, on: host) {
                    ClaudeDot(activity: activity)
                }
                Spacer(minLength: 4)
                if isHovering {
                    if let item { OpenBesideButton(item: item) }
                    Button(action: requestClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(Color.latchTextDim)
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Fermer la fenêtre")
                } else if let command = window.currentCommand, command != window.name {
                    Text(command)
                        .foregroundStyle(Color.latchTextFaint)
                        .lineLimit(1)
                        .layoutPriority(0)
                }
            }
        }
        .font(.system(size: 10.5, design: .monospaced))
        .padding(.leading, 28)
        .padding(.trailing, 6)
        // Une cible cliquable de deux pixels de haut n'est pas cliquable.
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(presence == .focused ? Color.latchSurfaceHigh
                      : presence == .onScreen ? Color.latchSurface : .clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }

    private func commitRename() {
        app.renameWindow(window, to: newName, on: host)
        isRenaming = false
    }

    /// Un shell nu se ferme sans question : il n'y a rien à perdre, et
    /// demander à chaque fois rendrait la croix pénible. Dès que quelque chose
    /// tourne — `claude`, `vim`, un build — on confirme.
    private func requestClose() {
        if window.isIdleShell {
            app.closeWindow(window, on: host)
        } else {
            confirmsClosing = true
        }
    }
}

/// Une session tmux que plus aucun raccourci ne désigne. Elle existe, elle
/// occupe le serveur, et sans cette ligne personne ne la verrait jamais.
///
/// Latch ne la ferme pas de lui-même : derrière un nom oublié peut tourner un
/// travail qui compte, et tmux ne dit pas la différence.
private struct OrphanRow: View {
    @EnvironmentObject private var app: AppState
    let session: LiveSession
    let host: String

    @State private var confirmsClosing = false

    var body: some View {
        HStack(spacing: 6) {
            // Le nom passe avant l'âge : c'est lui qui permet de reconnaître la
            // session, et 180 px ne suffisent pas toujours aux deux.
            Text(session.name)
                .foregroundStyle(Color.latchTextFaint)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 4)
            Text(session.shortAge)
                .foregroundStyle(Color.latchTextFaint.opacity(0.7))
                .lineLimit(1)
                .layoutPriority(0)
        }
        .font(.system(size: 10.5, design: .monospaced))
        .italic()
        .padding(.leading, 15)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .help("Session sans raccourci — \(session.summary)")
        .contextMenu {
            Button("Créer un raccourci ici") { app.adopt(session, on: host) }
            Divider()
            Button("Fermer la session…", role: .destructive) { confirmsClosing = true }
        }
        .confirmationDialog(
            "Fermer la session « \(session.name) » ?",
            isPresented: $confirmsClosing,
            titleVisibility: .visible
        ) {
            Button("Fermer la session", role: .destructive) {
                app.closeSession(session, on: host)
            }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text(
                String(
                    format: localized("%@. Tout ce qui y tourne sera interrompu, et ce qui n'a pas été enregistré sera perdu."),
                    session.summary
                )
            )
        }
    }
}

// MARK: - Panneaux

/// Un terminal ouvert par Latch, sans raccourci : il n'a pas d'autre accès
/// que cette ligne. La croix le ferme — il n'y a pas de session tmux derrière.
private struct PanelRow: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var session: TerminalSession

    @State private var isHovering = false

    private var isSelected: Bool { app.selectedTabID == session.id }

    var body: some View {
        Button {
            if NSEvent.modifierFlags.contains(.option) {
                app.showBeside(.tab(session.id))
            } else {
                app.show(session.id)
            }
        } label: {
            HStack(spacing: 6) {
                Text(session.title)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(isSelected ? Color.latchText : Color.latchTextDim)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if isHovering {
                    OpenBesideButton(item: .tab(session.id))
                    Button {
                        app.close(tabID: session.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(Color.latchTextDim)
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Fermer")
                } else {
                    ConnectionDot(session: session)
                }
            }
            .padding(.leading, 15)
            .padding(.trailing, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isSelected ? Color.latchSurfaceHigh : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(session.host.isEmpty ? localized("ce Mac") : session.host)
        .onHover { hovering in
            isHovering = hovering
        }
        .onDrag {
            app.draggedItem = .tab(session.id)
            return NSItemProvider(object: session.title as NSString)
        }
        .contextMenu {
            Button("Ouvrir à côté") { app.showBeside(.tab(session.id)) }
            Button("Fermer") { app.close(tabID: session.id) }
        }
    }
}

/// « Ouvrir à côté » : la zone active se coupe pour accueillir la session.
private struct OpenBesideButton: View {
    @EnvironmentObject private var app: AppState
    let item: SidebarItem

    var body: some View {
        Button {
            app.showBeside(item)
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Color.latchTextDim)
                .frame(width: 16, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(localized("Ouvrir à côté") + " — ⌥ clic")
    }
}

private struct PanelsHeader: View {
    var body: some View {
        Text("Panneaux")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.latchText)
            .padding(.vertical, 4)
    }
}

/// L'état de la connexion d'un terminal ouvert — la pastille que portait son
/// onglet. Observée à part : la barre latérale ne se redessine pas à chaque
/// changement d'état d'une session.
private struct ConnectionDot: View {
    @ObservedObject var session: TerminalSession

    var body: some View {
        Circle()
            .fill(session.connection.dotColor)
            .frame(width: 5, height: 5)
            .help(session.connection.label)
    }
}

// MARK: - Décor

/// Le Mac est un hôte comme un autre : même pastille, même accès au panneau
/// d'amélioration quand il lui manque tmux (§6).
private struct LocalSectionHeader: View {
    @EnvironmentObject private var app: AppState

    private var degradation: Degradation {
        ServerCapabilities.degradation(for: app.localProbe)
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(degradation.isDegraded ? Color.latchAccent : Color.latchTextFaint)
                .frame(width: 6, height: 6)

            Text("local")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.latchText)

            Spacer(minLength: 0)

            if degradation.isDegraded {
                Button {
                    app.upgradingTarget = .localMac
                } label: {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.latchAccent)
                }
                .buttonStyle(.plain)
                .help(LocalTools.missingTmuxMessage)
            }
        }
        .padding(.vertical, 4)
        // Le panneau sert aussi quand rien ne manque : c'est là que
        // s'installent les hooks de Claude Code.
        .contextMenu {
            Button("Améliorer ce Mac…") { app.upgradingTarget = .localMac }
        }
    }
}

/// Vert (connecté), ambre (veille ou dégradé), gris (hors ligne).
private struct StatusDot: View {
    let status: AppState.ServerStatus

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
    }

    private var color: Color {
        switch status {
        case .connected: return .latchSuccess
        case .degraded: return .latchAccent
        case .offline: return .latchTextFaint
        }
    }
}

private struct EmptySidebar: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Aucun serveur")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.latchTextDim)
            Text("Latch lit les alias de ~/.ssh/config au premier lancement.")
                .font(.system(size: 11))
                .foregroundStyle(Color.latchTextFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 8)
    }
}

// MARK: - VPN (§16)

/// Le bouclier d'un serveur derrière un VPN, coloré selon l'état du tunnel.
private struct VPNBadge: View {
    let vpn: VPN
    let status: VPNController.Status

    var body: some View {
        Image(systemName: "lock.shield")
            .font(.system(size: 10))
            .foregroundStyle(color)
            .help(String(format: localized("VPN « %@ »"), vpn.name))
    }

    private var color: Color {
        switch status {
        case .connected: return .latchSuccess
        case .failed: return .latchAttention
        case .idle: return .latchTextFaint
        case .authorizing, .connecting: return .latchPending
        }
    }
}
