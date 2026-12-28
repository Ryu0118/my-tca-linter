import Foundation
import Rules
import Testing

@Suite("dependency-audit: command arguments and advisory exit statuses")
struct DependencyAuditCommandTests {
    private let source = #"""
        @Reducer
        struct Feature {
            @Dependency(\.remote) var client
            var body: some ReducerOf<Self> {
                Reduce { state, action in
                    switch action {
                    case .load: return .run { _ in _ = await client.first() }
                    default: return .none
                    }
                }
            }
        }
        """#

    private func withFiles(
        source: String,
        test: String,
        _ body: (URL, URL) throws -> Void
    ) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("Feature.swift")
        let testURL = directory.appendingPathComponent("Tests.swift")
        try source.write(to: sourceURL, atomically: true, encoding: .utf8)
        try test.write(to: testURL, atomically: true, encoding: .utf8)
        try body(sourceURL, testURL)
    }

    @Test("Missing injection is advisory unless --fail-on-missing is selected")
    func advisoryAndStrict() throws {
        let test = """
            @Test func directCall() async {
                let store = TestStore(initialState: Feature.State()) { Feature() }
                await store.send(.load)
            }
            """
        try withFiles(source: source, test: test) { sourceURL, testURL in
            let arguments = ["--source", sourceURL.path, "--test", testURL.path, "--format", "json"]
            #expect(DependencyAuditCommand.run(arguments) == 0)
            #expect(DependencyAuditCommand.run(arguments + ["--fail-on-missing"]) == 1)
        }
    }

    @Test("Unresolved action does not fail strict mode")
    func unknownNonFailing() throws {
        let test = """
            @Test func directCall() async {
                let store = TestStore(initialState: Feature.State()) { Feature() }
                await store.send(unknownAction)
            }
            """
        try withFiles(source: source, test: test) { sourceURL, testURL in
            #expect(DependencyAuditCommand.run([
                "--source", sourceURL.path, "--test", testURL.path,
                "--format", "json", "--fail-on-missing",
            ]) == 0)
        }
    }

    @Test("Invalid arguments and malformed Swift return input errors, not success", arguments: [
        [], ["--source"], ["--format", "yaml"], ["--fail-on-missing", "--fail-on-missing"],
    ])
    func malformedArguments(arguments: [String]) {
        #expect(DependencyAuditCommand.run(arguments) == 2)
    }

    @Test("Malformed Swift file fails input validation")
    func malformedSwift() throws {
        try withFiles(source: "struct Broken {", test: "") { sourceURL, testURL in
            #expect(DependencyAuditCommand.run(["--source", sourceURL.path, "--test", testURL.path]) == 2)
        }
    }
}
