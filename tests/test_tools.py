"""Cleanup commands whose tool is missing, broken or versioned, or that free less than expected. Run with python3 tests/test_tools.py."""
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
PNPM_HOME = "Library/pnpm" if sys.platform == "darwin" else ".local/share/pnpm"
BROKEN_SHIM = """#!/bin/bash
echo "mise ERROR No version is set for shim: ${0##*/}. Run mise use -g" >&2
echo "mise ERROR Version: 2026.12.4" >&2
exit 1
"""
# Each pnpm major has its own store; a prune is logged instead of done.
MISE = """#!/bin/bash
if [[ "$1" == ls ]]; then
  printf 'pnpm  %s\\n' 10.9.0 10.28.1 10.34.6 11.9.0 '12.19.0  ~/.config/mise/config.toml  12'
  exit
fi
[[ "$1" == x && "$3 $4" == "-- pnpm" ]] || exit 2
version=${2#pnpm@}; shift 4
case "$version" in 10.*) store=v10 ;; *) store=v11 ;; esac
case "$*" in
  "--store-dir "*" store path") echo "$2/$store" ;;
  "store prune --store-dir "*) echo "$version $4 $PWD" >> "$HOME/pruned" ;;
  *) exit 2 ;;
esac
"""
# The free space is whatever the test says; free-later only shows up after a wait
DF = """#!/bin/bash
fs=""; [[ "$1" != *T* ]] || fs=" btrfs"
echo "Filesystem${fs:+ Type} 1024-blocks Used Available Capacity Mounted on"
echo "/dev/disk$fs 100000000 50000000 $(cat "$HOME/free-kb") 50% /"
"""
STAT = """#!/bin/bash
[[ "$1 $2 $3" != "-f -c %T" ]] || { echo btrfs; exit; }
exec REAL "$@"
"""
SLEEP = """#!/bin/bash
[[ ! -f "$HOME/free-later" ]] || cat "$HOME/free-later" > "$HOME/free-kb"
"""
FREE_KB = 20_000_000


class ToolsTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        # Only these tools exist, so the result doesn't depend on the machine
        self.bins = self.root / "bin"
        self.bins.mkdir()
        for name in ("awk", "bash", "basename", "cat", "cut", "date", "dirname", "env", "find",
                     "grep", "head", "id", "ls", "mktemp", "paste", "rm", "sed", "sort",
                     "swapon", "tail", "tee", "tr", "uname", "wc", "xargs"):
            executable = shutil.which(name)
            if executable:
                (self.bins / name).symlink_to(executable)
        self.tool("df", DF)
        self.tool("sleep", SLEEP)
        self.tool("stat", STAT.replace("REAL", shutil.which("stat")))
        (self.home / "free-kb").write_text(str(FREE_KB))
        self.env = {
            **os.environ, "HOME": str(self.home), "LC_ALL": "C", "SUDO_USER": "", "PATH": str(self.bins),
            "XDG_CACHE_HOME": str(self.home / ".cache"),
            "XDG_DATA_HOME": str(self.home / ".local/share"),
        }

    def tool(self, name, text):
        path = self.bins / name
        path.unlink(missing_ok=True)  # it may be a link to the real tool
        path.write_text(text)
        path.chmod(0o755)

    def folders(self, sizes):
        """Creates folders that a fake du reports with these sizes, in MB (parents add up)."""
        cases = ""
        for name in sizes:
            (self.home / name).mkdir(parents=True)
        for path in {p for name in sizes for p in [Path(name), *Path(name).parents]} - {Path(".")}:
            total = sum(mb for name, mb in sizes.items() if Path(name).is_relative_to(path))
            cases += f'    "$HOME/{path}") kb={total * 1024} ;;\n'
        self.tool("du", '#!/bin/bash\nfor path do\n  case "$path" in\n' + cases +
                  "    *) continue ;;\n  esac\n  printf '%d\\t%s\\n' \"$kb\" \"$path\"\ndone\n")

    def scan(self, *args):
        return subprocess.run([SCRIPT, "--no-color", "--quick", "--no-menu", *args], env=self.env, cwd=self.root,
                              text=True, capture_output=True, check=True, timeout=60).stdout

    def scan_as_root(self, *args):
        """The same scan as root, real or of a user namespace, where it can't touch more than the user."""
        as_root = [] if os.geteuid() == 0 else [shutil.which("unshare") or "unshare", "-r"]
        if as_root and (not shutil.which("unshare") or subprocess.run([*as_root, "true"], capture_output=True).returncode):
            self.skipTest("needs root or user namespaces")
        return subprocess.run([*as_root, SCRIPT, "--no-color", "--no-menu", *args], env=self.env, cwd=self.root,
                              text=True, capture_output=True, check=True, timeout=60).stdout

    def menu(self):
        """Opens the menu and returns (summary, ask), where ask(answer, prompt) gives the output up to prompt."""
        master, slave = pty.openpty()
        proc = subprocess.Popen([SCRIPT, "--quick", "--no-color"], env=self.env, cwd=self.root,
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
                if not select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
                    self.fail(f"Waiting for {prompt!r}: {data!r}")
                data += os.read(master, 65536)
            return data.decode().replace("\r", "")
        return ask(None), ask

    def number(self, summary, text):
        return re.search(r"(\d+)\. .*" + re.escape(text), summary)[1]

    def test_each_pnpm_store_gets_its_version(self):
        self.folders({f"{PNPM_HOME}/store/v3": 60, f"{PNPM_HOME}/store/v10": 300,
                      f"{PNPM_HOME}/store/v11": 200, f"{PNPM_HOME}/.tools": 80})
        self.tool("pnpm", BROKEN_SHIM)
        self.tool("mise", MISE)
        base = self.home / PNPM_HOME / "store"
        for args in ((), ("--detail",)):
            report = self.scan(*args)
            self.assertIn(f'↳ cd ~ && mise x pnpm@10.34.6 -- pnpm store prune --store-dir "{base}"', report)
            self.assertIn(f'↳ cd ~ && mise x pnpm@12.19.0 -- pnpm store prune --store-dir "{base}"', report)
            self.assertIn("no pnpm that runs here uses store v3", report)
            self.assertRegex(report, r"MODERATE .*\(560\.0 MB in total\)")
        self.assertFalse((self.home / "pruned").exists())

        summary, ask = self.menu()
        self.assertRegex(summary, r"300\.0 MB  pnpm store: \S+/v10  \(at most\)")
        self.assertRegex(summary, r"60\.0 MB  pnpm store: \S+/v3  \(manual\)")
        self.assertIn("Nothing here for hogspot to run", ask(self.number(summary, "store/v3")))
        details = ask(self.number(summary, "store/v10"), "[y/N] ")
        self.assertIn("Run 1 command(s) (frees up to 300.0 MB)?", details)
        result = ask("y")
        self.assertIn("✓ pnpm store", result)
        self.assertNotIn("Expected", result)   # "up to" promises nothing
        self.assertEqual(f"10.34.6 {base} {self.home}\n", (self.home / "pruned").read_text())

    def test_pnpm_on_the_path_comes_first(self):
        self.folders({f"{PNPM_HOME}/store/v11": 200})
        self.tool("pnpm", '#!/bin/bash\n[[ "$3 $4" == "store path" ]] && echo "$2/v11"\n')
        self.tool("mise", MISE)
        self.assertIn("↳ cd ~ && pnpm store prune --store-dir", self.scan())

    def test_tool_that_does_not_run_is_manual(self):
        self.folders({".npm/_cacache": 300, ".bun/install/cache": 200, "go/pkg/mod": 100})
        self.tool("npm", BROKEN_SHIM)
        self.tool("go", '#!/bin/bash\n[[ "$1" == version ]] || echo "$*" >> "$HOME/go-ran"\n')
        report = self.scan()
        self.assertIn("↳ # npm is on the PATH but doesn't run (mise ERROR No version is set for shim: npm. "
                      "Run mise use -g). When it works, run: npm cache clean --force", report)
        self.assertIn("↳ # bun is not on the PATH. When it works, run: bun pm cache rm", report)
        self.assertIn("↳ go clean -modcache", report)

        summary, ask = self.menu()
        self.assertRegex(summary, r"Dev cache: ~/\.npm/_cacache  \(manual\)")
        self.assertIn("No pending SAFE item", ask("a"))
        self.assertIn("how:      npm is on the PATH but doesn't run", ask(self.number(summary, "~/.npm/_cacache")))
        self.assertIn("(frees ~100.0 MB)?", ask(self.number(summary, "~/go/pkg/mod"), "[y/N] "))
        ask("y")
        self.assertEqual("clean -modcache\n", (self.home / "go-ran").read_text())

    def clean_npm(self, npm):
        self.folders({".npm/_cacache": 300})
        self.tool("npm", npm)
        summary, ask = self.menu()
        self.assertIn("(frees ~300.0 MB)?", ask(self.number(summary, "~/.npm/_cacache"), "[y/N] "))
        result = ask("y")
        self.assertIn("✓ Dev cache: ~/.npm/_cacache", result)
        return result

    def test_npx_packages_have_their_own_command(self):
        self.folders({".npm/_cacache": 100, ".npm/_npx": 300})
        self.tool("npm", '#!/bin/bash\n[[ "$1" != cache ]] || echo "$*" >> "$HOME/npm-ran"\n')
        for args in ((), ("--detail",)):
            report = self.scan(*args)
            self.assertRegex(report, r"100\.0 MB  Dev cache: ~/\.npm/_cacache\n +↳ npm cache clean --force")
            self.assertRegex(report, r'300\.0 MB  Dev cache: ~/\.npm/_npx\n +↳ rm -rf "\S+/\.npm/_npx"')
            self.assertRegex(report, r"SAFE .*\(400\.0 MB in total\)")

        summary, ask = self.menu()
        self.assertIn("(frees ~300.0 MB)?", ask(self.number(summary, "~/.npm/_npx"), "[y/N] "))
        self.assertIn("✓ Dev cache: ~/.npm/_npx", ask("y"))
        self.assertFalse((self.home / ".npm/_npx").exists())
        self.assertTrue((self.home / ".npm/_cacache").exists())
        self.assertFalse((self.home / "npm-ran").exists())

    def test_gradle_counts_only_what_the_command_deletes(self):
        self.folders({".gradle/caches": 300, ".gradle/wrapper/dists": 200})
        summary, ask = self.menu()
        self.assertRegex(summary, r"200\.0 MB  Dev cache: ~/\.gradle/wrapper/dists  \(manual\)")
        self.assertIn("(frees ~300.0 MB)?", ask(self.number(summary, "~/.gradle/caches"), "[y/N] "))

    def test_space_that_comes_back_late(self):
        later = FREE_KB + 300 * 1024
        result = self.clean_npm(f'#!/bin/bash\n[[ "$1" != cache ]] || echo {later} > "$HOME/free-later"\n')
        self.assertIn("Waiting for the disk", result)
        self.assertIn("(+300.0 MB)", result)
        self.assertNotIn("Expected", result)

    def test_space_that_does_not_come_back(self):
        result = self.clean_npm("#!/bin/bash\n")
        self.assertIn("(no change)", result)
        self.assertIn("⚠ Expected ~300.0 MB, but the disk gained nothing.", result)
        if sys.platform == "linux":
            self.assertIn("Snapshots (btrfs) may still hold it", result)
            self.assertIn("To see them: sudo btrfs subvolume list -s /", result)
        else:
            self.assertIn("shared with other folders", result)

    def snapper(self, *snapshots, home_device=35):
        """Snapper keeps / (device 35); snapshots are "number|default|active", none = only root can list them."""
        rows = "\n".join(f"{row}|2026-12-15 23:43:21|4.6.1-1" for row in ("0|no|no", *snapshots))
        self.tool("snapper", f"""#!/bin/bash
case "$*" in
  *" list-configs "*) printf '%s\\n' 'subvolume|config' '/|root' ;;
  *" -c root list "*) {f"printf '%s' 'number|default|active|date|description{chr(10)}{rows}{chr(10)}'" if snapshots else "echo 'No permissions.'; exit 1"} ;;
  *) exit 1 ;;
esac
""")
        self.tool("stat", STAT.replace("exec REAL", f"""case "$*" in
  "-L -c %d /"|"-L -c %d $HOME/docker") echo 35; exit ;;
  "-L -c %d $HOME"*) echo {home_device}; exit ;;
esac
exec REAL""").replace("REAL", shutil.which("stat")))
        self.tool("findmnt", "#!/bin/bash\necho rw,noatime,compress=zstd:1\n")

    @unittest.skipUnless(sys.platform == "linux", "Btrfs only exists on Linux")
    def test_snapshots_are_blamed_only_for_what_they_keep(self):
        # /home is another subvolume: a snapshot of / has nothing of it
        self.snapper("5|no|no", home_device=56)
        result = self.clean_npm("#!/bin/bash\n")
        self.assertIn("⚠ Expected ~300.0 MB, but the disk gained nothing.", result)
        self.assertIn("It isn't snapper", result)
        self.assertIn("This disk compresses files", result)
        self.assertIn("sudo lsof -nP +L1 | awk 'NR == 1 || $7 > 104857600'", result)
        self.assertNotRegex(result, "may still hold|snapper (-c|list)")

        # In the same subvolume, it says which ones have to go: all of them, once there is a new one
        shutil.rmtree(self.home / ".npm")
        self.snapper("1|no|no", "4|no|no", "5|no|no")
        result = self.clean_npm("#!/bin/bash\n")
        self.assertIn("snapper keeps snapshots of /, where 300.0 MB of this was", result)
        self.assertIn('sudo snapper -c root create -c number -d "after hogspot" && '
                      "sudo snapper -c root delete --sync 1 4 5\n", result)
        self.assertNotIn("It isn't snapper", result)

        # Never numbers it isn't sure of: without root, or with one in use
        for snapshots in ((), ("4|no|yes", "5|no|no"), ("4|no|", "5|no|no")):
            shutil.rmtree(self.home / ".npm")
            self.snapper(*snapshots)
            result = self.clean_npm("#!/bin/bash\n")
            self.assertIn("sudo snapper -c root list ", result)
            self.assertIn("delete --sync <numbers>\n", result)

        # Nothing to blame when there isn't any
        shutil.rmtree(self.home / ".npm")
        self.snapper("")
        self.assertIn("It isn't snapper", self.clean_npm("#!/bin/bash\n"))

    @unittest.skipUnless(sys.platform == "linux", "Btrfs only exists on Linux")
    def test_docker_is_where_its_daemon_says(self):
        # The item has no folder, and the home is in another subvolume
        (self.home / "docker").mkdir()
        self.snapper("5|no|no", home_device=56)
        self.tool("docker", """#!/bin/bash
case "$*" in
  "info -f {{.DockerRootDir}}") echo "$HOME/docker" ;;
  "system df --format"*) echo "2GB (100%)" ;;
esac
""")
        summary, ask = self.menu()
        self.assertIn("Docker (reclaimable", summary)
        ask(self.number(summary, "Docker (reclaimable"), "to confirm: ")
        self.assertRegex(ask("yes"), r"snapper keeps snapshots of /, where \d\S* GB of this was")

    @unittest.skipUnless(sys.platform == "linux", "Btrfs only exists on Linux")
    def test_space_discounted_for_a_snapshot_says_how_to_get_it_back(self):
        self.folders({".npm/_cacache": 300})
        self.tool("npm", "#!/bin/bash\n")
        self.tool("btrfs", """#!/bin/bash
echo " 314572800   0   314572800  $HOME/.npm/_cacache"
""")
        for snapshots, blamed in (("5|no|no", True), ("", False)):
            self.snapper(snapshots)
            summary, ask = self.menu()
            self.assertIn("(frees almost nothing)?", ask(self.number(summary, "~/.npm/_cacache"), "[y/N] "))
            result = ask("y")
            self.assertNotIn("Expected", result)
            self.assertEqual(blamed, "⚠ 300.0 MB is shared and may still be on the disk." in result)
            self.assertEqual(blamed, "delete --sync 5\n" in result)

    def test_part_of_the_space_comes_back(self):
        later = FREE_KB + 200 * 1024
        result = self.clean_npm(f'#!/bin/bash\n[[ "$1" != cache ]] || echo {later} > "$HOME/free-later"\n')
        self.assertIn("⚠ Expected ~300.0 MB, but the disk gained only 200.0 MB.", result)

    def test_hard_links_to_other_folders_are_discounted(self):
        self.folders({".npm/_cacache": 300})
        self.tool("npm", f'#!/bin/bash\n[[ "$1" != cache ]] || echo {FREE_KB + 236 * 1024} > "$HOME/free-later"\n')
        cache, installed = self.home / ".npm/_cacache", self.home / "installed"
        installed.mkdir()
        (cache / "used").write_bytes(os.urandom(64 << 20))
        os.link(cache / "used", installed / "used")
        (cache / "only here").write_bytes(os.urandom(32 << 20))
        os.link(cache / "only here", cache / "twice")
        summary, ask = self.menu()
        details = ask(self.number(summary, "~/.npm/_cacache"), "[y/N] ")
        self.assertIn("shared:   64.0 MB is also used by other files", details)
        self.assertIn("(frees ~236.0 MB)?", details)
        ask("n")
        self.assertIn("300.0 MB  Dev cache: ~/.npm/_cacache  (64.0 MB shared)", ask("a", "[y/N] "))
        result = ask("y")
        self.assertIn("(+236.0 MB)", result)
        self.assertNotIn("Expected", result)

    @unittest.skipUnless(sys.platform == "linux", "Btrfs only exists on Linux")
    def test_btrfs_clones_are_discounted(self):
        self.folders({".npm/_cacache": 300})
        self.tool("npm", "#!/bin/bash\n")
        self.tool("btrfs", """#!/bin/bash
[[ "$*" == "filesystem du -s --raw $HOME/.npm/_cacache" ]] || exit 1
echo "     Total   Exclusive  Set shared  Filename"
echo " 314572800   ${EXCLUSIVE}   104857600  $HOME/.npm/_cacache"
""")
        for exclusive, text in ((209715200, "frees ~200.0 MB"), (0, "frees almost nothing")):
            self.env["EXCLUSIVE"] = str(exclusive)
            summary, ask = self.menu()
            self.assertIn(f"({text})?", ask(self.number(summary, "~/.npm/_cacache"), "[y/N] "))

    @unittest.skipUnless(sys.platform == "linux", "Btrfs is only on Linux")
    def test_btrfs_subvolumes_are_part_of_the_root(self):
        # /home and the pacman cache are subvolumes of the root; /data is another Btrfs
        self.tool("find", """#!/bin/bash
[[ "${*: -1}" == '%D\\t%y\\t%p\\n' ]] || exec REAL "$@"
case "$1" in
  /) printf '%s\\td\\t%s\\n' 35 /usr 35 /var 57 /home 70 /data 28 /proc ;;
  /home) printf '57\\td\\t/home/hog-ana\\n' ;;
  /var) printf '35\\td\\t/var/hog-cache\\n' ;;
esac
""".replace("REAL", shutil.which("find")))
        self.tool("stat", """#!/bin/bash
case "$*" in
  "-f -c %T "*) echo btrfs ;;
  "-c %d /home") echo 57 ;;
  "-c %d /"|"-c %d /var") echo 35 ;;
  *) exec REAL "$@" ;;
esac
""".replace("REAL", shutil.which("stat")))
        self.tool("findmnt", """#!/bin/bash
case "$*" in
  "-lno MAJ:MIN,TARGET") printf '%s %s\\n' ' 0:33' / ' 0:33' /home ' 0:33' /var/hog-cache/pkg ' 0:70' /data ' 0:28' /proc ;;
  *" /data") echo ' 0:70' ;;
  *" /proc") echo ' 0:28' ;;
  *) echo ' 0:33' ;;
esac
""")

        def du(home_gb):
            sizes = {"/usr": 10, "/home/hog-ana": home_gb, "/var/hog-cache": 2, "/var/hog-cache/pkg": 3, "/data": 500}
            self.tool("du", '#!/bin/bash\nfor path do\n  case "$path" in\n' +
                      "".join(f"    {path}) printf '%d\\t%s\\n' {gb * 1024 ** 2} \"$path\" ;;\n"
                              for path, gb in sizes.items()) + "  esac\ndone\n")

        # df says 47.7 GB are in use
        du(40)
        out = self.scan("--full")
        for line in ("40.0 GB  /home/hog-ana", "3.0 GB  /var/hog-cache/pkg", "Measured: 55.0 GB of 47.7 GB",
                     "Btrfs compresses files"):
            self.assertIn(line, out)
        self.assertNotIn("/data", out)
        self.assertNotRegex(out, "no folder accounts for|unaccounted for")

        # What is really missing is blamed on the snapshots first, but only root can tell
        du(20)
        self.assertIn("12.7 GB in use that no folder accounts for: Btrfs snapshots?", self.scan_as_root("--quick"))

    @unittest.skipUnless(sys.platform == "linux", "Btrfs only exists on Linux")
    def test_btrfs_snapshots_are_measured_and_offered(self):
        self.folders({".npm/_cacache": 60})
        self.tool("btrfs", """#!/bin/bash
[[ "$1 $2 $3 $4" == "filesystem du -s --raw" ]] || exit 1
echo "     Total   Exclusive  Set shared  Filename"
for row in "1 7000" "2 600" "3 900" "4 800" "5 1" "6 700"; do
  echo " 9999999999 $((${row#* } * 1048576)) 5 /.snapshots/${row% *}/snapshot"
done
""")
        snapper = """#!/bin/bash
case "$*" in
  *" list-configs "*) printf '%s\\n' 'subvolume|config' '/home|home' '/|root' ;;
  *" -c root list "*)
    echo 'number|default|active|date|description'
    echo '0|no|no||current'
    echo '1|no|no|2026-12-11 21:59:48|"4.6.0 | ""x"" `id` $(id)"'
    echo '2|no|yes|2026-12-12 10:00:00|booted'
    echo '3|yes|no|2026-12-13 10:00:00|next boot'
    echo '4|no||2026-12-14 10:00:00|unclear'
    echo '5|no|no|2026-12-15 10:00:00|tiny'
    echo '6|no|no|2026-12-16 10:00:00|newest' ;;
  *) exit 1 ;;
esac
"""
        self.tool("snapper", snapper)
        out = self.scan_as_root("--full")
        self.assertRegex(out, r"6\.8 GB +1  2026-12-11 21:59  4\.6\.0 \| x `id` \$\(id\)\n")
        self.assertRegex(out, r"600\.0 MB +2  2026-12-12 10:00  booted  \(in use\)")
        self.assertRegex(out, r"900\.0 MB +3  .*\(in use\)")
        self.assertRegex(out, r"700\.0 MB +6  .*\(the latest: your way back, not offered\)")
        # Only the one that snapper says is free to go, is big enough and isn't the latest
        self.assertEqual(re.findall(r"↳ (sudo snapper .*? --sync \d+)", out), ["sudo snapper -c root delete --sync 1"])
        self.assertRegex(out, r"REVIEW .*\(6\.8 GB in total\)\n.* Btrfs snapshot 1 .*\(at most\)")

        self.assertIn("What several snapshots share isn't in any of these sizes", out)
        # Trading them all for a new one only shows when all of them are free to go
        self.assertNotIn("after hogspot", out)
        self.tool("snapper", snapper.replace("|no|yes|", "|no|no|").replace("|yes|no|", "|no|no|").replace("|no||", "|no|no|"))
        self.assertIn('create -c number -d "after hogspot" && sudo snapper -c root delete --sync 1 2 3 4 5 6\n',
                      self.scan_as_root("--full"))

        # Nothing is offered without a clear answer from snapper, but the sizes still show
        for broken in (snapper.replace("'/|root'", "'/|a;b'"), "#!/bin/bash\nexit 1\n"):
            self.tool("snapper", broken)
            out = self.scan_as_root("--full")
            self.assertRegex(out, r"6\.8 GB +1 ")
            self.assertNotIn("delete --sync", out)

        # Without root, or in a hurry, it doesn't try
        self.tool("snapper", snapper)
        self.assertNotIn("Btrfs snapshot 1", self.scan_as_root("--quick"))

    def test_mise_cache_has_its_own_command(self):
        cache = ("Library/Caches" if sys.platform == "darwin" else ".cache") + "/mise"
        self.folders({cache: 300})
        (self.home / cache / "python/pyenv/.git").mkdir(parents=True)
        self.tool("mise", MISE)
        report = self.scan()
        self.assertRegex(report, r"SAFE .*\(300\.0 MB in total\)")
        self.assertIn("↳ mise cache clear  #", report)
        self.assertNotIn("git repo(s)", report)

    @unittest.skipUnless(sys.platform == "linux", "pacman only exists on Linux")
    def test_pacman_cache_counts_what_paccache_frees(self):
        self.folders({"pkg": 3072})
        self.tool("pacman", "#!/bin/bash\n")
        self.tool("pacman-conf", '#!/bin/bash\n[[ "$1" != CacheDir ]] || echo "$HOME/pkg/"\n')
        report = self.scan()
        self.assertIn("↳ sudo pacman -Scc", report)
        self.assertNotIn("paccache", report)

        self.tool("paccache", '#!/bin/bash\necho "==> no candidate packages found for pruning"\n')
        report = self.scan()
        self.assertRegex(report, r"3\.0 GB  pacman cache: latest version of each package\n +↳ sudo paccache -rk0")
        self.assertNotIn("old package versions", report)

        self.tool("paccache", """#!/bin/bash
[[ "$1" == -dk1 ]] || exit 1
echo; echo "==> finished dry run: 5 candidates (disk space saved: 1.25 GiB)"
""")
        report = self.scan()
        self.assertRegex(report, r"SAFE .*\(1\.2 GB in total\)")
        self.assertRegex(report, r"1\.2 GB  pacman cache: old package versions\n +↳ sudo paccache -rk1")
        self.assertRegex(report, r"1\.8 GB  pacman cache: latest version of each package")


if __name__ == "__main__":
    unittest.main()
