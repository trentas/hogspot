"""Project cleanup regressions. Run with python3 tests/test_projects.py."""
import os
from pathlib import Path
import pty
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "hogspot.sh"


class ProjectsTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        self.src = self.root / "projects outside home"
        self.src.mkdir()
        self.env = {
            **os.environ, "HOME": str(self.home), "LC_ALL": "C", "SUDO_USER": "",
            "XDG_CACHE_HOME": str(self.home / ".cache"),
            "XDG_DATA_HOME": str(self.home / ".local/share"),
        }

    def scan(self, *args, check=True):
        return subprocess.run([SCRIPT, "--no-color", *args], env=self.env, cwd=self.root,
                              text=True, capture_output=True, check=check, timeout=60)

    def test_focused_report_and_restore(self):
        pkg = self.src / "packages" / "app"
        (pkg / "node_modules").mkdir(parents=True)
        (self.src / ".next").mkdir()
        (pkg / "target").mkdir()
        (self.home / "elsewhere" / "node_modules").mkdir(parents=True)
        (self.src / "package.json").write_text('{"workspaces":["packages/*"]}')
        (self.src / "pnpm-lock.yaml").touch()
        (pkg / "package.json").write_text("{}")
        (self.src / ".gitignore").write_text("node_modules/\n.next/\ntarget/\n")
        for args in (["init", "-q"], ["add", "."],
                     ["-c", "user.name=Test", "-c", "user.email=test@localhost",
                      "-c", "commit.gpgsign=false", "commit", "-qm", "init"]):
            subprocess.run(["git", "-C", self.src, *args], env=self.env, check=True)
        report = self.root / "report.md"
        def inventory():
            self.scan("--projects", self.src.name, "--no-menu", "--report", report)
            return report.read_text()
        initial = inventory()
        self.assertRegex(initial, r"Git: last commit \d{4}-\d\d-\d\d, clean")
        self.assertIn(f"pnpm install --frozen-lockfile in {self.src} (pnpm-lock.yaml)", initial)
        self.assertIn("Build artifacts: 1 project folder(s)", initial)
        self.assertNotIn(str(pkg / "target"), initial)
        self.assertNotIn("elsewhere", initial)
        self.assertNotIn("Main disk overview", initial)
        (pkg / "package-lock.json").touch()
        updated = inventory()
        self.assertIn(f"npm ci in {pkg}", updated)
        self.assertIn("local changes", updated)
        (pkg / "yarn.lock").touch()
        self.assertIn("check the package manager", inventory())
        for args in [("--projects",), ("--projects", "absent"), ("--projects", self.src, "--quick")]:
            self.assertNotEqual(0, self.scan(*args, check=False).returncode)

    def test_accented_paths(self):
        for name in ("plain", "caf\u00e9", "\u00e1gua \u65e5\u672c"):
            (self.src / name / "node_modules").mkdir(parents=True)
            (self.src / name / ".next").mkdir()
        for locale in ({"LC_ALL": "C"}, {"LC_ALL": "", "LANG": ""}, {"LC_ALL": "en_US.UTF-8" if sys.platform == "darwin" else "C.UTF-8"}):
            with self.subTest(locale):
                self.env.update(locale)
                result = self.scan("--projects", self.src, "--full", "--no-menu")
                self.assertIn("node_modules: 3 project folder(s)", result.stdout)
                self.assertIn("Build artifacts: 3 project folder(s)", result.stdout)
                self.assertIn(f"{self.src}/caf\u00e9/node_modules", result.stdout)
                self.assertEqual("", result.stderr)

    def test_build_candidates_and_scope(self):
        names = [".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache"]
        for name in names:
            (self.src / name).mkdir()
        (self.src / "maven" / "target").mkdir(parents=True)
        (self.src / "maven" / "pom.xml").touch()
        (self.src / "unknown" / "target").mkdir(parents=True)
        (self.src / ".next" / "node_modules").mkdir()
        (self.src / "node_modules").symlink_to(self.home, target_is_directory=True)
        alias = self.root / "alias"
        alias.symlink_to(self.src, target_is_directory=True)
        report = self.scan("--projects", alias, "--full", "--no-menu").stdout
        self.assertIn("Build artifacts: 6 project folder(s)", report)
        for name in [*names, "maven/target"]:
            self.assertIn(str(self.src / name), report)
        self.assertNotIn(str(self.src / "unknown/target"), report)
        self.assertNotIn("node_modules: 1 project", report)

    def test_partial_cleanup(self):
        first = self.src / 'old "$app"' / "node_modules"
        second = self.src / "current" / "node_modules"
        build = self.src / "rust" / "target"
        other = self.src / "other" / "target"
        for path in (first, second, build, other):
            path.mkdir(parents=True)
        manifest = build.parent / "Cargo.toml"
        manifest.touch()
        (first / "shared").write_bytes(os.urandom(16384))
        os.link(first / "shared", second / "shared")
        os.link(first / "shared", build / "shared")

        master, slave = pty.openpty()
        proc = subprocess.Popen([SCRIPT, "--projects", self.src, "--no-color"],
                                env=self.env, stdin=slave, stdout=slave, stderr=slave)
        os.close(slave)
        self.addCleanup(os.close, master)
        self.addCleanup(proc.wait, 5)
        self.addCleanup(proc.kill)

        def read_to(prompt):
            data = b""
            deadline = time.monotonic() + 15
            while prompt.encode() not in data:
                if not select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
                    self.fail(f"Waiting for {prompt!r}: {data!r}")
                data += os.read(master, 65536)
            return data.decode().replace("\r", "")

        def send(value):
            os.write(master, (value + "\n").encode())

        menu = "› "
        picker = "Enter to go back): "
        summary = read_to(menu)
        deps = re.search(r"(\d+)\. .*node_modules: 2 project", summary)[1]
        builds = re.search(r"(\d+)\. .*Build artifacts: 1 project", summary)[1]
        send("a")
        self.assertIn("No pending SAFE", read_to(menu))
        send(deps)
        rows = read_to(picker)
        choice = re.search(r"^\s*(\d+)\..*" + re.escape(str(first)) + "$", rows, re.M)[1]
        send(choice)
        read_to("[y/N] ")
        send("")
        read_to(menu)
        self.assertTrue(first.exists())

        send(deps)
        read_to(picker)
        send(f"{choice},{choice}")
        self.assertEqual(1, read_to("[y/N] ").count("rm -rf --"))
        send("y")
        result = read_to(menu)
        self.assertIn("Remaining: node_modules: 1 project folder(s)", result)
        self.assertIn("Free now (", result)
        self.assertFalse(first.exists())
        self.assertTrue(second.is_dir())
        send(builds)
        read_to(picker)
        send("1")
        read_to("[y/N] ")
        send("y")
        self.assertIn("Remaining: Build artifacts: 0", read_to(menu))
        send("l")
        summary = read_to(menu)
        self.assertRegex(summary, r"Build artifacts: 0 project folder\(s\).*done")
        kb = int(subprocess.check_output(["du", "-sk", second]).split()[0])
        self.assertIn(f"{kb:.1f} KB  node_modules: 1 project folder(s)", summary)
        self.assertTrue(manifest.exists() and other.is_dir() and not build.exists())
        send(deps)
        read_to(picker)
        send("1")
        read_to("[y/N] ")
        moved = self.root / "moved"
        second.parent.rename(moved)
        second.parent.symlink_to(moved, target_is_directory=True)
        send("y")
        self.assertIn("Could not remove", read_to(menu))
        self.assertTrue((moved / "node_modules" / "shared").is_file())
        send("")
        self.assertEqual(0, proc.wait(timeout=10))

    def test_downloads_overlap(self):
        deps = self.home / "Downloads" / "demo" / "node_modules"
        deps.mkdir(parents=True)
        # Deterministic disk sizes keep this whole-machine test small. Exclude
        # optional system tools so its results are independent of installed apps.
        bins = self.root / "bin"
        bins.mkdir()
        for name in ("awk", "bash", "basename", "cat", "cut", "date", "df", "dirname", "find",
                     "git", "grep", "head", "id", "ls", "mktemp", "paste", "rm", "sed", "sort",
                     "stat", "swapon", "tail", "tee", "tr", "uname", "wc", "xargs"):
            executable = shutil.which(name)
            if executable:
                (bins / name).symlink_to(executable)
        du = bins / "du"
        du.write_text("""#!/bin/bash
total=0
for path do
  case "$path" in
    "$HOME/Downloads") kb=307200 ;;
    "$HOME/Downloads/demo/node_modules") kb=102400 ;;
    *) continue ;;
  esac
  printf '%d\\t%s\\n' "$kb" "$path"
  total=$((total + kb))
done
[[ "$1" != -skc ]] || printf '%d\\ttotal\\n' "$total"
""")
        du.chmod(0o755)
        self.env["PATH"] = str(bins)
        summary = self.scan("--no-menu").stdout
        self.assertRegex(summary, r"200\.0 MB  ~/Downloads \(review big files\)")
        self.assertIn("100.0 MB  node_modules: 1 project folder(s)", summary)


if __name__ == "__main__":
    unittest.main()
