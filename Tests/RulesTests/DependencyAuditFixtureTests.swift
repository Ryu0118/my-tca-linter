import Foundation
import Rules
import Testing

@Suite("Dependency audit: compare direct endpoints and isolate TestStore evidence")
struct DependencyAuditFixtureTests {
    private let keyPath = #"@Dependency(\.portalClient) var api"#
    private let sibling = "deps.portalClient.fetchConnections = { [] }"
    private let endpoint = "deps.portalClient.fetchUsage = { 0 }"
    private let newCall = "_ = await api.fetchUsage()"

    private func reducer(
        _ extra: String = "",
        declaration: String? = nil,
        beforeRun: String = ""
    ) -> String {
        """
        @Reducer
        struct PortalFeature {
            \(declaration ?? keyPath)
            var body: some ReducerOf<Self> {
                Reduce { state, action in
                    switch action {
                    case .view(.load):
                        \(beforeRun)
                        return .run { send in
                            _ = await api.fetchConnections()
                            \(extra)
                        }
                    default: return .none
                    }
                }
            }
        }
        """
    }

    private func store(
        _ overrides: String,
        named name: String = "store",
        beforeSend: String = "",
        afterSend: String = "",
        action: String = ".view(.load)"
    ) -> String {
        """
        let \(name) = TestStore(initialState: PortalFeature.State()) {
            PortalFeature()
        } withDependencies: { deps in
            \(overrides)
        }
        \(beforeSend)
        await \(name).send(\(action))
        \(afterSend)
        """
    }

    private func test(_ body: String) -> String {
        "@Test func exercise() async {\n\(body)\n}"
    }

    private func audit(
        before: String? = nil, after: String? = nil, tests: [String]
    ) -> [DependencyAuditFinding] {
        DependencyAudit.compare(
            before: .init(path: "Before.swift", text: before ?? reducer()),
            after: .init(path: "After.swift", text: after ?? reducer(newCall)),
            tests: tests.enumerated().map { .init(path: "Test\($0.offset).swift", text: $0.element) }
        )
    }

    @Test("A sibling endpoint is not an override; a second test cannot cover the first")
    func directEvidenceIsPerFixture() throws {
        let result = audit(tests: [test(store(sibling)), test(store(endpoint))])
        #expect(result.map(\.path) == ["After.swift", "Test0.swift"])
        #expect(result.allSatisfy { $0.message.contains("portalClient.fetchUsage") })
        let diagnostic = try #require(result.last)
        let bodyLines = test(store(sibling)).components(separatedBy: "\n")
        try #require(bodyLines.indices.contains(diagnostic.line - 1))
        #expect(bodyLines[diagnostic.line - 1].contains("await store.send(.view(.load))"))
    }

    @Test("Each store sees only its own overrides as of its first send")
    func snapshotsAtSend() {
        let sendBeforeOverride = store(sibling, named: "late", afterSend: "late.dependencies.portalClient.fetchUsage = { 0 }")
        let overrideBeforeSend = store(sibling, named: "early", beforeSend: "early.dependencies.portalClient.fetchUsage = { 0 }")
        let body = test(overrideBeforeSend + "\n" + sendBeforeOverride)
        let fixtures = audit(tests: [body]).filter { $0.path == "Test0.swift" }
        #expect(fixtures.count == 1)
        let lines = body.components(separatedBy: "\n")
        #expect(fixtures.allSatisfy { lines.indices.contains($0.line - 1) && lines[$0.line - 1].contains("await late.send(") })
    }

    @Test("Typed client lookup pairs by endpoint, including a renamed property")
    func typedOverride() {
        let decl = "@Dependency(PortalClient.self) var api"
        let result = audit(before: reducer(declaration: decl), after: reducer(newCall, declaration: decl),
                           tests: [test(store("deps[PortalClient.self].fetchConnections = { [] }")),
                                   test(store("deps[PortalClient.self].fetchUsage = { 0 }"))])
        #expect(result.map(\.path) == ["After.swift", "Test0.swift"])
        #expect(result.allSatisfy { $0.message.contains("PortalClient.fetchUsage") })
    }

    @Test("Unresolved fixture values and different actions are not false missing overrides")
    func uncertainFixture() {
        let tests = [
            test(store("deps.portalClient = .mock()")),
            test(store("let storage = makeStorage()\ndeps.portalClient = storage.client")),
            test(store(sibling, beforeSend: "installFixtures(on: store)")),
            test(store(sibling, action: ".view(.other)")),
            "@Suite(.dependencies { $0.portalClient.fetchUsage = { 0 } }) struct Suite {\n\(test(store(sibling)))\n}"
        ]
        #expect(audit(tests: tests).map(\.path) == ["After.swift"])
    }

    @Test("A guard or nested conditional does not prove a test ran the new endpoint")
    func conditionalAccess() {
        let guardLine = "guard state.isSignedIn else { return .none }"
        let guarded = audit(before: reducer(beforeRun: guardLine), after: reducer(newCall, beforeRun: guardLine),
                            tests: [test(store(sibling))])
        #expect(guarded.map(\.path) == ["After.swift"])
        let body = "if signedIn { \(newCall) }"
        let condition = "let signedIn = state.isSignedIn"
        let conditional = audit(before: reducer(beforeRun: condition), after: reducer(body, beforeRun: condition),
                                tests: [test(store(sibling))])
        #expect(conditional.map(\.path) == ["After.swift"])
    }

    @Test("An existing endpoint, comments and local names are not new dependency calls")
    func rejectsFalseSourceDeltas() {
        #expect(audit(before: reducer(newCall), after: reducer("\(newCall) // formatting only"), tests: []).isEmpty)
        #expect(audit(after: reducer(#"let example = "api.fetchUsage()" // api.fetchUsage()"#), tests: []).isEmpty)
        #expect(audit(after: reducer("let api = LocalCache()\n\(newCall)"), tests: []).isEmpty)
    }

    @Test("A known sibling endpoint cannot be covered by an unrelated client")
    func mixedKeyAndTypeLookups() {
        let decl = "@Dependency(PortalClient.self) var api"
        let unrelated = "deps[PortalClient.self].fetchConnections = { [] }\ndeps.analyticsClient.log = { _ in }"
        let ambiguous = "deps.portalClient.fetchUsage = { 0 }"
        let result = audit(before: reducer(declaration: decl), after: reducer(newCall, declaration: decl),
                           tests: [test(store(unrelated)), test(store(ambiguous))])
        #expect(result.map(\.path) == ["After.swift", "Test0.swift"])
    }

    @Test("A property name reused by conditional and loop bindings is local")
    func conditionShadowing() {
        #expect(audit(after: reducer("if let api = LocalCache.active { \(newCall) }"), tests: []).isEmpty)
        #expect(audit(after: reducer("for api in LocalCache.all { \(newCall) }"), tests: []).isEmpty)
    }
}
