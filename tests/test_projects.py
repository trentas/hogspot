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
            **os.environ, "HOME": str(self.home), "LC_ALL": "C", "SUDO_USER": "", "CLAUDE_CODE_TMPDIR": "/nonexistent",
            "XDG_CACHE_HOME": str(self.home / ".cache"),
            "XDG_DATA_HOME": str(self.home / ".local/share"),
        }

    def scan(self, *args, check=True):
        return subprocess.run([SCRIPT, "--no-color", *args], env=self.env, cwd=self.root,
                              text=True, capture_output=True, check=check, timeout=60)

    def menu(self, *args):
        """Opens the menu and returns (summary, ask), where ask(answer, prompt) gives the output up to prompt."""
        master, slave = pty.openpty()
        proc = subprocess.Popen([SCRIPT, "--no-color", *args], env=self.env, cwd=self.root,
                                stdin=slave, stdout=slave, stderr=slave)
        os.close(slave)
        self.addCleanup(os.close, master)
        self.addCleanup(proc.wait, 5)
        self.addCleanup(proc.kill)

        def ask(answer, prompt="› "):
            if answer is not None:
                os.write(master, (answer + "\n").encode())
            data = b""
            deadline = time.monotonic() + 30
            while prompt.encode() not in data:
                chunk = b""
                if select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
                    try:
                        chunk = os.read(master, 65536)
                    except OSError:  # how Linux says that the other side closed
                        pass
                if not chunk:
                    self.fail(f"Waiting for {prompt!r}: {data.decode(errors='replace')}")
                data += chunk
            return data.decode().replace("\r", "")
        return ask(None), ask

    def number(self, text, name):
        """The number of the menu item or picker row that ends with or contains name."""
        return re.search(r"^\s*(\d+)\. .*" + re.escape(name), text, re.M)[1]

    def git(self, repo, *args):
        return subprocess.run(["git", "-C", repo, "-c", "user.name=Test", "-c", "user.email=test@localhost",
                               "-c", "commit.gpgsign=false", *args],
                              env=self.env, check=True, text=True, capture_output=True).stdout.strip()

    def fake_lsof(self, text):
        """Puts an lsof first on the PATH; it prints $HOME/open, one path per line."""
        bins = self.root / "fake"
        bins.mkdir(exist_ok=True)
        (bins / "lsof").write_text("#!/bin/bash\n" + text)
        (bins / "lsof").chmod(0o755)
        self.env["PATH"] = f"{bins}:{os.environ['PATH']}"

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

    def test_folders_in_use_or_tracked_stay(self):
        opened = self.home / "open"
        opened.write_text("/somewhere/else\n")
        self.fake_lsof('echo p1; sed "s/^/n/" "$HOME/open"\n')
        paths = {name: self.src / name / "node_modules" for name in ("free", "busy", "tracked", "later", "caf\u00e9 \\x")}
        for path in paths.values():
            path.mkdir(parents=True)
            (path / "file").touch()
        self.git(self.src, "init", "-q")
        self.git(self.src, "add", "-f", "tracked/node_modules/file")
        opened.write_text(f"/somewhere/else\n{paths['busy']}/file\n"
                          + str(self.src) + "/caf\\xc3\\xa9 \\\\x/node_modules\n")
        summary, ask = self.menu("--projects", self.src)
        item = self.number(summary, "node_modules: 5 project")
        rows = ask(item, "Enter to go back): ")
        self.assertEqual(2, rows.count("Kept: in use by a running program"))
        self.assertEqual(1, rows.count("Kept: holds files tracked by git"))
        self.assertRegex(rows, r"  2\. ")
        self.assertNotRegex(rows, r"  3\. ")
        self.assertNotIn("Couldn't check", ask("1-2", "[y/N] "))
        # Opened while the question was on the screen
        opened.write_text(f"{paths['later']}\n")
        result = ask("y")
        self.assertIn(f"Could not remove {paths['later']}: in use by a running program", result)
        self.assertIn(f"Removed {paths['free']}", result)
        self.assertEqual({"busy", "tracked", "later", "caf\u00e9 \\x"}, {name for name, path in paths.items() if path.exists()})

    def test_lsof_that_fails_is_not_an_ok(self):
        (self.src / "node_modules").mkdir()
        # It printed something before it failed
        self.fake_lsof("echo n/somewhere; exit 1\n")
        summary, ask = self.menu("--projects", self.src)
        ask(self.number(summary, "node_modules: 1 project"), "Enter to go back): ")
        self.assertIn("Couldn't check which folders are in use", ask("1", "[y/N] "))

    def build(self, path, *files, days=0):
        """A build of 11 MB with these files, last changed some days ago."""
        path.mkdir(parents=True)
        (path / "game.pck").write_bytes(bytes(11 << 20))
        for name in files:
            (path / name).parent.mkdir(parents=True, exist_ok=True)
            (path / name).touch()
        when = time.time() - days * 86400
        for file in path.rglob("*"):
            os.utime(file, (when, when))

    def test_native_builds(self):
        self.fake_lsof("echo n/somewhere\n")
        game = self.src / "game"
        builds = game / "builds"
        self.build(builds / "old", "x.ipa", "x.xcarchive/Info.plist", "x.xcarchive/in.pkg", days=40)
        self.build(builds / "new 'one'", days=2)
        self.build(builds / "tracked", days=90)
        self.build(builds / "cloned", days=90)
        self.build(builds / "worktree", days=90)
        (builds / "worktree/node_modules").mkdir()
        (builds / ".gdignore").touch()
        (builds / "tiny.log").touch()
        (game / "project.godot").touch()
        self.git(game, "init", "-q")
        self.git(game, "add", "project.godot", "builds/.gdignore", "builds/tracked")
        self.git(builds / "cloned", "init", "-q")
        (builds / "worktree/.git").write_text("gitdir: /repo/.git/worktrees/x\n")
        # Without a project next to it, build is just a name
        self.build(self.src / "web/build/out")
        (self.src / "web/build/.next").mkdir()
        for name, marker in (("ios", "App.xcodeproj/x"), ("android", "build.gradle.kts"), ("flutter", "pubspec.yaml")):
            self.build(self.src / name / "build/out", days=1)
            (self.src / name / marker).parent.mkdir(exist_ok=True)
            (self.src / name / marker).touch()

        summary, ask = self.menu("--projects", self.src)
        self.assertIn("Game and native builds: 7 item(s)", summary)
        self.assertRegex(summary, r"SAFE +(-|0\.0 B)")
        self.assertIn("Build artifacts: 1 project folder(s)", summary)
        self.assertIn("No pending SAFE", ask("a"))
        rows = ask(self.number(summary, "Game and native builds"), "Enter to go back): ")
        for name in ("web/build", "tiny.log", ".gdignore", "builds/worktree"):
            self.assertNotIn(name, rows)
        self.assertRegex(rows, r"-  .*builds/tracked\n +Kept: holds files tracked by git")
        self.assertRegex(rows, r"-  .*builds/cloned\n +Kept: holds a git repository")
        self.assertRegex(rows, r"\d+\. .*builds/old\n +Holds packages: 1 ipa, 1 xcarchive")
        self.assertIn(time.strftime("%Y-%m-%d", time.localtime(time.time() - 40 * 86400)), rows)
        self.assertIn("None is that old", ask("older 60", "Enter to go back): "))
        question = ask("older 30", "to confirm: ")
        self.assertEqual(1, question.count("rm -rf --"))
        self.assertIn("Some of them hold packages or archives", question)
        self.assertIn("Nothing was removed", ask("y"))
        rows = ask(self.number(summary, "Game and native builds"), "Enter to go back): ")
        ask(f"{self.number(rows, 'builds/old')} {self.number(rows, 'new ' + chr(39))}", "to confirm: ")
        self.assertIn("Remaining: Game and native builds: 5 item(s)", ask("yes"))
        self.assertEqual({"tracked", "cloned", "worktree", ".gdignore", "tiny.log"}, {p.name for p in builds.iterdir()})

    def test_small_files_outside_git_are_kept(self):
        self.fake_lsof("echo n/somewhere\n")
        # The project is below the root of the repository
        game = self.src / "game"
        builds = game / "build"
        self.build(builds / "one")
        self.build(builds / "two")
        texts = {"probe's file.gd": "probe", "caf\u00e9/save 1.json": "{}", "line\nbreak": "x", "changed.gd": "code!"}
        for name, text in {**texts, "same.gd": "code", "empty": "", "X.app/info": "built"}.items():
            (builds / "one" / name).parent.mkdir(exist_ok=True)
            (builds / "one" / name).write_text(text)
        (game / "main.gd").write_text("code")
        (game / "project.godot").touch()
        (self.src / ".gitignore").write_text("build/\n")
        self.git(self.src, "init", "-q")
        self.git(self.src, "add", ".")

        summary, ask = self.menu("--projects", self.src)
        item = self.number(summary, "Game and native builds: 2 item(s)")

        def choose(name, prompt):
            return ask(self.number(ask(item, "Enter to go back): "), name), prompt)
        self.assertNotIn("not in git", choose("build/two", "to confirm: "))
        ask("")
        # A copy that can't be made leaves everything as it was
        (builds / "kept").mkdir(0o555)
        self.assertIn("They hold 4 small file(s) that are not in git", choose("build/one", "[Y/n] "))
        ask("", "to confirm: ")
        if os.geteuid() != 0:
            result = ask("yes")
            self.assertIn("Could not copy", result)
            self.assertIn("Nothing was removed", result)
            self.assertTrue((builds / "one/game.pck").exists())
            choose("build/one", "[Y/n] ")
            ask("", "to confirm: ")
        (builds / "kept").chmod(0o755)
        (builds / "kept/one").mkdir()
        self.assertIn("already exists", ask("yes"))
        self.assertTrue((builds / "one/game.pck").exists())
        (builds / "kept/one").rmdir()
        choose("build/one", "[Y/n] ")
        ask("", "to confirm: ")
        result = ask("yes")
        self.assertIn("Kept 4 small file(s)", result)
        self.assertIn("git ignores that folder", result)
        self.assertFalse((builds / "one").exists())
        kept = builds / "kept/one"
        self.assertEqual(texts, {str(p.relative_to(kept)): p.read_text() for p in kept.rglob("*") if p.is_file()})
        # The kept files are not a build
        self.assertNotIn("kept", ask(item, "Enter to go back): "))

    def test_derived_data_is_found_by_content(self):
        def derived(path, *missing):
            for name in ("Build/Products/Debug/Demo.app", "ModuleCache.noindex", "SourcePackages/node_modules"):
                if name.split("/")[0] not in missing:
                    (path / name).mkdir(parents=True)
                    (path / name / "file").write_bytes(b"x" * (1 << 20))
            key = "Other" if "key" in missing else "WorkspacePath"
            (path / "info.plist").write_text(f"<plist><dict><key>{key}</key><string>/x</string></dict></plist>")
        derived(self.src / "app/any name")
        for name, missing in {"DerivedData": "Build", "app/no-key": "key", "app/no-cache": "ModuleCache.noindex"}.items():
            derived(self.src / name, missing)
        summary, ask = self.menu("--projects", self.src)
        self.assertRegex(summary, r"MODERATE[^\n]*\n(?:.*\n)*? +\d+\. .*DerivedData in projects: 1 folder\(s\)")
        rows = ask(self.number(summary, "DerivedData in projects"), "Enter to go back): ")
        self.assertRegex(rows, r"app/any name\n +Holds built apps: Demo\.app")
        self.assertNotRegex(rows, "no-key|no-cache|/DerivedData")
        ask("1", "[y/N] ")
        self.assertIn("0 folder(s)", ask("y"))
        self.assertEqual({"no-key", "no-cache"}, {p.name for p in (self.src / "app").iterdir()})

    def test_worktrees(self):
        opened = self.home / "open"
        opened.write_text("/somewhere\n")
        self.fake_lsof('sed "s/^/n/" "$HOME/open"\n')
        origin = self.root / "origin"
        self.git(self.root, "init", "-q", "-b", "main", origin)
        (origin / ".gitignore").write_text(".env*\n!.env.example\n.wrangler/\nnode_modules/\n*.db\n")
        (origin / ".env.example").touch()
        self.git(origin, "add", ".")
        self.git(origin, "commit", "-qm", "one")
        repo = self.src / "repo"
        self.git(self.root, "clone", "-q", origin, repo)
        trees = {}
        for name in ("merged", "unpushed", "changed", "detached", "parked", "data", "locked", "busy", "late"):
            trees[name] = tree = self.src / "trees" / name
            detach = name in ("detached", "parked")
            self.git(repo, "worktree", "add", "-q", *(["--detach"] if detach else ["-b", name]), tree)
            (tree / "node_modules").mkdir()
            (tree / "node_modules/x.db").write_bytes(b"x" * (60 << 20))
        self.git(trees["unpushed"], "commit", "-q", "--allow-empty", "-m", "two")
        self.git(trees["detached"], "commit", "-q", "--allow-empty", "-m", "lost")
        (trees["changed"] / "new").touch()
        (trees["data"] / ".env.local").touch()
        (trees["data"] / "app/.wrangler/state/v3").mkdir(parents=True)
        (trees["data"] / "app/.wrangler/state/v3/x.sqlite").touch()
        self.git(repo, "worktree", "lock", trees["locked"])
        opened.write_text(f"{trees['busy']}/node_modules/x.db\n")

        result = self.scan("--projects", self.src, "--no-menu")
        self.assertEqual("", result.stderr)
        report = result.stdout
        for name, info in {
            "merged": ", 0 local change(s), already in origin/main)",
            "unpushed": ", 0 local change(s), 1 commit(s) on no remote)",
            "changed": ", 1 local change(s), already in origin/main)",
        }.items():
            self.assertRegex(report, rf"Git worktree: {name} \(last commit today" + re.escape(info))
        for name, problem in {
            "changed": "It has local changes", "detached": "It has commits on no branch, which would be lost",
            "data": "It has data that git ignores and would delete: .*\\.env\\.local", "locked": "It is locked",
            "busy": "It is in use by a running program", "merged": None, "unpushed": None, "parked": None,
        }.items():
            command = re.search(rf"Git worktree: {name} .*\n +\u21b3 (.*)", report)[1]
            self.assertRegex(command, f"^# {problem}" if problem else r"^git -C ")
            self.assertNotIn("--force", command)
        self.assertRegex(report, r"ignores and would delete: .*app/\.wrangler/state")

        summary, ask = self.menu("--projects", self.src)
        self.assertIn("Nothing here for hogspot to run", ask(self.number(summary, "Git worktree: data")))
        chosen = [self.number(summary, f"Git worktree: {name}") for name in ("merged", "unpushed", "late")]
        ask(" ".join(chosen), "to confirm: ")
        (trees["late"] / "new").touch()
        result = ask("yes")
        self.assertRegex(result, r"trees/late was kept\. It has local changes")
        commit = self.git(repo, "rev-parse", "unpushed")
        self.assertIn(f"The branch unpushed is still at {commit[:9]}", result)
        self.assertEqual(set(trees) - {"merged", "unpushed"}, {p.name for p in (self.src / "trees").iterdir()})

    @unittest.skipUnless(sys.platform == "darwin", "APFS")
    def test_apfs_clones_are_discounted(self):
        path = self.src / "node_modules"
        path.mkdir()
        (self.home / "original").write_bytes(os.urandom(20 << 20))
        (path / "own").write_bytes(os.urandom(12 << 20))
        subprocess.run(["cp", "-c", self.home / "original", path / "clone"], check=True)
        summary, ask = self.menu("--projects", self.src)
        ask(self.number(summary, "node_modules: 1 project"), "Enter to go back): ")
        self.assertIn("20.0 MB is also used by other files", ask("1", "[y/N] "))

    @unittest.skipUnless(shutil.which("lsof"), "needs lsof")
    def test_real_lsof(self):
        path = self.src / "caf\u00e9" / "node_modules"
        path.mkdir(parents=True)
        with open(path / "file", "w"):
            summary, ask = self.menu("--projects", self.src)
            self.assertIn("in use by a running program", ask(self.number(summary, "node_modules: 1 project")))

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
