import SwiftSyntax

/// Syntactic name evidence shared by the conservative source checks.
/// It cannot resolve imported overloads or arbitrary type aliases.
enum SyntaxBindingEvidence {
    static func typeName(_ type: TypeSyntax) -> String? {
        if let name = type.as(IdentifierTypeSyntax.self), name.genericArgumentClause == nil {
            return name.name.text
        }
        if let member = type.as(MemberTypeSyntax.self), member.genericArgumentClause == nil {
            return typeName(member.baseType).map { "\($0).\(member.name.text)" }
        }
        return nil
    }

    static func expressionName(_ expression: ExprSyntax) -> String? {
        if let name = expression.as(DeclReferenceExprSyntax.self) {
            return name.baseName.text
        }
        if let member = expression.as(MemberAccessExprSyntax.self), let base = member.base {
            return expressionName(base).map { "\($0).\(member.declName.baseName.text)" }
        }
        return nil
    }

    static func hasAttribute(_ attributes: AttributeListSyntax, names: Set<String>) -> Bool {
        attributes.contains { element in
            element.as(AttributeSyntax.self)
                .flatMap { typeName($0.attributeName) }
                .map(names.contains) == true
        }
    }

    static func hasModifier(_ modifiers: DeclModifierListSyntax, _ names: Set<String>) -> Bool {
        modifiers.contains { names.contains($0.name.text) }
    }

    static func isStored(_ binding: PatternBindingSyntax) -> Bool {
        guard let accessor = binding.accessorBlock else { return true }
        guard case let .accessors(list) = accessor.accessors else { return false }
        return list.allSatisfy {
            $0.accessorSpecifier.tokenKind == .keyword(.willSet)
                || $0.accessorSpecifier.tokenKind == .keyword(.didSet)
        }
    }

    /// Immediate nominal/extension container only: nested functions and closures are boundaries.
    static func enclosingGroup(of node: some SyntaxProtocol) -> Syntax? {
        var parent = node.parent
        while let syntax = parent {
            if syntax.asProtocol(DeclGroupSyntax.self) != nil { return syntax }
            if syntax.is(CodeBlockSyntax.self) || syntax.is(ClosureExprSyntax.self)
                || syntax.is(FunctionDeclSyntax.self) || syntax.is(InitializerDeclSyntax.self) {
                return nil
            }
            parent = syntax.parent
        }
        return nil
    }

    /// Recognizes imports at file scope, including imports in conditional compilation clauses.
    static func imports(_ file: SourceFileSyntax, module: String) -> Bool {
        directDeclarations(in: Syntax(file)).contains { declaration in
            declaration.as(ImportDeclSyntax.self)?.path.first?.name.text == module
        }
    }

    /// Conservative lexical shadow evidence. A declaration anywhere in a containing lexical
    /// scope is enough to withhold a finding, even if precise temporal lookup could disambiguate.
    static func isShadowed(
        _ name: String, at node: some SyntaxProtocol, stoppingBefore boundary: SyntaxIdentifier? = nil
    ) -> Bool {
        var parent = node.parent
        while let syntax = parent, syntax.id != boundary {
            if directDeclarations(in: syntax).contains(where: { declaresName($0, name: name) })
                || parameterNames(in: syntax).contains(name)
                || patternBindings(in: syntax).contains(name) {
                return true
            }
            parent = syntax.parent
        }
        return false
    }

    /// Related nominal declarations and same-file extensions can share member names.
    static func declaresInScope(_ name: String, scope: Syntax) -> Bool {
        directDeclarations(in: scope).contains { declaresName($0, name: name) }
            || parameterNames(in: scope).contains(name)
    }

    static func namesDeclaredInScope(_ scope: Syntax, includePrivate: Bool = true) -> Set<String> {
        var names = Set<String>()
        for declaration in directDeclarations(in: scope) {
            if !includePrivate, let modified = declaration.asProtocol(WithModifiersSyntax.self),
               hasModifier(modified.modifiers, ["private", "fileprivate"]) {
                continue
            }
            names.formUnion(declaredNames(declaration))
        }
        return names.union(parameterNames(in: scope))
    }

    /// A selective import has a known terminal symbol, but its module identity cannot be
    /// established from source snapshots alone.
    static func selectivelyImportedNames(_ file: SourceFileSyntax) -> Set<String> {
        Set(directDeclarations(in: Syntax(file)).compactMap { declaration in
            guard let item = declaration.as(ImportDeclSyntax.self), item.path.count > 1 else { return nil }
            return item.path.last?.name.text
        })
    }

    static func isConditionallyCompiled(
        _ node: some SyntaxProtocol, stoppingBefore boundary: SyntaxIdentifier? = nil
    ) -> Bool {
        var parent = node.parent
        while let syntax = parent, syntax.id != boundary {
            if syntax.is(IfConfigDeclSyntax.self) { return true }
            parent = syntax.parent
        }
        return false
    }

    private static func directDeclarations(in syntax: Syntax) -> [DeclSyntax] {
        let declarations: [DeclSyntax]
        if let file = syntax.as(SourceFileSyntax.self) {
            declarations = file.statements.compactMap { $0.item.as(DeclSyntax.self) }
        } else if let group = syntax.asProtocol(DeclGroupSyntax.self) {
            declarations = group.memberBlock.members.map(\.decl)
        } else if let block = syntax.as(CodeBlockSyntax.self) {
            declarations = block.statements.compactMap { $0.item.as(DeclSyntax.self) }
        } else if let closure = syntax.as(ClosureExprSyntax.self) {
            declarations = closure.statements.compactMap { $0.item.as(DeclSyntax.self) }
        } else {
            return []
        }
        return declarations.flatMap(expandingConditionalDeclaration)
    }

    private static func expandingConditionalDeclaration(_ declaration: DeclSyntax) -> [DeclSyntax] {
        guard let conditional = declaration.as(IfConfigDeclSyntax.self) else { return [declaration] }
        return conditional.clauses.flatMap { clause -> [DeclSyntax] in
            guard let elements = clause.elements else { return [] }
            if let members = elements.as(MemberBlockItemListSyntax.self) {
                return members.flatMap { expandingConditionalDeclaration($0.decl) }
            }
            if let statements = elements.as(CodeBlockItemListSyntax.self) {
                return statements.compactMap { $0.item.as(DeclSyntax.self) }
                    .flatMap(expandingConditionalDeclaration)
            }
            return []
        }
    }

    private static func declaresName(_ declaration: DeclSyntax, name: String) -> Bool {
        declaredNames(declaration).contains(name)
    }

    private static func declaredNames(_ declaration: DeclSyntax) -> Set<String> {
        if let variable = declaration.as(VariableDeclSyntax.self) {
            return Set(variable.bindings.flatMap { identifierNames(in: Syntax($0.pattern)) })
        }
        if let name = declaration.as(FunctionDeclSyntax.self)?.name.text { return [name] }
        if let name = declaration.as(MacroDeclSyntax.self)?.name.text { return [name] }
        if let name = declaration.as(TypeAliasDeclSyntax.self)?.name.text { return [name] }
        if let name = declaration.as(StructDeclSyntax.self)?.name.text { return [name] }
        if let name = declaration.as(EnumDeclSyntax.self)?.name.text { return [name] }
        if let name = declaration.as(ClassDeclSyntax.self)?.name.text { return [name] }
        if let name = declaration.as(ActorDeclSyntax.self)?.name.text { return [name] }
        if let name = declaration.as(ProtocolDeclSyntax.self)?.name.text { return [name] }
        if let name = declaration.as(AssociatedTypeDeclSyntax.self)?.name.text { return [name] }
        return []
    }

    private static func parameterNames(in syntax: Syntax) -> Set<String> {
        var names: Set<String> = []
        if let function = syntax.as(FunctionDeclSyntax.self) {
            names.formUnion(function.signature.parameterClause.parameters.map { ($0.secondName ?? $0.firstName).text })
        } else if let initializer = syntax.as(InitializerDeclSyntax.self) {
            names.formUnion(initializer.signature.parameterClause.parameters.map { ($0.secondName ?? $0.firstName).text })
        } else if let closure = syntax.as(ClosureExprSyntax.self), let signature = closure.signature {
            if let clause = signature.parameterClause?.as(ClosureParameterClauseSyntax.self) {
                names.formUnion(clause.parameters.map { ($0.secondName ?? $0.firstName).text })
            }
            if let shorthand = signature.parameterClause?.as(ClosureShorthandParameterListSyntax.self) {
                names.formUnion(shorthand.map { $0.name.text })
            }
            if let captures = signature.capture {
                // Explicit captures may rebind a name or capture it weakly: withhold proof.
                names.formUnion(captures.items.map { $0.name.text })
            }
        }
        for child in syntax.children(viewMode: .sourceAccurate) {
            if let clause = child.as(GenericParameterClauseSyntax.self) {
                names.formUnion(clause.parameters.map { $0.name.text })
            }
        }
        return names
    }

    private static func patternBindings(in syntax: Syntax) -> Set<String> {
        // Guard bindings survive the guard statement in its enclosing block.
        if let statements = syntax.as(CodeBlockSyntax.self)?.statements
            ?? syntax.as(ClosureExprSyntax.self)?.statements {
            return Set(statements.flatMap { item -> [String] in
                guard let statement = item.item.as(GuardStmtSyntax.self) else { return [] }
                return Array(conditionNames(statement.conditions))
            })
        }
        if let forStatement = syntax.as(ForStmtSyntax.self) {
            return identifierNames(in: Syntax(forStatement.pattern))
        }
        if let ifExpression = syntax.as(IfExprSyntax.self) {
            return conditionNames(ifExpression.conditions)
        }
        if let whileStatement = syntax.as(WhileStmtSyntax.self) {
            return conditionNames(whileStatement.conditions)
        }
        if let catchClause = syntax.as(CatchClauseSyntax.self) {
            if catchClause.catchItems.isEmpty { return ["error"] }
            return Set(catchClause.catchItems.flatMap { item in
                item.pattern.map { Array(identifierNames(in: Syntax($0))) } ?? []
            })
        }
        if let switchCase = syntax.as(SwitchCaseSyntax.self),
           let label = switchCase.label.as(SwitchCaseLabelSyntax.self) {
            return Set(label.caseItems.flatMap { identifierNames(in: Syntax($0.pattern)) })
        }
        return []
    }

    private static func conditionNames(_ conditions: ConditionElementListSyntax) -> Set<String> {
        Set(conditions.flatMap { condition -> [String] in
            if let optional = condition.condition.as(OptionalBindingConditionSyntax.self) {
                return Array(identifierNames(in: Syntax(optional.pattern)))
            }
            if let matching = condition.condition.as(MatchingPatternConditionSyntax.self) {
                return Array(identifierNames(in: Syntax(matching.pattern)))
            }
            return []
        })
    }

    private static func identifierNames(in pattern: Syntax) -> Set<String> {
        let visitor = IdentifierPatternVisitor(viewMode: .sourceAccurate)
        visitor.walk(pattern)
        return visitor.names
    }
}

private final class IdentifierPatternVisitor: SyntaxVisitor {
    var names: Set<String> = []

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        names.insert(node.identifier.text)
        return .skipChildren
    }
}
