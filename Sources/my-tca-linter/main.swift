import Foundation
import Rules
import SwiftASTLint

if CommandLine.arguments.dropFirst().first == "dependency-audit" {
    exit(DependencyAuditCommand.run(Array(CommandLine.arguments.dropFirst(2))))
} else if CommandLine.arguments.dropFirst().first == "usecase-test-isolation-audit" {
    exit(UseCaseTestIsolationAuditCommand.run(Array(CommandLine.arguments.dropFirst(2))))
} else if CommandLine.arguments.dropFirst().first == "build-cost-audit" {
    exit(BuildCostAuditCommand.run(Array(CommandLine.arguments.dropFirst(2))))
} else {
    await Linter.lint(rules, defaultConfigFileName: ".my-tca-linter.yml")
}
