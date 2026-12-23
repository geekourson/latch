//
//  AppState.swift
//  Latch
//
//  L'état d'exécution : les onglets ouverts, la sélection, les panneaux. Ce qui
//  se persiste vit dans `SessionStore` ; ce qui meurt avec la fenêtre vit ici.
//

import AppKit
import Combine
import Foundation

@MainActor
final class AppState: ObservableObject {

    let store: SessionStore

    /// Les terminaux ouverts, à l'écran ou non. Ceux qu'aucune zone n'affiche
    /// restent connectés en arrière-plan.
    @Published private(set) var tabs: [TerminalSession] = []

    /// Les zones de l'écran (voir `ZoneLayout`) et celle qui a la main. Ne
    /// changent que par `AppState+Zones`, qui vit dans un autre fichier : d'où
    /// l'absence de `private(set)`.
    @Published var layout = ZoneLayout()
    @Published var focusedZoneID: Zone.ID
    /// La zone agrandie à toute la place, les autres attendant derrière.
    @Published var zoomedZoneID: Zone.ID?
    /// Ce que montrerait un dépôt en cours de glisser.
    @Published var dropHint: ZoneDropHint?
    /// Ce qu'on glisse depuis la barre latérale, le temps du geste.
    var draggedItem: SidebarItem?

    /// Les zones activées successivement : une zone verrouillée renvoie à la
    /// dernière qui ne l'est pas.
    var zoneHistory: [Zone.ID] = []
    /// Ce que mesure la vue des zones : la taille de la place, et celle de
    /// chaque zone. Elle sert aux tailles minimales et à trouver la plus grande.
    var zoneAreaSize: CGSize = .zero
    var zoneFrames: [Zone.ID: CGRect] = [:]

    /// Le terminal de la zone active. L'affecter affiche ce terminal : dans
    /// sa zone s'il est déjà à l'écran, sinon là où irait un clic de la barre
    /// latérale (`show`).
    var selectedTabID: TerminalSession.ID? {
        get { layout.zone(focusedZoneID)?.sessionID }
        set { if let newValue { show(newValue) } }
    }

    /// Le raccourci en cours d'édition dans l'écran du builder (§9.2).
    @Published var editedShortcut: Shortcut?
    /// L'hôte dont le panneau d'amélioration est ouvert (§6) — un serveur, ou
    /// le Mac lui-même pour les raccourcis locaux.
    @Published var upgradingTarget: UpgradeTarget?
    /// Erreur de validation ou d'ouverture, affichée sans bloquer.
    @Published var errorMessage: String?
    /// Une confirmation brève, posée sur le terminal puis retirée d'elle-même.
    @Published private(set) var transientNotice: String?

    /// Ce que les hooks du §10 racontent, par hôte puis par session Claude.
    @Published private(set) var claudeRosters: [String: ClaudeRoster] = [:]
    /// Les attentes écartées de « À toi », jusqu'à ce que Claude reprenne ou
    /// demande autre chose (voir `AppState+Waits`).
    @Published var dismissedWaits: [ClaudeWait.ID: ClaudeAttention] = [:]

    /// La sonde du Mac, tenue à jour plutôt que relevée à chaque affichage :
    /// elle parcourt le disque, et la barre latérale la lisait à chaque
    /// rendu — donc à chaque changement d'onglet.
    @Published private(set) var localProbe: ProbeResult = LocalTools.probe()

    /// À rappeler quand quelque chose a pu être installé sur le Mac.
    func refreshLocalProbe() { localProbe = LocalTools.probe() }

    /// Une connexion ssh secondaire par hôte ayant un onglet ouvert.
    private var hookStreams: [String: HookStream] = [:]

    /// Les vraies fenêtres tmux, par hôte (§12, v0.4).
    @Published private(set) var liveWindows: [String: [String: [LiveWindow]]] = [:]

    /// Le répertoire du panneau actif de chaque session, par hôte. C'est par là
    /// qu'une activité Claude — qui ne connaît qu'un `cwd` — se rattache à une
    /// session tmux.
    @Published private(set) var liveDirectories: [String: [String: String]] = [:]
    /// La fenêtre de chaque panneau tmux, par hôte : c'est ce qui place une
    /// session Claude dans une fenêtre.
    @Published private(set) var livePanes: [String: [String: String]] = [:]
    /// L'état git du panneau actif, par hôte puis par session (§9.1).
    @Published private(set) var liveRepositories: [String: [String: LiveRepository]] = [:]
    /// Toutes les sessions tmux vues sur un hôte, raccourci ou pas.
    @Published private(set) var liveSessions: [String: [LiveSession]] = [:]
    private var inspectors: [String: TmuxInspector] = [:]

    /// La latence, par hôte (§9.1).
    @Published private(set) var latencies: [String: String] = [:]
    private var latencyProbes: [String: LatencyProbe] = [:]

    /// Le serveur MCP qui expose Latch à Claude Code (§10).
    let mcp = MCPServer()

    /// Les tunnels OpenVPN des hôtes qui en exigent un (§16).
    let vpn = VPNController()

    private var cancellables = Set<AnyCancellable>()

    /// Les terminaux cachés que tmux ne consulte plus pour la taille de leurs
    /// fenêtres (voir `syncClientSizes`).
    private(set) var clientsIgnoringSize: Set<TerminalSession.ID> = []

    /// Le store est construit ici et pas dans la valeur par défaut du
    /// paramètre : une expression par défaut s'évalue dans l'isolement de
    /// l'appelant, et `SessionStore` est lié à l'acteur principal.
    init(store: SessionStore? = nil) {
        let store = store ?? SessionStore()
        self.store = store
        let layout = ZoneLayout()
        self.focusedZoneID = layout.zones[0].id
        self.layout = layout
        // Le store est une source de vérité imbriquée : sans ça, SwiftUI ne
        // redessine pas la barre latérale quand un raccourci change.
        store.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Avant toute vue : les chaînes sont résolues au premier affichage.
        Localization.apply(store.preferences.language)

        observeSystemSleep()

        // Les zones changent : un terminal sort de l'écran, un autre y entre.
        // Au tour suivant, une fois la valeur publiée.
        $layout.combineLatest($zoomedZoneID)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncClientSizes() }
            .store(in: &cancellables)

        observeWaits().store(in: &cancellables)

        mcp.host = self
        mcp.start()

        vpn.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
        vpn.adoptRunningTunnels(store.vpns)
    }

    // MARK: - Veille et réveil (§8)

    /// La SPEC cite `NSWorkspace.didSleepNotification`, qui n'existe pas :
    /// AppKit expose `willSleepNotification` avant l'endormissement et
    /// `didWakeNotification` au retour. C'est ce couple qu'on écoute.
    private func observeSystemSleep() {
        let center = NSWorkspace.shared.notificationCenter

        center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.systemWillSleep() }
        }

        center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reconnectAll() }
        }
    }

    /// On marque, on ne tue rien : avec mosh, la session traverse la veille
    /// sans qu'on ait à toucher à quoi que ce soit.
    func systemWillSleep() {
        tabs.forEach { $0.systemWillSleep() }
    }

    /// Au réveil, chaque onglet regarde si son process a survécu. S'il est
    /// vivant, rien à faire ; sinon il relance exactement la même commande.
    ///
    /// Les VPN passent d'abord (§16) : openvpn se reconnecte seul, mais un
    /// terminal relancé avant lui échouerait sur un hôte injoignable.
    func reconnectAll() {
        let vpns = vpn.vpnsInUse()
        guard !vpns.isEmpty else {
            tabs.forEach { $0.systemDidWake() }
            return
        }
        Task {
            for tunnel in vpns {
                do {
                    try await vpn.ensureConnected(tunnel)
                } catch {
                    errorMessage = "VPN « \(tunnel.name) » : \(error.localizedDescription)"
                }
            }
            tabs.forEach { $0.systemDidWake() }
        }
    }

    /// Monte le VPN de l'hôte s'il en a un (§16). Rend `false` — et dit
    /// pourquoi — s'il n'a pas pu l'être : il est inutile d'aller plus loin.
    private func ensureVPN(for shortcut: Shortcut) async -> Bool {
        guard shortcut.connection.transport.isRemote,
              let tunnel = store.vpn(forHost: shortcut.connection.host)
        else { return true }
        do {
            try await vpn.ensureConnected(tunnel)
            return true
        } catch {
            errorMessage = "VPN « \(tunnel.name) » : \(error.localizedDescription)"
            return false
        }
    }

    var selectedTab: TerminalSession? {
        tabs.first { $0.id == selectedTabID }
    }

    // MARK: - Ouverture

    /// Ouvre un raccourci, ou remet au premier plan l'onglet qui l'affiche déjà.
    ///
    /// La sonde du §6 tourne d'abord si elle est absente ou périmée : c'est le
    /// seul moyen de savoir s'il faut dégrader la commande. Elle ne bloque rien
    /// d'autre — un seul aller-retour, et un échec se traite comme « serveur
    /// complet » plutôt que d'empêcher la connexion.
    ///
    /// Avec `view`, c'est toujours un terminal de plus : une vue groupée avec
    /// la session (`TmuxView`), pour en montrer une autre fenêtre.
    @discardableResult
    func open(
        _ shortcut: Shortcut, into zoneID: Zone.ID? = nil, view: TmuxView? = nil
    ) async -> TerminalSession? {
        if view == nil, let existing = tab(for: shortcut) {
            show(existing.id, in: zoneID)
            // Un terminal terminé ne se rouvrait plus : le clic montrait son
            // cadavre. Il relance la même commande — `new -A` recrée la
            // session si l'hôte l'a perdue.
            if existing.hasEnded, await ensureVPN(for: shortcut) { existing.reconnectNow() }
            return existing
        }

        // Avant la sonde : elle aussi passe par le tunnel.
        guard await ensureVPN(for: shortcut) else { return nil }

        if shortcut.connection.transport.isRemote,
           let server = store.server(forAlias: shortcut.connection.host) {
            await store.probe(serverID: server.id)
        }

        // Le Mac est un hôte comme un autre : un raccourci local mérite la même
        // sonde, et la même cascade s'il manque tmux.
        let probe = shortcut.connection.transport.isRemote
            ? store.probe(forHost: shortcut.connection.host)
            : LocalTools.probe()
        let degradation = ServerCapabilities.degradation(for: shortcut, probe: probe)

        // Une vue ne crée rien : ni fenêtre déclarée, ni commande initiale.
        var launched = shortcut
        launched.connection.reportsClient = true
        launched.connection.declaresHyperlinks =
            CommandBuilder.tmuxSupportsHyperlinks(version: probe?.tmuxVersion)
        if let view {
            launched.connection.view = view
            launched.windows = []
        }
        let hasTmux = degradation != .tmuxMissing && !shortcut.isCustom

        // Le driver du §3.2 construit la commande et, pour mosh, fait sa
        // poignée de main avant de la rendre.
        let driver = ConnectionDrivers.driver(for: shortcut, degradation: degradation)
        do {
            let plan = try await driver.plan(
                for: launched,
                degradation: degradation,
                toolPaths: probe?.offPathTools ?? [:]
            )
            let session = TerminalSession(
                name: shortcut.displayName,
                command: plan.command,
                shortcutID: shortcut.id,
                host: shortcut.connection.host,
                tmuxSession: hasTmux ? (view?.name ?? shortcut.connection.tmuxSession) : nil,
                degradation: degradation,
                environment: plan.environment,
                notice: plan.notice
            )
            attachPasswordSource(to: session, remote: shortcut.connection.transport.isRemote)
            if shortcut.connection.transport.isRemote,
               let tunnel = store.vpn(forHost: shortcut.connection.host) {
                vpn.retain(tunnel.id, by: session.id)
            }
            add(session, in: zoneID)
            followHooks(on: shortcut.connection.host)
            // Une vue a déjà sa souris, posée par sa propre commande.
            if view == nil { prepareSession(of: shortcut) }
            return session
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Range un terminal parmi les ouverts et l'affiche.
    func add(_ session: TerminalSession, in zoneID: Zone.ID? = nil) {
        tabs.append(session)
        show(session.id, in: zoneID)
        watchReconnections(of: session)
    }

    /// SPEC §11 : le mot de passe vient du trousseau, ou est demandé quand
    /// ssh le réclame, avec la possibilité de l'y ranger. Il n'est lu qu'au
    /// moment où l'invite apparaît ; rien n'est gardé par la session.
    private func attachPasswordSource(to session: TerminalSession, remote: Bool) {
        let alias = session.host
        guard remote, !alias.isEmpty else { return }
        let account = SSHConfig.user(for: alias)
        let host = SSHConfig.effectiveValue("hostname", for: alias) ?? alias
        session.passwordSource = SSHPasswordSource(
            destination: "\(account)@\(host)",
            vault: .keychain(alias: alias, account: account)
        )
    }

    /// Ouvre un panneau local et y **exécute** la configuration de clé, sous
    /// les yeux de l'utilisateur : `ssh-copy-id` doit demander le mot de passe
    /// distant dans un vrai TTY (§11).
    func configureKey(on alias: String) {
        let session = openLocalShell(named: "clé · \(alias)")
        let command = SSHKeySetup.setupCommand(alias: alias)
        Task {
            // Le temps que le shell rende la main. Il n'y a pas de signal
            // fiable sans analyser l'invite, et l'utilisateur voit tout.
            try? await Task.sleep(for: .milliseconds(1200))
            session.run(command)
        }
    }

    // MARK: - Hooks Claude Code (§10)

    /// Ouvre — au plus une fois par hôte — la connexion secondaire qui suit le
    /// journal d'événements. Elle échoue en silence si les hooks ne sont pas
    /// installés : le fichier est simplement vide.
    private func followHooks(on host: String) {
        // Chacun sa garde : après une installation des hooks, seul leur flux
        // est à rouvrir.
        if inspectors[host] == nil { watchTmux(on: host) }

        guard hookStreams[host] == nil else { return }

        // Claude Code tourne aussi sur le Mac, et ses hooks écrivent au même
        // endroit. Seul le tunnel n'a pas lieu d'être : en local, le serveur
        // MCP est déjà sur 127.0.0.1.
        let stream = HookStream(
            alias: host,
            remoteForward: host.isEmpty || !mcp.isRunning ? nil : mcp.remoteForwardOption
        )
        stream.onEvent = { [weak self, weak stream] event in
            guard let self, let stream else { return }
            self.claudeRosters[host] = stream.roster
            self.forgetAnsweredDismissals(on: host)
            self.announce(event, on: host)
        }
        stream.onCaughtUp = { [weak self, weak stream] in
            guard let self, let stream else { return }
            self.claudeRosters[host] = stream.roster
            self.forgetAnsweredDismissals(on: host)
        }
        hookStreams[host] = stream
        stream.start()

        // Mesurer la latence vers soi-même n'apprend rien : la sonde reste
        // réservée aux hôtes qu'il faut vraiment joindre.
        guard !host.isEmpty, latencyProbes[host] == nil else { return }

        // Elle se mesure sur l'adresse réelle, pas sur l'alias.
        let probe = LatencyProbe(host: SSHConfig.effectiveValue("hostname", for: host) ?? host)
        latencyProbes[host] = probe
        probe.objectWillChange
            .sink { [weak self, weak probe] in
                DispatchQueue.main.async {
                    guard let self, let probe else { return }
                    self.latencies[host] = probe.label
                }
            }
            .store(in: &cancellables)
        probe.start()
    }

    /// Les fenêtres et le dépôt, sur un hôte distant comme sur le Mac.
    private func watchTmux(on host: String) {
        let inspector = TmuxInspector(alias: host.isEmpty ? nil : host)
        inspectors[host] = inspector
        inspector.objectWillChange
            .sink { [weak self, weak inspector] in
                // `objectWillChange` précède la mutation : on relit au tour
                // suivant, sinon on recopie l'ancienne valeur.
                DispatchQueue.main.async {
                    guard let self, let inspector else { return }
                    self.liveWindows[host] = inspector.windows
                    self.liveRepositories[host] = inspector.repositories
                    self.liveSessions[host] = inspector.sessions
                    self.liveDirectories[host] = inspector.directories
                    self.livePanes[host] = inspector.panes
                }
            }
            .store(in: &cancellables)
        inspector.start()
    }

    /// Le §10 demande une notification quand une tâche se termine ou qu'une
    /// permission est attendue — et rien d'autre. Chaque outil utilisé ne
    /// mérite pas d'interrompre qui que ce soit.
    private func announce(_ event: HookEvent, on host: String) {
        let window = event.pane.flatMap { livePanes[host]?[$0] }
        let machine = host.isEmpty ? localized("ce Mac") : host
        let place = window.map { "\(placeName(ofWindow: $0, on: host)) · \(machine)" } ?? machine
        switch event.attention {
        case .permission:
            Notifier.notifyAwaitingPermission(place: place, host: host, window: window)
        case .reply where event.kind == .stop:
            Notifier.notifyTaskFinished(place: place, host: host, window: window)
        case .reply, .none: break
        }
    }

    /// Coupe les flux des hôtes qui n'ont plus d'onglet : une connexion ssh
    /// qui ne sert plus à rien n'a pas à rester ouverte.
    private func pruneHookStreams() {
        let liveHosts = Set(tabs.map(\.host))
        for (host, stream) in hookStreams where !liveHosts.contains(host) {
            stream.stop()
            hookStreams.removeValue(forKey: host)
            claudeRosters.removeValue(forKey: host)
        }
        for (host, inspector) in inspectors where !liveHosts.contains(host) {
            inspector.stop()
            inspectors.removeValue(forKey: host)
            liveWindows.removeValue(forKey: host)
            liveRepositories.removeValue(forKey: host)
            livePanes.removeValue(forKey: host)
            liveSessions.removeValue(forKey: host)
        }
        for (host, probe) in latencyProbes where !liveHosts.contains(host) {
            probe.stop()
            latencyProbes.removeValue(forKey: host)
            latencies.removeValue(forKey: host)
        }
    }

    /// Les fenêtres tmux d'une session ouverte sur un hôte.
    func liveWindows(on host: String, session: String) -> [LiveWindow] {
        (liveWindows[host]?[session] ?? []).sorted { $0.index < $1.index }
    }

    /// Active la souris de tmux, pour que la molette fasse défiler, et crée
    /// les fenêtres déclarées qui manquent encore. Attend d'avoir vu la
    /// session : l'inspecteur met un tour de boucle à la découvrir, et une
    /// commande vers une session absente échoue en silence.
    ///
    /// En mode contrôle, c'est l'émulateur qui gère la souris, pas tmux.
    private func prepareSession(of shortcut: Shortcut) {
        let wantsMouse = !shortcut.connection.controlMode
        guard wantsMouse || !shortcut.windows.isEmpty else { return }
        let host = shortcut.connection.host
        let session = shortcut.connection.tmuxSession

        Task { [weak self] in
            for _ in 0..<10 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let inspector = self.inspectors[host] else { return }
                if inspector.windows[session] != nil {
                    if wantsMouse { inspector.enableMouse(inSession: session) }
                    inspector.reconcile(shortcut.windows, inSession: session)
                    return
                }
            }
        }
    }

    func renameWindow(_ window: LiveWindow, to name: String, on host: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        inspectors[host]?.renameWindow(window, to: trimmed)
    }

    /// Reprend une fenêtre créée à la main et l'ajoute au raccourci, pour
    /// qu'elle revienne aux prochaines connexions.
    ///
    /// Ouvre le builder plutôt que d'enregistrer directement : ce qui tourne
    /// dans le panneau est souvent un simple `bash`, et c'est à l'utilisateur
    /// de dire quelle commande la fenêtre doit relancer.
    func rememberWindow(_ window: LiveWindow, on host: String) {
        guard var shortcut = store.shortcuts.first(where: {
            $0.connection.host == host && $0.connection.tmuxSession == window.session
        }) else { return }

        guard !shortcut.windows.contains(where: { $0.name == window.name }) else {
            editedShortcut = shortcut
            return
        }

        // Un shell nu n'est pas une commande à rejouer : on laisse le champ
        // vide plutôt que d'inscrire « bash ».
        let command = window.isIdleShell ? "" : (window.currentCommand ?? "")

        shortcut.windows.append(TmuxWindow(name: window.name, command: command))
        editedShortcut = shortcut
    }

    /// Le raccourci qui porte cette session, s'il y en a un.
    func shortcut(forSession session: String, on host: String) -> Shortcut? {
        store.shortcuts.first {
            $0.connection.host == host && $0.connection.tmuxSession == session
        }
    }

    func newWindow(inSession session: String, on host: String) {
        focusTab(session: session, on: host)
        inspectors[host]?.newWindow(inSession: session)
    }

    /// Le `+` de la barre latérale. Une session fermée n'existe peut-être pas
    /// encore sur l'hôte : on l'ouvre d'abord, et la fenêtre ne part qu'une
    /// fois la session vue — un `new-window` vers rien échoue en silence.
    func newWindow(in shortcut: Shortcut) {
        let host = shortcut.connection.host
        let session = shortcut.connection.tmuxSession
        guard tab(forSession: session, on: host) == nil else {
            newWindow(inSession: session, on: host)
            return
        }

        Task { [weak self] in
            guard let self else { return }
            await self.open(shortcut)
            for _ in 0..<10 {
                if self.inspectors[host]?.windows[session] != nil {
                    self.newWindow(inSession: session, on: host)
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// La session tmux de l'onglet au premier plan, pour les raccourcis
    /// clavier qui agissent sur ses fenêtres.
    private var selectedSession: (host: String, session: String)? {
        guard let tab = selectedTab, let session = tab.tmuxSession else { return nil }
        return (tab.host, session)
    }

    /// ⌘T : une fenêtre de plus dans la session au premier plan.
    func newWindowInSelectedSession() {
        guard let current = selectedSession else { return }
        newWindow(inSession: current.session, on: current.host)
    }

    /// Une fenêtre tmux est au premier plan : son historique peut se copier.
    var canCopyHistory: Bool { selectedSession != nil }

    /// ⇧⌘C : tout l'historique de la fenêtre tmux au premier plan, dans le
    /// presse-papiers. La sélection à la souris s'arrête à ce que tmux affiche ;
    /// l'historique, lui, ne vit que dans tmux, et c'est à lui qu'on le demande.
    func copySelectedHistory() {
        guard let tab = selectedTab else { return }
        copyHistory(of: tab)
    }

    /// L'historique de la fenêtre que montre ce terminal — celle de sa vue,
    /// le cas échéant. Le bouton de la zone et ⇧⌘C passent par ici.
    func copyHistory(of tab: TerminalSession) {
        guard let session = tab.tmuxSession,
              let inspector = inspectors[tab.host] else { return }
        Task {
            guard let text = await inspector.history(ofSession: session),
                  !text.isEmpty else {
                errorMessage = localized("L'historique de cette fenêtre n'a pas pu être lu.")
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            let lines = text.components(separatedBy: "\n").count
            showNotice(String(format: localized("%d lignes copiées"), lines))
        }
    }

    func showNotice(_ notice: String) {
        transientNotice = notice
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard self?.transientNotice == notice else { return }
            self?.transientNotice = nil
        }
    }

    /// ⇧⌘] et ⇧⌘[ : passer d'une fenêtre à l'autre sans la souris, en
    /// bouclant aux extrémités.
    func selectAdjacentWindow(offset: Int) {
        guard let current = selectedSession else { return }
        let windows = liveWindows(on: current.host, session: current.session)
        guard let next = TmuxOptimism.neighbour(in: windows, offset: offset) else { return }
        inspectors[current.host]?.select(next)
    }

    func closeWindow(_ window: LiveWindow, on host: String) {
        inspectors[host]?.killWindow(window)
    }

    /// Bascule la session distante sur cette fenêtre. Le terminal suit tout
    /// seul : c'est tmux qui décide de ce qu'il affiche.
    ///
    /// Encore faut-il qu'un terminal soit attaché. Cliquer une fenêtre d'une
    /// session fermée n'envoyait qu'un `select-window` dans le vide : il
    /// fallait d'abord cliquer la session, ce que rien n'indiquait. La ligne
    /// ouvre donc la session au passage, comme on s'y attend.
    func select(_ window: LiveWindow, on host: String) {
        if let shortcut = shortcut(forSession: window.session, on: host), supportsViews(shortcut) {
            show(window: window.index, of: shortcut, in: nil)
            return
        }
        let isAttached = tab(forSession: window.session, on: host) != nil
        guard isAttached else {
            guard let shortcut = shortcut(forSession: window.session, on: host) else {
                // Une session orpheline n'a pas de raccourci à ouvrir : on
                // bascule quand même, pour qui l'adopterait ensuite.
                inspectors[host]?.select(window)
                return
            }
            Task {
                await open(shortcut)
                // tmux vient d'attacher : la fenêtre choisie est celle où
                // l'attachement a atterri, pas forcément celle qu'on visait.
                inspectors[host]?.select(window)
            }
            return
        }
        focusTab(session: window.session, on: host)
        inspectors[host]?.select(window)
    }

    /// Met au premier plan l'onglet attaché à cette session tmux.
    private func focusTab(session: String, on host: String) {
        guard let tab = tab(forSession: session, on: host) else { return }
        selectedTabID = tab.id
    }

    /// Le terminal attaché à une session tmux — celle d'un raccourci ou une
    /// de ses vues —, s'il y en a un.
    func tab(forSession session: String, on host: String) -> TerminalSession? {
        tabs.first { $0.host == host && $0.tmuxSession == session }
    }

    /// Le dépôt du panneau actif de la session d'un onglet (§9.1).
    func repository(for session: TerminalSession) -> LiveRepository? {
        guard let shortcutID = session.shortcutID,
              let shortcut = store.shortcut(id: shortcutID)
        else { return nil }
        return liveRepositories[session.host]?[session.tmuxSession ?? shortcut.connection.tmuxSession]
    }

    func latency(on host: String) -> String? { latencies[host] }

    // MARK: - Sessions sans raccourci

    /// Les sessions tmux que plus aucun raccourci ne désigne.
    ///
    /// Elles naissent de deux façons : un raccourci renommé qui laisse
    /// l'ancienne derrière lui, ou une session ouverte à la main sur le
    /// serveur. Latch ne les ferme jamais tout seul — derrière un nom oublié
    /// peut tourner quelque chose qui compte — mais les montrer vaut mieux que
    /// les laisser s'accumuler sans témoin.
    func orphanSessions(on host: String) -> [LiveSession] {
        let known = Set(
            store.shortcuts
                .filter { $0.connection.transport.isRemote == !host.isEmpty }
                .filter { host.isEmpty || $0.connection.host == host }
                .map(\.connection.tmuxSession)
        )
        // Les vues de Latch ne sont pas des oubliées : elles disparaissent
        // d'elles-mêmes avec leur terminal.
        return (liveSessions[host] ?? []).filter { session in
            !known.contains(session.name)
                && !known.contains { TmuxView.isView(session.name, of: $0) }
        }
    }

    /// Injecte des sessions sans passer par un serveur : réservé aux tests, qui
    /// ne peuvent pas ouvrir de connexion ssh.
    func setLiveSessionsForTesting(_ sessions: [LiveSession], on host: String) {
        liveSessions[host] = sessions
    }

    /// Les terminaux à l'écran : ceux des zones, ou celui de la zone agrandie.
    var visibleTabIDs: Set<TerminalSession.ID> {
        if let zoomedZoneID, let zone = layout.zone(zoomedZoneID) {
            return Set([zone.sessionID].compactMap { $0 })
        }
        return Set(layout.zones.compactMap(\.sessionID))
    }

    /// Un terminal caché ne dicte plus la taille des fenêtres qu'il partage
    /// avec un terminal visible — une vue et sa session, deux vues : il
    /// passe `ignore-size` en sortant de l'écran, et le perd en y revenant.
    func syncClientSizes(forcing forced: TerminalSession.ID? = nil) {
        let visible = visibleTabIDs
        for tab in tabs {
            guard let session = tab.tmuxSession else { continue }
            let hidden = !visible.contains(tab.id)
            guard hidden != clientsIgnoringSize.contains(tab.id) || tab.id == forced else { continue }
            if hidden { clientsIgnoringSize.insert(tab.id) } else { clientsIgnoringSize.remove(tab.id) }
            inspectors[tab.host]?.setIgnoresSize(hidden, session: session)
        }
        clientsIgnoringSize.formIntersection(tabs.map(\.id))
    }

    /// Une reconnexion rattache un nouveau client, sans le drapeau : un
    /// terminal caché qui se reconnecte le reprend, le temps que tmux ait vu
    /// l'attachement.
    private func watchReconnections(of session: TerminalSession) {
        guard session.tmuxSession != nil else { return }
        session.$connection
            .map(\.isLive)
            .removeDuplicates()
            .filter { $0 }
            .sink { [weak self, weak session] _ in
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, let session, self.clientsIgnoringSize.contains(session.id) else { return }
                    self.syncClientSizes(forcing: session.id)
                }
            }
            .store(in: &cancellables)
    }

    func setClaudeForTesting(_ roster: ClaudeRoster, panes: [String: String], on host: String) {
        claudeRosters[host] = roster
        livePanes[host] = panes
    }

    func setLiveWindowsForTesting(_ windows: [String: [LiveWindow]], on host: String) {
        liveWindows[host] = windows
    }

    /// Bascule un terminal sur une fenêtre : sa session tmux — la sienne,
    /// vue comprise — en change, et lui seul. Appliqué aussi ici, sans
    /// attendre le tour de l'inspecteur, pour que la barre latérale suive.
    func selectWindow(_ index: Int, in tab: TerminalSession) {
        guard let session = tab.tmuxSession else { return }
        let known = liveWindows[tab.host]?[session] ?? []
        let window = known.first { $0.index == index }
            ?? LiveWindow(session: session, index: index, name: "", isActive: true)
        if !known.isEmpty {
            liveWindows[tab.host]?[session] = TmuxOptimism.selecting(index: index, in: known)
        }
        inspectors[tab.host]?.select(window)
    }

    /// Retire un serveur de la barre latérale. Ne touche **rien** sur l'hôte :
    /// ni les sessions tmux — orphelines comprises — ni les clés, ni les hooks.
    func removeServer(_ server: Server, withShortcuts: Bool) {
        if withShortcuts {
            for shortcut in store.shortcuts(for: server) {
                tabs.filter { $0.shortcutID == shortcut.id }.forEach { close(tabID: $0.id) }
                store.remove(shortcutID: shortcut.id)
            }
        }
        store.remove(serverID: server.id)
    }

    /// Ferme une session sur l'hôte. Toujours à la demande explicite.
    func closeSession(_ session: LiveSession, on host: String) {
        inspectors[host]?.kill(session.name)
    }

    /// Ouvre le builder pré-rempli sur une session existante, pour l'adopter.
    func adopt(_ session: LiveSession, on host: String) {
        editedShortcut = Shortcut(
            name: session.name,
            connection: Connection(
                transport: host.isEmpty ? .local : .mosh,
                host: host,
                tmuxSession: session.name
            )
        )
    }

    /// Installe les hooks sur un hôte, puis rouvre le flux pour que
    /// l'indicateur s'allume sans attendre une reconnexion.
    func installHooks(on alias: String) async -> Result<String, Error> {
        do {
            let output = try await HookInstaller.install(on: alias)
            hookStreams[alias]?.stop()
            hookStreams.removeValue(forKey: alias)
            followHooks(on: alias)
            return .success(output.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return .failure(error)
        }
    }

    /// Les sessions Claude d'un hôte, sans celles qui sont mortes en silence.
    func roster(on host: String) -> ClaudeRoster? {
        let created = (liveSessions[host] ?? []).map { ($0.name, $0.created) }
        return claudeRosters[host]?.pruned(
            panes: livePanes[host],
            sessionsCreated: Dictionary(created, uniquingKeysWith: { first, _ in first })
        )
    }

    /// L'activité Claude d'une fenêtre tmux, par le panneau que donne le hook.
    func claudeActivity(in window: LiveWindow, on host: String) -> ClaudeActivity? {
        roster(on: host)?.activity(inWindow: window.id, panes: livePanes[host])
    }

    /// L'activité Claude d'une session tmux : la plus pressante de ses
    /// fenêtres.
    ///
    /// Un hook installé avant le panneau ne rapporte qu'un `cwd`. On le
    /// rapproche alors du répertoire du panneau actif, que l'inspecteur relève
    /// au même moment. Sans correspondance, on ne rattache rien — désigner la
    /// mauvaise session serait pire que n'en désigner aucune.
    func claudeActivity(inSession session: String, on host: String) -> ClaudeActivity? {
        roster(on: host)?.activity(
            inSession: session,
            panes: livePanes[host],
            directory: liveDirectories[host]?[session]
        )
    }

    /// Le témoin de la ligne d'une session dans la barre latérale. Ses
    /// fenêtres listées portent chacune le leur : la ligne ne garde que ce
    /// qu'aucune fenêtre ne montre — un hook sans panneau, rattaché par le
    /// répertoire.
    func claudeActivityOnRow(ofSession session: String, on host: String) -> ClaudeActivity? {
        roster(on: host)?.activity(
            inSession: session,
            panes: livePanes[host],
            directory: liveDirectories[host]?[session],
            windowsShown: !liveWindows(on: host, session: session).isEmpty
        )
    }

    /// L'activité Claude d'un hôte : la plus pressante de toutes ses sessions.
    func claudeActivity(on host: String) -> ClaudeActivity? {
        ClaudeActivity.mostPressing(roster(on: host)?.live(panes: livePanes[host]) ?? [])
    }

    /// Ce que montre la barre d'état pour un onglet : sa session tmux quand on
    /// la connaît, sinon tout l'hôte.
    func claudeActivity(for session: TerminalSession) -> ClaudeActivity? {
        guard let shortcutID = session.shortcutID,
              let shortcut = store.shortcut(id: shortcutID)
        else { return claudeActivity(on: session.host) }
        return claudeActivity(inSession: shortcut.connection.tmuxSession, on: session.host)
    }

    /// Ouvre un terminal sur un hôte sans passer par un raccourci — ce que fait
    /// le bouton « Exécuter dans un panneau » du panneau d'amélioration (§6).
    @discardableResult
    func openBareShell(on alias: String, named name: String) -> TerminalSession {
        let session = TerminalSession(
            name: name,
            command: "ssh -t \(ShellQuoting.quoted(alias))",
            host: alias
        )
        add(session)
        return session
    }

    /// Le même panneau, mais sur le Mac : une session locale s'installe ses
    /// outils localement.
    @discardableResult
    func openLocalShell(named name: String) -> TerminalSession {
        let session = TerminalSession(name: name, command: "exec $SHELL -l")
        add(session)
        return session
    }

    /// Le terminal ouvert sur ce raccourci, s'il y en a un : celui de la
    /// session elle-même plutôt qu'une de ses vues.
    func tab(for shortcut: Shortcut) -> TerminalSession? {
        let family = tabs(of: shortcut)
        return family.first { $0.tmuxSession == shortcut.connection.tmuxSession } ?? family.first
    }

    /// Tous les terminaux ouverts sur ce raccourci : la session, et ses vues.
    func tabs(of shortcut: Shortcut) -> [TerminalSession] {
        tabs.filter { $0.shortcutID == shortcut.id }
    }

    /// Les terminaux que Latch ouvre lui-même, sans raccourci : l'installeur
    /// du panneau d'amélioration, la configuration d'une clé. La barre
    /// latérale est le seul chemin vers un terminal ; ceux-là y ont donc
    /// leur section, sans quoi on ne pourrait plus y revenir.
    var panels: [TerminalSession] {
        tabs.filter { $0.shortcutID == nil }
    }

    // MARK: - Fermeture

    /// Déconnecte un terminal. Sa zone reste, vide, et propose de quoi la
    /// remplir : fermer un terminal ne doit pas réarranger l'écran.
    func close(tabID: TerminalSession.ID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[index].terminate()
        tabs.remove(at: index)
        vpn.release(session: tabID)
        layout.clear(sessionID: tabID)
        pruneHookStreams()
    }

    func closeAll() {
        tabs.forEach { $0.terminate() }
        tabs.forEach { vpn.release(session: $0.id) }
        tabs.removeAll()
        resetLayout()
        pruneHookStreams()
    }

    // MARK: - État des serveurs (§9.1)

    enum ServerStatus {
        /// Vert : au moins un onglet vivant, sans dégradation.
        case connected
        /// Ambre : connecté mais dégradé, ou une sonde qui annonce du manque.
        case degraded
        /// Gris : rien d'ouvert.
        case offline
    }

    func status(of server: Server) -> ServerStatus {
        let live = tabs.filter { $0.host == server.sshAlias && $0.isRunning }
        if live.contains(where: { $0.degradation == .none }) { return .connected }
        if !live.isEmpty { return .degraded }
        if ServerCapabilities.degradation(for: server.probe).isDegraded { return .degraded }
        return .offline
    }

    /// La dégradation à annoncer pour l'onglet courant, s'il y en a une — et
    /// si on n'a pas demandé à ne plus en entendre parler pour cet hôte.
    var currentDegradation: Degradation {
        if currentServer?.skipUpgradePrompt == true { return .none }
        return selectedTab?.degradation ?? .none
    }

    /// « Ne plus proposer pour cet hôte ». Lu et écrit dans le magasin : la
    /// copie du serveur que tient le panneau date de son ouverture, et la
    /// réécrire effacerait une sonde faite entre-temps.
    func skipsUpgradePrompt(serverID: Server.ID) -> Bool {
        store.servers.first { $0.id == serverID }?.skipUpgradePrompt ?? false
    }

    func setSkipsUpgradePrompt(_ skips: Bool, serverID: Server.ID) {
        guard var server = store.servers.first(where: { $0.id == serverID }) else { return }
        server.skipUpgradePrompt = skips
        store.update(server)
    }

    var currentServer: Server? {
        guard let host = selectedTab?.host else { return nil }
        return store.servers.first { $0.sshAlias == host }
    }

    /// L'hôte que le bandeau propose d'améliorer : le serveur de l'onglet
    /// courant, ou le Mac si cet onglet est local.
    var currentTarget: UpgradeTarget? {
        guard let session = selectedTab else { return nil }
        if session.host.isEmpty { return .localMac }
        return currentServer.map { .server($0) }
    }

    // MARK: - Édition

    func newShortcut(host: String = "") {
        editedShortcut = Shortcut(
            // Vide, pour que l'invite du champ se voie. Un nom par défaut se
            // lit comme un nom choisi, et finit affiché tel quel.
            name: "",
            connection: Connection(
                transport: host.isEmpty ? .local : .mosh,
                host: host,
                tmuxSession: "session"
            )
        )
    }

    func save(_ shortcut: Shortcut) {
        // Changer le nom de session sans rien faire d'autre abandonnerait la
        // session distante et en créerait une neuve à côté. On la renomme :
        // le travail suit le raccourci.
        if let previous = store.shortcut(id: shortcut.id),
           previous.connection.tmuxSession != shortcut.connection.tmuxSession,
           previous.connection.host == shortcut.connection.host {
            inspectors[shortcut.connection.host]?.rename(
                from: previous.connection.tmuxSession,
                to: shortcut.connection.tmuxSession
            )
        }

        if store.shortcut(id: shortcut.id) == nil {
            store.add(shortcut)
        } else {
            store.update(shortcut)
        }
        if shortcut.connection.transport.isRemote {
            store.server(forAlias: shortcut.connection.host, creatingIfNeeded: true)
        }
        editedShortcut = nil
    }
}

// MARK: - Serveur MCP (§10)

/// Ce que Latch accepte de faire pour Claude Code. Rien qui touche au système :
/// seulement ouvrir des onglets dans l'app, ce que l'utilisateur voit et peut
/// fermer. Les commandes proposées passent par les mêmes chemins que celles
/// tapées à la main, échappement compris.
extension AppState: MCPHost {

    func mcpListSessions() -> [[String: Any]] {
        tabs.map { session in
            [
                "name": session.name,
                "title": session.title,
                "host": session.host,
                "state": session.connection.label,
                "selected": session.id == selectedTabID,
            ]
        }
    }

    func mcpOpenSession(named name: String) async -> String {
        let wanted = name.lowercased()
        guard
            let shortcut = store.shortcuts.first(where: { $0.name.lowercased() == wanted })
                ?? store.shortcuts.first(where: {
                    $0.connection.tmuxSession.lowercased() == wanted
                })
        else {
            let known = store.shortcuts.map(\.name).joined(separator: ", ")
            return "Aucun raccourci nommé « \(name) ». Raccourcis connus : \(known)."
        }
        await open(shortcut)
        return "Onglet « \(shortcut.displayName) » ouvert."
    }

    /// L'hôte visé par Claude Code, s'il est l'un de ceux que Latch connaît.
    ///
    /// `host` arrive tel quel de Claude Code, qui a pu lire du contenu piégé.
    /// L'échappement le protège du shell, pas de ssh : un `-oProxyCommand=…`
    /// serait pris pour une option et exécuté **sur le Mac**. On n'accepte
    /// donc qu'un alias déjà connu — serveur, raccourci ou onglet ouvert — et
    /// jamais un nom qui commence par un tiret.
    private enum MCPTarget {
        case host(String)
        case refused(String)
    }

    private func mcpTarget(_ requested: String?) -> MCPTarget {
        guard let alias = requested ?? selectedTab?.host, !alias.isEmpty else {
            return .refused("Aucun hôte : précise « host », ou ouvre d'abord une session.")
        }
        let known = Set(store.servers.map(\.sshAlias))
            .union(store.shortcuts.filter { $0.connection.transport.isRemote }.map(\.connection.host))
            .union(tabs.map(\.host))
            .subtracting([""])
        guard !alias.hasPrefix("-"), known.contains(alias) else {
            let list = known.sorted().joined(separator: ", ")
            return .refused("Hôte inconnu de Latch : « \(alias) ». Hôtes connus : \(list).")
        }
        return .host(alias)
    }

    func mcpRunCommand(_ command: String, on host: String?, named name: String?) -> String {
        let alias: String
        switch mcpTarget(host) {
        case .host(let known): alias = known
        case .refused(let reason): return reason
        }
        let title = name ?? command
        let session = TerminalSession(
            name: title,
            command: "ssh -t -- \(ShellQuoting.quoted(alias)) \(ShellQuoting.doubleQuoted(command))",
            host: alias
        )
        tabs.append(session)
        show(session.id)
        return "Onglet « \(title) » ouvert sur \(alias)."
    }

    func mcpShowFile(_ path: String, on host: String?) -> String {
        let alias: String
        switch mcpTarget(host) {
        case .host(let known): alias = known
        case .refused(let reason): return reason
        }
        // `less -R` garde les couleurs et rend la main avec « q ». Le fichier
        // est seulement lu ; Latch n'écrit jamais dedans.
        let remote = "less -R -- \(ShellQuoting.quoted(path))"
        let session = TerminalSession(
            name: (path as NSString).lastPathComponent,
            command: "ssh -t -- \(ShellQuoting.quoted(alias)) \(ShellQuoting.doubleQuoted(remote))",
            host: alias
        )
        tabs.append(session)
        show(session.id)
        return "« \(path) » affiché depuis \(alias)."
    }
}
