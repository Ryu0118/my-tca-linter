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
public struct DependencyAuditFinding: Sendable, Equatable {
    public let path: String
    public let line: Int
    public let message: String
}

public enum DependencyAudit {
    /// Compare explicit dependency calls in reducer declarations across two revisions of one file.
    /// Tests are optional evidence; unknown fixture setup is never treated as a missing override.
    public static func compare(
        before: DependencyAuditSource,
        after: DependencyAuditSource,
        tests: [DependencyAuditSource]
    ) -> [DependencyAuditFinding] {
        let previous = SourceIndex(source: before)
        let current = SourceIndex(source: after)
        let oldKeys = Set(previous.calls.map(\.key))
        var found = Set<CallKey>()
        let added = current.calls.filter { !oldKeys.contains($0.key) && found.insert($0.key).inserted }
        guard !added.isEmpty else { return [] }
        let testIndexes = tests.map(TestIndex.init)
        var messages: [DependencyAuditFinding] = []
        for call in added {
            messages.append(DependencyAuditFinding(
                path: after.path,
                line: call.line,
                message: "New direct dependency call \(call.key.endpoint.description) in \(call.key.reducer). Review affected tests, including parent reducers."
            ))
            guard let action = call.key.action else { continue }
            for index in testIndexes {
                for use in index.uses where use.reducer == call.key.reducer && use.action == action {
                    guard !use.unknown,
                          !use.overrides.contains(call.key.endpoint),
                          !use.wholeClients.contains(call.key.endpoint.client),
                          !use.wholeClients.contains(where: { $0.kind != call.key.endpoint.client.kind }),
                          !use.overrides.contains(where: {
                              $0.client.kind != call.key.endpoint.client.kind &&
                                  $0.name == call.key.endpoint.name
                          })
                    else { continue }
                    messages.append(DependencyAuditFinding(
                        path: index.path,
                        line: use.line,
                        message: "\(call.key.endpoint.description) has no direct override before this send; check inherited values and fixtures."
                    ))
                }
            }
        }
        return messages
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
    var description: String { "\(client.name).\(name)" }
}

private struct CallKey: Hashable {
    let reducer: String
    let action: String?
    let endpoint: Endpoint
}

private struct DependencyCall {
    let key: CallKey
    let line: Int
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

private func dependency(_ variable: VariableDeclSyntax) -> (alias: String, client: Client)? {
    guard let attr = attribute(variable.attributes, named: "Dependency"),
          let argument = attr.arguments?.as(LabeledExprListSyntax.self)?.first?.expression,
          variable.bindings.count == 1,
          let alias = variable.bindings.first?.pattern.as(IdentifierPatternSyntax.self)?.identifier.text
    else { return nil }
    if let type = typedClient(argument) { return (alias, type) }
    if let keyPath = argument.as(KeyPathExprSyntax.self),
       keyPath.root == nil,
       keyPath.components.count == 1,
       let property = keyPath.components.first?.component.as(KeyPathPropertyComponentSyntax.self) {
        return (alias, Client(kind: .keyPath, name: property.declName.baseName.text))
    }
    return nil
}

/// Only exact, payload-free enum action shapes are resolved, e.g. .view(.onAppear).
private func actionName(_ expr: ExprSyntax) -> String? {
    if let m = expr.as(MemberAccessExprSyntax.self), m.base == nil {
        return "." + m.declName.baseName.text
    }
    if let call = expr.as(FunctionCallExprSyntax.self), call.arguments.count == 1,
       call.arguments.first?.label == nil, call.trailingClosure == nil,
       let first = call.arguments.first, let nested = actionName(first.expression),
       let value = actionName(call.calledExpression) {
        return value + "(" + nested + ")"
    }
    return nil
}

private func unwrap(_ expr: ExprSyntax) -> ExprSyntax {
    if let awaited = expr.as(AwaitExprSyntax.self) { return unwrap(awaited.expression) }
    if let tried = expr.as(TryExprSyntax.self) { return unwrap(tried.expression) }
    if let sequence = expr.as(SequenceExprSyntax.self), isDiscardAssignment(sequence),
       let value = sequence.elements.last { return unwrap(value) }
    return expr
}

private func isDiscardAssignment(_ sequence: SequenceExprSyntax) -> Bool {
    sequence.elements.count == 3 &&
        sequence.elements.first?.is(DiscardAssignmentExprSyntax.self) == true &&
        sequence.elements.dropFirst().first?.is(AssignmentExprSyntax.self) == true
}

private func straightLine(_ item: CodeBlockItemSyntax) -> Bool {
    if item.item.as(VariableDeclSyntax.self) != nil { return true }
    return item.item.as(ExprSyntax.self).map(unwrap)?.is(FunctionCallExprSyntax.self) == true
}

private struct SourceIndex {
    let calls: [DependencyCall]

    init(source: DependencyAuditSource) {
        let file = Parser.parse(source: source.text)
        let converter = SourceLocationConverter(fileName: source.path, tree: file)
        let declarations = file.statements.compactMap { $0.item.as(StructDeclSyntax.self) }
        let groups = Dictionary(grouping: declarations, by: { $0.name.text })
        let extensions = file.statements.compactMap { $0.item.as(ExtensionDeclSyntax.self) }
        var result: [DependencyCall] = []
        for declaration in declarations {
            let reducer = declaration.name.text
            guard groups[reducer]?.count == 1,
                  attribute(declaration.attributes, named: "Reducer") != nil ||
                      declaration.inheritanceClause?.inheritedTypes.contains(where: {
                          ["Reducer", "ReducerProtocol"].contains($0.type.trimmedDescription)
                      }) == true else { continue }
            let aliases = declaration.memberBlock.members
                .compactMap { $0.decl.as(VariableDeclSyntax.self) }.compactMap(dependency)
            let grouped = Dictionary(grouping: aliases, by: \.alias)
            let unique = grouped.compactMapValues { $0.count == 1 ? $0.first?.client : nil }
            guard !unique.isEmpty else { continue }
            let visitor = DependencyCallVisitor(reducer: reducer, aliases: unique, converter: converter)
            visitor.walk(declaration.memberBlock)
            for ext in extensions where ext.extendedType.trimmedDescription == reducer && ext.genericWhereClause == nil {
                visitor.walk(ext.memberBlock)
            }
            result.append(contentsOf: visitor.calls)
        }
        calls = result.sorted { $0.line < $1.line }
    }
}

private final class DependencyCallVisitor: SyntaxVisitor {
    let reducer: String
    let aliases: [String: Client]
    let converter: SourceLocationConverter
    var calls: [DependencyCall] = []

    init(reducer: String, aliases: [String: Client], converter: SourceLocationConverter) {
        self.reducer = reducer
        self.aliases = aliases
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard let m = member(node.calledExpression) else { return .visitChildren }
        let receiver = name(m.base) ?? member(m.base).flatMap { name($0.base) == "self" ? $0.name : nil }
        guard let receiver, let client = aliases[receiver],
              name(m.base) == nil || !isShadowed(receiver, at: node)
        else { return .visitChildren }
        let action = directAction(of: node, receiver: receiver)
        calls.append(DependencyCall(
            key: CallKey(reducer: reducer, action: action, endpoint: Endpoint(client: client, name: m.name)),
            line: converter.location(for: node.positionAfterSkippingLeadingTrivia).line
        ))
        return .visitChildren
    }

    private func isShadowed(_ receiver: String, at node: FunctionCallExprSyntax) -> Bool {
        var current = Syntax(node)
        while let parent = current.parent {
            if let list = parent.as(CodeBlockItemListSyntax.self),
               list.prefix(while: { $0.position < current.position }).contains(where: { item in
                   if let variable = item.item.as(VariableDeclSyntax.self) {
                       return variable.bindings.contains {
                           $0.pattern.tokens(viewMode: .sourceAccurate).contains { $0.text == receiver }
                       }
                   }
                   if let guardStmt = item.item.as(GuardStmtSyntax.self) {
                       return guardStmt.conditions.tokens(viewMode: .sourceAccurate).contains { $0.text == receiver }
                   }
                   return false
               }) {
                return true
            }
            if let conditional = parent.as(IfExprSyntax.self),
               conditional.conditions.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == receiver }) {
                return true
            }
            if let loop = parent.as(ForStmtSyntax.self),
               loop.pattern.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == receiver }) {
                return true
            }
            if let loop = parent.as(WhileStmtSyntax.self),
               loop.conditions.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == receiver }) {
                return true
            }
            if let switchCase = parent.as(SwitchCaseSyntax.self),
               switchCase.label.tokens(viewMode: .sourceAccurate).contains(where: { $0.text == receiver }) {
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

    private func directAction(of node: FunctionCallExprSyntax, receiver: String) -> String? {
        // A conditional, loop, nested switch or helper can change which calls will run.
        // Match only an unconditional top-level statement in an exact case of Reduce's action switch.
        var current = Syntax(node)
        while let parent = current.parent {
            if let codeItem = parent.as(CodeBlockItemSyntax.self),
               let list = parent.parent?.as(CodeBlockItemListSyntax.self),
               let switchCase = list.parent?.as(SwitchCaseSyntax.self) {
                guard let label = switchCase.label.as(SwitchCaseLabelSyntax.self),
                      label.caseItems.count == 1,
                      let item = label.caseItems.first,
                      item.whereClause == nil,
                      let pattern = item.pattern.as(ExpressionPatternSyntax.self),
                      let action = actionName(pattern.expression)
                else { return nil }
                guard !list.contains(where: { item in
                    item.item.as(VariableDeclSyntax.self)?.bindings.contains {
                        $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == receiver
                    } == true
                }) else { return nil }
                // Do not infer a dependency call from a switch in an unrelated helper.
                guard let switchExpr = switchCase.parent?.parent?.as(SwitchExprSyntax.self),
                      let subject = name(switchExpr.subject)
                else { return nil }
                let switchStatement = switchExpr.parent?.is(ExpressionStmtSyntax.self) == true
                    ? switchExpr.parent : Syntax(switchExpr)
                guard let switchItem = switchStatement?.parent?.as(CodeBlockItemSyntax.self),
                      let switchItems = switchItem.parent?.as(CodeBlockItemListSyntax.self),
                      let closure = switchItems.parent?.as(ClosureExprSyntax.self),
                      switchItems.prefix(while: { $0.id != switchItem.id }).allSatisfy(straightLine),
                      let call = closure.parent?.as(FunctionCallExprSyntax.self),
                      name(call.calledExpression) == "Reduce",
                      closure.signature?.parameterClause?.trimmedDescription.split(separator: ",").last?
                        .trimmingCharacters(in: .whitespaces) == subject
                else { return nil }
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
               let sequence = parent.parent?.as(SequenceExprSyntax.self), isDiscardAssignment(sequence),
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

private struct TestUse {
    let reducer: String
    let action: String
    let line: Int
    let overrides: Set<Endpoint>
    let wholeClients: Set<Client>
    let unknown: Bool
}

private struct Fixture {
    let reducer: String
    var overrides: Set<Endpoint> = []
    var wholeClients: Set<Client> = []
    var unknown = false
}

private func assignment(_ item: CodeBlockItemSyntax) -> ExprSyntax? {
    // Parser.parse preserves assignment as a sequence (lhs, '=', rhs).
    guard let seq = item.item.as(SequenceExprSyntax.self),
          seq.elements.count == 3, seq.elements.dropFirst().first?.is(AssignmentExprSyntax.self) == true else { return nil }
    return seq.elements.first
}

private func record(_ lhs: ExprSyntax, root: String, in fixture: inout Fixture) -> Bool {
    // root.foo.bar, root[Foo.self].bar, and wholesale client assignments are distinct.
    func client(_ expr: ExprSyntax) -> Client? {
        if let m = member(expr), m.base.trimmedDescription == root {
            return Client(kind: .keyPath, name: m.name)
        }
        if let subscriptExpr = expr.as(SubscriptCallExprSyntax.self),
           subscriptExpr.calledExpression.trimmedDescription == root,
           subscriptExpr.arguments.count == 1,
           let value = subscriptExpr.arguments.first?.expression {
            return typedClient(value)
        }
        return nil
    }
    if let m = member(lhs), let c = client(m.base) {
        fixture.overrides.insert(Endpoint(client: c, name: m.name))
        return true
    }
    if let c = client(lhs) {
        fixture.wholeClients.insert(c)
        return true
    }
    return false
}

private struct TestIndex {
    let path: String
    let uses: [TestUse]

    init(_ source: DependencyAuditSource) {
        path = source.path
        let file = Parser.parse(source: source.text)
        let visitor = TestVisitor(converter: SourceLocationConverter(fileName: source.path, tree: file))
        visitor.walk(file)
        uses = visitor.uses
    }
}

private final class TestVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    var uses: [TestUse] = []

    init(converter: SourceLocationConverter) {
        self.converter = converter
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        guard attribute(node.attributes, named: "Test") != nil || node.name.text.hasPrefix("test"),
              let body = node.body else { return .skipChildren }
        var stores: [String: Fixture] = [:]
        let inheritedSetup = hasDependencyTrait(in: Syntax(node))
        for item in body.statements {
            if let variable = item.item.as(VariableDeclSyntax.self),
               variable.bindings.count == 1,
               let binding = variable.bindings.first,
               let variableName = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
               let value = binding.initializer?.value,
               let fixture = testStore(value) {
                var fixture = fixture
                fixture.unknown = fixture.unknown || inheritedSetup
                stores[variableName] = fixture
                continue
            }
            if let lhs = assignment(item) {
                var handled = false
                for key in Array(stores.keys) {
                    guard var fixture = stores[key] else { continue }
                    if record(lhs, root: key + ".dependencies", in: &fixture) {
                        handled = true
                        stores[key] = fixture
                    }
                }
                if handled { continue }
            }
            if let call = unwrappedCall(item), let m = member(call.calledExpression),
               let store = name(m.base), let fixture = stores[store],
               m.name == "send", let first = call.arguments.first, let action = actionName(first.expression) {
                uses.append(TestUse(
                    reducer: fixture.reducer, action: action,
                    line: converter.location(for: call.positionAfterSkippingLeadingTrivia).line,
                    overrides: fixture.overrides, wholeClients: fixture.wholeClients, unknown: fixture.unknown
                ))
                // Effects, callbacks and state-dependent later sends are not statically resolved.
                stores[store]?.unknown = true
                continue
            }
            // Any nontrivial statement after construction could mutate dependencies indirectly.
            // Do not invent a missing override on a later send.
            for key in Array(stores.keys) { stores[key]?.unknown = true }
        }
        return .skipChildren
    }

    private func hasDependencyTrait(in node: Syntax) -> Bool {
        var current: Syntax? = node
        while let syntax = current {
            let attributes = syntax.as(StructDeclSyntax.self)?.attributes
                ?? syntax.as(ClassDeclSyntax.self)?.attributes
                ?? syntax.as(FunctionDeclSyntax.self)?.attributes
            if let attributes {
                for attr in attributes.compactMap({ $0.as(AttributeSyntax.self) })
                    where ["Suite", "Test"].contains(attr.attributeName.trimmedDescription) {
                    if attr.tokens(viewMode: .sourceAccurate).contains(where: {
                        ["dependency", "dependencies"].contains($0.text)
                    }) {
                        return true
                    }
                }
            }
            current = syntax.parent
        }
        return false
    }

    private func unwrappedCall(_ item: CodeBlockItemSyntax) -> FunctionCallExprSyntax? {
        guard var expr = item.item.as(ExprSyntax.self) else { return nil }
        if let awaited = expr.as(AwaitExprSyntax.self) { expr = awaited.expression }
        return expr.as(FunctionCallExprSyntax.self)
    }

    private func testStore(_ value: ExprSyntax) -> Fixture? {
        let expr = value.as(AwaitExprSyntax.self)?.expression ?? value
        guard let call = expr.as(FunctionCallExprSyntax.self),
              name(call.calledExpression) == "TestStore",
              let reducerExpr = call.trailingClosure?.statements.first?.item.as(FunctionCallExprSyntax.self),
              call.trailingClosure?.statements.count == 1,
              reducerExpr.arguments.isEmpty, reducerExpr.trailingClosure == nil,
              let reducer = name(reducerExpr.calledExpression)
        else { return nil }
        var fixture = Fixture(reducer: reducer)
        let closures = call.additionalTrailingClosures
        guard closures.count == 1, let extra = closures.first, extra.label.text == "withDependencies" else {
            fixture.unknown = true
            return fixture
        }
        let closure = extra.closure
        let root = closure.signature?.parameterClause?.trimmedDescription ?? "$0"
        guard root == "$0" || (!root.isEmpty && root.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }) else {
            fixture.unknown = true
            return fixture
        }
        for item in closure.statements {
            guard let lhs = assignment(item), record(lhs, root: root, in: &fixture) else {
                fixture.unknown = true
                break
            }
        }
        return fixture
    }
}
