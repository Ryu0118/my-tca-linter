import Foundation
import Rules
import Testing

@Suite("UseCase test isolation audit command")
struct UseCaseTestIsolationAuditCommandTests {
    private static let client = """
    import DependenciesMacros
    @DependencyClient
    struct ExampleUseCase {
        var fetch: @Sendable () async -> Int
    }
    """

    private static let implementation = #"""
    import Dependencies
    extension ExampleUseCase: DependencyKey {
        static let liveValue: Self = .live()

        static func live() -> Self {
            let actor = LiveActor()
            return Self(fetch: { await actor.fetch() })
        }

        private actor LiveActor {
            @Dependency(\.remote) var remote
            func fetch() async -> Int { await remote.fetch() }
        }
    }
    """#

    @Test("Help describes the opt-in command without reading files")
    func help() {
        let result = run(["--help"])
        #expect(result.status == 0)
        #expect(result.stdout.contains("usecase-test-isolation-audit"))
        #expect(result.stdout.contains("--source"))
        #expect(result.stdout.contains("--test"))
        #expect(result.stdout.contains("--fail-on-findings"))
        #expect(result.stderr.isEmpty)
    }

    @Test("Repeated file and directory inputs are deduplicated and JSON reports exact counts")
    func deduplicatesAndEncodesReport() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let client = try fixture.write("Sources/Client.swift", Self.client)
        let live = try fixture.write("Sources/Live.swift", Self.implementation)
        let test = try fixture.write("Tests/Direct reference.swift", "let subject = ExampleUseCase.liveValue")

        let args = [
            "--source", fixture.url("Sources").path,
            "--source", client,
            "--source", live,
            "--test", fixture.url("Tests").path,
            "--test", test,
            "--test", test,
            "--format", "json",
        ]
        let result = run(args)
        #expect(result.status == 0)
        #expect(result.stderr.isEmpty)
        let report = try decode(result)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 0)
        let finding = try #require(report.findings.first)
        #expect(report.findings.count == 1)
        // Darwin directory enumeration may spell /var as /private/var. Compare the
        // canonical file identity used by the audit's deduplication, not path aliases.
        let reportedFile = URL(filePath: finding.path).standardizedFileURL.resolvingSymlinksInPath()
        let expectedFile = URL(filePath: test).standardizedFileURL.resolvingSymlinksInPath()
        #expect(reportedFile.path(percentEncoded: false) == expectedFile.path(percentEncoded: false))
        #expect(finding.line == 1)
        #expect(finding.column > 0)
        #expect(finding.typeName == "ExampleUseCase")
    }

    @Test("Text warnings are actionable and only --fail-on-findings makes proven findings fail")
    func advisoryVersusEnforced() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let client = try fixture.write("Client.swift", Self.client)
        let live = try fixture.write("Live.swift", Self.implementation)
        let test = try fixture.write("Direct.swift", "let subject = ExampleUseCase.liveValue")
        let args = ["--source", client, "--source", live, "--test", test]
        let advisory = run(args)
        #expect(advisory.status == 0)
        #expect(advisory.stdout.contains("[tca-usecase-test-isolation]"))
        #expect(advisory.stdout.contains("\(test):1:"))
        #expect(advisory.stdout.contains("ExampleUseCase"))
        #expect(advisory.stdout.contains("liveValue"))
        #expect(advisory.stderr.isEmpty)

        let enforced = run(args + ["--fail-on-findings"])
        #expect(enforced.status == 1)
        #expect(enforced.stdout == advisory.stdout)
        #expect(enforced.stderr.isEmpty)
    }

    @Test("An unproven reference remains advisory even with failure enforcement")
    func unprovenDoesNotFail() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let source = try fixture.write("Source.swift", Self.client)
        let test = try fixture.write("Unknown.swift", "let subject = UnverifiedUseCase.liveValue")
        let result = run([
            "--source", source, "--test", test,
            "--format", "json", "--fail-on-findings",
        ])
        #expect(result.status == 0)
        #expect(result.stderr.isEmpty)
        let report = try decode(result)
        #expect(report.findings.isEmpty)
        #expect(report.provenSingletonTypes == 0)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
    }

    @Test("Directory scans exclude hidden files and symlinked directories")
    func ignoresHiddenAndSymlinkedDirectoryEntries() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try fixture.write("Sources/Client.swift", Self.client)
        _ = try fixture.write("Sources/Live.swift", Self.implementation)
        _ = try fixture.write("Sources/.HiddenDuplicate.swift", Self.client)
        _ = try fixture.write("Tests/Direct.swift", "let subject = ExampleUseCase.liveValue")
        _ = try fixture.write("Tests/.HiddenReference.swift", "let subject = ExampleUseCase.liveValue")
        _ = try fixture.write("Outside/Extra.swift", "let subject = ExampleUseCase.liveValue")
        try FileManager.default.createSymbolicLink(
            at: fixture.url("Tests/Linked"),
            withDestinationURL: fixture.url("Outside")
        )
        let result = run([
            "--source", fixture.url("Sources").path,
            "--test", fixture.url("Tests").path,
            "--format", "json",
        ])
        #expect(result.status == 0)
        let report = try decode(result)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 1)
        #expect(report.findings.count == 1)
    }

    @Test("Invalid arguments, missing files or syntactically malformed input exit with usage status 2")
    func invalidInput() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let source = try fixture.write("Source.swift", Self.client)
        let test = try fixture.write("Test.swift", "let subject = ExampleUseCase.liveValue")
        let malformed = try fixture.write("Malformed.swift", "struct {")
        let missing = fixture.url("Missing.swift").path
        let invalid: [[String]] = [
            [],
            ["--source"],
            ["--source", source],
            ["--test", test],
            ["--source", source, "--test", test, "--format", "yaml"],
            ["--source", source, "--test", test, "--unknown"],
            ["--source", missing, "--test", test],
            ["--source", source, "--test", missing],
            ["--source", malformed, "--test", test],
            ["--source", source, "--test", malformed],
        ]
        for args in invalid {
            let result = run(args)
            #expect(result.status == 2, "Expected invalid input: \(args)")
            #expect(!result.stderr.isEmpty, "Expected an error explanation: \(args)")
            #expect(result.stderr.lowercased().contains("usage"), "Expected command usage: \(args)")
        }
    }

    private struct Result {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private func run(_ arguments: [String]) -> Result {
        var stdout: [String] = []
        var stderr: [String] = []
        let status = UseCaseTestIsolationAuditCommand.run(
            arguments,
            output: { stdout.append($0) },
            errorOutput: { stderr.append($0) }
        )
        return Result(status: status, stdout: stdout.joined(separator: "\n"), stderr: stderr.joined(separator: "\n"))
    }

    private func decode(_ result: Result) throws -> UseCaseTestIsolationAuditReport {
        try JSONDecoder().decode(UseCaseTestIsolationAuditReport.self, from: Data(result.stdout.utf8))
    }

    private struct Fixture {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "UseCase isolation audit-\(UUID())",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func url(_ path: String) -> URL {
            root.appendingPathComponent(path)
        }

        func write(_ path: String, _ text: String) throws -> String {
            let destination = url(path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: destination, atomically: true, encoding: .utf8)
            return destination.path
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
