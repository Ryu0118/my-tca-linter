import SwiftASTLint
import SwiftSyntax

struct TCAErrorSeverityArguments: Codable, Sendable {
    var severity: Severity = .error
}

struct TCAWarningSeverityArguments: Codable, Sendable {
    var severity: Severity = .warning
}

/// Only exact, imported or module-qualified TCA macro names count as positive evidence.
struct TCAMacroEvidence {
    let importedTCA: Bool

    init(file: SourceFileSyntax) {
        importedTCA = SyntaxBindingEvidence.imports(file, module: "ComposableArchitecture")
    }

    func matches(_ attribute: AttributeSyntax, name: String) -> Bool {
        guard let spelling = SyntaxBindingEvidence.typeName(attribute.attributeName) else { return false }
        if spelling == "ComposableArchitecture.\(name)" {
            return !SyntaxBindingEvidence.isShadowed("ComposableArchitecture", at: attribute)
        }
        return spelling == name && importedTCA
            && !SyntaxBindingEvidence.isShadowed(name, at: attribute)
    }

    func isReducer(_ declaration: some DeclGroupSyntax) -> Bool {
        if declaration.attributes.contains(where: {
            guard let attribute = $0.as(AttributeSyntax.self) else { return false }
            return matches(attribute, name: "Reducer")
        }) { return true }
        return declaration.inheritanceClause?.inheritedTypes.contains { inherited in
            guard let spelling = SyntaxBindingEvidence.typeName(inherited.type) else { return false }
            if ["ComposableArchitecture.Reducer", "ComposableArchitecture.ReducerProtocol"].contains(spelling) {
                return !SyntaxBindingEvidence.isShadowed("ComposableArchitecture", at: inherited)
            }
            return importedTCA && ["Reducer", "ReducerProtocol"].contains(spelling)
                && !SyntaxBindingEvidence.isShadowed(spelling, at: inherited)
        } ?? false
    }
}

let tcaReducerMacroLegacyArgumentsRule = ParameterizedRule(
    id: "tca-reducer-macro-legacy-arguments",
    description: "Warns on the deprecated TCA @Reducer(state:/action:) macro overload; define conformances in extensions.",
    defaultArguments: TCAWarningSeverityArguments()
) { file, context, arguments in
    let visitor = ReducerMacroConventionVisitor(
        context: context, evidence: TCAMacroEvidence(file: file), severity: arguments.severity, check: .legacyArguments
    )
    visitor.walk(file)
}

let tcaReducerMacroPublicExtensionRule = ParameterizedRule(
    id: "tca-reducer-macro-public-extension",
    description: "Requires explicit visibility for TCA @Reducer enums immediately inside a public extension.",
    defaultArguments: TCAErrorSeverityArguments()
) { file, context, arguments in
    let visitor = ReducerMacroConventionVisitor(
        context: context, evidence: TCAMacroEvidence(file: file), severity: arguments.severity, check: .publicExtension
    )
    visitor.walk(file)
}

private final class ReducerMacroConventionVisitor: SyntaxVisitor {
    enum Check { case legacyArguments, publicExtension }
    let context: LintContext
    let evidence: TCAMacroEvidence
    let severity: Severity
    let check: Check

    init(context: LintContext, evidence: TCAMacroEvidence, severity: Severity, check: Check) {
        self.context = context
        self.evidence = evidence
        self.severity = severity
        self.check = check
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: AttributeSyntax) -> SyntaxVisitorContinueKind {
        guard check == .legacyArguments, evidence.matches(node, name: "Reducer"),
              case let .argumentList(arguments) = node.arguments,
              arguments.contains(where: { ["state", "action"].contains($0.label?.text ?? "") })
        else { return .visitChildren }
        context.report(
            on: node,
            message: "The TCA @Reducer(state:/action:) overload is deprecated. Use @Reducer and declare the same State and Action conformances in extensions.",
            severity: severity
        )
        return .visitChildren
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        guard check == .publicExtension,
              !SyntaxBindingEvidence.hasModifier(node.modifiers, ["public", "package", "internal", "fileprivate", "private", "open"]),
              let parent = SyntaxBindingEvidence.enclosingGroup(of: node)?.as(ExtensionDeclSyntax.self),
              SyntaxBindingEvidence.hasModifier(parent.modifiers, ["public"]),
              node.attributes.contains(where: {
                  $0.as(AttributeSyntax.self).map { evidence.matches($0, name: "Reducer") } == true
              })
        else { return .visitChildren }
        context.report(
            on: node.name,
            message: "An implicit-access TCA @Reducer enum inside a public extension can synthesize internal members. Give the enum explicit intended visibility (public if it is public API).",
            severity: severity
        )
        return .visitChildren
    }
}
