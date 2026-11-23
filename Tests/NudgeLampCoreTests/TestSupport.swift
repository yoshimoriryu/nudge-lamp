import Darwin
import Foundation
@testable import NudgeLampCore

/// A fresh folder under the system temp folder, removed when the test ends.
final class Scratch {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nudge-lamp-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    func mode(_ file: URL) -> mode_t {
        var info = stat()
        precondition(lstat(file.path, &info) == 0, "missing \(file.path)")
        return info.st_mode & 0o777
    }

    func isSymlink(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    func write(_ text: String, to file: URL, mode: mode_t = 0o600) throws {
        try Data(text.utf8).write(to: file)
        chmod(file.path, mode)
    }
}

let start = Date(timeIntervalSince1970: 1_800_000_000)

func sessionView(
    _ state: LampState,
    id: String = "s1",
    name: String? = nil,
    cwd: String = "/Users/someone/secret-client/project",
    waitingFor: String? = nil
) -> SessionView {
    let status: String = switch state {
    case .blocked: "waiting"
    case .working: "busy"
    default: "idle"
    }
    let record = SessionRecord(
        pid: 1000,
        sessionId: id,
        cwd: cwd,
        name: name ?? "session-\(id)",
        status: status,
        waitingFor: waitingFor,
        startedAt: start.timeIntervalSince1970 * 1000
    )
    return SessionView(record: record, state: state)
}
