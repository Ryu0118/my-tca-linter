import SwiftParser
import SwiftSyntax

/// A direct test reference to a syntactically proven dependency-capturing singleton.
public struct UseCaseTestIsolationFinding: Sendable, Equatable, Codable {
    public let path: String
    public let line: Int
    public let column: Int
    public let typeName: String
    public let message: String
}

public struct UseCaseTestIsolationAuditReport: Sendable, Codable {
    public fileprivate(set) var findings: [UseCaseTestIsolationFinding] = []
    public fileprivate(set) var provenSingletonTypes = 0
    public fileprivate(set) var candidateReferences = 0
    public fileprivate(set) var unprovenReferences = 0
}

/// This audit deliberately uses both source and test snapshots and does not use the per-file
/// lint cache. Direct references with insufficient or ambiguous source evidence are not findings.
public enum UseCaseTestIsolationAudit {
    public static func inspect(
        sources: [DependencyAuditSource],
        tests: [DependencyAuditSource]
    ) -> UseCaseTestIsolationAuditReport {
        let sourceIndex = UseCaseSourceIndex(sources: sources)
        var report = UseCaseTestIsolationAuditReport()
        report.provenSingletonTypes = sourceIndex.provenNames.count
        // Even another supplied test file with no liveValue reference can declare a
        // same-named symbol. Include its accessible globals/member declarations in the
        // ambiguity index rather than attributing the reference to an imported production type.
        let relevantTests = tests.filter { $0.text.contains("UseCase") }
        let testScopeIndex = UseCaseTestScopeIndex(tests: relevantTests, provenNames: sourceIndex.provenNames)
        // Keep only compact symbol evidence from the first pass. Retaining every test AST
        // would scale memory with the entire project; reparse only candidate reference files.
        for test in relevantTests where test.text.contains("liveValue") {
            let tree = Parser.parse(source: test.text)
            let visitor = UseCaseTestReferenceVisitor(
                path: test.path, tree: tree, provenNames: sourceIndex.provenNames,
                scopeIndex: testScopeIndex
            )
            visitor.walk(tree)
            report.candidateReferences += visitor.candidateReferences
            report.unprovenReferences += visitor.unprovenReferences
            report.findings.append(contentsOf: visitor.findings)
        }
        report.findings.sort {
            ($0.path, $0.line, $0.column, $0.typeName) < ($1.path, $1.line, $1.column, $1.typeName)
        }
        return report
    }
}

private struct UseCaseSourceIndex {
    let provenNames: Set<String>

    init(sources: [DependencyAuditSource]) {
        var typeDeclarations: [String: [Bool]] = [:]
        var liveDeclarations: [String: [Bool]] = [:]
        // The text prefilter only avoids parsing files that cannot contain these names.
        // Every reported fact is established by syntax, not by matching a source substring.
        for source in sources where source.text.contains("UseCase") {
            let tree = Parser.parse(source: source.text)
            let collector = UseCaseDeclarationCollector(tree: tree)
            collector.walk(tree)
            for (name, evidence) in collector.typeDeclarations {
                typeDeclarations[name, default: []].append(contentsOf: evidence)
            }
            for (name, evidence) in collector.liveDeclarations {
                liveDeclarations[name, default: []].append(contentsOf: evidence)
            }
        }
        provenNames = Set(typeDeclarations.compactMap { name, declarations in
            guard declarations == [true], liveDeclarations[name] == [true] else { return nil }
            return name
        })
    }

    static func isUseCaseName(_ name: String) -> Bool {
        name.first?.isUppercase == true && name.hasSuffix("UseCase")
    }
}

/// Recognizes a deliberately narrow, positive source proof: one file-scope dependency client,
/// one DependencyKey extension, static let liveValue = .live(), a zero-argument factory
/// returning Self with a closure that captures an actor containing a stored @Dependency.
private final class UseCaseDeclarationCollector: SyntaxVisitor {
    private let importedDependencies: Bool
    private let importedDependencyMacros: Bool
    var typeDeclarations: [String: [Bool]] = [:]
    var liveDeclarations: [String: [Bool]] = [:]

    init(tree: SourceFileSyntax) {
        importedDependencies = SyntaxBindingEvidence.imports(tree, module: "Dependencies")
        importedDependencyMacros = SyntaxBindingEvidence.imports(tree, module: "DependenciesMacros")
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        if isFileScope(node), UseCaseSourceIndex.isUseCaseName(node.name.text) {
            let visible = !SyntaxBindingEvidence.hasModifier(node.modifiers, ["private", "fileprivate"])
            let client = node.attributes.contains {
                guard let attribute = $0.as(AttributeSyntax.self) else { return false }
                return isDependencyClient(attribute)
            }
            typeDeclarations[node.name.text, default: []].append(visible && client && !isConditional(node))
            if hasLiveValue(node.memberBlock.members) { liveDeclarations[node.name.text, default: []].append(false) }
        }
        return .visitChildren
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        recordOtherType(node.name.text, node)
        return .visitChildren
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        recordOtherType(node.name.text, node)
        return .visitChildren
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        recordOtherType(node.name.text, node)
        return .visitChildren
    }

    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
        recordOtherType(node.name.text, node)
        return .visitChildren
    }

    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        recordOtherType(node.name.text, node)
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard isFileScope(node),
              let type = node.extendedType.as(IdentifierTypeSyntax.self),
              type.genericArgumentClause == nil,
              UseCaseSourceIndex.isUseCaseName(type.name.text)
        else { return .visitChildren }
        let members = node.memberBlock.members
        if hasLiveValue(members) {
            liveDeclarations[type.name.text, default: []].append(
                !isConditional(node) && hasDependencyKeyConformance(node)
                    && provesDependencyCapturingSingleton(in: node)
            )
        }
        return .visitChildren
    }

    private func recordOtherType(_ name: String, _ node: some SyntaxProtocol) {
        if isFileScope(node) && UseCaseSourceIndex.isUseCaseName(name) {
            typeDeclarations[name, default: []].append(false)
        }
    }

    private func isFileScope(_ node: some SyntaxProtocol) -> Bool {
        var parent = node.parent
        while let syntax = parent {
            if syntax.is(SourceFileSyntax.self) { return true }
            if syntax.asProtocol(DeclGroupSyntax.self) != nil || syntax.is(CodeBlockSyntax.self)
                || syntax.is(ClosureExprSyntax.self) { return false }
            parent = syntax.parent
        }
        return false
    }

    private func isConditional(_ node: some SyntaxProtocol) -> Bool {
        SyntaxBindingEvidence.isConditionallyCompiled(node)
    }

    private func isDependencyClient(_ attribute: AttributeSyntax) -> Bool {
        guard let name = SyntaxBindingEvidence.typeName(attribute.attributeName) else { return false }
        if name == "DependenciesMacros.DependencyClient" || name == "Dependencies.DependencyClient" {
            let module = String(name.prefix(while: { $0 != "." }))
            return !SyntaxBindingEvidence.isShadowed(module, at: attribute)
        }
        return name == "DependencyClient" && (importedDependencyMacros || importedDependencies)
            && !SyntaxBindingEvidence.isShadowed(name, at: attribute)
    }

    private func hasDependencyKeyConformance(_ node: ExtensionDeclSyntax) -> Bool {
        node.inheritanceClause?.inheritedTypes.contains { inherited in
            guard let name = SyntaxBindingEvidence.typeName(inherited.type) else { return false }
            if name == "Dependencies.DependencyKey" {
                return !SyntaxBindingEvidence.isShadowed("Dependencies", at: inherited)
            }
            return name == "DependencyKey" && importedDependencies
                && !SyntaxBindingEvidence.isShadowed(name, at: inherited)
        } == true
    }

    private func hasLiveValue(_ members: MemberBlockItemListSyntax) -> Bool {
        // Conditional declarations with this name count as ambiguity, not as proof.
        members.contains { member in
            if let variable = member.decl.as(VariableDeclSyntax.self) {
                return variable.bindings.contains { bindingName($0) == "liveValue" }
            }
            if let conditional = member.decl.as(IfConfigDeclSyntax.self) {
                return conditional.clauses.contains { clause in
                    guard let nested = clause.elements?.as(MemberBlockItemListSyntax.self) else { return false }
                    return hasLiveValue(nested)
                }
            }
            return false
        }
    }

    private func provesDependencyCapturingSingleton(in node: ExtensionDeclSyntax) -> Bool {
        let members = node.memberBlock.members
        guard node.genericWhereClause == nil,
              !members.contains(where: { $0.decl.is(IfConfigDeclSyntax.self) })
        else { return false }
        let liveValues = members.compactMap { $0.decl.as(VariableDeclSyntax.self) }
            .filter { variable in variable.bindings.contains { bindingName($0) == "liveValue" } }
        let factories = members.compactMap { $0.decl.as(FunctionDeclSyntax.self) }
            .filter { $0.name.text == "live" }
        guard liveValues.count == 1, factories.count == 1,
              let liveValue = liveValues.first, isStaticLetLiveValue(liveValue),
              let factory = factories.first,
              SyntaxBindingEvidence.hasModifier(factory.modifiers, ["static"]),
              factory.signature.parameterClause.parameters.isEmpty,
              factory.signature.returnClause.flatMap({ SyntaxBindingEvidence.typeName($0.type) }) == "Self",
              let body = factory.body
        else { return false }

        let actors = members.compactMap { $0.decl.as(ActorDeclSyntax.self) }
        let dependentActors = Dictionary(grouping: actors, by: { $0.name.text })
            .filter { _, declarations in declarations.count == 1 && declarations.first.map(hasStoredDependency) == true }

        // Require a single straight-line return of Self from this factory. Branched or
        // indirectly built values are not a proven singleton capture.
        let returns = body.statements.compactMap { $0.item.as(ReturnStmtSyntax.self) }
        guard returns.count == 1,
              body.statements.dropLast().allSatisfy({
                  $0.item.as(VariableDeclSyntax.self)?.bindingSpecifier.tokenKind == .keyword(.let)
              }),
              let statement = body.statements.last,
              let returnStatement = statement.item.as(ReturnStmtSyntax.self),
              let returned = returnStatement.expression?.as(FunctionCallExprSyntax.self),
              SyntaxBindingEvidence.expressionName(returned.calledExpression) == "Self"
        else { return false }

        for item in body.statements.dropLast() {
            guard let variable = item.item.as(VariableDeclSyntax.self),
                  variable.bindingSpecifier.tokenKind == .keyword(.let)
            else { continue }
            for binding in variable.bindings {
                guard let localName = bindingName(binding),
                      let call = binding.initializer?.value.as(FunctionCallExprSyntax.self),
                      let actorName = SyntaxBindingEvidence.expressionName(call.calledExpression),
                      dependentActors[actorName] != nil,
                      !SyntaxBindingEvidence.isShadowed(actorName, at: call, stoppingBefore: node.id)
                else { continue }
                if returnedClosureCaptures(localName, returned: returned, factoryBody: body) {
                    return true
                }
            }
        }
        return false
    }

    private func isStaticLetLiveValue(_ variable: VariableDeclSyntax) -> Bool {
        guard variable.bindingSpecifier.tokenKind == .keyword(.let),
              SyntaxBindingEvidence.hasModifier(variable.modifiers, ["static"]),
              variable.bindings.count == 1, let binding = variable.bindings.first,
              bindingName(binding) == "liveValue", SyntaxBindingEvidence.isStored(binding),
              let call = binding.initializer?.value.as(FunctionCallExprSyntax.self),
              call.arguments.isEmpty, call.trailingClosure == nil, call.additionalTrailingClosures.isEmpty,
              let member = call.calledExpression.as(MemberAccessExprSyntax.self),
              member.declName.baseName.text == "live"
        else { return false }
        return member.base == nil || member.base.flatMap(SyntaxBindingEvidence.expressionName) == "Self"
    }

    private func hasStoredDependency(_ actor: ActorDeclSyntax) -> Bool {
        actor.memberBlock.members.contains { member in
            guard let variable = member.decl.as(VariableDeclSyntax.self),
                  !SyntaxBindingEvidence.hasModifier(variable.modifiers, ["static", "class"]),
                  variable.bindings.contains(where: SyntaxBindingEvidence.isStored)
            else { return false }
            return variable.attributes.contains {
                guard let attribute = $0.as(AttributeSyntax.self),
                      let name = SyntaxBindingEvidence.typeName(attribute.attributeName) else { return false }
                if name == "Dependencies.Dependency" {
                    return !SyntaxBindingEvidence.isShadowed("Dependencies", at: attribute)
                }
                return name == "Dependency" && importedDependencies
                    && !SyntaxBindingEvidence.isShadowed("Dependency", at: attribute)
            }
        }
    }

    private func returnedClosureCaptures(
        _ name: String, returned: FunctionCallExprSyntax, factoryBody: CodeBlockSyntax
    ) -> Bool {
        var closures = returned.arguments.compactMap { $0.expression.as(ClosureExprSyntax.self) }
        if let trailing = returned.trailingClosure { closures.append(trailing) }
        closures.append(contentsOf: returned.additionalTrailingClosures.map(\.closure))
        return closures.contains { closure in
            let visitor = ActorCaptureVisitor(name: name, boundary: factoryBody.id)
            visitor.walk(closure)
            return visitor.found
        }
    }

    private func bindingName(_ binding: PatternBindingSyntax) -> String? {
        binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text
    }
}

private final class ActorCaptureVisitor: SyntaxVisitor {
    let name: String
    let boundary: SyntaxIdentifier
    var found = false

    init(name: String, boundary: SyntaxIdentifier) {
        self.name = name
        self.boundary = boundary
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        // A member's spelling is not a capture; its base is visited separately.
        if node.baseName.text == name,
           node.parent?.as(MemberAccessExprSyntax.self)?.declName.id != node.id,
           !SyntaxBindingEvidence.isConditionallyCompiled(node, stoppingBefore: boundary),
           !SyntaxBindingEvidence.isShadowed(name, at: node, stoppingBefore: boundary) {
            found = true
        }
        return .visitChildren
    }
}

/// We lack the compiler's per-target symbol graph. Accessible same-named test globals and
/// related nominal members in the supplied test snapshots therefore withhold proof rather than
/// risk attributing a reference to the wrong module or type. Private globals remain file-local.
private struct UseCaseTestScopeIndex {
    let globalNames: Set<String>
    let relatedMembers: [String: Set<String>]

    init(tests: [DependencyAuditSource], provenNames: Set<String>) {
        var globals = Set<String>()
        let collector = UseCaseTestMemberCollector(provenNames: provenNames)
        for test in tests {
            let tree = Parser.parse(source: test.text)
            globals.formUnion(SyntaxBindingEvidence.namesDeclaredInScope(Syntax(tree), includePrivate: false)
                .intersection(provenNames))
            collector.walk(tree)
        }
        globalNames = globals
        relatedMembers = collector.relatedMembers
    }

    func hasShadow(_ name: String, at node: some SyntaxProtocol) -> Bool {
        if globalNames.contains(name) { return true }
        var parent = node.parent
        while let syntax = parent {
            if syntax.asProtocol(DeclGroupSyntax.self) != nil,
               let qualified = ReducerSyntaxContext.qualifiedName(of: syntax),
               relatedMembers[qualified]?.contains(name) == true { return true }
            parent = syntax.parent
        }
        return false
    }
}

private final class UseCaseTestMemberCollector: SyntaxVisitor {
    let provenNames: Set<String>
    var relatedMembers: [String: Set<String>] = [:]

    init(provenNames: Set<String>) {
        self.provenNames = provenNames
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        collect(node)
        return .visitChildren
    }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        collect(node)
        return .visitChildren
    }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        collect(node)
        return .visitChildren
    }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        collect(node)
        return .visitChildren
    }
    override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
        collect(node)
        return .visitChildren
    }
    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        collect(node)
        return .visitChildren
    }

    private func collect(_ node: some DeclGroupSyntax) {
        let syntax = Syntax(node)
        guard let name = ReducerSyntaxContext.qualifiedName(of: syntax) else { return }
        let members = SyntaxBindingEvidence.namesDeclaredInScope(syntax).intersection(provenNames)
        if !members.isEmpty { relatedMembers[name, default: []].formUnion(members) }
    }
}

private final class UseCaseTestReferenceVisitor: SyntaxVisitor {
    let path: String
    let converter: SourceLocationConverter
    let provenNames: Set<String>
    let scopeIndex: UseCaseTestScopeIndex
    let selectiveImports: Set<String>
    var findings: [UseCaseTestIsolationFinding] = []
    var candidateReferences = 0
    var unprovenReferences = 0

    init(path: String, tree: SourceFileSyntax, provenNames: Set<String>, scopeIndex: UseCaseTestScopeIndex) {
        self.path = path
        self.converter = SourceLocationConverter(fileName: path, tree: tree)
        self.provenNames = provenNames
        self.scopeIndex = scopeIndex
        selectiveImports = SyntaxBindingEvidence.selectivelyImportedNames(tree)
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        guard node.declName.baseName.text == "liveValue",
              let type = node.base?.as(DeclReferenceExprSyntax.self),
              UseCaseSourceIndex.isUseCaseName(type.baseName.text)
        else { return .visitChildren }
        let name = type.baseName.text
        candidateReferences += 1
        guard provenNames.contains(name),
              !selectiveImports.contains(name),
              !SyntaxBindingEvidence.isConditionallyCompiled(node),
              !scopeIndex.hasShadow(name, at: node),
              !SyntaxBindingEvidence.isShadowed(name, at: node) else {
            unprovenReferences += 1
            return .visitChildren
        }
        let location = converter.location(for: node.positionAfterSkippingLeadingTrivia)
        findings.append(.init(
            path: path, line: location.line, column: location.column, typeName: name,
            message: "\(name).liveValue reuses a singleton actor with stored dependencies across tests. "
                + "Its identity, state or captured initial dependency fallback can leak between tests. "
                + "Create a fresh \(name).live() inside the test's withDependencies operation instead."
        ))
        return .visitChildren
    }
}
