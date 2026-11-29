#!/usr/bin/env python3
"""Line coverage of sual, from the unit tests and the end-to-end tests.

It builds a debug binary and the unit test binary with LLVM, whose debug
info kcov reads, into zig-out/coverage/build. It runs the unit tests under
kcov, then the end-to-end tests with every call of sual run under kcov, and
prints the coverage of each source file. Test code is left out of the
numbers: everything from the first `test` block or `const testing` line of
a file to its end.

Zig compiles only the code that something uses, so a function that nothing
calls has no lines to count.

Run:   python3 test/coverage.py [e2e.py options, such as -j 2 or test names]
Needs: kcov 43 or newer on PATH, or in $KCOV; and what test/e2e.py needs.
The HTML report is zig-out/coverage/merged/index.html.
"""

import os
import shlex
import shutil
import stat
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src")
OUT = os.path.join(ROOT, "zig-out", "coverage")
ZIG = os.environ.get("ZIG", "zig").split()


def run(*args, **kwargs):
    print("+", " ".join(args), flush=True)
    return subprocess.run(args, **kwargs)


def find_kcov():
    kcov = os.environ.get("KCOV") or shutil.which("kcov")
    if not kcov:
        sys.exit("kcov not found. Put it on PATH or set KCOV.")
    return kcov


def test_code_start(path):
    """The first line of test code in a file: its first `test` block or its
    `const testing` line, whichever comes first."""
    with open(path) as f:
        for number, line in enumerate(f, 1):
            if line.startswith("test ") or line.startswith("const testing = std.testing;"):
                return number
    return None


def read_report(directory):
    """{file: {line: hit}} from every cobertura.xml under `directory`."""
    lines = {}
    for parent, _, files in os.walk(directory):
        if "cobertura.xml" not in files or os.path.basename(parent) == "kcov-merged":
            continue
        tree = ET.parse(os.path.join(parent, "cobertura.xml"))
        source = tree.find("sources/source").text
        for cls in tree.iter("class"):
            path = os.path.normpath(os.path.join(source, cls.get("filename")))
            hits = lines.setdefault(path, {})
            for line in cls.iter("line"):
                number = int(line.get("number"))
                hits[number] = hits.get(number, False) or int(line.get("hits")) > 0
    return lines


def main():
    kcov = find_kcov()
    shutil.rmtree(OUT, ignore_errors=True)
    build = os.path.join(OUT, "build")
    runs = os.path.join(OUT, "runs")
    os.makedirs(runs)

    for step in ("install", "test-exe"):
        result = run(*ZIG, "build", step, "-Doptimize=debug", "-Dllvm", "--prefix", build, cwd=ROOT)
        if result.returncode != 0:
            sys.exit("the build failed")
    sual = os.path.join(build, "bin", "sual")
    include = f"--include-path={SRC}"

    unit = run(kcov, include, os.path.join(runs, "unit"), os.path.join(build, "bin", "sual-test"), cwd=ROOT)

    # A `sual` that runs the real one under kcov, each call into a report of
    # its own. The end-to-end tests find it through SUAL_TEST_BIN_DIR.
    wrapper_dir = os.path.join(OUT, "wrapper")
    os.makedirs(wrapper_dir)
    wrapper = os.path.join(wrapper_dir, "sual")
    # Every path is quoted for the shell. Only the report directory is
    # built at run time, from the process ID.
    with open(wrapper, "w") as f:
        f.write(
            "#!/bin/sh\n"
            f'exec {shlex.quote(kcov)} {shlex.quote(include)} {shlex.quote(runs)}/e2e-"$$" {shlex.quote(sual)} "$@"\n'
        )
    os.chmod(wrapper, os.stat(wrapper).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    env = dict(os.environ, SUAL_TEST_BIN_DIR=wrapper_dir)
    e2e = run(sys.executable, os.path.join(ROOT, "test", "e2e.py"), *sys.argv[1:], env=env, cwd=ROOT)

    reports = sorted(os.path.join(runs, d) for d in os.listdir(runs))
    print(f"+ kcov --merge {os.path.join(OUT, 'merged')} ({len(reports)} reports)", flush=True)
    subprocess.run([kcov, "--merge", os.path.join(OUT, "merged"), *reports], stdout=subprocess.DEVNULL)

    coverage = read_report(runs)
    print(f"\n{'file':<16}{'lines':>7}{'covered':>9}{'percent':>9}")
    total = covered = 0
    rows = []
    for path in sorted(coverage):
        if not path.startswith(SRC + os.sep):
            continue
        cut = test_code_start(path)
        hits = {n: h for n, h in coverage[path].items() if cut is None or n < cut}
        if not hits:
            continue
        n, c = len(hits), sum(hits.values())
        total += n
        covered += c
        print(f"{os.path.relpath(path, SRC):<16}{n:>7}{c:>9}{100 * c / n:>8.1f}%")
        rows.append((os.path.relpath(path, SRC), n, c))
    if total:
        print(f"{'total':<16}{total:>7}{covered:>9}{100 * covered / total:>8.1f}%")
        # In GitHub Actions, the same table goes on the job's summary page.
        summary = os.environ.get("GITHUB_STEP_SUMMARY")
        if summary:
            with open(summary, "a") as f:
                f.write(f"## Line coverage: {100 * covered / total:.1f}%\n\n")
                f.write("| File | Lines | Covered | Percent |\n| --- | ---: | ---: | ---: |\n")
                for name, n, c in rows:
                    f.write(f"| `{name}` | {n} | {c} | {100 * c / n:.1f}% |\n")
                f.write(f"| **total** | {total} | {covered} | **{100 * covered / total:.1f}%** |\n\n")
                f.write("Unit and end-to-end tests together, without test code. "
                        "The HTML report is in the `coverage` artifact.\n")
    print(f"\nHTML report: {os.path.join(OUT, 'merged', 'index.html')}")

    if unit.returncode != 0 or e2e.returncode != 0:
        print("\nSome tests failed. The numbers above count what ran.")
        sys.exit(1)


if __name__ == "__main__":
    main()
