import Foundation
import Rules
import Testing

@Suite("usecase-test-isolation-audit: detects test references to proven dependency-capturing singleton actors")
struct UseCaseTestIsolationAuditTests {
    private static let client = """
    import Dependencies
    import DependenciesMacros

    @DependencyClient
    struct FetchUseCase {
        var fetch: @Sendable () async -> Int
    }
    """

    private static let liveExtension = #"""
    import Dependencies

    extension FetchUseCase: DependencyKey {
        static let liveValue: Self = .live()

        static func live() -> Self {
            let actor = LiveActor()
            return Self(fetch: { await actor.fetch() })
        }

        private actor LiveActor {
            @Dependency(\.remote) var remote

            func fetch() async -> Int {
                await remote.fetch()
            }
        }
    }
    """#

    private func audit(
        _ tests: String,
        client: String = Self.client,
        implementation: String = Self.liveExtension
    ) -> UseCaseTestIsolationAuditReport {
        UseCaseTestIsolationAudit.inspect(
            sources: [
                .init(path: "Sources/FetchUseCase.swift", text: client),
                .init(path: "Sources/FetchUseCase+Live.swift", text: implementation),
            ],
            tests: [.init(path: "Tests/FetchUseCaseTests.swift", text: tests)]
        )
    }

    @Test("A client and its live factory in separate source files prove a singleton dependency-capturing actor")
    func findsCrossFileSingletonInTestHelper() throws {
        let report = audit("""
        import Testing
        func makeSubject() -> FetchUseCase {
            FetchUseCase.liveValue
        }
        @Test func someTest() {}
        """)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 0)
        #expect(report.findings.count == 1)
        let finding = try #require(report.findings.first)
        #expect(finding.typeName == "FetchUseCase")
        #expect(finding.path == "Tests/FetchUseCaseTests.swift")
        #expect(finding.line == 3)
        #expect(finding.column > 0)
        #expect(finding.message.contains("FetchUseCase"))
        #expect(finding.message.contains("liveValue"))
    }

    @Test("The same source proof also works when the declaration and the conformance share a file")
    func provesSingleFileSource() {
        let report = UseCaseTestIsolationAudit.inspect(
            sources: [.init(path: "UseCase.swift", text: Self.client + "\n" + Self.liveExtension)],
            tests: [.init(path: "Tests.swift", text: "let subject = FetchUseCase.liveValue")]
        )
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 1)
        #expect(report.findings.count == 1)
    }

    @Test("An explicit Self.live call and qualified dependency conformance and property wrapper are recognized")
    func supportsQualifiedSourceForms() {
        let implementation = Self.liveExtension
            .replacingOccurrences(of: "= .live()", with: "= Self.live()")
            .replacingOccurrences(of: ": DependencyKey", with: ": Dependencies.DependencyKey")
            .replacingOccurrences(of: "@Dependency(", with: "@Dependencies.Dependency(")
        let report = audit("let subject = FetchUseCase.liveValue", implementation: implementation)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 0)
        #expect(report.findings.count == 1)
    }

    @Test("Each direct reference is reported in deterministic path and source order, including calls through a liveValue member")
    func ordersEveryReferenceInSuppliedTestFiles() throws {
        let report = UseCaseTestIsolationAudit.inspect(
            sources: [
                .init(path: "ZLive.swift", text: Self.liveExtension),
                .init(path: "AClient.swift", text: Self.client),
            ],
            tests: [
                .init(path: "Tests/Z.swift", text: "let z = FetchUseCase.liveValue"),
                .init(path: "Tests/A.swift", text: """
                func helper() async {
                    let a = FetchUseCase.liveValue
                    let b = await FetchUseCase.liveValue.fetch()
                }
                """),
            ]
        )
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 3)
        #expect(report.unprovenReferences == 0)
        #expect(report.findings.map(\.path) == ["Tests/A.swift", "Tests/A.swift", "Tests/Z.swift"])
        #expect(report.findings.map(\.line) == [2, 3, 1])
        #expect(report.findings.allSatisfy { $0.column > 0 && $0.typeName == "FetchUseCase" })
        let encoded = try JSONEncoder().encode(report.findings)
        let decoded = try JSONDecoder().decode([UseCaseTestIsolationFinding].self, from: encoded)
        #expect(decoded == report.findings)
    }

    @Test("An empty input and a source without any test references produce no findings")
    func countsOnlyReferencesFromSuppliedTests() {
        let empty = UseCaseTestIsolationAudit.inspect(sources: [], tests: [])
        #expect(empty.provenSingletonTypes == 0)
        #expect(empty.candidateReferences == 0)
        #expect(empty.unprovenReferences == 0)
        #expect(empty.findings.isEmpty)

        let report = audit("func helper() { }", implementation: Self.liveExtension + "\nlet outside = FetchUseCase.liveValue")
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 0)
        #expect(report.unprovenReferences == 0)
        #expect(report.findings.isEmpty)
    }

    @Test("Stateless factories, computed properties, uncaptured actors and local dependencies are not proof", arguments: [
        Self.liveExtension.replacingOccurrences(
            of: "static let liveValue: Self = .live()",
            with: "static var liveValue: Self { .live() }"
        ),
        Self.liveExtension.replacingOccurrences(
            of: "static let liveValue: Self = .live()",
            with: "static let liveValue: Self = Self(fetch: { 1 })"
        ),
        Self.liveExtension.replacingOccurrences(
            of: "return Self(fetch: { await actor.fetch() })",
            with: "return Self(fetch: { 1 })"
        ),
        Self.liveExtension.replacingOccurrences(
            of: "return Self(fetch: { await actor.fetch() })",
            with: "return Self(fetch: { let actor = OtherActor(); return await actor.fetch() })"
        ),
        Self.liveExtension.replacingOccurrences(
            of: #"@Dependency(\.remote) var remote"#,
            with: "let remote = RemoteClient()"
        ),
        Self.liveExtension.replacingOccurrences(
            of: #"@Dependency(\.remote) var remote"#,
            with: #"@Dependency(\.remote) static var remote"#
        ),
        Self.liveExtension.replacingOccurrences(
            of: "@Dependency(\\.remote) var remote\n\n        func fetch() async -> Int {",
            with: "func fetch() async -> Int {\n            @Dependency(\\.remote) var remote"
        ),
        Self.liveExtension.replacingOccurrences(
            of: "static let liveValue: Self = .live()",
            with: "static let liveValue: Self = .live(mode: .test)"
        ),
        "",
    ])
    func doesNotInferInsufficientEvidence(implementation: String) {
        let report = audit("let subject = FetchUseCase.liveValue", implementation: implementation)
        #expect(report.provenSingletonTypes == 0)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)
    }

    @Test("An unrelated declaration or an ambiguous duplicate use case is not a proven dependency client")
    func doesNotGuessAcrossDuplicateSymbols() {
        let unrelated = audit("let subject = FetchUseCase.liveValue", client: "struct FetchUseCase {}")
        #expect(unrelated.provenSingletonTypes == 0)
        #expect(unrelated.unprovenReferences == 1)
        #expect(unrelated.findings.isEmpty)

        let duplicate = UseCaseTestIsolationAudit.inspect(
            sources: [
                .init(path: "Client.swift", text: Self.client),
                .init(path: "Live.swift", text: Self.liveExtension),
                .init(path: "AnotherClient.swift", text: Self.client),
            ],
            tests: [.init(path: "Tests.swift", text: "let subject = FetchUseCase.liveValue")]
        )
        #expect(duplicate.provenSingletonTypes == 0)
        #expect(duplicate.candidateReferences == 1)
        #expect(duplicate.unprovenReferences == 1)
        #expect(duplicate.findings.isEmpty)

        let ambiguousExtension = UseCaseTestIsolationAudit.inspect(
            sources: [
                .init(path: "Client.swift", text: Self.client),
                .init(path: "Live.swift", text: Self.liveExtension),
                .init(path: "OtherLive.swift", text: Self.liveExtension),
            ],
            tests: [.init(path: "Tests.swift", text: "let subject = FetchUseCase.liveValue")]
        )
        #expect(ambiguousExtension.provenSingletonTypes == 0)
        #expect(ambiguousExtension.unprovenReferences == 1)
        #expect(ambiguousExtension.findings.isEmpty)
    }

    @Test("Comments, strings, runtime instance properties, fresh factories and unknown module qualifiers are not direct type references")
    func ignoresNonReferences() {
        let report = audit(#"""
        // FetchUseCase.liveValue
        /* FetchUseCase.liveValue */
        let source = "FetchUseCase.liveValue"
        let instance = useCase.liveValue
        let fresh = FetchUseCase.live()
        let external = OtherModule.FetchUseCase.liveValue
        """#)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 0)
        #expect(report.unprovenReferences == 0)
        #expect(report.findings.isEmpty)
    }

    @Test("An unfamiliar use case suffix remains an unproven candidate, not a finding")
    func countsUnknownTypesWithoutReporting() {
        let report = audit("let subject = UnknownUseCase.liveValue")
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)
    }

    @Test("A local variable, parameter or nested type shadow prevents attribution to the proven source type", arguments: [
        """
        func helper() {
            let FetchUseCase = fake
            _ = FetchUseCase.liveValue
        }
        """,
        """
        func helper(FetchUseCase: FakeClient) {
            _ = FetchUseCase.liveValue
        }
        """,
        """
        struct Container {
            struct FetchUseCase {}
            func helper() {
                _ = FetchUseCase.liveValue
            }
        }
        """,
    ])
    func excludesProvenLexicalShadow(test: String) {
        let report = audit(test)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.findings.isEmpty)
    }

    @Test("A shadow inside one function cannot suppress an unshadowed direct reference elsewhere")
    func shadowIsNotGlobal() throws {
        let report = audit("""
        func shadowed() {
            let FetchUseCase = fake
            _ = FetchUseCase.liveValue
        }
        func legitimate() {
            _ = FetchUseCase.liveValue
        }
        """)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.findings.count == 1)
        let finding = try #require(report.findings.first)
        #expect(finding.line == 6)
    }

    @Test("Guard-bound local names shadow the source type for the rest of the test's lexical scope")
    func excludesGuardShadow() {
        let report = audit("""
        func helper() {
            guard let FetchUseCase = fake else { return }
            _ = FetchUseCase.liveValue
        }
        """)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.findings.isEmpty)
    }

    @Test("Guard shadowing in a returned factory closure is not capture of the persistent actor")
    func rejectsGuardShadowedActor() {
        let implementation = Self.liveExtension.replacingOccurrences(
            of: "return Self(fetch: { await actor.fetch() })",
            with: "return Self(fetch: { guard let actor = another else { return 0 }; return await actor.fetch() })"
        )
        let report = audit("let subject = FetchUseCase.liveValue", implementation: implementation)
        #expect(report.provenSingletonTypes == 0)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)
    }

    @Test("An early return before actor creation makes live factory capture unproven")
    func rejectsConditionalFactoryReturn() {
        let implementation = Self.liveExtension.replacingOccurrences(
            of: "let actor = LiveActor()",
            with: "if flag { return Self(fetch: { 1 }) }; let actor = LiveActor()"
        )
        let report = audit("let subject = FetchUseCase.liveValue", implementation: implementation)
        #expect(report.provenSingletonTypes == 0)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)
    }

    @Test("Conditional alternate live definitions make a source conformance ambiguous", arguments: [
        Self.liveExtension.replacingOccurrences(
            of: "static let liveValue: Self = .live()",
            with: """
            #if FEATURE_A
            static let liveValue: Self = .live()
            #else
            static let liveValue: Self = Self(fetch: { 1 })
            #endif
            """
        ),
        Self.liveExtension.replacingOccurrences(
            of: "static let liveValue: Self = .live()",
            with: """
            static let liveValue: Self = .live()
            #if FEATURE_A
            static let liveValue: Self = Self(fetch: { 1 })
            #endif
            """
        ),
        Self.liveExtension.replacingOccurrences(
            of: "private actor LiveActor {",
            with: """
            #if FEATURE_A
            static func live() -> Self { Self(fetch: { 1 }) }
            #endif
            private actor LiveActor {
            """
        ),
    ])
    func rejectsConditionalAlternateDefinitions(implementation: String) {
        let report = audit("let subject = FetchUseCase.liveValue", implementation: implementation)
        #expect(report.provenSingletonTypes == 0)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)
    }


    @Test("A test-module global declaration in a separate file shadows the imported source use case")
    func excludesCrossFileTestGlobalShadow() {
        let report = UseCaseTestIsolationAudit.inspect(
            sources: [
                .init(path: "Client.swift", text: Self.client),
                .init(path: "Live.swift", text: Self.liveExtension),
            ],
            tests: [
                .init(path: "Tests/Fixtures.swift", text: "enum FetchUseCase { static let liveValue = 1 }"),
                .init(path: "Tests/Consumer.swift", text: "let subject = FetchUseCase.liveValue"),
            ]
        )
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)
    }

    @Test("A private test declaration shadows only its own file")
    func privateCrossFileShadowDoesNotSuppressLegitimateReference() throws {
        let report = UseCaseTestIsolationAudit.inspect(
            sources: [
                .init(path: "Client.swift", text: Self.client),
                .init(path: "Live.swift", text: Self.liveExtension),
            ],
            tests: [
                .init(path: "Tests/Fixtures.swift", text: """
                private enum FetchUseCase { static let liveValue = 1 }
                func local() { _ = FetchUseCase.liveValue }
                """),
                .init(path: "Tests/Consumer.swift", text: "let subject = FetchUseCase.liveValue"),
            ]
        )
        #expect(report.provenSingletonTypes == 1)
        #expect(report.findings.count == 1)
        let finding = try #require(report.findings.first)
        #expect(finding.path == "Tests/Consumer.swift")
    }

    @Test("A member declared on the nominal type shadows inside its extension, not other types")
    func nominalMemberShadowInExtension() throws {
        let report = audit("""
        struct FakeClient { let liveValue = 1 }
        struct Holder { let FetchUseCase = FakeClient() }
        extension Holder {
            func shadowed() -> Int { FetchUseCase.liveValue }
        }
        struct Another {
            func legitimate() -> FetchUseCase { FetchUseCase.liveValue }
        }
        """)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 2)
        #expect(report.findings.count == 1)
        let finding = try #require(report.findings.first)
        #expect(finding.line == 7)
    }

    @Test("A catch-bound name shadows in the catch body but not in an unrelated function")
    func catchShadowIsLexicallyLimited() throws {
        let report = audit("""
        struct FakeClient: Error { let liveValue = 1 }
        func helper() throws -> Int {
            do { throw FakeClient() }
            catch let FetchUseCase as FakeClient { return FetchUseCase.liveValue }
        }
        func legitimate() -> FetchUseCase { FetchUseCase.liveValue }
        """)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 2)
        #expect(report.findings.count == 1)
        let finding = try #require(report.findings.first)
        #expect(finding.line == 6)
    }

    @Test("A returned closure that only uses a catch-bound actor cannot prove capture of the persistent actor")
    func rejectsCatchShadowedActor() {
        let implementation = Self.liveExtension.replacingOccurrences(
            of: "return Self(fetch: { await actor.fetch() })",
            with: """
            return Self(fetch: {
                do { throw FakeActor() }
                catch let actor as FakeActor { return await actor.fetch() }
                catch { return 0 }
            })
            """
        ) + """

        struct FakeActor: Error {
            func fetch() async -> Int { 1 }
        }
        """
        let report = audit("let subject = FetchUseCase.liveValue", implementation: implementation)
        #expect(report.provenSingletonTypes == 0)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)
    }

    @Test("A closure with conditional compilation that may omit capture cannot establish a singleton proof")
    func rejectsConditionalClosureCapture() {
        let implementation = Self.liveExtension.replacingOccurrences(
            of: "return Self(fetch: { await actor.fetch() })",
            with: """
            return Self(fetch: {
                #if CAPTURE_ACTOR
                return await actor.fetch()
                #else
                return 0
                #endif
            })
            """
        )
        let report = audit("let subject = FetchUseCase.liveValue", implementation: implementation)
        #expect(report.provenSingletonTypes == 0)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)
    }


    @Test("Conditional test references remain candidates but cannot establish a finding for an unknown compilation branch")
    func conditionalTestReferenceIsUnproven() {
        let report = audit("""
        #if FLAG
        let subject = FetchUseCase.liveValue
        #endif
        let unconditional = FetchUseCase.liveValue
        """)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 2)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.count == 1)
        #expect(report.findings.first?.line == 4)
    }

    @Test("An explicit selective import of another module's same-named type prevents attribution")
    func selectiveOtherModuleImportIsUnproven() {
        let report = audit("""
        import struct OtherModule.FetchUseCase
        let subject = FetchUseCase.liveValue
        """)
        #expect(report.provenSingletonTypes == 1)
        #expect(report.candidateReferences == 1)
        #expect(report.unprovenReferences == 1)
        #expect(report.findings.isEmpty)

        let unrelatedImport = audit("""
        import struct OtherModule.OtherClient
        let subject = FetchUseCase.liveValue
        """)
        #expect(unrelatedImport.provenSingletonTypes == 1)
        #expect(unrelatedImport.candidateReferences == 1)
        #expect(unrelatedImport.unprovenReferences == 0)
        #expect(unrelatedImport.findings.count == 1)

    }

}
