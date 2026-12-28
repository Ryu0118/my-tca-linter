#!/usr/bin/env python3
"""End-to-end command and config checks using a built my-tca-linter. Requires Python 3."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
import sys


def main(executable):
    binary = str(Path(executable).resolve(strict=True))
    with TemporaryDirectory(prefix="my-tca-linter-tests-") as workdir:
        root = Path(workdir)
        # A path with spaces catches unquoted arguments in build/runner wrappers.
        old, new, test = "Feature old.swift", "Feature new.swift", "Feature Tests.swift"
        before = """
@Reducer struct Feature {
  @Dependency(\\.client) var api
  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .load:
        return .run { _ in
          _ = await api.first()
          // next endpoint
        }
      default: return .none
      }
    }
  }
}
"""
        (root / old).write_text(before)
        (root / new).write_text(before.replace("// next endpoint", "_ = await api.second()"))
        fixture = """
@Test func exercise() async {
  let store = TestStore(initialState: Feature.State()) { Feature() } withDependencies: {
    $0.client.first = { 0 }
  }
  await store.send(.load)
}
"""
        (root / test).write_text(fixture)

        def invoke(*args):
            process = run([binary, *args], cwd=root, capture_output=True, text=True, timeout=20)
            return process.returncode, process.stdout + process.stderr

        def check(condition, output):
            if not condition:
                raise AssertionError(output)

        args = ["dependency-audit", "--before", old, "--after", new, "--test", test]
        status, output = invoke(*args)
        check(status == 0 and new + ":" in output and test + ":" in output, output)
        check(output.count("[tca-dependency-audit]") == 2 and "client.second" in output, output)
        (root / test).write_text(fixture.replace("client.first", "client.second"))
        status, output = invoke(*args)
        check(status == 0 and output.count("[tca-dependency-audit]") == 1 and test + ":" not in output, output)
        status, output = invoke("dependency-audit", "--before", old, "--after", old, "--test", test)
        check(status == 0 and "[tca-dependency-audit]" not in output, output)
        for invalid in [("--before", old), ("--before", old, "--after", "missing.swift"), ("--unknown", "x")]:
            status, output = invoke("dependency-audit", *invalid)
            check(status != 0, f"accepted invalid arguments {invalid}")

        (root / "malformed.swift").write_text("struct Incomplete {\n")
        status, output = invoke("dependency-audit", "--before", old, "--after", "malformed.swift")
        check(status == 2 and "malformed.swift" in output and "Cannot parse" in output, output)

        # The ordinary linter remains usable, and discovers its documented default config.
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
    if len(sys.argv) != 2:
        sys.exit("usage: python3 dependency-audit-cli.py /path/to/my-tca-linter")
    main(sys.argv[1])
