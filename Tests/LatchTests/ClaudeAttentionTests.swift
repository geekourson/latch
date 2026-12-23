//
//  ClaudeAttentionTests.swift
//  LatchTests
//
//  Les charges utiles de ce fichier ont la forme exacte de celles qu'on a
//  relevées dans `~/.latch/events.jsonl` sur un vrai serveur — seuls les noms
//  ont été changés. C'est là qu'on a découvert le défaut : Claude Code
//  distingue `permission_prompt` de `idle_prompt`, et Latch ne reconnaissait
//  que le premier — une question restait donc invisible.
//

import XCTest

@testable import Latch

final class ClaudeAttentionTests: XCTestCase {

    // MARK: - Les lignes réelles

    /// « Claude needs your permission » : un outil est suspendu.
    private let permissionLine = """
        {"session_id":"00000000-0000-4000-8000-000000000001",\
        "cwd":"/home/alex/atelier",\
        "prompt_id":"00000000-0000-4000-8000-0000000000a1",\
        "hook_event_name":"Notification",\
        "message":"Claude needs your permission",\
        "notification_type":"permission_prompt"}
        """

    /// « Claude is waiting for your input » : une question sans réponse.
    private let idleLine = """
        {"session_id":"00000000-0000-4000-8000-000000000002",\
        "cwd":"/home/alex/atelier",\
        "hook_event_name":"Notification",\
        "message":"Claude is waiting for your input",\
        "notification_type":"idle_prompt"}
        """

    func testAPermissionPromptBlocks() throws {
        let event = try XCTUnwrap(HookEvent.parse(line: permissionLine))
        XCTAssertEqual(event.attention, .permission)
        XCTAssertTrue(event.isAwaitingPermission)
        XCTAssertEqual(event.cwd, "/home/alex/atelier")
    }

    /// Le défaut qu'on corrige : cette ligne ne produisait aucune attente, et
    /// rien n'apparaissait nulle part.
    func testAnIdlePromptIsAQuestionWaitingForAnAnswer() throws {
        let event = try XCTUnwrap(HookEvent.parse(line: idleLine))
        XCTAssertEqual(event.attention, .reply)
        XCTAssertFalse(event.isAwaitingPermission, "une question ne bloque pas un outil")
    }

    /// Un tour qui se termine rend la main, et c'est le signal le plus rapide :
    /// `idle_prompt` n'arrive qu'après un délai d'inactivité.
    func testAFinishedTurnHandsBackControl() throws {
        let line = #"{"hook_event_name":"Stop","session_id":"x","cwd":"/home/alex/api"}"#
        let event = try XCTUnwrap(HookEvent.parse(line: line))
        XCTAssertEqual(event.attention, .reply)
    }

    func testWorkInProgressAwaitsNothing() throws {
        for name in ["PreToolUse", "PostToolUse", "SessionStart"] {
            let line = #"{"hook_event_name":"\#(name)","session_id":"x"}"#
            let event = try XCTUnwrap(HookEvent.parse(line: line), name)
            XCTAssertNil(event.attention, name)
        }
    }

    /// Les versions qui n'envoyaient pas `notification_type` restent lisibles.
    func testTheTextIsReadWhenTheTypeIsMissing() throws {
        let line = #"{"hook_event_name":"Notification","message":"Claude needs your permission"}"#
        XCTAssertEqual(try XCTUnwrap(HookEvent.parse(line: line)).attention, .permission)

        let other = #"{"hook_event_name":"Notification","message":"Claude is waiting for your input"}"#
        XCTAssertEqual(try XCTUnwrap(HookEvent.parse(line: other)).attention, .reply)
    }

    /// Une notification qu'on ne sait pas lire ne doit pas allumer un témoin :
    /// un voyant qui s'allume pour rien cesse d'être regardé.
    func testAnUnreadableNotificationAwaitsNothing() throws {
        let line = #"{"hook_event_name":"Notification","message":"Compaction terminée"}"#
        XCTAssertNil(try XCTUnwrap(HookEvent.parse(line: line)).attention)
    }

    // MARK: - L'état reconstruit

    func testTheDotFollowsTheLastThingClaudeDid() throws {
        var activity = ClaudeActivity()
        // Le rappel d'inactivité suit toujours un tour : seul, il ne dit rien.
        activity.apply(try XCTUnwrap(HookEvent.parse(line: #"{"hook_event_name":"Stop"}"#)))
        activity.apply(try XCTUnwrap(HookEvent.parse(line: idleLine)))
        XCTAssertEqual(activity.attention, .reply)
        XCTAssertTrue(activity.needsAttention)
        XCTAssertEqual(activity.directory, "/home/alex/atelier")

        // Une réponse relance le travail : l'attente tombe.
        let tool = #"{"hook_event_name":"PreToolUse","tool_name":"Bash","cwd":"/home/alex/atelier"}"#
        activity.apply(try XCTUnwrap(HookEvent.parse(line: tool)))
        XCTAssertNil(activity.attention)
        XCTAssertTrue(activity.isActive)
    }

    /// L'autorisation prime : entre les deux, c'est celle qui bloque qu'il
    /// faut montrer.
    func testPermissionOutranksAPendingReply() throws {
        var activity = ClaudeActivity()
        // Le rappel d'inactivité suit toujours un tour : seul, il ne dit rien.
        activity.apply(try XCTUnwrap(HookEvent.parse(line: #"{"hook_event_name":"Stop"}"#)))
        activity.apply(try XCTUnwrap(HookEvent.parse(line: idleLine)))
        activity.apply(try XCTUnwrap(HookEvent.parse(line: permissionLine)))
        XCTAssertEqual(activity.attention, .permission)
    }

    /// Un message envoyé remet Claude au travail : sans ça, le témoin restait
    /// sur « à toi » jusqu'au premier outil.
    func testSendingAMessageMeansClaudeIsWorking() throws {
        var activity = ClaudeActivity()
        activity.apply(try XCTUnwrap(HookEvent.parse(
            line: #"{"hook_event_name":"Stop","session_id":"x"}"#)))
        XCTAssertEqual(activity.attention, .reply)

        activity.apply(try XCTUnwrap(HookEvent.parse(
            line: #"{"hook_event_name":"UserPromptSubmit","session_id":"x","prompt":"vas-y"}"#)))
        XCTAssertNil(activity.attention)
        XCTAssertTrue(activity.isActive)
    }

    /// Une question posée par l'outil dédié attend une réponse, tout de suite.
    func testAQuestionWaitsForAnAnswer() throws {
        var activity = ClaudeActivity()
        activity.apply(try XCTUnwrap(HookEvent.parse(
            line: #"{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","session_id":"x"}"#)))
        XCTAssertEqual(activity.attention, .reply)

        activity.apply(try XCTUnwrap(HookEvent.parse(
            line: #"{"hook_event_name":"PostToolUse","tool_name":"AskUserQuestion","session_id":"x"}"#)))
        XCTAssertNil(activity.attention, "répondu : Claude reprend")
    }

    func testTheEndOfASessionClearsEverything() throws {
        var activity = ClaudeActivity()
        activity.apply(try XCTUnwrap(HookEvent.parse(line: permissionLine)))

        let end = #"{"hook_event_name":"SessionEnd","session_id":"x"}"#
        activity.apply(try XCTUnwrap(HookEvent.parse(line: end)))
        XCTAssertFalse(activity.isActive)
        XCTAssertNil(activity.attention)
    }

    func testStrongerKeepsTheBlockingOne() {
        XCTAssertEqual(ClaudeAttention.stronger(.reply, .permission), .permission)
        XCTAssertEqual(ClaudeAttention.stronger(.permission, .reply), .permission)
        XCTAssertEqual(ClaudeAttention.stronger(nil, .reply), .reply)
        XCTAssertEqual(ClaudeAttention.stronger(.reply, nil), .reply)
        XCTAssertNil(ClaudeAttention.stronger(nil, nil))
    }

    // MARK: - Le rattachement à une session tmux

    /// La ligne que la boucle d'inspection émet pour chaque panneau actif —
    /// relevée sur le serveur de référence.
    func testThePaneDirectoryIsWhatLinksAHookToATmuxSession() {
        let separator = TmuxInspector.separator
        let line = "\(TmuxInspector.pathPrefix)atelier\(separator)/home/alex/atelier"

        XCTAssertTrue(line.hasPrefix(TmuxInspector.pathPrefix))
        let fields = String(line.dropFirst(TmuxInspector.pathPrefix.count))
            .components(separatedBy: separator)
        XCTAssertEqual(fields, ["atelier", "/home/alex/atelier"])

        // Et c'est bien le `cwd` que portait l'événement de permission.
        let event = HookEvent.parse(line: permissionLine)
        XCTAssertEqual(event?.cwd, fields[1])
    }

    /// Le répertoire doit être émis même hors dépôt git : `api` tourne dans
    /// `/home/alex`, qui n'est pas un dépôt, et doit quand même se rattacher.
    func testTheWatchCommandEmitsTheDirectoryBeforeAskingGit() {
        let command = TmuxInspector.watchCommand()
        guard let cwdIndex = command.range(of: TmuxInspector.pathPrefix),
              let gitIndex = command.range(of: "rev-parse")
        else { return XCTFail("la boucle n'émet pas le répertoire") }
        XCTAssertLessThan(
            cwdIndex.lowerBound, gitIndex.lowerBound,
            "git peut abandonner la ligne : le répertoire doit sortir avant"
        )
    }
}
