import SwiftASTLint
import SwiftSyntax

let tcaStateDeterministicDefaultsRule = ParameterizedRule(
    id: "tca-state-deterministic-defaults",
    description: "Rejects direct wall-clock Date and random UUID defaults in stored properties of recognizable reducer State.",
    defaultArguments: TCAErrorSeverityArguments()
) { file, context, arguments in
    let evidence = TCAMacroEvidence(file: file)
    let collector = DeterministicStateReducerCollector(evidence: evidence)
    collector.walk(file)
    let visitor = DeterministicStateDefaultsVisitor(
        context: context, evidence: evidence, reducerNames: collector.names,
        relatedMemberShadows: collector.memberShadows, importedFoundation: SyntaxBindingEvidence.imports(file, module: "Foundation"),
        severity: arguments.severity
    )
    visitor.walk(file)
}

/// Only file-scope or unambiguous nested declarations can be resolved from a same-file extension.
private final class DeterministicStateReducerCollector: SyntaxVisitor {
    let evidence: TCAMacroEvidence
    private var reducerCandidates = Set<String>()
    private var nominalCounts: [String: Int] = [:]
    var memberShadows: [String: Set<String>] = [:]

    var names: Set<String> {
        Set(reducerCandidates.filter { nominalCounts[$0] == 1 })
    }

    init(evidence: TCAMacroEvidence) {
        self.evidence = evidence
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

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        collect(node)
        return .visitChildren
    }

    private func collect(_ node: some DeclGroupSyntax) {
        let syntax = Syntax(node)
        guard let name = ReducerSyntaxContext.qualifiedName(of: syntax) else { return }
        if !syntax.is(ExtensionDeclSyntax.self) { nominalCounts[name, default: 0] += 1 }
        if evidence.isReducer(node) { reducerCandidates.insert(name) }
        let relevantNames = ["Date", "UUID", "Foundation"]
        for shadow in relevantNames where SyntaxBindingEvidence.declaresInScope(shadow, scope: syntax) {
            memberShadows[name, default: []].insert(shadow)
        }
    }
}

private final class DeterministicStateDefaultsVisitor: SyntaxVisitor {
    let context: LintContext
    let evidence: TCAMacroEvidence
    let reducerNames: Set<String>
    let relatedMemberShadows: [String: Set<String>]
    let importedFoundation: Bool
    let severity: Severity

    init(
        context: LintContext, evidence: TCAMacroEvidence, reducerNames: Set<String>,
        relatedMemberShadows: [String: Set<String>], importedFoundation: Bool, severity: Severity
    ) {
        self.context = context
        self.evidence = evidence
        self.reducerNames = reducerNames
        self.relatedMemberShadows = relatedMemberShadows
        self.importedFoundation = importedFoundation
        self.severity = severity
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        guard !SyntaxBindingEvidence.hasModifier(node.modifiers, ["static", "class"]),
              let state = SyntaxBindingEvidence.enclosingGroup(of: node)?.as(StructDeclSyntax.self),
              isReducerState(state)
        else { return .visitChildren }
        for binding in node.bindings where SyntaxBindingEvidence.isStored(binding) {
            guard let api = nondeterministicAPI(binding) else { continue }
            context.report(
                on: binding,
                message: "Stored reducer State default \(api) is nondeterministic. Inject the date/UUID or supply an explicit value when constructing State so tests can control it.",
                severity: severity
            )
        }
        return .visitChildren
    }

    private func isReducerState(_ state: StructDeclSyntax) -> Bool {
        guard state.name.text == "State" || state.attributes.contains(where: {
            $0.as(AttributeSyntax.self).map { evidence.matches($0, name: "ObservableState") } == true
        }), let parent = SyntaxBindingEvidence.enclosingGroup(of: state) else {
            return false
        }
        if !parent.is(ExtensionDeclSyntax.self),
           let group = parent.asProtocol(DeclGroupSyntax.self), evidence.isReducer(group) { return true }
        guard let name = ReducerSyntaxContext.qualifiedName(of: parent) else { return false }
        // An original State can belong to a same-file conformance extension, and a
        // separate State declaration can belong to the original reducer. Ambiguous
        // conditional alternatives are deliberately not considered a proven identity.
        return reducerNames.contains(name)
    }

    private func nondeterministicAPI(_ binding: PatternBindingSyntax) -> String? {
        guard let initializer = binding.initializer?.value else { return nil }
        if let call = initializer.as(FunctionCallExprSyntax.self),
           call.arguments.isEmpty, call.trailingClosure == nil, call.additionalTrailingClosures.isEmpty,
           let spelling = SyntaxBindingEvidence.expressionName(call.calledExpression),
           isFoundationType(spelling, at: call),
           ["Date", "Foundation.Date", "UUID", "Foundation.UUID"].contains(spelling) {
            return "\(spelling)()"
        }
        guard let member = initializer.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "now" else {
            return nil
        }
        let spelling: String?
        if let base = member.base {
            spelling = SyntaxBindingEvidence.expressionName(base)
        } else {
            spelling = binding.typeAnnotation.flatMap { SyntaxBindingEvidence.typeName($0.type) }
        }
        guard let spelling, ["Date", "Foundation.Date"].contains(spelling),
              isFoundationType(spelling, at: member) else { return nil }
        return "\(spelling).now"
    }

    private func isFoundationType(_ spelling: String, at node: some SyntaxProtocol) -> Bool {
        if spelling.hasPrefix("Foundation.") {
            return !isShadowed("Foundation", at: node)
        }
        return importedFoundation && !isShadowed(spelling, at: node)
    }

    private func isShadowed(_ name: String, at node: some SyntaxProtocol) -> Bool {
        if SyntaxBindingEvidence.isShadowed(name, at: node) { return true }
        var parent = node.parent
        while let syntax = parent {
            if syntax.asProtocol(DeclGroupSyntax.self) != nil,
               let qualified = ReducerSyntaxContext.qualifiedName(of: syntax),
               relatedMemberShadows[qualified]?.contains(name) == true {
                return true
            }
            parent = syntax.parent
        }
        return false
    }
}
