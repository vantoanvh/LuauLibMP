#!/usr/bin/env python3
"""LibMP port harness.

Builds the two Wasm baselines (official Spider build, LuauWasm build of the same .wasm) and the
native oracle, then runs the upstream parity, smoke and benchmark scripts unchanged against any
Luau build of LibMP.

  python Harness/harness.py baselines [--skip-build]
  python Harness/harness.py native
  python Harness/harness.py bundle [--out PATH] [--timestamp "YYYY-MM-DD HH:MM:SS UTC"]
  python Harness/harness.py parity [target ...] [--capture PATH]
  python Harness/harness.py smoke [target ...]
  python Harness/harness.py bench [target ...] [--warmups N ...]
  python Harness/harness.py size
"""

import argparse
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from tempfile import NamedTemporaryFile

ROOT = Path(__file__).resolve().parent.parent
UPSTREAM = ROOT / "Upstream"
REFERENCE = UPSTREAM / "src"
HARNESS = ROOT / "Harness"
OUT = HARNESS / "Out"
SOURCE = ROOT / "Source"
HEADER = SOURCE / "Header.txt"
NOTES = SOURCE / "TRANSLATION-NOTES.txt"
WASM = ROOT / "Wasm"
LUAUWASM = os.environ.get("LUAUWASM")
LUTE = os.environ.get("LUTE", "lute")

TARGETS = {
    "spider": WASM / "Spider" / "LibMP.luau",
    "luauwasm": WASM / "LuauWasm" / "LibMP.luau",
    "port": OUT / "port" / "LibMP.luau",
}
NATIVE_DIR = OUT / "native"
FIXTURE_DIR = OUT / "fixture"
FIXTURE = FIXTURE_DIR / "fixture.gprx"
FIXTURE_SHORT = FIXTURE_DIR / "fixture-short-update.gprx"
FIXTURE_LONG = FIXTURE_DIR / "fixture-long-update.gprx"

CORE_START = "START OF: LibMpCore"
MODULE_END = "END OF MODULE"
VERSION_PATTERN = re.compile(
    r"static constexpr uint32_t\s+(DATA_FORMAT|LIBRARY)\s*=\s*Version::BuildFrom\(\s*(\d+)\s*,\s*(\d+)\s*\);")
# Gives the LuauWasm instance the shape the official wrapper expects of Spider's:
# a factory taking the imports and returning the exports, with `memory[1]` the current buffer.
LUAUWASM_CORE_ADAPTER = """local LibMpCoreFactory = (function()
    local Instantiate = require("./LibMpCore")
    return function(imports)
        local exports = Instantiate(imports)
        local memoryObject = exports.memory
        local adapted = table.clone(exports)
        adapted.memory = setmetatable({}, {
            __index = function(_, key)
                return if key == 1 then memoryObject.Buffer else nil
            end,
        })
        return adapted
    end
end)()
"""
# Resolves the port's `./Name` and `@self/Name` requires inside the bundle; others go to lute.
BUNDLE_PRELUDE = """\
-- LibMP Luau port: Source/LibMP bundled into one module by Harness/harness.py.

local Loaders = {}
local Loaded = {}
local GlobalRequire = require

local function BundleRequire(Path)
	local Name = string.match(Path, "^%./(.+)$") or string.match(Path, "^@self/(.+)$")
	if Name == nil then
		return GlobalRequire(Path)
	end
	local Module = Loaded[Name]
	if Module == nil then
		Module = Loaders[Name](BundleRequire)
		Loaded[Name] = Module
	end
	return Module
end
"""


def run(command, **kwargs):
    print("  >", " ".join(str(part) for part in command), flush=True)
    result = subprocess.run([str(part) for part in command], **kwargs)
    if result.returncode != 0:
        sys.exit(f"command failed ({result.returncode}): {command[0]}")
    return result


def target_paths(names):
    selected = names or list(TARGETS)
    if "port" in selected:
        bundle(argparse.Namespace(out=None, timestamp=None))
    for name in selected:
        if name not in TARGETS:
            sys.exit(f"unknown target {name!r}; choose from {', '.join(TARGETS)}")
        if not TARGETS[name].is_file():
            sys.exit(f"target {name} is not built: {TARGETS[name]}")
    return [(name, TARGETS[name]) for name in selected]


def executable(directory, name):
    for candidate in (directory / f"{name}.exe", directory / name):
        if candidate.is_file():
            return candidate
    sys.exit(f"{name} is not built in {directory} (run: harness.py native)")


def run_staged(module, script, replacements, arguments=()):
    """Runs an upstream Luau test script beside a LibMP.luau so its `./LibMP` require resolves."""
    text = Path(script).read_text(encoding="utf-8")
    for old, new in replacements.items():
        text = text.replace(old, new)
    with NamedTemporaryFile("w", encoding="utf-8", prefix="_harness_", suffix=".luau",
                            dir=module.parent, delete=False) as staged:
        staged.write(text)
    try:
        return subprocess.run([LUTE, "run", staged.name, *map(str, arguments)],
                              capture_output=True, text=True, encoding="utf-8")
    finally:
        Path(staged.name).unlink(missing_ok=True)


# ---------------------------------------------------------------------------- baselines

def build_baselines(args):
    if not LUAUWASM:
        sys.exit("set LUAUWASM to the luauwasm executable")
    if not args.skip_build:
        run([sys.executable, REFERENCE / "scripts" / "build.py", "--luau"])
    official = REFERENCE / "build" / "luau" / "LibMP.luau"
    wasm = REFERENCE / "build" / "wasm" / "LibMpCore.wasm"

    spider = TARGETS["spider"]
    spider.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(official, spider)

    luauwasm_dir = TARGETS["luauwasm"].parent
    if luauwasm_dir.exists():
        shutil.rmtree(luauwasm_dir)
    luauwasm_dir.mkdir(parents=True)
    run([LUAUWASM, wasm, "--output", luauwasm_dir / "LibMpCore.luau"])

    bundle = official.read_text(encoding="latin-1")
    lines = bundle.split("\n")
    start = next(i for i, line in enumerate(lines) if CORE_START in line)
    end = next(i for i in range(start, len(lines)) if MODULE_END in lines[i])
    # The marker lines are framed by one `-- >>>...` line above and one `-- <<<...` below.
    lines[start - 1:end + 2] = LUAUWASM_CORE_ADAPTER.rstrip("\n").split("\n")
    TARGETS["luauwasm"].write_text("\n".join(lines), encoding="latin-1")
    print(f"baselines: {spider}, {TARGETS['luauwasm']}")


# ---------------------------------------------------------------------------- native oracle

def build_native(_args):
    run(["cmake", "-S", HARNESS / "Native", "-B", NATIVE_DIR, "-G", "Ninja",
         "-DCMAKE_BUILD_TYPE=Release"])
    run(["cmake", "--build", NATIVE_DIR, "--target", "parity_tool", "libmp_benchmark"])


def ensure_fixture():
    if FIXTURE.is_file() and FIXTURE_SHORT.is_file() and FIXTURE_LONG.is_file():
        return
    FIXTURE_DIR.mkdir(parents=True, exist_ok=True)
    run([executable(NATIVE_DIR, "parity_tool"), "build-related",
         FIXTURE, FIXTURE_SHORT, FIXTURE_LONG])


# ---------------------------------------------------------------------------- checks

def bundle_header(timestamp):
    """The header of Source/Header.txt as Luau comments, with the upstream commit and versions."""
    versions = {name: f"{int(major)}.{int(minor)}" for name, major, minor in VERSION_PATTERN.findall(
        (REFERENCE / "mp_api" / "control_channel.h").read_text(encoding="utf-8"))}
    commit = re.fullmatch(r"[0-9a-f]{40}", subprocess.run(
        ["git", "-C", UPSTREAM, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip())
    if set(versions) != {"DATA_FORMAT", "LIBRARY"} or not commit:
        sys.exit("could not read the LibMP versions or the upstream commit")
    if timestamp is None:
        epoch = os.environ.get("SOURCE_DATE_EPOCH")
        moment = datetime.fromtimestamp(int(epoch), timezone.utc) if epoch else datetime.now(timezone.utc)
        timestamp = moment.strftime("%Y-%m-%d %H:%M:%S UTC")
    text = HEADER.read_text(encoding="utf-8").format(
        Commit=commit.group(0), Timestamp=timestamp,
        LibraryVersion=versions["LIBRARY"], DataFormatVersion=versions["DATA_FORMAT"])
    return "\n".join(f"-- {line}".rstrip() for line in text.rstrip("\n").split("\n")) + "\n"


def bundle(args):
    package = SOURCE / "LibMP"
    # Directives apply to the whole bundle: the union of the modules' (`--!native` covers all).
    directives, modules = set(), []
    for path in sorted(package.glob("*.luau")):
        lines = path.read_text(encoding="utf-8").splitlines()
        directives.update(line.strip() for line in lines if line.startswith("--!"))
        body = "\n".join(line for line in lines if not line.startswith("--!"))
        modules.append(f"Loaders[{json.dumps(path.stem)}] = function(require)\n{body.strip()}\nend\n")
    parts = [bundle_header(args.timestamp), "\n".join(sorted(directives)), BUNDLE_PRELUDE, *modules]
    parts.append('return BundleRequire("@self/init")\n')
    target = Path(args.out).resolve() if args.out else TARGETS["port"]
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text("\n".join(parts), encoding="utf-8", newline="\n")
    shutil.copyfile(NOTES, target.parent / NOTES.name)
    print(f"wrote {target.relative_to(ROOT)}")


def parity(args):
    # A given capture has no related update snapshots, so the script skips its sync checks.
    if args.capture:
        capture, short_update, long_update = Path(args.capture).resolve(), "", ""
    else:
        ensure_fixture()
        capture, short_update, long_update = FIXTURE, FIXTURE_SHORT.as_posix(), FIXTURE_LONG.as_posix()
    expected = run([executable(NATIVE_DIR, "parity_tool"), "summary", capture],
                   capture_output=True, text=True, encoding="utf-8").stdout
    report_dir = OUT / "parity"
    report_dir.mkdir(parents=True, exist_ok=True)
    (report_dir / "native.txt").write_text(expected, encoding="utf-8")
    failed = False
    for name, module in target_paths(args.targets):
        result = run_staged(module, REFERENCE / "tests" / "luau" / "parity_summary.luau", {
            '"@PARITY_CAPTURE@"': json.dumps(capture.as_posix()),
            '"@PARITY_SHORT_UPDATE@"': json.dumps(short_update),
            '"@PARITY_LONG_UPDATE@"': json.dumps(long_update),
        })
        (report_dir / f"{name}.txt").write_text(result.stdout, encoding="utf-8")
        if result.returncode != 0:
            failed = True
            print(f"FAIL {name}: exit {result.returncode}\n{result.stderr.strip()}")
            continue
        if result.stdout == expected:
            print(f"PASS {name}: {expected.count(chr(10))} lines identical")
            continue
        failed = True
        got_lines, want_lines = result.stdout.split("\n"), expected.split("\n")
        line = next((i for i, (a, b) in enumerate(zip(got_lines, want_lines)) if a != b),
                    min(len(got_lines), len(want_lines)))
        print(f"FAIL {name}: first difference at line {line + 1}"
              f" ({len(got_lines)} vs native {len(want_lines)} lines)")
        print(f"  native: {want_lines[line] if line < len(want_lines) else '<end>'}")
        print(f"  {name}: {got_lines[line] if line < len(got_lines) else '<end>'}")
    sys.exit(1 if failed else 0)


def smoke(args):
    ensure_fixture()
    failed = False
    for name, module in target_paths(args.targets):
        output = OUT / "smoke" / f"{name}-converted.gprx"
        output.parent.mkdir(parents=True, exist_ok=True)
        result = run_staged(module, REFERENCE / "tests" / "luau" / "smoke.luau", {
            '"@SMOKE_CAPTURE@"': json.dumps(FIXTURE.as_posix()),
            '"@SMOKE_OUTPUT@"': json.dumps(output.as_posix()),
        })
        if result.returncode == 0:
            print(f"PASS {name}")
        else:
            failed = True
            print(f"FAIL {name}: exit {result.returncode}\n{result.stdout}{result.stderr}")
    sys.exit(1 if failed else 0)


def bench(args):
    ensure_fixture()
    counts = [args.warmups, args.iterations, args.passes,
              args.log_warmups, args.log_iterations, args.log_passes]
    runs = {}
    if args.native:
        result = run([executable(NATIVE_DIR, "libmp_benchmark"), FIXTURE, *counts],
                     capture_output=True, text=True, encoding="utf-8")
        runs["native"] = result.stdout
    for name, module in target_paths(args.targets):
        print(f"  bench {name}...", flush=True)
        result = run_staged(module, REFERENCE / "tests" / "benchmark" / "benchmark.luau",
                            {}, [FIXTURE, *counts])
        if result.returncode != 0:
            sys.exit(f"bench {name} failed:\n{result.stdout}{result.stderr}")
        runs[name] = result.stdout

    table = {}
    for name, output in runs.items():
        for line in output.splitlines():
            if line.startswith("BENCH\t"):
                _, scenario, cache, checksum, items, samples = line.split("\t")
                median = statistics.median(int(v) for v in samples.split(",")) / 1e6
                table.setdefault((scenario, cache), {})[name] = (median, checksum, items)
    names = list(runs)
    print(f"\n{'case':<14}" + "".join(f"{name:>14}" for name in names) + "   (median ms)")
    mismatched = False
    for (scenario, cache), row in table.items():
        cells = "".join(f"{row[n][0]:>14.3f}" if n in row else f"{'-':>14}" for n in names)
        sums = {(checksum, items) for _, checksum, items in row.values()}
        mismatched |= len(sums) != 1
        print(f"{scenario + '/' + cache:<14}{cells}" + ("   CHECKSUM MISMATCH" if len(sums) != 1 else ""))
    sys.exit(1 if mismatched else 0)


def size(_args):
    def measure(files):
        text = [f.read_text(encoding="latin-1") for f in files]
        lines = sum(1 for t in text for line in t.splitlines() if line.strip())
        return sum(f.stat().st_size for f in files), lines, len(files)

    rows = []
    for name, module in TARGETS.items():
        if module.is_file():
            rows.append((name, *measure(sorted(module.parent.glob("*.luau")))))
    source_files = sorted(SOURCE.rglob("*.luau"))
    if source_files:
        rows.append(("Source/", *measure(source_files)))
    print(f"{'build':<10}{'bytes':>12}{'lines':>10}{'files':>7}   (non-blank lines)")
    for name, size_bytes, lines, files in rows:
        print(f"{name:<10}{size_bytes:>12}{lines:>10}{files:>7}")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    baselines = commands.add_parser("baselines", help="build Wasm/Spider and Wasm/LuauWasm")
    baselines.add_argument("--skip-build", action="store_true",
                           help="reuse Upstream/src/build instead of rebuilding the .wasm")
    baselines.set_defaults(handler=build_baselines)
    commands.add_parser("native", help="build parity_tool and libmp_benchmark").set_defaults(
        handler=build_native)
    bundler = commands.add_parser("bundle", help="bundle Source/LibMP into Harness/Out/port/LibMP.luau")
    bundler.add_argument("--out", help="write the bundle here instead")
    bundler.add_argument("--timestamp", help='build timestamp, "YYYY-MM-DD HH:MM:SS UTC" '
                         "(default: SOURCE_DATE_EPOCH, else now)")
    bundler.set_defaults(handler=bundle)
    parity_command = commands.add_parser("parity")
    parity_command.add_argument("targets", nargs="*")
    parity_command.add_argument("--capture", help="check this capture instead of the generated fixture")
    parity_command.set_defaults(handler=parity)
    smoke_command = commands.add_parser("smoke")
    smoke_command.add_argument("targets", nargs="*")
    smoke_command.set_defaults(handler=smoke)
    benchmark = commands.add_parser("bench")
    benchmark.add_argument("targets", nargs="*")
    benchmark.add_argument("--native", action="store_true", help="also run the native benchmark")
    for option, default in (("warmups", 2), ("iterations", 7), ("passes", 3),
                            ("log-warmups", 1), ("log-iterations", 2), ("log-passes", 1)):
        benchmark.add_argument(f"--{option}", type=int, default=default)
    benchmark.set_defaults(handler=bench)
    commands.add_parser("size").set_defaults(handler=size)
    args = parser.parse_args()
    args.handler(args)


if __name__ == "__main__":
    main()
