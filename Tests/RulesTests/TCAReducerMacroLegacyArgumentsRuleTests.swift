@testable import Rules
import SwiftASTLint
import SwiftASTLintTestSupport
import Testing

@Suite("tca-reducer-macro-legacy-arguments: detects obsolete state and action configuration on the Reducer macro")
struct TCAReducerMacroLegacyArgumentsRuleTests {
    private let rule = tcaReducerMacroLegacyArgumentsRule

    @Test("Legacy state/action configuration emits a warning per macro", arguments: [
        "@Reducer(state: .equatable)",
        "@Reducer(action: .sendable)",
        "@Reducer(state: .equatable, action: .sendable)",
        "@Reducer(action: .sendable, state: .equatable)",
        "@ComposableArchitecture.Reducer(state: .equatable)",
        "@ComposableArchitecture.Reducer(action: .sendable)"
    ])
    func legacyArguments(_ attribute: String) throws {
        let source = "import ComposableArchitecture\n\(attribute)\nenum Destination {}"
        let diagnostics = rule.lint(source: source)
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostics.count == 1)
        #expect(diagnostic.severity == .warning)
    }

    @Test("Macro arguments must be actual labels on the recognized macro", arguments: [
        "@Reducer",
        "@Reducer()",
        "@ComposableArchitecture.Reducer",
        "@Other.Reducer(state: .equatable)",
        "@OtherMacro(state: .equatable)",
        "@Reducer(configuration: \"state: .equatable, action: .sendable\")",
        "@Reducer(/* state: .equatable, action: .sendable */)",
        "@Reducer(configuration: makeOptions(state: .equatable))"
    ])
    func unrelatedAndNestedLabels(_ attribute: String) {
        let source = "import ComposableArchitecture\n\(attribute)\nenum Destination {}"
        #expect(rule.lint(source: source).isEmpty)
    }

    @Test("A bare macro with no TCA import is not proven to be ComposableArchitecture")
    func unimportedBareMacro() {
        #expect(rule.lint(source: "@Reducer(state: .equatable) enum Destination {}").isEmpty)
    }

    @Test("A shadowing local macro is not the ComposableArchitecture macro")
    func unrelatedReducerMacro() {
        let source = """
        import ComposableArchitecture
        @attached(member)
        macro Reducer(state: String) = #externalMacro(module: "ExampleMacros", type: "ExampleReducer")
        @Reducer(state: "own macro") enum Helper {}
        @ComposableArchitecture.Reducer(state: .equatable) enum Destination {}
        """
        #expect(rule.lint(source: source).count == 1)
    }

    @Test("Comments and strings never produce diagnostics, but separate real attributes do")
    func scopeAndCommentReset() {
        let source = """
        import ComposableArchitecture
        // @Reducer(state: .equatable)
        let example = "@Reducer(action: .sendable)"
        @Reducer(state: .equatable) enum First {}
        @Reducer enum Second {}
        @Reducer(action: .sendable) enum Third {}
        """
        #expect(rule.lint(source: source).count == 2)
    }

    @Test("Empty and single-line files behave consistently", arguments: [
        ("", 0),
        ("import ComposableArchitecture; @Reducer(state: .equatable) enum Destination {}", 1),
        ("import ComposableArchitecture; @Reducer enum Destination {}", 0)
    ])
    func edgeCases(_ source: String, count: Int) {
        #expect(rule.lint(source: source).count == count)
    }

    @Test("Severity override applies and message tells what to replace")
    func messageAndSeverity() throws {
        let source = """
        import ComposableArchitecture
        @Reducer(state: .equatable, action: .sendable)
        enum Destination {}
        """
        let diagnostics = rule.lint(source: source, argsYAML: "severity: error\n")
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostics.count == 1)
        #expect(diagnostic.severity == .error)
        #expect(diagnostic.message.contains("state:"))
        #expect(diagnostic.message.contains("action:"))
        #expect(diagnostic.message.lowercased().contains("extension"))
    }

    @Test("Changing conformances automatically is not offered")
    func noAutofix() {
        let result = rule.lintAndFix(source: "import ComposableArchitecture\n@Reducer(state: .equatable) enum Destination {}")
        #expect(result.diagnostics.count == 1)
        #expect(result.fixedSource == nil)
    }
}
