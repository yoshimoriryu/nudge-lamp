import Darwin
import Foundation
import Testing
@testable import NudgeLampCore

@Suite struct ProcessEnvironmentTests {
    /// argc, executable path, padding, arguments, environment, terminating empty string.
    private func buffer(argc: Int32, path: String, args: [String], env: [String]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: argc) { Array($0) }
        bytes += Array(path.utf8) + [0, 0, 0, 0]
        for arg in args { bytes += Array(arg.utf8) + [0] }
        for entry in env { bytes += Array(entry.utf8) + [0] }
        return bytes + [0] + Array("ptr_munge=junk".utf8) + [0]
    }

    @Test func parsesEnvironmentAfterArguments() {
        let bytes = buffer(
            argc: 2, path: "/usr/local/bin/claude", args: ["claude", "--resume"],
            env: ["TERM_PROGRAM=rex", "REX_BLOCK=block:abc", "EMPTY=", "EQ=a=b"]
        )
        let env = ProcessEnvironment.parse(bytes)
        #expect(env == ["TERM_PROGRAM": "rex", "REX_BLOCK": "block:abc", "EMPTY": "", "EQ": "a=b"])
    }

    @Test func argumentsThatLookLikeVariablesAreSkipped() {
        let bytes = buffer(argc: 2, path: "/bin/env", args: ["env", "FAKE=1"], env: ["REAL=1"])
        #expect(ProcessEnvironment.parse(bytes) == ["REAL": "1"])
    }

    @Test func truncatedInputDoesNotCrash() {
        let bytes = buffer(argc: 1, path: "/bin/zsh", args: ["zsh"], env: ["A=1", "B=2"])
        for cut in 0..<bytes.count {
            _ = ProcessEnvironment.parse(bytes.prefix(cut))
        }
        #expect(ProcessEnvironment.parse([1, 2]) == nil)
        #expect(ProcessEnvironment.parse(withUnsafeBytes(of: Int32(-1)) { Array($0) } + [0]) == nil)
    }

    @Test func readsOwnEnvironment() {
        let env = ProcessEnvironment.read(pid: getpid())
        #expect(env?["PATH"] != nil)
    }

    @Test func goneProcessReadsNil() {
        #expect(ProcessEnvironment.read(pid: 999_999) == nil)
    }
}
