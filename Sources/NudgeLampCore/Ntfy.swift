import Foundation
import Synchronization

/// Where phone pushes go: an ntfy server and topic, plus an optional access token.
///
/// On a public server such as ntfy.sh anyone who knows a topic can read and post to it, so the
/// topic is the password. It lives in the keychain, never in the settings file, the request URL
/// (which proxies and logs record) or Nudge Lamp's own logs.
public struct NtfyConfig: Codable, Equatable, Sendable {
    public var server: String
    public var topic: String
    public var token: String?

    public static let defaultServer = "https://ntfy.sh"

    public init(server: String = NtfyConfig.defaultServer, topic: String, token: String? = nil) {
        self.server = server
        self.topic = topic
        self.token = token
    }

    public enum Problem: Error, Equatable, CustomStringConvertible {
        case badServer(String)
        case insecureServer
        case badTopic
        case guessableTopic(minimum: Int)
        case badToken

        public var description: String {
            switch self {
            case .badServer(let why): "Server address \(why)"
            case .insecureServer: "Server must use https (plain http is only allowed for this Mac)"
            case .badTopic: "Topic must be 1 to 64 letters, digits, - or _"
            case .guessableTopic(let minimum): "Topic is too short to keep private. Use at least \(minimum) characters or add an access token"
            case .badToken: "Access token has characters that cannot go in a header"
            }
        }
    }

    /// Without a token, a topic shorter than this could be guessed by someone scanning topics.
    public static let minimumOpenTopicLength = 20

    /// Checks every field and returns the address to post to.
    public func validated() throws(Problem) -> ValidNtfyConfig {
        let raw = server.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { throw .badServer("is empty") }
        guard !raw.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F || $0.value > 0x7E }) else {
            throw .badServer("has spaces or unusual characters")
        }
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased() else {
            throw .badServer("is not a web address")
        }
        guard let host = parts.host, !host.isEmpty else { throw .badServer("has no host") }
        guard parts.user == nil, parts.password == nil else { throw .badServer("must not contain a user name or password") }
        guard parts.query == nil, parts.fragment == nil else { throw .badServer("must not have ? or # parts") }
        switch scheme {
        case "https": break
        case "http" where Self.isLoopback(host): break
        case "http": throw .insecureServer
        default: throw .badServer("must start with https://")
        }

        guard (1...64).contains(topic.count), topic.unicodeScalars.allSatisfy(Self.isTopicCharacter) else {
            throw .badTopic
        }
        var token = self.token
        if token?.isEmpty == true { token = nil }
        if let token {
            guard (1...512).contains(token.count),
                  token.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else { throw .badToken }
        } else if topic.count < Self.minimumOpenTopicLength {
            throw .guessableTopic(minimum: Self.minimumOpenTopicLength)
        }

        var base = parts
        base.scheme = scheme
        // JSON publishing posts to the server root, so the topic stays out of the URL.
        base.path = parts.path.hasSuffix("/") ? parts.path : parts.path + "/"
        guard let url = base.url else { throw .badServer("is not a web address") }
        return ValidNtfyConfig(publishURL: url, topic: topic, token: token)
    }

    static func isTopicCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "-", "_": true
        default: false
        }
    }

    static func isLoopback(_ host: String) -> Bool {
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
    }

    /// A new random topic: "nudge-" and 26 characters from a 32-letter alphabet, 130 random bits.
    public static func randomTopic() -> String {
        var generator = SystemRandomNumberGenerator()
        return randomTopic(using: &generator)
    }

    public static func randomTopic<G: RandomNumberGenerator>(using generator: inout G) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var topic = "nudge-"
        for _ in 0..<26 {
            // 32 divides 2^64 evenly, so masking keeps every letter equally likely.
            topic.append(alphabet[Int(generator.next() & 31)])
        }
        return topic
    }

    /// The topic with most of it hidden, for menus and the doctor report. A generated topic
    /// shows its fixed "nudge-" prefix and one random character; any other shows a quarter at most.
    public var maskedTopic: String {
        let shown = topic.hasPrefix("nudge-") && topic.count >= 26 ? 7 : min(4, topic.count / 4)
        return String(topic.prefix(shown)) + "…"
    }

    // MARK: Settings file

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NudgeLamp", isDirectory: true)
            .appendingPathComponent("ntfy.json")
    }

    public static let fileSizeLimit = 16 * 1024

    public enum LoadError: Error, Equatable, CustomStringConvertible {
        case missing
        case file(SecureFileError)
        case malformed
        case invalid(Problem)
        case keychain(SecretError)

        public var description: String {
            switch self {
            case .missing: "Not set up"
            case .file(let error): error.description
            case .malformed: "Settings file is not valid JSON"
            case .invalid(let problem): problem.description
            case .keychain(let error): error.description
            }
        }
    }

    /// What the settings file may hold. Only `server` stays in it. A `topic` or `token` typed in
    /// by hand is moved into the keychain on the next load and removed from the file.
    private struct FileModel: Codable {
        var server: String?
        var topic: String?
        var token: String?
    }

    static let topicAccount = "topic"
    static let tokenAccount = "token"

    /// Loads the server from the settings file and the topic and token from `secrets`.
    /// The file must be owner-only, as ssh demands of a private key.
    public static func load(from url: URL = defaultURL, secrets: SecretStore = KeychainStore.ntfy) throws(LoadError) -> NtfyConfig {
        // The settings file marks ntfy as set up (every save writes it). Without it the keychain
        // is not touched at all, which keeps the Security framework out of memory for most users.
        guard SecureFile.exists(url) else { throw .missing }
        var model = FileModel()
        do {
            let data: Data
            do {
                data = try SecureFile.readPrivate(url, limit: fileSizeLimit)
            } catch let error as SecureFileError {
                throw .file(error)
            } catch {
                throw .malformed
            }
            guard let decoded = try? JSONDecoder().decode(FileModel.self, from: data) else { throw .malformed }
            model = decoded
        }

        do {
            // Import secrets typed into the file, then scrub them from it.
            if model.topic != nil || model.token != nil {
                if let topic = model.topic { try secrets.write(topic, for: topicAccount) }
                if let token = model.token {
                    if token.isEmpty { try secrets.delete(tokenAccount) } else { try secrets.write(token, for: tokenAccount) }
                }
                try? writeFile(FileModel(server: model.server), to: url)
            }
            guard let topic = try secrets.read(topicAccount) else { throw LoadError.missing }
            let config = NtfyConfig(
                server: model.server ?? defaultServer,
                topic: topic,
                token: try secrets.read(tokenAccount)
            )
            do {
                _ = try config.validated()
            } catch {
                throw LoadError.invalid(error)
            }
            return config
        } catch let error as LoadError {
            throw error
        } catch let error as SecretError {
            throw .keychain(error)
        } catch {
            throw .malformed
        }
    }

    /// Saves the server to the owner-only settings file and the topic and token to `secrets`.
    public func save(to url: URL = NtfyConfig.defaultURL, secrets: SecretStore = KeychainStore.ntfy) throws {
        try secrets.write(topic, for: Self.topicAccount)
        if let token, !token.isEmpty {
            try secrets.write(token, for: Self.tokenAccount)
        } else {
            try secrets.delete(Self.tokenAccount)
        }
        try Self.writeFile(FileModel(server: server), to: url)
    }

    /// Removes the settings file and the stored secrets. For uninstalling.
    public static func erase(at url: URL = defaultURL, secrets: SecretStore = KeychainStore.ntfy) {
        try? SecureFile.remove(url)
        try? secrets.delete(topicAccount)
        try? secrets.delete(tokenAccount)
    }

    private static func writeFile(_ model: FileModel, to url: URL) throws {
        try SecureFile.ensurePrivateDirectory(url.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try SecureFile.writeAtomically(encoder.encode(model), to: url)
    }
}

public struct ValidNtfyConfig: Equatable, Sendable {
    public let publishURL: URL
    public let topic: String
    public let token: String?
}

// Printing a config, by accident or in a future log line, must never reveal the topic or token.
extension NtfyConfig: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "NtfyConfig(server: \(server), topic: \(maskedTopic), token: \(token == nil ? "none" : "set"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["server": server, "topic": maskedTopic, "token": token == nil ? "none" : "set"])
    }
}

extension ValidNtfyConfig: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "ValidNtfyConfig(url: \(publishURL.absoluteString), topic: \(NtfyConfig(topic: topic).maskedTopic), token: \(token == nil ? "none" : "set"))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["url": publishURL.absoluteString, "topic": NtfyConfig(topic: topic).maskedTopic, "token": token == nil ? "none" : "set"])
    }
}

// MARK: Sending

public enum Ntfy {
    /// ntfy rejects messages over 4096 bytes. Content is kept far below it.
    public static let bodyLimit = 4096

    private struct Message: Encodable {
        var topic: String
        var title: String
        var message: String
        var priority: Int
        var tags: [String]
    }

    /// Builds the publish request. The topic, title and text travel as JSON in the body, so no
    /// value can break out into a header or the URL, whatever characters a session name holds.
    public static func request(_ config: ValidNtfyConfig, content: PushContent) -> URLRequest {
        var content = content
        content.title = PushContent.clean(content.title, limit: 250)
        content.priority = min(5, max(1, content.priority))
        var request = URLRequest(url: config.publishURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = config.token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var message = Message(topic: config.topic, title: content.title, message: content.body, priority: content.priority, tags: content.tags)
        var body = (try? encoder.encode(message)) ?? Data()
        // Session names are capped already, so this only trims pathological input.
        while body.count > bodyLimit, !message.message.isEmpty {
            message.message = String(message.message.dropLast(max(1, message.message.count / 4)))
            body = (try? encoder.encode(message)) ?? Data()
        }
        request.httpBody = body
        return request
    }

    public enum SendError: Error, Equatable, CustomStringConvertible {
        case http(Int)
        case network(URLError.Code)
        case notHTTP

        public var description: String {
            switch self {
            case .http(429): "ntfy refused: too many messages (HTTP 429)"
            case .http(401), .http(403): "ntfy refused the topic or token (HTTP \(self.status))"
            case .http(let code) where (300..<400).contains(code): "ntfy answered with a redirect (HTTP \(code)), which Nudge Lamp does not follow"
            case .http(let code): "ntfy answered HTTP \(code)"
            case .network(let code): "Could not reach the ntfy server (\(code.rawValue))"
            case .notHTTP: "Unexpected answer from the ntfy server"
            }
        }

        private var status: Int {
            if case .http(let code) = self { return code }
            return 0
        }
    }
}

/// Posts pushes over an ephemeral session: no cookies, no cache, no saved credentials, and
/// redirects are refused so a token can never be replayed to another host.
public final class NtfyClient: Sendable {
    private let configuration: @Sendable () -> URLSessionConfiguration
    /// Created on the first send, so a Mac that never pushes never loads the networking stack.
    private let session = Mutex<URLSession?>(nil)

    /// - Parameter protocolClasses: test hook for stubbing the network.
    public init(protocolClasses: [AnyClass]? = nil) {
        configuration = { Self.makeConfiguration(protocolClasses) }
    }

    /// Whether a network session exists yet. For tests.
    public var isStarted: Bool { session.withLock { $0 != nil } }

    private static func makeConfiguration(_ protocolClasses: [AnyClass]?) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        configuration.httpMaximumConnectionsPerHost = 2
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        return configuration
    }

    deinit {
        session.withLock { $0?.finishTasksAndInvalidate() }
    }

    public func send(_ request: URLRequest) async -> Result<Void, Ntfy.SendError> {
        let session = session.withLock { current -> URLSession in
            if let current { return current }
            let made = URLSession(configuration: configuration(), delegate: RefuseRedirects(), delegateQueue: nil)
            current = made
            return made
        }
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failure(.notHTTP) }
            return (200..<300).contains(http.statusCode) ? .success(()) : .failure(.http(http.statusCode))
        } catch let error as URLError {
            return .failure(.network(error.code))
        } catch {
            return .failure(.network(.unknown))
        }
    }
}

private final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
