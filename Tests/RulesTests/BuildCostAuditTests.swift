import Foundation
import Rules
import Testing

@Suite("Compiler build-cost audit")
struct BuildCostAuditTests {
    private static let reducer = """
        @Reducer
        struct Feature {
            var body: some ReducerOf<Self> {
                Reduce { state, action in
                    state.count += 1
                    return .none
                }
            }
        }
        extension Feature {
            func helper() -> Int {
                1 + 2
            }
        }
        struct Explicit: Reducer {
            var body: some ReducerOf<Self> {
                Reduce { state, action in
                    .none
                }
            }
        }
        func outside() -> Int {
            7
        }
        func loose() {
            Reduce { _, _ in
                .none
            }
        }
        """

    @Test("Compiler warnings and frontend timing records aggregate the maximum for each location and category")
    func aggregatesMeasurements() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let relative = "Sources/Feature.swift"
        let absolute = try fixture.write(relative, Self.reducer)

        // Swift frontend separates fields with tabs; the warning's diagnostic-rendering
        // continuation is not another compiler timing record.
        let first = """
            140.25ms\t\(absolute):3:9\tgetter Example.(file).Feature._@\(absolute):3:9
            99.99ms\t\(absolute):5:13
            100.00ms\t\(absolute):4:9
            120.00ms\t\(absolute):3:9
            \(absolute):3:9: warning: getter for property 'body' took 200ms to type-check (limit: 100ms)
                |     `- warning: getter for property 'body' took 200ms to type-check (limit: 100ms)
            """
        let second = """
            160.10ms\t\(relative):3:9\tgetter Example.(file).Feature._@\(relative):3:9
            \(relative):3:9: warning: expression took 180ms to type-check (limit: 100ms)
            100.00ms\t./\(relative):4:9
            """

        let report = try BuildCostAudit.inspect(root: fixture.root.path, logs: [first, second])
        #expect(report.thresholdMilliseconds == 100)
        #expect(report.timingRecords == 8)
        #expect(report.uniqueTimingRecords == 4)
        #expect(report.matchedLocations == 4)
        #expect(report.unmatchedLocations == 0)
        #expect(report.rejectedPaths == 0)
        #expect(report.hotspots.map(\.milliseconds) == [200, 180, 100])
        #expect(report.hotspots.map(\.category) == [.functionBody, .expression, .expression])
        #expect(report.hotspots.map(\.path) == [relative, relative, relative])
        #expect(report.hotspots.map(\.line) == [3, 3, 4])
        #expect(report.hotspots.allSatisfy { $0.reducer == "Feature" })
        let summary = try #require(report.reducerSummaries.first)
        #expect(report.reducerSummaries.count == 1)
        #expect(summary.path == relative)
        #expect(summary.reducer == "Feature")
        #expect(summary.observations == 3)
        #expect(summary.maxFunctionBodyMilliseconds == 200)
        #expect(summary.maxExpressionMilliseconds == 180)
        #expect(summary.maxMilliseconds == 200)


        let atThreshold = try BuildCostAudit.inspect(
            root: fixture.root.path,
            logs: [first, second],
            thresholdMilliseconds: 180
        )
        #expect(atThreshold.hotspots.map(\.milliseconds) == [200, 180])
    }

    @Test("Map recorded locations to a reducer, including its extension, and to an enclosing Reduce call")
    func sourceContext() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let source = try fixture.write("Feature.swift", Self.reducer)
        let log = """
            210.00ms\t\(source):5:13
            201.00ms\t\(source):11:10\tinstance method Example.(file).Feature extension.helper@\(source):11:10
            190.00ms\t\(source):18:13
            170.00ms\t\(source):23:5
            160.00ms\t\(source):27:9
            """
        let report = try BuildCostAudit.inspect(root: fixture.root.path, logs: [log])
        #expect(report.hotspots.count == 4)
        #expect(report.hotspots.map(\.reducer) == ["Feature", "Feature", "Explicit", nil])
        #expect(report.hotspots.map(\.reduceCall) == [true, false, true, true])
        #expect(report.unmatchedLocations == 1)
        #expect(report.unmatchedAboveThreshold.map(\.line) == [23])
    }

    @Test("Absolute and relative paths with spaces and colons identify one source record")
    func pathsWithSpacesAndColons() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let relative = "Sources/Folder with space/Feature:10:20 Detail.swift"
        let absolute = try fixture.write(relative, Self.reducer)
        let log = """
            110.00ms\t\(absolute):5:13
            130.00ms\t\(absolute):11:10\tinstance method Example.(file).Feature extension.helper@\(absolute):11:10
            \(relative):5:13: warning: expression took 150ms to type-check (limit: 100ms)
            """
        let report = try BuildCostAudit.inspect(root: fixture.root.path, logs: [log])
        let hotspot = try #require(report.hotspots.first)
        #expect(report.timingRecords == 3)
        #expect(report.uniqueTimingRecords == 2)
        #expect(report.hotspots.count == 2)
        #expect(report.hotspots.map(\.category) == [.expression, .functionBody])
        #expect(report.hotspots.map(\.path) == [relative, relative])
        #expect(hotspot.path == relative)
        #expect(hotspot.milliseconds == 150)
        #expect(hotspot.line == 5)
        #expect(hotspot.column == 13)
    }

    @Test("Equal timings are ordered deterministically across file, line, column, category and input order")
    func stableOrdering() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let a = try fixture.write("A.swift", Self.reducer)
        let z = try fixture.write("Z.swift", Self.reducer)
        let records = [
            "160.00ms\t\(z):3:9",
            "160.00ms\t\(a):5:13",
            "160.00ms\t\(a):4:9",
            "160.00ms\t\(a):3:9\tgetter Example.(file).Feature._@\(a):3:9",
            "160.00ms\t\(a):3:9",
        ]
        let forward = try BuildCostAudit.inspect(root: fixture.root.path, logs: records)
        let reverse = try BuildCostAudit.inspect(root: fixture.root.path, logs: Array(records.reversed()))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(forward) == encoder.encode(reverse))
        #expect(forward.hotspots.map(\.path) == ["A.swift", "A.swift", "A.swift", "A.swift", "Z.swift"])
        #expect(forward.hotspots.map(\.line) == [3, 3, 4, 5, 3])
        #expect(forward.hotspots.map(\.category) == [.expression, .functionBody, .expression, .expression, .expression])
    }

    @Test("Missing files and stale line numbers are unmatched, never claimed as hotspots")
    func unmatchedLocations() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let source = try fixture.write("Feature.swift", Self.reducer)
        let log = """
            500.00ms\tMissing.swift:2:3
            400.00ms\t\(source):400:1
            105.00ms\t\(source):5:13
            550.00ms\t./Missing.swift:2:3
            """
        let report = try BuildCostAudit.inspect(root: fixture.root.path, logs: [log])
        #expect(report.timingRecords == 4)
        #expect(report.uniqueTimingRecords == 3)
        #expect(report.matchedLocations == 1)
        #expect(report.unmatchedLocations == 2)
        #expect(report.hotspots.map(\.milliseconds) == [105])
        #expect(report.hotspots.map(\.path) == ["Feature.swift"])
        #expect(report.unmatchedAboveThreshold.map(\.path) == ["Missing.swift", "Feature.swift"])
        #expect(report.unmatchedAboveThreshold.map(\.milliseconds) == [550, 400])
    }

    @Test("Path traversal, sibling paths, symlinks, generated files and expansion artifacts are not source hotspots")
    func rejectsForeignAndSyntheticLocations() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let legitimate = try fixture.write("Feature.swift", Self.reducer)
        let outside = fixture.base.appendingPathComponent("project-copy/Other.swift")
        try FileManager.default.createDirectory(at: outside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.reducer.write(to: outside, atomically: true, encoding: .utf8)
        let alias = fixture.root.appendingPathComponent("Escape.swift")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        let generated = try fixture.write(".build/checkouts/dependency/Generated.swift", Self.reducer)
        let expansion = try fixture.write("@__swiftmacro_Example7Feature.swift", Self.reducer)
        let log = """
            105.00ms\t\(legitimate):5:13
            610.00ms\t\(outside.path):5:13
            620.00ms\t../project-copy/Other.swift:5:13
            630.00ms\t\(alias.path):5:13
            640.00ms\t\(generated):5:13
            650.00ms\t\(expansion):5:13
            """
        let report = try BuildCostAudit.inspect(root: fixture.root.path, logs: [log])
        #expect(report.timingRecords == 6)
        #expect(report.rejectedPaths == 5)
        #expect(report.hotspots.map(\.path) == ["Feature.swift"])
        #expect(report.hotspots.map(\.milliseconds) == [105])
    }

    @Test("Malformed timing-like lines and ordinary build output do not invent measurements")
    func malformedDiagnostics() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let source = try fixture.write("Feature.swift", Self.reducer)
        let log = """
            SwiftCompile normal
            nonsensems\t\(source):5:13
            -140.00ms\t\(source):5:13
            140.00ms\t\(source):x:13
            \(source):5:13: warning: expression took unknownms to type-check (limit: 100ms)
            """
        let report = try BuildCostAudit.inspect(root: fixture.root.path, logs: [log])
        #expect(report.timingRecords == 0)
        #expect(report.hotspots.isEmpty)
        let empty = try BuildCostAudit.inspect(root: fixture.root.path, logs: [""])
        #expect(empty.timingRecords == 0)
        #expect(empty.hotspots.isEmpty)
    }

    @Test("Command emits JSON by default, accepts repeated logs and honors threshold")
    func cliJSON() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let source = try fixture.write("Feature.swift", Self.reducer)
        let first = try fixture.write("one.log", "110.00ms\t\(source):5:13")
        let second = try fixture.write("two.log", "170.00ms\tFeature.swift:5:13")
        let arguments = ["--root", fixture.root.path, "--log", first, "--log", second]
        let result = run(arguments)
        #expect(result.status == 0)
        #expect(result.stderr.isEmpty)
        let output = try jsonObject(result.stdout)
        #expect(output["thresholdMilliseconds"] as? Double == 100)
        #expect(output["timingRecords"] as? Int == 2)
        #expect(output["uniqueTimingRecords"] as? Int == 1)
        let hotspots = try #require(output["hotspots"] as? [[String: Any]])
        #expect(hotspots.count == 1)
        #expect(hotspots.first?["milliseconds"] as? Double == 170)
        #expect(hotspots.first?["category"] as? String == "expression")
        #expect(hotspots.first?["path"] as? String == "Feature.swift")

        let higher = run(arguments + ["--threshold-ms", "175"])
        #expect(higher.status == 0)
        let highJSON = try jsonObject(higher.stdout)
        #expect(highJSON["thresholdMilliseconds"] as? Double == 175)
        #expect((highJSON["hotspots"] as? [[String: Any]])?.isEmpty == true)
    }

    @Test("Command rejects bad options, absent root/log and unreadable input")
    func invalidCLI() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let source = try fixture.write("Feature.swift", Self.reducer)
        let log = try fixture.write("one.log", "110.00ms\t\(source):5:13")
        let args = ["--root", fixture.root.path, "--log", log]
        let invalid: [[String]] = [
            [],
            ["--root", fixture.root.path],
            ["--log", log],
            ["--root", source, "--log", log],
            ["--root", fixture.root.appendingPathComponent("missing").path, "--log", log],
            ["--root", fixture.root.path, "--log", fixture.root.appendingPathComponent("missing.log").path],
            args + ["--threshold-ms", "-1"],
            args + ["--threshold-ms", "nan"],
            args + ["--threshold-ms", "inf"],
            args + ["--threshold-ms", "not-a-number"],
            args + ["--threshold-ms"],
            args + ["--unknown"],
            args + ["--root", fixture.root.path],
        ]
        for arguments in invalid {
            let result = run(arguments)
            #expect(result.status != 0, "\(arguments)")
            #expect(!result.stderr.isEmpty, "\(arguments)")
        }
    }

    @Test("No recognized diagnostics returns a nonzero status and explains the problem on stderr")
    func noTimingCLI() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        for (index, contents) in ["", "Build succeeded\n", "SwiftCompile normal\nwarning: unrelated\n"].enumerated() {
            let path = try fixture.write("log-\(index).txt", contents)
            let result = run(["--root", fixture.root.path, "--log", path])
            #expect(result.status != 0)
            #expect(!result.stderr.isEmpty)
        }
    }

    @Test("Audit real Swift compiler timings from a standalone reducer and deduplicate a repeated log")
    func realCompilerTimingLog() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let relative = "Sources/Feature:10:20 Detail.swift"
        let source = try fixture.write(relative, """
            protocol Reducer {}
            struct Feature: Reducer {
                func calculate(_ value: Int) -> Int {
                    let doubled = value * 2
                    return doubled + 3
                }
            }
            """)
        let log = try fixture.write("compiler.log", "")

        // File output cannot deadlock when a compiler emits more than a pipe buffer.
        let output = try FileHandle(forWritingTo: URL(fileURLWithPath: log))
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        compiler.currentDirectoryURL = fixture.root
        compiler.arguments = [
            "swiftc", "-typecheck", "-swift-version", "6",
            "-module-cache-path", fixture.root.appendingPathComponent("module-cache").path,
            "-Xfrontend", "-debug-time-function-bodies",
            "-Xfrontend", "-debug-time-expression-type-checking",
            "-Xfrontend", "-warn-long-function-bodies=1",
            "-Xfrontend", "-warn-long-expression-type-checking=1",
            source,
        ]
        compiler.standardOutput = output
        compiler.standardError = output
        do {
            try compiler.run()
            compiler.waitUntilExit()
            try output.close()
        } catch {
            try? output.close()
            throw error
        }

        let compilerLog = try String(contentsOfFile: log, encoding: .utf8)
        try #require(compiler.terminationStatus == 0, "Swift compiler failed: \(compilerLog)")
        let args = ["--root", fixture.root.path, "--log", log, "--threshold-ms", "0"]
        let result = run(args)
        try #require(result.status == 0, "\(result.stderr)")
        let report = try jsonObject(result.stdout)
        let timingRecords = try #require(report["timingRecords"] as? Int)
        #expect(timingRecords > 0)
        let rows = try #require(report["hotspots"] as? [[String: Any]])
        let feature = rows.filter { $0["reducer"] as? String == "Feature" }
        #expect(feature.contains { $0["category"] as? String == "functionBody" })
        #expect(feature.contains { $0["category"] as? String == "expression" })
        #expect(feature.allSatisfy { $0["path"] as? String == relative })

        let repeated = run(args + ["--log", log])
        try #require(repeated.status == 0, "\(repeated.stderr)")
        let repeatedReport = try jsonObject(repeated.stdout)
        #expect(repeatedReport["timingRecords"] as? Int == timingRecords * 2)
        #expect(repeatedReport["uniqueTimingRecords"] as? Int == report["uniqueTimingRecords"] as? Int)
        let repeatedRows = try #require(repeatedReport["hotspots"] as? [[String: Any]])
        let expected = try JSONSerialization.data(withJSONObject: rows, options: .sortedKeys)
        let actual = try JSONSerialization.data(withJSONObject: repeatedRows, options: .sortedKeys)
        #expect(actual == expected)
    }

    private func run(_ args: [String]) -> (status: Int32, stdout: [String], stderr: [String]) {
        var stdout: [String] = []
        var stderr: [String] = []
        let status = BuildCostAuditCommand.run(args, stdout: { stdout.append($0) }, stderr: { stderr.append($0) })
        return (status, stdout, stderr)
    }

    private func jsonObject(_ chunks: [String]) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(chunks.joined(separator: "\n").utf8)) as? [String: Any])
    }

    private struct Fixture {
        let base: URL
        let root: URL

        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("Build Cost Audit-\(UUID())", isDirectory: true)
            root = base.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func write(_ path: String, _ contents: String) throws -> String {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
            return url.path
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: base)
        }
    }
}
