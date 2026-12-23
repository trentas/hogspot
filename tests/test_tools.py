"""Cleanup commands whose tool is missing, broken or versioned, or that free less than expected. Run with python3 tests/test_tools.py."""
import datetime
import json
import os
import plistlib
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
# 'system df' fails while df-error exists, as with a broken container
DOCKER = """#!/bin/bash
case "$*" in
  info) ;;
  "info -f {{.DockerRootDir}}") echo "$HOME/docker" ;;
  "system df"*)
    [[ ! -f "$HOME/df-error" ]] || { cat "$HOME/df-error" >&2; exit 1; }
    case "$*" in
      *" -v "*) tr '|' '\\037' < "$HOME/docker-data" ;;
      *Reclaimable*) cat "$HOME/docker-df" ;;
      *) echo "TYPE  RECLAIMABLE" ;;
    esac ;;
  "ps -a --filter status=dead"*) [[ ! -f "$HOME/dead" ]] || cat "$HOME/dead" ;;
  "image inspect --format {{json .Identity}} "*) [[ -f "$HOME/identity" ]] && cat "$HOME/identity" ;;
  "image inspect --format {{len .RepoDigests}} "*) printf '1\\n1\\n' ;;
  "volume inspect "*) echo "app_db 2026-11-12T16:16:11-03:00" ;;
  "builder prune -af"|"image prune "*|"rm -v "*|"volume rm "*)
    echo "$*" >> "$HOME/ran"
    [[ ! -f "$HOME/after" ]] || { cat "$HOME/after" > "$HOME/docker-df"; } ;;
  *) echo "unexpected: $*" >> "$HOME/ran"; exit 2 ;;
esac
"""
DOCKER_DF = """Images|3GB (50%)
Containers|300MB (50%)
Local Volumes|900MB (50%)
Build Cache|2GB
"""
DOCKER_DATA = """I|sha256:aaa|<none>|0|100MB|
I|sha256:bbb|app-api|0|1GB|
I|sha256:ccc|postgres|0|1GB|
I|sha256:ddd|postgres|1|1GB|
C|0123456789abcdef|exited|200MB|a=b,org.testcontainers=true,c=d|
C|1123456789abcdef|running|200MB|org.testcontainers=true|
C|2123456789abcdef|exited|100MB|com.docker.compose.project=app|
V|app_db|0|800MB|x=y,com.docker.compose.project=app|
V|in_use|1|800MB||
V|$(touch pwned)|0|800MB||
"""
PULL, BUILD = '{"Pull":[{"Repository":"docker.io/x"}]}\n', '{"Build":[{"Ref":"x"}]}\n'
FREE_KB = 20_000_000


class ToolsTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.home = self.root / "home"
        self.home.mkdir()
        # A copy that doesn't look at the disk of this machine
        self.data = self.root / "data"
        self.script = self.root / "hogspot.sh"
        text = Path(SCRIPT).read_text()
        for line, path in (("DATA_ROOT=/System/Volumes/Data\n", self.data), ("SYSTEM_TMP=/private/tmp\n", self.root / "tmp")):
            self.assertEqual(1, text.count(line))
            text = text.replace(line, f"{line.split('=')[0]}='{path}'\n")
        self.script.write_text(text)
        self.script.chmod(0o755)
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
            **os.environ, "HOME": str(self.home), "LC_ALL": "C", "SUDO_USER": "", "CLAUDE_CODE_TMPDIR": "/nonexistent", "PATH": str(self.bins),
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
        return subprocess.run([self.script, "--no-color", "--quick", "--no-menu", *args], env=self.env, cwd=self.root,
                              text=True, capture_output=True, check=True, timeout=60).stdout

    def scan_as_root(self, *args):
        """The same scan as root, real or of a user namespace, where it can't touch more than the user."""
        as_root = [] if os.geteuid() == 0 else [shutil.which("unshare") or "unshare", "-r"]
        if as_root and (not shutil.which("unshare") or subprocess.run([*as_root, "true"], capture_output=True).returncode):
            self.skipTest("needs root or user namespaces")
        return subprocess.run([*as_root, self.script, "--no-color", "--no-menu", *args], env=self.env, cwd=self.root,
                              text=True, capture_output=True, check=True, timeout=60).stdout

    def menu(self, *args):
        """Opens the menu and returns (summary, ask), where ask(answer, prompt) gives the output up to prompt."""
        master, slave = pty.openpty()
        proc = subprocess.Popen([self.script, "--no-color", *(args or ["--quick"])], env=self.env, cwd=self.root,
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
        self.docker()
        summary, ask = self.menu()
        ask(self.number(summary, "Docker: build cache"), "[y/N] ")
        self.assertRegex(ask("y"), r"snapper keeps snapshots of /, where \d\S* GB of this was")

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

    def docker(self):
        self.tool("docker", DOCKER)
        (self.home / "docker-df").write_text(DOCKER_DF)
        (self.home / "docker-data").write_text(DOCKER_DATA)
        (self.home / "identity").write_text(BUILD + PULL)

    def test_docker_items(self):
        self.docker()
        report = self.scan()
        items = {d: (float(mb), c) for mb, d, c in re.findall(r"\d+\. +([\d.]+) [MG]B  (Docker.*)\n +\u21b3 (.*)", report)}
        self.assertEqual({
            "Docker: build cache": "docker builder prune -af",
            "Docker: 1 untagged image(s)": "docker image prune -f",
            "Docker: 1 stopped test container(s)": "docker rm -v 0123456789ab  # left by Testcontainers; their anonymous volumes go too",
            "Docker: 2 image(s) without a container, 1 built here":
                "docker image prune -af  # the ones built here can't be downloaded again",
            "Docker: other stopped containers":
                "# what they wrote outside a volume is lost with them. See: docker ps -a -s, then docker rm <container>",
            "Docker volume app_db (project app, created 2026-11-12)": "docker volume rm app_db  # it may be the only copy of a database",
        }, {name: command for name, (_, command) in items.items()})
        self.assertNotIn("--volumes", self.scan("--full"))
        self.assertNotIn("pwned", report)
        risk = {name: re.findall(r"^  (SAFE|MODERATE|REVIEW) \u2014", report[:report.index(name)], re.M)[-1] for name in items}
        self.assertEqual(["SAFE", "SAFE", "MODERATE", "REVIEW", "REVIEW", "REVIEW"], [
            risk[next(n for n in items if text in n)] for text in
            ("build cache", "untagged", "test container", "without a container", "other stopped", "volume app_db")])
        # Pulled images come back; without the field of Docker 29, the digests tell
        for identity in (PULL * 2, None):
            (self.home / "identity").unlink()
            if identity:
                (self.home / "identity").write_text(identity)
            else:
                (self.home / "identity").mkdir()
            report = self.scan()
            self.assertIn("Docker: 2 image(s) without a container\n", report)
            self.assertIn("they are downloaded again when needed", report)

    def test_docker_cleanup_runs_only_what_was_chosen(self):
        self.docker()
        ran = self.home / "ran"
        summary, ask = self.menu()
        ask("a", "[y/N] ")
        ask("y")
        self.assertEqual("builder prune -af\nimage prune -f\n", ran.read_text())
        ran.unlink()
        # Once the test container is gone, so can its image
        (self.home / "after").write_text(DOCKER_DF.replace("Images|3GB", "Images|5GB"))
        (self.home / "docker-data").write_text(DOCKER_DATA.replace("|<none>|0|", "|<none>|1|").replace("ddd|postgres|1", "ddd|postgres|0")
                                               .replace("C|0123456789abcdef|exited", "C|0123456789abcdef|removed"))
        ask(self.number(summary, "stopped test container"), "[y/N] ")
        result = ask("y")
        if sys.platform == "darwin":
            self.assertIn("Docker keeps its data in a disk image", result)
            self.assertNotIn("Expected", result)
        self.assertEqual("rm -v 0123456789ab\n", ran.read_text())
        self.assertRegex(ask("l"), r"4\.7 GB  Docker: 3 image\(s\) without a container")
        ran.unlink()
        ask(self.number(summary, "Docker volume app_db"), "to confirm: ")
        ask("yes")
        self.assertEqual("volume rm app_db\n", ran.read_text())

    def test_docker_df_that_fails_is_reported(self):
        self.docker()
        report = self.scan()
        self.assertIn("Docker: build cache", report)
        self.assertNotIn("wasn't measured", report)
        (self.home / "df-error").write_text("\nError response from daemon: rw layer snapshot not found\n")
        report = self.scan()
        self.assertNotIn("Docker: build cache", report)
        self.assertIn("'docker system df' failed (Error response from daemon: rw layer snapshot not found)", report)
        self.assertNotIn("docker rm -f", report)
        (self.home / "dead").write_text("87a5e52bc9df\tconfident_galileo\nc53d561dbfa7\tzealous_lumiere\n")
        self.assertIn("run again: docker rm -f 87a5e52bc9df c53d561dbfa7", self.scan())
        # Harmless ones only show up in the section, not as something unmeasured
        (self.home / "df-error").unlink()
        self.assertNotIn("docker rm -f", self.scan())
        full = self.scan("--full")
        self.assertIn("confident_galileo", full)
        self.assertIn("docker rm -f 87a5e52bc9df c53d561dbfa7", full)

    @unittest.skipUnless(sys.platform == "darwin", "on Linux, find -xdev leaves other filesystems out")
    def test_network_mounts_are_left_out(self):
        (self.bins / "du").symlink_to(shutil.which("du"))
        mounts = ["OrbStack", "odd [x] (1) * name"]
        local = ["src", "disk", "odd x (1) other name"]
        for name in [*mounts, *local]:
            (self.home / name / "app/node_modules").mkdir(parents=True)
            with open(self.home / name / "huge.img", "wb") as file:
                file.truncate(1100 << 20)  # sparse
        self.tool("mount", "#!/bin/bash\ncat <<'END'\n"
                  "/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)\n"
                  f"OrbStack:/OrbStack on {self.home}/OrbStack (nfs, nodev, nosuid, noatime, mounted by me)\n"
                  f"//me@nas/x on {self.home}/{mounts[1]} (smbfs, nodev, nosuid, mounted by me)\n"
                  f"/dev/disk9s1 on {self.home}/disk (apfs, local, nodev, journaled)\nEND\n")

        def full(*args):
            return subprocess.run([self.script, "--no-color", "--no-menu", "--full", *args], env=self.env, cwd=self.root,
                                  text=True, capture_output=True, check=True, timeout=60).stdout
        for report in (full("--projects", self.home), full()):
            self.assertIn("node_modules: 3 project folder(s)", report)
            for name in mounts:
                self.assertIn(f"Network mount left out: ~/{name}\n", report)
                self.assertNotIn(f"{name}/app/node_modules", report)
                self.assertNotIn(f"{name}/huge.img", report)
            for name in local:
                self.assertIn(f"{name}/app/node_modules", report)
        for name in local:
            self.assertIn(f"{self.home}/{name}/huge.img", report)
        # Asked for by name, a folder inside a mount is still scanned
        self.assertIn("node_modules: 1 project folder(s)", full("--projects", self.home / "OrbStack/app"))

    def test_claude_code_session_files(self):
        for name in ("git", "du", "ln"):
            (self.bins / name).symlink_to(shutil.which(name))
        real = shutil.which("ps") or "false"
        # ps lists what $HOME/ps says; ps -p asks about a process of the registry
        self.tool("ps", f'#!/bin/bash\n[[ "$1" != -p ]] || {{ [[ "$2" == 4242 ]]; exit; }}\ncat "$HOME/ps"; exit 0\n# {real}\n')
        self.tool("lsof", '#!/bin/bash\n[[ -f "$HOME/open" ]] || exit 1\necho n/somewhere; sed "s/^/n/" "$HOME/open"\n')
        self.tool("stat", '#!/bin/bash\n[[ "$1 $2" != "-c %W" ]] || { cat "$HOME/born" 2>/dev/null || echo 0; exit; }\n'
                  f'[[ "$1 $2" != "-f %B" ]] || {{ cat "$HOME/born"; exit; }}\nexec {shutil.which("stat")} "$@"\n')
        (self.home / "open").touch()
        temp = self.root / "temp"
        root = temp / f"claude-{os.geteuid()}"
        self.env.update(CLAUDE_CODE_TMPDIR=str(temp), CLAUDE_CODE_SESSION_ID="")
        ids = {name: f"{i}a9178cb-b0e8-4185-bb54-b28a3df8d974" for i, name in enumerate(("mine", "open", "resumed", "saved"))}
        work, busy, linked = root / "s/111", root / "s/222", root / "s/333"
        saved = root / "-src-app" / ids["saved"]
        paths = [work, busy, linked, *(root / "-src-app" / i for i in ids.values())]
        two_days = time.time() - 2 * 86400
        for path in paths:
            path.mkdir(parents=True)
            (path / "data").write_bytes(bytes(11 << 20))
        (root / "s/not-a-session").mkdir()
        (root / "s/not-a-session/data").write_bytes(bytes(11 << 20))

        def git(repo, *args):
            subprocess.run([shutil.which("git"), "-C", repo, "-c", "user.name=T", "-c", "user.email=t@localhost",
                            "-c", "commit.gpgsign=false", *args], env=self.env, check=True, capture_output=True)
        origin = self.home / "origin"
        origin.mkdir()
        git(origin, "init", "-q")
        git(origin, "commit", "-q", "--allow-empty", "-m", "one")
        for name in ("clean", "dirty", "ahead"):
            git(self.home, "clone", "-q", origin, work / name)
        (work / "dirty/new").touch()
        git(work / "ahead", "commit", "-q", "--allow-empty", "-m", "two")
        git(self.home, "clone", "-q", origin, saved / "clean")
        git(origin, "worktree", "add", "-q", "-b", "side", linked / "tree")
        registry = self.home / ".claude-work/sessions"
        registry.mkdir(parents=True)
        (registry / "4242.json").write_text('{"pid":4242,"sessionId":"%s"}' % ids["open"])
        (registry / "4343.json").write_text('{"pid":4343,"sessionId":"%s"}' % ids["resumed"])
        for file in root.rglob("*"):
            os.utime(file, (two_days, two_days), follow_symlinks=False)
        (self.home / "born").write_text(str(int(two_days)))
        uid = os.geteuid()
        (self.home / "ps").write_text(f"{uid} 01:00:00 /usr/bin/claude-helper\n{uid} 03-00:00:00 bash\n")
        self.env["CLAUDE_CODE_SESSION_ID"] = ids["mine"]
        (self.home / "open").write_text(f"{busy}/data\n")

        summary, ask = self.menu("--full")
        self.assertIn("Claude Code temporary files: 7 session(s)", summary)
        self.assertNotIn("not-a-session", summary)
        item = self.number(summary, "Claude Code temporary files")
        rows = ask(item, "Enter to go back): ")
        kept = dict(re.findall(r"-  .*?(\S+)\n +Kept: (.*)", rows))
        self.assertEqual({str(busy): "in use by a running program",
                          str(root / "-src-app" / ids["mine"]): "hogspot is running in this session",
                          str(root / "-src-app" / ids["open"]): "the session is open"},
                         {k.replace("~", str(self.home)): v for k, v in kept.items()})
        self.assertRegex(rows, r"s/111\n +Git: 3 repositories, 1 with uncommitted changes, 1 with commits on no remote")
        self.assertRegex(rows, ids["saved"] + r"\n +Git: 1 repositories, nothing unsaved")
        self.assertIn(time.strftime("%Y-%m-%d", time.localtime(two_days)), rows)
        ask("")
        # A Claude Code older than the folders may own them, unless it is somebody else's
        (self.home / "ps").write_text(f"{uid + 1} 03-00:00:00 claude\n")
        self.assertEqual(3, ask(item, "Enter to go back): ").count("Kept:"))
        ask("")
        (self.home / "ps").write_text(f"{uid} 03-00:00:00 claude\n")
        self.assertEqual(4, ask(item).count("Kept: may belong to a Claude Code that is still running"))
        # A newer one doesn't, until something changes in there
        (self.home / "ps").write_text(f"{uid} 01:00:00 claude\n")
        os.utime(saved / "data")
        self.assertEqual(1, ask(item, "Enter to go back): ").count("Kept: may belong"))
        ask("")
        # Nobody knows
        (self.home / "open").unlink()
        self.assertEqual(7, ask(item).count("Kept: couldn't check whether it is in use"))
        (self.home / "open").touch()
        (self.home / "ps").write_text("")
        self.assertIn("Kept: couldn't check whether Claude Code is running", ask(item))

        (self.home / "ps").write_text(f"{uid} 01:00:00 claude\n")
        (linked / "tree/new").touch()
        os.utime(linked / "tree/new", (two_days, two_days))
        rows = ask(item, "Enter to go back): ")
        self.assertIn("Claude Code is running", ask(self.number(rows, "s/333"), "to confirm: "))
        self.assertIn("git refused to remove a worktree in it", ask("yes"))
        self.assertTrue((linked / "data").exists())
        (linked / "tree/new").unlink()
        os.utime(linked / "tree", (two_days, two_days))
        rows = ask(item, "Enter to go back): ")
        ask(f"{self.number(rows, 's/333')} {self.number(rows, 's/111')}", "to confirm: ")
        self.assertIn("5 session(s)", ask("yes"))
        self.assertFalse(linked.exists() or work.exists())
        self.assertNotIn("tree", subprocess.check_output(["git", "-C", origin, "worktree", "list"], env=self.env, text=True))
        subprocess.run(["git", "-C", origin, "rev-parse", "-q", "--verify", "side"], env=self.env, check=True, capture_output=True)

    def test_claude_code_folder_of_someone_else_is_ignored(self):
        (self.bins / "du").symlink_to(shutil.which("du"))
        temp = self.root / "temp"
        real = self.root / "elsewhere/s/111"
        real.mkdir(parents=True)
        (real / "data").write_bytes(bytes(11 << 20))
        temp.mkdir()
        (temp / f"claude-{os.geteuid()}").symlink_to(self.root / "elsewhere")
        self.env["CLAUDE_CODE_TMPDIR"] = str(temp)
        report = subprocess.run([self.script, "--no-color", "--no-menu", "--full"], env=self.env, cwd=self.root,
                                text=True, capture_output=True, check=True, timeout=60).stdout
        self.assertNotIn("s/111", report)

    @unittest.skipUnless(sys.platform == "darwin", "macOS")
    @unittest.skipIf(os.geteuid() == 0, "root can read every folder")
    def test_macos_disk_map(self):
        for name in ("du", "tee", "chmod"):
            (self.bins / name).unlink(missing_ok=True)
            (self.bins / name).symlink_to(shutil.which(name))
        data = self.data
        used = self.root / "used"
        self.tool("df", f'#!/bin/bash\necho header\necho "x 9 $(cat {used}) 9 9% {data}"\n')
        self.home = data / "Users/me"
        self.env["HOME"] = str(self.home)
        size = 11 << 20
        for name in ("Users/me/Documents", "Users/other", "Applications", "System/Library/AssetsV2", "private/tmp",
                     "private/var/db", "private/var/folders/x", "Library/open", "Library/closed", ".Spotlight-V100"):
            (data / name).mkdir(parents=True)
            (data / name / "file").write_bytes(os.urandom(size))
        subprocess.run(["cp", "-c", data / "Applications/file", data / "private/var/folders/x/clone"], check=True)
        (self.home / "OrbStack").mkdir()
        (self.home / "OrbStack/file").write_bytes(bytes(size))
        self.tool("mount", f'#!/bin/bash\necho "OrbStack:/ on {self.home}/OrbStack (nfs, nodev)"\n')
        for name in ("Library/closed", ".Spotlight-V100"):
            (data / name).chmod(0)
            self.addCleanup((data / name).chmod, 0o700)
        diskutil = {
            "info": {"APFSContainerReference": "disk3"},
            "apfs": {"Containers": [{"Volumes": [{"Name": "Data", "Roles": ["Data"], "CapacityInUse": 9 << 30},
                                                 {"Name": "VM", "Roles": ["VM"], "CapacityInUse": 3 << 30},
                                                 {"Name": "Extra", "Roles": [], "CapacityInUse": 5 << 30}]}]}}
        for name, value in diskutil.items():
            (self.root / f"{name}.plist").write_bytes(plistlib.dumps(value))
        self.tool("diskutil", f'#!/bin/bash\ncat "{self.root}/$1.plist"\n')
        (self.bins / "plutil").symlink_to("/usr/bin/plutil")

        def scan(used_kb, *args):
            used.write_text(str(used_kb))
            result = subprocess.run([self.script, "--no-color", "--no-menu", "--full", *args], env=self.env, cwd=self.root,
                                    text=True, capture_output=True, check=True, timeout=60)
            self.assertEqual("", result.stderr)
            return result.stdout

        report = scan(3 << 20)
        section = report[report.index("The whole disk"):]
        section = section[:section.index("\n━━ ")]
        rows = {name: size for size, name in re.findall(r"^ +([\d.]+ MB|\?)  (/.*)$", section, re.M)}
        self.assertEqual("?", rows.pop("/.Spotlight-V100  (Spotlight index — root only)"))
        self.assertEqual({"/Users/me", "/Users/other", "/Applications", "/private/tmp  (temporary files)",
                          "/private/var/db  (macOS databases)", "/Library  (1 folder(s) in it couldn't be read)",
                          "/System/Library/AssetsV2  (what macOS downloads: Apple Intelligence, simulator runtimes, voices…)",
                          "/private/var/folders  (temporary files and caches of programs; 11.0 MB more are clones, which take no space)"},
                         set(rows))
        self.assertEqual({"11.0 MB"}, set(rows.values()))
        self.assertIn("Measured: 88.0 MB of 3.0 GB used", section)
        self.assertIn("2.9 GB unaccounted for", section)
        self.assertIn("in 2 folder(s) that couldn't be read", section)
        self.assertIn("2.9 GB of the disk is in no folder hogspot could measure", report)
        self.assertRegex(section, r"5\.0 GB  Extra\n +3\.0 GB  VM\n")
        self.assertNotIn("GB  Data", section)

        report = scan(1000)
        self.assertIn("More than what is used", report)
        self.assertNotIn("unaccounted for", report)
        self.assertNotRegex(report, r"-\d+\.\d [KMG]?B")
        self.assertNotIn("The whole disk", scan(1000, "--quick"))

    @unittest.skipUnless(sys.platform == "darwin", "macOS")
    def test_macos_temporary_folders(self):
        for name in ("du", "git", "rm"):
            (self.bins / name).unlink(missing_ok=True)
            (self.bins / name).symlink_to(shutil.which(name))
        opened = self.root / "open"
        opened.write_text("/somewhere\n")
        self.tool("lsof", f'#!/bin/bash\n[[ -f "{opened}" ]] && sed "s/^/n/" "{opened}"\n')
        tmp, own = self.root / "tmp", self.root / "folders/T"
        self.tool("getconf", f'#!/bin/bash\n[[ "$1" == DARWIN_USER_TEMP_DIR ]] && echo "{own}/"\n')
        size = 60 << 20
        clones = self.root / "folders/X/com.browser.code_sign_clone"
        for path in (tmp / "old", tmp / "busy", tmp / "repo/.git", tmp / "late", tmp / 'odd"$(name)', own / "mine", clones):
            path.mkdir(parents=True)
        for path in (tmp / "old", tmp / "busy", tmp / "repo", tmp / "late", tmp / 'odd"$(name)', own / "mine", tmp / "today"):
            path.mkdir(exist_ok=True)
            with open(path / "file", "wb") as file:
                file.write(os.urandom(size))
        (self.root / "Browser.app").write_bytes(os.urandom(size))
        subprocess.run(["cp", "-c", self.root / "Browser.app", clones / "clone"], check=True)
        (tmp / "link").symlink_to(tmp / "old")
        old = time.time() - 3 * 86400
        for file in [*tmp.rglob("*"), *own.rglob("*")]:
            if "today" not in file.parts:
                os.utime(file, (old, old), follow_symlinks=False)
        opened.write_text(f"{tmp}/busy/file\n")

        def scan():
            report = subprocess.run([self.script, "--no-color", "--no-menu", "--full"], env=self.env, cwd=self.root,
                                    text=True, capture_output=True, check=True, timeout=60)
            self.assertEqual("", report.stderr)
            return report.stdout

        report = scan()
        for name, command in {
            "old": f'rm -rf "{tmp}/old"', "mine": f'rm -rf "{own}/mine"',
            "busy": "# In use by a running program", "repo": "# It holds a git repository",
            "today": "# It changed in the last day", 'odd"$(name)': "# Its name has special characters",
        }.items():
            self.assertRegex(report, rf"60\.0 MB  Temporary: {re.escape(name)}\n +\u21b3 {re.escape(command)}")
        self.assertRegex(report, r"0\.0 B  .*code_sign_clone  \(60\.0 MB more are clones, which take no space\)\n +The browser clones itself")
        self.assertNotIn("Temporary: com.browser", report)
        self.assertNotIn("Temporary: link", report)
        summary, ask = self.menu("--full")
        # What started to be used after the scan stays
        ask(" ".join(self.number(summary, f"Temporary: {name}") for name in ("old", "late")), "to confirm: ")
        opened.write_text(f"{tmp}/late/file\n")
        self.assertIn("late was kept. In use by a running program", ask("yes"))
        self.assertFalse((tmp / "old").exists())
        self.assertTrue((tmp / "late/file").exists())
        # Nobody knows what is in use
        opened.unlink()
        self.assertRegex(scan(), r"Temporary: mine\n +\u21b3 # Couldn't check whether it is in use")

    @unittest.skipUnless(sys.platform == "darwin", "macOS")
    def test_simulator_runtimes_count_the_image_once(self):
        (self.home / "Library/Developer").mkdir(parents=True)
        (self.bins / "plutil").symlink_to("/usr/bin/plutil")
        ids = [f"{n}F91B599-AB82-4DDD-9EC9-F0F7A7070578" for n in range(3)]
        (self.home / "runtimes").write_text(json.dumps({
            ids[0]: {"path": "/images/ios.dmg", "sizeBytes": 8 << 30, "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-5"},
            ids[1]: {"path": "/images/watch", "sizeBytes": 3 << 30, "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.watchOS-27-2"},
            ids[2]: {"path": "/images/watch", "sizeBytes": 3 << 30, "runtimeIdentifier": "com.apple.CoreSimulator.SimRuntime.watchOS-27-2"},
        }, indent=2, separators=(",", " : ")))
        self.tool("xcrun", """#!/bin/bash
case "$*" in
  "simctl help") ;;
  "simctl runtime list -j") cat "$HOME/runtimes" ;;
  "simctl runtime list") echo "iOS 26.5 (23F77) - X (Ready)" ;;
esac
""")
        report = self.scan("--full")
        self.assertRegex(report, r"8\.0 GB  iOS-26-5\n +3\.0 GB  watchOS-27-2\n")
        self.assertRegex(report, r"11\.0 GB  Simulator runtimes\n")
        self.assertNotIn("CoreSimulator/Volumes", report)

    @unittest.skipUnless(sys.platform == "darwin", "macOS")
    def test_xcode_archives_keep_their_dsyms(self):
        for name in ("du", "git", "rm", "cp", "mkdir", "diff", "cmp", "plutil"):
            (self.bins / name).unlink(missing_ok=True)
            (self.bins / name).symlink_to(shutil.which(name))
        self.tool("lsof", '#!/bin/bash\necho n/somewhere\n')
        # The UUID is the content of a file; "corrupt" changes the one of the copies
        self.tool("xcrun", """#!/bin/bash
[[ "$1 $2" != "-f dwarfdump" ]] || exit 0
[[ "$*" != "simctl runtime list -j" ]] || exec cat "$HOME/runtimes"
[[ "$1 $2" == "dwarfdump --uuid" ]] || exit 1
shift 2
for path do
  file="$path"; [[ ! -d "$path" ]] || file="$path/uuid"
  id=$(head -c 6 "$file")
  [[ "$path" != *.dSYMs/* || ! -f "$HOME/corrupt" ]] || id=OTHER
  echo "UUID: $id (arm64) $path"
done
""")
        # With one runtime, the real ones of this machine aren't measured
        (self.home / "runtimes").write_text(json.dumps({"0F91B599-AB82-4DDD-9EC9-F0F7A7070578": {
            "path": "/x", "sizeBytes": 1, "runtimeIdentifier": "x"}}, indent=2))
        xcode, project = self.home / "Library/Developer/Xcode/Archives", self.root / "src"

        def archive(path, app, day, version, uuid="UUID-1", symbols="UUID-1"):
            product = path / "Products/Applications/Demo.app"
            product.mkdir(parents=True)
            (path / "Info.plist").write_bytes(plistlib.dumps({
                "CreationDate": datetime.datetime(2026, 1, day), "ApplicationProperties": {
                    "ApplicationPath": "Applications/Demo.app", "CFBundleIdentifier": app,
                    "CFBundleShortVersionString": version, "CFBundleVersion": str(day)}}))
            (product / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Demo"}))
            (product / "Demo").write_bytes(uuid.encode() + bytes(60 << 20))
            if symbols:
                (path / "dSYMs/Demo.app.dSYM").mkdir(parents=True)
                (path / "dSYMs/Demo.app.dSYM/uuid").write_bytes(symbols.encode() + bytes(1 << 20))
            return path
        one = [archive(xcode / f"2026-01-0{day}/Demo {day}.xcarchive", "com.example.one", day, f"1.{day}") for day in (1, 2, 3, 4)]
        nosyms = archive(xcode / "nosyms.xcarchive", "com.example.two", 1, "1", symbols=None)
        wrong = archive(xcode / "wrong.xcarchive", "com.example.two", 2, "2", symbols="UUID-2")
        archive(xcode / "newest.xcarchive", "com.example.two", 3, "3")
        archive(xcode / "only.xcarchive", "com.example.three", 1, "1")

        report = self.scan("--full")
        self.assertRegex(report, r"180\.0 MB  com\.example\.one: 3 older archive\(s\), without counting the dSYMs  \(newest: 1\.4 \(4\), 2026-01-04\)")
        self.assertRegex(report, r"240\.\d MB  Xcode archives: keep only the dSYMs of 4")
        self.assertRegex(report, r"24\d\.\d MB  Xcode/Archives: the rest")
        self.assertNotIn("com.example.three", report)

        summary, ask = self.menu()
        item = self.number(summary, "Xcode archives")
        rows = ask(item, "Enter to go back): ")
        self.assertRegex(rows, r"-  +2026-01-04  1\.4 \(4\)  the newest: stays whole")
        self.assertRegex(rows, r"-  +2026-01-01  1 \(1\)  has no dSYMs")
        self.assertIn("No app has more than that", ask("keep 9", "Enter to go back): "))
        # A copy that doesn't match cancels the deletion and leaves nothing behind
        ask("keep 3", "to confirm: ")
        (self.home / "corrupt").touch()
        self.assertIn("Demo 1.xcarchive was kept: the copy of the dSYMs does not match", ask("yes"))
        self.assertEqual(["Demo 1.xcarchive"], [p.name for p in one[0].parent.iterdir()])
        self.assertTrue((one[0] / "Products/Applications/Demo.app/Demo").exists())
        (self.home / "corrupt").unlink()
        # Neither do dSYMs of another build, nor a destination that exists
        kept = one[1].with_suffix(".dSYMs")
        kept.mkdir()
        rows = ask(item, "Enter to go back): ")
        ask("1-4", "to confirm: ")
        result = ask("yes")
        self.assertIn("wrong.xcarchive was kept: its dSYMs are not the ones of the app", result)
        self.assertRegex(result, r"Demo 2\.xcarchive was kept: .*Demo 2\.dSYMs already exists")
        self.assertRegex(result, r"Remaining: Xcode archives: keep only the dSYMs of 2 \(120\.\d MB\)")
        self.assertEqual([], list(kept.iterdir()))
        for path in (one[0], one[2]):
            self.assertFalse(path.exists())
            copy = path.with_suffix(".dSYMs")
            self.assertEqual({"dSYMs", "Info.plist"}, {p.name for p in copy.iterdir()})
            self.assertEqual(b"UUID-1", (copy / "dSYMs/Demo.app.dSYM/uuid").read_bytes()[:6])
        self.assertTrue(all(path.exists() for path in (one[1], one[3], nosyms, wrong)))

        # The ones in projects are found too
        archive(project / "out/a.xcarchive", "com.example.one", 1, "0.1")
        archive(project / "out/b.xcarchive", "com.example.one", 5, "2")
        report = subprocess.run([self.script, "--no-color", "--no-menu", "--projects", project], env=self.env, cwd=self.root,
                                text=True, capture_output=True, check=True, timeout=60)
        self.assertEqual("", report.stderr)
        self.assertIn("Xcode archives: keep only the dSYMs of 1", report.stdout)
        self.assertNotIn("the rest", report.stdout)


if __name__ == "__main__":
    unittest.main()
