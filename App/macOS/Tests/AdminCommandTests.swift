import Foundation
import Testing

@Suite struct AdminCommandTests {
    /// Paths that would break a naive command line: spaces, both quote kinds, backslashes, expansion syntax, leading
    /// dashes, glob characters, non-ASCII, tabs and line breaks.
    static let hostile: [String] = [
        "/Applications/Greed copy/Contents/Resources/install-helper.sh",
        "/tmp/it's here",
        "/tmp/say \"hi\"",
        "/tmp/back\\slash\\",
        "/tmp/$(touch /tmp/greed-pwned-1)",
        "/tmp/`touch /tmp/greed-pwned-2`",
        "/tmp/a; touch /tmp/greed-pwned-3 #",
        "/tmp/a' ; touch /tmp/greed-pwned-4 ; echo '",
        "/tmp/*",
        "-n",
        "--dry-run",
        "/tmp/é ü 日本語 🦊",
        "/tmp/tab\there",
        "/tmp/line\nbreak",
        "/tmp/cr\rhere",
        "/tmp/${HOME}/$HOME/~",
        "",
        "  leading and trailing  ",
    ]

    @Test func literalEscapesBackslashAndQuote() throws {
        #expect(try AdminCommand.appleScriptLiteral("a\"b\\c") == "\"a\\\"b\\\\c\"")
        #expect(try AdminCommand.appleScriptLiteral("x\ny\tz") == "\"x\\ny\\tz\"")
    }

    @Test func controlCharactersAreRefused() {
        #expect(throws: AdminCommand.BuildError.self) { try AdminCommand.appleScriptLiteral("a\u{0}b") }
        #expect(throws: AdminCommand.BuildError.self) { try AdminCommand.appleScriptLiteral("a\u{1B}b") }
        #expect(throws: AdminCommand.BuildError.controlCharacter(argument: 2)) {
            try AdminCommand.script(executable: "/bin/sh", arguments: ["ok", "bad\u{7}"], prompt: "p")
        }
    }

    @Test func executableMustBeAbsolute() {
        #expect(throws: AdminCommand.BuildError.notAbsolute("sh")) {
            try AdminCommand.script(executable: "sh", arguments: [], prompt: "p")
        }
    }

    @Test func everyWordIsWrappedInQuotedForm() throws {
        let script = try AdminCommand.script(executable: "/bin/sh", arguments: ["/a b", "501"], prompt: "Install")
        #expect(script == "do shell script (quoted form of \"/bin/sh\") & \" \" & (quoted form of \"/a b\") & \" \" & (quoted form of \"501\") with prompt \"Install\" with administrator privileges")
        let plain = try AdminCommand.script(executable: "/bin/sh", arguments: [], prompt: "p", elevated: false)
        #expect(!plain.contains("administrator"))
    }

    @Test func elevatedScriptCompilesWithHostileArguments() async throws {
        let script = try AdminCommand.script(executable: "/bin/sh", arguments: Self.hostile, prompt: "It's \"quoted\" \\ here")
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("greed-osacompile-\(UUID().uuidString).scpt")
        defer { try? FileManager.default.removeItem(at: out) }
        // osacompile only compiles: nothing runs and no password is asked for.
        let result = try await Self.run("/usr/bin/osacompile", ["-e", script, "-o", out.path])
        #expect(result.status == 0, "osacompile said: \(result.stderr)")
    }

    /// The real round trip, minus the password: the same builder, `elevated: false`, running a program that prints its
    /// own argv as JSON. If any word were re-split, expanded or unescaped the list would differ.
    ///
    /// The program is the system perl. `/usr/bin/python3` is a stand-in that asks Xcode for the real one, and on a
    /// machine with two Xcodes and `DEVELOPER_DIR` set it failed before it printed anything.
    @Test func hostileArgumentsReachTheProgramIntact() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/perl") else { return }
        let words = Self.hostile.filter { !$0.isEmpty }
        let program = #"print JSON::PP->new->ascii->encode([map { decode("UTF-8", $_) } @ARGV])"#
        let args = ["-MJSON::PP", "-MEncode", "-e", program, "--"] + words
        let script = try AdminCommand.script(executable: "/usr/bin/perl", arguments: args, prompt: "unused", elevated: false)
        let result = try await Self.run("/usr/bin/osascript", ["-e", script])
        #expect(result.status == 0, "osascript said: \(result.stderr)")
        let decoded = try JSONDecoder().decode([String].self, from: Data(result.stdout.trimmingCharacters(in: .newlines).utf8))
        #expect(decoded == words)
        for n in 1...4 { #expect(!FileManager.default.fileExists(atPath: "/tmp/greed-pwned-\(n)")) }
    }

    @Test func shellQuotingForTheTerminalCommand() {
        #expect(AdminCommand.shellQuoted("/a b/c") == "'/a b/c'")
        #expect(AdminCommand.shellQuoted("it's") == "'it'\\''s'")
    }

    static func run(_ path: String, _ arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.standardInput = FileHandle.nullDevice
            let box = Box()
            DispatchQueue.global().async { box.out = out.fileHandleForReading.readDataToEndOfFile() }
            DispatchQueue.global().async { box.err = err.fileHandleForReading.readDataToEndOfFile() }
            process.terminationHandler = { p in
                // Both pipes close when the child exits, so the readers finish right behind it.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                    continuation.resume(returning: (p.terminationStatus, String(decoding: box.out, as: UTF8.self), String(decoding: box.err, as: UTF8.self)))
                }
            }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
    }

    private nonisolated final class Box: @unchecked Sendable {
        var out = Data()
        var err = Data()
    }
}
