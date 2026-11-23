import Darwin
import Foundation

public enum SecureFileError: Error, Equatable, CustomStringConvertible {
    /// Something other than a regular file (or directory, for `ensurePrivateDirectory`) sits at the path,
    /// for example a symbolic link someone put there.
    case wrongType(String)
    /// The path belongs to another user.
    case notOwned(String)
    /// Other users may read or write the file. Mirrors how ssh refuses a private key with loose permissions.
    case tooOpen(String, mode: mode_t)
    case tooLarge(String, limit: Int)
    case system(String, errno: Int32)

    public var description: String {
        switch self {
        case .wrongType(let path): "\(path) is not a regular file or folder"
        case .notOwned(let path): "\(path) belongs to another user"
        case .tooOpen(let path, let mode): "\(path) is readable by others (mode \(String(mode & 0o777, radix: 8))). Run: chmod 600 \"\(path)\""
        case .tooLarge(let path, let limit): "\(path) is larger than \(limit) bytes"
        case .system(let path, let code): "\(path): \(String(cString: strerror(code)))"
        }
    }
}

/// File operations for the few files Nudge Lamp writes: the presence marker and the ntfy settings.
///
/// Every call refuses to follow a symbolic link in the last path component, so nobody can point
/// one of these paths at another file and have Nudge Lamp overwrite, truncate or delete it.
public enum SecureFile {
    /// Creates `url` as a folder only its owner can open, or checks and tightens an existing one.
    public static func ensurePrivateDirectory(_ url: URL) throws {
        let path = url.path
        if mkdir(path, 0o700) != 0 {
            switch errno {
            case EEXIST:
                break
            case ENOENT:
                // Parents may be shared folders, so they keep the default mode. Only the last one is private.
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                if mkdir(path, 0o700) != 0 && errno != EEXIST { throw SecureFileError.system(path, errno: errno) }
            case let code:
                throw SecureFileError.system(path, errno: code)
            }
        }
        // Check and tighten through one descriptor, so the folder cannot be swapped for a link
        // between the check and the chmod.
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw errno == ELOOP || errno == ENOTDIR ? SecureFileError.wrongType(path) : SecureFileError.system(path, errno: errno)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw SecureFileError.system(path, errno: errno) }
        guard info.st_uid == getuid() else { throw SecureFileError.notOwned(path) }
        if info.st_mode & 0o077 != 0, fchmod(fd, 0o700) != 0 {
            throw SecureFileError.system(path, errno: errno)
        }
    }

    /// Whether anything exists at the path, without following a link there.
    public static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Makes sure an empty, owner-only regular file exists at `url`. Its folder must exist already.
    /// A symbolic link or other odd file at the path is removed first, never written through.
    public static func touch(_ url: URL) throws {
        let path = url.path
        var info = stat()
        if lstat(path, &info) == 0 {
            if info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() { return }
            guard info.st_mode & S_IFMT != S_IFDIR else { throw SecureFileError.wrongType(path) }
            try remove(url)
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SecureFileError.system(path, errno: errno) }
        close(fd)
    }

    /// A regular file owned by this user, without following a link at the path.
    public static func isOwnedRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }

    /// Puts `data` at `url` atomically and owner-only. A link at the path is replaced, never
    /// followed. A folder at the path is refused.
    public static func replace(_ url: URL, with data: Data) throws {
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
            throw SecureFileError.wrongType(url.path)
        }
        try writeAtomically(data, to: url)
    }

    /// Deletes the file or link at `url`. Missing is fine. A folder is left alone and reported.
    public static func remove(_ url: URL) throws {
        let path = url.path
        if unlink(path) != 0 && errno != ENOENT {
            throw SecureFileError.system(path, errno: errno)
        }
    }

    /// Writes `data` to a temporary owner-only file and renames it into place, so readers never
    /// see half a file. Renaming replaces a link at the path instead of writing through it.
    /// - Parameter mode: the new file's permissions; owner-only unless a caller keeps an existing file's mode.
    public static func writeAtomically(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SecureFileError.system(temp.path, errno: errno) }
        var failure: Int32?
        // Set after creating, so the umask cannot change it and the file is never briefly wider.
        if mode != 0o600, fchmod(fd, mode & 0o777) != 0 { failure = errno }
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                offset += written
            }
        }
        if failure == nil && fsync(fd) != 0 { failure = errno }
        close(fd)
        if failure == nil && rename(temp.path, url.path) != 0 { failure = errno }
        if let failure {
            unlink(temp.path)
            throw SecureFileError.system(url.path, errno: failure)
        }
        // Make the rename itself durable across a power cut.
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if folder >= 0 {
            fsync(folder)
            close(folder)
        }
    }

    /// Reads a small private file. Refuses links, other users' files, files others can read or
    /// write, and anything over `limit` bytes.
    public static func readPrivate(_ url: URL, limit: Int) throws -> Data {
        try load(url, limit: limit, privateOnly: true)
    }

    /// Reads a small regular file that someone else may own or link to, such as a settings file.
    /// Never blocks on a FIFO or device.
    public static func readRegular(_ url: URL, limit: Int) throws -> Data {
        try load(url, limit: limit, privateOnly: false)
    }

    private static func load(_ url: URL, limit: Int, privateOnly: Bool) throws -> Data {
        let path = url.path
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | (privateOnly ? O_NOFOLLOW : 0))
        guard fd >= 0 else {
            // O_NOFOLLOW on a link fails with ELOOP.
            throw errno == ELOOP ? SecureFileError.wrongType(path) : SecureFileError.system(path, errno: errno)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw SecureFileError.system(path, errno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw SecureFileError.wrongType(path) }
        if privateOnly {
            guard info.st_uid == getuid() else { throw SecureFileError.notOwned(path) }
            guard info.st_mode & 0o077 == 0 else { throw SecureFileError.tooOpen(path, mode: info.st_mode) }
        }
        guard info.st_size <= limit else { throw SecureFileError.tooLarge(path, limit: limit) }

        var data = Data(count: Int(info.st_size))
        var total = 0
        var failure: Int32?
        data.withUnsafeMutableBytes { buffer in
            while total < buffer.count {
                let count = read(fd, buffer.baseAddress! + total, buffer.count - total)
                if count < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    return
                }
                if count == 0 { break }
                total += count
            }
        }
        if let failure { throw SecureFileError.system(path, errno: failure) }
        return data.prefix(total)
    }
}
