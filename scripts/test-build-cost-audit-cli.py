#!/usr/bin/env python3
"""Exercise normal lint and audit real Swift frontend timing output.

This small generic model uses Reduce/ifLet-style signatures, not the TCA runtime.
The test checks findings and recorded timing, not machine-dependent speed.
"""
import json
import os
from pathlib import Path
from subprocess import run
import sys
from tempfile import TemporaryDirectory

RULE = "tca-explicit-reduce-types-in-composition"


def fixture():
    # Signature-level model of TCA: contextual result builders, overloaded Reduce/ifLet
    # and contextual effects. Ordinary Swift KeyPath substitutes for CaseKeyPath.
    # Runtime effects and macros are deliberately not implemented.
    source = r"""
struct Send<Action> {
    func callAsFunction(_ action: Action) async {}
}
struct Effect<Action> {
    static var none: Self { Self() }
    static func send(_ action: Action) -> Self { Self() }
    static func run(_ operation: @escaping (Send<Action>) async -> Void) -> Self { Self() }
    static func merge(_ effects: Self...) -> Self { Self() }
    static func merge<S: Sequence>(_ effects: S) -> Self where S.Element == Self { Self() }
    static func concatenate(_ effects: Self...) -> Self { Self() }
    func cancellable(id: some Hashable) -> Self { self }
}
protocol Reducer<State, Action> {
    associatedtype State
    associatedtype Action
    associatedtype Body = Never
    @ReducerBuilder<State, Action> var body: Body { get }
    func _reduce(into state: inout State, action: Action) -> Effect<Action>
}
typealias ReducerOf<R: Reducer> = Reducer<R.State, R.Action>
extension Reducer where Body == Never { var body: Never { fatalError() } }
extension Reducer where Body: Reducer<State, Action> {
    func _reduce(into state: inout State, action: Action) -> Effect<Action> {
        body._reduce(into: &state, action: action)
    }
}
struct Reduce<State, Action>: Reducer {
    let operation: (inout State, Action) -> Effect<Action>
    init(_ operation: @escaping (inout State, Action) -> Effect<Action>) { self.operation = operation }
    init(_ reducer: some Reducer<State, Action>) { self.operation = reducer._reduce }
    func _reduce(into state: inout State, action: Action) -> Effect<Action> { operation(&state, action) }
}
@resultBuilder struct ReducerBuilder<State, Action> {
    static func buildBlock<R: Reducer<State, Action>>(_ r: R) -> R { r }
    static func buildExpression<R: Reducer<State, Action>>(_ expression: R) -> R { expression }
    @_disfavoredOverload static func buildExpression(_ expression: any Reducer<State, Action>) -> Reduce<State, Action> { Reduce(expression) }
    static func buildPartialBlock<R: Reducer<State, Action>>(first: R) -> R { first }
    static func buildPartialBlock<R0: Reducer<State, Action>, R1: Reducer<State, Action>>(accumulated: R0, next: R1) -> SequenceReducer<R0, R1> { SequenceReducer(first: accumulated, next: next) }
}
struct SequenceReducer<R0: Reducer, R1: Reducer<R0.State, R0.Action>>: Reducer {
    typealias State = R0.State
    typealias Action = R0.Action
    let first: R0
    let next: R1
    func _reduce(into state: inout State, action: Action) -> Effect<Action> { .none }
}
struct IfLetReducer<P: Reducer, C: Reducer>: Reducer {
    typealias State = P.State
    typealias Action = P.Action
    let parent: P
    let child: C
    func _reduce(into state: inout State, action: Action) -> Effect<Action> { .none }
}
extension Reducer {
    func ifLet<S,A,C: Reducer<S,A>>(_ path: WritableKeyPath<State,S?>, action: KeyPath<Action,A>,
        @ReducerBuilder<S,A> child: () -> C) -> some Reducer<State, Action> { IfLetReducer(parent:self, child:child()) }
    func ifLet<S,A,C: Reducer<S,A>>(_ path: WritableKeyPath<State,PresentationState<S>>, action: KeyPath<Action,PresentationAction<A>>,
        @ReducerBuilder<S,A> child: () -> C) -> some Reducer<State, Action> { IfLetReducer(parent:self, child:child()) }
}
struct PresentationState<S> { var wrappedValue: S? = nil }
enum PresentationAction<A> { case presented(A), dismiss }
enum ChildAction { case tick }
struct Child<Tag>: Reducer {
    struct State { var value = 0 }
    typealias Action = ChildAction
    func _reduce(into state: inout State, action: Action) -> Effect<Action> { .none }
}
"""
    modifiers, arms = 6, 20
    source += "".join(f"enum Tag{i} {{}}\n" for i in range(modifiers))
    source += "struct ExampleState {\n    var total = 0\n"
    source += "".join(
        f"    var c{i} = PresentationState<Child<Tag{i}>.State>()\n"
        for i in range(modifiers)
    )
    source += "}\nenum ExampleAction {\n"
    source += "".join(f"    case event{i}\n" for i in range(arms))
    source += "".join(
        f"    var c{i}: PresentationAction<Child<Tag{i}>.Action> {{ .presented(.tick) }}\n"
        for i in range(modifiers)
    )
    source += """}
struct Feature: Reducer {
    typealias State = ExampleState
    typealias Action = ExampleAction

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
"""
    for i in range(arms):
        source += f"            case .event{i}:\n                state.total += {i + 1}\n"
        if i % 5 == 0:
            source += (
                f"                return .merge(.send(.event{(i + 1) % arms}), "
                f".run {{ send in await send(.event{(i + 2) % arms}) }}.cancellable(id: {i}))\n"
            )
        else:
            source += "                return .none\n"
    source += "            }\n        }\n"
    source += "".join(f"        .ifLet(\\.c{i}, action: \\.c{i}) {{ Child<Tag{i}>() }}\n" for i in range(modifiers))
    # The result builder can suppress expression-level timing output from its transformed body.
    # Keep one direct expression in a separate helper to exercise both real diagnostic categories.
    return source + "    }\n    func sampleValue(_ value: Int) -> Int { value + 1 }\n}\n"


def main(executable):
    binary = str(Path(executable).resolve(strict=True))
    with TemporaryDirectory(prefix="my-tca-build-cost-") as workdir:
        root = Path(workdir)
        source = root / "Feature with spaces.swift"
        config = root / ".my-tca-linter.yml"
        config.write_text("rules: {}\n")
        inferred = fixture()
        typed = inferred.replace("Reduce { state, action", "Reduce<State, Action> { state, action")
        assert inferred != typed

        def invoke(*args):
            return run([binary, *map(str, args)], cwd=root, capture_output=True, text=True, timeout=30)

        def normal_lint():
            return invoke("lint", "--no-cache", source.name)

        def assert_violation(result):
            assert result.returncode == 2 and RULE in result.stdout + result.stderr, result.stdout + result.stderr

        source.write_text(inferred)
        assert_violation(normal_lint())
        fix = invoke("lint", "--no-cache", "--fix", source.name)
        assert_violation(fix)
        assert source.read_text() == inferred

        source.write_text(typed)
        fixed = normal_lint()
        assert fixed.returncode == 0 and RULE not in fixed.stdout + fixed.stderr, fixed.stdout + fixed.stderr

        # Mutation: removing the typing boundary must reintroduce the error.
        source.write_text(inferred)
        assert_violation(normal_lint())
        config.write_text(f"rules:\n  {RULE}:\n    args:\n      severity: warning\n")
        warned = normal_lint()
        assert warned.returncode == 0 and RULE in warned.stdout + warned.stderr, warned.stdout + warned.stderr
        config.write_text(f"rules:\n  {RULE}:\n    args:\n      min_modifier_chain: 7\n")
        allowed = normal_lint()
        assert allowed.returncode == 0 and RULE not in allowed.stdout + allowed.stderr, allowed.stdout + allowed.stderr
        config.write_text("rules: {}\n")

        # Profile both valid variants with the actual compiler; don't assert absolute timing.
        def profile(contents, log):
            source.write_text(contents)
            compiler = run(
                [
                    os.environ.get("SWIFTC", "swiftc"), "-typecheck", "-swift-version", "6",
                    "-Xfrontend", "-debug-time-function-bodies",
                    "-Xfrontend", "-debug-time-expression-type-checking",
                    "-Xfrontend", "-warn-long-function-bodies=1",
                    "-Xfrontend", "-warn-long-expression-type-checking=1",
                    str(source),
                ], cwd=root, capture_output=True, text=True, timeout=60,
            )
            assert compiler.returncode == 0, compiler.stdout + compiler.stderr
            log.write_text(compiler.stdout + "\n" + compiler.stderr)
            result = invoke("build-cost-audit", "--root", root, "--log", log, "--threshold-ms", "0")
            assert result.returncode == 0, result.stdout + result.stderr
            report = json.loads(result.stdout)
            assert report["timingRecords"] > 0 and report["matchedLocations"] > 0, report
            assert any(
                row.get("reducer") == "Feature" and row["category"] == "functionBody"
                for row in report["hotspots"]
            ), report
            assert any(
                row.get("reducer") == "Feature" and row["category"] == "expression"
                for row in report["hotspots"]
            ), report
            return report

        inferred_log = root / "inferred.log"
        inferred_report = profile(inferred, inferred_log)
        typed_log = root / "typed.log"
        typed_report = profile(typed, typed_log)

        # Match the original source revision when re-reading a log.
        source.write_text(inferred)
        repeated = invoke(
            "build-cost-audit", "--root", root, "--log", inferred_log, "--log", inferred_log,
            "--threshold-ms", "0",
        )
        assert repeated.returncode == 0, repeated.stdout + repeated.stderr
        combined = json.loads(repeated.stdout)
        assert combined["timingRecords"] == inferred_report["timingRecords"] * 2, combined
        assert combined["uniqueTimingRecords"] == inferred_report["uniqueTimingRecords"], combined
        assert combined["hotspots"] == inferred_report["hotspots"], combined
        for label, report in (("inferred", inferred_report), ("typed", typed_report)):
            times = [r["milliseconds"] for r in report["hotspots"] if r.get("reducer") == "Feature"]
            print(f"{label} variant: largest measured type-check location {max(times):.2f} ms")
        missing = invoke("build-cost-audit", "--root", root, "--log", "missing.log")
        assert missing.returncode == 2, missing.stdout + missing.stderr
        empty_log = root / "empty.log"
        empty_log.write_text("Build succeeded without profiling flags.\n")
        unprofiled = invoke("build-cost-audit", "--root", root, "--log", empty_log)
        assert unprofiled.returncode == 2 and "timing" in unprofiled.stderr.lower(), unprofiled.stdout + unprofiled.stderr
    print("Reducer composition lint, typing mutation and compiler build-cost audit checks passed")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python3 scripts/test-build-cost-audit-cli.py /path/to/my-tca-linter")
    main(sys.argv[1])
