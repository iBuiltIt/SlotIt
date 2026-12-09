import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).with_name("build-cache.py")
SPEC = importlib.util.spec_from_file_location("build_cache", SCRIPT)
cache = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cache)


class BuildCacheTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.repo = Path(temporary.name).resolve()
        self.script = self.repo / "tools" / SCRIPT.name
        self.script.parent.mkdir()
        shutil.copyfile(SCRIPT, self.script)
        self.root = self.repo / ".build" / "cache"
        self.root.mkdir(parents=True)

    def write(self, relative, contents="test output"):
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        return path

    def invoke(self, *arguments, env=None):
        return subprocess.run([sys.executable, str(self.script), *arguments], cwd=self.repo,
                              env=env, capture_output=True, text=True, check=True)

    def test_prune_preserves_artifacts_and_never_follows_symlinks(self):
        archive = self.write(".build/testflight/SlotIt.xcarchive/Products/SlotIt.app/binary")
        existing_backup = self.write(".build/testflight/local-backup/Before TestFlight.json", "{}")
        nested_archive = self.write(".build/cache/mac-test/Archive.xcarchive/Info.plist")
        symbols = self.write(".build/cache/mac-test/Build/App.dSYM/Contents/DWARF/App")
        symbol_map = self.write(".build/cache/iphone-test/Build/App.bcsymbolmap")
        backup = self.write(".build/cache/mac-test/Build/Copy.json", json.dumps({"format": "slotit-snapshot"}))
        unrelated = self.write(".build/handmade-fixture/Practice.sqlite")
        unregistered = self.write(".build/cache/unknown/my-file")
        external = self.write("outside-cache/important")
        link = self.root / "mac-test" / "external"
        link.symlink_to(external.parent, target_is_directory=True)
        stale = self.write(".build/cache/mac-test/Build/artifact.o")
        state = self.write(".build/cache/swift/workspace-state.json", "{}")

        self.invoke("prune", "--limit-gib", "0")

        for path in (archive, existing_backup, nested_archive, symbols, symbol_map, backup,
                     unrelated, unregistered, external):
            self.assertTrue(path.is_file(), path)
        for path in (link, stale, state):
            self.assertFalse(path.exists(), path)

    def test_budget_evicts_oldest_and_keeps_fresh_build_output(self):
        old = self.write(".build/cache/mac-test/cache.o")
        recent = self.write(".build/cache/iphone-test/cache.o")
        fresh = self.write(".build/cache/iphone-simulator/cache.o")
        for age, path in enumerate((old, recent, fresh), start=1):
            os.utime(path.parent, (age, age))
        size_of_recent, _ = cache.cache_contents(recent.parent, self.root.stat().st_dev)
        size_of_fresh, _ = cache.cache_contents(fresh.parent, self.root.stat().st_dev)

        remaining = cache.prune(self.root, size_of_recent + size_of_fresh, keep=(fresh.parent,))

        self.assertEqual(remaining, size_of_recent + size_of_fresh)
        self.assertFalse(old.exists())
        self.assertTrue(recent.exists())
        self.assertTrue(fresh.exists())
        cache.prune(self.root, 0, keep=(fresh.parent,))
        self.assertFalse(recent.exists())
        self.assertTrue(fresh.exists())

    def test_active_build_lock_skips_cleanup(self):
        generated = self.write(".build/cache/swift/build.o")

        with (self.root / ".lock").open("w") as active:
            fcntl.flock(active, fcntl.LOCK_EX)
            result = self.invoke("prune", "--limit-gib", "0")

        self.assertIn("A SlotIt build is using the cache", result.stderr)
        self.assertTrue(generated.is_file())
        self.invoke("prune", "--limit-gib", "0")
        self.assertFalse(generated.exists())

    def test_scratch_cleans_output_even_when_command_fails(self):
        result = self.invoke("scratch", "--", sys.executable, "-c", """
from pathlib import Path
import os
p = Path(os.environ['SLOTIT_BUILD_SCRATCH'])
(p / 'output.o').write_text('temporary')
print(p)
""")
        self.assertFalse(Path(result.stdout.strip()).exists())
        with self.assertRaises(subprocess.CalledProcessError) as failure:
            self.invoke("scratch", "--", sys.executable, "-c", """
from pathlib import Path
import os
p = Path(os.environ['SLOTIT_BUILD_SCRATCH'])
(p / 'output.o').write_text('temporary')
(p / 'App.dSYM').mkdir()
(p / 'App.dSYM' / 'symbol').write_text('debug symbol')
print(p)
raise SystemExit(7)
""")
        self.assertEqual(failure.exception.returncode, 7)
        scratch = Path(failure.exception.stdout.strip())
        self.assertFalse((scratch / "output.o").exists())
        self.assertEqual((scratch / "App.dSYM" / "symbol").read_text(), "debug symbol")

    def test_cancelled_scratch_stops_the_command_before_removing_output(self):
        command = [sys.executable, str(self.script), "scratch", "--", sys.executable, "-c", """
from pathlib import Path
import os
import time
p = Path(os.environ['SLOTIT_BUILD_SCRATCH'])
(p / 'output.o').write_text('temporary')
print(p, flush=True)
time.sleep(30)
"""]
        with subprocess.Popen(command, cwd=self.repo, stdout=subprocess.PIPE, text=True) as process:
            try:
                scratch = Path(process.stdout.readline().strip())
                self.assertTrue((scratch / "output.o").is_file())
                process.terminate()
                self.assertEqual(process.wait(timeout=10), 128 + signal.SIGTERM)
            finally:
                if process.poll() is None:
                    process.terminate()
        self.assertFalse(scratch.exists())

    def test_build_commands_reuse_fixed_paths_and_share_xcode_packages(self):
        stub = "#!/bin/sh\nprintf '%s\\n' \"$@\"\n"
        for tool in ("xcodebuild", "swift"):
            self.write(f"bin/{tool}", stub).chmod(0o755)
        env = {**os.environ, "PATH": f"{self.repo / 'bin'}:{os.environ['PATH']}"}

        for lane in ("mac-verification", "iphone-simulator"):
            result = self.invoke("xcode", lane, "--", "-scheme", "SlotIt", "build", env=env)
            self.assertEqual(result.stdout.splitlines(), [
                "-derivedDataPath", str(self.root / lane), "-clonedSourcePackagesDirPath",
                str(self.root / "xcode-packages"), "-scheme", "SlotIt", "build",
            ])
        result = self.invoke("swift", "--", "--filter", "Example", env=env)
        self.assertEqual(result.stdout.splitlines(), [
            "test", "--package-path", str(self.repo), "--scratch-path",
            str(self.root / "swift"), "--filter", "Example",
        ])

    def test_launcher_stages_the_app_before_other_caches_are_pruned(self):
        stale = self.write(".build/cache/swift/build.o")
        archive = self.write(".build/testflight/App.xcarchive/Products/App")
        destination = self.repo / "staged" / "SlotIt.app"
        self.write("bin/xcodebuild", """#!/bin/sh
set -e
app="$2/Build/Products/Debug/SlotIt.app"
mkdir -p "$app"
printf 'verified build' > "$app/binary"
""").chmod(0o755)
        self.write("bin/ditto", """#!/bin/sh
set -e
test -f .build/cache/swift/build.o
mkdir -p "$(dirname "$2")"
cp -R "$1" "$2"
""").chmod(0o755)
        args = [str(self.script), "xcode", "--stage-test-app", str(destination), "mac-test", "--", "build"]
        with (patch.object(cache, "REPO", self.repo), patch.object(cache, "BUDGET", 0),
              patch.object(sys, "argv", args), patch.dict(os.environ, PATH=f"{self.repo / 'bin'}:{os.environ['PATH']}")):
            self.assertEqual(cache.main(), 0)

        self.assertEqual((destination / "binary").read_text(), "verified build")
        self.assertFalse(stale.exists())
        self.assertTrue(archive.exists())


if __name__ == "__main__":
    unittest.main()
