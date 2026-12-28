import SwiftASTLint
import SwiftSyntax

struct TCAExplicitReduceTypesInCompositionArguments: Codable, Sendable {
    var minModifierChain = 6
    var minLargeSwitchModifierChain = 3
    var minActionSwitchCases = 40
    var severity: Severity = .error

    init() {}

    enum CodingKeys: String, CodingKey {
        case minModifierChain = "min_modifier_chain"
        case minLargeSwitchModifierChain = "min_large_switch_modifier_chain"
        case minActionSwitchCases = "min_action_switch_cases"
        case severity
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        minModifierChain = try container.decodeIfPresent(Int.self, forKey: .minModifierChain)
            ?? minModifierChain
        minLargeSwitchModifierChain = try container.decodeIfPresent(Int.self, forKey: .minLargeSwitchModifierChain)
            ?? minLargeSwitchModifierChain
        minActionSwitchCases = try container.decodeIfPresent(Int.self, forKey: .minActionSwitchCases)
            ?? minActionSwitchCases
        severity = try container.decodeIfPresent(Severity.self, forKey: .severity) ?? severity
        guard minModifierChain > 0, minLargeSwitchModifierChain > 0, minActionSwitchCases > 0 else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "Composition thresholds must be positive."
            ))
        }
    }
}

/// Requires an explicit typing boundary for high-risk inferred Reduce closure compositions.
/// The thresholds identify source structures, not measured compiler time. Do not change child
/// ordering or replace the composed body with a direct reduce(into:action:) implementation.
let tcaExplicitReduceTypesInCompositionRule = ParameterizedRule(
    id: "tca-explicit-reduce-types-in-composition",
    description: "Requires explicit Reduce types in large inferred .ifLet compositions.",
    defaultArguments: TCAExplicitReduceTypesInCompositionArguments()
) { file, context, arguments in
    let visitor = ReduceCompositionVisitor(
        context: context, reducerContext: ReducerSyntaxContext(file: file), arguments: arguments
    )
    visitor.walk(file)
}

private final class ReduceCompositionVisitor: SyntaxVisitor {
    private let context: LintContext
    private let reducerContext: ReducerSyntaxContext
    private let arguments: TCAExplicitReduceTypesInCompositionArguments

    init(
        context: LintContext,
        reducerContext: ReducerSyntaxContext,
        arguments: TCAExplicitReduceTypesInCompositionArguments
    ) {
        self.context = context
        self.reducerContext = reducerContext
        self.arguments = arguments
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        guard ReducerSyntaxContext.isReduceCall(node),
              !hasExplicitGenericTypes(node),
              let closure = reduceClosure(node),
              !hasTypedParameters(closure),
              reducerContext.reducerName(containing: node) != nil,
              !hasLocalReduceShadow(node) else {
            return .visitChildren
        }

        let modifierCount = ifLetChainLength(node)
        // Below both thresholds an action switch cannot change the result.
        guard modifierCount >= min(arguments.minModifierChain, arguments.minLargeSwitchModifierChain) else {
            return .visitChildren
        }

        let switchCases = maxActionSwitchCases(closure)
        if modifierCount >= arguments.minModifierChain
            || (modifierCount >= arguments.minLargeSwitchModifierChain && switchCases >= arguments.minActionSwitchCases) {
            context.report(
                on: node.calledExpression,
                message: "Inferred Reduce closure with \(modifierCount) chained .ifLet calls "
                    + "and \(switchCases) action switch arms can be expensive to type-check. "
                    + "Specify Reduce<State, Action> with the appropriate types, or use a typed helper function; preserve modifier order.",
                severity: arguments.severity
            )
        }
        return .visitChildren
    }

    private func reduceClosure(_ call: FunctionCallExprSyntax) -> ClosureExprSyntax? {
        if let closure = call.trailingClosure, call.arguments.isEmpty {
            return closure
        }
        guard call.arguments.count == 1 else { return nil }
        return call.arguments.first?.expression.as(ClosureExprSyntax.self)
    }

    private func hasExplicitGenericTypes(_ call: FunctionCallExprSyntax) -> Bool {
        guard let arguments = call.calledExpression.as(GenericSpecializationExprSyntax.self)?
            .genericArgumentClause.arguments, arguments.count == 2 else { return false }
        return arguments.allSatisfy {
            $0.argument.as(TypeSyntax.self).map(isExplicitType) ?? false
        }
    }

    private func isExplicitType(_ type: TypeSyntax) -> Bool {
        !type.hasError && !containsTypePlaceholder(Syntax(type))
    }

    private func containsTypePlaceholder(_ syntax: Syntax) -> Bool {
        if syntax.as(IdentifierTypeSyntax.self)?.name.text == "_" { return true }
        return syntax.children(viewMode: .sourceAccurate).contains(where: containsTypePlaceholder)
    }

    private func hasTypedParameters(_ closure: ClosureExprSyntax) -> Bool {
        guard let parameters = closure.signature?.parameterClause?
            .as(ClosureParameterClauseSyntax.self)?.parameters,
            parameters.count == 2 else { return false }
        return parameters.allSatisfy { $0.type.map(isExplicitType) ?? false }
    }

    // Unqualified Reduce can refer to an unrelated local function, value, parameter or
    // member. Skip obvious lexical shadows; qualified TCA calls are unaffected.
    private func hasLocalReduceShadow(_ call: FunctionCallExprSyntax) -> Bool {
        let callee = call.calledExpression.as(GenericSpecializationExprSyntax.self)?.expression
            ?? call.calledExpression
        guard callee.is(DeclReferenceExprSyntax.self) else { return false }
        var parent = call.parent
        while let syntax = parent {
            if let items = syntax.as(CodeBlockItemListSyntax.self),
               syntax.parent?.is(SourceFileSyntax.self) != true,
               items.contains(where: { item in
                   item.item.as(DeclSyntax.self).map(declaresReduce) ?? false
               }) {
                return true
            }
            if let members = syntax.as(MemberBlockItemListSyntax.self),
               members.contains(where: { declaresReduce($0.decl) }) {
                return true
            }
            if let function = syntax.as(FunctionDeclSyntax.self),
               function.name.text == "Reduce"
                || function.signature.parameterClause.parameters.contains(where: {
                    ($0.secondName ?? $0.firstName).text == "Reduce"
                }) {
                return true
            }
            if let closure = syntax.as(ClosureExprSyntax.self),
               let parameters = closure.signature?.parameterClause {
                let shorthand = parameters.as(ClosureShorthandParameterListSyntax.self)
                let full = parameters.as(ClosureParameterClauseSyntax.self)?.parameters
                if shorthand?.contains(where: { $0.name.text == "Reduce" }) == true
                    || full?.contains(where: { ($0.secondName ?? $0.firstName).text == "Reduce" }) == true {
                    return true
                }
            }
            parent = syntax.parent
        }
        return false
    }

    private func declaresReduce(_ declaration: DeclSyntax) -> Bool {
        if let variable = declaration.as(VariableDeclSyntax.self) {
            return variable.bindings.contains { bindsName($0.pattern, name: "Reduce") }
        }
        return declaration.as(FunctionDeclSyntax.self)?.name.text == "Reduce"
            || declaration.as(TypeAliasDeclSyntax.self)?.name.text == "Reduce"
            || declaration.as(StructDeclSyntax.self)?.name.text == "Reduce"
            || declaration.as(ClassDeclSyntax.self)?.name.text == "Reduce"
            || declaration.as(EnumDeclSyntax.self)?.name.text == "Reduce"
            || declaration.as(ActorDeclSyntax.self)?.name.text == "Reduce"
    }

    private func ifLetChainLength(_ call: FunctionCallExprSyntax) -> Int {
        var current = Syntax(call)
        var count = 0
        while true {
            // Parentheses around a single unlabeled expression do not break the receiver chain.
            if let element = current.parent?.as(LabeledExprSyntax.self),
               element.label == nil,
               element.trailingComma == nil,
               let elements = element.parent?.as(LabeledExprListSyntax.self),
               elements.count == 1,
               let tuple = elements.parent?.as(TupleExprSyntax.self) {
                current = Syntax(tuple)
                continue
            }
            guard let member = current.parent?.as(MemberAccessExprSyntax.self),
                  member.base.map({ Syntax($0).id == current.id }) == true,
                  member.declName.baseName.text == "ifLet",
                  let application = member.parent?.as(FunctionCallExprSyntax.self),
                  application.calledExpression.id == member.id,
                  hasIfLetKeyPaths(application) else {
                return count
            }
            count += 1
            current = Syntax(application)
        }
    }

    private func hasIfLetKeyPaths(_ call: FunctionCallExprSyntax) -> Bool {
        guard let state = call.arguments.first, state.label == nil,
              state.expression.is(KeyPathExprSyntax.self),
              let action = call.arguments.dropFirst().first, action.label?.text == "action"
        else { return false }
        return action.expression.is(KeyPathExprSyntax.self)
    }

    private func maxActionSwitchCases(_ closure: ClosureExprSyntax) -> Int {
        let actionName: String
        if let signature = closure.signature?.parameterClause {
            if let parameters = signature.as(ClosureShorthandParameterListSyntax.self),
               parameters.count == 2, let action = parameters.last {
                actionName = action.name.text
            } else if let parameters = signature.as(ClosureParameterClauseSyntax.self)?.parameters,
                      parameters.count == 2, let action = parameters.last {
                actionName = action.secondName?.text ?? action.firstName.text
            } else {
                return 0
            }
        } else {
            actionName = "$1"
        }
        guard actionName != "_" else { return 0 }

        // Count the largest direct switch of the action parameter. Nested branches (which may
        // switch a shadowed value), helper functions, and inner closures are not evidence.
        var largest = 0
        for item in closure.statements {
            if shadowsAction(item, name: actionName) { break }
            let expression = item.item.as(SwitchExprSyntax.self)
                ?? item.item.as(ExpressionStmtSyntax.self)?.expression.as(SwitchExprSyntax.self)
                ?? item.item.as(ReturnStmtSyntax.self)?.expression?.as(SwitchExprSyntax.self)
            guard let expression,
                  expression.subject.as(DeclReferenceExprSyntax.self)?.baseName.text == actionName
            else { continue }
            largest = max(largest, expression.cases.compactMap { $0.as(SwitchCaseSyntax.self) }.count)
        }
        return largest
    }

    private func shadowsAction(_ item: CodeBlockItemSyntax, name: String) -> Bool {
        if let declaration = item.item.as(VariableDeclSyntax.self) {
            return declaration.bindings.contains { bindsName($0.pattern, name: name) }
        }
        if let statement = item.item.as(GuardStmtSyntax.self) {
            return statement.conditions.contains { condition in
                if let binding = condition.condition.as(OptionalBindingConditionSyntax.self) {
                    return bindsName(binding.pattern, name: name)
                }
                if let binding = condition.condition.as(MatchingPatternConditionSyntax.self) {
                    return bindsName(binding.pattern, name: name)
                }
                return false
            }
        }
        return false
    }

    private func bindsName(_ pattern: PatternSyntax, name: String) -> Bool {
        if let identifier = pattern.as(IdentifierPatternSyntax.self) {
            return identifier.identifier.text == name
        }
        if let tuple = pattern.as(TuplePatternSyntax.self) {
            return tuple.elements.contains { bindsName($0.pattern, name: name) }
        }
        if let binding = pattern.as(ValueBindingPatternSyntax.self) {
            return bindsName(binding.pattern, name: name)
        }
        return false
    }
}
