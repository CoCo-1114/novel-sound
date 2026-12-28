"""Exercise the exact GitHub Actions gate code with simulated job results."""
import json
from pathlib import Path
import subprocess
import sys
import textwrap
import unittest


WORKFLOW = (Path(__file__).resolve().parents[1] / "workflows/pr-ci.yml").read_text()
GATE = textwrap.dedent(WORKFLOW.split("python3 -I - <<'PY'\n")[1].split("\n          PY")[0])


class GateTest(unittest.TestCase):
    def check_gate(self, targets, passing, *, overrides=None, plan="success", ok=True):
        results = {
            job: {"result": "success" if job in passing else "skipped"}
            for job in ("format", "android", "ios", "linux", "macos", "windows")
        }
        for name, result in (overrides or {}).items():
            results[name]["result"] = result
        results["plan"] = {"result": plan, "outputs": {"targets": json.dumps(targets)}}
        proc = subprocess.run(
            [sys.executable, "-I", "-c", GATE], capture_output=True, text=True,
            env={"RESULTS": json.dumps(results)},
        )
        self.assertEqual(proc.returncode == 0, ok, proc.stderr)

    def test_expected_skips_and_full_build(self):
        self.check_gate(["format"], ["format"])
        self.check_gate(["format", "dart"], ["format", "android"])
        self.check_gate(["format", "dart", "android", "simulator"],
                        ["format", "android", "ios"])
        all_jobs = ["format", "android", "ios", "linux", "windows", "macos"]
        self.check_gate(all_jobs + ["dart", "simulator"], all_jobs)

    def test_missing_cancelled_failed(self):
        self.check_gate(["format"], ["format"], plan="failure", ok=False)
        self.check_gate(["format", "dart"], ["format"], ok=False)
        self.check_gate(["format", "dart", "simulator"], ["format", "android"], ok=False)
        for result in ("cancelled", "failure", "skipped"):
            self.check_gate(["format", "dart", "windows"], ["format", "android"],
                            overrides={"windows": result}, ok=False)

    def test_gate_dependencies(self):
        self.assertIn("needs: [plan, format, android, ios, windows, macos, linux]", WORKFLOW)
        self.assertIn("if: always()", WORKFLOW)
        self.assertNotIn("secrets: inherit", WORKFLOW)
        self.assertNotIn("pull_request_target", WORKFLOW)
