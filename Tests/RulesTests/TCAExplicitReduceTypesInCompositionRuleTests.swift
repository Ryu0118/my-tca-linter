@testable import Rules
import Foundation
import SwiftASTLint
import SwiftASTLintTestSupport
import Testing

@Suite("tca-explicit-reduce-types-in-composition: requires explicit types only for expensive inferred TCA Reduce compositions")
struct TCAExplicitReduceTypesInCompositionRuleTests {
    private let rule: any RuleProtocol

    init() throws {
        rule = try #require(rules.find(id: "tca-explicit-reduce-types-in-composition"))
    }

    @Test("Default thresholds are inclusive and an expensive Reduce produces one error", arguments: [
        Boundary(modifiers: 0, arms: 100, violations: 0),
        Boundary(modifiers: 5, arms: 1, violations: 0),
        Boundary(modifiers: 6, arms: 1, violations: 1),
        Boundary(modifiers: 7, arms: 1, violations: 1),
        Boundary(modifiers: 2, arms: 40, violations: 0),
        Boundary(modifiers: 3, arms: 39, violations: 0),
        Boundary(modifiers: 3, arms: 40, violations: 1),
        Boundary(modifiers: 3, arms: 41, violations: 1),
        Boundary(modifiers: 6, arms: 40, violations: 1)
    ])
    func defaultBoundaries(_ boundary: Boundary) {
        let source = reducer(composition(modifiers: boundary.modifiers, arms: boundary.arms))
        let diagnostics = rule.lint(source: source)

        #expect(diagnostics.count == boundary.violations)
        for diagnostic in diagnostics {
            #expect(diagnostic.severity == .error)
            #expect(diagnostic.ruleID == "tca-explicit-reduce-types-in-composition")
            #expect(!diagnostic.isFixable)
            #expect(diagnostic.fixIts.isEmpty)
        }
    }

    @Test("Empty source has no violations")
    func emptyFile() {
        #expect(rule.lint(source: "").isEmpty)
    }

    @Test("Single-line files obey the same direct-chain boundary", arguments: [5, 6])
    func singleLine(_ count: Int) {
        let source = reducer(composition(modifiers: count, arms: 1))
            .replacingOccurrences(of: "\n", with: " ")
        #expect(rule.lint(source: source).count == (count == 6 ? 1 : 0))
    }

    @Test("The diagnostic describes the actual modifier and action-arm counts and a safe remedy")
    func diagnosticContext() throws {
        let source = reducer(composition(modifiers: 6, arms: 40))
        let diagnostics = rule.lint(source: source)
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostics.count == 1)
        #expect(diagnostic.message.contains("6 chained .ifLet"))
        #expect(diagnostic.message.contains("40 action switch arms"))
        #expect(diagnostic.message.contains("Reduce<State, Action>"))
        #expect(diagnostic.message.contains("typed helper"))
        #expect(diagnostic.message.contains("preserve modifier order"))
    }

    @Test("The rule does not offer automatic source changes")
    func noAutofix() {
        let source = reducer(composition(modifiers: 6, arms: 40))
        let result = rule.lintAndFix(source: source)

        #expect(result.diagnostics.count == 1)
        #expect(result.fixedSource == nil)
    }

    @Test("Unqualified and module-qualified Reduce, parenthesized signatures and closure arguments are supported", arguments: [
        "Reduce { state, event in BODY }",
        "ComposableArchitecture.Reduce { state, event in BODY }",
        "Reduce { (state, event) in BODY }",
        "Reduce({ state, event in BODY })",
        "Reduce { state, event -> Effect<Action> in BODY }"
    ])
    func reducerClosureSpelling(_ spelling: String) {
        let expression = spelling.replacingOccurrences(of: "BODY", with: actionSwitch(arms: 40, subject: "event"))
        let source = reducer(expression + chain(3))
        #expect(rule.lint(source: source).count == 1)
    }

    @Test("An implicit second closure argument is the action")
    func implicitActionParameter() {
        let expression = "Reduce {\n\(actionSwitch(arms: 40, subject: "$1"))\n}" + chain(3)
        #expect(rule.lint(source: reducer(expression)).count == 1)
    }

    @Test("Recognizes a macro, a Reducer conformance and a same-file Reducer extension", arguments: [
        "@Reducer\nstruct SampleReducer",
        "@ComposableArchitecture.Reducer\nstruct SampleReducer",
        "struct SampleReducer: Reducer",
        "struct SampleReducer: ComposableArchitecture.Reducer",
        "@Reducer\nstruct SampleReducer {}\nextension SampleReducer",
        "struct SampleReducer: Reducer {}\nextension SampleReducer"
    ])
    func knownReducerContext(_ declaration: String) {
        let source = reducer(composition(modifiers: 6, arms: 1), declaration: declaration)
        #expect(rule.lint(source: source).count == 1)
    }

    @Test("An explicitly parameterized Reduce or typed closure parameters already solve inference", arguments: [
        "Reduce<State, Action> { state, action in BODY }",
        "ComposableArchitecture.Reduce<State, Action> { state, action in BODY }",
        "Reduce { (state: inout State, action: Action) in BODY }",
        "Reduce { (state: inout State, action: Action) -> Effect<Action> in BODY }"
    ])
    func explicitTypesAreAccepted(_ spelling: String) {
        let expression = spelling.replacingOccurrences(of: "BODY", with: actionSwitch(arms: 40))
        #expect(rule.lint(source: reducer(expression + chain(6))).isEmpty)
    }

    @Test("Missing types and type inference placeholders do not make a Reduce explicit", arguments: [
        "Reduce { (state: inout State, action) in BODY }",
        "Reduce { (state, action: Action) in BODY }",
        "Reduce<_, _> { state, action in BODY }",
        "Reduce<State, _> { state, action in BODY }",
        "Reduce<_, Action> { state, action in BODY }",
        "ComposableArchitecture.Reduce<_, Action> { state, action in BODY }",
        "Reduce { (state: inout State, action: _) in BODY }",
        "Reduce { (state: inout _, action: Action) in BODY }",
        "Reduce<Wrapper<_>, Action> { state, action in BODY }",
        "Reduce { (state: inout Wrapper<_>, action: Action) in BODY }"
    ])
    func partialTypesAreNotEnough(_ spelling: String) {
        let expression = spelling.replacingOccurrences(of: "BODY", with: actionSwitch(arms: 40))
        #expect(rule.lint(source: reducer(expression + chain(6))).count == 1)
    }

    @Test("A function reference rather than a Reduce closure is not an inference candidate")
    func functionReferenceIsAccepted() {
        #expect(rule.lint(source: reducer("Reduce(handleAction)" + chain(6))).isEmpty)
        #expect(rule.lint(source: reducer("ComposableArchitecture.Reduce(handleAction)" + chain(6))).isEmpty)
    }

    @Test("Unrelated types and extensions are not reducers", arguments: [
        "struct Unrelated",
        "@Reducer\nstruct OtherReducer {}\nstruct Unrelated",
        "@Reducer\nstruct OtherReducer {}\nextension Unrelated",
        "struct Unrelated: OtherProtocol"
    ])
    func unrelatedReducerContext(_ declaration: String) {
        let source = reducer(composition(modifiers: 6, arms: 40), declaration: declaration)
        #expect(rule.lint(source: source).isEmpty)
    }

    @Test("A same-name unrelated top-level type is not mistaken for a nested reducer")
    func nestedReducerNameCollision() {
        let nested = """
        @Reducer
        struct Parent {
            @Reducer
            struct Feature {}
        }
        """
        let expression = composition(modifiers: 6, arms: 1)
        #expect(rule.lint(source: reducer(expression, declaration: nested + "\nstruct Feature")).isEmpty)
        #expect(rule.lint(source: reducer(expression, declaration: nested + "\nextension Parent.Feature")).count == 1)
    }

    @Test("Reduce with unrelated qualification or similar spelling is ignored", arguments: ["Other.Reduce", "NestedReduce", "reduce"])
    func unrelatedFunction(_ name: String) {
        let expression = "\(name) { state, action in \(actionSwitch(arms: 40)) }" + chain(6)
        #expect(rule.lint(source: reducer(expression)).isEmpty)
    }

    @Test("Bare Reduce shadowed by a local declaration is ignored, but module-qualified TCA Reduce still counts", arguments: [
        ReduceShadow.memberFunction, .localFunction, .localValue, .parameter
    ])
    func shadowedReduceName(_ shadow: ReduceShadow) {
        let bare = "Reduce { state, action in _ = state }" + chain(6)
        let qualified = "ComposableArchitecture." + bare
        #expect(rule.lint(source: shadow.source(expression: bare)).isEmpty)
        #expect(rule.lint(source: shadow.source(expression: qualified)).count == 1)
    }

    @Test("Two function-local types with the same short name do not share reducer identity")
    func functionLocalTypeNameCollision() {
        let expression = composition(modifiers: 6, arms: 1)
        let source = """
        import ComposableArchitecture
        func first() {
            struct LocalFeature: Reducer {}
        }
        func second() {
            struct LocalFeature {
                var body: some ReducerOf<Self> {
                    \(expression)
                }
            }
        }
        """
        #expect(rule.lint(source: source).isEmpty)

        let actualConformance = source.replacingOccurrences(of: "struct LocalFeature {", with: "struct LocalFeature: Reducer {")
        #expect(rule.lint(source: actualConformance).count == 1)
    }

    @Test("An unknown call stops the contiguous ifLet chain")
    func unknownModifierBreaksChain() {
        let source = reducer(composition(modifiers: 3, arms: 1) + "\n.customModifier()" + chain(3))
        #expect(rule.lint(source: source).isEmpty)

        let alreadyExpensive = reducer(composition(modifiers: 6, arms: 1) + "\n.customModifier()")
        #expect(rule.lint(source: alreadyExpensive).count == 1)
    }

    @Test("ifLet must have the TCA state/action key-path signature", arguments: [
        ".ifLet()",
        #".ifLet(state: \.child, action: \.child) { Child() }"#,
        #".ifLet(\.child, event: \.child) { Child() }"#,
        ".ifLet(stateValue, action: actionValue) { Child() }"
    ])
    func nonTCAModifierStopsChain(_ call: String) {
        let unrelatedChain = Array(repeating: "\n" + call, count: 6).joined()
        let shortRealChain = composition(modifiers: 2, arms: 40)
        #expect(rule.lint(source: reducer(shortRealChain + unrelatedChain)).isEmpty)
    }

    @Test("Unrelated sibling expressions are not summed")
    func siblingChainsAreIndependent() {
        let first = composition(modifiers: 3, arms: 1)
        let second = composition(modifiers: 3, arms: 1)
        #expect(rule.lint(source: reducer(first + "\n" + second)).isEmpty)
        let expensive = composition(modifiers: 6, arms: 1)
        #expect(rule.lint(source: reducer(expensive + "\n" + expensive)).count == 2)
    }

    @Test("ifLet calls nested in arguments, comments and strings are not chained on Reduce")
    func unrelatedCallsAndTextAreIgnored() {
        let text = Array(repeating: ".ifLet(\\.child, action: \\.child) { Child() }", count: 6).joined(separator: " ")
        let expression = """
        Reduce { state, action in
            // \(text)
            let sample = "\(text.replacingOccurrences(of: "\\", with: "\\\\"))"
            return .none
        }
        .customModifier(helper\(chain(6)))
        """
        #expect(rule.lint(source: reducer(expression)).isEmpty)
    }

    @Test("Only cases of a switch on the closure action count", arguments: ["state", "state.mode", "action.payload", "otherAction"])
    func nonActionSwitchIsIgnored(_ subject: String) {
        let expression = "Reduce { state, action in \(actionSwitch(arms: 60, subject: subject)) }" + chain(3)
        #expect(rule.lint(source: reducer(expression)).isEmpty)
    }

    @Test("Large inner switches and shadowed action closures are not counted as the outer action dispatcher")
    func nestedSwitchesAreIgnored() {
        let innerSwitch = actionSwitch(arms: 50)
        let nestedCase = """
        Reduce { state, action in
            switch action {
            case .outer:
                \(innerSwitch)
            }
        }
        """ + chain(3)
        let shadowed = """
        Reduce { state, action in
            let helper = { action in \(innerSwitch) }
            return .none
        }
        """ + chain(3)
        #expect(rule.lint(source: reducer(nestedCase)).isEmpty)
        #expect(rule.lint(source: reducer(shadowed)).isEmpty)
    }

    @Test("A local variable that shadows the action parameter is not the action dispatcher")
    func shadowedActionLocal() {
        let expression = """
        Reduce { state, action in
            let action = other
            \(actionSwitch(arms: 60))
        }
        """
        #expect(rule.lint(source: reducer(expression + chain(3))).isEmpty)
        #expect(rule.lint(source: reducer(expression + chain(6))).count == 1)
    }

    @Test("Use the maximum number of switch arms, never the sum of separate switches")
    func separateSwitchesDoNotAddTogether() {
        let twoSmallSwitches = "Reduce { state, action in \(actionSwitch(arms: 20))\n\(actionSwitch(arms: 20)) }" + chain(3)
        let oneLargeSwitch = "Reduce { state, action in \(actionSwitch(arms: 5))\n\(actionSwitch(arms: 40)) }" + chain(3)
        #expect(rule.lint(source: reducer(twoSmallSwitches)).isEmpty)
        #expect(rule.lint(source: reducer(oneLargeSwitch)).count == 1)
    }

    @Test("Case labels separated by commas form one switch arm, and default forms one arm")
    func countsArmsNotPatterns() {
        let groupedCases = (0..<39).map { "case .first\($0), .second\($0): return .none" }.joined(separator: "\n")
        let grouped = reducer("Reduce { state, action in switch action { \(groupedCases) } }" + chain(3))
        let withDefault = reducer("Reduce { state, action in switch action { \(groupedCases)\ndefault: return .none } }" + chain(3))
        #expect(rule.lint(source: grouped).isEmpty)
        #expect(rule.lint(source: withDefault).count == 1)
    }

    @Test("Each YAML threshold can be overridden independently", arguments: [
        ConfigBoundary(yaml: "min_modifier_chain: 5", modifiers: 5, arms: 1, violations: 1),
        ConfigBoundary(yaml: "min_modifier_chain: 7", modifiers: 6, arms: 1, violations: 0),
        ConfigBoundary(yaml: "min_modifier_chain: 7", modifiers: 7, arms: 1, violations: 1),
        ConfigBoundary(yaml: "min_large_switch_modifier_chain: 2", modifiers: 2, arms: 40, violations: 1),
        ConfigBoundary(yaml: "min_large_switch_modifier_chain: 4", modifiers: 3, arms: 40, violations: 0),
        ConfigBoundary(yaml: "min_large_switch_modifier_chain: 4", modifiers: 4, arms: 40, violations: 1),
        ConfigBoundary(yaml: "min_action_switch_cases: 39", modifiers: 3, arms: 39, violations: 1),
        ConfigBoundary(yaml: "min_action_switch_cases: 41", modifiers: 3, arms: 40, violations: 0),
        ConfigBoundary(yaml: "min_action_switch_cases: 41", modifiers: 3, arms: 41, violations: 1)
    ])
    func configurableThresholds(_ boundary: ConfigBoundary) {
        let source = reducer(composition(modifiers: boundary.modifiers, arms: boundary.arms))
        #expect(rule.lint(source: source, argsYAML: boundary.yaml).count == boundary.violations)
    }

    @Test("Severity can be overridden to warning without redefining the thresholds")
    func warningOverride() throws {
        let source = reducer(composition(modifiers: 6, arms: 1))
        let diagnostics = rule.lint(source: source, argsYAML: "severity: warning")
        let diagnostic = try #require(diagnostics.first)
        #expect(diagnostics.count == 1)
        #expect(diagnostic.severity == .warning)
        #expect(!diagnostic.isFixable)
        #expect(rule.lint(source: reducer(composition(modifiers: 5, arms: 1)), argsYAML: "severity: warning").isEmpty)
    }

    enum ReduceShadow: Sendable {
        case memberFunction
        case localFunction
        case localValue
        case parameter

        func source(expression: String) -> String {
            let function = "func Reduce(_ body: (inout Int, Int) -> Void) -> Chain { Chain() }"
            let member: String = switch self {
            case .memberFunction:
                """
                \(function)
                var body: some ReducerOf<Self> {
                    \(expression)
                }
                """
            case .localFunction:
                """
                func compose() {
                    \(function)
                    _ = \(expression)
                }
                """
            case .localValue:
                """
                func compose() {
                    let Reduce = makeBuilder()
                    _ = \(expression)
                }
                """
            case .parameter:
                """
                func compose(Reduce: Builder) {
                    _ = \(expression)
                }
                """
            }
            return """
            import ComposableArchitecture
            @Reducer
            struct SampleReducer {
                \(member)
            }
            """
        }
    }

    struct Boundary: Sendable {
        let modifiers: Int
        let arms: Int
        let violations: Int
    }

    struct ConfigBoundary: Sendable {
        let yaml: String
        let modifiers: Int
        let arms: Int
        let violations: Int
    }

    private func reducer(_ expression: String, declaration: String = "@Reducer\nstruct SampleReducer") -> String {
        """
        import ComposableArchitecture
        \(declaration) {
            var body: some ReducerOf<Self> {
                \(expression)
            }
        }
        """
    }

    private func chain(_ count: Int) -> String {
        (0..<count).map { "\n.ifLet(\\.child\($0), action: \\.child\($0)) { Child() }" }.joined()
    }

    private func actionSwitch(arms: Int, subject: String = "action") -> String {
        let cases = (0..<arms).map { "case .event\($0): return .none" }.joined(separator: "\n")
        return "switch \(subject) {\n\(cases)\n}"
    }

    private func composition(modifiers: Int, arms: Int) -> String {
        "Reduce { state, action in\n\(actionSwitch(arms: arms))\n}" + chain(modifiers)
    }
}
