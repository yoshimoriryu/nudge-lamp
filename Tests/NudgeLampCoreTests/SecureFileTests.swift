import Darwin
import Foundation
import Testing
@testable import NudgeLampCore

@Suite struct SecureFileTests {
    // MARK: Private folder

    @Test func createsMissingFolderOwnerOnly() throws {
        let scratch = try Scratch()
        let folder = scratch.url.appendingPathComponent("a/b/NudgeLamp", isDirectory: true)
        try SecureFile.ensurePrivateDirectory(folder)
        #expect(scratch.mode(folder) == 0o700)
    }

    @Test func tightensLooseExistingFolder() throws {
        let scratch = try Scratch()
        let folder = scratch.file("loose")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        chmod(folder.path, 0o777)
        try SecureFile.ensurePrivateDirectory(folder)
        #expect(scratch.mode(folder) == 0o700)
    }

    @Test func refusesSymlinkInPlaceOfFolder() throws {
        let scratch = try Scratch()
        let elsewhere = scratch.file("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        chmod(elsewhere.path, 0o755)
        let link = scratch.file("NudgeLamp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)

        #expect(throws: SecureFileError.wrongType(link.path)) { try SecureFile.ensurePrivateDirectory(link) }
        #expect(scratch.mode(elsewhere) == 0o755, "the link target's mode is untouched")
    }

    @Test func refusesFileInPlaceOfFolder() throws {
        let scratch = try Scratch()
        let file = scratch.file("NudgeLamp")
        try scratch.write("x", to: file)
        #expect(throws: SecureFileError.wrongType(file.path)) { try SecureFile.ensurePrivateDirectory(file) }
    }

    // MARK: touch and remove

    @Test func touchCreatesEmptyOwnerOnlyFileAndIsIdempotent() throws {
        let scratch = try Scratch()
        let file = scratch.file("present")
        try SecureFile.touch(file)
        try SecureFile.touch(file)
        #expect(scratch.mode(file) == 0o600)
        #expect(try Data(contentsOf: file).isEmpty)
    }

    @Test func touchReplacesSymlinkWithoutWritingThroughIt() throws {
        let scratch = try Scratch()
        let victim = scratch.file("victim")
        try scratch.write("keep me", to: victim, mode: 0o644)
        let file = scratch.file("present")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: victim)

        try SecureFile.touch(file)

        #expect(!scratch.isSymlink(file), "the link is replaced by a regular file")
        #expect(try String(contentsOf: victim, encoding: .utf8) == "keep me")
        #expect(scratch.mode(victim) == 0o644)
    }

    @Test func touchReplacesDanglingSymlink() throws {
        let scratch = try Scratch()
        let target = scratch.file("would-be-created")
        let file = scratch.file("present")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        try SecureFile.touch(file)
        #expect(!scratch.isSymlink(file))
        #expect(!FileManager.default.fileExists(atPath: target.path), "nothing is created at the link's target")
    }

    @Test func touchRefusesFolderAtPath() throws {
        let scratch = try Scratch()
        let file = scratch.file("present")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(throws: SecureFileError.wrongType(file.path)) { try SecureFile.touch(file) }
    }

    @Test func removeDeletesLinkNotItsTarget() throws {
        let scratch = try Scratch()
        let victim = scratch.file("victim")
        try scratch.write("keep me", to: victim)
        let file = scratch.file("present")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: victim)

        try SecureFile.remove(file)

        #expect(!SecureFile.exists(file))
        #expect(try String(contentsOf: victim, encoding: .utf8) == "keep me")
    }

    @Test func removeOfMissingFileIsFine() throws {
        let scratch = try Scratch()
        try SecureFile.remove(scratch.file("never-existed"))
    }

    @Test func removeReportsFolderInsteadOfDeletingIt() throws {
        let scratch = try Scratch()
        let folder = scratch.file("present")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(throws: SecureFileError.self) { try SecureFile.remove(folder) }
        #expect(SecureFile.exists(folder))
    }

    @Test func existsSeesDanglingLink() throws {
        let scratch = try Scratch()
        let link = scratch.file("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: scratch.file("nowhere"))
        #expect(SecureFile.exists(link))
        #expect(!SecureFile.exists(scratch.file("nothing")))
    }

    // MARK: Atomic write and private read

    @Test func writeThenReadRoundTrips() throws {
        let scratch = try Scratch()
        let file = scratch.file("ntfy.json")
        try SecureFile.writeAtomically(Data("hello".utf8), to: file)
        #expect(scratch.mode(file) == 0o600)
        #expect(try SecureFile.readPrivate(file, limit: 100) == Data("hello".utf8))
    }

    @Test func writeReplacesSymlinkAndLeavesTargetAlone() throws {
        let scratch = try Scratch()
        let victim = scratch.file("victim")
        try scratch.write("original", to: victim)
        let file = scratch.file("ntfy.json")
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: victim)

        try SecureFile.writeAtomically(Data("new".utf8), to: file)

        #expect(!scratch.isSymlink(file))
        #expect(try String(contentsOf: victim, encoding: .utf8) == "original")
        #expect(try SecureFile.readPrivate(file, limit: 100) == Data("new".utf8))
    }

    @Test func writeLeavesNoTempFilesBehind() throws {
        let scratch = try Scratch()
        for index in 0..<5 {
            try SecureFile.writeAtomically(Data("v\(index)".utf8), to: scratch.file("ntfy.json"))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: scratch.url.path)
        #expect(names == ["ntfy.json"])
    }

    @Test func writeOfEmptyDataWorks() throws {
        let scratch = try Scratch()
        let file = scratch.file("empty")
        try SecureFile.writeAtomically(Data(), to: file)
        #expect(try SecureFile.readPrivate(file, limit: 10).isEmpty)
    }

    @Test(arguments: [0o644, 0o640, 0o604, 0o660, 0o606, 0o666] as [mode_t])
    func readRefusesFilesOthersCanOpen(mode: mode_t) throws {
        let scratch = try Scratch()
        let file = scratch.file("ntfy.json")
        try scratch.write("{}", to: file, mode: mode)
        #expect(throws: SecureFileError.self) { try SecureFile.readPrivate(file, limit: 100) }
        do {
            _ = try SecureFile.readPrivate(file, limit: 100)
        } catch let error as SecureFileError {
            guard case .tooOpen = error else {
                Issue.record("expected tooOpen, got \(error)")
                return
            }
        }
    }

    @Test func readRefusesSymlinkEvenToPrivateFile() throws {
        let scratch = try Scratch()
        let real = scratch.file("real")
        try scratch.write("secret", to: real)
        let link = scratch.file("ntfy.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(throws: SecureFileError.wrongType(link.path)) { try SecureFile.readPrivate(link, limit: 100) }
    }

    @Test func readRefusesOversizedFile() throws {
        let scratch = try Scratch()
        let file = scratch.file("big")
        try scratch.write(String(repeating: "x", count: 101), to: file)
        #expect(throws: SecureFileError.tooLarge(file.path, limit: 100)) { try SecureFile.readPrivate(file, limit: 100) }
        #expect(try SecureFile.readPrivate(file, limit: 101).count == 101)
    }

    @Test func readRefusesFolderAndFifo() throws {
        let scratch = try Scratch()
        let folder = scratch.file("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        chmod(folder.path, 0o700)
        #expect(throws: SecureFileError.wrongType(folder.path)) { try SecureFile.readPrivate(folder, limit: 100) }

        // A FIFO would block a plain read forever. O_NONBLOCK plus the type check must refuse it at once.
        let fifo = scratch.file("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(throws: SecureFileError.wrongType(fifo.path)) { try SecureFile.readPrivate(fifo, limit: 100) }
    }

    @Test func errorsDescribeTheFixWithoutLeakingContents() throws {
        let scratch = try Scratch()
        let file = scratch.file("ntfy.json")
        try scratch.write("{\"topic\":\"super-secret-topic-value\"}", to: file, mode: 0o644)
        do {
            _ = try SecureFile.readPrivate(file, limit: 100)
            Issue.record("expected a failure")
        } catch {
            let text = String(describing: error)
            #expect(text.contains("chmod 600"))
            #expect(text.contains("644"))
            #expect(!text.contains("super-secret"))
        }
    }
}
