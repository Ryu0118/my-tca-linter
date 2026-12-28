import Foundation
import Rules
import Testing

@Suite("Current-source TestStore dependency audit")
struct DependencyAuditCurrentTests {
    private let source = #"""
        @Reducer
        struct Feature {
            @Dependency(\.remote) var client
            @Dependency(\.analytics) var tracker
            @Dependency(\.notUsed) var notUsed
            var body: some ReducerOf<Self> {
                Reduce { state, action in
                    switch action {
                    case .load:
                        return .run { _ in
                            _ = await client.first()
                            _ = await client.second()
                        }
                    case .loaded:
                        tracker.log()
                        return .none
                    case .unrelated: return .none
                    }
                }
            }
        }
        """#

    private let first = "$0.remote.first = { 0 }"
    private let second = "$0.remote.second = { 0 }"

    private func store(_ injection: String, named name: String = "store", action: String = ".load",
                       prefix: String = "", suffix: String = "") -> String {
        """
        let \(name) = TestStore(initialState: Feature.State()) {
            Feature()
        } withDependencies: {
            \(injection)
        }
        \(prefix)
        await \(name).send(\(action))
        \(suffix)
        """
    }

    private func audit(_ tests: String, source: String? = nil) -> DependencyAuditReport {
        DependencyAudit.inspect(sources: [.init(path: "Reducer.swift", text: source ?? self.source)],
                                tests: [.init(path: "Case.swift", text: tests)])
    }

    private func missing(_ report: DependencyAuditReport) -> [DependencyAuditFinding] {
        report.findings.filter { $0.kind == .missingOverride }
    }

    @Test("Existing direct calls are checked per action without needing a previous source revision")
    func currentFirstAndSecondCalls() {
        let report = audit("""
        @Test func missingInjection() async { \(store(first)) }
        @Test func injectedBoth() async { \(store(first + "\n" + second)) }
        @Test func doesNotCallEither() async { \(store("", action: ".unrelated")) }
        """)
        let results = missing(report)
        #expect(results.count == 1)
        #expect(results.allSatisfy { $0.path == "Case.swift" && $0.message.contains("remote.second") })
        #expect(report.missing == 1)
    }

    @Test("Separate store instances and later writes cannot retrospectively cover a send")
    func injectionScopeAndOrder() {
        let report = audit("""
        @Test func fixtureScope() async {
            \(store(first, named: "alreadyReady", prefix: "alreadyReady.dependencies.remote.second = { 1 }"))
            \(store(first, named: "tooLate", suffix: "tooLate.dependencies.remote.second = { 1 }"))
        }
        """)
        #expect(missing(report).map(\.path) == ["Case.swift"])
        #expect(report.missing == 1)
    }

    @Test("A TestStore without explicit injection is not exempt")
    func noDependencyClause() {
        let report = audit("""
        @Test func noOverrides() async {
            let store = TestStore(initialState: Feature.State()) { Feature() }
            await store.send(.load)
        }
        """)
        let messages = missing(report).map(\.message)
        #expect(messages.count == 2)
        #expect(messages.contains { $0.contains("remote.first") })
        #expect(messages.contains { $0.contains("remote.second") })
    }

    @Test("A received action uses its own dependencies")
    func receiveUsesActionDependencies() {
        let report = audit("""
        @Test func receivesLoaded() async {
            \(store(first + "\n" + second, suffix: "await store.receive(.loaded)"))
        }
        """)
        let messages = missing(report).map(\.message)
        #expect(messages.count == 1)
        #expect(messages.first?.contains("analytics.log") == true)
    }

    @Test("Unknown whole clients and conditional paths are not definite omissions")
    func unresolvedCoverage() {
        let whole = audit("@Test func opaqueClient() async { \(store("$0.remote = .mock()")) }")
        #expect(missing(whole).isEmpty)
        #expect(whole.unknown > 0)
        let conditional = source.replacingOccurrences(of: "case .load:", with: "case .load: guard state.signedIn else { return .none }")
        let guarded = audit("@Test func conditional() async { \(store(first)) }", source: conditional)
        #expect(missing(guarded).isEmpty)
        #expect(guarded.unknown > 0)
    }

    @Test("No use of a dependency is not a missing override")
    func unrelatedActionHasNoRequirements() {
        let report = audit("@Test func noUse() async { \(store("", action: ".unrelated")) }")
        #expect(missing(report).isEmpty)
        #expect(report.missing == 0)
    }

    @Test("A straight-line helper contributes only to the action calling it")
    func helperResolution() {
        let current = source.replacingOccurrences(of: "_ = await client.second()", with: "await loadExtra()") +
            "\nextension Feature { func loadExtra() async { _ = await client.second() } }"
        let result = audit("""
        @Test func invokesHelper() async { \(store(first)) }
        @Test func unrelated() async { \(store(first, action: ".unrelated")) }
        """, source: current)
        let messages = missing(result).map(\.message)
        #expect(messages.count == 1)
        #expect(messages.first?.contains("remote.second") == true)
        let uncertain = current.replacingOccurrences(of: "func loadExtra() async { _ = await client.second() }",
                                                     with: "func loadExtra() async { if Bool.random() { _ = await client.second() } }")
        let guarded = audit("@Test func helperCondition() async { \(store(first)) }", source: uncertain)
        #expect(missing(guarded).isEmpty)
        #expect(guarded.unknown > 0)
    }
}
