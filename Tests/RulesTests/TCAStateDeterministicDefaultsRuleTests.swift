import Foundation
@testable import Rules
import SwiftASTLint
import SwiftASTLintTestSupport
import Testing

@Suite("tca-state-deterministic-defaults: detects wall-clock and random identifier defaults in reducer state")
struct TCAStateDeterministicDefaultsRuleTests {
    private let rule = tcaStateDeterministicDefaultsRule

    @Test("Direct nondeterministic stored defaults are errors", arguments: [
        "var createdAt = Date()",
        "let id = UUID()",
        "var updatedAt = Foundation.Date()",
        "let id = Foundation.UUID()",
        "var createdAt = Date.now",
        "let createdAt = Foundation.Date.now",
        "var createdAt: Date = .now",
        "let createdAt: Foundation.Date = .now"
    ])
    func nondeterministicDefaults(_ declaration: String) throws {
        let diagnostics = rule.lint(source: reducer(declaration))
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostics.count == 1)
        #expect(diagnostic.severity == .error)
    }

    @Test("One diagnostic per affected binding; deterministic neighbors are not flagged")
    func multipleStoredDefaults() {
        let source = reducer("""
        var first = Date(), second = UUID()
        let fixed = Date(timeIntervalSince1970: 0)
        let counter = 0
        """)
        #expect(rule.lint(source: source).count == 2)
    }

    @Test("A stored property with write observers still has a nondeterministic default")
    func propertyObserverIsStored() {
        #expect(rule.lint(source: reducer("var createdAt = Date() { didSet {} }")).count == 1)
    }

    @Test("Recognizable reducer scopes include macros, protocol conformance and qualified same-file extension", arguments: [
        "@Reducer struct Feature { STATE }",
        "@ComposableArchitecture.Reducer struct Feature { STATE }",
        "struct Feature: Reducer { STATE }",
        "struct Feature: ComposableArchitecture.Reducer { STATE }",
        "@Reducer struct Feature {}\nextension Feature { STATE }",
        "struct Parent { @Reducer struct Feature {} }\nextension Parent.Feature { STATE }"
    ])
    func recognizedReducerScope(_ declaration: String) {
        let source = """
        import Foundation
        import ComposableArchitecture
        \(declaration.replacingOccurrences(of: "STATE", with: "struct State { var createdAt = Date() }"))
        """
        #expect(rule.lint(source: source).count == 1)
    }

    @Test("Explicit observable state nested in a reducer is recognized")
    func observableState() {
        let source = """
        import Foundation
        import ComposableArchitecture
        @Reducer struct Feature {
            @ObservableState struct State { let id = UUID() }
        }
        """
        #expect(rule.lint(source: source).count == 1)
    }

    @Test("Deterministic values, injected values and indirect expressions are not direct defaults", arguments: [
        "var createdAt = Date(timeIntervalSince1970: 0)",
        "let id = UUID(uuidString: \"00000000-0000-0000-0000-000000000001\")!",
        "var createdAt = Foundation.Date(timeIntervalSince1970: 0)",
        "let id = Foundation.UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))",
        "var createdAt: Date",
        "let id: UUID",
        "var createdAt = clock.now",
        "let id = uuid()",
        "var createdAt: Date { Date() }",
        "var createdAt: Date { get { .now } }",
        "static let defaultDate = Date()",
        "static var identifier = UUID()",
        "var x: CustomClock = .now",
        "var x = Other.Date()",
        "var x = Other.UUID()",
        "var x = SomeClock.now",
        "var x = DateProvider.date()",
        "var x = makeValue(Date())",
        "var x: String = \"Date()\"",
        "// var x = Date()\nlet fixed = 0"
    ])
    func safeDefaults(_ declaration: String) {
        #expect(rule.lint(source: reducer(declaration)).isEmpty)
    }

    @Test("The rule ignores same-name state outside proven reducers", arguments: [
        "struct State { var date = Date() }",
        "struct Model { struct State { var date = Date() } }",
        "@Reducer struct First {}\nstruct Second { struct State { var date = Date() } }",
        "struct Parent { @Reducer struct Feature {} }\nstruct Feature { struct State { var date = Date() } }",
        "struct Parent { @Reducer struct Feature {} }\nextension Feature { struct State { var date = Date() } }",
        "@Reducer struct Feature { struct Helper { var date = Date() } }",
        "@Reducer struct Feature { struct State { struct Nested { var date = Date() } } }",
        "@Reducer struct Feature { struct State { func current() -> Date { Date() } } }",
        "@Reducer struct Feature { struct State { init() { let id = UUID() } } }"
    ])
    func unrelatedScopes(_ declaration: String) {
        let source = "import Foundation\nimport ComposableArchitecture\n" + declaration
        #expect(rule.lint(source: source).isEmpty)
    }

    @Test("A custom Date or UUID declaration shadows bare Foundation spelling", arguments: [
        "struct Date {}",
        "func Date() -> Int { 0 }",
        "typealias Date = Int",
        "enum Date { static let now = 0 }"
    ])
    func topLevelDateShadow(_ declaration: String) {
        let source = """
        import Foundation
        import ComposableArchitecture
        \(declaration)
        @Reducer struct Feature { struct State { var date = Date() } }
        """
        #expect(rule.lint(source: source).isEmpty)
    }

    @Test("A nested type with the same name shadows only its own reducer state")
    func nestedTypeShadowDoesNotLeak() {
        let source = """
        import Foundation
        import ComposableArchitecture
        @Reducer struct First {
            struct State {
                struct UUID {}
                let id = UUID()
            }
        }
        @Reducer struct Second { struct State { let id = UUID() } }
        """
        #expect(rule.lint(source: source).count == 1)
    }

    @Test("Same-file nominal members shadow unqualified defaults in a reducer extension")
    func nominalMemberShadowInExtension() throws {
        let source = """
        import Foundation
        import ComposableArchitecture
        @Reducer struct Feature { struct Date {} }
        extension Feature {
            struct State {
                var custom = Date()
                var clock = Foundation.Date()
            }
        }
        """
        let diagnostics = rule.lint(source: source)
        #expect(diagnostics.count == 1)
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostic.message.contains("Foundation.Date()"))
    }

    @Test("Same-file extension members shadow defaults in the original State", arguments: [
        "extension Parent.Feature { struct Date {} }",
        "extension Parent.Feature.State { struct Date {} }"
    ])
    func extensionMemberShadowInNominal(_ declaration: String) throws {
        let source = """
        import Foundation
        import ComposableArchitecture
        struct Parent {
            @Reducer struct Feature {
                struct State {
                    var custom = Date()
                    var clock = Foundation.Date()
                }
            }
        }
        \(declaration)
        """
        let diagnostics = rule.lint(source: source)
        #expect(diagnostics.count == 1)
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostic.message.contains("Foundation.Date()"))
    }

    @Test("The original State is recognized when its owner conforms in a separate same-file extension")
    func reducerConformanceInExtension() throws {
        let source = """
        import Foundation
        import ComposableArchitecture
        struct Feature {
            struct State { var createdAt = Date() }
            enum Action { case load }
        }
        extension Feature: Reducer {
            var body: some ReducerOf<Self> { Reduce { state, action in .none } }
        }
        """
        let diagnostics = rule.lint(source: source)
        #expect(diagnostics.count == 1)
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostic.severity == .error)
        #expect(diagnostic.message.contains("Date()"))
    }

    @Test("Conflicting conditional declarations do not prove that a separate extension belongs to a reducer", arguments: [
        ("@Reducer struct Feature {}", "struct Feature {}"),
        ("struct Feature {}", "@Reducer struct Feature {}")
    ])
    func ambiguousConditionalOwner(_ first: String, _ second: String) {
        let source = """
        import Foundation
        import ComposableArchitecture
        #if USE_TCA
        \(first)
        #else
        \(second)
        #endif
        extension Feature { struct State { var createdAt = Date() } }
        """
        #expect(rule.lint(source: source).isEmpty)
    }

    @Test("Names lacking Foundation import are not assumed to be Foundation values")
    func unimportedNames() {
        let source = """
        import ComposableArchitecture
        @Reducer struct Feature { struct State { var date = Date(); let id = UUID() } }
        """
        #expect(rule.lint(source: source).isEmpty)
    }

    @Test("Empty and one-line files, with no pattern in comments or strings", arguments: [
        ("", 0),
        ("import Foundation; import ComposableArchitecture; @Reducer struct Feature { struct State { let id = UUID() } }", 1),
        ("import Foundation; import ComposableArchitecture; @Reducer struct Feature { struct State { let id = \"UUID()\" } }", 0)
    ])
    func edgeCases(_ source: String, count: Int) {
        #expect(rule.lint(source: source).count == count)
    }

    @Test("Severity override applies and the diagnostic names the unsafe API and injection remedy")
    func messageAndConfiguredSeverity() throws {
        let source = reducer("var createdAt = Date()")
        let diagnostics = rule.lint(source: source, argsYAML: "severity: warning\n")
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostics.count == 1)
        #expect(diagnostic.severity == .warning)
        #expect(diagnostic.message.contains("Date"))
        #expect(diagnostic.message.lowercased().contains("inject"))
    }

    @Test("The rule does not offer an unsafe autofix")
    func noAutofix() {
        let result = rule.lintAndFix(source: reducer("let id = UUID()"))
        #expect(result.diagnostics.count == 1)
        #expect(result.fixedSource == nil)
    }

    private func reducer(_ declaration: String) -> String {
        """
        import Foundation
        import ComposableArchitecture
        @Reducer struct Feature {
            @ObservableState struct State {
                \(declaration)
            }
        }
        """
    }
}
