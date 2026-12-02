#!/bin/sh
# Language-neutral check gate for lightsound/cn (trial draft).
#
# Contract:
#   - Effect-free, repo-independent interface: JSON Schema + exit code + stdout JSON.
#   - All diagnostic logs go to stderr.
#   - The only stdout line is a JSON array conforming to contracts/check-result.schema.json.
#   - Exit code is 0 iff every CheckResult has passed=true and exitCode=0; otherwise 1.
#   - Follows factory-v01 R2-03 / R4-01 / R5-02:
#       1. Loads and validates the host-made test plan (/factory/check-context.json)
#          BEFORE running any candidate code.
#       2. Executes fixed argv commands (never candidate package.json scripts).
#       3. Runs build / typecheck / bundle-size checks BEFORE test files so added
#          test code cannot tamper with subsequent steps.
#       4. Runs base unchanged tests and added/changed tests in separate `bun test`
#          processes and requires a complete, clean JUnit XML report for each phase.

set -eu

exec /usr/bin/python3 - "$@" <<'PY'
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path.cwd()
IN_SANDBOX = os.environ.get("FACTORY_CHECK_SANDBOX") == "1"
CONTEXT_PATH = (
    "/factory/check-context.json"
    if IN_SANDBOX
    else os.environ.get("FACTORY_CHECK_CONTEXT", "/factory/check-context.json")
)
RUNNABLE_BY_PATH = re.compile(r"\.(?:[cm]?[jt]s|[jt]sx)$")


def log(msg: str) -> None:
    sys.stderr.write(f"[verify] {msg}\n")
    sys.stderr.flush()


def is_path_list(value: object) -> bool:
    return (
        isinstance(value, list)
        and all(isinstance(p, str) and p != "" and not p.startswith("/") for p in value)
    )


def load_test_plan(context_file: str, root: Path) -> tuple[dict | None, str | None]:
    if not os.path.exists(context_file):
        return None, f"missing check context: {context_file}"
    try:
        raw = json.loads(Path(context_file).read_text(encoding="utf-8"))
    except Exception as exc:
        return None, f"check context is not valid JSON: {exc}"
    if not isinstance(raw, dict) or raw.get("version") != 1:
        return None, "check context is not version 1"
    tests = raw.get("tests")
    if not isinstance(tests, dict) or "base" not in tests or "changed" not in tests:
        return None, "check context has no test plan"
    base = tests["base"]
    changed = tests["changed"]
    if not is_path_list(base) or not is_path_list(changed):
        return None, "check context test plan must be two lists of relative paths"
    for rel in [*base, *changed]:
        if not RUNNABLE_BY_PATH.search(rel):
            return None, f"test file {rel} has an extension bun cannot run by path"
        full = root / rel
        try:
            st = os.lstat(full)
        except FileNotFoundError:
            return None, f"planned test file {rel} is missing"
        if stat.S_ISLNK(st.st_mode):
            return None, f"planned test file {rel} is a symbolic link"
        if not stat.S_ISREG(st.st_mode):
            return None, f"planned test file {rel} is not a regular file"
    return {"base": list(base), "changed": list(changed)}, None


def normalize_exit(code: int) -> int:
    return 0 if code == 0 else (code if code > 0 else 1)


def run_step(name: str, argv: list[str], extra_metrics: dict[str, int] | None = None) -> dict:
    started = time.monotonic()
    try:
        proc = subprocess.run(
            argv,
            cwd=str(ROOT),
            stdin=subprocess.DEVNULL,
            stdout=sys.stderr,
            stderr=sys.stderr,
            check=False,
        )
        code = normalize_exit(proc.returncode)
    except OSError as exc:
        log(f"{name}: failed to spawn {argv[0]}: {exc}")
        code = 127
    duration_ms = max(0, int(round((time.monotonic() - started) * 1000)))
    log(f"{name}: exit {code} in {duration_ms}ms")
    metrics: dict[str, int] = dict(extra_metrics or {})
    return {
        "name": name,
        "exitCode": code,
        "passed": code == 0,
        "durationMs": duration_ms,
        "metrics": metrics,
    }


def validate_junit(report_path: Path, expected_files: list[str]) -> tuple[str | None, dict[str, int]]:
    if not report_path.exists():
        return "no JUnit report: bun test did not run to completion", {"files": len(expected_files), "reportValid": 0}
    try:
        text = report_path.read_text(encoding="utf-8")
        root = ET.fromstring(text)
    except Exception as exc:
        return f"incomplete or invalid JUnit XML: {exc}", {"files": len(expected_files), "reportValid": 0}
    if root.tag != "testsuites":
        return f"unexpected JUnit root tag: {root.tag}", {"files": len(expected_files), "reportValid": 0}

    failures_attr = root.attrib.get("failures")
    tests_attr = root.attrib.get("tests", "0")
    try:
        tests_count = int(tests_attr)
    except ValueError:
        tests_count = 0
    try:
        failures_count = int(failures_attr) if failures_attr is not None else -1
    except ValueError:
        failures_count = -1

    metrics = {
        "files": len(expected_files),
        "tests": max(0, tests_count),
        "failures": max(0, failures_count) if failures_count >= 0 else 1,
        "reportValid": 1,
    }

    if failures_attr != "0":
        return f"JUnit report counts {failures_attr} failures", metrics
    if root.find(".//failure") is not None or root.find(".//error") is not None:
        return "JUnit report contains a failure or error element", metrics

    reported = {
        suite.attrib.get("file", "")
        for suite in root.findall(".//testsuite")
        if "file" in suite.attrib
    }
    expected = set(expected_files)
    missing = [f for f in expected_files if f not in reported]
    if missing:
        return f"no JUnit result for: {', '.join(missing[:5])}", metrics
    extra = sorted(reported - expected)
    if extra:
        return f"JUnit results for files outside phase: {', '.join(extra[:5])}", metrics
    return None, metrics


def run_test_phase(name: str, files: list[str], bun_bin: str) -> dict:
    if not files:
        log(f"{name}: 0 files (ok)")
        return {
            "name": name,
            "exitCode": 0,
            "passed": True,
            "durationMs": 0,
            "metrics": {"files": 0, "tests": 0, "failures": 0},
        }
    started = time.monotonic()
    tmp_dir = Path(tempfile.mkdtemp(prefix="factory-tests-"))
    report_path = tmp_dir / f"{name.replace(':', '-')}.xml"
    try:
        argv = [
            bun_bin,
            "test",
            "--reporter=junit",
            f"--reporter-outfile={report_path}",
            *[f"./{f}" for f in files],
        ]
        try:
            proc = subprocess.run(
                argv,
                cwd=str(ROOT),
                stdin=subprocess.DEVNULL,
                stdout=sys.stderr,
                stderr=sys.stderr,
                check=False,
            )
            code = normalize_exit(proc.returncode)
        except OSError as exc:
            log(f"{name}: failed to spawn bun: {exc}")
            code = 127
        problem, metrics = validate_junit(report_path, files)
        if code == 0 and problem is not None:
            log(f"{name}: JUnit gate failed: {problem}")
            code = 1
        elif problem is not None:
            log(f"{name}: exited {code} ({problem})")
        duration_ms = max(0, int(round((time.monotonic() - started) * 1000)))
        log(f"{name}: exit {code} in {duration_ms}ms")
        return {
            "name": name,
            "exitCode": code,
            "passed": code == 0,
            "durationMs": duration_ms,
            "metrics": metrics,
        }
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def main() -> int:
    # 1. Prepare and validate the host-made test plan BEFORE running any candidate code.
    plan, plan_error = load_test_plan(CONTEXT_PATH, ROOT)

    bun_bin = shutil.which("bun") or "bun"
    results: list[dict] = []

    # 2. Deterministic build, type generation, and bundle-size checks (before running test files).
    build_js = run_step(
        "build:js",
        [
            bun_bin,
            "build",
            "src/index.ts",
            "src/tw-merge.ts",
            "--outdir",
            "dist",
            "--minify",
            "--target",
            "browser",
        ],
    )
    dist_index = ROOT / "dist" / "index.js"
    if dist_index.is_file():
        build_js["metrics"]["rawBytes"] = dist_index.stat().st_size
    results.append(build_js)

    tsgo_entry = ROOT / "node_modules" / "@typescript" / "native-preview" / "bin" / "tsgo.js"
    if tsgo_entry.is_file():
        build_types = run_step(
            "build:types",
            [bun_bin, str(tsgo_entry), "-p", "tsconfig.build.json"],
        )
    else:
        log(f"build:types: missing {tsgo_entry}")
        build_types = {
            "name": "build:types",
            "exitCode": 1,
            "passed": False,
            "durationMs": 0,
            "metrics": {"missingTool": 1},
        }
    results.append(build_types)

    check_size = run_step("check-size", [bun_bin, "./scripts/check-size.ts"])
    results.append(check_size)

    # 3. Test gate: base unchanged tests first, then added/changed tests in a separate process.
    if plan_error is not None or plan is None:
        log(f"test:plan: {plan_error}")
        results.append(
            {
                "name": "test:plan",
                "exitCode": 1,
                "passed": False,
                "durationMs": 0,
                "metrics": {"planError": 1},
            }
        )
    else:
        results.append(run_test_phase("test:base", plan["base"], bun_bin))
        results.append(run_test_phase("test:changed", plan["changed"], bun_bin))

    all_passed = all(r["passed"] and r["exitCode"] == 0 for r in results)
    sys.stdout.write(json.dumps(results, separators=(",", ":")) + "\n")
    sys.stdout.flush()
    return 0 if all_passed else 1


if __name__ == "__main__":
    sys.exit(main())
PY
