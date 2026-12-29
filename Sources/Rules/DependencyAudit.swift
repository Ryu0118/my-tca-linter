import Foundation
import SwiftParser
import SwiftSyntax

/// A source snapshot. Parsing is deliberately independent of the regular, cached per-file rules.
public struct DependencyAuditSource: Sendable {
    public let path: String
    public let text: String

    public init(path: String, text: String) {
        self.path = path
        self.text = text
    }
}

/// Advisory evidence, not a proof about dynamic dependency resolution.
public struct DependencyAuditFinding: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable { case missingOverride, unknown }
    public let kind: Kind
    public let path: String
    public let line: Int
    public let message: String
}

public struct DependencyAuditReport: Sendable, Codable {
    public fileprivate(set) var findings: [DependencyAuditFinding] = []
    public fileprivate(set) var testFunctions = 0
    public fileprivate(set) var withActionEvidence = 0
    public fileprivate(set) var withoutActionEvidence = 0
    public fileprivate(set) var checked = 0
    public fileprivate(set) var overridden = 0
    public fileprivate(set) var missing = 0
    public fileprivate(set) var unknown = 0
}

public enum DependencyAudit {
    /// Inspect current reducer sources against each test's explicitly identifiable action and fixture.
    /// Unknown action paths or inherited fixtures are never reported as missing injections.
    public static func inspect(
        sources: [DependencyAuditSource],
        tests: [DependencyAuditSource]
    ) -> DependencyAuditReport {
        let index = SourceIndex(sources: sources)
        let reducerCounts = Dictionary(grouping: index.reducers, by: { $0 })
        let calls = Dictionary(grouping: index.calls, by: { $0.key.reducer })
        let ambiguousReducers = index.ambiguousReducers
        // Gather suite setup and uses in one parse per file. Retain only compact
        // indexes, not every test AST, while resolving cross-file setup.
        let suiteSetup = SuiteSetupCollector()
        let testNestedTypes = NestedTypeCollector()
        let testIndexes = tests.map { source in
            let file = Parser.parse(source: source.text)
            suiteSetup.walk(file)
            testNestedTypes.walk(file)
            return TestIndex(source, file: file)
        }
        let nestedTypeOwners = index.nestedTypeOwners.merging(testNestedTypes.ownersByName) { $0.union($1) }
        var report = DependencyAuditReport()
        for index in testIndexes {
            report.testFunctions += index.testFunctions
            report.withActionEvidence += index.withActionEvidence
            report.withoutActionEvidence += index.testFunctions - index.withActionEvidence
            for use in index.uses {
                let context = "\(use.testName): \(use.action ?? "unresolved action")"
                func finding(_ kind: DependencyAuditFinding.Kind, _ message: String) -> DependencyAuditFinding {
                    DependencyAuditFinding(kind: kind, path: index.path, line: use.line, message: "\(context): \(message)")
                }
                guard let reducer = use.reducer, reducerCounts[reducer]?.count == 1,
                      !ambiguousReducers.contains(reducer),
                      nestedTypeOwners[reducer]?.contains(where: { isWithin(use.owner, $0) }) != true,
                      let action = use.action else {
                    report.unknown += 1
                    report.findings.append(finding(.unknown, "Could not resolve the TestStore reducer or action in supplied sources."))
                    continue
                }
                let uncertainFixture = use.fixture.unknown
                    || suiteSetup.owners.contains(where: { isWithin(use.owner, $0) })
                let allCalls = calls[reducer] ?? []
                let applicable = allCalls.filter { $0.key.action == action }
                var seen = Set<Endpoint>()
                // Check certain access paths before uncertain paths to avoid double counting an endpoint.
                for call in applicable.sorted(by: { $0.certain && !$1.certain })
                    where seen.insert(call.key.endpoint).inserted {
                    let endpoint = call.key.endpoint
                    let label = "\(endpoint.description) (\(reducer))"
                    if use.fixture.overrides.contains(endpoint) ||
                        (endpoint.name.isEmpty && use.fixture.wholeClients.contains(endpoint.client)) {
                        report.checked += 1
                        report.overridden += 1
                    } else if !call.certain || uncertainFixture ||
                        use.fixture.wholeClients.contains(endpoint.client) ||
                        use.fixture.wholeClients.contains(where: { $0.kind != endpoint.client.kind }) ||
                        use.fixture.overrides.contains(where: {
                            $0.client.kind != endpoint.client.kind && $0.name == endpoint.name
                        }) {
                        report.unknown += 1
                        report.findings.append(finding(.unknown, "\(label): injection could not be verified statically."))
                    } else {
                        report.checked += 1
                        report.missing += 1
                        report.findings.append(finding(.missingOverride, "\(label): no explicit injection before this \(use.operation); check inherited defaults."))
                    }
                }
                let unresolved = Set(allCalls.filter { $0.key.action == nil }.map { $0.key.endpoint.description }).sorted()
                if !unresolved.isEmpty {
                    report.unknown += 1
                    report.findings.append(finding(.unknown, "\(reducer) has unassociated dependency accesses: \(unresolved.joined(separator: ", ")). Check helper and child action paths."))
                }
                if applicable.isEmpty && uncertainFixture {
                    report.unknown += 1
                    report.findings.append(finding(.unknown, "TestStore fixture or dependency scope could not be resolved."))
                }
            }
        }
        return report
    }
}

private struct Client: Hashable {
    enum Kind: Hashable { case keyPath, type }
    let kind: Kind
    let name: String
}

private struct Endpoint: Hashable {
    let client: Client
    let name: String
    var description: String { name.isEmpty ? client.name : "\(client.name).\(name)" }
}

private struct CallKey: Hashable {
    let reducer: String
    let action: String?
    let endpoint: Endpoint
}

private struct DependencyCall {
    let key: CallKey
    let line: Int
    let certain: Bool
    let helper: String?
    let certainInHelper: Bool
}

private struct HelperEdge {
    let action: String?
    let caller: String?
    let callee: String
    let certain: Bool
}

/// Only edges to a uniquely declared reducer method are followed. Branching paths stay unknown.
private func associateHelpers(_ raw: [DependencyCall], edges: [HelperEdge]) -> [DependencyCall] {
    struct State: Hashable {
        let action: String
        let helper: String
        let certain: Bool
    }
    var pending = edges.compactMap { edge in
        edge.action.map { State(action: $0, helper: edge.callee, certain: edge.certain) }
    }
    let nested = Dictionary(grouping: edges.filter { $0.action == nil }, by: \.caller)
    let calls = Dictionary(grouping: raw.filter { $0.key.action == nil }, by: \.helper)
    var found = Set<State>()
    var associated = Set<String>()
    var resolved: [DependencyCall] = []
    while let state = pending.popLast() {
        guard found.insert(state).inserted else { continue }
        associated.insert(state.helper)
        for access in calls[state.helper] ?? [] {
            resolved.append(DependencyCall(
                key: CallKey(reducer: access.key.reducer, action: state.action, endpoint: access.key.endpoint),
                line: access.line, certain: state.certain && access.certainInHelper,
                helper: state.helper, certainInHelper: access.certainInHelper
            ))
        }
        for edge in nested[state.helper] ?? [] {
            pending.append(State(action: state.action, helper: edge.callee, certain: state.certain && edge.certain))
        }
    }
    return raw.filter { $0.key.action != nil || !associated.contains($0.helper ?? "") } + resolved
}

private func name(_ expr: ExprSyntax) -> String? {
    expr.as(DeclReferenceExprSyntax.self)?.baseName.text
}

private func member(_ expr: ExprSyntax) -> (base: ExprSyntax, name: String)? {
    guard let access = expr.as(MemberAccessExprSyntax.self), let base = access.base else { return nil }
    return (base, access.declName.baseName.text)
}

private func typeName(_ expr: ExprSyntax) -> String? {
    if let value = name(expr) { return value }
    if let m = member(expr), let base = typeName(m.base) { return base + "." + m.name }
    return nil
}

private func typedClient(_ expr: ExprSyntax) -> Client? {
    guard let m = member(expr), m.name == "self", let type = typeName(m.base) else { return nil }
    return Client(kind: .type, name: type)
}

private func attribute(_ attributes: AttributeListSyntax, named wanted: String) -> AttributeSyntax? {
    attributes.compactMap { $0.as(AttributeSyntax.self) }.first { $0.attributeName.trimmedDescription == wanted }
}

private func keyPathNames(_ expression: ExprSyntax) -> [String]? {
    guard let keyPath = expression.as(KeyPathExprSyntax.self), keyPath.root == nil else { return nil }
    let names = keyPath.components.compactMap {
        $0.component.as(KeyPathPropertyComponentSyntax.self)?.declName.baseName.text
    }
    return names.count == keyPath.components.count && !names.isEmpty ? names : nil
}

private func dependency(_ variable: VariableDeclSyntax) -> (alias: String, binding: Endpoint)? {
    guard let attr = attribute(variable.attributes, named: "Dependency"),
          let argument = attr.arguments?.as(LabeledExprListSyntax.self)?.first?.expression,
          variable.bindings.count == 1,
          let alias = variable.bindings.first?.pattern.as(IdentifierPatternSyntax.self)?.identifier.text
    else { return nil }
    if let type = typedClient(argument) {
        return (alias, Endpoint(client: type, name: ""))
    }
    if let names = keyPathNames(argument), let first = names.first {
        return (alias, Endpoint(client: Client(kind: .keyPath, name: first), name: names.dropFirst().joined(separator: ".")))
    }
    return nil
}

/// Only syntactically identifiable enum action shapes are resolved, e.g. .view(.onAppear).
/// The dotted form also matches a CaseKeyPath in a receive assertion.
private func actionName(_ expr: ExprSyntax) -> String? {
    if let names = keyPathNames(expr) { return "." + names.joined(separator: ".") }
    if let m = expr.as(MemberAccessExprSyntax.self), m.base == nil {
        return "." + m.declName.baseName.text
    }
    if let call = expr.as(FunctionCallExprSyntax.self), call.trailingClosure == nil,
       let value = actionName(call.calledExpression) {
        if call.arguments.count == 1, call.arguments.first?.label == nil,
           let first = call.arguments.first, let nested = actionName(first.expression) {
            return value + nested
        }
        // Preserve a case name with explicit payloads, without interpreting payload values.
        return value
    }
    return nil
}

private func patternAction(_ pattern: PatternSyntax) -> String? {
    if let binding = pattern.as(ValueBindingPatternSyntax.self) { return patternAction(binding.pattern) }
    return pattern.as(ExpressionPatternSyntax.self).flatMap { actionName($0.expression) }
}

private func exactActionPattern(_ pattern: PatternSyntax) -> Bool {
    guard let expression = pattern.as(ExpressionPatternSyntax.self)?.expression else { return false }
    func exact(_ value: ExprSyntax) -> Bool {
        if let member = value.as(MemberAccessExprSyntax.self) { return member.base == nil }
        if let call = value.as(FunctionCallExprSyntax.self), call.arguments.count == 1,
           call.arguments.first?.label == nil, call.trailingClosure == nil,
           let first = call.arguments.first {
            return exact(call.calledExpression) && exact(first.expression)
        }
        return false
    }
    return exact(expression)
}

private func unwrap(_ expr: ExprSyntax) -> ExprSyntax {
    if let awaited = expr.as(AwaitExprSyntax.self) { return unwrap(awaited.expression) }
    if let tried = expr.as(TryExprSyntax.self) { return unwrap(tried.expression) }
    if let sequence = expr.as(SequenceExprSyntax.self), isDirectAssignment(sequence),
       let value = sequence.elements.last { return unwrap(value) }
    return expr
}

private func isDirectAssignment(_ sequence: SequenceExprSyntax) -> Bool {
    sequence.elements.count == 3 &&
        sequence.elements.first.map {
            $0.is(DiscardAssignmentExprSyntax.self) || $0.is(MemberAccessExprSyntax.self) ||
                $0.is(DeclReferenceExprSyntax.self)
        } == true &&
        sequence.elements.dropFirst().first?.is(AssignmentExprSyntax.self) == true
}

private func straightLine(_ item: CodeBlockItemSyntax) -> Bool {
    if item.item.as(VariableDeclSyntax.self) != nil { return true }
    guard let expression = item.item.as(ExprSyntax.self) else { return false }
    return expression.is(SequenceExprSyntax.self) && expression.as(SequenceExprSyntax.self).map(isDirectAssignment) == true ||
        unwrap(expression).is(FunctionCallExprSyntax.self)
}

private struct SourceIndex {
    let calls: [DependencyCall]
    let reducers: [String]
    let ambiguousReducers: Set<String>
    let nestedTypeOwners: [String: Set<String>]

    init(sources: [DependencyAuditSource]) {
        let snapshots = sources.map { source in
            let file = Parser.parse(source: source.text)
            return (file: file, converter: SourceLocationConverter(fileName: source.path, tree: file))
        }
        let nested = NestedTypeCollector()
        for snapshot in snapshots {
            nested.walk(snapshot.file)
        }
        nestedTypeOwners = nested.ownersByName
        let declarations = snapshots.flatMap { snapshot in
            snapshot.file.statements.compactMap { item in
                item.item.as(StructDeclSyntax.self).map { ($0, snapshot.converter) }
            }
        }
        let nominalNames = snapshots.flatMap { snapshot in
            snapshot.file.statements.compactMap { item -> String? in
                let syntax = item.item
                if let type = syntax.as(StructDeclSyntax.self) { return type.name.text }
                if let type = syntax.as(EnumDeclSyntax.self) { return type.name.text }
                if let type = syntax.as(ClassDeclSyntax.self) { return type.name.text }
                if let type = syntax.as(ActorDeclSyntax.self) { return type.name.text }
                if let type = syntax.as(ProtocolDeclSyntax.self) { return type.name.text }
                return syntax.as(TypeAliasDeclSyntax.self)?.name.text
            }
        }
        let ambiguous = Set(Dictionary(grouping: nominalNames, by: { $0 })
            .filter { $0.value.count > 1 }.keys)
        let extensions = snapshots.flatMap { snapshot in
            snapshot.file.statements.compactMap { item in
                item.item.as(ExtensionDeclSyntax.self).map { ($0, snapshot.converter) }
            }
        }
        var result: [DependencyCall] = []
        var names: [String] = []
        for (declaration, converter) in declarations {
            let reducer = declaration.name.text
            guard attribute(declaration.attributes, named: "Reducer") != nil ||
                      declaration.inheritanceClause?.inheritedTypes.contains(where: {
                          ["Reducer", "ReducerProtocol"].contains($0.type.trimmedDescription)
                      }) == true else { continue }
            names.append(reducer)
            // Unqualified extension names cannot be safely resolved when duplicate types are supplied.
            guard !ambiguous.contains(reducer) else { continue }
            let aliases = declaration.memberBlock.members
                .compactMap { $0.decl.as(VariableDeclSyntax.self) }.compactMap(dependency)
            let grouped = Dictionary(grouping: aliases, by: \.alias)
            let unique = grouped.compactMapValues { $0.count == 1 ? $0.first?.binding : nil }
            guard !unique.isEmpty else { continue }
            let matching = extensions.filter {
                $0.0.extendedType.trimmedDescription == reducer && $0.0.genericWhereClause == nil
            }
            let methods = ([declaration.memberBlock] + matching.map { $0.0.memberBlock })
                .flatMap { $0.members.compactMap { $0.decl.as(FunctionDeclSyntax.self) } }
            let groups = Dictionary(grouping: methods, by: { $0.name.text })
            let helpers = Set(groups.filter { $0.value.count == 1 }.keys)
            let visitor = DependencyCallVisitor(reducer: reducer, aliases: unique, helpers: helpers, converter: converter)
            visitor.walk(declaration.memberBlock)
            var raw = visitor.calls
            var edges = visitor.edges
            for (ext, extConverter) in matching {
                let extVisitor = DependencyCallVisitor(reducer: reducer, aliases: unique, helpers: helpers, converter: extConverter)
                extVisitor.walk(ext.memberBlock)
                raw.append(contentsOf: extVisitor.calls)
                edges.append(contentsOf: extVisitor.edges)
            }
            result.append(contentsOf: associateHelpers(raw, edges: edges))

        }
        calls = result
        reducers = names
        ambiguousReducers = ambiguous
    }
}

private final class DependencyCallVisitor: SyntaxVisitor {
    let reducer: String
    let aliases: [String: Endpoint]
    let helpers: Set<String>
    let converter: SourceLocationConverter
    var calls: [DependencyCall] = []
    var edges: [HelperEdge] = []

    init(reducer: String, aliases: [String: Endpoint], helpers: Set<String>, converter: SourceLocationConverter) {
        self.reducer = reducer
        self.aliases = aliases
        self.helpers = helpers
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: KeyPathExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        recordAccess(node.calledExpression, at: Syntax(node))
        let explicitSelf = member(node.calledExpression).flatMap { name($0.base) == "self" ? $0.name : nil }
        if let callee = explicitSelf ?? name(node.calledExpression), helpers.contains(callee),
           explicitSelf != nil || !isShadowed(callee, at: Syntax(node)) {
            let direct = directAction(of: Syntax(node), receiver: callee)
            let action = direct ?? containingAction(of: Syntax(node))
            let caller = enclosingHelper(of: Syntax(node))
            if action != nil || caller != nil {
                edges.append(HelperEdge(action: action, caller: caller, callee: callee,
                    certain: direct != nil || (caller != nil && directHelperPath(of: Syntax(node)))))
            }
        }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        if !isReceiver(Syntax(node)) { recordAccess(ExprSyntax(node), at: Syntax(node)) }
        return .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        if !isReceiver(Syntax(node)), node.parent?.is(MemberAccessExprSyntax.self) != true {
            recordAccess(ExprSyntax(node), at: Syntax(node))
        }
        return .visitChildren
    }

    private func isReceiver(_ node: Syntax) -> Bool {
        if let call = node.parent?.as(FunctionCallExprSyntax.self), call.calledExpression.id == node.id { return true }
        if let access = node.parent?.as(MemberAccessExprSyntax.self), access.base?.id == node.id { return true }
        return false
    }

    private func recordAccess(_ expression: ExprSyntax, at node: Syntax) {
        var expr = expression
        var components: [String] = []
        while let access = member(expr) {
            components.insert(access.name, at: 0)
            expr = access.base
        }
        let isSelf = name(expr) == "self"
        guard let receiver = isSelf ? components.first : name(expr), let binding = aliases[receiver],
              isSelf || !isShadowed(receiver, at: node) else { return }
        if isSelf { components.removeFirst() }
        let path = ([binding.name].filter { !$0.isEmpty } + components).joined(separator: ".")
        let endpoint = Endpoint(client: binding.client, name: path)
        let direct = directAction(of: node, receiver: receiver)
        calls.append(DependencyCall(
            key: CallKey(reducer: reducer, action: direct ?? containingAction(of: node), endpoint: endpoint),
            line: converter.location(for: node.positionAfterSkippingLeadingTrivia).line,
            certain: direct != nil,
            helper: enclosingHelper(of: node),
            certainInHelper: directHelperPath(of: node)
        ))
    }

    private func enclosingHelper(of node: Syntax) -> String? {
        var cursor = node.parent
        while let current = cursor {
            if let function = current.as(FunctionDeclSyntax.self) {
                return helpers.contains(function.name.text) ? function.name.text : nil
            }
            cursor = current.parent
        }
        return nil
    }

    private func directHelperPath(of node: Syntax) -> Bool {
        var current = node
        while let parent = current.parent {
            if let item = parent.as(CodeBlockItemSyntax.self),
               let list = item.parent?.as(CodeBlockItemListSyntax.self),
               let body = list.parent?.as(CodeBlockSyntax.self),
               let method = body.parent?.as(FunctionDeclSyntax.self), helpers.contains(method.name.text) {
                return list.prefix(while: { $0.id != item.id }).allSatisfy(straightLine)
            }
            if parent.is(ExprListSyntax.self),
               let sequence = parent.parent?.as(SequenceExprSyntax.self), isDirectAssignment(sequence),
               sequence.elements.last?.id == current.id {
                current = Syntax(sequence)
                continue
            }
            if !parent.is(CodeBlockItemSyntax.self) && !parent.is(CodeBlockItemListSyntax.self) &&
                !parent.is(TryExprSyntax.self) && !parent.is(AwaitExprSyntax.self) &&
                !parent.is(InitializerClauseSyntax.self) && !parent.is(PatternBindingSyntax.self) &&
                !parent.is(PatternBindingListSyntax.self) && !parent.is(VariableDeclSyntax.self) &&
                !parent.is(ReturnStmtSyntax.self) {
                return false
            }
            current = parent
        }
        return false
    }

    private func isShadowed(_ receiver: String, at node: Syntax) -> Bool {
        var current = node
        while let parent = current.parent {
            if let list = parent.as(CodeBlockItemListSyntax.self),
               list.prefix(while: { $0.position < current.position }).contains(where: { item in
                   if let variable = item.item.as(VariableDeclSyntax.self) {
                       return variable.bindings.contains {
                           hasBindingNamed(receiver, in: $0.pattern)
                       }
                   }
                   if let guardStmt = item.item.as(GuardStmtSyntax.self) {
                       return bindsReceiver(receiver, in: guardStmt.conditions)
                   }
                   return false
               }) {
                return true
            }
            if let conditional = parent.as(IfExprSyntax.self),
               bindsReceiver(receiver, in: conditional.conditions) {
                return true
            }
            if let loop = parent.as(ForStmtSyntax.self),
               hasBindingNamed(receiver, in: loop.pattern) {
                return true
            }
            if let loop = parent.as(WhileStmtSyntax.self),
               bindsReceiver(receiver, in: loop.conditions) {
                return true
            }
            if let switchCase = parent.as(SwitchCaseSyntax.self),
               let label = switchCase.label.as(SwitchCaseLabelSyntax.self),
               label.caseItems.contains(where: { hasBindingNamed(receiver, in: $0.pattern) }) {
                return true
            }
            if let closure = parent.as(ClosureExprSyntax.self),
               closure.signature?.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == receiver }) == true {
                return true
            }
            if let function = parent.as(FunctionDeclSyntax.self),
               function.signature.parameterClause.parameters.contains(where: {
                   ($0.secondName ?? $0.firstName).text == receiver
               }) {
                return true
            }
            current = parent
        }
        return false
    }

    /// An expression such as guard client.isEnabled or case .client does not bind a local.
    private func bindsReceiver(_ receiver: String, in conditions: ConditionElementListSyntax) -> Bool {
        conditions.contains { condition in
            if let binding = condition.condition.as(OptionalBindingConditionSyntax.self) {
                return hasBindingNamed(receiver, in: binding.pattern)
            }
            if let matching = condition.condition.as(MatchingPatternConditionSyntax.self) {
                return hasBindingNamed(receiver, in: matching.pattern)
            }
            return false
        }
    }

    private func hasBindingNamed(_ receiver: String, in pattern: PatternSyntax) -> Bool {
        let visitor = BindingIdentifierVisitor(name: receiver)
        visitor.walk(pattern)
        return visitor.found
    }

    private func topLevelAction(_ switchCase: SwitchCaseSyntax, requireStraightLine: Bool) -> String? {
        guard let label = switchCase.label.as(SwitchCaseLabelSyntax.self),
              label.caseItems.count == 1, let item = label.caseItems.first,
              let action = patternAction(item.pattern),
              let switchExpr = switchCase.parent?.parent?.as(SwitchExprSyntax.self),
              let subject = name(switchExpr.subject)
        else { return nil }
        let switchStatement = switchExpr.parent?.is(ExpressionStmtSyntax.self) == true
            ? switchExpr.parent : Syntax(switchExpr)
        guard let switchItem = switchStatement?.parent?.as(CodeBlockItemSyntax.self),
              let switchItems = switchItem.parent?.as(CodeBlockItemListSyntax.self),
              let closure = switchItems.parent?.as(ClosureExprSyntax.self),
              let call = closure.parent?.as(FunctionCallExprSyntax.self),
              name(call.calledExpression) == "Reduce",
              closure.signature?.parameterClause?.trimmedDescription.split(separator: ",").last?
                .trimmingCharacters(in: .whitespaces) == subject
        else { return nil }
        if requireStraightLine && !switchItems.prefix(while: { $0.id != switchItem.id }).allSatisfy(straightLine) { return nil }
        return action
    }

    private func containingAction(of node: Syntax) -> String? {
        var cursor = node.parent
        while let current = cursor {
            if let switchCase = current.as(SwitchCaseSyntax.self),
               let action = topLevelAction(switchCase, requireStraightLine: false) { return action }
            cursor = current.parent
        }
        return nil
    }

    private func directAction(of node: Syntax, receiver: String) -> String? {
        // A conditional, loop, nested switch or helper can change which calls will run.
        // Match only an unconditional top-level statement in an exact case of Reduce's action switch.
        var current = node
        while let parent = current.parent {
            if let codeItem = parent.as(CodeBlockItemSyntax.self),
               let list = parent.parent?.as(CodeBlockItemListSyntax.self),
               let switchCase = list.parent?.as(SwitchCaseSyntax.self) {
                guard let label = switchCase.label.as(SwitchCaseLabelSyntax.self),
                      label.caseItems.count == 1,
                      let item = label.caseItems.first,
                      item.whereClause == nil, exactActionPattern(item.pattern),
                      let action = patternAction(item.pattern)
                else { return nil }
                guard !list.contains(where: { item in
                    item.item.as(VariableDeclSyntax.self)?.bindings.contains {
                        $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == receiver
                    } == true
                }) else { return nil }
                guard topLevelAction(switchCase, requireStraightLine: true) == action else { return nil }
                // Earlier top-level control flow may exit the case before this call.
                guard list.prefix(while: { $0.id != codeItem.id }).allSatisfy(straightLine) else { return nil }
                return action
            }
            if let closure = parent.as(ClosureExprSyntax.self) {
                guard let effect = closure.parent?.as(FunctionCallExprSyntax.self),
                      effect.trailingClosure?.id == closure.id,
                      effect.calledExpression.as(MemberAccessExprSyntax.self)?.base == nil,
                      effect.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "run",
                      let returnStmt = effect.parent?.as(ReturnStmtSyntax.self),
                      returnStmt.expression?.id == effect.id
                else { return nil }
                // Only the first straight-line statements on this direct .run path are supported.
                guard let closureItems = current.as(CodeBlockItemListSyntax.self),
                      let containing = closureItems.first(where: { $0.position <= node.position && node.endPosition <= $0.endPosition }),
                      closureItems.prefix(while: { $0.id != containing.id }).allSatisfy(straightLine)
                else { return nil }
                current = Syntax(returnStmt)
                continue
            }
            // Do not infer execution through nested call arguments, arbitrary expressions,
            // control flow, optional chains, or closures.
            if parent.is(ExprListSyntax.self),
               let sequence = parent.parent?.as(SequenceExprSyntax.self), isDirectAssignment(sequence),
               sequence.elements.last?.id == current.id {
                current = Syntax(sequence)
                continue
            }
            if !parent.is(CodeBlockItemSyntax.self) && !parent.is(CodeBlockItemListSyntax.self) &&
                !parent.is(TryExprSyntax.self) && !parent.is(AwaitExprSyntax.self) &&
                !parent.is(InitializerClauseSyntax.self) && !parent.is(PatternBindingSyntax.self) &&
                !parent.is(PatternBindingListSyntax.self) && !parent.is(VariableDeclSyntax.self) &&
                !parent.is(ReturnStmtSyntax.self) {
                return nil
            }
            current = parent
        }
        return nil
    }
}

/// IdentifierPatternSyntax represents a binding; enum member names and
/// associated-value labels are expressions/tokens, not local variables.
private final class BindingIdentifierVisitor: SyntaxVisitor {
    let name: String
    var found = false

    init(name: String) {
        self.name = name
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        if node.identifier.text == name { found = true }
        return .skipChildren
    }
}

private struct TestUse {
    let testName: String
    let owner: String
    let reducer: String?
    let action: String?
    let operation: String
    let line: Int
    let fixture: Fixture
}

private struct Fixture {
    var reducer: String?
    var overrides: Set<Endpoint> = []
    var wholeClients: Set<Client> = []
    var unknown = false

    mutating func invalidateEvidence() {
        overrides.removeAll()
        wholeClients.removeAll()
        unknown = true
    }

    mutating func apply(_ other: Fixture) {
        for client in other.wholeClients {
            overrides = overrides.filter { $0.client != client }
            wholeClients.insert(client)
        }
        overrides.formUnion(other.overrides)
        unknown = unknown || other.unknown
    }
}

private func assignment(_ item: CodeBlockItemSyntax) -> ExprSyntax? {
    guard let seq = item.item.as(SequenceExprSyntax.self),
          seq.elements.count == 3, seq.elements.dropFirst().first?.is(AssignmentExprSyntax.self) == true else { return nil }
    return seq.elements.first
}

private func record(_ lhs: ExprSyntax, root: String, in fixture: inout Fixture) -> Bool {
    var expression = lhs
    var components: [String] = []
    while expression.trimmedDescription != root, let access = member(expression) {
        components.insert(access.name, at: 0)
        expression = access.base
    }
    let client: Client
    if expression.trimmedDescription == root, !components.isEmpty {
        client = Client(kind: .keyPath, name: components.removeFirst())
    } else if let subscriptExpr = expression.as(SubscriptCallExprSyntax.self),
              subscriptExpr.calledExpression.trimmedDescription == root,
              subscriptExpr.arguments.count == 1,
              let value = subscriptExpr.arguments.first?.expression,
              let typed = typedClient(value) {
        client = typed
    } else { return false }
    if components.isEmpty {
        fixture.overrides = fixture.overrides.filter { $0.client != client }
        fixture.wholeClients.insert(client)
    } else {
        fixture.overrides.insert(Endpoint(client: client, name: components.joined(separator: ".")))
    }
    return true
}

private func configure(_ closure: ClosureExprSyntax, in fixture: inout Fixture) {
    let root = closure.signature?.parameterClause?.trimmedDescription ?? "$0"
    guard root == "$0" || (!root.isEmpty && root.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }) else {
        fixture.unknown = true
        return
    }
    for item in closure.statements {
        guard let lhs = assignment(item), record(lhs, root: root, in: &fixture) else {
            fixture.unknown = true
            continue
        }
    }
}

/// Recognize the ordinary TestStore initializer and explicit configuration closure.
private func directStore(_ value: ExprSyntax) -> Fixture? {
    let expr = unwrap(value)
    guard let call = expr.as(FunctionCallExprSyntax.self),
          name(call.calledExpression) == "TestStore",
          let reducerExpr = call.trailingClosure?.statements.first?.item.as(FunctionCallExprSyntax.self),
          call.trailingClosure?.statements.count == 1,
          reducerExpr.arguments.isEmpty, reducerExpr.trailingClosure == nil,
          let reducer = name(reducerExpr.calledExpression)
    else { return nil }
    var fixture = Fixture(reducer: reducer)
    let closures = call.additionalTrailingClosures
    if closures.isEmpty { return fixture }
    guard closures.count == 1, let extra = closures.first, extra.label.text == "withDependencies" else {
        fixture.unknown = true
        return fixture
    }
    configure(extra.closure, in: &fixture)
    return fixture
}

private func lexicalOwner(_ node: Syntax) -> String {
    var cursor = node.parent
    var names: [String] = []
    while let current = cursor {
        if let declaration = current.as(StructDeclSyntax.self) { names.insert(declaration.name.text, at: 0) }
        if let declaration = current.as(ClassDeclSyntax.self) { names.insert(declaration.name.text, at: 0) }
        if let declaration = current.as(EnumDeclSyntax.self) { names.insert(declaration.name.text, at: 0) }
        if let declaration = current.as(ActorDeclSyntax.self) { names.insert(declaration.name.text, at: 0) }
        if let declaration = current.as(ExtensionDeclSyntax.self) { names.insert(declaration.extendedType.trimmedDescription, at: 0) }
        cursor = current.parent
    }
    return names.joined(separator: ".")
}

private func isWithin(_ owner: String, _ ancestor: String) -> Bool {
    owner == ancestor || owner.hasPrefix(ancestor + ".")
}

/// Nested names may hide a top-level reducer in an unqualified TestStore
/// initializer. We do not attempt to resolve the nested reducer itself.
private final class NestedTypeCollector: SyntaxVisitor {
    var ownersByName: [String: Set<String>] = [:]

    init() { super.init(viewMode: .sourceAccurate) }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, at: Syntax(node))
        return .visitChildren
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, at: Syntax(node))
        return .visitChildren
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, at: Syntax(node))
        return .visitChildren
    }

    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, at: Syntax(node))
        return .visitChildren
    }

    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, at: Syntax(node))
        return .skipChildren
    }

    override func visit(_ node: CodeBlockSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    private func record(_ name: String, at node: Syntax) {
        let owner = lexicalOwner(node)
        if !owner.isEmpty { ownersByName[name, default: []].insert(owner) }
    }
}

/// A same-named suite in another supplied module may make evidence uncertain,
/// but must not be used to fabricate a definite override or omission.
private final class SuiteSetupCollector: SyntaxVisitor {
    var owners: Set<String> = []

    init() { super.init(viewMode: .sourceAccurate) }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        record(name: node.name.text, at: Syntax(node), attributes: node.attributes, members: node.memberBlock.members)
        return .visitChildren
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        record(name: node.name.text, at: Syntax(node), attributes: node.attributes, members: node.memberBlock.members)
        return .visitChildren
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        record(name: node.name.text, at: Syntax(node), attributes: node.attributes, members: node.memberBlock.members)
        return .visitChildren
    }

    override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
        record(name: node.extendedType.trimmedDescription, at: Syntax(node),
               attributes: node.attributes, members: node.memberBlock.members)
        return .visitChildren
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    private func record(
        name: String, at node: Syntax, attributes: AttributeListSyntax, members: MemberBlockItemListSyntax
    ) {
        guard mayInstallDependencies(attributes: attributes, members: members) else { return }
        let parent = lexicalOwner(node)
        owners.insert(parent.isEmpty ? name : parent + "." + name)
    }
}

private func mayInstallDependencies(
    attributes: AttributeListSyntax?, members: MemberBlockItemListSyntax? = nil
) -> Bool {
    if members?.contains(where: { $0.decl.is(InitializerDeclSyntax.self) }) == true { return true }
    return attributes?.compactMap({ $0.as(AttributeSyntax.self) }).contains { attr in
        ["Suite", "Test", "Testing.Suite", "Testing.Test"].contains(attr.attributeName.trimmedDescription)
            && attr.tokens(viewMode: .sourceAccurate).contains { ["dependency", "dependencies"].contains($0.text) }
    } == true
}

/// Detect alternative return paths without following nested closures or declarations.
private final class FactoryReturnVisitor: SyntaxVisitor {
    var found = false
    init() { super.init(viewMode: .sourceAccurate) }

    override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
        found = true
        return .skipChildren
    }

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

private struct FactoryKey: Hashable {
    let owner: String
    let name: String
}

private final class FactoryCollector: SyntaxVisitor {
    var factories: [FactoryKey: [Fixture?]] = [:]

    init() { super.init(viewMode: .sourceAccurate) }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard let body = node.body else { return .skipChildren }
        var values: [String: Fixture] = [:]
        var result: Fixture?
        var hasAlternativeReturn = false
        for item in body.statements {
            if let variable = item.item.as(VariableDeclSyntax.self), variable.bindings.count == 1,
               let binding = variable.bindings.first,
               let identifier = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
               let expression = binding.initializer?.value,
               let fixture = directStore(expression) {
                values[identifier] = fixture
                continue
            }
            if let lhs = assignment(item) {
                var handled = false
                for key in Array(values.keys) {
                    guard var fixture = values[key] else { continue }
                    if record(lhs, root: key + ".dependencies", in: &fixture) {
                        values[key] = fixture
                        handled = true
                    } else if lhs.trimmedDescription == key + ".exhaustivity" {
                        handled = true
                    }
                }
                if handled { continue }
            }
            if let returned = item.item.as(ReturnStmtSyntax.self)?.expression {
                result = directStore(returned) ?? name(returned).flatMap { values[$0] }
                if hasAlternativeReturn {
                    // These overrides belong only to the last return, not the
                    // unresolved return path selected by the caller.
                    result?.invalidateEvidence()
                }
                break
            }
            if body.statements.count == 1, let expression = item.item.as(ExprSyntax.self) {
                result = directStore(expression)
                break
            }
            // A prior conditional return means the final fixture is not necessarily
            // the one returned at the test call site.
            let returns = FactoryReturnVisitor()
            returns.walk(item)
            hasAlternativeReturn = hasAlternativeReturn || returns.found
            // A statement that can replace or escape a store invalidates its
            // earlier explicit evidence. Later assignments can establish it again.
            let names = Set(item.tokens(viewMode: .sourceAccurate).map(\.text))
            for key in Array(values.keys) {
                if names.contains(key) {
                    values[key]?.invalidateEvidence()
                } else {
                    values[key]?.unknown = true
                }
            }
        }
        let key = FactoryKey(owner: lexicalOwner(Syntax(node)), name: node.name.text)
        factories[key, default: []].append(result)
        return .skipChildren
    }
}

private struct TestIndex {
    let path: String
    let uses: [TestUse]
    let testFunctions: Int
    let withActionEvidence: Int

    init(_ source: DependencyAuditSource, file: SourceFileSyntax) {
        path = source.path
        let factories = FactoryCollector()
        factories.walk(file)
        let visitor = TestVisitor(
            converter: SourceLocationConverter(fileName: source.path, tree: file),
            factories: factories.factories
        )
        visitor.walk(file)
        uses = visitor.uses
        testFunctions = visitor.testFunctions
        withActionEvidence = visitor.withActionEvidence
    }
}

private final class TestVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    let factories: [FactoryKey: [Fixture?]]
    var uses: [TestUse] = []
    var testFunctions = 0
    var withActionEvidence = 0

    init(converter: SourceLocationConverter, factories: [FactoryKey: [Fixture?]]) {
        self.converter = converter
        self.factories = factories
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard attribute(node.attributes, named: "Test") != nil || node.name.text.hasPrefix("test"),
              let body = node.body else { return .skipChildren }
        testFunctions += 1
        let start = uses.count
        let owner = lexicalOwner(Syntax(node))
        var inherited = Fixture()
        inherited.unknown = hasInheritedSetup(in: Syntax(node))
        var stores: [String: Fixture] = [:]
        scan(body.statements, testName: node.name.text, owner: owner, inherited: inherited, stores: &stores)
        if uses[start...].contains(where: { $0.reducer != nil && $0.action != nil }) {
            withActionEvidence += 1
        }
        return .skipChildren
    }

    private func scan(
        _ statements: CodeBlockItemListSyntax,
        testName: String,
        owner: String,
        inherited: Fixture,
        stores: inout [String: Fixture]
    ) {
        var ambient = inherited
        for item in statements {
            if let block = item.item.as(DoStmtSyntax.self), block.catchClauses.isEmpty {
                var local = stores
                scan(block.body.statements, testName: testName, owner: owner, inherited: ambient, stores: &local)
                let names = Set(block.tokens(viewMode: .sourceAccurate).map(\.text))
                for key in Array(stores.keys) where names.contains(key) { stores[key]?.invalidateEvidence() }
                continue
            }
            if let variable = item.item.as(VariableDeclSyntax.self),
               variable.bindings.count == 1, let binding = variable.bindings.first,
               let variableName = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
               let expression = binding.initializer?.value,
               let fixture = store(expression, owner: owner) {
                var combined = ambient
                combined.reducer = fixture.reducer
                combined.apply(fixture)
                stores[variableName] = combined
                continue
            }
            if let lhs = assignment(item) {
                var handled = false
                for key in Array(stores.keys) {
                    guard var fixture = stores[key] else { continue }
                    if record(lhs, root: key + ".dependencies", in: &fixture) {
                        handled = true
                        stores[key] = fixture
                    } else if lhs.trimmedDescription == key + ".exhaustivity" {
                        handled = true
                    }
                }
                if handled { continue }
            }
            if let expression = item.item.as(ExprSyntax.self),
               let call = unwrap(expression).as(FunctionCallExprSyntax.self) {
                // The outer dependency operation is an independent lexical fixture scope.
                if name(call.calledExpression) == "withDependencies",
                   let setup = call.trailingClosure, call.additionalTrailingClosures.count == 1,
                   let operation = call.additionalTrailingClosures.first, operation.label.text == "operation" {
                    var nested = ambient
                    configure(setup, in: &nested)
                    var nestedStores = stores.mapValues { value in
                        var unresolved = value
                        unresolved.unknown = true
                        return unresolved
                    }
                    scan(operation.closure.statements, testName: testName, owner: owner, inherited: nested, stores: &nestedStores)
                    continue
                }
                if let m = member(call.calledExpression), ["send", "receive"].contains(m.name) {
                    let root = typeName(m.base)
                    if let root, let fixture = stores[root] {
                        uses.append(TestUse(
                            testName: testName, owner: owner, reducer: fixture.reducer,
                            action: call.arguments.first.flatMap { actionName($0.expression) },
                            operation: m.name,
                            line: converter.location(for: call.positionAfterSkippingLeadingTrivia).line,
                            fixture: fixture
                        ))
                        continue
                    }
                    if let root, root.lowercased().hasSuffix("store") {
                        uses.append(TestUse(testName: testName, owner: owner, reducer: nil,
                            action: call.arguments.first.flatMap { actionName($0.expression) },
                            operation: m.name,
                            line: converter.location(for: call.positionAfterSkippingLeadingTrivia).line,
                            fixture: Fixture(unknown: true)))
                        continue
                    }
                }
                if let m = member(call.calledExpression), let root = name(m.base), stores[root] != nil,
                   ["finish", "skipReceivedActions", "skipInFlightEffects"].contains(m.name) {
                    continue
                }
                if name(call.calledExpression) == "prepareDependencies" { ambient.unknown = true }
            }
            // An unresolved statement that references a known store may mutate or escape it.
            // Pure declarations and unrelated assertions do not invalidate subsequent direct sends.
            let tokens = Set(item.tokens(viewMode: .sourceAccurate).map(\.text))
            for key in Array(stores.keys) where tokens.contains(key) && !isStateObservation(item, store: key) {
                stores[key]?.invalidateEvidence()
            }
            // Unsupported nested send/receive paths must not silently appear covered.
            if (tokens.contains("send") || tokens.contains("receive")) &&
                tokens.contains(where: { $0.lowercased().hasSuffix("store") || stores[$0] != nil }) {
                uses.append(TestUse(testName: testName, owner: owner, reducer: nil, action: nil, operation: "action",
                    line: converter.location(for: item.positionAfterSkippingLeadingTrivia).line,
                    fixture: Fixture(unknown: true)))
            }
        }
    }

    private func isStateObservation(_ item: CodeBlockItemSyntax, store: String) -> Bool {
        let isVariable = item.item.as(VariableDeclSyntax.self)?.bindingSpecifier.text == "let"
        let isAssertion = item.item.as(MacroExpansionExprSyntax.self).map {
            ["expect", "require"].contains($0.macroName.text)
        } == true
        guard isVariable || isAssertion else { return false }
        let tokens = item.tokens(viewMode: .sourceAccurate).map(\.text)
        let accesses = tokens.indices.filter { tokens[$0] == store }
        return !accesses.isEmpty && accesses.allSatisfy { index in
            index + 2 < tokens.count && tokens[index + 1] == "." && tokens[index + 2] == "state"
        }
    }

    private func store(_ value: ExprSyntax, owner: String) -> Fixture? {
        if let local = directStore(value) { return local }
        guard let call = unwrap(value).as(FunctionCallExprSyntax.self) else { return nil }
        let method = name(call.calledExpression) ?? member(call.calledExpression).flatMap {
            ["self", "Self"].contains(name($0.base) ?? "") ? $0.name : nil
        }
        guard let method, let choices = factories[FactoryKey(owner: owner, name: method)], choices.count == 1 else { return nil }
        guard var fixture = choices[0] else { return nil }
        // Call-site mutator closures can install dependencies not visible to the factory scan.
        if call.trailingClosure != nil || call.arguments.contains(where: { $0.expression.is(ClosureExprSyntax.self) }) {
            fixture.unknown = true
        }
        return fixture
    }

    private func hasInheritedSetup(in node: Syntax) -> Bool {
        var current: Syntax? = node
        while let syntax = current {
            let attributes = syntax.as(StructDeclSyntax.self)?.attributes
                ?? syntax.as(ClassDeclSyntax.self)?.attributes
                ?? syntax.as(EnumDeclSyntax.self)?.attributes
                ?? syntax.as(ExtensionDeclSyntax.self)?.attributes
                ?? syntax.as(FunctionDeclSyntax.self)?.attributes
            let members = syntax.as(StructDeclSyntax.self)?.memberBlock.members
                ?? syntax.as(ClassDeclSyntax.self)?.memberBlock.members
                ?? syntax.as(EnumDeclSyntax.self)?.memberBlock.members
                ?? syntax.as(ExtensionDeclSyntax.self)?.memberBlock.members
            if mayInstallDependencies(attributes: attributes, members: members) { return true }
            current = syntax.parent
        }
        return false
    }
}
