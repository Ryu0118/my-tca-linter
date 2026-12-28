import Foundation
import SwiftParser
import SwiftSyntax

public enum BuildCostTimingCategory: String, Encodable, Hashable {
    case functionBody
    case expression
}

/// One measured location. Durations are maxima, not sums of nested compiler work.
public struct BuildCostAuditHotspot: Encodable {
    public let path: String
    public let line: Int
    public let column: Int
    public let category: BuildCostTimingCategory
    public let milliseconds: Double
    public let reducer: String?
    public let reduceCall: Bool
}

/// One file-local Reducer and the largest observed timing in each category.
/// Extensions in other files remain separate; overlapping timings are never summed.
public struct BuildCostReducerSummary: Encodable {
    public let path: String
    public let reducer: String
    public let observations: Int
    public let maxFunctionBodyMilliseconds: Double?
    public let maxExpressionMilliseconds: Double?
    public let maxMilliseconds: Double
}

/// Counts distinguish raw diagnostics from deduplicated, source-owned locations.
public struct BuildCostAuditReport: Encodable {
    public let thresholdMilliseconds: Double
    public let timingRecords: Int
    public let uniqueTimingRecords: Int
    public let rejectedPaths: Int
    public let matchedLocations: Int
    public let unmatchedLocations: Int
    public let unrecognizedDiagnostics: Int
    public let hotspots: [BuildCostAuditHotspot]
    public let reducerSummaries: [BuildCostReducerSummary]
    public let unmatchedAboveThreshold: [BuildCostAuditHotspot]
}

public enum BuildCostAudit {
    /// Audits compiler timing logs against the Swift source tree. No build is run.
    /// Paths in logs are absolute or relative to the explicit source root.
    public static func inspect(
        root: String,
        logs: [String],
        thresholdMilliseconds: Double = 100
    ) throws -> BuildCostAuditReport {
        guard thresholdMilliseconds.isFinite, thresholdMilliseconds >= 0 else {
            throw BuildCostAuditError.invalidThreshold
        }
        let sourceRoot = URL(fileURLWithPath: root, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        guard (try? sourceRoot.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw BuildCostAuditError.invalidRoot(root)
        }
        let parser = try TimingLogParser()
        var records: [TimingLocation: Double] = [:]
        var timingRecords = 0
        var rejectedPaths = 0
        var unrecognizedDiagnostics = 0
        // Resolve each distinct path once, even when the compiler invokes several frontends.
        var normalizedPaths: [String: String] = [:]
        var rejected: Set<String> = []
        for log in logs {
            for line in log.split(whereSeparator: \.isNewline) {
                let diagnostic = parser.cleaned(String(line))
                guard let parsed = parser.parse(diagnostic) else {
                    if parser.looksLikeTimingDiagnostic(diagnostic) { unrecognizedDiagnostics += 1 }
                    continue
                }
                timingRecords += 1
                let relative: String
                if let path = normalizedPaths[parsed.location.path] {
                    relative = path
                } else if rejected.contains(parsed.location.path) {
                    rejectedPaths += 1
                    continue
                } else if let path = ownedSourcePath(parsed.location.path, root: sourceRoot) {
                    normalizedPaths[parsed.location.path] = path
                    relative = path
                } else {
                    rejected.insert(parsed.location.path)
                    rejectedPaths += 1
                    continue
                }
                let key = TimingLocation(
                    path: relative,
                    line: parsed.location.line,
                    column: parsed.location.column,
                    category: parsed.location.category
                )
                records[key] = max(records[key] ?? 0, parsed.milliseconds)
            }
        }

        var matchedLocations = 0
        var unmatchedLocations = 0
        var hotspots: [BuildCostAuditHotspot] = []
        var unmatchedAboveThreshold: [BuildCostAuditHotspot] = []
        for (path, entries) in Dictionary(grouping: records, by: { $0.key.path }) {
            // An index is built from only the files actually named in the timing output.
            let index = SourceIndex(path: path, root: sourceRoot)
            for (location, milliseconds) in entries {
                let match = index?.match(line: location.line, column: location.column)
                let isMatched = match?.reducer != nil || match?.reduceCall == true
                if isMatched { matchedLocations += 1 } else { unmatchedLocations += 1 }
                guard milliseconds >= thresholdMilliseconds else { continue }
                let hotspot = BuildCostAuditHotspot(
                    path: location.path,
                    line: location.line,
                    column: location.column,
                    category: location.category,
                    milliseconds: milliseconds,
                    reducer: match?.reducer,
                    reduceCall: match?.reduceCall == true
                )
                if isMatched { hotspots.append(hotspot) } else { unmatchedAboveThreshold.append(hotspot) }
            }
        }
        return BuildCostAuditReport(
            thresholdMilliseconds: thresholdMilliseconds,
            timingRecords: timingRecords,
            uniqueTimingRecords: records.count,
            rejectedPaths: rejectedPaths,
            matchedLocations: matchedLocations,
            unmatchedLocations: unmatchedLocations,
            unrecognizedDiagnostics: unrecognizedDiagnostics,
            hotspots: hotspots.sorted(by: rankedBefore),
            reducerSummaries: summarizeReducers(hotspots),
            unmatchedAboveThreshold: unmatchedAboveThreshold.sorted(by: rankedBefore)
        )
    }

    private struct ReducerKey: Hashable {
        let path: String
        let name: String
    }

    private static func summarizeReducers(_ hotspots: [BuildCostAuditHotspot]) -> [BuildCostReducerSummary] {
        var groups: [ReducerKey: [BuildCostAuditHotspot]] = [:]
        for hotspot in hotspots {
            guard let reducer = hotspot.reducer else { continue }
            groups[ReducerKey(path: hotspot.path, name: reducer), default: []].append(hotspot)
        }
        return groups.map { key, locations in
            let function = locations.filter { $0.category == .functionBody }.map(\.milliseconds).max()
            let expression = locations.filter { $0.category == .expression }.map(\.milliseconds).max()
            return BuildCostReducerSummary(
                path: key.path,
                reducer: key.name,
                observations: locations.count,
                maxFunctionBodyMilliseconds: function,
                maxExpressionMilliseconds: expression,
                maxMilliseconds: max(function ?? 0, expression ?? 0)
            )
        }.sorted { left, right in
            if left.maxMilliseconds != right.maxMilliseconds { return left.maxMilliseconds > right.maxMilliseconds }
            if left.path != right.path { return left.path < right.path }
            return left.reducer < right.reducer
        }
    }

    private static func rankedBefore(_ left: BuildCostAuditHotspot, _ right: BuildCostAuditHotspot) -> Bool {
        if left.milliseconds != right.milliseconds { return left.milliseconds > right.milliseconds }
        if left.path != right.path { return left.path < right.path }
        if left.line != right.line { return left.line < right.line }
        if left.column != right.column { return left.column < right.column }
        return left.category.rawValue < right.category.rawValue
    }

    /// Reject paths that do not refer to user-authored Swift files beneath the root.
    private static func ownedSourcePath(_ path: String, root: URL) -> String? {
        guard !path.isEmpty, !path.hasPrefix("<"), !path.contains("@__swiftmacro"),
              !path.contains("\u{0}")
        else { return nil }
        let candidate = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath()
        // Check both spellings so symlinks cannot disguise build products/dependencies.
        guard let relative = relativePath(resolved, root: root),
              isUserSwiftPath(relative),
              relativePath(candidate, root: root).map(isUserSwiftPath) ?? true
        else { return nil }
        return relative
    }

    private static func relativePath(_ url: URL, root: URL) -> String? {
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : nil
    }

    private static func isUserSwiftPath(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/")
        let ignoredDirectories: Set<Substring> = [
            ".build", ".swiftpm", ".git", "build", "deriveddata", "sourcepackages",
            "checkouts", "pods", "carthage", "node_modules", "vendor", "generated",
            "generatedsources", "generated-sources", "derivedsources", "intermediates.noindex",
        ]
        guard let name = parts.last, name.hasSuffix(".swift"),
              !name.contains("@__swiftmacro"), !name.hasSuffix(".generated.swift"),
              !name.hasSuffix("+generated.swift"), !name.hasSuffix("_generated.swift"),
              name != "generated.swift",
              parts.dropLast().allSatisfy({ !ignoredDirectories.contains($0) })
        else { return false }
        return true
    }

    private struct SourceIndex {
        let file: SourceFileSyntax
        let converter: SourceLocationConverter
        let reducerContext: ReducerSyntaxContext

        init?(path: String, root: URL) {
            let url = root.appendingPathComponent(path)
            // Never read a directory, pipe, or symlink that resolves outside the root.
            guard let relative = BuildCostAudit.ownedSourcePath(url.path, root: root), relative == path,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let source = try? String(contentsOf: url, encoding: .utf8)
            else { return nil }
            let file = Parser.parse(source: source)
            guard !file.hasError else { return nil }
            self.file = file
            converter = SourceLocationConverter(fileName: path, tree: file)
            reducerContext = ReducerSyntaxContext(file: file)
        }

        func match(line: Int, column: Int) -> (reducer: String?, reduceCall: Bool)? {
            guard converter.isValid(line: line, column: column) else { return nil }
            let position = converter.position(ofLine: line, column: column)
            guard let token = file.token(at: position),
                  position >= token.positionAfterSkippingLeadingTrivia,
                  position < token.endPositionBeforeTrailingTrivia
            else { return nil }
            var current: Syntax? = Syntax(token)
            var insideReduce = false
            while let node = current {
                if let call = node.as(FunctionCallExprSyntax.self),
                   ReducerSyntaxContext.isReduceCall(call) {
                    insideReduce = true
                    break
                }
                current = node.parent
            }
            return (reducerContext.reducerName(containing: token), insideReduce)
        }
    }
}

enum BuildCostAuditError: LocalizedError {
    case invalidRoot(String)
    case invalidThreshold

    var errorDescription: String? {
        switch self {
        case let .invalidRoot(path): "Source root is not a readable directory: \(path)."
        case .invalidThreshold: "Threshold must be a finite, non-negative number."
        }
    }
}

private struct TimingLocation: Hashable {
    let path: String
    let line: Int
    let column: Int
    let category: BuildCostTimingCategory
}

private struct TimingRecord {
    let location: TimingLocation
    let milliseconds: Double
}

private struct TimingLogParser {
    let duration: NSRegularExpression
    let location: NSRegularExpression
    let spacedDebug: NSRegularExpression
    let warning: NSRegularExpression
    let escapeSequence: NSRegularExpression

    init() throws {
        // Frontend debug records are tab-delimited. The location field ends in
        // :line:column, but the filename itself can also contain numeric colons.
        duration = try NSRegularExpression(pattern: #"^\s*([0-9]+(?:\.[0-9]+)?)ms\s*$"#)
        location = try NSRegularExpression(pattern: #"^(.+):([0-9]+):([0-9]+)$"#)
        // Also accept common plain-text renderings whose tabs were replaced by
        // spaces. A known declaration description distinguishes a function-body
        // record from an expression record in this otherwise ambiguous format.
        spacedDebug = try NSRegularExpression(pattern: #"^\s*([0-9]+(?:\.[0-9]+)?)ms +(.+?)(?: +((?:(?:instance|static|class|global|local) (?:method|function)|getter|setter|initializer|deinitializer|closure|autoclosure|_modify accessor|_read accessor|subscript)\b.*))?\s*$"#)
        warning = try NSRegularExpression(pattern: #"^\s*(.+:[0-9]+:[0-9]+):\s*(?:warning|error):\s*(.+?)\s+took\s+([0-9]+(?:\.[0-9]+)?)ms\s+to\s+type-check\b.*$"#)
        escapeSequence = try NSRegularExpression(pattern: "\u{1B}\\[[0-9;]*[mK]")
    }

    func cleaned(_ line: String) -> String {
        escapeSequence.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "")
    }

    func looksLikeTimingDiagnostic(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        // Swift's diagnostic renderer repeats warning text next to the source
        // snippet (e.g. "| `- warning: ..."); it is not another measurement.
        let firstField = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace).first
        if trimmed.hasPrefix("|") || firstField.map({ $0.allSatisfy(\.isNumber) }) == true && trimmed.contains(" |") {
            return false
        }
        return firstField?.hasSuffix("ms") == true
            || (trimmed.first?.isNumber == true && trimmed.prefix(32).contains("ms"))
            || (trimmed.contains("took") && trimmed.contains("type-check"))
    }

    func parse(_ line: String) -> TimingRecord? {
        let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        if fields.count >= 2, let milliseconds = captures(duration, in: String(fields[0]))?.first {
            let category: BuildCostTimingCategory = fields.count == 3 && !fields[2].trimmingCharacters(in: .whitespaces).isEmpty
                ? .functionBody : .expression
            return record(location: String(fields[1]), category: category, duration: milliseconds)
        }
        if let parts = captures(warning, in: line), parts.count == 3 {
            let category: BuildCostTimingCategory = parts[1].hasPrefix("expression") ? .expression : .functionBody
            return record(location: parts[0], category: category, duration: parts[2])
        }
        if let parts = captures(spacedDebug, in: line), parts.count == 3 {
            let category: BuildCostTimingCategory = parts[2].isEmpty ? .expression : .functionBody
            return record(location: parts[1], category: category, duration: parts[0])
        }
        return nil
    }

    private func captures(_ regex: NSRegularExpression, in line: String) -> [String]? {
        guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (1 ..< match.numberOfRanges).map { index in
            Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }
    }

    private func record(location text: String, category: BuildCostTimingCategory, duration: String) -> TimingRecord? {
        guard let parts = captures(location, in: text), parts.count == 3,
              let line = Int(parts[1]), line > 0,
              let column = Int(parts[2]), column > 0,
              let duration = Double(duration), duration.isFinite, duration >= 0
        else { return nil }
        return TimingRecord(
            location: TimingLocation(path: parts[0], line: line, column: column, category: category),
            milliseconds: duration
        )
    }
}
