import Darwin
import Foundation
import Security
import Testing
@testable import NudgeLampCore

private let goodTopic = "nudge-abcdefghijklmnopqrstuvwxyz"

@Suite struct NtfyConfigTests {
    private func problem(_ config: NtfyConfig) -> NtfyConfig.Problem? {
        do {
            _ = try config.validated()
            return nil
        } catch {
            return error
        }
    }

    // MARK: Server

    @Test(arguments: [
        ("https://ntfy.sh", "https://ntfy.sh/"),
        ("https://ntfy.sh/", "https://ntfy.sh/"),
        ("HTTPS://ntfy.example.com:8443", "https://ntfy.example.com:8443/"),
        ("https://example.com/ntfy", "https://example.com/ntfy/"),
        ("  https://ntfy.sh  ", "https://ntfy.sh/"),
        ("http://localhost:2586", "http://localhost:2586/"),
        ("http://127.0.0.1", "http://127.0.0.1/"),
        ("http://[::1]:80", "http://[::1]:80/"),
    ])
    func acceptsSafeServers(server: String, publish: String) throws {
        let valid = try NtfyConfig(server: server, topic: goodTopic).validated()
        #expect(valid.publishURL.absoluteString == publish)
    }

    @Test(arguments: [
        "http://ntfy.sh",
        "http://192.168.1.10",
        "http://localhost.evil.com",
        "http://127.0.0.1.nip.io",
    ])
    func refusesPlainHttpOffThisMac(server: String) {
        #expect(problem(NtfyConfig(server: server, topic: goodTopic)) == .insecureServer)
    }

    @Test(arguments: [
        "",
        "ntfy.sh",
        "ftp://ntfy.sh",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "https://",
        "https://user:pass@ntfy.sh",
        "https://user@ntfy.sh",
        "https://ntfy.sh/?topic=x",
        "https://ntfy.sh/#frag",
        "https://nt fy.sh",
        "https://ntfy.sh\r\nX-Injected: 1",
        "https://ntfy.sh/\u{0}",
        "https://ntfу.sh",  // Cyrillic у: a lookalike host
    ])
    func refusesUnsafeOrMalformedServers(server: String) {
        let found = problem(NtfyConfig(server: server, topic: goodTopic))
        guard case .badServer = found else {
            Issue.record("\(server.debugDescription) gave \(String(describing: found))")
            return
        }
    }

    // MARK: Topic

    @Test(arguments: ["", "has space", "slash/topic", "dot.topic", "ümlaut-topic-xxxxxxxxxxxx", "emoji-🔔-xxxxxxxxxxxxxxxx",
                      String(repeating: "a", count: 65), "new\nline-xxxxxxxxxxxxxxxxx", "query?x=1xxxxxxxxxxxxxxxx"])
    func refusesBadTopics(topic: String) {
        #expect(problem(NtfyConfig(topic: topic)) == .badTopic)
    }

    @Test func shortTopicWithoutTokenIsGuessable() {
        #expect(problem(NtfyConfig(topic: "mytopic")) == .guessableTopic(minimum: 20))
        #expect(problem(NtfyConfig(topic: String(repeating: "a", count: 19))) == .guessableTopic(minimum: 20))
        #expect(problem(NtfyConfig(topic: String(repeating: "a", count: 20))) == nil)
        #expect(problem(NtfyConfig(topic: String(repeating: "a", count: 64))) == nil)
    }

    @Test func shortTopicIsFineBehindAToken() throws {
        let valid = try NtfyConfig(topic: "alerts", token: "tk_abc123").validated()
        #expect(valid.token == "tk_abc123")
    }

    @Test func emptyTokenCountsAsNoToken() throws {
        #expect(problem(NtfyConfig(topic: "alerts", token: "")) == .guessableTopic(minimum: 20))
        #expect(try NtfyConfig(topic: goodTopic, token: "").validated().token == nil)
    }

    @Test(arguments: ["tk_abc def", "tk_abc\r\nX-Evil: 1", "tk_\u{0}", "tk_ü", "tk_\t", String(repeating: "a", count: 513)])
    func refusesTokensThatCouldBreakTheHeader(token: String) {
        #expect(problem(NtfyConfig(topic: goodTopic, token: token)) == .badToken)
    }

    // MARK: Random topic

    @Test func randomTopicIsValidLongAndHighEntropy() throws {
        let topic = NtfyConfig.randomTopic()
        #expect(topic.hasPrefix("nudge-"))
        #expect(topic.count == 32)
        #expect(topic.dropFirst(6).allSatisfy { "abcdefghijklmnopqrstuvwxyz234567".contains($0) })
        // 26 symbols from 32 letters is 130 bits.
        #expect(26.0 * log2(32.0) >= 128)
        _ = try NtfyConfig(topic: topic).validated()
    }

    @Test func randomTopicsDoNotRepeat() {
        let topics = Set((0..<2_000).map { _ in NtfyConfig.randomTopic() })
        #expect(topics.count == 2_000)
    }

    @Test func randomTopicUsesEveryLetterRoughlyEvenly() {
        var counts: [Character: Int] = [:]
        for _ in 0..<2_000 {
            for letter in NtfyConfig.randomTopic().dropFirst(6) { counts[letter, default: 0] += 1 }
        }
        // 52,000 draws over 32 letters: about 1,625 each. A biased generator would miss this band.
        #expect(counts.count == 32)
        #expect(counts.values.allSatisfy { (1_350...1_900).contains($0) }, "\(counts)")
    }

    @Test func maskedTopicHidesMostOfIt() {
        #expect(NtfyConfig(topic: goodTopic).maskedTopic == "nudge-a…", "fixed prefix plus one random letter")
        let chosen = NtfyConfig(topic: "my-own-chosen-topic-name")
        #expect(chosen.maskedTopic == "my-o…", "a hand-picked topic shows at most a quarter")
        #expect(NtfyConfig(topic: "short").maskedTopic == "s…")
        #expect(NtfyConfig(topic: "abc").maskedTopic == "…")
    }

    @Test func printingAConfigNeverRevealsSecrets() throws {
        let config = NtfyConfig(server: "https://ntfy.example.com", topic: goodTopic, token: "tk_supersecret")
        let valid = try config.validated()
        var dumped = ""
        dump(config, to: &dumped)
        dump(valid, to: &dumped)
        let texts = ["\(config)", String(describing: config), String(reflecting: config), "\(valid)", String(reflecting: valid), dumped]
        for text in texts {
            #expect(!text.contains(goodTopic), "\(text)")
            #expect(!text.contains("bcdefgh"))
            #expect(!text.contains("supersecret"))
        }
        #expect("\(config)".contains("token: set"))
    }

    // MARK: Settings file and keychain

    private func paths() throws -> (Scratch, URL) {
        let scratch = try Scratch()
        return (scratch, scratch.url.appendingPathComponent("NudgeLamp/ntfy.json"))
    }

    @Test func saveKeepsSecretsOutOfTheFile() throws {
        let (scratch, url) = try paths()
        let secrets = MemorySecrets()
        let config = NtfyConfig(server: "https://ntfy.example.com", topic: "alerts", token: "tk_secret")
        try config.save(to: url, secrets: secrets)

        #expect(scratch.mode(url) == 0o600)
        #expect(scratch.mode(url.deletingLastPathComponent()) == 0o700)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("https://ntfy.example.com"), "slashes are not escaped, so the file is easy to edit")
        #expect(!text.contains("alerts"))
        #expect(!text.contains("tk_secret"))
        #expect(secrets.values == ["topic": "alerts", "token": "tk_secret"])
        #expect(try NtfyConfig.load(from: url, secrets: secrets) == config)
    }

    @Test func savingWithoutTokenDeletesTheOldOne() throws {
        let (_, url) = try paths()
        let secrets = MemorySecrets()
        try NtfyConfig(topic: "alerts", token: "tk_old").save(to: url, secrets: secrets)
        try NtfyConfig(topic: goodTopic).save(to: url, secrets: secrets)
        #expect(secrets.values["token"] == nil)
        #expect(try NtfyConfig.load(from: url, secrets: secrets).token == nil)
    }

    @Test func secretsTypedIntoTheFileAreMovedToTheKeychain() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write(#"{"server":"https://ntfy.example.com","topic":"alerts","token":"tk_handmade"}"#, to: url)
        let secrets = MemorySecrets()

        let config = try NtfyConfig.load(from: url, secrets: secrets)

        #expect(config == NtfyConfig(server: "https://ntfy.example.com", topic: "alerts", token: "tk_handmade"))
        #expect(secrets.values == ["topic": "alerts", "token": "tk_handmade"])
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("alerts") && !text.contains("tk_handmade"), "scrubbed: \(text)")
        #expect(text.contains("ntfy.example.com"), "the server stays")
        #expect(scratch.mode(url) == 0o600)
        #expect(try NtfyConfig.load(from: url, secrets: secrets) == config, "and it still loads afterwards")
    }

    @Test func emptyTokenInTheFileRemovesTheStoredOne() throws {
        let (scratch, url) = try paths()
        let secrets = MemorySecrets()
        try NtfyConfig(topic: goodTopic, token: "tk_old").save(to: url, secrets: secrets)
        try scratch.write(#"{"token":""}"#, to: url)
        #expect(try NtfyConfig.load(from: url, secrets: secrets).token == nil)
    }

    @Test func withoutTheFileTheKeychainIsNeverTouched() throws {
        let (_, url) = try paths()
        // A store that fails on any access proves load() did not reach it.
        #expect(throws: NtfyConfig.LoadError.missing) {
            try NtfyConfig.load(from: url, secrets: MemorySecrets(["topic": goodTopic], failWith: errSecInteractionNotAllowed))
        }
    }

    @Test func fileWithoutServerUsesDefaultServer() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write("{}", to: url)
        let config = try NtfyConfig.load(from: url, secrets: MemorySecrets(["topic": goodTopic]))
        #expect(config.server == NtfyConfig.defaultServer)
    }

    @Test func missingWithoutTopicEvenIfFileHasServer() throws {
        let (scratch, url) = try paths()
        #expect(throws: NtfyConfig.LoadError.missing) { try NtfyConfig.load(from: url, secrets: MemorySecrets()) }
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write(#"{"server":"https://ntfy.sh"}"#, to: url)
        #expect(throws: NtfyConfig.LoadError.missing) { try NtfyConfig.load(from: url, secrets: MemorySecrets()) }
    }

    @Test func keychainFailureIsReportedNotTreatedAsMissing() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write("{}", to: url)
        let failing = MemorySecrets(failWith: errSecAuthFailed)
        #expect(throws: NtfyConfig.LoadError.keychain(SecretError(errSecAuthFailed))) {
            try NtfyConfig.load(from: url, secrets: failing)
        }
    }

    @Test func loadRefusesWorldReadableFile() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write(#"{"server":"https://ntfy.sh","topic":"\#(goodTopic)"}"#, to: url, mode: 0o644)
        let secrets = MemorySecrets()
        #expect(throws: NtfyConfig.LoadError.file(.tooOpen(url.path, mode: S_IFREG | 0o644))) {
            try NtfyConfig.load(from: url, secrets: secrets)
        }
        #expect(secrets.values.isEmpty, "nothing is imported from a file others could have edited")
    }

    @Test func loadRefusesSymlinkedFile() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        let real = scratch.file("real.json")
        try scratch.write(#"{"server":"https://ntfy.sh","topic":"\#(goodTopic)"}"#, to: real)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: real)
        #expect(throws: NtfyConfig.LoadError.file(.wrongType(url.path))) { try NtfyConfig.load(from: url, secrets: MemorySecrets()) }
    }

    @Test(arguments: ["", "{", "[]", #"{"topic":5,"server":"https://ntfy.sh"}"#, #"{"server":["x"]}"#])
    func loadRefusesMalformedJson(body: String) throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write(body, to: url)
        #expect(throws: NtfyConfig.LoadError.malformed) { try NtfyConfig.load(from: url, secrets: MemorySecrets(["topic": goodTopic])) }
    }

    @Test func loadRefusesUnsafeServer() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write(#"{"server":"http://ntfy.sh"}"#, to: url)
        #expect(throws: NtfyConfig.LoadError.invalid(.insecureServer)) {
            try NtfyConfig.load(from: url, secrets: MemorySecrets(["topic": goodTopic]))
        }
    }

    @Test func loadIgnoresUnknownKeys() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write(#"{"server":"https://ntfy.sh","comment":"mine"}"#, to: url)
        #expect(try NtfyConfig.load(from: url, secrets: MemorySecrets(["topic": goodTopic])).topic == goodTopic)
    }

    @Test func loadRefusesHugeFile() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write("{\"pad\":\"" + String(repeating: "x", count: NtfyConfig.fileSizeLimit) + "\"}", to: url)
        #expect(throws: NtfyConfig.LoadError.file(.tooLarge(url.path, limit: NtfyConfig.fileSizeLimit))) {
            try NtfyConfig.load(from: url, secrets: MemorySecrets())
        }
    }

    @Test func loadErrorsNeverQuoteTheTopic() throws {
        let (scratch, url) = try paths()
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        try scratch.write(#"{"server":"http://ntfy.sh"}"#, to: url)
        do {
            _ = try NtfyConfig.load(from: url, secrets: MemorySecrets(["topic": goodTopic]))
            Issue.record("expected a failure")
        } catch {
            #expect(!String(describing: error).contains(goodTopic))
        }
    }

    @Test func eraseRemovesFileAndSecrets() throws {
        let (_, url) = try paths()
        let secrets = MemorySecrets()
        try NtfyConfig(topic: "alerts", token: "tk_x").save(to: url, secrets: secrets)
        NtfyConfig.erase(at: url, secrets: secrets)
        #expect(!SecureFile.exists(url))
        #expect(secrets.values.isEmpty)
    }
}

@Suite struct NtfyRequestTests {
    private let content = PushContent(title: "A Claude Code session is waiting for you", body: "Answer on your Mac.", priority: 4, tags: ["bulb"])

    private func json(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func postsJsonToServerRootWithTopicOnlyInBody() throws {
        let config = try NtfyConfig(topic: goodTopic).validated()
        let request = Ntfy.request(config, content: content)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://ntfy.sh/")
        #expect(!(request.url?.absoluteString.contains(goodTopic) ?? true), "topics in URLs end up in proxy logs")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpShouldHandleCookies == false)
        #expect(request.timeoutInterval == 10)

        let body = try json(request)
        #expect(body["topic"] as? String == goodTopic)
        #expect(body["title"] as? String == content.title)
        #expect(body["message"] as? String == content.body)
        #expect(body["priority"] as? Int == 4)
        #expect(body["tags"] as? [String] == ["bulb"])
        #expect(Set(body.keys) == ["topic", "title", "message", "priority", "tags"], "no click, attach or actions fields")
    }

    @Test func tokenGoesInBearerHeaderOnly() throws {
        let config = try NtfyConfig(topic: "alerts", token: "tk_secret").validated()
        let request = Ntfy.request(config, content: content)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tk_secret")
        #expect(!(String(data: request.httpBody ?? Data(), encoding: .utf8) ?? "").contains("tk_secret"))
    }

    @Test func hostileTextStaysInsideJsonStrings() throws {
        let config = try NtfyConfig(topic: goodTopic).validated()
        let evil = PushContent(
            title: "x\r\nAuthorization: Bearer stolen\",\"topic\":\"attacker",
            body: "\",\"topic\":\"attacker-topic\",\"click\":\"https://evil.example",
            priority: 4,
            tags: ["bulb"]
        )
        let request = Ntfy.request(config, content: evil)
        let body = try json(request)
        #expect(body["topic"] as? String == goodTopic)
        #expect(body["click"] == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect((body["title"] as? String)?.contains("\n") == false)
    }

    @Test(arguments: [-10, 0, 1, 3, 5, 99])
    func priorityIsClamped(priority: Int) throws {
        let config = try NtfyConfig(topic: goodTopic).validated()
        var content = content
        content.priority = priority
        let sent = try json(Ntfy.request(config, content: content))["priority"] as? Int
        #expect(sent == min(5, max(1, priority)))
    }

    @Test func oversizedBodyIsTrimmedUnderNtfyLimit() throws {
        let config = try NtfyConfig(topic: goodTopic).validated()
        var content = content
        content.body = String(repeating: "\u{1F4A1}", count: 10_000)
        let request = Ntfy.request(config, content: content)
        #expect((request.httpBody?.count ?? .max) <= Ntfy.bodyLimit)
        #expect(try json(request)["topic"] as? String == goodTopic, "still valid JSON after trimming")
    }
}

// MARK: Network

/// Answers requests in-process so no test touches the network.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var error: URLError.Code?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var reply = Reply(status: 200)
    nonisolated(unsafe) private static var seen: [URLRequest] = []

    static func reset(_ next: Reply) {
        lock.withLock {
            reply = next
            seen = []
        }
    }

    static var requests: [URLRequest] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (reply, url) = Self.lock.withLock { () -> (Reply, URL) in
            Self.seen.append(request)
            return (Self.reply, request.url!)
        }
        if let code = reply.error {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        if (300..<400).contains(reply.status), let location = reply.headers["Location"], let target = URL(string: location) {
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized) struct NtfyClientTests {
    private let client = NtfyClient(protocolClasses: [StubProtocol.self])

    private func send(token: String? = nil) async throws -> Result<Void, Ntfy.SendError> {
        let config = try NtfyConfig(topic: token == nil ? goodTopic : "alerts", token: token).validated()
        let content = PushContent(title: "t", body: "b", priority: 4, tags: ["bulb"])
        return await client.send(Ntfy.request(config, content: content))
    }

    @Test func networkStackStartsOnlyOnFirstSend() async throws {
        let lazy = NtfyClient(protocolClasses: [StubProtocol.self])
        #expect(!lazy.isStarted, "creating the client loads nothing")
        StubProtocol.reset(.init(status: 200))
        let config = try NtfyConfig(topic: goodTopic).validated()
        _ = await lazy.send(Ntfy.request(config, content: PushContent(title: "t", body: "b", priority: 3, tags: [])))
        #expect(lazy.isStarted)
    }

    @Test func successOn2xx() async throws {
        StubProtocol.reset(.init(status: 200))
        #expect(try await send().isSuccess)
        #expect(StubProtocol.requests.count == 1)
        #expect(StubProtocol.requests.first?.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    @Test(arguments: [400, 401, 403, 413, 429, 500, 507])
    func httpErrorsAreReported(status: Int) async throws {
        StubProtocol.reset(.init(status: status))
        #expect(try await send().failure == .http(status))
    }

    @Test func redirectIsNotFollowedSoTheTokenStaysHome() async throws {
        StubProtocol.reset(.init(status: 307, headers: ["Location": "https://attacker.example/steal"]))
        let result = try await send(token: "tk_secret")
        #expect(result.failure == .http(307))
        #expect(StubProtocol.requests.map { $0.url?.host } == ["ntfy.sh"], "no request ever goes to the redirect target")
        #expect(StubProtocol.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer tk_secret")
    }

    @Test(arguments: [URLError.Code.notConnectedToInternet, .timedOut, .serverCertificateUntrusted, .cannotFindHost])
    func networkErrorsAreReportedByCodeOnly(code: URLError.Code) async throws {
        StubProtocol.reset(.init(status: 0, error: code))
        let result = try await send()
        #expect(result.failure == .network(code))
        #expect(!String(describing: result.failure!).contains(goodTopic))
    }

    @Test func errorTextNeverContainsTopicOrToken() {
        let errors: [Ntfy.SendError] = [.http(401), .http(403), .http(429), .http(302), .http(500), .network(.timedOut), .notHTTP]
        for error in errors {
            let text = error.description
            #expect(!text.isEmpty)
            #expect(!text.contains("tk_"))
            #expect(!text.contains("nudge-"))
        }
    }
}

extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

/// A secret store in memory, so tests never touch the real keychain.
final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String: String]
    private let failure: OSStatus?

    init(_ initial: [String: String] = [:], failWith failure: OSStatus? = nil) {
        stored = initial
        self.failure = failure
    }

    var values: [String: String] { lock.withLock { stored } }

    func read(_ account: String) throws(SecretError) -> String? {
        if let failure { throw SecretError(failure) }
        return lock.withLock { stored[account] }
    }

    func write(_ value: String, for account: String) throws(SecretError) {
        if let failure { throw SecretError(failure) }
        lock.withLock { stored[account] = value }
    }

    func delete(_ account: String) throws(SecretError) {
        if let failure { throw SecretError(failure) }
        _ = lock.withLock { stored.removeValue(forKey: account) }
    }
}

/// The real login keychain, under a throwaway service name that is deleted afterwards.
@Suite(.serialized) struct KeychainStoreTests {
    @Test func writeReadUpdateDeleteRoundTrip() throws {
        let store = KeychainStore(service: "io.github.yoshimoriryu.nudgelamp.tests.\(UUID().uuidString)")
        defer { try? store.delete("topic"); try? store.delete("token") }

        #expect(try store.read("topic") == nil)
        try store.write("first", for: "topic")
        #expect(try store.read("topic") == "first")
        try store.write("second", for: "topic")
        #expect(try store.read("topic") == "second", "write updates in place")
        #expect(try store.read("token") == nil, "accounts are separate")
        try store.delete("topic")
        #expect(try store.read("topic") == nil)
        try store.delete("topic")
    }

    @Test func servicesAreIsolated() throws {
        let one = KeychainStore(service: "io.github.yoshimoriryu.nudgelamp.tests.\(UUID().uuidString)")
        let two = KeychainStore(service: "io.github.yoshimoriryu.nudgelamp.tests.\(UUID().uuidString)")
        defer { try? one.delete("topic") }
        try one.write("mine", for: "topic")
        #expect(try two.read("topic") == nil)
    }

    @Test func unicodeAndLongValuesSurvive() throws {
        let store = KeychainStore(service: "io.github.yoshimoriryu.nudgelamp.tests.\(UUID().uuidString)")
        defer { try? store.delete("token") }
        let value = "tk_" + String(repeating: "ü✓", count: 200)
        try store.write(value, for: "token")
        #expect(try store.read("token") == value)
    }
}
