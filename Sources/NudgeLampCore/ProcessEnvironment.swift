import Darwin
import Foundation

/// Reads another process's environment, the way `ps -E` does. Works for processes of the same
/// user, which every Claude Code session is.
public enum ProcessEnvironment {
    /// The environment `pid` was started with, or nil when the process is gone or not readable.
    public static func read(pid: Int32) -> [String: String]? {
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var argmaxMib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&argmaxMib, 2, &argmax, &size, nil, 0) == 0, argmax > 0 else { return nil }

        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        var length = buffer.count
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buffer, &length, nil, 0) == 0 else { return nil }
        return parse(buffer[..<length])
    }

    /// Parses the KERN_PROCARGS2 layout: argc as a 32-bit integer, the executable path, NUL
    /// padding, `argc` arguments, then `NAME=value` entries up to the first empty string.
    /// Truncated input gives whatever was complete, never a crash.
    public static func parse<Bytes: Collection<UInt8>>(_ bytes: Bytes) -> [String: String]? {
        let bytes = Array(bytes)
        guard bytes.count >= 4 else { return nil }
        let argc = bytes[0..<4].withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc >= 0 else { return nil }

        var index = 4
        // Executable path.
        guard let pathEnd = bytes[index...].firstIndex(of: 0) else { return nil }
        index = pathEnd
        // Padding after the path.
        while index < bytes.count, bytes[index] == 0 { index += 1 }

        func nextString() -> String? {
            guard index < bytes.count, let end = bytes[index...].firstIndex(of: 0) else { return nil }
            let string = String(decoding: bytes[index..<end], as: UTF8.self)
            index = end + 1
            return string
        }

        for _ in 0..<argc {
            guard nextString() != nil else { return [:] }
        }

        var environment: [String: String] = [:]
        while let entry = nextString(), !entry.isEmpty {
            guard let equals = entry.firstIndex(of: "="), equals != entry.startIndex else { continue }
            let name = String(entry[..<equals])
            if environment[name] == nil {
                environment[name] = String(entry[entry.index(after: equals)...])
            }
        }
        return environment
    }
}
