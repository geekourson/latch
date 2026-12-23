//
//  UpgradePromptTests.swift
//  LatchTests
//
//  « Ne plus proposer pour cet hôte » (§6) : la case doit se voir cochée, se
//  décocher, et faire taire le bandeau.
//

import XCTest

@testable import Latch

@MainActor
final class UpgradePromptTests: XCTestCase {

    func testSkippingAHostSilencesItsBannerAndCanBeUndone() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("latch-skip-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = SessionStore(fileURL: file, seedFromSSHConfig: false)
        store.servers = [Server(name: "prod", sshAlias: "prod"), Server(name: "autre", sshAlias: "autre")]
        let app = AppState(store: store)
        defer { app.closeAll() }
        // Jamais montée à l'écran, la session ne lance rien.
        app.add(TerminalSession(name: "prod", command: "true", host: "prod", degradation: .tmuxMissing))
        XCTAssertEqual(app.currentDegradation, .tmuxMissing)

        let server = try XCTUnwrap(app.currentServer)
        // Une sonde arrivée après l'ouverture du panneau ne doit pas se perdre.
        var probed = server
        probed.probe = ProbeResult(hasTmux: false, osID: "debian")
        store.update(probed)

        app.setSkipsUpgradePrompt(true, serverID: server.id)
        XCTAssertTrue(app.skipsUpgradePrompt(serverID: server.id))
        XCTAssertFalse(app.skipsUpgradePrompt(serverID: store.servers[1].id))
        XCTAssertEqual(app.currentDegradation, .none)
        XCTAssertEqual(app.currentServer?.probe?.osID, "debian")

        app.setSkipsUpgradePrompt(false, serverID: server.id)
        XCTAssertFalse(app.skipsUpgradePrompt(serverID: server.id))
        XCTAssertEqual(app.currentDegradation, .tmuxMissing)
    }
}
