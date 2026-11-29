import Darwin
import Foundation

/// Edits Claude Code's settings.json the way a careful person would: it inserts or removes
/// single lines of text and leaves every other byte alone, so key order, spacing and comments
/// in values stay exactly as they were. Every edit is checked by parsing the file before and
/// after and comparing the results, so an edit can never change anything it was not meant to.
public enum SettingsEditor {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notAnObject
        case invalidJSON
        case envIsNotAnObject
        case verifyFailed
        case changedWhileEditing
        case file(SecureFileError)

        public var description: String {
            switch self {
            case .notAnObject: "settings.json is not a JSON object"
            case .invalidJSON: "settings.json is not valid JSON, so it was left alone"
            case .envIsNotAnObject: "\"env\" in settings.json is not an object, so it was left alone"
            case .verifyFailed: "The edit would have changed more than intended, so it was not saved"
            case .changedWhileEditing: "settings.json changed while it was being edited. Try again"
            case .file(let error): error.description
            }
        }
    }

    /// What Nudge Lamp may set.
    public struct Change: Equatable, Sendable {
        /// Keys to set inside the top-level "env" object.
        public var env: [String: String]
        /// Top-level true/false settings, such as "inputNeededNotifEnabled".
        public var flags: [String: Bool]

        public init(env: [String: String] = [:], flags: [String: Bool] = [:]) {
            self.env = env
            self.flags = flags
        }
    }

    /// The `/config` switch "Push when actions required" is saved as this key.
    public static let pushWhenActionsRequired = "inputNeededNotifEnabled"

    // MARK: Text edits

    /// Returns `text` with `change` applied, or throws without touching anything.
    public static func applying(_ change: Change, to text: String) throws(Failure) -> String {
        let before = try parse(text)
        var result = text
        for (key, value) in change.flags.sorted(by: { $0.key < $1.key }) {
            result = try setTopLevel(key, literal: value ? "true" : "false", in: result)
        }
        for (key, value) in change.env.sorted(by: { $0.key < $1.key }) {
            result = try setEnv(key, value: value, in: result)
        }
        // Verify: the result must equal the original with exactly these changes.
        var expected = before
        for (key, value) in change.flags { expected[key] = value }
        if !change.env.isEmpty {
            var env = expected["env"] as? [String: Any] ?? [:]
            for (key, value) in change.env { env[key] = value }
            expected["env"] = env
        }
        try verify(result, equals: expected)
        return result
    }

    /// Returns `text` without the given env keys and top-level keys. An "env" left empty is
    /// removed too. Keys that are not there are ignored.
    public static func removing(envKeys: [String], flags: [String], from text: String) throws(Failure) -> String {
        let before = try parse(text)
        var result = text
        for key in flags { result = try removeTopLevel(key, from: result) }
        for key in envKeys { result = try removeEnv(key, from: result) }
        if let root = try? scan(result), let env = root.member("env"), env.isObject,
           let inner = try? scanObject(result, at: env.valueStart), inner.members.isEmpty {
            result = try removeTopLevel("env", from: result)
        }

        var expected = before
        for key in flags { expected[key] = nil }
        if var env = expected["env"] as? [String: Any] {
            for key in envKeys { env[key] = nil }
            expected["env"] = env.isEmpty ? nil : env
        }
        try verify(result, equals: expected)
        return result
    }

    /// The safety net under every edit: the edited text must parse to exactly `expected`.
    static func verify(_ result: String, equals expected: [String: Any]) throws(Failure) {
        guard NSDictionary(dictionary: try parse(result)).isEqual(to: expected) else { throw .verifyFailed }
    }

    private static func parse(_ text: String) throws(Failure) -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { throw .invalidJSON }
        guard let root = object as? [String: Any] else { throw .notAnObject }
        return root
    }

    private static func setTopLevel(_ key: String, literal: String, in text: String) throws(Failure) -> String {
        let root = try scan(text)
        if let member = root.member(key) {
            return replace(member.valueStart..<member.valueEnd, in: text, with: literal)
        }
        return insert(member: "\(encode(key)): \(literal)", into: root, of: text, indent: indentUnit(text, root))
    }

    private static func setEnv(_ key: String, value: String, in text: String) throws(Failure) -> String {
        let root = try scan(text)
        let unit = indentUnit(text, root)
        guard let env = root.member("env") else {
            let block = "\(encode("env")): {\n\(unit)\(unit)\(encode(key)): \(encode(value))\n\(unit)}"
            return insert(member: block, into: root, of: text, indent: unit)
        }
        guard env.isObject else { throw .envIsNotAnObject }
        let inner = try scanObject(text, at: env.valueStart)
        if let existing = inner.member(key) {
            return replace(existing.valueStart..<existing.valueEnd, in: text, with: encode(value))
        }
        return insert(member: "\(encode(key)): \(encode(value))", into: inner, of: text, indent: unit + unit, closingIndent: unit)
    }

    private static func removeTopLevel(_ key: String, from text: String) throws(Failure) -> String {
        let root = try scan(text)
        return remove(key, from: root, in: text)
    }

    private static func removeEnv(_ key: String, from text: String) throws(Failure) -> String {
        let root = try scan(text)
        guard let env = root.member("env") else { return text }
        guard env.isObject else { throw .envIsNotAnObject }
        return remove(key, from: try scanObject(text, at: env.valueStart), in: text)
    }

    // MARK: Primitive edits on UTF-8 offsets

    private static func replace(_ range: Range<Int>, in text: String, with new: String) -> String {
        var bytes = Array(text.utf8)
        bytes.replaceSubrange(range, with: Array(new.utf8))
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Inserts a member as the object's first entry, on its own line.
    private static func insert(member: String, into object: ObjectScan, of text: String, indent: String, closingIndent: String = "") -> String {
        let after = object.open + 1
        if object.members.isEmpty {
            return replace(after..<object.close, in: text, with: "\n\(indent)\(member)\n\(closingIndent)")
        }
        return replace(after..<after, in: text, with: "\n\(indent)\(member),")
    }

    /// Removes a member and exactly one adjoining comma, keeping the neighbours' layout.
    private static func remove(_ key: String, from object: ObjectScan, in text: String) -> String {
        guard let index = object.members.firstIndex(where: { $0.key == key }) else { return text }
        let members = object.members
        let range: Range<Int>
        if members.count == 1 {
            range = (object.open + 1)..<object.close
        } else if index < members.count - 1 {
            // From this key to the next key: takes the value, its comma and the line break.
            range = members[index].keyStart..<members[index + 1].keyStart
        } else {
            // Last member: from the end of the previous value, taking the comma before it.
            range = members[index - 1].valueEnd..<members[index].valueEnd
        }
        return replace(range, in: text, with: "")
    }

    private static func encode(_ string: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(string)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    /// The indentation of the first top-level key, or two spaces.
    private static func indentUnit(_ text: String, _ root: ObjectScan) -> String {
        guard let first = root.members.first else { return "  " }
        let bytes = Array(text.utf8)
        var start = first.keyStart
        while start > 0, bytes[start - 1] == 0x20 || bytes[start - 1] == 0x09 { start -= 1 }
        let indent = String(decoding: bytes[start..<first.keyStart], as: UTF8.self)
        return start > 0 && bytes[start - 1] == 0x0A && !indent.isEmpty ? indent : "  "
    }

    // MARK: A small scanner for object members

    struct Member {
        var key: String
        var keyStart: Int
        var valueStart: Int
        var valueEnd: Int
        var isObject: Bool
    }

    struct ObjectScan {
        var open: Int
        var close: Int
        var members: [Member]
        func member(_ key: String) -> Member? { members.last { $0.key == key } }
    }

    static func scan(_ text: String) throws(Failure) -> ObjectScan {
        let bytes = Array(text.utf8)
        let index = skipSpace(bytes, 0)
        guard index < bytes.count, bytes[index] == UInt8(ascii: "{") else { throw .notAnObject }
        return try scanObject(text, at: index)
    }

    static func scanObject(_ text: String, at open: Int) throws(Failure) -> ObjectScan {
        let bytes = Array(text.utf8)
        guard open < bytes.count, bytes[open] == UInt8(ascii: "{") else { throw .invalidJSON }
        var members: [Member] = []
        var index = skipSpace(bytes, open + 1)
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
            return ObjectScan(open: open, close: index, members: [])
        }
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "\"") else { throw .invalidJSON }
            let keyStart = index
            let keyEnd = try endOfString(bytes, index)
            let keyData = Data(bytes[keyStart..<keyEnd])
            guard let key = try? JSONDecoder().decode(String.self, from: keyData) else { throw .invalidJSON }
            index = skipSpace(bytes, keyEnd)
            guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw .invalidJSON }
            let valueStart = skipSpace(bytes, index + 1)
            let valueEnd = try endOfValue(bytes, valueStart)
            members.append(Member(key: key, keyStart: keyStart, valueStart: valueStart, valueEnd: valueEnd,
                                  isObject: bytes[valueStart] == UInt8(ascii: "{")))
            index = skipSpace(bytes, valueEnd)
            guard index < bytes.count else { throw .invalidJSON }
            if bytes[index] == UInt8(ascii: ",") {
                index = skipSpace(bytes, index + 1)
            } else if bytes[index] == UInt8(ascii: "}") {
                return ObjectScan(open: open, close: index, members: members)
            } else {
                throw .invalidJSON
            }
        }
        throw .invalidJSON
    }

    private static func skipSpace(_ bytes: [UInt8], _ start: Int) -> Int {
        var index = start
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        return index
    }

    /// The offset just past the closing quote of the string starting at `start`.
    private static func endOfString(_ bytes: [UInt8], _ start: Int) throws(Failure) -> Int {
        var index = start + 1
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\\"): index += 2
            case UInt8(ascii: "\""): return index + 1
            default: index += 1
            }
        }
        throw .invalidJSON
    }

    /// The offset just past the value starting at `start`.
    private static func endOfValue(_ bytes: [UInt8], _ start: Int) throws(Failure) -> Int {
        guard start < bytes.count else { throw .invalidJSON }
        switch bytes[start] {
        case UInt8(ascii: "\""):
            return try endOfString(bytes, start)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            var index = start
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\""):
                    index = try endOfString(bytes, index)
                    continue
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    if depth == 0 { return index + 1 }
                default:
                    break
                }
                index += 1
            }
            throw .invalidJSON
        default:
            var index = start
            while index < bytes.count, ![UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                index += 1
            }
            guard index > start else { throw .invalidJSON }
            return index
        }
    }

    // MARK: The file

    /// Applies an edit to the settings file. A link (for example into a dotfiles repo) is
    /// followed and the real file is edited, so the link survives. The original is kept next
    /// to it as `<name>.nudgelamp-backup`, and the file keeps its permissions.
    ///
    /// - Returns: the backup's location, or nil when the file did not exist before.
    @discardableResult
    public static func edit(
        _ url: URL = ClaudeSettings.userSettingsURL,
        _ transform: (String) throws(Failure) -> String
    ) throws(Failure) -> URL? {
        let real = url.resolvingSymlinksInPath()
        let exists = SecureFile.exists(real)
        let original: Data
        // A new file is owner-only: settings.json often ends up holding tokens under "env".
        // An existing file keeps whatever mode it had.
        var mode: mode_t = 0o600
        if exists {
            do {
                original = try SecureFile.readRegular(real, limit: 1 << 20)
            } catch let error as SecureFileError {
                throw .file(error)
            } catch {
                throw .invalidJSON
            }
            var info = stat()
            if lstat(real.path, &info) == 0 {
                guard info.st_uid == getuid() else { throw .file(.notOwned(real.path)) }
                mode = info.st_mode & 0o777
            }
        } else {
            original = Data("{}\n".utf8)
            do {
                try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch {
                throw .file(.system(real.deletingLastPathComponent().path, errno: EIO))
            }
        }
        guard let text = String(data: original, encoding: .utf8) else { throw .invalidJSON }
        let updated = try transform(text)
        guard updated != text else { return nil }

        let backup = real.deletingLastPathComponent().appendingPathComponent(real.lastPathComponent + ".nudgelamp-backup")
        do {
            if exists { try SecureFile.writeAtomically(original, to: backup, mode: mode) }
            // Claude Code may save the file at the same moment (for example from /config).
            // If it changed since it was read, give up rather than overwrite that save.
            if exists, (try? SecureFile.readRegular(real, limit: 1 << 20)) != original { throw Failure.changedWhileEditing }
            try SecureFile.writeAtomically(Data(updated.utf8), to: real, mode: mode)
        } catch let error as Failure {
            throw error
        } catch let error as SecureFileError {
            throw .file(error)
        } catch {
            throw .file(.system(real.path, errno: EIO))
        }
        return exists ? backup : nil
    }
}
