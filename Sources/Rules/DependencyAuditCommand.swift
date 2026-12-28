import Foundation
import SwiftParser
import SwiftSyntax

/// Explicit opt-in command because cross-file results cannot use the per-file lint cache.
public enum DependencyAuditCommand {
    public static let usage = """
    Usage: my-tca-linter dependency-audit --source PATH [--source PATH ...] --test PATH [--test PATH ...] [--format text|json] [--fail-on-missing]
    Inspect current @Dependency access paths and explicitly injected values per TestStore test action.
    PATH may be a Swift source file or a directory of Swift files. Findings are advisory by default.
    --fail-on-missing returns exit 1 for missing overrides; unknown findings do not fail.
    No source or dependency values are modified.
    """

    public static func run(_ arguments: [String]) -> Int32 {
        if arguments == ["--help"] {
            print(usage)
            return 0
        }
        do {
            var sources: [String] = []
            var tests: [String] = []
            var format: String?
            var failOnMissing = false
            var args = ArraySlice(arguments)
            while let flag = args.popFirst() {
                if flag == "--fail-on-missing" {
                    guard !failOnMissing else { throw InputError.invalidArguments }
                    failOnMissing = true
                    continue
                }
                guard let path = args.popFirst(), !path.isEmpty, !path.hasPrefix("--") else { throw InputError.invalidArguments }
                switch flag {
                case "--source": if !sources.contains(path) { sources.append(path) }
                case "--test": if !tests.contains(path) { tests.append(path) }
                case "--format" where format == nil && ["text", "json"].contains(path): format = path
                default: throw InputError.invalidArguments
                }
            }
            guard !sources.isEmpty, !tests.isEmpty else { throw InputError.invalidArguments }
            let report = try DependencyAudit.inspect(sources: readFiles(sources), tests: readFiles(tests))
            if format == "json" {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
                print(String(decoding: try encoder.encode(report), as: UTF8.self))
            } else {
                for finding in report.findings {
                    let severity = finding.kind == .missingOverride ? "warning" : "note"
                    print("\(finding.path):\(finding.line):1: \(severity): [tca-dependency-audit] \(finding.message)")
                }
                print("Dependency audit: checked \(report.checked), explicitly injected \(report.overridden), missing \(report.missing), unknown \(report.unknown).")
                print("Test functions: scanned \(report.testFunctions), with identifiable actions \(report.withActionEvidence), without identifiable actions \(report.withoutActionEvidence).")
            }
            return failOnMissing && report.missing > 0 ? 1 : 0
        } catch {
            FileHandle.standardError.write(Data("dependency-audit: \(error.localizedDescription)\n\(usage)\n".utf8))
            return 2
        }
    }

    private static func readFiles(_ paths: [String]) throws -> [DependencyAuditSource] {
        var result: [DependencyAuditSource] = []
        var seen: Set<String> = []
        for path in paths {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else {
                throw InputError.unreadablePath(path)
            }
            var files: [String] = []
            if directory.boolValue {
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
                var failure = false
                guard let entries = FileManager.default.enumerator(
                    at: URL(filePath: path, directoryHint: .isDirectory),
                    includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants],
                    errorHandler: { _, _ in failure = true; return false }
                ) else { throw InputError.unreadablePath(path) }
                for case let url as URL in entries {
                    let values = try url.resourceValues(forKeys: keys)
                    if values.isSymbolicLink == true { entries.skipDescendants(); continue }
                    if values.isRegularFile == true, url.pathExtension == "swift" {
                        files.append(url.path(percentEncoded: false))
                    }
                }
                guard !failure, !files.isEmpty else { throw InputError.unreadablePath(path) }
                files.sort()
            } else {
                files = [path]
            }
            for file in files {
                let identity = URL(filePath: file).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
                if seen.insert(identity).inserted { result.append(try read(file)) }
            }
        }
        return result
    }

    private static func read(_ path: String) throws -> DependencyAuditSource {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        guard !Parser.parse(source: text).hasError else { throw InputError.invalidSwift(path) }
        return DependencyAuditSource(path: path, text: text)
    }

    private enum InputError: LocalizedError {
        case invalidArguments
        case invalidSwift(String)
        case unreadablePath(String)
        var errorDescription: String? {
            switch self {
            case .invalidArguments: "Invalid arguments."
            case let .invalidSwift(path): "Cannot parse Swift source: \(path)."
            case let .unreadablePath(path): "No readable Swift input at: \(path)."
            }
        }
    }
}
