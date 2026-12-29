import Foundation
import Rules
import Testing

@Suite("dependency-audit: conservative evidence across ambiguous scopes")
struct DependencyAuditPrecisionTests {
    private let source = #"""
        @Reducer
        struct Feature {
            @Dependency(\.remote) var client
            var body: some ReducerOf<Self> {
                Reduce { state, action in
                    switch action {
                    case .load:
                        return .run { _ in _ = await client.first() }
                    case .unrelated:
                        return .none
                    }
                }
            }
        }
        """#

    private let direct = """
        @Test func directCall() async {
            let store = TestStore(initialState: Feature.State()) { Feature() }
            await store.send(.load)
        }
        """

    private func report(test: String, source: String? = nil, additionalSources: [DependencyAuditSource] = [],
                        additionalTests: [DependencyAuditSource] = []) -> DependencyAuditReport {
        DependencyAudit.inspect(
            sources: [.init(path: "Feature.swift", text: source ?? self.source)] + additionalSources,
            tests: [.init(path: "Tests.swift", text: test)] + additionalTests
        )
    }

    @Test("Ambiguous reducer and ordinary type with the same name are unknown, not covered")
    func ambiguousName() {
        let result = report(test: direct, additionalSources: [.init(path: "Other.swift", text: "struct Feature {}")])
        #expect(result.missing == 0)
        #expect(result.overridden == 0)
        #expect(result.unknown > 0)
        #expect(result.findings.contains { $0.kind == .unknown && $0.message.contains("reducer") })
    }

    @Test("Both same-file and cross-file suite extensions preserve dependency trait uncertainty", arguments: [false, true])
    func inheritedTrait(separateFile: Bool) {
        let declaration = #"""
            @Suite(.dependency(\.remote.first, { 0 }))
            enum Tests {}
            """#
        let extensionText = "extension Tests { \n\(direct)\n }"
        let result = separateFile
            ? report(test: extensionText, additionalTests: [.init(path: "Suite.swift", text: declaration)])
            : report(test: declaration + "\n" + extensionText)
        #expect(result.missing == 0)
        #expect(result.unknown > 0 || result.overridden == 1)
    }

    @Test("A separate suite with no trait must still report a missing injection")
    func unrelatedTrait() {
        let declaration = #"""
            @Suite(.dependency(\.remote.first, { 0 }))
            enum OtherTests {}
            enum Tests {}
            """#
        let result = report(test: declaration + "\nextension Tests { \n\(direct)\n }")
        #expect(result.missing == 1)
    }

    @Test("A conditional early return in a factory cannot be mistaken for the final return's fixture")
    func conditionalFactory() {
        let test = """
            func makeStore(injected: Bool) -> TestStoreOf<Feature> {
                if injected {
                    return TestStore(initialState: Feature.State()) { Feature() } withDependencies: {
                        $0.remote.first = { 0 }
                    }
                }
                return TestStore(initialState: Feature.State()) { Feature() }
            }
            @Test func fromFactory() async {
                let store = makeStore(injected: true)
                await store.send(.load)
            }
            """
        let result = report(test: test)
        #expect(result.missing == 0)
        #expect(result.unknown > 0)
    }

    @Test("An explicit override in only the final return cannot prove the conditional fixture")
    func conditionalFactoryFalseCoverage() {
        let test = """
            func makeStore(injected: Bool) -> TestStoreOf<Feature> {
                if !injected {
                    return TestStore(initialState: Feature.State()) { Feature() }
                }
                return TestStore(initialState: Feature.State()) { Feature() } withDependencies: {
                    $0.remote.first = { 0 }
                }
            }
            @Test func fromFactory() async {
                let store = makeStore(injected: false)
                await store.send(.load)
            }
            """
        let result = report(test: test)
        #expect(result.overridden == 0)
        #expect(result.unknown > 0)
    }

    @Test("An unbranched factory preserves explicit missing endpoint evidence")
    func simpleFactory() {
        let test = """
            func makeStore() -> TestStoreOf<Feature> {
                return TestStore(initialState: Feature.State()) { Feature() }
            }
            @Test func fromFactory() async {
                let store = makeStore()
                await store.send(.load)
            }
            """
        #expect(report(test: test).missing == 1)
    }

    @Test("Reading dependency in a guard expression never shadows its later endpoint")
    func guardExpressionNotBinding() {
        let current = source.replacingOccurrences(
            of: "return .run { _ in _ = await client.first() }",
            with: "guard client.isEnabled else { return .none }; return .run { _ in _ = await client.first() }"
        )
        let result = report(test: direct, source: current)
        #expect(result.missing == 0)
        #expect(result.findings.contains { $0.kind == .unknown && $0.message.contains("remote.first") })
    }

    @Test("A genuine guard binding is not mistaken for the reducer dependency")
    func realGuardShadowing() {
        let current = source.replacingOccurrences(
            of: "return .run { _ in _ = await client.first() }",
            with: "guard let client = state.local else { return .none }; return .run { _ in _ = await client.first() }"
        )
        let result = report(test: direct, source: current)
        #expect(result.findings.allSatisfy { !$0.message.contains("remote.first") })
    }

    @Test("A bare action case with the same name as the dependency is not a bound variable")
    func caseNameNotBinding() {
        let current = source.replacingOccurrences(of: "case .load:", with: "case .client:")
        let result = report(test: direct.replacingOccurrences(of: ".send(.load)", with: ".send(.client)"), source: current)
        #expect(result.missing == 1)
        #expect(result.findings.first?.message.contains("remote.first") == true)
    }

    @Test("Associated enum case names do not bind a dependency", arguments: [
        "case let .client(value):",
        "case .client(let value):",
        "case let .client(label: value):",
    ])
    func associatedCaseNameNotBinding(pattern: String) {
        let current = source.replacingOccurrences(of: "case .load:", with: pattern)
        let test = direct.replacingOccurrences(of: ".send(.load)", with: ".send(.client(0))")
        let result = report(test: test, source: current)
        #expect(result.findings.contains { $0.message.contains("remote.first") })
    }

    @Test("A matching condition's case name is not a local binding", arguments: [
        "guard case let .client(value) = state.other else { return .none }; return .run { _ in _ = await client.first() }",
        "if case let .client(value) = state.other { _ = client.first() }; return .none",
    ])
    func matchingConditionNotBinding(statement: String) {
        let current = source.replacingOccurrences(of: "return .run { _ in _ = await client.first() }", with: statement)
        let result = report(test: direct, source: current)
        #expect(result.missing == 0)
        #expect(result.findings.contains { $0.kind == .unknown && $0.message.contains("remote.first") })
    }

    @Test("An associated value genuinely named client shadows the dependency")
    func associatedValueBinding() {
        let current = source.replacingOccurrences(of: "case .load:", with: "case let .load(client):")
        let result = report(test: direct, source: current)
        #expect(result.findings.allSatisfy { !$0.message.contains("remote.first") })
    }

    @Test("Factory store replacement discards earlier endpoint evidence")
    func conditionalFactoryReplacement() {
        let test = """
            func makeStore(replace: Bool) -> TestStoreOf<Feature> {
                var store = TestStore(initialState: Feature.State()) { Feature() } withDependencies: {
                    $0.remote.first = { 0 }
                }
                if replace { store = TestStore(initialState: Feature.State()) { Feature() } }
                return store
            }
            @Test func fromFactory() async {
                let store = makeStore(replace: true)
                await store.send(.load)
            }
            """
        let result = report(test: test)
        #expect(result.overridden == 0)
        #expect(result.unknown > 0)
    }

    @Test("Unknown store replacement cannot claim an old override, but later direct assignment can restore evidence")
    func unknownMutationThenExplicitOverride() {
        let test = """
            @Test func directCall() async {
                var store = TestStore(initialState: Feature.State()) { Feature() } withDependencies: {
                    $0.remote.first = { 0 }
                }
                if Bool.random() { store = TestStore(initialState: Feature.State()) { Feature() } }
                await store.send(.load)
                store.dependencies.remote.first = { 1 }
                await store.send(.load)
            }
            """
        let result = report(test: test)
        #expect(result.overridden == 1)
        #expect(result.unknown > 0)
        #expect(result.missing == 0)
    }

    @Test("A nested nominal may shadow an unqualified reducer only in its lexical scope")
    func nestedReducerShadowing() {
        let nested = #"""
            struct Parent {
                @Reducer
                struct Feature {
                    @Dependency(\.other) var other
                }
            }
            """#
        let sources = [DependencyAuditSource(path: "Nested.swift", text: nested)]
        let scoped = report(test: "extension Parent { \n\(direct)\n }", additionalSources: sources)
        #expect(scoped.missing == 0)
        #expect(scoped.unknown > 0)
        let unscoped = report(test: direct, additionalSources: sources)
        #expect(unscoped.missing == 1)
    }

    @Test("Empty, single-line unrelated test and comment/string examples yield no invented findings", arguments: [
        "", "@Test func empty() {}", "@Test func sample() { let text = \"store.send(.load)\" }",
        "@Test func sample() { /* store.send(.load) */ }",
    ])
    func noInventedEvidence(test: String) {
        #expect(report(test: test).missing == 0)
    }
}
