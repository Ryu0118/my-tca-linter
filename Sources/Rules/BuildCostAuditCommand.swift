import Foundation

/// Opt-in, read-only reporting based on previous compiler timing output.
public enum BuildCostAuditCommand {
    public static let usage = """
    Usage: my-tca-linter build-cost-audit --root PATH --log PATH [--log PATH ...] [--threshold-ms NUMBER]
    Report compiler type-check timing hotspots in TCA Reducers and Reduce calls as JSON.
    Generate text logs with -debug-time-function-bodies, -debug-time-expression-type-checking,
    -warn-long-function-bodies or -warn-long-expression-type-checking using the Swift frontend.
    Source paths must be absolute or relative to the source root. The threshold defaults to 100 ms.
    Repeated timings at the same location and category are represented by their maximum.
    Function-body and expression timings overlap and must not be summed.
    This command does not build or change any source files.
    """

    public static func run(
        _ arguments: [String],
        stdout: (String) -> Void = { print($0) },
        stderr: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    ) -> Int32 {
        if arguments == ["--help"] {
            stdout(usage)
            return 0
        }
        do {
            var root: String?
            var logPaths: [String] = []
            var threshold: Double?
            var args = ArraySlice(arguments)
            while let flag = args.popFirst() {
                guard let value = args.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                    throw InputError.invalidArguments
                }
                switch flag {
                case "--root" where root == nil: root = value
                case "--log": logPaths.append(value)
                case "--threshold-ms" where threshold == nil:
                    guard let milliseconds = Double(value), milliseconds.isFinite, milliseconds >= 0 else {
                        throw BuildCostAuditError.invalidThreshold
                    }
                    threshold = milliseconds
                default: throw InputError.invalidArguments
                }
            }
            guard let root, !logPaths.isEmpty else { throw InputError.invalidArguments }
            let logs = try logPaths.map { path in
                let url = URL(fileURLWithPath: path)
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let content = try? String(contentsOf: url, encoding: .utf8)
                else { throw InputError.unreadableLog(path) }
                return content
            }
            let report = try BuildCostAudit.inspect(root: root, logs: logs, thresholdMilliseconds: threshold ?? 100)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            stdout(String(decoding: try encoder.encode(report), as: UTF8.self))
            if report.unrecognizedDiagnostics > 0 {
                stderr("build-cost-audit: warning: \(report.unrecognizedDiagnostics) unrecognized timing diagnostics.")
            }
            if report.rejectedPaths > 0 {
                stderr("build-cost-audit: warning: \(report.rejectedPaths) timing records refer to rejected source paths.")
            }
            if report.unmatchedLocations > 0 {
                stderr("build-cost-audit: warning: \(report.unmatchedLocations) unique timing locations could not be attributed to a Reducer or Reduce call.")
            }
            if report.timingRecords == 0 {
                stderr("build-cost-audit: No recognized timing records. Supply compiler timing output from the Swift frontend.")
                return 2
            }
            if report.matchedLocations == 0 {
                stderr("build-cost-audit: warning: No timing locations matched a Reducer or Reduce call in the supplied source root.")
            }
            return 0
        } catch {
            stderr("build-cost-audit: \(error.localizedDescription)\n\(usage)")
            return 2
        }
    }

    private enum InputError: LocalizedError {
        case invalidArguments
        case unreadableLog(String)

        var errorDescription: String? {
            switch self {
            case .invalidArguments: "Invalid arguments."
            case let .unreadableLog(path): "Cannot read UTF-8 compiler timing log: \(path)."
            }
        }
    }
}
