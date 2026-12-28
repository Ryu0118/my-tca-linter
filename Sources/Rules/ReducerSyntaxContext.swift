import SwiftSyntax

/// A file-local index of syntactically identifiable Reducer declarations.
/// This does not resolve Swift types, imports or overloads.
struct ReducerSyntaxContext {
    private let reducerNames: Set<String>

    init(file: SourceFileSyntax) {
        let collector = ReducerDeclarationCollector(viewMode: .sourceAccurate)
        collector.walk(file)
        reducerNames = collector.names
    }

    func reducerName(containing node: some SyntaxProtocol) -> String? {
        var current: Syntax? = Syntax(node)
        while let syntax = current {
            if let group = syntax.asProtocol(DeclGroupSyntax.self) {
                let qualifiedName = Self.qualifiedName(of: syntax)
                if Self.isReducer(group) {
                    return qualifiedName ?? Self.nominalName(of: syntax)
                }
                guard let qualifiedName, reducerNames.contains(qualifiedName) else { return nil }
                return qualifiedName
            }
            current = syntax.parent
        }
        return nil
    }

    static func isReduceCall(_ node: FunctionCallExprSyntax) -> Bool {
        let expression = node.calledExpression
        let callee = expression.as(GenericSpecializationExprSyntax.self)?.expression ?? expression
        if let reference = callee.as(DeclReferenceExprSyntax.self) {
            return reference.baseName.text == "Reduce"
        }
        guard let member = callee.as(MemberAccessExprSyntax.self) else { return false }
        return member.declName.baseName.text == "Reduce"
            && member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "ComposableArchitecture"
    }

    fileprivate static func isReducer(_ group: any DeclGroupSyntax) -> Bool {
        if group.attributes.contains(where: {
            guard let attribute = $0.as(AttributeSyntax.self) else { return false }
            return typeName(attribute.attributeName).map(reducerAttributeNames.contains) ?? false
        }) {
            return true
        }
        return group.inheritanceClause?.inheritedTypes.contains(where: {
            typeName($0.type).map(reducerConformanceNames.contains) ?? false
        }) ?? false
    }

    fileprivate static func qualifiedName(of node: Syntax) -> String? {
        if let declaration = node.as(ExtensionDeclSyntax.self) {
            return typeName(declaration.extendedType)
        }
        guard let name = nominalName(of: node) else { return nil }
        var parent = node.parent
        while let syntax = parent {
            // Local types with identical names in different functions are distinct declarations.
            // They cannot be referred to by a file-scope extension.
            if syntax.is(CodeBlockSyntax.self) || syntax.is(ClosureExprSyntax.self) {
                return nil
            }
            if syntax.asProtocol(DeclGroupSyntax.self) != nil {
                return qualifiedName(of: syntax).map { "\($0).\(name)" }
            }
            parent = syntax.parent
        }
        return name
    }

    private static func nominalName(of node: Syntax) -> String? {
        node.as(StructDeclSyntax.self)?.name.text
            ?? node.as(ClassDeclSyntax.self)?.name.text
            ?? node.as(EnumDeclSyntax.self)?.name.text
            ?? node.as(ActorDeclSyntax.self)?.name.text
    }

    private static let reducerAttributeNames: Set<String> = [
        "Reducer", "ComposableArchitecture.Reducer",
    ]

    private static let reducerConformanceNames: Set<String> = [
        "Reducer", "ReducerProtocol",
        "ComposableArchitecture.Reducer", "ComposableArchitecture.ReducerProtocol",
    ]

    private static func typeName(_ type: TypeSyntax) -> String? {
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            return identifier.name.text
        }
        if let member = type.as(MemberTypeSyntax.self) {
            return typeName(member.baseType).map { "\($0).\(member.name.text)" }
        }
        return nil
    }
}

private final class ReducerDeclarationCollector: SyntaxVisitor {
    var names: Set<String> = []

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

    private func collect(_ group: some DeclGroupSyntax) {
        if ReducerSyntaxContext.isReducer(group),
           let name = ReducerSyntaxContext.qualifiedName(of: Syntax(group)) {
            names.insert(name)
        }
    }
}
