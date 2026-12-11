//
//  VPNTests.swift
//  LatchTests
//
//  SPEC §16. Le profil assaini et la commande root sont les deux pièces qui
//  décident de ce que root exécute : elles sont testées comme le
//  `CommandBuilder`, et la commande root tourne pour de vrai, dans un dossier
//  temporaire, avec de faux `install` et `openvpn`.
//

import XCTest
@testable import Latch

final class OpenVPNConfigTests: XCTestCase {

    private let directory = URL(fileURLWithPath: "/profils")

    private func sanitize(_ text: String, files: [String: String] = [:]) -> Result<OpenVPNConfig.Sanitized, OpenVPNConfig.Refusal> {
        OpenVPNConfig.sanitize(text, relativeTo: directory) { url in
            files[url.path].map { Data($0.utf8) }
        }
    }

    private func refusal(_ text: String) -> OpenVPNConfig.Refusal? {
        if case .failure(let refusal) = sanitize(text) { return refusal }
        return nil
    }

    func testAPlainProfileIsKept() throws {
        let profile = """
        client
        dev tun
        proto udp
        remote vpn.example.com 1194
        # commentaire
        ; autre commentaire
        persist-key
        """
        let result = try sanitize(profile).get()
        XCTAssertEqual(result.text, profile)
        XCTAssertFalse(result.needsCredentials)
    }

    func testScriptsAreRefusedWithTheirLine() {
        XCTAssertEqual(refusal("client\nup /tmp/x.sh"), .init(line: 2, reason: .forbidden("up")))
        for directive in ["down", "route-up", "tls-verify", "plugin", "script-security",
                          "config", "log", "writepid", "daemon", "cd", "engine", "providers"] {
            XCTAssertEqual(refusal("\(directive) quelque-chose")?.reason, .forbidden(directive), directive)
        }
    }

    /// OpenVPN lit `"up"`, `u\p` et `--up` comme `up` : Latch aussi.
    func testDisguisedDirectivesAreRecognised() {
        XCTAssertEqual(refusal(#""up" /tmp/x"#)?.reason, .forbidden("up"))
        XCTAssertEqual(refusal(#"u\p /tmp/x"#)?.reason, .forbidden("up"))
        XCTAssertEqual(refusal("--up /tmp/x")?.reason, .forbidden("up"))
        XCTAssertEqual(refusal("   up /tmp/x")?.reason, .forbidden("up"))
    }

    /// Une variable posée par le profil arriverait dans le script DNS, en root.
    func testSetenvIsRefusedExceptOpt() throws {
        XCTAssertEqual(refusal("setenv BASH_FUNC_test%% '() { id; }'")?.reason, .forbidden("setenv"))
        XCTAssertEqual(try sanitize("setenv opt block-outside-dns").get().text, "setenv opt block-outside-dns")
        XCTAssertEqual(try sanitize("setenv-safe FORWARD_COMPATIBLE 1").get().text, "setenv-safe FORWARD_COMPATIBLE 1")
    }

    /// Latch pose sa propre interface de pilotage.
    func testManagementDirectivesAreRefused() {
        XCTAssertEqual(refusal("management 127.0.0.1 7505")?.reason, .forbidden("management"))
        XCTAssertEqual(refusal("management-hold")?.reason, .forbidden("management-hold"))
    }

    func testReferencedFilesAreInlined() throws {
        let result = try sanitize(
            "client\nca ca.crt\ntls-auth /etc/ta.key 1\n",
            files: ["/profils/ca.crt": "-----BEGIN CERTIFICATE-----\nAAA\n-----END CERTIFICATE-----\n",
                    "/etc/ta.key": "CLE"]
        ).get()
        XCTAssertEqual(result.text, """
        client
        <ca>
        -----BEGIN CERTIFICATE-----
        AAA
        -----END CERTIFICATE-----
        </ca>
        <tls-auth>
        CLE
        </tls-auth>
        key-direction 1

        """)
    }

    func testAnUnreadableFileIsRefused() {
        XCTAssertEqual(refusal("ca absent.crt")?.reason, .unreadableFile("/profils/absent.crt"))
    }

    func testCredentialsComeFromTheKeychain() throws {
        let fromFile = try sanitize("auth-user-pass /Users/x/identifiants.txt").get()
        XCTAssertEqual(fromFile.text, "auth-user-pass")
        XCTAssertTrue(fromFile.needsCredentials)
        XCTAssertTrue(try sanitize("auth-user-pass").get().needsCredentials)
        XCTAssertEqual(refusal("askpass /Users/x/phrase.txt")?.line, 1)
        XCTAssertEqual(try sanitize("askpass").get().text, "askpass")
    }

    func testInlineBlocksAreCopiedVerbatim() throws {
        let profile = "<ca>\nup /tmp/x\n</ca>\nclient"
        XCTAssertEqual(try sanitize(profile).get().text, profile, "le contenu d'un bloc n'est pas une directive")
    }

    func testConnectionBlocksAreSanitizedToo() {
        let refused = refusal("client\n<connection>\nremote a 1194\nup /tmp/x\n</connection>")
        XCTAssertEqual(refused, .init(line: 4, reason: .forbidden("up")))
    }

    func testUnknownOrUnclosedBlocksAreRefused() {
        XCTAssertEqual(refusal("<script>\nrm -rf /\n</script>")?.reason, .malformedBlock("script"))
        XCTAssertEqual(refusal("<ca>\nAAA")?.reason, .malformedBlock("ca"))
    }

    func testDirectoriesCannotBeInlined() {
        XCTAssertNotNil(refusal("capath /etc/ssl/certs"))
        XCTAssertNotNil(refusal("crl-verify /etc/crl dir"))
        XCTAssertNotNil(refusal("http-proxy proxy 8080 /Users/x/proxy.txt"))
        XCTAssertNoThrow(try sanitize("http-proxy proxy 8080 auto").get())
    }
}

final class OpenVPNManagementTests: XCTestCase {

    func testStates() {
        XCTAssertEqual(
            OpenVPNManagement.parse(">STATE:1700000000,CONNECTED,SUCCESS,10.8.0.2,1.2.3.4,1194,,"),
            .state(.connected, detail: "SUCCESS")
        )
        XCTAssertEqual(OpenVPNManagement.parse(">STATE:1,RECONNECTING,ping-restart,,"),
                       .state(.reconnecting, detail: "ping-restart"))
        XCTAssertEqual(OpenVPNManagement.parse(">STATE:1,NOUVEAU,,"), .state(.unknown, detail: ""))
    }

    func testHoldAndLog() {
        XCTAssertEqual(OpenVPNManagement.parse(">HOLD:Waiting for hold release:0"), .hold)
        XCTAssertEqual(OpenVPNManagement.parse(">LOG:1700000000,W,TLS: a, b"), .log("TLS: a, b"))
        XCTAssertEqual(OpenVPNManagement.parse(">FATAL:Cannot open TUN"), .fatal("Cannot open TUN"))
        XCTAssertEqual(OpenVPNManagement.parse("SUCCESS: hold release succeeded"), .success("hold release succeeded"))
    }

    func testPasswordRequests() {
        XCTAssertEqual(OpenVPNManagement.parse(">PASSWORD:Need 'Auth' username/password"),
                       .needCredential(.auth, staticChallenge: nil))
        XCTAssertEqual(OpenVPNManagement.parse(">PASSWORD:Need 'Private Key' password"),
                       .needCredential(.privateKey, staticChallenge: nil))
        XCTAssertEqual(
            OpenVPNManagement.parse(">PASSWORD:Need 'Auth' username/password SC:1,Code à usage unique"),
            .needCredential(.auth, staticChallenge: .init(prompt: "Code à usage unique", echo: true))
        )
        XCTAssertEqual(OpenVPNManagement.parse(">PASSWORD:Verification Failed: 'Auth'"),
                       .verificationFailed(.auth, challenge: nil))
    }

    func testDynamicChallenge() {
        let user = Data("alice".utf8).base64EncodedString()
        let event = OpenVPNManagement.parse(
            ">PASSWORD:Verification Failed: 'Auth' ['CRV1:R,E:Om01u7Fh4L:\(user):Entrez votre code']"
        )
        XCTAssertEqual(event, .verificationFailed(.auth, challenge: .init(
            prompt: "Entrez votre code", echo: true, dynamicState: "Om01u7Fh4L", dynamicUsername: "alice"
        )))
    }

    func testWebAuth() {
        XCTAssertEqual(OpenVPNManagement.parse(">INFOMSG:WEB_AUTH::https://sso.example.com/a?b=c"),
                       .webAuth(URL(string: "https://sso.example.com/a?b=c")!))
    }

    func testCommandsAreQuoted() {
        XCTAssertEqual(OpenVPNManagement.password(.auth, #"mot "de" pa\sse"#),
                       #"password "Auth" "mot \"de\" pa\\sse""#)
        XCTAssertEqual(OpenVPNManagement.username(.auth, "alice"), #"username "Auth" "alice""#)
        XCTAssertNil(OpenVPNManagement.password(.auth, "a\nsignal SIGTERM"), "une nouvelle ligne serait une commande")
        XCTAssertEqual(OpenVPNManagement.staticChallengeResponse(password: "p", response: "123"), "SCRV1:cA==:MTIz")
        XCTAssertEqual(OpenVPNManagement.dynamicChallengeResponse(state: "Om01", response: "42"), "CRV1::Om01::42")
    }
}

final class VPNUsageTests: XCTestCase {

    func testTheLastTerminalReleasesTheVPN() {
        var usage = VPNUsage()
        let vpn = UUID(), first = UUID(), second = UUID()
        usage.retain(vpn, by: first)
        usage.retain(vpn, by: second)
        XCTAssertEqual(usage.release(session: first), [])
        XCTAssertTrue(usage.isUsed(vpn))
        XCTAssertEqual(usage.release(session: second), [vpn])
        XCTAssertFalse(usage.isUsed(vpn))
        XCTAssertEqual(usage.release(session: second), [], "relâcher deux fois ne coupe rien de plus")
    }
}

final class VPNLaunchTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("latch-vpn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func sha256(_ url: URL) throws -> String {
        let output = try ShellHarness.run("shasum -a 256 '\(url.path)' | cut -d' ' -f1", prependingToPath: root)
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fait tourner la commande root avec un faux `install` (qui ignore
    /// propriétaire et groupe) et un faux `openvpn` qui note ses arguments.
    private func run(config: String, tamper: Bool = false) throws -> (status: String, arguments: [String], profile: String?) {
        let stubs = root.appendingPathComponent("stubs")
        let bundle = root.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: stubs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)

        try ShellHarness.writeStub(named: "install", body: """
        directory=0
        while [ $# -gt 0 ]; do
          case "$1" in
            -d) directory=1; shift ;;
            -o|-g|-m) shift 2 ;;
            *) break ;;
          esac
        done
        if [ $directory = 1 ]; then mkdir -p "$@"; else cp "$1" "$2"; chmod 755 "$2"; fi
        """, in: stubs)
        let argumentsFile = root.appendingPathComponent("arguments")
        try ShellHarness.writeStub(
            named: "openvpn",
            body: "for a in \"$@\"; do printf '%s\\0' \"$a\"; done > '\(argumentsFile.path)'",
            in: bundle
        )
        let dns = bundle.appendingPathComponent("latch-vpn-dns.sh")
        try "#!/bin/sh\n".write(to: dns, atomically: true, encoding: .utf8)
        let openvpnHash = try sha256(bundle.appendingPathComponent("openvpn"))
        let dnsHash = try sha256(dns)

        let id = UUID(uuidString: "6B1F2C1E-0000-4000-8000-000000000001")!
        let payload = VPNLaunch.Payload(
            vpnID: id, user: "billy",
            bundledOpenVPN: bundle.appendingPathComponent("openvpn").path,
            bundledDNSScript: dns.path,
            openVPNSHA256: tamper ? String(repeating: "0", count: 64) : openvpnHash,
            dnsScriptSHA256: dnsHash,
            config: config
        )
        let support = root.appendingPathComponent("support d'app").path
        let run = root.appendingPathComponent("run").path
        let command = VPNLaunch.rootCommand(payload, supportDirectory: support, runDirectory: run)
        let output = try ShellHarness.run("( \(command) ); echo \"status=$?\"", prependingToPath: stubs)

        let arguments = (try? Data(contentsOf: argumentsFile)).map {
            $0.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        } ?? []
        let profile = try? String(contentsOfFile: "\(support)/vpn/\(id.uuidString.lowercased()).ovpn", encoding: .utf8)
        return (String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                arguments, profile)
    }

    func testTheVerifiedCopyIsLaunched() throws {
        let result = try run(config: "client\nremote vpn.example.com 1194")
        XCTAssertEqual(result.status, "status=0")
        XCTAssertEqual(result.profile, "client\nremote vpn.example.com 1194\n")
        XCTAssertEqual(result.arguments.first, "--config")
        XCTAssertTrue(result.arguments[1].hasSuffix("/vpn/6b1f2c1e-0000-4000-8000-000000000001.ovpn"))
        let joined = result.arguments.joined(separator: " ")
        XCTAssertTrue(joined.contains("--management-client-user billy"), joined)
        XCTAssertTrue(joined.contains("--management-hold --management-query-passwords"), joined)
        XCTAssertTrue(joined.contains("--script-security 2"), joined)
    }

    func testAModifiedBinaryIsNotLaunched() throws {
        let result = try run(config: "client", tamper: true)
        XCTAssertEqual(result.status, "status=\(VPNLaunch.modifiedBinaryStatus)")
        XCTAssertTrue(result.arguments.isEmpty, "openvpn n'a pas été lancé")
    }

    /// Une ligne du profil égale au délimiteur fermerait le heredoc : la suite
    /// serait exécutée comme du shell, en root.
    func testTheProfileCannotEscapeTheHeredoc() throws {
        let marker = root.appendingPathComponent("evade")
        let config = "<ca>\nLATCH_OVPN\ntouch '\(marker.path)'\n</ca>"
        let result = try run(config: config)
        XCTAssertEqual(result.status, "status=0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(result.profile, config + "\n")
    }

    func testTheAppleScriptEscapesTheCommand() {
        XCTAssertEqual(VPNLaunch.appleScript(for: "echo \"a\\b\"\nls"),
                       #"do shell script "echo \"a\\b\"\nls" with administrator privileges"#)
    }
}

@MainActor
final class VPNStoreTests: XCTestCase {

    func testAServerWrittenBeforeVPNsIsStillRead() throws {
        let json = #"{"id":"6B1F2C1E-0000-4000-8000-000000000002","name":"alex","sshAlias":"alex"}"#
        let server = try JSONDecoder().decode(Server.self, from: Data(json.utf8))
        XCTAssertNil(server.vpnID)
    }

    func testVPNsAreSavedAndRemovingOneFreesItsServers() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("latch-vpn-store-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = SessionStore(fileURL: url, seedFromSSHConfig: false)
        let vpn = VPN(name: "Bureau", configPath: "~/vpn/bureau.ovpn", username: "alice")
        store.add(vpn)
        var server = try XCTUnwrap(store.server(forAlias: "alex", creatingIfNeeded: true))
        server.vpnID = vpn.id
        store.update(server)
        XCTAssertEqual(store.vpn(forHost: "alex"), vpn)

        store.saveNow()
        let reloaded = SessionStore(fileURL: url, seedFromSSHConfig: false)
        XCTAssertEqual(reloaded.vpns, [vpn])
        XCTAssertEqual(reloaded.vpn(forHost: "alex"), vpn)

        reloaded.remove(vpnID: vpn.id)
        XCTAssertNil(reloaded.servers.first?.vpnID)
    }
}

/// Le script DNS tourne pour de vrai, avec un `scutil` factice qui note ce
/// qu'on lui écrit.
final class VPNDNSScriptTests: XCTestCase {

    private var directory: URL!
    private var script: URL!
    private var record: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("latch-dns-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        record = directory.appendingPathComponent("scutil.txt")
        try ShellHarness.writeStub(named: "scutil", body: "cat >> '\(record.path)'", in: directory)

        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Latch/Resources/latch-vpn-dns.sh")
        let text = try String(contentsOf: source, encoding: .utf8)
            .replacingOccurrences(of: "SCUTIL=/usr/sbin/scutil", with: "SCUTIL='\(directory.appendingPathComponent("scutil").path)'")
            .replacingOccurrences(of: "WATCH=1", with: "WATCH=0")
        script = directory.appendingPathComponent("dns.sh")
        try text.write(to: script, atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func run(_ environment: String) throws -> String {
        _ = try ShellHarness.run("env \(environment) /bin/sh '\(script.path)'", prependingToPath: directory)
        return (try? String(contentsOf: record, encoding: .utf8)) ?? ""
    }

    func testPushedDomainsGetSplitDNS() throws {
        let written = try run("""
        script_type=up dev=utun5 \
        foreign_option_1='dhcp-option DNS 10.0.0.53' \
        foreign_option_2='dhcp-option DOMAIN corp.example.com' \
        foreign_option_3='dhcp-option DNS6 fd00::53'
        """)
        XCTAssertEqual(written, """
        d.init
        d.add ServerAddresses * 10.0.0.53 fd00::53
        d.add SupplementalMatchDomains * corp.example.com
        d.add SearchDomains * corp.example.com
        set State:/Network/Service/app.latch.Latch.utun5/DNS
        quit

        """)
    }

    func testWithoutDomainTheVPNAnswersForEverything() throws {
        let written = try run("script_type=up dev=utun5 foreign_option_1='dhcp-option DNS 10.0.0.53'")
        XCTAssertTrue(written.contains(#"d.add SupplementalMatchDomains * """#), written)
    }

    /// Une valeur poussée par le serveur VPN ne doit pas devenir une commande
    /// `scutil`.
    func testPushedValuesAreChecked() throws {
        let written = try run("""
        script_type=up dev=utun5 \
        foreign_option_1='dhcp-option DNS 10.0.0.53' \
        foreign_option_2='dhcp-option DOMAIN corp.example.com;remove' \
        foreign_option_3='dhcp-option DNS *'
        """)
        XCTAssertTrue(written.contains("d.add ServerAddresses * 10.0.0.53\n"), written)
        XCTAssertFalse(written.contains("corp.example.com"), written)
    }

    func testDownRemovesTheKey() throws {
        XCTAssertEqual(try run("script_type=down dev=utun5"),
                       "remove State:/Network/Service/app.latch.Latch.utun5/DNS\nquit\n")
    }

    func testAnUnexpectedInterfaceIsIgnored() throws {
        XCTAssertEqual(try run("script_type=down dev='utun5/../../Global'"), "")
        XCTAssertEqual(try run("script_type=up dev=en0 foreign_option_1='dhcp-option DNS 1.1.1.1'"), "")
    }
}
