//
//  SSHPasswordSourceTests.swift
//  LatchTests
//

import XCTest

@testable import Latch

@MainActor
private final class ScriptedPrompter: VPNPrompting {
    var replies: [(value: String, save: Bool)?]
    private(set) var questions: [VPNQuestion] = []
    init(_ replies: [(value: String, save: Bool)?]) { self.replies = replies }
    func ask(_ question: VPNQuestion) -> (value: String, save: Bool)? {
        questions.append(question)
        return replies.isEmpty ? nil : replies.removeFirst()
    }
}

@MainActor
final class SSHPasswordSourceTests: XCTestCase {

    private var saved: String?

    private func source(_ prompter: ScriptedPrompter) -> SSHPasswordSource {
        SSHPasswordSource(
            destination: "deploy@10.10.0.180",
            prompter: prompter,
            vault: .init(
                load: { self.saved },
                store: { self.saved = $0 },
                remove: { self.saved = nil }
            )
        )
    }

    func testTheKeychainAnswersWithoutAsking() {
        saved = "s3cret"
        let prompter = ScriptedPrompter([])
        XCTAssertEqual(source(prompter).answer(), "s3cret")
        XCTAssertTrue(prompter.questions.isEmpty)
    }

    func testAskedAndKeptWhenTheBoxIsTicked() {
        let prompter = ScriptedPrompter([("s3cret", true)])
        XCTAssertEqual(source(prompter).answer(), "s3cret")
        XCTAssertEqual(saved, "s3cret")
        XCTAssertTrue(prompter.questions[0].offerToSave)
        XCTAssertTrue(prompter.questions[0].secure)
    }

    func testAskedButNotKept() {
        let prompter = ScriptedPrompter([("s3cret", false)])
        XCTAssertEqual(source(prompter).answer(), "s3cret")
        XCTAssertNil(saved)
    }

    func testCancellingLeavesTheTerminalToTheUser() {
        XCTAssertNil(source(ScriptedPrompter([nil])).answer())
    }

    func testARefusedKeychainPasswordIsForgottenAndNotReplayed() {
        saved = "stale"
        let prompter = ScriptedPrompter([("fresh", true)])
        let source = source(prompter)
        XCTAssertEqual(source.answer(), "stale")
        XCTAssertEqual(source.answer(), "fresh", "la même invite revient : l'ancien a été refusé")
        XCTAssertEqual(saved, "fresh")
        XCTAssertEqual(prompter.questions.count, 1)
    }

    func testAReconnectionStartsFromTheKeychainAgain() {
        saved = "s3cret"
        let source = source(ScriptedPrompter([]))
        XCTAssertEqual(source.answer(), "s3cret")
        source.reset()
        XCTAssertEqual(source.answer(), "s3cret")
        XCTAssertEqual(saved, "s3cret", "une reconnexion n'est pas un refus")
    }
}
