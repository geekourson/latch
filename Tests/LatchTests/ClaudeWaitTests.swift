//
//  ClaudeWaitTests.swift
//  LatchTests
//
//  La section « À toi » : ce qui y entre, dans quel ordre, depuis quand, et ce
//  qu'on retrouve d'une attente commencée avant l'ouverture de Latch.
//

import XCTest

@testable import Latch

@MainActor
final class ClaudeWaitTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let panes = ["%1": "api:0", "%2": "web:0", "%3": "api:1"]

    private func line(
        _ kind: String, _ session: String, pane: String = "%1", at stamp: Int? = nil,
        extra: String = ""
    ) -> String {
        let date = stamp.map { #""latch_at":\#($0),"# } ?? ""
        return #"{\#(date)"latch_pane":"\#(pane)","hook_event_name":"\#(kind)","session_id":"\#(session)"\#(extra)}"#
    }

    private let permission = #","notification_type":"permission_prompt""#
    private let idle = #","notification_type":"idle_prompt""#

    private func roster(_ events: [(String, TimeInterval)]) throws -> ClaudeRoster {
        var roster = ClaudeRoster()
        for (line, offset) in events {
            roster.apply(try XCTUnwrap(HookEvent.parse(line: line, at: start + offset)))
        }
        return roster
    }

    // MARK: - Depuis quand

    func testTheIdleReminderDoesNotRestartTheClock() throws {
        let waits = try roster([
            (line("Stop", "a"), 0), (line("Notification", "a", extra: idle), 60),
        ]).waits(on: "", panes: panes)
        XCTAssertEqual(waits.map(\.since), [start])
    }

    func testANewKindOfWaitStartsItsOwnClock() throws {
        let waits = try roster([
            (line("Stop", "a"), 0), (line("PreToolUse", "a", extra: #","tool_name":"Bash""#), 10),
            (line("Notification", "a", extra: permission), 12),
        ]).waits(on: "", panes: panes)
        XCTAssertEqual(waits.first?.since, start + 12)
        XCTAssertEqual(waits.first?.tool, "Bash")
    }

    // MARK: - Après un `/clear`

    /// La suite exacte qu'envoie Claude Code : une session neuve, puis son
    /// rappel d'inactivité une minute plus tard.
    func testAClearedConversationAwaitsNothing() throws {
        let cleared: [(String, TimeInterval)] = [
            (line("Stop", "a"), 0),
            (line("SessionEnd", "a", extra: #","reason":"clear""#), 90),
            (line("SessionStart", "b", extra: #","source":"clear""#), 90),
            (line("Notification", "b", extra: idle), 150),
        ]
        XCTAssertTrue(try roster(cleared).waits(on: "", panes: panes).isEmpty)

        let resumedWork = cleared + [(line("UserPromptSubmit", "b"), 200), (line("Stop", "b"), 210)]
        XCTAssertEqual(try roster(resumedWork).waits(on: "", panes: panes).map(\.since), [start + 210])
    }

    /// Latch ouvert après coup : il ne reste que le rappel, sans la fin de
    /// tour qui le précède d'ordinaire.
    func testALoneIdleReminderIsNotAWait() throws {
        XCTAssertTrue(try roster([(line("Notification", "a", extra: idle), 0)])
            .waits(on: "", panes: panes).isEmpty)
    }

    func testAPermissionOrAResumedConversationStillWaits() throws {
        XCTAssertEqual(try roster([(line("Notification", "a", extra: permission), 0)])
            .waits(on: "", panes: panes).count, 1)
        for source in ["resume", "compact"] {
            XCTAssertEqual(try roster([
                (line("SessionStart", "a", extra: #","source":"\#(source)""#), 0),
                (line("Notification", "a", extra: idle), 60),
            ]).waits(on: "", panes: panes).count, 1, source)
        }
    }

    // MARK: - La liste

    func testPermissionsComeFirstThenTheOldest() throws {
        let waits = try roster([
            (line("Stop", "ancien", pane: "%1"), 0),
            (line("Stop", "recent", pane: "%2"), 50),
            (line("Notification", "bloque", pane: "%3", extra: permission), 90),
        ]).waits(on: "alex", panes: panes)
        let ordered = ClaudeWait.ordered(waits)
        XCTAssertEqual(ordered.map(\.claudeSession), ["bloque", "ancien", "recent"])

        XCTAssertEqual(ClaudeWait.next(after: nil, in: ordered)?.claudeSession, "bloque")
        XCTAssertEqual(ClaudeWait.next(after: ordered[0].id, in: ordered)?.claudeSession, "ancien")
        XCTAssertEqual(ClaudeWait.next(after: ordered[2].id, in: ordered)?.claudeSession, "bloque")
        XCTAssertNil(ClaudeWait.next(after: nil, in: []))
    }

    func testALongListIsFoldedOnlyWhenItSavesRoom() {
        XCTAssertEqual([0, 4, 5, 6, 12].map(ClaudeWait.shownCount(of:)), [0, 4, 5, 4, 4])
    }

    func testOnlyWaitingClaudesInAKnownPaneAreListed() throws {
        let roster = try roster([
            (line("PreToolUse", "travaille", pane: "%1"), 0),
            (line("Stop", "disparu", pane: "%9"), 0),
        ])
        XCTAssertTrue(roster.waits(on: "", panes: panes).isEmpty)
        XCTAssertTrue(roster.waits(on: "", panes: nil).isEmpty)
    }

    // MARK: - Les morts silencieux

    /// tmux redémarré : `%1` désigne un autre panneau que celui du journal.
    func testAnActivityOlderThanItsTmuxSessionIsDropped() throws {
        let roster = try roster([(line("Stop", "a"), 0)])
        XCTAssertTrue(roster.pruned(panes: panes, sessionsCreated: ["api": start + 3600])
            .activities.isEmpty)
        XCTAssertEqual(roster.pruned(panes: panes, sessionsCreated: ["api": start - 3600])
            .activities.count, 1)
    }

    func testAPaneOnlyShowsItsLatestClaude() throws {
        let roster = try roster([
            (line("Stop", "tue"), 0), (line("Stop", "vivant"), 100), (line("Stop", "vieux"), 50),
        ])
        XCTAssertEqual(
            Array(roster.pruned(panes: panes, sessionsCreated: [:]).activities.keys), ["vivant"])
    }

    // MARK: - Le nom affiché

    func testTheWindowNameComesBeforeItsSession() {
        let state = AppState(store: SessionStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("latch-waits-\(UUID().uuidString).json"),
            seedFromSSHConfig: false))
        func window(_ session: String, _ index: Int, _ name: String, _ command: String?) -> LiveWindow {
            LiveWindow(session: session, index: index, name: name, isActive: true, currentCommand: command)
        }
        state.setLiveWindowsForTesting([
            "api": [window("api", 0, "paiements", "claude"), window("api", 1, "claude", "claude")],
            "web": [window("web", 0, "refonte", "claude")],
            "auto": [window("auto", 0, "claude", "claude")],
            "meme": [window("meme", 0, "meme", "claude")],
        ], on: "")

        XCTAssertEqual(state.placeName(ofWindow: "api:0", on: ""), "paiements · api")
        XCTAssertEqual(state.placeName(ofWindow: "api:1", on: ""), "claude · api")
        XCTAssertEqual(state.placeName(ofWindow: "web:0", on: ""), "refonte · web", "renommée")
        XCTAssertEqual(state.placeName(ofWindow: "auto:0", on: ""), "auto", "nommée par tmux")
        XCTAssertEqual(state.placeName(ofWindow: "meme:0", on: ""), "meme")
        XCTAssertEqual(state.placeName(ofWindow: "inconnue:0", on: ""), "inconnue")
    }

    // MARK: - Écarter

    func testADismissedWaitComesBackWhenClaudeAsksForMore() throws {
        let store = SessionStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("latch-waits-\(UUID().uuidString).json"),
            seedFromSSHConfig: false)
        let state = AppState(store: store)
        state.setClaudeForTesting(try roster([(line("Stop", "a"), 0)]), panes: panes, on: "")
        let wait = try XCTUnwrap(state.claudeWaits.first)

        state.dismiss(wait)
        XCTAssertTrue(state.claudeWaits.isEmpty)

        // Une autorisation est une autre demande.
        state.setClaudeForTesting(
            try roster([(line("Stop", "a"), 0), (line("Notification", "a", extra: permission), 5)]),
            panes: panes, on: "")
        XCTAssertEqual(state.claudeWaits.count, 1)

        // Claude a repris : le même genre d'attente est de nouveau à montrer.
        state.setClaudeForTesting(try roster([(line("PreToolUse", "a"), 6)]), panes: panes, on: "")
        state.forgetAnsweredDismissals(on: "")
        state.setClaudeForTesting(try roster([(line("Stop", "a"), 9)]), panes: panes, on: "")
        XCTAssertEqual(state.claudeWaits.count, 1)
    }

    // MARK: - Le rattrapage

    /// L'hôte avance de 1000 s : l'âge se compte quand même juste, et une
    /// attente déjà là n'est pas une nouvelle.
    func testARetainedWaitKeepsItsAgeAndIsNotAnnounced() {
        let stream = HookStream(alias: "alex")
        var announced: [HookEvent] = []
        var caughtUp = 0
        stream.onEvent = { announced.append($0) }
        stream.onCaughtUp = { caughtUp += 1 }

        stream.receive(line: #"{"latch_clock":1800001000}"#, now: start)
        stream.receive(line: line("Stop", "a", at: 1_800_000_400), now: start)
        stream.receive(line: #"{"latch_live":true}"#, now: start)
        XCTAssertTrue(announced.isEmpty)
        XCTAssertEqual(caughtUp, 1)
        XCTAssertEqual(stream.roster.activities["a"]?.waitingSince, start - 600)

        stream.receive(line: line("Stop", "b", pane: "%2", at: 1_800_001_005), now: start + 5)
        XCTAssertEqual(announced.map(\.sessionID), ["b"])
    }

    /// Le hook a raccourci son journal, et `tail -F` le relit.
    func testARereadLogIsIgnored() {
        let stream = HookStream(alias: "")
        var announced = 0
        stream.onEvent = { _ in announced += 1 }
        stream.receive(line: line("Stop", "a", at: 1_800_000_000), now: start)
        stream.receive(line: line("UserPromptSubmit", "a", at: 1_800_000_100), now: start + 100)
        stream.receive(line: line("Stop", "a", at: 1_800_000_000), now: start + 101)
        XCTAssertEqual(announced, 2)
        XCTAssertNil(stream.roster.activities["a"]?.attention)
    }

    /// Répondu pendant une coupure : l'hôte ne redit rien, l'attente tombe.
    func testAWaitAnsweredWhileDisconnectedIsCleared() {
        let stream = HookStream(alias: "alex")
        stream.receive(line: line("Stop", "a", at: 1_800_000_000), now: start)
        stream.receive(line: #"{"latch_clock":1800000500}"#, now: start + 500)
        stream.receive(line: #"{"latch_live":true}"#, now: start + 500)
        XCTAssertNil(stream.roster.activities["a"]?.attention)
    }

    // MARK: - Les scripts, exécutés pour de vrai

    private func run(_ shell: String, _ arguments: [String], home: URL, input: String = "",
                     pane: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = arguments
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            .merging(pane.map { ["TMUX_PANE": $0] } ?? [:]) { $1 }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Du hook à la liste : ce que le hook retient, la commande de suivi le
    /// redit, sous les shells qu'on trouve au bout d'un ssh.
    func testTheHookRetainsWaitsAndTheFollowCommandReplaysThem() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("latch-wait-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let hook = home.appendingPathComponent("hook.sh")
        try HookInstaller.hookScript.write(to: hook, atomically: true, encoding: .utf8)

        func fire(_ kind: String, _ session: String, _ pane: String, _ extra: String = "") throws {
            // Une charge piégeuse : le nom du champ, cité dans un texte.
            let payload = #"{"session_id":"\#(session)","hook_event_name":"\#(kind)","# +
                #""note":"dit \"hook_event_name\":\"SessionEnd\" 100% & /é\n""# + "\(extra)}"
            _ = try run("/bin/sh", [hook.path], home: home, input: payload, pane: pane)
        }
        func replay(_ shell: String) throws -> HookStream {
            // Sans le `tail`, qui ne rendrait jamais la main.
            let command = HookInstaller.followCommand.components(separatedBy: "tail")[0]
            let stream = HookStream(alias: "alex")
            for line in try run(shell, ["-c", command], home: home).split(separator: "\n") {
                stream.receive(line: String(line))
            }
            return stream
        }

        // Aucune attente : zsh ne doit pas s'arrêter là-dessus.
        for shell in ["/bin/sh", "/bin/zsh"] {
            XCTAssertTrue(try replay(shell).roster.activities.isEmpty, shell)
        }

        try fire("PreToolUse", "a", "%1", #","tool_name":"Bash""#)
        try fire("Notification", "a", "%1", permission)
        try fire("Stop", "b", "%2")
        try fire("Stop", "c", "%3")
        try fire("UserPromptSubmit", "c", "%3")

        for shell in ["/bin/sh", "/bin/zsh"] {
            let waits = ClaudeWait.ordered(try replay(shell).roster.waits(on: "alex", panes: panes))
            XCTAssertEqual(waits.map(\.claudeSession), ["a", "b"], shell)
            XCTAssertEqual(waits.first?.tool, "Bash")
            XCTAssertLessThan(abs(try XCTUnwrap(waits.first?.since).timeIntervalSinceNow), 30)
        }
    }
}
