#!/usr/bin/env python3
"""Run SlotIt builds in reusable, budgeted caches."""

import argparse
from contextlib import contextmanager, suppress
import fcntl
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile


REPO = Path(__file__).resolve().parent.parent
GIB = 1024 ** 3
BUDGET = 20 * GIB
XCODE_CACHES = (
    "mac-verification", "iphone-simulator", "mac-test", "iphone-test",
    "mac-release", "iphone-release",
)
PROTECTED_SUFFIXES = {".xcarchive", ".dsym", ".bcsymbolmap", ".backup", ".bak", ".slotitbackup"}
PROTECTED_NAMES = {"backup", "backups", "local-backup", "debug-symbols"}
BACKUP_MARKER = b'"slotit-snapshot"'


def backup_export(path):
    if path.suffix.lower() != ".json":
        return False
    # The format marker can follow a large snapshot body in sorted JSON.
    with path.open("rb") as stream:
        tail = b""
        for chunk in iter(lambda: stream.read(64 * 1024), b""):
            window = tail + chunk
            if BACKUP_MARKER in window:
                return True
            tail = window[-len(BACKUP_MARKER):]
    return False


def cache_contents(path, device):
    info = path.lstat()
    if (info.st_dev != device or path.name.lower() in PROTECTED_NAMES
            or path.suffix.lower() in PROTECTED_SUFFIXES):
        return 0, []
    size = info.st_blocks * 512
    if stat.S_ISLNK(info.st_mode):
        return size, [path]
    if stat.S_ISREG(info.st_mode):
        return (0, []) if backup_export(path) else (size, [path])
    if not stat.S_ISDIR(info.st_mode):
        return 0, []

    removals = []
    whole_directory = True
    for child in path.iterdir():
        child_size, child_removals = cache_contents(child, device)
        size += child_size
        whole_directory = whole_directory and child_removals == [child]
        removals.extend(child_removals)
    return (size, [path]) if whole_directory else (size - info.st_blocks * 512, removals)


def remove_paths(paths):
    for path in paths:
        if path.is_symlink() or not path.is_dir():
            path.unlink()
        else:
            shutil.rmtree(path)


def managed_caches(root):
    for name in (*XCODE_CACHES, "xcode-packages", "swift"):
        path = root / name
        if path.is_dir() and not path.is_symlink():
            yield path
    scratch = root / "scratch"
    if scratch.is_dir() and not scratch.is_symlink():
        yield from (path for path in scratch.glob("run-*") if path.is_dir() and not path.is_symlink())


def prune(root, budget, keep=()):
    device = root.stat().st_dev
    caches = sorted(managed_caches(root), key=lambda path: path.stat().st_mtime)
    plans = [(path, *cache_contents(path, device)) for path in caches]
    total = sum(size for _, size, _ in plans)
    for path, size, removals in plans:
        if total <= budget:
            break
        if path not in keep and removals:
            remove_paths(removals)
            total -= size
            print(f"Pruned {path.relative_to(root)} ({size / GIB:.2f} GiB).", flush=True)
    return total


@contextmanager
def cache_lock(root, wait):
    if root.parent.is_symlink() or root.is_symlink():
        raise OSError("The build cache path points through a symbolic link.")
    root.mkdir(parents=True, exist_ok=True)
    with os.fdopen(os.open(root / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if not wait:
                yield None
                return
            print("Waiting for the current SlotIt build to finish.", file=sys.stderr, flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        yield lock.fileno()


def cache_directory(path):
    if path.is_symlink():
        raise OSError(f"Build cache {path} is a symbolic link.")
    path.mkdir(exist_ok=True)
    return path


def run(command, lock, env):
    with subprocess.Popen(command, cwd=REPO, env=env, pass_fds=(lock,), start_new_session=True) as child:
        try:
            result = child.wait()
        except (KeyboardInterrupt, SystemExit):
            try:
                os.killpg(child.pid, signal.SIGTERM)
                child.wait(timeout=5)
            except ProcessLookupError:
                pass
            except subprocess.TimeoutExpired:
                pass
            with suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGKILL)
            child.wait()
            raise
    return result if result >= 0 else 128 - result


def maintain(root, budget, keep=(), report=False):
    try:
        total = prune(root, budget, keep)
    except OSError as error:
        print(f"Build cache cleanup stopped. {error}", file=sys.stderr)
        return 1
    if report or total > budget:
        print(f"Rebuildable cache: {total / GIB:.2f} GiB of {budget / GIB:g} GiB.")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="kind", required=True)
    xcode = commands.add_parser("xcode", help="Run xcodebuild with reusable DerivedData.")
    xcode.add_argument("--stage-test-app", type=Path,
                       help="Copy the signed test app before releasing its build lock.")
    xcode.add_argument("cache", choices=XCODE_CACHES)
    commands.add_parser("swift", help="Run SwiftPM tests with reusable scratch storage.")
    commands.add_parser("scratch", help="Run a command with a disposable SLOTIT_BUILD_SCRATCH directory.")
    cleanup = commands.add_parser("prune", help="Trim inactive managed caches and report their size.")
    cleanup.add_argument("--limit-gib", type=int, default=BUDGET // GIB)
    for name in ("xcode", "swift", "scratch"):
        commands.choices[name].add_argument("arguments", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    root = REPO / ".build" / "cache"
    if os.environ.get("SLOTIT_BUILD_CACHE_LOCK") == str(root):
        parser.error("Run xcodebuild or swift directly inside a managed scratch command.")
    env = {**os.environ, "SLOTIT_BUILD_CACHE_LOCK": str(root)}

    if options.kind == "prune":
        if options.limit_gib < 0:
            parser.error("--limit-gib must be zero or greater")
        arguments = []
    else:
        arguments = options.arguments
        if arguments[:1] == ["--"]:
            arguments = arguments[1:]
        if options.kind == "scratch" and not arguments:
            parser.error("scratch requires a command after --")
        if options.kind == "xcode" and options.stage_test_app and options.cache not in {"mac-test", "iphone-test"}:
            parser.error("--stage-test-app requires the mac-test or iphone-test cache")
        managed_options = {
            "xcode": {"-derivedDataPath", "-clonedSourcePackagesDirPath"},
            "swift": {"--scratch-path", "--build-path", "--package-path"},
            "scratch": set(),
        }
        if any(argument.split("=", 1)[0] in managed_options[options.kind] for argument in arguments):
            parser.error("Use scratch for a custom build path. This command supplies its own paths.")

    with cache_lock(root, wait=options.kind != "prune") as lock:
        if lock is None:
            print("A SlotIt build is using the cache. Try again when it finishes.", file=sys.stderr)
            return 0
        if options.kind == "prune":
            return maintain(root, options.limit_gib * GIB, report=True)

        if options.kind == "scratch":
            scratch_root = cache_directory(root / "scratch")
            scratch = Path(tempfile.mkdtemp(prefix="run-", dir=scratch_root))
            try:
                return run(arguments, lock, {**env, "SLOTIT_BUILD_SCRATCH": str(scratch)})
            finally:
                try:
                    remove_paths(cache_contents(scratch, root.stat().st_dev)[1])
                except OSError as error:
                    print(f"Scratch cleanup stopped. {error}", file=sys.stderr)
                maintain(root, BUDGET)

        if options.kind == "xcode":
            derived = cache_directory(root / options.cache)
            packages = cache_directory(root / "xcode-packages")
            keep = (derived, packages)
            command = ["xcodebuild", "-derivedDataPath", str(derived),
                       "-clonedSourcePackagesDirPath", str(packages), *arguments]
            destination = options.stage_test_app
        else:
            swift = cache_directory(root / "swift")
            keep = (swift,)
            command = ["swift", "test", "--package-path", str(REPO), "--scratch-path", str(swift), *arguments]
            destination = None

        result = run(command, lock, env)
        if result == 0 and destination is not None:
            products = "Debug-iphoneos" if options.cache == "iphone-test" else "Debug"
            result = run(["ditto", str(derived / "Build/Products" / products / "SlotIt.app"), str(destination)], lock, env)
        for path in keep:
            path.touch()
        maintain(root, BUDGET, keep)
        return result


if __name__ == "__main__":
    def terminate(signum, _frame):
        raise SystemExit(128 + signum)

    signal.signal(signal.SIGTERM, terminate)
    signal.signal(signal.SIGHUP, terminate)
    try:
        sys.exit(main())
    except OSError as error:
        sys.exit(str(error))
    except KeyboardInterrupt:
        sys.exit(130)
