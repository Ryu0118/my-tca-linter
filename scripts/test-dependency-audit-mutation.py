#!/usr/bin/env python3
"""One mutation at a time on a known current fixture; validate CLI failure signaling."""
import json
import re
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from subprocess import run
from hashlib import sha256

source = r"""
@Reducer
struct LoadingReducer {
    @Dependency(\.remoteClient) var client
    @Dependency(\.unusedClient) var unused
    enum Action { case load, idle }
    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .load:
                return .run { send in
                    _ = await client.fetchConnections()
                    _ = await client.fetchUsage()
                }
            case .idle:
                return .none
            }
        }
    }
}
"""
assignment = "            deps.remoteClient.fetchUsage = { 42 } // mutation target\n"
irrelevant = "            deps.unusedClient.fetchUnused = { 99 } // irrelevant stub\n"
fixture = """
@Suite struct LoadingTests {
    @Test func firstLoads() async {
        let store = TestStore(initialState: LoadingReducer.State()) {
            LoadingReducer()
        } withDependencies: { deps in
            deps.remoteClient.fetchConnections = { [] }
""" + assignment + irrelevant + """        }
        await store.send(.load)
    }

    @Test func anotherLoads() async {
        let store = TestStore(initialState: LoadingReducer.State()) {
            LoadingReducer()
        } withDependencies: { deps in
            deps.remoteClient.fetchConnections = { [] }
            deps.remoteClient.fetchUsage = { 43 }
        }
        await store.send(.load)
    }

    @Test func idleDoesNotUseClient() async {
        let store = TestStore(initialState: LoadingReducer.State()) { LoadingReducer() }
        await store.send(.idle)
    }
}
"""

def main(binary, shim=False):
    exe = str(Path(binary).resolve(strict=True))
    count = 0
    with TemporaryDirectory(prefix="tca-mutation-") as temp:
        root = Path(temp)
        reducer = root/"Feature.swift"; test = root/"Feature Tests.swift"
        reducer.write_text(source); test.write_text(fixture)
        baseline_hashes = [sha256(p.read_bytes()).hexdigest() for p in (reducer,test)]
        args = ["--source",str(reducer),"--test",str(test)]

        def invoke(*args):
            result=run([exe,*([] if shim else ["dependency-audit"]),*args],text=True,capture_output=True,timeout=20)
            return result.returncode,result.stdout,result.stderr

        def verify(label, gate, format, expected_missing, expected_rc, expected_unknown=None,
                   expected_case=None, expected_line=None, expected_overridden=None):
            nonlocal count
            inputs_before = [sha256(p.read_bytes()).hexdigest() for p in (reducer,test)]
            status,out,err=invoke(*args,*(["--fail-on-missing"] if gate else []),"--format",format)
            assert status==expected_rc, f"{label} rc={status}, expected={expected_rc}: {out} {err}"
            assert inputs_before == [sha256(p.read_bytes()).hexdigest() for p in (reducer,test)], label+" inputs modified"
            if format=="json":
                result=json.loads(out)
                missing_findings=[f for f in result["findings"] if f["kind"]=="missingOverride"]
                assert result["missing"]==expected_missing and len(missing_findings)==expected_missing, (label,result)
                assert result["testFunctions"]==3 and result["withActionEvidence"]==3 and result["withoutActionEvidence"]==0, (label,result)
                if expected_unknown is not None:
                    assert result["unknown"]==expected_unknown, (label,result)
                if expected_overridden is not None:
                    assert result["overridden"]==expected_overridden,(label,result)
                if expected_missing:
                    assert all(expected_case in f["message"] and "remoteClient.fetchUsage" in f["message"] and f["path"]==str(test) and f["line"]==expected_line for f in missing_findings), (label,result)
            else:
                warnings=[line for line in out.splitlines() if ": warning:" in line]
                assert len(warnings)==expected_missing,(label,out)
                if expected_missing:
                    assert all(f"{test}:{expected_line}:" in w and expected_case in w and "remoteClient.fetchUsage" in w for w in warnings),(label,out)
                if expected_unknown is not None:
                    assert f"unknown {expected_unknown}" in out,(label,out)
            count+=1
            print(f"PASS {label} {format}: rc={status}, missing={expected_missing}")

        def check_matrix(label,missing,unknown,passed,case=None,line=None):
            for format in ["text","json"]:
                for gate in [False,True]:
                    verify(label+(" gated" if gate else " advisory"),gate,format,missing,1 if gate and missing else 0,unknown,case,line,passed)

        # 4 endpoint uses, all explicitly injected, idle doesn't contribute.
        check_matrix("baseline",0,0,4)
        mutant=fixture.replace(assignment,"",1)
        assert mutant != fixture
        assert mutant.count("fetchUsage =") == fixture.count("fetchUsage =")-1
        line=mutant.splitlines().index("        await store.send(.load)") + 1
        test.write_text(mutant)
        check_matrix("remove-one-stub",1,0,3,"firstLoads",line)
        test.write_text(fixture)
        assert sha256(test.read_bytes()).hexdigest()==baseline_hashes[1]
        check_matrix("restore-exact-source",0,0,4)
        test.write_text(fixture.replace(irrelevant,"",1))
        check_matrix("remove-unused-stub-control",0,0,4)
        test.write_text(mutant)
        # A whole client's behavior cannot be proved statically from endpoint stubs.
        test.write_text(mutant.replace("deps.remoteClient.fetchConnections = { [] }", "deps.remoteClient = .mock()",1))
        check_matrix("unknown-whole-client-control",0,2,2)
        test.write_text(fixture)
        for invalid in [
            ("--source",str(reducer)),
            ("--source",str(reducer),"--test",str(root/"absent.swift")),
            (*args,"--format","invalid"),
            (*args,"--fail-on-missing"),
        ]:
            status,out,err=invoke(*invalid,"--fail-on-missing")
            assert status==2, (invalid,status,out,err)
            count+=1
            print("PASS invalid input: rc=2")
        malformed=root/"Malformed.swift"
        malformed.write_text("struct Incomplete {")
        status,out,err=invoke("--source",str(malformed),"--test",str(test),"--format","json","--fail-on-missing")
        assert status==2 and "Cannot parse Swift source" in out+err,(status,out,err)
        count+=1
        print("PASS malformed source: rc=2")
        assert baseline_hashes==[sha256(p.read_bytes()).hexdigest() for p in (reducer,test)]
        print(f"{count}/{count} checks passed")

if __name__=="__main__":
    if len(sys.argv) not in (2,3) or (len(sys.argv)==3 and sys.argv[2]!="--shim"):
        sys.exit("usage: python3 mutation-gate.py /path/to/my-tca-linter [--shim]")
    main(sys.argv[1],len(sys.argv)==3)
