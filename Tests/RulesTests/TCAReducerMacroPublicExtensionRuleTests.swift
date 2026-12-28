@testable import Rules
import SwiftASTLint
import SwiftASTLintTestSupport
import Testing

@Suite("tca-reducer-macro-public-extension: requires explicit visibility on Reducer enums declared in public extensions")
struct TCAReducerMacroPublicExtensionRuleTests {
    private let rule = tcaReducerMacroPublicExtensionRule

    @Test("Implicit access in a public extension is an error", arguments: [
        "@Reducer enum Destination {}",
        "@ComposableArchitecture.Reducer enum Destination {}",
        "@Reducer(state: .equatable) enum Destination {}"
    ])
    func implicitAccess(_ declaration: String) throws {
        let diagnostics = rule.lint(source: publicExtension(declaration))
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostics.count == 1)
        #expect(diagnostic.severity == .error)
    }

    @Test("An explicit access level, another declaration kind or nested type does not match", arguments: [
        "@Reducer public enum Destination {}",
        "@Reducer package enum Destination {}",
        "@Reducer internal enum Destination {}",
        "@Reducer fileprivate enum Destination {}",
        "@Reducer private enum Destination {}",
        "@Reducer struct Destination {}",
        "@Reducer class Destination {}",
        "enum Destination {}",
        "@Other.Reducer enum Destination {}",
        "struct Wrapper { @Reducer enum Destination {} }",
        "func make() { @Reducer enum Destination {} }",
        "// @Reducer enum Destination {}"
    ])
    func safeDeclarations(_ declaration: String) {
        #expect(rule.lint(source: publicExtension(declaration)).isEmpty)
    }

    @Test("Nonpublic extensions and ordinary public types are not the implicit-access macro problem", arguments: [
        "extension Parent { @Reducer enum Destination {} }",
        "internal extension Parent { @Reducer enum Destination {} }",
        "package extension Parent { @Reducer enum Destination {} }",
        "fileprivate extension Parent { @Reducer enum Destination {} }",
        "private extension Parent { @Reducer enum Destination {} }",
        "public struct Parent { @Reducer enum Destination {} }",
        "@Reducer enum Destination {}"
    ])
    func otherAccessContexts(_ declaration: String) {
        #expect(rule.lint(source: "import ComposableArchitecture\n" + declaration).isEmpty)
    }

    @Test("A bare macro with no TCA import is not proven to be ComposableArchitecture")
    func unimportedBareMacro() {
        let source = "public extension Parent { @Reducer enum Destination {} }"
        #expect(rule.lint(source: source).isEmpty)
    }

    @Test("Unrelated custom Reducer macro is ignored while qualified TCA use still warns")
    func localMacroShadow() {
        let source = """
        import ComposableArchitecture
        @attached(member)
        macro Reducer() = #externalMacro(module: "ExampleMacros", type: "ExampleReducer")
        public struct Parent {}
        public extension Parent {
            @Reducer enum Helper {}
            @ComposableArchitecture.Reducer enum Destination {}
        }
        """
        #expect(rule.lint(source: source).count == 1)
    }

    @Test("Public-extension scope does not leak to another extension or a separate nested type")
    func scopeReset() {
        let source = """
        import ComposableArchitecture
        public struct Parent {}
        public extension Parent {
            @Reducer enum First {}
            @Reducer public enum Explicit {}
            struct Nested { @Reducer enum Helper {} }
            @Reducer enum Second {}
        }
        extension Parent { @Reducer enum Third {} }
        let example = "@Reducer enum Destination {}"
        """
        #expect(rule.lint(source: source).count == 2)
    }

    @Test("Empty and one-line declarations produce correct diagnostics", arguments: [
        ("", 0),
        ("import ComposableArchitecture; public extension Parent { @Reducer enum Destination {} }", 1),
        ("import ComposableArchitecture; extension Parent { @Reducer enum Destination {} }", 0)
    ])
    func edgeCases(_ source: String, count: Int) {
        #expect(rule.lint(source: source).count == count)
    }

    @Test("Severity override applies and diagnostic recommends explicit visibility")
    func messageAndSeverity() throws {
        let diagnostics = rule.lint(source: publicExtension("@Reducer enum Destination {}"), argsYAML: "severity: warning\n")
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostics.count == 1)
        #expect(diagnostic.severity == .warning)
        #expect(diagnostic.message.lowercased().contains("public"))
        #expect(diagnostic.message.lowercased().contains("explicit"))
    }

    @Test("The rule is not autofixing because intended access is a source decision")
    func noAutofix() {
        let result = rule.lintAndFix(source: publicExtension("@Reducer enum Destination {}"))
        #expect(result.diagnostics.count == 1)
        #expect(result.fixedSource == nil)
    }

    private func publicExtension(_ declaration: String) -> String {
        """
        import ComposableArchitecture
        public struct Parent {}
        public extension Parent {
            \(declaration)
        }
        """
    }
}
