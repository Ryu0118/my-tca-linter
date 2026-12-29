import Foundation

/// Explicit opt-in command: each invocation reads current source/test snapshots without lint caching.
public enum UseCaseTestIsolationAuditCommand {
    public static let usage = """
    Usage: my-tca-linter usecase-test-isolation-audit --source PATH [--source PATH ...] --test PATH [--test PATH ...] [--format text|json] [--fail-on-findings]
    Report direct test references to source-proven dependency-capturing UseCase singleton actors.
    PATH may be a Swift source file or a directory of Swift files. Findings are advisory by default.
    --fail-on-findings returns exit 1 for proven findings only. Unproven references do not fail.
    No files or dependency values are modified.
    """

    public static func run(
        _ arguments: [String],
        output: (String) -> Void = { print($0) },
        errorOutput: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    ) -> Int32 {
        if arguments == ["--help"] {
            output(usage)
            return 0
        }
        do {
            let options = try Options(arguments: arguments)
            let report = UseCaseTestIsolationAudit.inspect(
                sources: try DependencyAuditCommand.readFiles(options.sources),
                tests: try DependencyAuditCommand.readFiles(options.tests)
            )
            if options.format == "json" {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
                output(String(decoding: try encoder.encode(report), as: UTF8.self))
            } else {
                for finding in report.findings {
                    output("\(finding.path):\(finding.line):\(finding.column): warning: [tca-usecase-test-isolation] \(finding.message)")
                }
                output(
                    "Use case isolation audit: proven singleton types \(report.provenSingletonTypes), "
                        + "candidate references \(report.candidateReferences), findings \(report.findings.count), "
                        + "unproven references \(report.unprovenReferences)."
                )
            }
            return options.failOnFindings && !report.findings.isEmpty ? 1 : 0
        } catch {
            errorOutput("usecase-test-isolation-audit: \(error.localizedDescription)\n\(usage)")
            return 2
        }
    }

    private struct Options {
        var sources: [String] = []
        var tests: [String] = []
        var format: String?
        var failOnFindings = false

        init(arguments: [String]) throws {
            var args = ArraySlice(arguments)
            while let flag = args.popFirst() {
                if flag == "--fail-on-findings" {
                    guard !failOnFindings else { throw InputError.invalidArguments }
                    failOnFindings = true
                    continue
                }
                guard let value = args.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                    throw InputError.invalidArguments
                }
                switch flag {
                case "--source": if !sources.contains(value) { sources.append(value) }
                case "--test": if !tests.contains(value) { tests.append(value) }
                case "--format" where format == nil && ["text", "json"].contains(value): format = value
                default: throw InputError.invalidArguments
                }
            }
            guard !sources.isEmpty, !tests.isEmpty else { throw InputError.invalidArguments }
        }
    }

    private enum InputError: LocalizedError {
        case invalidArguments

        var errorDescription: String? { "Invalid arguments." }
    }
}
