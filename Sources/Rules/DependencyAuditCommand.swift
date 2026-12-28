import Foundation
import SwiftParser
import SwiftSyntax

/// Explicit opt-in command because cross-file results cannot use the per-file lint cache.
public enum DependencyAuditCommand {
    public static let usage = """
    Usage: my-tca-linter dependency-audit --before OLD.swift --after NEW.swift [--test TEST.swift ...]
    Compare direct @Dependency endpoint calls and review explicit local TestStore overrides.
    Findings are advisory. No source or dependency values are modified.
    """

    public static func run(_ arguments: [String]) -> Int32 {
        if arguments == ["--help"] {
            print(usage)
            return 0
        }
        do {
            var before: String?
            var after: String?
            var tests: [String] = []
            var args = ArraySlice(arguments)
            while let flag = args.popFirst() {
                guard let path = args.popFirst(), !path.isEmpty, !path.hasPrefix("--") else { throw InputError.invalidArguments }
                switch flag {
                case "--before" where before == nil: before = path
                case "--after" where after == nil: after = path
                case "--test": if !tests.contains(path) { tests.append(path) }
                default: throw InputError.invalidArguments
                }
            }
            guard let before, let after else { throw InputError.invalidArguments }
            let findings = try DependencyAudit.compare(
                before: read(before), after: read(after), tests: tests.map(read)
            )
            for finding in findings {
                print("\(finding.path):\(finding.line):1: warning: [tca-dependency-audit] \(finding.message)")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("dependency-audit: \(error.localizedDescription)\n\(usage)\n".utf8))
            return 2
        }
    }

    private static func read(_ path: String) throws -> DependencyAuditSource {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        guard !Parser.parse(source: text).hasError else { throw InputError.invalidSwift(path) }
        return DependencyAuditSource(path: path, text: text)
    }

    private enum InputError: LocalizedError {
        case invalidArguments
        case invalidSwift(String)
        var errorDescription: String? {
            switch self {
            case .invalidArguments: "Invalid arguments."
            case let .invalidSwift(path): "Cannot parse Swift source: \(path)."
            }
        }
    }
}
