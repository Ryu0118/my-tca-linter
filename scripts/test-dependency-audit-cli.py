#!/usr/bin/env python3
"""Test the built my-tca-linter CLI, current-source audit and ordinary lint."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
import sys


def main(executable, audit_only=False):
    binary = str(Path(executable).resolve(strict=True))
    with TemporaryDirectory(prefix="my-tca-linter-tests-") as workdir:
        root = Path(workdir)
        sources = root / "Sources with spaces"
        tests = root / "Tests with spaces"
        sources.mkdir()
        tests.mkdir()
        source = sources / "Feature.swift"
        extension = sources / "Feature Body.swift"
        test = tests / "Feature Tests.swift"
        source.write_text("""
@Reducer struct Feature {
    @Dependency(\\.client) var api
}
""")
        extension.write_text("""
extension Feature {
    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .load:
                return .run { _ in
                    _ = await api.first()
                    _ = await api.second()
                }
            default: return .none
            }
        }
    }
}
""")
        fixture = """
@Test func exercisesCurrentSource() async {
    let store = TestStore(initialState: Feature.State()) { Feature() } withDependencies: {
        $0.client.first = { 0 }
    }
    await store.send(.load)
}
"""
        test.write_text(fixture)

        def invoke(*args):
            process = run([binary, *map(str, args)], cwd=root, capture_output=True, text=True, timeout=20)
            return process.returncode, process.stdout + process.stderr

        def check(condition, output):
            if not condition:
                raise AssertionError(output)

        args = ["dependency-audit", "--source", source, "--source", extension, "--test", test]
        status, output = invoke(*args)
        check(status == 0 and str(test) + ":" in output, output)
        check(output.count(": warning:") == 1 and "client.second" in output, output)
        check("missing 1" in output and "explicitly injected 1" in output, output)

        # Directory traversal: hidden malformed files and symlink are not audited.
        (sources / ".Generated.swift").write_text("struct Incomplete {\n")
        (tests / ".build").mkdir()
        (tests / ".build" / "Intermediate.swift").write_text("struct Incomplete {\n")
        (tests / "LinkedTest.swift").symlink_to(test)
        status, output = invoke("dependency-audit", "--source", sources, "--test", tests, "--test", test)
        check(status == 0 and output.count(": warning:") == 1, output)

        test.write_text(fixture.replace("$0.client.first = { 0 }", "$0.client.first = { 0 }\n        $0.client.second = { 0 }"))
        status, output = invoke(*args)
        check(status == 0 and ": warning:" not in output and "missing 0" in output, output)
        check("explicitly injected 2" in output, output)

        for invalid in [("--source", source), ("--source", source, "--test", "missing.swift"), ("--unknown", "x")]:
            status, output = invoke("dependency-audit", *invalid)
            check(status != 0, f"accepted invalid arguments {invalid}")

        malformed = root / "malformed.swift"
        malformed.write_text("struct Incomplete {\n")
        status, output = invoke("dependency-audit", "--source", malformed, "--test", test)
        check(status == 2 and "malformed.swift" in output and "Cannot parse" in output, output)
        if audit_only:
            print("current-source dependency-audit CLI smoke passed")
            return

        # Ordinary lint retains .my-tca-linter.yml discovery and explicit config precedence.
        (root / "DefaultView.swift").write_text(
            'struct DefaultView: View { var body: some View { Button("Tap") { store.send(.tap) } } }\n')
        status, output = invoke("lint", "--no-cache", "DefaultView.swift")
        check(status != 0 and "tca-view-store-send" in output, output)
        (root / ".my-tca-linter.yml").write_text('excluded_paths: ["DefaultView.swift"]\n')
        status, output = invoke("lint", "--no-cache", "DefaultView.swift")
        check(status == 0 and "tca-view-store-send" not in output, output)
        (root / "explicit.yml").write_text("# Keep default TCA rules.\nrules: {}\n")
        status, output = invoke("lint", "--config", "explicit.yml", "--no-cache", "DefaultView.swift")
        check(status != 0 and "tca-view-store-send" in output, output)
    print("dependency-audit and ordinary lint CLI checks passed")


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != "--audit-only"):
        sys.exit("usage: python3 dependency-audit-current-cli.py /path/to/my-tca-linter [--audit-only]")
    main(sys.argv[1], len(sys.argv) == 3)
