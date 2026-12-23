#!/usr/bin/env bash
# =============================================================================
#  hogspot — finds where the disk hogs are hiding on your machine
#  The scan is read-only. Every opportunity is labeled by risk
#  (SAFE / MODERATE / REVIEW) with the command that frees the space; in a
#  terminal, a menu lets you run those commands — only after you confirm.
#
#  Usage:
#    hogspot                  # summary of what can be cleaned + menu
#    hogspot --full           # full report, section by section, before the summary
#    hogspot --top 20         # items per section in the full report (default: 15)
#    hogspot --report FILE    # saves the full report to a file (markdown)
#    hogspot --quick          # skips slow scans (projects, huge files, Btrfs snapshots)
#    hogspot --projects DIR   # scan only projects under DIR
#    hogspot --detail         # breaks down what is inside the dev caches
#    hogspot --no-menu        # print only, no questions at the end
#    hogspot --no-color       # no colors
#    hogspot --help           # help
#
#  Supports: macOS and Linux (Ubuntu/Debian first).
#  Uses only standard tools: du, find, df + tmutil/sw_vers on macOS and
#  dpkg/snap/flatpak/journalctl on Linux (each one only when present).
#
#  License: MIT (see LICENSE) — https://github.com/trentas/hogspot
# =============================================================================

set -uo pipefail

# ----- Configuration -----
TOP_N=15
REPORT_FILE=""
QUICK=0
PROJECTS_ONLY=0
PROJECT_ROOT=$HOME
DETAIL=0
FULL=0
MENU=1
USE_COLOR=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --top)       TOP_N="$2"; shift 2 ;;
    --report)    REPORT_FILE="$2"; shift 2 ;;
    --quick)     QUICK=1; shift ;;
    --projects)
      [[ -n "${2:-}" && "$2" != --* ]] || { echo "--projects requires a directory" >&2; exit 1; }
      PROJECT_ROOT="$2"; PROJECTS_ONLY=1; shift 2 ;;
    --detail)    DETAIL=1; shift ;;
    --full)      FULL=1; shift ;;
    --no-menu)   MENU=0; shift ;;
    --no-color)  USE_COLOR=0; shift ;;
    --help|-h)
      # prints the comment block at the top (between the two '=' rulers)
      awk '/^# ={10,}/ { n++; next } n == 1 { sub(/^# ?/, ""); print } n > 1 { exit }' "$0"
      exit 0 ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1 ;;
  esac
done

if [[ $PROJECTS_ONLY -eq 1 && $QUICK -eq 1 ]]; then
  echo "--quick skips projects. Use --projects DIR without --quick for a focused scan." >&2
  exit 1
fi
PROJECT_PHYSICAL_ROOT=$(CDPATH='' cd -P -- "$PROJECT_ROOT" 2>/dev/null && printf '%s/' "$PWD")
PROJECT_PHYSICAL_ROOT=${PROJECT_PHYSICAL_ROOT%/}
if [[ $PROJECTS_ONLY -eq 1 ]]; then
  PROJECT_ROOT="$PROJECT_PHYSICAL_ROOT"
  [[ -n "$PROJECT_ROOT" && "$PROJECT_ROOT" != *[[:cntrl:]]* && -r "$PROJECT_ROOT" && -x "$PROJECT_ROOT" ]] || {
    echo "--projects needs a readable directory with a printable path" >&2; exit 1;
  }
fi

if ! [[ "$TOP_N" =~ ^[1-9][0-9]*$ ]]; then
  echo "Invalid value for --top: $TOP_N (expected a number > 0)" >&2
  exit 1
fi

# ----- Platform -----
case "$(uname -s)" in
  Darwin) OS=macos ;;
  Linux)  OS=linux ;;
  *)
    echo "hogspot supports macOS and Linux (detected: $(uname -s))" >&2
    exit 1 ;;
esac

# Outside a UTF-8 locale, du on macOS changes the bytes of an accented name:
# the path it prints doesn't exist and awk stops at it. Only the character set
# changes here; messages and numbers keep the locale of the user.
if [[ $OS == macos ]]; then
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *UTF-8|*utf8|*utf-8|*UTF8) ;;
    *)
      if [[ -n "${LC_ALL:-}" ]]; then export LANG="$LC_ALL"; unset LC_ALL; fi
      export LC_CTYPE=en_US.UTF-8 ;;
  esac
fi

DU_FILES0=0
if [[ $QUICK -eq 0 && "$(du --version 2>/dev/null)" == *"GNU coreutils"* ]]; then DU_FILES0=1; fi

# System package manager (Linux) — defines the suggested commands
PKG=""
if [[ $OS == linux ]]; then
  if   command -v apt-get >/dev/null 2>&1; then PKG=apt
  elif command -v dnf     >/dev/null 2>&1; then PKG=dnf
  elif command -v pacman  >/dev/null 2>&1; then PKG=pacman
  fi
fi

# Equivalent directories on the two platforms
if [[ $OS == macos ]]; then
  CACHE_DIR="$HOME/Library/Caches"
  APPDATA_DIR="$HOME/Library/Application Support"
  # On macOS we don't limit find to one filesystem: CloudStorage and volumes
  # mounted inside the home may be exactly what is taking up space. Network
  # mounts are skipped one by one (see skip_network_mounts).
  XDEV=""
else
  CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}"
  APPDATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}"
  # On Linux the home often has foreign mounts (gvfs, NFS, external disk);
  # -xdev avoids scanning what isn't a local disk.
  XDEV="-xdev"
fi

# Downloads folder (honors XDG on Linux)
DOWNLOADS_DIR="$HOME/Downloads"
if [[ $OS == linux ]] && command -v xdg-user-dir >/dev/null 2>&1; then
  _xdg_dl=$(xdg-user-dir DOWNLOAD 2>/dev/null || true)
  if [[ -n "${_xdg_dl:-}" && -d "${_xdg_dl:-}" && "${_xdg_dl:-}" != "$HOME" ]]; then
    DOWNLOADS_DIR="$_xdg_dl"
  fi
fi

# No TTY → no color
[[ -t 1 ]] || USE_COLOR=0

# The menu only makes sense with someone on the other side (stdin and stdout on a terminal)
[[ -t 0 && -t 1 ]] || MENU=0

# Items below this are dropped from the report lists (noise)
MIN_LIST_KB=10240        # 10 MB
# and, in the summary, become one "+N smaller items" line per risk level
MIN_SUMMARY_BYTES=52428800   # 50 MB

if [[ $USE_COLOR -eq 1 ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
  C_CYAN=$'\033[36m'
else
  C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN=""
fi

# ----- Helpers -----

out() {
  printf '%b\n' "$*"
}

# Shortens a path for display: /home/foo/.cache → ~/.cache
# (the '~' comes from a variable: escaped as \~, macOS's bash 3.2 keeps the backslash)
tilde() {
  local t='~'
  printf '%s\n' "${1/#$HOME/$t}"
}

# Runs a command in the background with a spinner on stderr.
# Buffers stdout and dumps it only when done
# (keeps the spinner on a single line, no interleaving).
# Without a TTY or with color disabled, runs directly with no spinner.
run_spun() {
  local msg="$1"; shift
  if [[ $USE_COLOR -eq 0 || ! -t 2 ]]; then
    "$@"
    return $?
  fi
  local tmp; tmp=$(mktemp)
  ( "$@" >"$tmp" 2>/dev/null ) &
  local pid=$!
  local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  local i=0
  while kill -0 "$pid" 2>/dev/null; do
    printf '\r\033[K  %s%s%s %s' "$C_CYAN" "${frames[i]}" "$C_RESET" "$msg" >&2
    i=$(( (i+1) % ${#frames[@]} ))
    sleep 0.1
  done
  wait "$pid" 2>/dev/null
  local rc=$?
  printf '\r\033[K' >&2
  [[ -n "$STATUS_MSG" ]] && status "$STATUS_MSG"
  cat "$tmp"
  rm -f "$tmp"
  return $rc
}

# In summary mode the report goes to a file; a status line on stderr
# says which part of the scan we are in (the spinners draw over it)
SHOW_STATUS=0
[[ $FULL -eq 0 && $USE_COLOR -eq 1 && -t 2 ]] && SHOW_STATUS=1
STATUS_MSG=""
status() {
  [[ $SHOW_STATUS -eq 1 ]] || return 0
  STATUS_MSG="$1"
  printf '\r\033[K  %s⠿%s scanning: %s' "$C_CYAN" "$C_RESET" "$STATUS_MSG" >&2
}

# ----- Opportunity registry (for the final ranking) -----
OPPS_FILE=$(mktemp)
BLIND_FILE=$(mktemp)   # what was left out of the count (no root, daemon stopped...)
FULL_OUT=$(mktemp)     # full report, section by section
NODE_MODULES_FILE=$(mktemp)  # scan sizes and paths, largest first
BUILDS_FILE=$(mktemp)
NATIVE_FILE=$(mktemp)
SESSIONS_FILE=$(mktemp)
DERIVED_FILE=$(mktemp)
ARCHIVES_FILE=$(mktemp)  # the scan leaves paths here, and section_archives the rows
HOME_DU=$(mktemp)        # what each folder of $HOME takes up, and what du couldn't read
HOME_DU_ERRORS=$(mktemp)
OPEN_FILE=$(mktemp)    # files that running programs have open
NODE_MODULES_ACTION='# Choose project folders in the interactive menu. For manual cleanup, run rm -rf -- node_modules inside the chosen project.'
BUILDS_ACTION='# Choose build folders in the interactive menu. The next build regenerates them.'
NATIVE_ACTION='# Choose old builds in the interactive menu. They may hold signed packages that a new build does not reproduce.'
SESSIONS_ACTION='# Choose Claude Code sessions in the interactive menu. Their temporary files may hold work that was not saved anywhere else.'
DERIVED_ACTION='# Choose DerivedData folders in the interactive menu. The next build takes longer, and the apps built there are lost.'
# Not in PICKERS: part of each archive stays, so it has a menu of its own
ARCHIVES_ACTION='# Choose Xcode archives in the interactive menu. Only their dSYMs stay: they cannot be exported or submitted again.'

# The groups of folders the menu lets you choose from, in the order in which
# they are charged for the hard links they share.
PICKERS=("$BUILDS_ACTION" "$DERIVED_ACTION" "$NATIVE_ACTION" "$SESSIONS_ACTION" "$NODE_MODULES_ACTION")

is_project_action() {
  [[ "$1" == "# Choose "*" in the interactive menu."* ]]
}

# File with the "KB<TAB>path" lines of a picker, largest first
picker_file() {
  case "$1" in
    "$NODE_MODULES_ACTION") echo "$NODE_MODULES_FILE" ;;
    "$BUILDS_ACTION") echo "$BUILDS_FILE" ;;
    "$NATIVE_ACTION") echo "$NATIVE_FILE" ;;
    "$SESSIONS_ACTION") echo "$SESSIONS_FILE" ;;
    "$DERIVED_ACTION") echo "$DERIVED_FILE" ;;
  esac
}

picker_risk() {
  case "$1" in
    "$NODE_MODULES_ACTION"|"$DERIVED_ACTION") echo MODERATE ;;
    "$BUILDS_ACTION") echo SAFE ;;
    *) echo REVIEW ;;
  esac
}

# picker_desc <action> <count>
picker_desc() {
  case "$1" in
    "$NODE_MODULES_ACTION") echo "node_modules: $2 project folder(s)" ;;
    "$BUILDS_ACTION") echo "Build artifacts: $2 project folder(s)" ;;
    "$NATIVE_ACTION") echo "Game and native builds: $2 item(s) in build folders" ;;
    "$SESSIONS_ACTION") echo "Claude Code temporary files: $2 session(s)" ;;
    "$DERIVED_ACTION") echo "DerivedData in projects: $2 folder(s)" ;;
    "$ARCHIVES_ACTION") echo "Xcode archives: keep only the dSYMs of $2" ;;
  esac
}

# Risk levels:
#   SAFE     — regenerates on its own (cache, build artifact, trash)
#   MODERATE — can be freed, but costs a re-download/rebuild
#   REVIEW   — potential data loss; manual decision
#
# register_opp <bytes> <risk> <path-or-empty> <description> <command>
# path is used to deduplicate overlapping items in the final ranking.
# Keep the project picker available even for empty directories.
register_opp() {
  local bytes="$1" risk="$2" path="$3" desc="$4" cmd="$5"
  [[ "$bytes" =~ ^[0-9]+$ ]] || return 0
  [[ "$bytes" -gt 0 ]] || is_project_action "$cmd" || return 0
  printf '%s\t%s\t%s\t%s\t%s\n' "$bytes" "$risk" "$path" "$desc" "$cmd" >> "$OPPS_FILE"
}

# Configuration tweak (cache limit, ext4 reserve...): not counted in the
# per-risk totals, but shows up in the summary and can be run from the menu.
# register_tip <bytes-or-0> <description> <command>
register_tip() {
  local bytes="${1:-0}"
  [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
  printf '%s\t%s\t%s\t%s\t%s\n' "$bytes" "TWEAK" "" "$2" "$3" >> "$OPPS_FILE"
}

# Lists the big deleted files that a program still has open
DELETED_OPEN_CMD="sudo lsof -nP +L1 | awk 'NR == 1 || \$7 > 104857600'"

# register_blind <text> — something the scan could not measure
register_blind() {
  printf '%s\n' "$1" >> "$BLIND_FILE"
}

# A path that can go inside double quotes in a command without changing its
# meaning. Suggested commands interpolate paths from disk and the menu runs
# them: a folder name with quotes, $ or a backtick would turn into code.
shell_safe() {
  case "$1" in
    *[\"\$\`\\]*|*$'\n'*) return 1 ;;
  esac
  return 0
}

# Running as root via sudo, the tools of the home still run as its owner —
# otherwise pip/npm/brew would clean (or create) root's stuff
as_home_owner() {
  if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
    sudo -u "$SUDO_USER" env HOME="$HOME" PATH="$PATH" "$@"
  else
    "$@"
  fi
}

# Asks a tool something during the scan. Version managers download a missing
# version when their shim is called; here they must not.
probe() {
  as_home_owner env MISE_OFFLINE=1 MISE_NOT_FOUND_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false \
    COREPACK_ENABLE_NETWORK=0 GOTOOLCHAIN=local "$@" </dev/null
}

# Why a tool can't run here (nothing when it can). Being on the PATH is not
# enough: a mise/asdf/pyenv shim exists even with no version behind it.
tool_problem() {
  local tool="$1" arg=--version err
  command -v "$tool" >/dev/null 2>&1 || { echo "$tool is not on the PATH"; return 0; }
  case "$tool" in
    npm|npx|pnpm|yarn|bun|pip|uv|conda|pod|pre-commit|minikube|vagrant) ;;
    go) arg=version ;;
    *) return 0 ;;
  esac
  err=$(probe "$tool" "$arg" 2>&1 >/dev/null) && return 0
  err=$(printf '%s\n' "$err" | awk 'NF { print substr($0, 1, 200); exit }' | tr -d '[:cntrl:]')
  echo "$tool is on the PATH but doesn't run${err:+ ($err)}"
}

# Caches that must NOT be deleted blindly: they hold iCloud/system state
# and deleting them triggers a re-sync or odd behavior.
RISKY_CACHE_RE='com\.apple\.bird|CloudDocs|com\.apple\.cloudd|com\.apple\.Safari|com\.apple\.homed|FamilyCircle'

# Refines the risk/command of a known cache item (used by the cache
# sections). Echoes "risk<TAB>command" when it knows the item; nothing when
# it doesn't — then the caller keeps the section's generic one.
refine_cache_item() {
  local path="$1" base clones
  base=$(basename "$path")
  if [[ $OS == macos && "$base" =~ $RISKY_CACHE_RE ]]; then
    printf 'REVIEW\t%s\n' "# iCloud/system cache — deleting it may trigger a re-sync; let macOS manage it"
    return 0
  fi
  refine_known_cache "$path" "$base" && return 0
  # Git clones left in the cache (scripts that clone repositories to
  # analyze them) don't come back on their own like an app cache: only by cloning again.
  # Checked after the known ones: Homebrew, pre-commit and Nix also keep
  # clones, but redo them on their own.
  clones=$(count_git_repos "$path")
  if [[ $clones -gt 0 ]]; then
    printf 'MODERATE\t%s\n' "rm -rf \"$path\"  # $clones git repo(s): only come back by cloning again — check nothing still uses them"
  fi
  return 0
}

# Git repositories up to 2 levels below a directory: with .git (normal
# clone) or bare (HEAD + objects/ + refs/ right in the folder, as left by
# git clone --bare)
count_git_repos() {
  find "$1" -mindepth 1 -maxdepth 3 \( -name .git -o -name HEAD -type f \) 2>/dev/null \
    | while IFS= read -r g; do
        case "$g" in
          */.git) echo "$g" ;;
          */.git/HEAD) ;;   # the HEAD inside a .git was already counted
          */HEAD) [[ -d "${g%/HEAD}/objects" && -d "${g%/HEAD}/refs" ]] && echo "$g" ;;
        esac
      done \
    | wc -l | tr -d ' '
}

# Caches with their own cleanup command (better than a generic rm -rf).
# The names apply on both platforms (~/.cache and ~/Library/Caches).
# Returns 1 when it doesn't know the item.
refine_known_cache() {
  local path="$1" base="$2"
  case "$base" in
    pip)            printf 'SAFE\t%s\n'     "pip cache purge" ;;
    uv)             printf 'SAFE\t%s\n'     "uv cache clean" ;;
    yarn)           printf 'SAFE\t%s\n'     "yarn cache clean" ;;
    go-build)       printf 'SAFE\t%s\n'     "go clean -cache" ;;
    mise)           printf 'SAFE\t%s\n'     "mise cache clear  # installed tools stay; mise downloads the rest again when needed" ;;
    ms-playwright)  printf 'SAFE\t%s\n'     "npx playwright uninstall --all" ;;
    Homebrew)       printf 'SAFE\t%s\n'     "brew cleanup -s --prune=all" ;;
    tracker3)
      if command -v localsearch >/dev/null 2>&1; then
        printf 'SAFE\t%s\n' "localsearch reset -s  # GNOME search index; reindexes on its own"
      else
        printf 'SAFE\t%s\n' "tracker3 reset -s  # GNOME search index; reindexes on its own"
      fi ;;
    thumbnails)     printf 'SAFE\t%s\n'     "rm -rf \"$path\"  # file manager thumbnails; regenerate" ;;
    JetBrains)      printf 'SAFE\t%s\n'     "rm -rf \"$path\"  # IDE caches/indexes; reindex on open" ;;
    mesa_shader_cache|mesa_shader_cache_db|nvidia|fontconfig)
                    printf 'SAFE\t%s\n'     "rm -rf \"$path\"  # GPU/font cache; regenerates on its own" ;;
    google-chrome|chromium|BraveSoftware|microsoft-edge|vivaldi|mozilla)
                    printf 'SAFE\t%s\n'     "rm -rf \"$path\"  # browser cache (close the app first)" ;;
    huggingface)    printf 'MODERATE\t%s\n' "rm -rf \"$path/hub\"  # models re-download when used" ;;
    pre-commit)     printf 'MODERATE\t%s\n' "pre-commit clean" ;;
    bazel|bazelisk) printf 'MODERATE\t%s\n' "bazel clean --expunge  # a rebuild redoes everything" ;;
    nix)            printf 'SAFE\t%s\n'     "rm -rf \"$path\"  # Nix download cache; re-downloads on its own" ;;
    *) return 1 ;;
  esac
  return 0
}

# App data items that another section measures more precisely: echoes
# "-<TAB>note" (shows in the list, but isn't registered — otherwise the
# ranking dedup swallows the specific line, which is smaller than the whole folder)
refine_appdata_item() {
  [[ $OS == linux ]] || return 0
  case "$(basename "$1")" in
    claude) printf -- '-\t%s\n' "Claude Code: only old versions count, in the dev caches section" ;;
    pnpm)   printf -- '-\t%s\n' "pnpm: each store counts separately, in the dev caches section" ;;
  esac
  return 0
}

# Converts a string like "7.3GB", "34.6 MB", "1.8GB (72%)" to bytes.
# $2 = "si" for decimal units (Docker/Podman: 1 GB = 10^9 bytes);
# without it, binary (Homebrew, journalctl)
parse_size_to_bytes() {
  awk -v s="$1" -v si="${2:-}" 'BEGIN {
    n = s + 0   # leading numeric part
    k = (si == "si") ? 1000 : 1024
    if (s ~ /[Tt]B?/) mult = k * k * k * k
    else if (s ~ /[Gg]B?/) mult = k * k * k
    else if (s ~ /[Mm]B?/) mult = k * k
    else if (s ~ /[Kk]B?/) mult = k
    else mult = 1
    printf "%d\n", n * mult
  }'
}

# Sums a column of '<docker|podman> system df' in bytes (Size, Reclaimable)
# container_df_bytes <tool> <column> [regular expression of the types to count]
container_df_bytes() {
  local type size
  "$1" system df --format "{{.Type}}|{{.$2}}" 2>/dev/null \
    | while IFS='|' read -r type size; do
        # each size: "1.8GB (72%)" or "0B"
        [[ "$type" =~ ^(${3:-.*})$ ]] && parse_size_to_bytes "${size%% *}" si
      done \
    | awk '{s+=$1} END {print s+0}'
}

# What Docker can give back, one item per line: bytes, risk, description and
# command, separated by tabs. Each kind has its own risk and its own command,
# and no command touches a volume the user didn't choose.
docker_items() {
  local kind id a b c d bytes local_ids unused="" n_unused=0 n_local=0 untagged=0 n_untagged=0
  local tests="" n_tests=0 tests_bytes=0 stopped volumes="" dates risk desc sep=$'\037' data
  data=$(docker system df -v --format "{{range .Images}}I${sep}{{.ID}}${sep}{{.Repository}}${sep}{{.Containers}}${sep}{{.UniqueSize}}${sep}{{println}}{{end}}{{range .Containers}}C${sep}{{.ID}}${sep}{{.State}}${sep}{{.Size}}${sep}{{.Labels}}${sep}{{println}}{{end}}{{range .Volumes}}V${sep}{{.Name}}${sep}{{.Links}}${sep}{{.Size}}${sep}{{.Labels}}${sep}{{println}}{{end}}" 2>/dev/null) || return 1

  while IFS="$sep" read -r kind id a b c d; do
    [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]*$ ]] || continue
    case "$kind" in
      I)
        [[ "$b" == 0 ]] || continue
        if [[ "$a" == "<none>" ]]; then
          # The size of an image counts layers that others also use
          untagged=$((untagged + $(parse_size_to_bytes "$c" si))); n_untagged=$((n_untagged + 1))
        else
          unused+=" $id"; n_unused=$((n_unused + 1))
        fi ;;
      C)
        [[ ",$c," == *,org.testcontainers=true,* && "$a" =~ ^(exited|created|dead)$ ]] || continue
        tests+=" ${id:0:12}"; n_tests=$((n_tests + 1))
        tests_bytes=$((tests_bytes + $(parse_size_to_bytes "$b" si))) ;;
      V)
        [[ "$a" == 0 ]] || continue
        desc=""
        [[ ",$c," =~ ,com\.docker\.compose\.project=([^,]*), ]] && desc="project ${BASH_REMATCH[1]}, "
        volumes+="$(parse_size_to_bytes "$b" si)"$'\t'"$id"$'\t'"$desc"$'\n' ;;
    esac
  done <<< "$data"

  bytes=$(container_df_bytes docker Reclaimable "Build Cache")
  printf '%s\tSAFE\tDocker: build cache\tdocker builder prune -af\n' "$bytes"
  printf '%s\tSAFE\tDocker: %d untagged image(s)\tdocker image prune -f\n' "$untagged" "$n_untagged"
  [[ $n_tests -eq 0 ]] ||
    printf '%s\tMODERATE\tDocker: %d stopped test container(s)\tdocker rm -v%s  # left by Testcontainers; their anonymous volumes go too\n' \
      "$tests_bytes" "$n_tests" "$tests"

  if [[ $n_unused -gt 0 ]]; then
    # Docker 29 says where an image came from. Before it, only a pulled one had
    # a digest; now all of them do.
    # shellcheck disable=SC2086  # one word per image, all of them checked above
    local_ids=$(docker image inspect --format '{{json .Identity}}' $unused 2>/dev/null) &&
      n_local=$(grep -vc '"Pull"' <<< "$local_ids") ||
      n_local=$(docker image inspect --format '{{len .RepoDigests}}' $unused 2>/dev/null | grep -c '^0$')
    risk=MODERATE desc=""
    [[ $n_local -eq 0 ]] || { risk=REVIEW; desc=", $n_local built here"; }
    bytes=$(($(container_df_bytes docker Reclaimable "Images") - untagged))
    printf '%s\t%s\tDocker: %d image(s) without a container%s\tdocker image prune -af  # %s\n' "$((bytes > 0 ? bytes : 0))" "$risk" \
      "$n_unused" "$desc" "$([[ $n_local -gt 0 ]] && echo "the ones built here can't be downloaded again" || echo "they are downloaded again when needed")"
  fi

  stopped=$(($(container_df_bytes docker Reclaimable "Containers") - tests_bytes))
  printf '%s\tREVIEW\tDocker: other stopped containers\t# what they wrote outside a volume is lost with them. See: docker ps -a -s, then docker rm <container>\n' \
    "$((stopped > 0 ? stopped : 0))"

  [[ -n "$volumes" ]] || return 0
  # shellcheck disable=SC2046
  dates=$(docker volume inspect --format '{{.Name}} {{.CreatedAt}}' $(cut -f2 <<< "$volumes") 2>/dev/null)
  while IFS=$'\t' read -r bytes id desc; do
    [[ -n "$id" ]] || continue
    d=$(awk -v name="$id" '$1 == name { print substr($2, 1, 10) }' <<< "$dates")
    printf '%s\tREVIEW\tDocker volume %s (%screated %s)\tdocker volume rm %s  # it may be the only copy of a database\n' \
      "$bytes" "$id" "$desc" "${d:-?}" "$id"
  done <<< "$volumes"
}

# Prints '<docker|podman> system df'. When it fails, says why and registers it
# as not measured: the daemon can answer 'info' and still fail here.
container_df() {
  local tool="$1" name="$2" table err
  if table=$("$tool" system df 2>/dev/null); then
    printf '%s\n' "$table" | sed 's/^/    /'
    return 0
  fi
  err=$("$tool" system df 2>&1 >/dev/null | awk 'NF { print substr($0, 1, 200); exit }' | tr -d '[:cntrl:]')
  out "  ${C_YELLOW}⚠ '$tool system df' failed${err:+: $err}${C_RESET}"
  register_blind "$name: what prune would free wasn't measured, because '$tool system df' failed${err:+ ($err)}"
  return 1
}

# Containers whose removal Docker left halfway. They can't start again, and a
# broken one makes 'docker system df' fail for all the others.
dead_containers() {
  local id name ids=""
  while IFS=$'\t' read -r id name; do
    [[ "$id" =~ ^[0-9a-f]+$ ]] || continue
    [[ -n "$ids" ]] || out "  ${C_YELLOW}⚠ Dead containers (Docker couldn't finish removing them):${C_RESET}"
    out "    $id  ${C_DIM}$name${C_RESET}"
    ids+=" $id"
  done < <(docker ps -a --filter status=dead --format '{{.ID}}\t{{.Names}}' 2>/dev/null)
  [[ -n "$ids" ]] || return 0
  out "  To remove them: ${C_BOLD}docker rm -f$ids${C_RESET}"
  [[ "$1" -eq 0 ]] || register_blind "Docker: dead containers may be the cause; remove them and run again: docker rm -f$ids"
}

# Clears the spinner and temp files on exit (a single trap; INT/TERM
# become exit so they don't override the cleanup in --report mode)
cleanup() {
  [[ -t 2 ]] && printf '\r\033[K' >&2
  rm -f "$OPPS_FILE" "$BLIND_FILE" "$FULL_OUT" "$NODE_MODULES_FILE" "$BUILDS_FILE" "$NATIVE_FILE" "$SESSIONS_FILE" "$OPEN_FILE" \
    "$DERIVED_FILE" "$ARCHIVES_FILE" "$HOME_DU" "$HOME_DU_ERRORS"
  return 0
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

section() {
  status "${*%% — top*}"
  out ""
  out "${C_BOLD}${C_CYAN}━━ $* ━━${C_RESET}"
  out ""
}

# Section that only shows up when its body prints something — no "nothing
# found" taking up the screen. The body runs in a subshell: it registers
# opportunities normally (they go to a file), but variables it sets don't come back.
# section_if <title> <function> [args...]
section_if() {
  local title="$1" body
  shift
  status "$title"
  body=$("$@")
  [[ -n "$body" ]] || return 0
  section "$title"
  printf '%s\n' "$body"
}

note() {
  out "${C_DIM}$*${C_RESET}"
}

# Lists the top N children of a directory by size
# $3 and $4 = files that keep the sizes and the errors of du
top_children() {
  local dir="$1"
  local n="${2:-$TOP_N}"
  [[ -d "$dir" ]] || { note "  (does not exist: $dir)"; return; }
  # du -k + human_bytes (not du -h, which rounds up): the same directory
  # shows the same number in every section
  du -sk "$dir"/* "$dir"/.[!.]* 2>"${4:-/dev/null}" \
    | tee "${3:-/dev/null}" \
    | sort -rn \
    | awk -F'\t' -v min="$MIN_LIST_KB" '$1 >= min' \
    | head -n "$n" \
    | while IFS=$'\t' read -r kb path; do
        printf '  %8s  %s%s%s\n' "$(human_bytes $((kb * 1024)))" "$C_DIM" "$path" "$C_RESET"
      done
}

# Like top_children, but also registers each entry as an opportunity.
# $3 = risk, $4 = label (description prefix), $5 = command template ({} = path)
top_children_register() {
  local dir="$1" n="${2:-$TOP_N}" risk="$3" label="$4" cmd_tpl="$5"
  [[ -d "$dir" ]] || { note "  (does not exist: $dir)"; return; }
  du -sk "$dir"/* "$dir"/.[!.]* 2>/dev/null \
    | sort -rn \
    | awk -F'\t' -v min="$MIN_LIST_KB" '$1 >= min' \
    | head -n "$n" \
    | while IFS=$'\t' read -r kb path; do
        [[ -z "$kb" || -z "$path" ]] && continue
        local bytes=$((kb * 1024))
        local item_risk="$risk" cmd="${cmd_tpl//\{\}/$path}" refined="" tag=""
        # Known items get a more precise risk/command
        if [[ "$item_risk" == "SAFE" ]]; then
          refined=$(refine_cache_item "$path")
        elif [[ "$dir" == "$APPDATA_DIR" ]]; then
          refined=$(refine_appdata_item "$path")
        fi
        if [[ -n "$refined" ]]; then
          item_risk="${refined%%$'\t'*}"
          cmd="${refined#*$'\t'}"
          if [[ "$item_risk" == "-" ]]; then
            tag="  ($cmd)"   # note on where the item is really measured
          elif [[ "$item_risk" != "$risk" ]]; then
            tag="  [$item_risk]"
          fi
        fi
        printf '  %8s  %s%s%s%s\n' "$(human_bytes "$bytes")" "$C_DIM" "$path" "$tag" "$C_RESET"
        [[ "$item_risk" == "-" ]] && continue
        register_opp "$bytes" "$item_risk" "$path" "$label: $(basename "$path")" "$cmd"
      done
}

# Network mounts below a folder, one path relative to it per line. Their files
# aren't on this disk, or aren't loose files: OrbStack shows the inside of
# containers and volumes at ~/OrbStack over NFS. macOS only: on Linux, -xdev
# already leaves every other filesystem out.
network_mounts() {
  [[ $OS == macos ]] || return 0
  local root
  root=$(CDPATH='' cd -P -- "$1" 2>/dev/null && printf '%s' "$PWD") || return 0
  # "<source> on <path> (<type>, local, ...)": only local volumes say "local"
  mount 2>/dev/null | ROOT="${root%/}/" awk '
    { at = index($0, " on /"); if (!at || !match($0, / \([^(]*\)$/)) next
      path = substr($0, at + 4, RSTART - at - 4)
      flags = substr($0, RSTART + 2, RLENGTH - 3)
      if (index(", " flags ",", ", local,")) next
      if (index(path, ENVIRON["ROOT"]) == 1) print substr(path, length(ENVIRON["ROOT"]) + 1) }'
}

# Sets MOUNT_PRUNE to the find tests that match the network mounts below a
# folder, each one followed by -o, and says what is left out.
# skip_network_mounts <folder> <folder as find prints it>
MOUNT_PRUNE=()
skip_network_mounts() {
  local rel pattern
  MOUNT_PRUNE=()
  while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    # -path takes a pattern, and the folder names are literal
    pattern=$(printf '%s' "${2%/}/$rel" | sed 's/[][*?\\]/\\&/g')
    MOUNT_PRUNE+=(-path "$pattern" -o)
    note "  Network mount left out: $(tilde "${1%/}/$rel")"
  done < <(network_mounts "$1")
}

# Looks for big files (>=MIN MB) in a directory, with limited depth
big_files() {
  local dir="$1"
  local min_mb="${2:-500}"
  local depth="${3:-4}"
  local n="${4:-$TOP_N}"
  [[ -d "$dir" ]] || return
  skip_network_mounts "$dir" "$dir"
  # -exec instead of xargs: with no results, GNU xargs runs 'du' with no
  # arguments and measures the current directory
  # shellcheck disable=SC2086  # $XDEV is a single flag (or empty)
  find "$dir" $XDEV -maxdepth "$depth" \( ${MOUNT_PRUNE[@]+"${MOUNT_PRUNE[@]}"} -false \) -prune -o \
      -type f -size +"${min_mb}"M -exec du -k {} + 2>/dev/null \
    | sort -rn \
    | head -n "$n" \
    | while IFS=$'\t' read -r kb f; do
        printf '  %8s  %s%s%s\n' "$(human_bytes $((kb * 1024)))" "$C_DIM" "$f" "$C_RESET"
      done
}

# Like big_files, but measures in KB and registers each file as an opportunity
big_files_register() {
  local dir="$1" min_mb="$2" depth="$3" n="$4" risk="$5" label="$6"
  [[ -d "$dir" ]] || return 0
  local found
  skip_network_mounts "$dir" "$dir"
  # shellcheck disable=SC2086
  found=$(find "$dir" $XDEV -maxdepth "$depth" \( ${MOUNT_PRUNE[@]+"${MOUNT_PRUNE[@]}"} -false \) -prune -o \
      -type f -size +"${min_mb}"M -exec du -k {} + 2>/dev/null \
    | sort -rn | head -n "$n")
  if [[ -z "$found" ]]; then
    note "  (no files over ${min_mb} MB)"
    return 0
  fi
  while IFS=$'\t' read -r kb f; do
    [[ -z "$kb" || -z "$f" ]] && continue
    printf '  %8s  %s%s%s\n' "$(human_bytes $((kb * 1024)))" "$C_DIM" "$f" "$C_RESET"
    register_opp "$((kb * 1024))" "$risk" "$f" "$label: $(basename "$f")" "# review: $f"
  done <<< "$found"
}

# under_any <path> <roots, one per line> — is path inside any of the roots?
under_any() {
  local root
  while IFS= read -r root; do
    [[ -n "$root" && "$1" == "$root"/* ]] && return 0
  done <<< "$2"
  return 1
}

# GNU du accepts an unbounded stream of names in one process. BSD du takes
# arguments, so xargs batches only when the platform's command size requires it.
du_project_list() {
  if [[ $DU_FILES0 -eq 1 ]]; then
    tr '\n' '\0' | LC_ALL=C du "$1" --files0-from=- 2>/dev/null
  else
    # Not LC_ALL=C on macOS (see the locale above), where "total" isn't translated
    if [[ $OS == macos ]]; then tr '\n' '\0' | xargs -0 du "$1" 2>/dev/null
    else tr '\n' '\0' | LC_ALL=C xargs -0 du "$1" 2>/dev/null; fi
  fi
}

# Input is a nonempty newline-terminated list of paths without control characters.
group_size_kb() {
  du_project_list -skc \
    | awk -F'\t' '$2 == "total" { s += $1 } END { printf "%.0f\n", s }'
}

# Standalone sizes are what the picker shows for each choice.
rank_project_dirs() {
  local path
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    du -sk "$path" 2>/dev/null
  done | sort -rn > "$1"
}

# Charge shared hard links once, starting with the SAFE build group. Each
# row gives the number of the picker, the folder count and the bytes it adds
# to the summary.
project_group_sizes() {
  local n
  for ((n = 0; n < ${#PICKERS[@]}; n++)); do
    cut -f2- "$(picker_file "${PICKERS[n]}")" | awk -v n="$n" '{ print n "\t" $0 }'
  done | {
    local rows
    rows=$(cat)
    [[ -n "$rows" ]] || return 0
    # The rows go first, so that each path du prints finds its group
    { printf '%s\n' "$rows"; echo; printf '%s\n' "$rows" | cut -f2- | du_project_list -sk; } | awk -F'\t' '
      !sizes && $0 == "" { sizes = 1; next }
      { rest = substr($0, length($1) + 2) }
      !sizes { group[rest] = $1; next }
      rest in group { count[group[rest]]++; kb[group[rest]] += $1 }
      END { for (g = 0; g < 20; g++) if (count[g]) printf "%d\t%d\t%.0f\n", g, count[g], kb[g] * 1024 }'
  }
}

# Where Claude Code keeps the temporary files of its sessions, one real path per
# line. The folder is in a place where anyone can create one: it has to be ours.
claude_tmp_roots() {
  local uid="$EUID" base root bases=(/tmp)
  [[ $EUID -eq 0 && -n "${SUDO_UID:-}" ]] && uid="$SUDO_UID"
  [[ $OS == linux ]] && bases+=("${TMPDIR:-/tmp}")
  [[ -z "${CLAUDE_CODE_TMPDIR:-}" ]] || bases=("$CLAUDE_CODE_TMPDIR")
  for base in "${bases[@]}"; do
    root="${base%/}/claude-$uid"
    [[ -d "$root" && ! -L "$root" && "$(owner_of "$root")" == "$uid" ]] || continue
    (CDPATH='' cd -P -- "$root" 2>/dev/null && printf '%s\n' "$PWD")
  done | awk '!seen[$0]++'
}

owner_of() {
  if [[ $OS == macos ]]; then stat -f %u "$1" 2>/dev/null; else stat -c %u "$1" 2>/dev/null; fi
}

# Is this path the folder of a session? They are s/<number> and
# <project>/<session id>.
is_claude_session() {
  local root rest re='^(s/[0-9]+|-[^/]*/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})$'
  while IFS= read -r root; do
    rest="${1#"$root/"}"
    [[ -n "$root" && "$rest" != "$1" && "$rest" =~ $re ]] && return 0
  done <<< "$CLAUDE_ROOTS"
  return 1
}

scan_claude_sessions() {
  local root dir
  while IFS= read -r root; do
    [[ -n "$root" ]] || continue
    for dir in "$root"/s/* "$root"/-*/*; do
      [[ -d "$dir" && ! -L "$dir" && "$dir" != *[[:cntrl:]]* ]] && is_claude_session "$dir" && du -sk "$dir" 2>/dev/null
    done
  done <<< "$CLAUDE_ROOTS" | sort -rn | awk -F'\t' -v min="$MIN_LIST_KB" '$1 >= min' > "$SESSIONS_FILE"
}

# When the oldest Claude Code still running started, in seconds since 1970:
# 0 when none is, nothing when there is no way to know.
claude_running_since() {
  local uid="$EUID" list
  [[ $EUID -eq 0 && -n "${SUDO_UID:-}" ]] && uid="$SUDO_UID"
  # The name of the program, and the command line for the one that runs on node
  list=$(ps -axo uid=,etime=,comm= 2>/dev/null && ps -axo uid=,etime=,args= 2>/dev/null) || return 0
  [[ -n "$list" ]] || return 0
  printf '%s\n' "$list" | awk -v uid="$uid" -v now="$(date +%s)" '
    $1 == uid && ($0 ~ /[ \/]claude$/ || $3 ~ /(^|\/)claude$/ || $0 ~ /\/claude\/versions\/|\/claude-code\/cli/) {
      n = split($2, t, /[-:]/)   # [[days-]hours:]minutes:seconds
      age = t[n] + 60 * t[n-1] + (n > 2 ? 3600 * t[n-2] : 0) + (n > 3 ? 86400 * t[n-3] : 0)
      if (age > oldest) oldest = age
      found = 1
    }
    END { print found ? now - oldest : 0 }'
}

# Why this session can't go now. An idle session has no open files, so what
# Claude Code was running since the folder appeared also counts.
session_problem() {
  local id="${1##*/}" file pid started born
  [[ $OPEN_KNOWN -eq 1 ]] || { echo "couldn't check whether it is in use (lsof is missing or failed)"; return; }
  [[ "$id" == "${CLAUDE_CODE_SESSION_ID:-}" ]] && { echo "hogspot is running in this session"; return; }
  for file in "$HOME"/.claude*/sessions/*.json "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/sessions/*.json; do
    pid="${file##*/}"; pid="${pid%.json}"
    [[ -f "$file" && "$pid" =~ ^[0-9]+$ ]] && grep -qF "\"$id\"" "$file" 2>/dev/null && ps -p "$pid" >/dev/null 2>&1 &&
      { echo "the session is open"; return; }
  done
  started=$(claude_running_since)
  [[ -n "$started" ]] || { echo "couldn't check whether Claude Code is running"; return; }
  [[ $started -gt 0 ]] || return 0
  # Not every Linux filesystem records when a folder was created
  if [[ $OS == macos ]]; then born=$(stat -f %B "$1" 2>/dev/null); else born=$(stat -c %W "$1" 2>/dev/null); fi
  [[ "$born" =~ ^[1-9][0-9]*$ ]] || born=$started
  # A few seconds go by between the start of the program and its folder
  if [[ $born -ge $((started - 5)) || $(newest_change "$1") -ge $((started - 5)) ]]; then
    echo "may belong to a Claude Code that is still running. Quit it to clean this up"
  fi
}

# Repositories in a folder and what would be lost with them, as
# "<count> <with uncommitted changes> <with commits on no remote>".
# A linked worktree leaves its branches in the main repository.
unsaved_repos() {
  local entry repo n=0 dirty=0 unpushed=0 revs
  while IFS= read -r -d '' entry; do
    repo="${entry%/.git}"
    n=$((n + 1))
    [[ -z "$(as_home_owner git --no-optional-locks -c core.fsmonitor=false -C "$repo" status --porcelain 2>&1 | sed -n 1p)" ]] || dirty=$((dirty + 1))
    revs=(HEAD --branches)
    if [[ -f "$entry" ]]; then
      as_home_owner git -C "$repo" symbolic-ref -q HEAD >/dev/null 2>&1 && continue
      revs=(HEAD)
    elif ! as_home_owner git -C "$repo" rev-parse -q --verify HEAD >/dev/null 2>&1; then
      revs=(--branches)
    fi
    [[ -z "$(as_home_owner git -C "$repo" rev-list -n 1 "${revs[@]}" --not --remotes 2>/dev/null)" ]] || unpushed=$((unpushed + 1))
  done < <(find "$1" -name node_modules -prune -o -name .git -prune -print0 2>/dev/null)
  echo "$n $dirty $unpushed"
}

# Removes the linked worktrees of repositories outside the folder the way git
# wants, or their repository keeps a stale entry. Without --force: with changes
# in one of them it fails, and the folder stays.
remove_linked_worktrees() {
  local entry main
  while IFS= read -r -d '' entry; do
    main=$(as_home_owner git -C "${entry%/.git}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || continue
    [[ "$main" == "$1"/* ]] && continue
    as_home_owner git --git-dir="$main" worktree remove "${entry%/.git}" 2>/dev/null || return 1
  done < <(find "$1" -name node_modules -prune -o -name .git -type f -print0 2>/dev/null)
}

# Repository of a linked worktree
worktree_main() {
  local gitdir
  gitdir=$(sed -n 's/^gitdir: //p' "$1/.git" 2>/dev/null)
  [[ "$gitdir" == /* ]] || gitdir="$1/$gitdir"   # git >= 2.48 accepts a relative path
  gitdir="${gitdir%/worktrees/*}"
  printf '%s\n' "${gitdir%/.git}"
}

# git in a worktree, without rewriting its index or starting a monitor
wt_git() {
  local wt="$1"
  shift
  as_home_owner git --no-optional-locks -c core.fsmonitor=false -C "$wt" "$@" 2>/dev/null
}

# Local changes and where the commits are
worktree_info() {
  local changes unpushed base info
  changes=$(wt_git "$1" status --porcelain | wc -l)
  info="$((changes + 0)) local change(s)"
  unpushed=$(wt_git "$1" rev-list --count HEAD --not --remotes)
  [[ ${unpushed:-0} -eq 0 ]] || info+=", $unpushed commit(s) on no remote"
  base=$(wt_git "$1" symbolic-ref -q --short refs/remotes/origin/HEAD) ||
    for base in origin/main origin/master main master ""; do
      [[ -z "$base" ]] || wt_git "$1" rev-parse -q --verify "$base^{commit}" >/dev/null && break
    done
  if [[ -n "$base" ]] && wt_git "$1" merge-base --is-ancestor HEAD "$base"; then info+=", already in $base"; fi
  printf '%s\n' "$info"
}

# Files git ignores that look like data and not like something a build makes
ignored_data() {
  local file
  find "$1" \( -name .git -o -name node_modules -o -name dist -o -name coverage -o -name .next -o -name .nuxt \
      -o -name .turbo -o -name target -o -name .venv -o -name DerivedData -o -name .godot \) -prune -o \
      \( -path '*/.wrangler/state' -prune -o -type f \( -name '.env*' -o -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db' \) \) \
      -print0 2>/dev/null \
    | { wt_git "$1" check-ignore -z --stdin
        # 1 means that none is ignored; anything else, that git didn't answer
        [[ $? -le 1 ]] || printf 'files that git could not check\0'; } \
    | while IFS= read -r -d '' file; do printf '%s\n' "${file#"$1/"}"; done
}

# Why this worktree can't simply go (nothing when it can). git itself only
# refuses local changes: ignored files go without a question, and so do the
# commits of a detached HEAD. Call load_open_files first.
worktree_problem() {
  local gitdir changes data unpushed
  if ! changes=$(wt_git "$1" status --porcelain); then echo "git can't read this worktree"; return; fi
  [[ -z "$changes" ]] || { echo "It has local changes"; return; }
  if ! wt_git "$1" symbolic-ref -q HEAD >/dev/null; then
    unpushed=$(wt_git "$1" rev-list -n 1 HEAD --not --remotes --branches --tags) || unpushed=unknown
    [[ -z "$unpushed" ]] || { echo "It has commits on no branch, which would be lost"; return; }
  fi
  gitdir=$(wt_git "$1" rev-parse --git-dir)
  [[ ! -e "$gitdir/locked" ]] || { echo "It is locked (git worktree unlock)"; return; }
  data=$(ignored_data "$1")
  if [[ -n "$data" ]]; then
    printf 'It has data that git ignores and would delete: %s\n' \
      "$(awk 'NR <= 3 { printf "%s%s", (NR > 1 ? ", " : ""), $0 } END { if (NR > 3) printf " and %d more", NR - 3 }' <<< "$data")"
    return
  fi
  folder_in_use "$1" && echo "It is in use by a running program"
  return 0
}

# Does this folder hold a project that writes its builds to build/ or builds/?
# The names alone are too common.
native_project() {
  local f
  for f in project.godot build.gradle build.gradle.kts pubspec.yaml; do
    [[ -f "$1/$f" ]] && return 0
  done
  for f in "$1"/*.xcodeproj "$1"/*.xcworkspace; do [[ -d "$f" ]] && return 0; done
  return 1
}

# Each build in a build folder is its own choice. What is under 10 MB (logs, a
# .gdignore that keeps the folder in git) isn't worth one.
native_builds() {
  local root build wts="$1"
  while IFS= read -r root; do
    [[ -n "$root" ]] || continue
    for build in "$root"/* "$root"/.[!.]*; do
      [[ -e "$build" && ! -L "$build" && "$build" != *[[:cntrl:]]* ]] || continue
      [[ "${build##*/}" != .git && "$build" != "$root/kept" ]] || continue
      # A worktree in there has its own item
      [[ -z "$wts" || $'\n'"$wts" != *$'\n'"$build"[/$'\n']* ]] || continue
      du -sk "$build" 2>/dev/null
    done
  done | sort -rn | awk -F'\t' -v min="$MIN_LIST_KB" '$1 >= min'
}

# "2 ipa, 1 xcarchive": what a build holds that a new one may not reproduce
release_packages() {
  find "$1" -name '*.xcarchive' -prune -print -o \
      -type f \( -name '*.ipa' -o -name '*.pkg' -o -name '*.aab' -o -name '*.apk' \) -print 2>/dev/null \
    | sed 's/.*\.//' | sort | uniq -c | awk '{ printf "%s%d %s", (NR > 1 ? ", " : ""), $1, $2 }'
}

# When something in there last changed, in seconds since 1970. The date of the
# folder itself only says when an entry of its first level came or went.
newest_change() {
  if [[ $OS == macos ]]; then find "$1" -type f -exec stat -f %m {} + 2>/dev/null; stat -f %m "$1" 2>/dev/null
  else find "$1" -type f -printf '%T@\n' 2>/dev/null; stat -c %Y "$1" 2>/dev/null; fi \
    | awk '{ all[NR] = int($1) } END { for (i = 1; i < NR || i == 1; i++) if (all[i] > max) max = all[i]; print max + 0 }'
}

date_of() {
  if [[ $OS == macos ]]; then date -r "$1" +%F; else date -d "@$1" +%F; fi
}

# Is this the output of 'xcodebuild -derivedDataPath'? The name can be any:
# what Xcode writes in it is what tells.
is_derived_data() {
  [[ -d "$1/Build" && -d "$1/ModuleCache.noindex" && ! -L "$1" ]] && grep -qa WorkspacePath "$1/info.plist" 2>/dev/null
}

# A single pass over the scan root looking for project junk: node_modules, build
# artifacts and git worktrees. Skips the hidden folders at the top of the
# home (tool caches have their own section, and the global node_modules of
# nvm/mise is not disposable) and app areas (~/Library, ~/snap).
# Worktrees count whole as REVIEW; what is inside them is not counted
# again in the node_modules/builds totals.
scan_projects() {
  local list="" p gitdir wts="" nm_list="" art_list="" native="" derived="" kb wt main ct days info now wt_cmd problem
  local n count bytes file action home_prune=()
  [[ -n "$PROJECT_PHYSICAL_ROOT" ]] || { register_blind "Projects: cannot open the scan root"; return; }
  if [[ $PROJECTS_ONLY -eq 0 || "$PROJECT_PHYSICAL_ROOT" == "$(cd -P -- "$HOME" && pwd -P)" ]]; then
    home_prune=(-path './.*' -o -path './Library' -o -path './snap' -o -path './go/pkg' -o)
  fi
  skip_network_mounts "$PROJECT_ROOT" .
  # shellcheck disable=SC2086  # $XDEV is a single flag (or empty)
  while IFS= read -r -d '' p; do
    p="${PROJECT_ROOT%/}/${p#./}"
    # The report and menu store one tab-separated record per line.
    if [[ "$p" == *[[:cntrl:]]* ]]; then
      register_blind "Project paths containing control characters were skipped"
      continue
    fi
    if [[ "${p##*/}" == .git ]]; then
      # Submodules point to .git/modules, linked worktrees to .git/worktrees.
      gitdir=$(sed -n 's/^gitdir: //p' "$p" 2>/dev/null)
      [[ "$gitdir" == */worktrees/* && "${p%/*}" != "$PROJECT_ROOT" ]] && wts+="${p%/*}"$'\n'
    elif [[ "${p##*/}" == info.plist ]]; then
      [[ "${p%/*}" != "${PROJECT_ROOT%/}" ]] && is_derived_data "${p%/*}" && derived+="${p%/*}"$'\n'
    else
      list+="$p"$'\n'
    fi
  done < <(cd -- "$PROJECT_ROOT" && find . $XDEV \
      \( ${home_prune[@]+"${home_prune[@]}"} ${MOUNT_PRUNE[@]+"${MOUNT_PRUNE[@]}"} \( -name .git -type d \) \) -prune -o \
      \( -type d \( -name node_modules -o -name .next -o -name .nuxt -o -name .svelte-kit \
                   -o -name .turbo -o -name .parcel-cache -o -name target \) -prune -print0 \) -o \
      \( -type d -name '*.xcarchive' -prune -print0 \) -o \
      \( -type f -name info.plist -print0 \) -o \
      \( -type d \( -name build -o -name builds \) -print0 \) -o \
      \( -type f -name .git -print0 \) 2>/dev/null)

  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    # find lists a folder before what is in it
    under_any "$p" "$wts" || under_any "$p" "$native" || under_any "$p" "$derived" && continue
    case "${p##*/}" in
      build|builds) native_project "${p%/*}" && native+="$p"$'\n' ;;
      node_modules) nm_list+="$p"$'\n' ;;
      *.xcarchive) printf '%s\n' "$p" >> "$ARCHIVES_FILE" ;;
      target)  # Rust/Maven builds only; 'target' is too common a name
        [[ -f "$(dirname "$p")/Cargo.toml" || -f "$(dirname "$p")/pom.xml" ]] && art_list+="$p"$'\n' ;;
      *) art_list+="$p"$'\n' ;;
    esac
  done <<< "$list"

  rank_project_dirs "$NODE_MODULES_FILE" <<< "$nm_list"
  rank_project_dirs "$BUILDS_FILE" <<< "$art_list"
  while IFS= read -r p; do
    [[ -z "$p" ]] || under_any "$p" "$wts" || under_any "$p" "$native" || printf '%s\n' "$p"
  done <<< "$derived" | rank_project_dirs "$DERIVED_FILE"
  native_builds "$wts" <<< "$native" > "$NATIVE_FILE"
  [[ -s "$NODE_MODULES_FILE" ]] || note "  No project node_modules found."
  while IFS=$'\t' read -r n count bytes; do
    action="${PICKERS[n]}"
    file=$(picker_file "$action")
    note "$(picker_desc "$action" "$count") (top $TOP_N):"
    while IFS=$'\t' read -r kb p; do
      printf '  %8s  %s\n' "$(human_bytes "$((kb * 1024))")" "$p"
      if [[ $PROJECTS_ONLY -eq 1 || $FULL -eq 1 || -n "$REPORT_FILE" ]]; then picker_context "$p" "$action"; fi
    done < <(head -n "$TOP_N" "$file")
    out "  ${C_BOLD}Total: $count folder(s), $(human_bytes "$bytes")${C_RESET}"
    register_opp "$bytes" "$(picker_risk "$action")" "" "$(picker_desc "$action" "$count")" "$action"
  done < <(project_group_sizes)

  if [[ -n "$wts" ]]; then
    out ""
    note "Git worktrees (each one is a full checkout, with its own node_modules):"
    now=$(date +%s)
    load_open_files
    while IFS= read -r wt; do
      [[ -n "$wt" ]] && du -sk "$wt" 2>/dev/null
    done <<< "$wts" \
      | sort -rn \
      | while IFS=$'\t' read -r kb wt; do
          main=$(worktree_main "$wt")
          ct=$(git -C "$wt" log -1 --format=%ct 2>/dev/null)
          days=$(( (now - ${ct:-$now}) / 86400 ))
          if [[ $days -eq 0 ]]; then info="last commit today"; else info="last commit ${days}d ago"; fi
          info+=", $(worktree_info "$wt")"
          problem=$(worktree_problem "$wt")
          printf '  %8s  %s%s%s  %s(%s)%s\n' "$(human_bytes $((kb * 1024)))" \
            "$C_DIM" "$wt" "$C_RESET" "$C_DIM" "$info" "$C_RESET"
          [[ -z "$problem" ]] || printf '            %s%s%s\n' "$C_YELLOW" "$problem" "$C_RESET"
          wt_cmd="git -C \"$main\" worktree remove \"$wt\"  # its branch and commits stay in the repository"
          shell_safe "$main" || problem="remove it with git"
          [[ -z "$problem" ]] || wt_cmd="# $problem. The command is: ${wt_cmd%%  \#*}"
          register_opp "$((kb * 1024))" "REVIEW" "$wt" "Git worktree: $(basename "$wt") ($info)" "$wt_cmd"
        done
  fi
}

# Internal breakdown line + registration (used by detail_dev_cache).
# detail_item <path> <risk> <description> <command>
detail_item() {
  local path="$1" risk="$2" desc="$3" cmd="$4"
  [[ -e "$path" ]] || return 0
  local kb; kb=$(du -sk "$path" 2>/dev/null | awk '{print $1}')
  local bytes=$(( ${kb:-0} * 1024 ))
  [[ $bytes -gt 0 ]] || return 0
  local tag_color="$C_RED"
  [[ "$risk" == "SAFE" ]] && tag_color="$C_GREEN"
  [[ "$risk" == "MODERATE" ]] && tag_color="$C_YELLOW"
  printf '  %8s    ↳ %s[%s]%s %s%s%s\n' "$(human_bytes "$bytes")" \
    "$tag_color" "$risk" "$C_RESET" "$C_DIM" "$desc" "$C_RESET"
  register_opp "$bytes" "$risk" "$path" "$desc" "$cmd"
  return 0
}

# Every pnpm at hand: the one on the PATH and the newest of each major in mise
pnpm_commands() {
  command -v pnpm >/dev/null 2>&1 && echo pnpm
  command -v mise >/dev/null 2>&1 || return 0
  (cd "$HOME" && probe mise ls --installed pnpm 2>/dev/null) \
    | awk '$1 == "pnpm" && $2 ~ /^[0-9]+\.[0-9.]+$/ { print $2 }' \
    | sort -t. -k1,1nr -k2,2nr -k3,3nr \
    | awk -F. '!seen[$1]++ { print "mise x pnpm@" $0 " -- pnpm" }'
}

# pnpm_for_store <dir with the stores> <vN> — the pnpm command that uses that
# store. With --store-dir, 'store path' only prints: without it, pnpm writes a
# test file. It runs from $HOME so a project's pinned version doesn't interfere.
pnpm_for_store() {
  local base="$1" version="$2" cmd got
  while IFS= read -r cmd; do
    # shellcheck disable=SC2086  # the words of $cmd are separate arguments
    got=$(cd "$HOME" && probe $cmd --store-dir "$base" store path 2>/dev/null | tail -n 1)
    [[ "${got##*/}" == "$version" ]] && { printf '%s\n' "$cmd"; return 0; }
  done < <(pnpm_commands)
  return 1
}

# One item per pnpm store: each pnpm only prunes the store version it uses, so
# a single 'pnpm store prune' leaves the others untouched.
# Returns 1 when there is no versioned store → the caller registers the generic one.
pnpm_stores() {
  local base="$1" risk="$2" store version pnpm cmd found=1
  for store in "$base"/v[0-9]*; do
    [[ -d "$store" ]] || continue
    found=0
    version=${store##*/}
    if pnpm=$(pnpm_for_store "$base" "$version"); then
      cmd="cd ~ && $pnpm store prune --store-dir \"$base\"  # space shared with the node_modules of your projects doesn't come back; they keep working"
    else
      cmd="# no pnpm that runs here uses store $version. Install one that does and run: pnpm store prune --store-dir \"$base\""
    fi
    detail_item "$store" "$risk" "pnpm store: $(tilde "$store")" "$cmd"
  done
  [[ $found -eq 0 && $DETAIL -eq 1 ]] && note "              tip: delete node_modules of dead projects before the prune"
  return $found
}

# Internal breakdown of known dev caches (--detail mode).
# Registers opportunities per subfolder — more precise than the whole dir
# (e.g. inside ~/.cargo, the registry is MODERATE but bin/ holds
# installed binaries).
# Returns 1 when it doesn't know the dir → the caller registers the generic one.
detail_dev_cache() {
  local key="$1" p="$2"
  case "$key" in
    .cache)
      detail_item "$p/pip"           "SAFE"     "pip cache"           "pip cache purge"
      detail_item "$p/uv"            "SAFE"     "uv cache"            "uv cache clean"
      detail_item "$p/huggingface"   "MODERATE" "HuggingFace models"  "rm -rf \"$p/huggingface/hub\"  # models re-download when used"
      detail_item "$p/ms-playwright" "SAFE"     "Playwright browsers" "npx playwright uninstall --all"
      ;;
    .cargo)
      detail_item "$p/registry" "MODERATE" "cargo registry" "rm -rf \"$p/registry\"  # re-downloaded on the next build"
      detail_item "$p/git"      "MODERATE" "cargo git deps" "rm -rf \"$p/git\""
      ;;
    *) return 1 ;;
  esac
  return 0
}

# On Linux, system areas (/var/lib/docker, journal, crashes) are only
# readable as root — without sudo the report undercounts all the same.
system_dirs_readable() {
  local probe
  for probe in /var/lib/docker /var/log/journal /var/crash /var/lib/systemd/coredump /root; do
    [[ -d "$probe" ]] || continue
    ls "$probe" >/dev/null 2>&1 || return 1
  done
  return 0
}

# OS name for the report header
os_label() {
  if [[ $OS == macos ]]; then
    printf '%s %s\n' "$(sw_vers -productName 2>/dev/null)" "$(sw_vers -productVersion 2>/dev/null)"
  else
    local pretty=""
    [[ -r /etc/os-release ]] && pretty=$(
      # shellcheck disable=SC1091
      . /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-${NAME:-}}"
    )
    printf '%s (kernel %s)\n' "${pretty:-Linux}" "$(uname -r)"
  fi
}

# "X used of Y (Z%) — free: W" line for a filesystem
# fs_summary <path> <label>
fs_summary() {
  local target="$1" label="$2" size_kb used_kb avail_kb pct extra=""
  read -r size_kb used_kb avail_kb <<< "$(df -Pk "$target" 2>/dev/null | awk 'NR==2 {print $2, $3, $4}')"
  [[ "${size_kb:-0}" -gt 0 ]] || return 0
  if [[ $OS == macos ]]; then
    # APFS: df's "used" is only this volume; the whole container is size - avail
    used_kb=$((size_kb - avail_kb))
  else
    # ext4 reserves blocks for root (5% by default): neither used nor free
    local reserved_kb=$((size_kb - used_kb - avail_kb))
    [[ $reserved_kb -gt 0 ]] && extra=" — reserved for root: $(human_bytes $((reserved_kb * 1024)))"
  fi
  # Rounds up, like df's Use% (otherwise the line above says 99% and this one 98%)
  local denom=$(( used_kb + avail_kb > 0 ? used_kb + avail_kb : 1 ))
  pct=$(( (used_kb * 100 + denom - 1) / denom ))
  out "  ${C_BOLD}${label}: $(human_bytes $((used_kb * 1024))) used of $(human_bytes $((size_kb * 1024))) (${pct}%) — free: $(human_bytes $((avail_kb * 1024)))${extra}${C_RESET}"
}

# Same filesystem? (Downloads may be a link to a host folder in a VM, to an
# external disk or the network — deleting there frees nothing on the home disk)
same_fs() {
  [[ "$(df -P "$1" 2>/dev/null | awk 'NR==2 {print $1}')" == \
     "$(df -P "$2" 2>/dev/null | awk 'NR==2 {print $1}')" ]]
}

# Measures a system directory, prints the line and registers the opportunity.
# Silent when the directory doesn't exist or is empty.
# Risk "-" only prints (when another line already registers that space).
# sys_report_dir <path> <risk> <description> <command>
sys_report_dir() {
  local path="$1" risk="$2" desc="$3" cmd="$4" kb bytes
  [[ -d "$path" ]] || return 0
  # Without permission du measures only the directory entry (4 KB) — a fake number.
  # Says it couldn't be measured; if another line already covers that space, not even that.
  if [[ ! -r "$path" || ! -x "$path" ]]; then
    [[ "$risk" == "-" ]] || printf '  %8s  %s  %s(root only)%s\n' "?" "$path" "$C_DIM" "$C_RESET"
    return 0
  fi
  kb=$(du -sk "$path" 2>/dev/null | awk '{print $1}')
  [[ ${kb:-0} -ge $MIN_LIST_KB ]] || return 0
  bytes=$((kb * 1024))
  printf '  %8s  %s\n' "$(human_bytes "$bytes")" "$path"
  [[ "$risk" == "-" ]] || register_opp "$bytes" "$risk" "$path" "$desc" "$cmd"
}

# Where the trash folders are (the user's + those of volumes/removable media)
trash_locations() {
  if [[ $OS == macos ]]; then
    printf '%s\n' "$HOME/.Trash"
    ls -d /Volumes/*/.Trashes 2>/dev/null || true
  else
    printf '%s\n' "$APPDATA_DIR/Trash"
    ls -d /media/"$(id -un)"/*/.Trash-"$(id -u)" \
          /run/media/"$(id -un)"/*/.Trash-"$(id -u)" 2>/dev/null || true
  fi
}

# Command to empty the trash on the current platform
empty_trash_cmd() {
  if [[ $OS == macos ]]; then
    printf '%s\n' "osascript -e 'tell application \"Finder\" to empty trash'"
  elif command -v gio >/dev/null 2>&1; then
    printf '%s\n' "gio trash --empty"
  else
    printf '%s\n' "rm -rf \"$APPDATA_DIR/Trash\"/files/* \"$APPDATA_DIR/Trash\"/info/*"
  fi
}

# Without Full Disk Access, du fails silently in TCC-protected areas
# (Mail, Messages, Safari) and the report undercounts. Detected by probing one of them.
has_full_disk_access() {
  local probe
  for probe in "$HOME/Library/Mail" "$HOME/Library/Messages" "$HOME/Library/Safari"; do
    [[ -e "$probe" ]] || continue
    ls "$probe" >/dev/null 2>&1
    return $?
  done
  return 0
}

# Human-readable bytes from raw bytes
human_bytes() {
  local b="$1"
  awk -v b="$b" 'BEGIN{
    split("B KB MB GB TB PB", u);
    i=1; while(b>=1024 && i<6){ b/=1024; i++ }
    printf "%.1f %s\n", b, u[i]
  }'
}

# =============================================================================
# PLATFORM-SPECIFIC SECTIONS
# =============================================================================

# --- Disk overview ------------------------------------------------------------

disk_overview_macos() {

# On modern macOS "/" is the sealed system volume (small, read-only);
# user data lives in /System/Volumes/Data, in the same APFS container,
# and free space is shared by all volumes. Looking only at "/"
# (greatly) underestimates real disk usage.
DATA_VOL="/System/Volumes/Data"
[[ -d "$DATA_VOL" ]] || DATA_VOL="/"
df -h / "$DATA_VOL" 2>/dev/null \
  | awk 'NR==1 { printf "  %s\n", $0; next } !seen[$1]++ { printf "  %s\n", $0 }'

out ""
fs_summary "$DATA_VOL" "APFS container"
note "  Your files count against the Data volume. Finder may show more free space"
note "  because it includes 'purgeable' space (snapshots, caches macOS drops on its own)."

# Extra APFS volumes (snapshots live here)
out ""
note "APFS volumes (includes snapshots and local Time Machine):"
df -h | awk '/^\/dev\/disk/ && $1 !~ /\/dev\/null/ { printf "  %-25s  used=%s  avail=%s  %s\n", $1, $3, $4, $9 }'

}

disk_overview_linux() {

# Real filesystems only: no tmpfs/devtmpfs (RAM), squashfs (each mounted snap
# shows up as a device) or overlay (containers).
df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs -x fuse.gvfsd-fuse 2>/dev/null \
  | awk 'NR==1 { printf "  %s\n", $0; next } !seen[$1]++ { printf "  %s\n", $0 }'

out ""
fs_summary / "Root (/)"

# $HOME on a separate filesystem (a dedicated /home is common) → show both
home_fs=$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2 {print $1}')
root_fs=$(df -Pk / 2>/dev/null | awk 'NR==2 {print $1}')
if [[ -n "$home_fs" && "$home_fs" != "$root_fs" ]]; then
  fs_summary "$HOME" "\$HOME"
fi

# A full /boot is the classic "apt upgrade failed" — almost always old kernels
if [[ "$(df -Pk /boot 2>/dev/null | awk 'NR==2 {print $6}')" == "/boot" ]]; then
  fs_summary /boot "/boot"
  boot_pct=$(df -Pk /boot 2>/dev/null | awk 'NR==2 { gsub(/%/, "", $5); print $5 }')
  if [[ "${boot_pct:-0}" -ge 80 ]]; then
    out "  ${C_YELLOW}⚠ /boot at ${boot_pct}% — old kernels are usually the cause;"
    out "    see the 'System' section further down.${C_RESET}"
  fi
fi

root_fstype=$(df -PT / 2>/dev/null | awk 'NR==2 {print $2}')
case "$root_fstype" in
  btrfs|zfs)
    note "  Root on ${root_fstype}: snapshots share space with the live files —"
    note "  deleting a file frees nothing while a snapshot still references it."
    ;;
  ext4)
    # Disk almost full + big reserve: lowering it to 1% gives space back to the user
    read -r r_dev r_size r_used r_avail <<< "$(df -Pk / 2>/dev/null | awk 'NR==2 {print $1, $2, $3, $4}')"
    r_reserved=$(( ${r_size:-0} - ${r_used:-0} - ${r_avail:-0} ))
    r_gain=$(( r_reserved - ${r_size:-0} / 100 ))   # current reserve - 1%
    if [[ $r_gain -ge 1048576 && $(( ${r_used:-0} * 100 / (${r_used:-0} + ${r_avail:-0} + 1) )) -ge 80 ]]; then
      r_pct=$(( (r_reserved * 100 + r_size / 2) / r_size ))
      out "  ${C_YELLOW}Tip:${C_RESET} the root ext4 reserves $(human_bytes $((r_reserved * 1024))) for root only. 1% is plenty:"
      out "    ${C_BOLD}sudo tune2fs -m 1 $r_dev${C_RESET}   ${C_DIM}# frees ~$(human_bytes $((r_gain * 1024))) for the user${C_RESET}"
      shell_safe "$r_dev" && register_tip $((r_gain * 1024)) "ext4 root reserve on /: ${r_pct}% → 1%" \
        "sudo tune2fs -m 1 $r_dev  # gives space back to the user; undo with: sudo tune2fs -m ${r_pct} $r_dev"
    fi
    ;;
esac

# Swapfile: takes up disk without showing in any folder
sw_any=0
while read -r sw_name sw_type sw_size sw_used; do
  [[ "$sw_type" == file ]] || continue
  [[ $sw_any -eq 0 ]] && out ""
  sw_any=1
  out "  Swapfile ${sw_name}: $(human_bytes "${sw_size:-0}") (in use: $(human_bytes "${sw_used:-0}"))"
done < <(swapon --show=NAME,TYPE,SIZE,USED --noheadings --bytes 2>/dev/null)
[[ $sw_any -eq 1 ]] && note "  Only worth shrinking if you have plenty of spare RAM (see 'free -h')."

}

# --- Root: where the space went (Linux) ---------------------------------------

# Children of a directory on the same filesystem as the root (no symlinks and
# no mounts like /proc, /boot or /media). On Btrfs each subvolume has its own
# device number; what they share is the number of the mount.
# root_children <dir> <Btrfs mount device, or empty>
root_children() {
  local own dev type path
  own=$(stat -c %d "$1" 2>/dev/null)
  find "$1" -mindepth 1 -maxdepth 1 -printf '%D\t%y\t%p\n' 2>/dev/null \
    | while IFS=$'\t' read -r dev type path; do
        [[ "$type" != l ]] || continue
        [[ "$dev" == "$own" || ( -n "$2" && "$(btrfs_mount_dev "$path")" == "$2" ) ]] && printf '%s\n' "$path"
      done
}

# The btrfs tool; Debian leaves sbin out of a user's PATH
btrfs_bin() {
  command -v btrfs || command -v /usr/sbin/btrfs || command -v /sbin/btrfs
}

# Device of the mount a path is in, the same for all subvolumes of a Btrfs
btrfs_mount_dev() {
  findmnt -no MAJ:MIN -T "$1" 2>/dev/null | tr -d ' '
}

# Where the subvolumes of a Btrfs are mounted: du -x skips the ones inside a
# folder it measures, like /var/cache/pacman/pkg
# btrfs_mounts <mount device>
btrfs_mounts() {
  local dev target
  findmnt -lno MAJ:MIN,TARGET 2>/dev/null | while read -r dev target; do
    [[ "$dev" == "$1" ]] && printf '%s\n' "$target"
  done
}

# Short note for the known folders in the root map
root_leaf_note() {
  case "$1" in
    "$HOME")                             echo "your home — broken down in the sections below" ;;
    /usr)                                echo "installed software — biggest packages in the System section" ;;
    /var/lib/docker|/var/lib/containerd) echo "Docker" ;;
    /var/lib/containers)                 echo "Podman" ;;
    /var/lib/snapd)                      echo "snaps — broken down in the System section" ;;
    /var/lib/flatpak)                    echo "Flatpak" ;;
    /var/log)                            echo "logs" ;;
    /var/cache)                          echo "system caches" ;;
    /home/linuxbrew)                     echo "Homebrew" ;;
    /root)                               echo "root's home" ;;
    *) printf '%s\n' "$ROOT_SWAPS" | grep -qxF -- "$1" && echo "swap" ;;
  esac
  return 0
}

DATA_ROOT=/System/Volumes/Data

# What each folder of the Data volume is, when the name doesn't say it
data_leaf_note() {
  case "$1" in
    /System/Library/AssetsV2)  echo "what macOS downloads: Apple Intelligence, simulator runtimes, voices…" ;;
    /.Spotlight-V100)          echo "Spotlight index" ;;
    /.DocumentRevisions-V100)  echo "versions of your documents" ;;
    /private/var/folders)      echo "temporary files and caches of programs" ;;
    /private/var/db)           echo "macOS databases" ;;
    /private/var/root)         echo "root's home" ;;
    /private/tmp)              echo "temporary files" ;;
    /opt)                      echo "Homebrew, among others" ;;
  esac
  return 0
}

# Folders to measure on the Data volume, one per line. The ones that only group
# unrelated things go one level down.
data_leaves() {
  local dir path
  for dir in "" /Users /System/Library /private /private/var; do
    for path in "$DATA_ROOT$dir"/* "$DATA_ROOT$dir"/.[!.]*; do
      [[ -d "$path" && ! -L "$path" && "$path" != *$'\n'* ]] || continue
      case "${path#"$DATA_ROOT"}" in
        /Users|/System|/private|/private/var|/Volumes) ;;
        *) printf '%s\n' "$path" ;;
      esac
    done
  done
}

# The other volumes that take space from the same container, as "bytes<TAB>name"
apfs_volumes() {
  local container list n i role
  command -v diskutil >/dev/null 2>&1 && command -v plutil >/dev/null 2>&1 || return 0
  container=$(diskutil info -plist "$DATA_ROOT" 2>/dev/null | plutil -extract APFSContainerReference raw - 2>/dev/null) || return 0
  list=$(diskutil apfs list -plist "$container" 2>/dev/null) || return 0
  n=$(plutil -extract Containers.0.Volumes raw - <<< "$list" 2>/dev/null) || return 0
  for ((i = 0; i < n; i++)); do
    role=$(plutil -extract "Containers.0.Volumes.$i.Roles.0" raw - <<< "$list" 2>/dev/null) || role=""
    [[ "$role" != Data ]] || continue
    printf '%s\t%s\n' "$(plutil -extract "Containers.0.Volumes.$i.CapacityInUse" raw - <<< "$list" 2>/dev/null)" \
      "$(plutil -extract "Containers.0.Volumes.$i.Name" raw - <<< "$list" 2>/dev/null)"
  done | grep -E '^[0-9]+' | sort -rn
}

# section body: where the space of the Data volume went, against what df says.
# $HOME_DU has the home already measured.
root_map_macos() {
  local leaves=() path home="" locked=0 errors du_out kb clones=0 name note parts total used gap missing
  [[ -d "$DATA_ROOT" ]] || return 0
  section "The whole disk — where the space went"
  errors=$(mktemp)
  while IFS= read -r path; do
    name="${path#"$DATA_ROOT"}"
    if [[ "$path" -ef "$HOME" ]]; then
      home="$name"
    elif [[ ! -r "$path" || ! -x "$path" ]]; then
      note=$(data_leaf_note "$name")
      locked=$((locked + 1))
      [[ -z "$note" ]] || printf '  %8s  %s  %s(%s — root only)%s\n' "?" "$name" "$C_DIM" "$note" "$C_RESET"
    else
      leaves+=("$path")
    fi
  done < <(data_leaves)

  # -x: runtimes of simulators and other images are mounted inside these folders
  du_out=$([[ ${#leaves[@]} -eq 0 ]] || run_spun "measuring the disk outside your home... (may take a while)" \
    bash -c 'errors="$1"; shift; du -xsk "$@" 2>"$errors"' _ "$errors" "${leaves[@]}")
  [[ -z "$home" ]] || {
    # What a network mount shows (OrbStack has one) isn't in this folder
    du_out+=$'\n'"$(MOUNTS="$(network_mounts "$HOME")" awk -F'\t' '
      BEGIN { n = split(ENVIRON["MOUNTS"], list, "\n"); for (i = 1; i <= n; i++) mounted[ENVIRON["HOME"] "/" list[i]] = 1 }
      !($2 in mounted) { s += $1 } END { print s+0 }' "$HOME_DU")"$'\t'"$DATA_ROOT$home"
    # A pattern that matches nothing is not a folder that couldn't be read
    grep -v ': No such file or directory$' "$HOME_DU_ERRORS" | sed "s|^du: |du: $DATA_ROOT|" >> "$errors"
  }
  # Browsers clone their whole app in here at each start: du counts every copy
  if [[ -r "$DATA_ROOT/private/var/folders" ]]; then
    clones=$(run_spun "measuring clones..." find_clones "$DATA_ROOT/private/var/folders")
  fi

  while IFS=$'\t' read -r kb path; do
    [[ -n "$kb" ]] || continue
    name="${path#"$DATA_ROOT"}"
    parts=$(data_leaf_note "$name")
    if [[ "$name" == /private/var/folders && ${clones:-0} -ge $MIN_LIST_KB ]]; then
      parts+="; $(human_bytes $((clones * 1024))) more are clones, which take no space"
    fi
    missing=$(PREFIX="du: $path/" awk 'index($0, ENVIRON["PREFIX"]) == 1 { n++ } END { print n+0 }' "$errors")
    [[ $missing -eq 0 ]] || parts+="${parts:+; }$missing folder(s) in it couldn't be read"
    printf '  %8s  %s%s\n' "$(human_bytes $((kb * 1024)))" "$name" "${parts:+  $C_DIM($parts)$C_RESET}"
  done < <(awk -F'\t' -v OFS='\t' -v dir="$DATA_ROOT/private/var/folders" -v clones="${clones:-0}" '
             $2 == dir { $1 = ($1 > clones ? $1 - clones : 0) } { print }' <<< "$du_out" \
           | sort -rn | awk -F'\t' -v min="$MIN_LIST_KB" '$1 >= min' | head -n "$TOP_N")
  [[ $locked -eq 0 ]] || note "         $locked folder(s) only root can read"

  total=$(( $(awk '{ s += $1 } END { print s+0 }' <<< "$du_out") - ${clones:-0} ))
  missing=$(grep -c '^du: ' "$errors")
  rm -f "$errors"
  used=$(df -Pk "$DATA_ROOT" 2>/dev/null | awk 'NR==2 { print $3 }')
  [[ "$used" =~ ^[0-9]+$ ]] || return 0
  gap=$((used - total))
  out ""
  out "  ${C_BOLD}Measured: $(human_bytes $((total * 1024))) of $(human_bytes $((used * 1024))) used on the Data volume${C_RESET}"
  if [[ $gap -lt 0 ]]; then
    note "  More than what is used: copies made by APFS (clones) share their space, and each one counts in full here."
  elif [[ $gap -ge 1048576 ]]; then   # under 1 GB it is noise
    out "  ${C_YELLOW}$(human_bytes $((gap * 1024))) unaccounted for.${C_RESET}"
    [[ $((locked + missing)) -eq 0 ]] ||
      note "  Part of it is in $((locked + missing)) folder(s) that couldn't be read. Full Disk Access opens some, and sudo others: sudo HOME=\"$HOME\" $0"
    note "  Local snapshots also keep deleted files, and so does a program that still has them open."
    register_blind "$(human_bytes $((gap * 1024))) of the disk is in no folder hogspot could measure: folders it can't read, snapshots or deleted files still open"
  fi

  du_out=$(apfs_volumes)
  [[ -n "$du_out" ]] || return 0
  out ""
  note "Other volumes that share the same space:"
  while IFS=$'\t' read -r kb name; do
    printf '  %8s  %s\n' "$(human_bytes "$kb")" "$name"
  done <<< "$du_out"
}

find_clones() {
  find "$1" -type f -links 1 -print0 2>/dev/null | apfs_shared_kb
}

root_map_linux() {

section "Root (/) — where the space went"
# Measures the root filesystem per folder and reconciles it with df's "used".
# Folders that just group unrelated things go one level down (/var/lib, two),
# otherwise /var or /home would hide Docker, snapd and Homebrew.
rm_btrfs="" rm_mounts=""
if [[ "$(stat -f -c %T / 2>/dev/null)" == btrfs ]]; then
  rm_btrfs=$(btrfs_mount_dev /)
  [[ -n "$rm_btrfs" ]] && rm_mounts=$(btrfs_mounts "$rm_btrfs")
fi
ROOT_SWAPS=$(swapon --show=NAME,TYPE --noheadings 2>/dev/null | awk '$2 == "file" {print $1}')
rm_leaves=()
rm_locked=""   # folders the user can't read: du would measure only 4 KB
rm_seen=$'\n/\n'
rm_queue=$(root_children / "$rm_btrfs")
while [[ -n "$rm_queue" ]]; do
  rm_next=""
  while IFS= read -r e; do
    [[ -n "$e" && "$e" != /lost+found && "$rm_seen" != *$'\n'"$e"$'\n'* ]] || continue
    rm_seen+="$e"$'\n'
    case "$e" in
      /home|/opt|/var|/var/lib) rm_next+="$(root_children "$e" "$rm_btrfs")"$'\n' ;;
      *)
        if [[ -d "$e" && ( ! -r "$e" || ! -x "$e" ) ]]; then
          rm_locked+="$e"$'\n'
        else
          rm_leaves+=("$e")
        fi ;;
    esac
  done <<< "$rm_queue"
  rm_queue="$rm_next"
  # Last, so that what is mounted twice counts in its usual folder
  [[ -n "$rm_queue" ]] || { rm_queue="$rm_mounts"; rm_mounts=""; }
done
[[ ${#rm_leaves[@]} -gt 0 ]] || return 0

# A single du: hardlinks (e.g. the snapd cache) count once
rm_du=$(run_spun "measuring the root (/)... (may take a while)" du -xsk "${rm_leaves[@]}" 2>/dev/null)
sort -rn <<< "$rm_du" | head -n "$TOP_N" \
  | while IFS=$'\t' read -r kb p; do
      [[ -n "$kb" ]] || continue
      rm_note=$(root_leaf_note "$p")
      printf '  %8s  %s%s\n' "$(human_bytes $((kb * 1024)))" "$p" \
        "${rm_note:+  ${C_DIM}($rm_note)${C_RESET}}"
    done

# Unreadable: only the known ones get a line; the rest becomes a count
rm_locked_other=0
while IFS= read -r p; do
  [[ -n "$p" ]] || continue
  rm_note=$(root_leaf_note "$p")
  if [[ -n "$rm_note" ]]; then
    printf '  %8s  %s  %s(%s — root only)%s\n' "?" "$p" "$C_DIM" "$rm_note" "$C_RESET"
  else
    rm_locked_other=$((rm_locked_other + 1))
  fi
done <<< "$rm_locked"
[[ $rm_locked_other -gt 0 ]] && note "         +${rm_locked_other} system folder(s) only root can read"

rm_measured_kb=$(awk -F'\t' '{s += $1} END {print s+0}' <<< "$rm_du")
rm_used_kb=$(df -Pk / 2>/dev/null | awk 'NR==2 {print $3}')
rm_gap_kb=$(( ${rm_used_kb:-0} - rm_measured_kb ))
out ""
out "  ${C_BOLD}Measured: $(human_bytes $((rm_measured_kb * 1024))) of $(human_bytes $(( ${rm_used_kb:-0} * 1024 ))) used on /${C_RESET}"
[[ -n "$rm_btrfs" && $rm_gap_kb -lt 0 ]] && \
  note "  More than what is used: Btrfs compresses files and shares data between copies."
# Under 1 GB the difference is noise (metadata, files changing during du)
[[ $rm_gap_kb -ge 1048576 ]] || return 0
if [[ $EUID -ne 0 ]]; then
  out "  ${C_YELLOW}$(human_bytes $((rm_gap_kb * 1024))) unaccounted for: folders only root can read (the ones marked ? and parts of others).${C_RESET}"
  if command -v docker >/dev/null 2>&1; then
    rm_docker=$(container_df_bytes docker Size)
    [[ ${rm_docker:-0} -gt 0 ]] && \
      note "  Docker reports $(human_bytes "$rm_docker") in 'docker system df' — usually the bulk of it."
  fi
  note "  To account for everything (still read-only): sudo HOME=\"$HOME\" $0"
  register_blind "$(human_bytes $((rm_gap_kb * 1024))) of the root is in folders only root can read (Docker, /root, journal) — to count it: sudo HOME=\"$HOME\" $0"
else
  out "  ${C_YELLOW}$(human_bytes $((rm_gap_kb * 1024))) in use that no folder accounts for.${C_RESET}"
  if [[ -n "$rm_btrfs" ]]; then
    rm_list=$(snapshots_cmd btrfs)
    note "  On Btrfs it is usually snapshots, which keep files that were deleted or changed since:"
    out "    ${C_BOLD}${rm_list}${C_RESET}"
    note "  If there are none, deleted files that some process still holds open:"
    out "    ${C_BOLD}${DELETED_OPEN_CMD}${C_RESET}   ${C_DIM}# >100 MB; restart the process${C_RESET}"
    register_tip 0 "$(human_bytes $((rm_gap_kb * 1024))) in use that no folder accounts for: Btrfs snapshots?" \
      "$rm_list  # only lists; they are your restore points: delete only the ones you won't go back to"
    return 0
  fi
  note "  Deleted files that some process still holds open (the space only comes back when it closes them):"
  out "    ${C_BOLD}${DELETED_OPEN_CMD}${C_RESET}   ${C_DIM}# >100 MB; restart the process${C_RESET}"
  note "  Or files hidden under a mount point (written before the disk was mounted)."
  register_tip 0 "$(human_bytes $((rm_gap_kb * 1024))) in use that no folder accounts for: deleted files still open?" \
    "$DELETED_OPEN_CMD  # only lists; the space comes back when you restart the process holding the file"
fi

}

# --- Local snapshots ----------------------------------------------------------

# section_if bodies: print nothing when there are no snapshots

snapshots_macos() {

if command -v tmutil >/dev/null 2>&1; then
  snaps=$(tmutil listlocalsnapshots / 2>/dev/null | grep -c "com.apple.TimeMachine" || true)
  if [[ "$snaps" -gt 0 ]]; then
    note "(Usually invisible in Finder, but they take up GBs)"
    out "  ${C_YELLOW}${snaps} local snapshot(s) found${C_RESET}"
    tmutil listlocalsnapshots / 2>/dev/null | sed 's/^/    /'
    out ""
    out "  ${C_GREEN}To remove the oldest ones (frees GBs):${C_RESET}"
    out "    ${C_BOLD}sudo tmutil thinlocalsnapshots / 999999999999 4${C_RESET}"
    register_tip 0 "${snaps} local Time Machine snapshot(s) (size not reported)" \
      "sudo tmutil thinlocalsnapshots / 999999999999 4  # macOS also deletes them on its own when the disk gets tight"
  fi
fi

}

# What snapper keeps snapshots of: "config<TAB>folder". Doesn't need root, unlike
# the snapshots themselves.
snapper_configs() {
  local dir config
  command -v snapper >/dev/null 2>&1 || return 0
  while IFS='|' read -r dir config; do
    [[ "$dir" == /* && "$config" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] && printf '%s\t%s\n' "$config" "$dir"
  done < <(LC_ALL=C.UTF-8 LANGUAGE=en snapper --csvout --separator '|' list-configs --columns subvolume,config 2>/dev/null)
  return 0
}

# snapper_list <config> → "number|default|active|date|description" (0 is the live system)
snapper_list() {
  LC_ALL=C.UTF-8 LANGUAGE=en snapper --iso --csvout --separator '|' -c "$1" \
    list --columns number,default,active,date,description 2>/dev/null
}

# Reads a snapper_list and prints the numbers of its snapshots, "none" when there
# are none, or nothing when any of them may be in use or the list can't be read.
free_snapshots() {
  awk -F'|' '
    $1 !~ /^[0-9]+$/ { next }
    $1 == 0 { ok = 1; next }
    $2 != "no" || $3 != "no" { used = 1 }
    { nums = nums (nums == "" ? "" : " ") $1 }
    END { if (ok && !used) print (nums == "" ? "none" : nums) }'
}

# Trades the old snapshots for a new one, which doesn't have the deleted files.
# snapshot_swap_cmd <config> <numbers>
snapshot_swap_cmd() {
  echo "sudo snapper -c $1 create -c number -d \"after hogspot\" && sudo snapper -c $1 delete --sync $2"
}

# The snapshots snapper keeps of the root, with the space that only each one
# holds. Fails when they can't be measured.
snapshots_btrfs() {
  local btrfs sizes config="" listed="" newest="" num bytes default active date desc label tag nums
  if [[ $EUID -ne 0 ]]; then
    [[ -d /.snapshots ]] && register_blind "Btrfs snapshots: only root can measure them — sudo HOME=\"$HOME\" $0"
    return 1
  fi
  btrfs=$(btrfs_bin) || return 1
  if [[ $QUICK -eq 1 ]]; then
    [[ -d /.snapshots ]] && register_blind "--quick: the size of the Btrfs snapshots wasn't measured"
    return 1
  fi
  # Columns: total, exclusive, shared within the set, name
  sizes=$(run_spun "measuring the Btrfs snapshots... (may take a while)" \
      "$btrfs" filesystem du -s --raw /.snapshots/*/snapshot 2>/dev/null \
    | awk '$2 ~ /^[0-9]+$/ && $4 ~ /^\/\.snapshots\/[0-9]+\/snapshot$/ { split($4, p, "/"); print p[3] "\t" $2 }' \
    | sort -t$'\t' -k2,2nr)
  [[ -n "$sizes" ]] || return 1

  config=$(snapper_configs | awk -F'\t' '$2 == "/" { print $1; exit }')
  if [[ -n "$config" ]]; then
    listed=$(snapper_list "$config")
    newest=$(awk -F'|' '$1 ~ /^[0-9]+$/ && $1 > n { n = $1 + 0 } END { print n }' <<< "$listed")
  fi

  note "  Btrfs snapshots and the space that only each one holds:"
  while IFS=$'\t' read -r num bytes; do
    default="" active="" date="" desc=""
    IFS='|' read -r _ default active date desc <<< "$(awk -F'|' -v n="$num" '$1 == n' <<< "$listed")"
    desc=$(printf '%s' "$desc" | tr -d '"[:cntrl:]')
    label="${date%:*}${desc:+  $desc}"
    tag=""
    # Offered only when snapper says that it isn't in use, and never the latest
    if [[ "$active" == yes || "$default" == yes ]]; then tag="in use"
    elif [[ "$num" == "$newest" ]]; then tag="the latest: your way back, not offered"
    elif [[ -n "$newest" && "$active" == no && "$default" == no && $bytes -ge $MIN_SUMMARY_BYTES ]]; then
      register_opp "$bytes" "REVIEW" "" "Btrfs snapshot $num${label:+ ($label)}" \
        "sudo snapper -c $config delete --sync $num  # loses the way back to the system of that day; your other snapshots stay"
    fi
    printf '  %8s  %4s  %s%s\n' "$(human_bytes "$bytes")" "$num" "$label" "${tag:+  ${C_DIM}($tag)${C_RESET}}"
  done <<< "$sizes"
  note "  That is the most deleting one can free: compressed files take less than their size."
  note "  What several snapshots share isn't in any of these sizes. It only comes back when all"
  note "  of them are deleted, the latest too."
  [[ -n "$config" ]] || return 0
  out "    ${C_BOLD}sudo snapper -c $config delete --sync <number>${C_RESET}   ${C_DIM}# one at a time${C_RESET}"
  nums=$(free_snapshots <<< "$listed")
  if [[ -n "$nums" && "$nums" != none ]]; then
    note "  To get all of it back, finish cleaning and then trade them for a new one. You keep a way"
    note "  back to the system of today, and lose the way back to the system of those days:"
    out "    ${C_BOLD}$(snapshot_swap_cmd "$config" "$nums")${C_RESET}"
  fi
  return 0
}

snapshots_linux() {

snap_found=0

# ZFS — Ubuntu's default install with "Erase disk and use ZFS" creates
# automatic snapshots on every apt upgrade (zsys); they pile up to tens of GB.
if command -v zfs >/dev/null 2>&1; then
  zfs_bytes=$(zfs list -H -p -t snapshot -o used 2>/dev/null | awk '{s+=$1} END {print s+0}')
  zfs_count=$(zfs list -H -t snapshot -o name 2>/dev/null | grep -c . || true)
  if [[ "${zfs_count:-0}" -gt 0 ]]; then
    snap_found=1
    out "  ${C_YELLOW}${zfs_count} ZFS snapshot(s) — $(human_bytes "${zfs_bytes:-0}") in total${C_RESET}"
    zfs list -H -t snapshot -o name,used -s used 2>/dev/null | tail -10 \
      | awk -F'\t' '{ printf "    %8s  %s\n", $2, $1 }'
    out ""
    out "  ${C_GREEN}To inspect and delete:${C_RESET}"
    out "    ${C_BOLD}zfs list -t snapshot -o name,used -s used${C_RESET}"
    out "    ${C_BOLD}sudo zfs destroy <dataset>@<snapshot>${C_RESET}   ${C_DIM}# one at a time${C_RESET}"
    command -v zsysctl >/dev/null 2>&1 && \
      out "    ${C_BOLD}sudo zsysctl state remove <state>${C_RESET}        ${C_DIM}# states created by zsys${C_RESET}"
    register_opp "${zfs_bytes:-0}" "REVIEW" "" \
      "${zfs_count} ZFS snapshot(s)" \
      "sudo zfs destroy <dataset>@<snap>  # loses the rollback to that point"
  fi
fi

# Timeshift — system backup; deleting a snapshot means losing a restore point
if command -v timeshift >/dev/null 2>&1; then
  for ts_dir in /timeshift /run/timeshift/backup/timeshift; do
    [[ -d "$ts_dir" ]] || continue
    ts_kb=$(du -sk "$ts_dir" 2>/dev/null | awk '{print $1}')
    ts_bytes=$(( ${ts_kb:-0} * 1024 ))
    snap_found=1
    out ""
    note "Timeshift:"
    if [[ $ts_bytes -gt 0 ]]; then
      printf '  %8s  %s\n' "$(human_bytes "$ts_bytes")" "$ts_dir"
      register_opp "$ts_bytes" "REVIEW" "$ts_dir" "Timeshift snapshots" \
        "# list with 'sudo timeshift --list' and delete one at a time: sudo timeshift --delete --snapshot '<date>'"
    else
      note "  $ts_dir exists but isn't readable without sudo (run 'sudo timeshift --list')"
    fi
  done
fi

# Btrfs — measured when they are snapper's; otherwise just point to the command
if [[ "$(df -PT / 2>/dev/null | awk 'NR==2 {print $2}')" == "btrfs" ]]; then
  snap_found=1
  if ! snapshots_btrfs; then
    note "  Root on Btrfs — list the snapshots with:"
    out "    ${C_BOLD}sudo btrfs subvolume list -s /${C_RESET}"
  fi
  out "    ${C_BOLD}sudo btrfs filesystem usage /${C_RESET}   ${C_DIM}# how much is really left${C_RESET}"
fi

[[ $snap_found -eq 1 ]] && note "  (Snapshots take up space without showing in the file manager)"
return 0

}

# --- Sandboxes / packaged apps ------------------------------------------------

containers_macos() {

section "~/Library/Containers — top $TOP_N"
run_spun "scanning ~/Library/Containers... (may take quite a while)" top_children_register "$HOME/Library/Containers" "$TOP_N" "REVIEW" "Container" '# clean it up from the app that owns {}'

}

containers_linux() {

# Flatpak and snap keep per-app data outside the XDG layout
flatpak_dir="$HOME/.var/app"
snap_dir="$HOME/snap"
[[ -d "$flatpak_dir" || -d "$snap_dir" ]] || return 0

section "Flatpak/Snap app data — top $TOP_N"
if [[ -d "$flatpak_dir" ]]; then
  note "~/.var/app (Flatpak):"
  run_spun "scanning ~/.var/app..." top_children_register "$flatpak_dir" "$TOP_N" "REVIEW" "Flatpak" '# app data; clean it up from the app itself or: flatpak uninstall <app>'
  out ""
fi
if [[ -d "$snap_dir" ]]; then
  note "~/snap (data per snap revision):"
  run_spun "scanning ~/snap..." top_children_register "$snap_dir" "$TOP_N" "REVIEW" "Snap (data)" '# snap data; goes away when you remove the snap: sudo snap remove <name>'
  out ""
  note "  Snap caches live in ~/snap/<app>/common/.cache — usually disposable."
fi

}

# --- System (Linux): packages, logs and crashes -------------------------------

# 'paccache -rk1' only removes old versions, so the size of the folder doesn't
# say what it frees; its dry run does (and needs no root). Removing the latest
# versions too is a separate item.
pacman_cache() {
  local dir kb bytes old
  dir=$(pacman-conf CacheDir 2>/dev/null | head -n 1)
  dir=${dir:-/var/cache/pacman/pkg}; dir=${dir%/}
  sys_report_dir "$dir" "-" "" ""
  kb=$(du -sk "$dir" 2>/dev/null | awk '{print $1}')
  [[ ${kb:-0} -ge $MIN_LIST_KB ]] || return 0
  bytes=$((kb * 1024))
  if ! command -v paccache >/dev/null 2>&1; then
    register_opp "$bytes" "MODERATE" "$dir" "pacman cache: every downloaded package" \
      "sudo pacman -Scc  # answer y to empty the cache; reinstalling or downgrading a package downloads it again"
    return 0
  fi
  # "==> finished dry run: 5 candidates (disk space saved: 1.2 GiB)"
  old=$(LC_ALL=C paccache -dk1 2>&1 | sed -n 's/.*disk space saved: \([^)]*\)).*/\1/p')
  old=$(parse_size_to_bytes "${old:-0}")
  # No path: both items are in the same folder and the dedup would drop one
  register_opp "$old" "SAFE" "" "pacman cache: old package versions" \
    "sudo paccache -rk1  # keeps the latest version of each package"
  register_opp "$((bytes > old ? bytes - old : 0))" "MODERATE" "$dir" "pacman cache: latest version of each package" \
    "sudo paccache -rk0  # empties the cache; reinstalling or downgrading a package downloads it again"
}

section_linux_system() {

section "System — packages, logs and crashes"

# Package manager cache
case "$PKG" in
  apt)
    sys_report_dir /var/cache/apt/archives "SAFE" \
      "apt cache (downloaded .debs)" "sudo apt-get clean"
    sys_report_dir /var/lib/apt/lists "MODERATE" \
      "apt indexes (/var/lib/apt/lists)" \
      "sudo rm -rf /var/lib/apt/lists/*  # 'sudo apt update' downloads them again"
    ;;
  dnf)
    sys_report_dir /var/cache/dnf "SAFE" "dnf cache" "sudo dnf clean all" ;;
  pacman)
    pacman_cache ;;
esac

# Orphaned packages and old kernels: ask apt itself (the simulation runs
# without root). Adding up dpkg's linux-* overestimates: packages already removed
# with leftover config (rc) are still listed with their old size, and apt
# always keeps the running kernel and the previous one.
if [[ "$PKG" == apt ]] && command -v dpkg-query >/dev/null 2>&1; then
  autorm_pkgs=$(apt-get -s autoremove 2>/dev/null | awk '/^Remv / {print $2}')
  if [[ -n "$autorm_pkgs" ]]; then
    # shellcheck disable=SC2086  # package names have no spaces
    read -r autorm_count autorm_kb autorm_kern <<< "$(dpkg-query -W -f='${Package}\t${Installed-Size}\n' \
        $autorm_pkgs 2>/dev/null \
      | awk -F'\t' '{ n++; kb += $2 } $1 ~ /^linux-(image|modules|headers)-/ { k++ }
                    END { printf "%d %d %d\n", n+0, kb+0, k+0 }')"
    printf '  %8s  %s\n' "$(human_bytes $(( ${autorm_kb:-0} * 1024 )))" \
      "${autorm_count} orphaned package(s) in apt autoremove (${autorm_kern} from old kernels)"
    register_opp $(( ${autorm_kb:-0} * 1024 )) "SAFE" "" \
      "apt autoremove (${autorm_count} packages, ${autorm_kern} kernel)" \
      "sudo apt autoremove --purge  # keeps the running kernel and the previous one"
  fi

  # Biggest installed packages: /usr is usually the biggest block outside the home.
  # Only 'ii' ('rc' ones keep their old size); kernels are left out, the
  # autoremove above already handles the old ones. Informational: not ranked.
  pkg_top=$(dpkg-query -W -f='${db:Status-Abbrev}\t${Installed-Size}\t${Package}\n' 2>/dev/null \
    | awk -F'\t' '$1 == "ii " && $3 !~ /^linux-(image|modules|headers)-/ { print $2 "\t" $3 }' \
    | sort -rn | head -n 8)
  if [[ -n "$pkg_top" ]]; then
    note "  Biggest installed packages (for the ones you don't use: sudo apt remove <package>):"
    while IFS=$'\t' read -r kb name; do
      printf '  %8s    ↳ %s\n' "$(human_bytes $((kb * 1024)))" "$name"
    done <<< "$pkg_top"
  fi
fi

if command -v snap >/dev/null 2>&1; then
  # Installed snaps: each one is a whole .snap (squashfs) in
  # /var/lib/snapd/snaps, readable without root. Only goes away by removing the app.
  snap_inst=$(snap list 2>/dev/null | awk 'NR > 1 { print $1 "\t" $1 "_" $3 ".snap" }' \
    | while IFS=$'\t' read -r n f; do
        [[ -e "/var/lib/snapd/snaps/$f" ]] || continue
        printf '%s\t%s\n' "$(du -k "/var/lib/snapd/snaps/$f" 2>/dev/null | cut -f1)" "$n"
      done \
    | sort -rn)
  if [[ -n "$snap_inst" ]]; then
    read -r si_n si_kb <<< "$(awk -F'\t' '{ n++; s += $1 } END { print n+0, s+0 }' <<< "$snap_inst")"
    si_top=$(head -3 <<< "$snap_inst" | while IFS=$'\t' read -r kb n; do
               printf '%s %s, ' "$n" "$(human_bytes $((kb * 1024)))"
             done)
    printf '  %8s  %s\n' "$(human_bytes $(( ${si_kb:-0} * 1024 )))" \
      "${si_n} installed snap(s) — biggest: ${si_top%, }"
  fi

  # Disabled revisions stay on disk in full (a snap is a squashfs)
  snap_disabled=$(snap list --all 2>/dev/null \
    | awk 'NR > 1 && $NF ~ /disabled/ { print $1 "_" $3 ".snap" }')
  if [[ -n "$snap_disabled" ]]; then
    snap_count=$(printf '%s\n' "$snap_disabled" | grep -c . || true)
    snap_kb=$(printf '%s\n' "$snap_disabled" \
      | while IFS= read -r f; do
          [[ -e "/var/lib/snapd/snaps/$f" ]] && du -sk "/var/lib/snapd/snaps/$f" 2>/dev/null
        done \
      | awk '{s+=$1} END {print s+0}')
    printf '  %8s  %s\n' "$(human_bytes $(( ${snap_kb:-0} * 1024 )))" \
      "${snap_count} disabled snap revision(s)"
    # snap remove alone frees nothing: the revision's .snap stays in
    # snapd's download cache (now with no other link) until it is deleted
    register_opp $(( ${snap_kb:-0} * 1024 )) "SAFE" "" \
      "Disabled snap revisions (${snap_count})" \
      "snap list --all | awk '/disabled/{print \$1, \$3}' | while read -r n r; do sudo snap remove \"\$n\" --revision=\"\$r\"; done; sudo find /var/lib/snapd/cache -type f -links 1 -delete  # the removed .snap stays in snapd's cache"
    # snapd keeps refresh.retain revisions (default and minimum: 2, the current one + 1)
    snap_retain=$(snap get system refresh.retain 2>/dev/null || true)
    if [[ "$snap_retain" =~ ^[0-9]+$ && "$snap_retain" -gt 2 ]]; then
      note "  To keep fewer around: sudo snap set system refresh.retain=2 (currently: $snap_retain)"
      register_tip 0 "Snap keeps $snap_retain revisions of each app; 2 is enough" \
        "sudo snap set system refresh.retain=2  # the current one + one to roll back to"
    fi
  fi
  # The download cache is hardlinks to the installed .snaps: only a file
  # with no other link frees space (leftover of a removed revision). Without
  # root find can't enter the folder — say so instead of silently showing zero.
  if [[ -d /var/lib/snapd/cache && ! -r /var/lib/snapd/cache ]]; then
    printf '  %8s  %s  %s(downloads with no installed snap; root only)%s\n' "?" "/var/lib/snapd/cache" "$C_DIM" "$C_RESET"
  else
    snapc_kb=$(find /var/lib/snapd/cache -type f -links 1 -exec du -k {} + 2>/dev/null \
      | awk '{s+=$1} END {print s+0}')
    if [[ "${snapc_kb:-0}" -gt 0 ]]; then
      printf '  %8s  %s\n' "$(human_bytes $((snapc_kb * 1024)))" "/var/lib/snapd/cache (downloads with no installed snap)"
      register_opp $((snapc_kb * 1024)) "SAFE" "/var/lib/snapd/cache" "snapd download cache" \
        "sudo find /var/lib/snapd/cache -type f -links 1 -delete  # the rest are hardlinks of installed snaps"
    fi
  fi

  # Seed: the snaps that came with the install image. There is no official
  # command to clean it — informational only, not ranked.
  seed_kb=$(du -sk /var/lib/snapd/seed 2>/dev/null | awk '{print $1}')
  if [[ "${seed_kb:-0}" -ge 1024 ]]; then
    printf '  %8s  %s  %s(snaps from the install image; no official command to clean them)%s\n' \
      "$(human_bytes $((seed_kb * 1024)))" "/var/lib/snapd/seed" "$C_DIM" "$C_RESET"
  fi
fi

# Flatpak: orphaned runtimes after uninstalling apps
if command -v flatpak >/dev/null 2>&1; then
  sys_report_dir /var/lib/flatpak "MODERATE" "Flatpak (system apps + runtimes)" \
    "flatpak uninstall --unused  # removes runtimes no app uses"
fi

# systemd journal
if command -v journalctl >/dev/null 2>&1; then
  ju_line=$(journalctl --disk-usage 2>/dev/null | tail -1)
  ju_size=$(printf '%s' "$ju_line" | grep -oE '[0-9]+([.,][0-9]+)?[KMGT]i?B?' | tail -1)
  if [[ -n "${ju_size:-}" ]]; then
    ju_bytes=$(parse_size_to_bytes "${ju_size//,/.}")
    printf '  %8s  %s\n' "$(human_bytes "${ju_bytes:-0}")" "systemd journal (system logs)"
    register_opp "${ju_bytes:-0}" "SAFE" "" "systemd journal" \
      "sudo journalctl --vacuum-size=200M  # or --vacuum-time=7d"
    if grep -qsE '^[[:space:]]*SystemMaxUse=' /etc/systemd/journald.conf /etc/systemd/journald.conf.d/*.conf; then
      note "  ✓ Max size configured (SystemMaxUse)"
    else
      note "  No limit configured. Permanent limit:"
      note "    sudo mkdir -p /etc/systemd/journald.conf.d"
      note "    printf '[Journal]\\\\nSystemMaxUse=500M\\\\n' | sudo tee /etc/systemd/journald.conf.d/size.conf"
      note "    sudo systemctl restart systemd-journald"
      register_tip 0 "systemd journal has no size limit: cap it at 500 MB" \
        "sudo mkdir -p /etc/systemd/journald.conf.d && printf '[Journal]\\nSystemMaxUse=500M\\n' | sudo tee /etc/systemd/journald.conf.d/size.conf >/dev/null && sudo systemctl restart systemd-journald"
    fi
  fi
fi

# /var/log outside the journal: total + huge files one by one. An app stuck in
# an error loop fills syslog in hours, and the rotated one (.1) is only
# compressed on the next rotation.
if [[ -d /var/log ]]; then
  vlog_kb=$(du -sk --exclude=journal /var/log 2>/dev/null | awk '{print $1}')
  vlog_bytes=$(( ${vlog_kb:-0} * 1024 ))
  if [[ $vlog_bytes -gt 0 ]]; then
    printf '  %8s  %s\n' "$(human_bytes "$vlog_bytes")" "/var/log (excluding the journal)"
    vlog_big=$(find /var/log -path /var/log/journal -prune -o -type f -size +100M -exec du -k {} + 2>/dev/null \
      | sort -rn | head -n "$TOP_N")
    while IFS=$'\t' read -r kb f; do
      [[ -n "$kb" && -n "$f" ]] || continue
      printf '  %8s    ↳ %s\n' "$(human_bytes $((kb * 1024)))" "$f"
      if [[ "$f" =~ \.[0-9]+(\.(gz|xz|zst))?$ || "$f" =~ -[0-9]{8}(\.(gz|xz|zst))?$ || "$f" =~ \.(gz|xz|zst|old)$ ]]; then
        register_opp $((kb * 1024)) "SAFE" "$f" "Rotated log: $(basename "$f")" \
          "sudo rm -f \"$f\"  # no longer in use"
      else
        register_opp $((kb * 1024)) "MODERATE" "$f" "Active log: $(basename "$f")" \
          "sudo truncate -s 0 \"$f\"  # and find out who is writing so much"
      fi
    done <<< "$vlog_big"
    if [[ -n "$vlog_big" ]]; then
      note "  Who filled it? sudo awk '{sub(/\\\\[.*/, \"\", \$3); print \$3}' <file> | sort | uniq -c | sort -rn | head"
    fi
  fi
fi

# Crashes: systemd core dumps and apport reports (Ubuntu)
sys_report_dir /var/lib/systemd/coredump "SAFE" "systemd core dumps" \
  "sudo rm -f /var/lib/systemd/coredump/*  # limit in /etc/systemd/coredump.conf"
sys_report_dir /var/crash "SAFE" "apport crash reports" \
  "sudo rm -f /var/crash/*"
sys_report_dir /var/tmp "MODERATE" "/var/tmp (temp files that survive a reboot)" \
  "# review first: sudo ls -lhS /var/tmp | head"

# Tools run with sudo leave caches in root's home (go build, pip...)
sys_report_dir /root/.cache "SAFE" "root's cache (/root/.cache)" \
  "sudo rm -rf /root/.cache/*  # regenerates"
sys_report_dir /root/go/pkg/mod "MODERATE" "root's Go modules (/root/go/pkg/mod)" \
  "sudo rm -rf /root/go/pkg/mod  # downloaded again on the next 'sudo go build'"

if [[ $EUID -ne 0 ]] && ! system_dirs_readable; then
  out ""
  note "  Some directories above are only readable as root — the numbers may be low."
fi

}

# --- Browsers -----------------------------------------------------------------

section_browsers_linux() {

# cache|profile|name|process|policy folder — only those present on the machine
# get listed. A process with '/' is matched against the command line (pgrep -f):
# the snap Chromium runs as "chrome", the same name as Google Chrome.
br_entries=(
  "$CACHE_DIR/google-chrome|$HOME/.config/google-chrome|Google Chrome|chrome|/etc/opt/chrome/policies/managed"
  "$CACHE_DIR/chromium|$HOME/.config/chromium|Chromium|chromium|/etc/chromium/policies/managed"
  "$CACHE_DIR/BraveSoftware|$HOME/.config/BraveSoftware|Brave|brave|/etc/brave/policies/managed"
  "$CACHE_DIR/microsoft-edge|$HOME/.config/microsoft-edge|Microsoft Edge|msedge|/etc/opt/edge/policies/managed"
  "$CACHE_DIR/vivaldi|$HOME/.config/vivaldi|Vivaldi|vivaldi|"
  "$CACHE_DIR/mozilla|$HOME/.mozilla|Firefox|firefox|"
  "$HOME/snap/firefox/common/.cache/mozilla|$HOME/snap/firefox|Firefox (snap)|firefox|"
  "$HOME/snap/chromium/common/.cache/chromium|$HOME/snap/chromium/common/chromium|Chromium (snap)|^/snap/chromium/[^ ]*/chrome|/etc/chromium-browser/policies/managed"
  "$HOME/.var/app/org.mozilla.firefox/cache|$HOME/.var/app/org.mozilla.firefox|Firefox (Flatpak)|firefox|"
)

br_any=0
br_policy_dirs=""   # policy folders of the listed Chromium browsers
for br_entry in "${br_entries[@]}"; do
  IFS='|' read -r br_cache br_profile br_name br_proc br_policy <<< "$br_entry"
  [[ -d "$br_cache" || -d "$br_profile" ]] || continue
  br_lines=""   # only shows the browser if there is something to clean

  if [[ -d "$br_cache" ]]; then
    br_kb=$(run_spun "measuring ${br_name} cache..." du -sk "$br_cache" 2>/dev/null | awk '{print $1}')
    br_bytes=$(( ${br_kb:-0} * 1024 ))
    if [[ $br_bytes -gt 0 ]]; then
      br_lines+="$(printf '  %8s  %s' "$(human_bytes "$br_bytes")" "HTTP/code cache ($(tilde "$br_cache"))")"$'\n'
      register_opp "$br_bytes" "SAFE" "$br_cache" "${br_name}: HTTP/code cache" \
        "rm -rf \"$br_cache\"  # with the browser closed; regenerates as you browse"
    fi
  fi

  if [[ -d "$br_profile" && "$br_proc" != firefox ]]; then
    # With --user-data-dir outside ~/.config (the snap uses ~/snap/chromium/common)
    # Chromium writes the HTTP cache inside each profile, not in ~/.cache
    pc_kb=$(du -sk "$br_profile"/*/Cache "$br_profile"/*/"Code Cache" "$br_profile"/*/GPUCache 2>/dev/null \
      | awk '{s+=$1} END {print s+0}')
    pc_bytes=$(( ${pc_kb:-0} * 1024 ))
    if [[ $pc_bytes -gt 0 ]]; then
      br_lines+="$(printf '  %8s  %s' "$(human_bytes "$pc_bytes")" "HTTP/code cache inside the profiles (Cache, Code Cache, GPUCache)")"$'\n'
      # its own key path: with the whole profile's, the ranking dedup
      # would swallow the PWA line (or this one)
      register_opp "$pc_bytes" "SAFE" "$br_profile/*/Cache" "${br_name}: HTTP/code cache in profiles" \
        "rm -rf \"$br_profile\"/*/Cache \"$br_profile\"/*/\"Code Cache\" \"$br_profile\"/*/GPUCache  # browser closed; regenerates as you browse"
    fi

    # PWAs (Service Worker), across profiles
    sw_kb=$(du -sk "$br_profile"/*/"Service Worker/CacheStorage" 2>/dev/null | awk '{s+=$1} END {print s+0}')
    sw_bytes=$(( ${sw_kb:-0} * 1024 ))
    if [[ $sw_bytes -gt 0 ]]; then
      br_lines+="$(printf '  %8s  %s' "$(human_bytes "$sw_bytes")" "PWA offline cache (Service Worker, all profiles)")"$'\n'
      register_opp "$sw_bytes" "MODERATE" "$br_profile/*/Service Worker/CacheStorage" "${br_name}: PWA offline cache" \
        "rm -rf \"$br_profile\"/*/\"Service Worker/CacheStorage\"  # browser closed; PWAs re-download"
    fi
  fi

  [[ -n "$br_lines" ]] || continue
  if [[ $br_any -eq 0 ]]; then
    section "Browsers — manageable caches"
    br_any=1
  fi
  out "  ${C_BOLD}${br_name}${C_RESET}"
  printf '%s' "$br_lines"
  if [[ "$br_proc" == */* ]]; then br_pgrep=(pgrep -f "$br_proc"); else br_pgrep=(pgrep -x "$br_proc"); fi
  if "${br_pgrep[@]}" >/dev/null 2>&1; then
    note "  ⚠ ${br_name} is open — the rm commands above need the app closed."
  fi
  out ""
  [[ -n "$br_policy" ]] && br_policy_dirs+="$br_name|$br_policy"$'\n'
done

[[ $br_any -eq 1 ]] || return 0

# DiskCacheSize policy: Chromium then cleans up after itself instead of growing.
# Each browser reads its own folder — Chrome's doesn't apply to the snap Chromium.
while IFS='|' read -r br_name br_policy; do
  [[ -n "$br_policy" ]] || continue
  br_policy_file=$(grep -lsr DiskCacheSize "$br_policy" 2>/dev/null | head -1)
  if [[ -n "$br_policy_file" ]]; then
    out "  ${C_GREEN}✓ ${br_name} cache capped by policy${C_RESET} ${C_DIM}($br_policy_file)${C_RESET}"
  else
    out "  ${C_YELLOW}Tip:${C_RESET} cap the ${br_name} cache permanently (the browser then cleans up after itself):"
    out "    ${C_BOLD}sudo mkdir -p $br_policy${C_RESET}"
    out "    ${C_BOLD}echo '{\"DiskCacheSize\": 2147483648}' | sudo tee $br_policy/hogspot.json${C_RESET}  ${C_DIM}# 2 GB${C_RESET}"
    register_tip 0 "Cap the ${br_name} cache at 2 GB (it then cleans up after itself)" \
      "sudo mkdir -p $br_policy && echo '{\"DiskCacheSize\": 2147483648}' | sudo tee $br_policy/hogspot.json >/dev/null  # takes effect when the browser restarts"
  fi
done <<< "$br_policy_dirs"
note "  (Profiles, extensions, IndexedDB and Local Storage are site data — left out.)"

}

# --- Temporary files (macOS) --------------------------------------------------

SYSTEM_TMP=/private/tmp

# Why something in a temporary folder can't simply go (nothing when it can).
# Call load_open_files first.
temp_problem() {
  [[ $OPEN_KNOWN -eq 1 ]] || { echo "Couldn't check whether it is in use (lsof is missing or failed)"; return; }
  if folder_in_use "$1"; then echo "In use by a running program"
  elif [[ $(newest_change "$1") -gt $(($(date +%s) - 86400)) ]]; then echo "It changed in the last day"
  elif [[ -n "$(find "$1" -name node_modules -prune -o -name .git -print 2>/dev/null | sed -n 1p)" ]]; then echo "It holds a git repository"
  fi
}

# section_if body: what the user left in the temporary folders. macOS cleans
# them, but only at a restart or after days without use.
section_temp_macos() {
  local dir path kb own clones note problem cmd candidates=()
  dir=$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null) && dir=$(CDPATH='' cd -P -- "$dir" 2>/dev/null && printf '%s' "$PWD") || dir=""
  # X, next to the user's folder, has the copies apps make of themselves
  for path in "$SYSTEM_TMP"/* "$SYSTEM_TMP"/.[!.]* ${dir:+"$dir"/* "$dir"/.[!.]* "${dir%/*}/X"/*}; do
    # Sessions of Claude Code have an item of their own
    [[ -e "$path" && ! -L "$path" && -O "$path" && "$path" != *[[:cntrl:]]* ]] || continue
    grep -qxF -- "$path" <<< "$CLAUDE_ROOTS" || candidates+=("$path")
  done
  [[ ${#candidates[@]} -gt 0 ]] || return 0
  load_open_files
  while IFS=$'\t' read -r kb path; do
    clones=$(find_clones "$path")
    own=$((kb > clones ? kb - clones : 0))
    note=""
    [[ $clones -lt $MIN_LIST_KB ]] || note="$(human_bytes $((clones * 1024))) more are clones, which take no space"
    printf '  %8s  %s%s\n' "$(human_bytes $((own * 1024)))" "$path" "${note:+  $C_DIM($note)$C_RESET}"
    if [[ "${path##*/}" == *.code_sign_clone ]]; then
      note "            The browser clones itself here at each start. It isn't worth deleting."
      continue
    fi
    [[ $own -ge $MIN_LIST_KB ]] || continue
    problem=$(temp_problem "$path")
    shell_safe "$path" || problem="Its name has special characters"
    cmd="rm -rf \"$path\"  # make sure you don't need it: it isn't a cache"
    [[ -z "$problem" ]] || cmd="# $problem. When you don't need it anymore, delete $path"
    register_opp $((own * 1024)) "REVIEW" "$path" "Temporary: ${path##*/}" "$cmd"
  done < <(du -xsk "${candidates[@]}" 2>/dev/null | sort -rn | awk -F'\t' -v min="$MIN_LIST_KB" '$1 >= min')
}

# --- Xcode / iOS (macOS) ------------------------------------------------------

# Simulator runtimes that are disk images, as "bytes<TAB>name". du on the folder
# where they are mounted counts what is inside, twice the size of the image.
# An image shared by two runtimes counts once.
simulator_images() {
  local list id
  command -v plutil >/dev/null 2>&1 || return 0
  list=$(xcrun simctl runtime list -j 2>/dev/null) || return 0
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    printf '%s\t%s\t%s\n' "$(plutil -extract "$id.path" raw - <<< "$list" 2>/dev/null)" \
      "$(plutil -extract "$id.sizeBytes" raw - <<< "$list" 2>/dev/null)" \
      "$(plutil -extract "$id.runtimeIdentifier" raw - <<< "$list" 2>/dev/null)"
  done <<< "$(grep -oE '^  "[0-9A-Fa-f-]{36}" *:' <<< "$list" | grep -oE '[0-9A-Fa-f-]{36}')" \
    | awk -F'\t' -v OFS='\t' '$2 ~ /^[0-9]+$/ && !seen[$1]++ { sub(/.*\.SimRuntime\./, "", $3); print $2, $3 }'
}

# section_if body: without ~/Library/Developer, prints nothing
section_dev_xcode() {

if [[ -d "$HOME/Library/Developer" ]]; then
  for sub in Xcode/DerivedData Xcode/Archives Xcode/iOS\ DeviceSupport \
             Xcode/macOS\ DeviceSupport CoreSimulator/Devices \
             CoreSimulator/Caches XCTestDevices; do
    p="$HOME/Library/Developer/$sub"
    if [[ -e "$p" ]]; then
      bs=$(run_spun "measuring $sub..." du -sk "$p" 2>/dev/null | awk '{print $1*1024}')
      sz=$(human_bytes "${bs:-0}")
      printf "  %8s  %s\n" "$sz" "$p"

      # Command + risk level per subdir
      case "$sub" in
        Xcode/DerivedData)
          risk=SAFE;     cmd='rm -rf "$HOME/Library/Developer/Xcode/DerivedData"/*' ;;
        Xcode/iOS\ DeviceSupport|Xcode/macOS\ DeviceSupport)
          risk=MODERATE; cmd='# symbols regenerate when the device reconnects; old versions are fine to delete' ;;
        CoreSimulator/Devices)
          risk=REVIEW;   cmd='xcrun simctl delete unavailable  # or delete from Xcode → Devices' ;;
        CoreSimulator/Caches)
          risk=SAFE;     cmd='rm -rf "$HOME/Library/Developer/CoreSimulator/Caches"/*' ;;
        XCTestDevices)
          risk=MODERATE; cmd='xcrun simctl --set testing delete all  # ephemeral test simulators' ;;
        *)
          risk=REVIEW;   cmd="# review manually: $p" ;;
      esac
      # section_archives registers the archives
      [[ "$sub" == Xcode/Archives ]] || register_opp "${bs:-0}" "$risk" "$p" "Xcode/$sub" "$cmd"
    fi
  done

  # Preview of 'simctl delete unavailable': lists simulators whose runtime
  # was removed (they just sit there taking up disk) and adds up their size.
  if command -v xcrun >/dev/null 2>&1 && xcrun simctl help >/dev/null 2>&1; then
    out ""
    unavail_list=$(run_spun "listing unavailable simulators..." xcrun simctl list devices unavailable 2>/dev/null)
    unavail_udids=$(printf '%s\n' "$unavail_list" \
      | grep -oE '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' || true)

    unavail_count=0
    unavail_bytes=0
    unavail_names=""
    if [[ -n "$unavail_udids" ]]; then
      # Measures all unavailable simulators in one go (single spinner).
      # Output per line: <bytes>|<human_size>|<name>
      unavail_data=$(run_spun "measuring unavailable simulators..." bash -c '
        unavail_list="$1"; shift
        home="$1"; shift
        while IFS= read -r udid; do
          [[ -z "$udid" ]] && continue
          dpath="$home/Library/Developer/CoreSimulator/Devices/$udid"
          [[ -d "$dpath" ]] || continue
          b=$(du -sk "$dpath" 2>/dev/null | awk "{print \$1*1024}")
          hsize=$(du -sh "$dpath" 2>/dev/null | awk "{print \$1}")
          name=$(printf "%s\n" "$unavail_list" | grep -m1 "$udid" \
            | sed -E "s/^[[:space:]]+//; s/ \([0-9A-F-]+\).*//")
          printf "%s|%s|%s\n" "${b:-0}" "${hsize:-?}" "$name"
        done
      ' _ "$unavail_list" "$HOME" <<< "$unavail_udids")

      while IFS='|' read -r b hsize name; do
        [[ -z "$b" ]] && continue
        unavail_bytes=$((unavail_bytes + b))
        unavail_count=$((unavail_count + 1))
        unavail_names+="    $(printf '%6s  %s' "$hsize" "$name")"$'\n'
      done <<< "$unavail_data"
    fi

    out "  ${C_BOLD}xcrun simctl delete unavailable${C_RESET} ${C_DIM}(preview):${C_RESET}"
    if [[ $unavail_count -gt 0 ]]; then
      out "  ${C_YELLOW}${unavail_count} unavailable simulator(s), $(human_bytes $unavail_bytes) total${C_RESET}"
      printf '%s' "$unavail_names"
      register_opp "$unavail_bytes" "SAFE" "$HOME/Library/Developer/CoreSimulator/Devices" "${unavail_count} unavailable iOS simulator(s)" "xcrun simctl delete unavailable"
    else
      out "  ${C_GREEN}Nothing to clean (no unavailable simulators).${C_RESET}"
    fi
  fi

  # --- Simulator runtimes (in /Library, outside the home) ---
  # iOS/iPadOS/watchOS/tvOS runtimes live in /Library and can be 6-8 GB each
  runtime_locations=(
    "/Library/Developer/CoreSimulator/Profiles/Runtimes"
    "/Library/Developer/CoreSimulator/Volumes"
  )
  has_any_runtime_dir=0
  runtime_images=$(simulator_images)
  if [[ -n "$runtime_images" ]]; then
    has_any_runtime_dir=1
    runtime_locations=("/Library/Developer/CoreSimulator/Profiles/Runtimes")
  fi
  for loc in "${runtime_locations[@]}"; do
    [[ -d "$loc" ]] && has_any_runtime_dir=1
  done

  if [[ $has_any_runtime_dir -eq 1 ]]; then
    out ""
    out "  ${C_BOLD}Simulator runtimes${C_RESET} ${C_DIM}(in /Library, outside the home):${C_RESET}"

    if [[ -n "$runtime_images" ]]; then
      total_runtime_bytes=0
      while IFS=$'\t' read -r bs name; do
        total_runtime_bytes=$((total_runtime_bytes + bs))
        out "    $(printf '%8s' "$(human_bytes "$bs")")  $name"
      done <<< "$runtime_images"
      register_opp "$total_runtime_bytes" "MODERATE" "" "Simulator runtimes" "# Xcode → Settings → Platforms; or 'xcrun simctl runtime delete <id>'"
    fi
    for loc in "${runtime_locations[@]}"; do
      if [[ -d "$loc" ]]; then
        # Measures in KB with a spinner (a single call), then derives the human-readable size
        bs=$(run_spun "measuring $loc..." du -sk "$loc" 2>/dev/null | awk '{print $1*1024}')
        sz=$(human_bytes "${bs:-0}")
        out "    $(printf '%8s' "$sz")  $loc"
        register_opp "${bs:-0}" "MODERATE" "$loc" "Simulator runtimes in $loc" "# Xcode → Settings → Platforms; or 'xcrun simctl runtime delete <id>'"
      fi
    done

    # Lists individual runtimes + extracts the identifiers of "unusable" ones to build the command
    if command -v xcrun >/dev/null 2>&1 && xcrun simctl help >/dev/null 2>&1; then
      runtime_list=$(run_spun "listing runtimes..." xcrun simctl runtime list 2>/dev/null)
      runtime_count=$(printf '%s\n' "$runtime_list" | grep -cE '^(iOS|iPadOS|watchOS|tvOS|visionOS) ' || true)

      # Extracts the identifiers (com.apple.CoreSimulator.SimRuntime.*) of lines marked unusable
      unusable_ids=$(printf '%s\n' "$runtime_list" \
        | awk '/[Uu]nusable/ {
            if (match($0, /com\.apple\.CoreSimulator\.SimRuntime\.[A-Za-z0-9._-]+/)) {
              print substr($0, RSTART, RLENGTH)
            }
          }')
      unusable_count=$(printf '%s\n' "$unusable_ids" | grep -c . || true)

      if [[ ${runtime_count:-0} -gt 0 ]]; then
        out ""
        out "    ${C_DIM}${runtime_count} installed runtime(s):${C_RESET}"
        printf '%s\n' "$runtime_list" | grep -E '^(iOS|iPadOS|watchOS|tvOS|visionOS) ' \
          | sed 's/^/      /'
      fi

      out ""
      if [[ ${unusable_count:-0} -gt 0 ]]; then
        out "    ${C_YELLOW}${unusable_count} runtime(s) marked 'unusable':${C_RESET}"
        while IFS= read -r id; do
          [[ -z "$id" ]] && continue
          out "      ${C_DIM}$id${C_RESET}"
        done <<< "$unusable_ids"
        out ""
        out "    ${C_GREEN}Delete them all at once:${C_RESET}"
        # Builds the real command with the identifiers (delete takes multiple args)
        ids_oneline=$(printf '%s ' $unusable_ids)
        out "      ${C_BOLD}xcrun simctl runtime delete ${ids_oneline}${C_RESET}"
      else
        out "    ${C_GREEN}No 'unusable' runtimes.${C_RESET}"
      fi

      out ""
      out "    ${C_DIM}Other ways to prune runtimes:${C_RESET}"
      out "      ${C_BOLD}xcrun simctl runtime list -v${C_RESET}                  ${C_DIM}# shows each one's identifier+state${C_RESET}"
      out "      ${C_BOLD}xcrun simctl runtime delete <id>${C_RESET}              ${C_DIM}# deletes 1 specific runtime${C_RESET}"
      out "      ${C_BOLD}xcrun simctl runtime delete --notUsedSinceDays 30${C_RESET}  ${C_DIM}# deletes those unused for 30+ days${C_RESET}"
      out "    ${C_DIM}Or from Xcode → Settings → Platforms${C_RESET}"
    fi
  fi

  out ""
  out "  ${C_GREEN}Safe commands (recap):${C_RESET}"
  out "    ${C_BOLD}rm -rf ~/Library/Developer/Xcode/DerivedData/*${C_RESET}"
  out "    ${C_BOLD}xcrun simctl delete unavailable${C_RESET}                       ${C_DIM}# simulators with no runtime${C_RESET}"
  out "    ${C_BOLD}xcrun simctl runtime delete --notUsedSinceDays 30${C_RESET}     ${C_DIM}# runtimes idle for 30+ days${C_RESET}"
fi

}

archive_info() { plutil -extract "$2" raw "$1/Info.plist" 2>/dev/null; }

# Archives (paths on stdin) as rows with: KB that go when only the dSYMs stay,
# what to do (newest, nosyms or ok), app, date, version and path. Grouped by
# app, the newest first. Without an app or a date, an archive has no row.
archive_rows() {
  local path app date all syms state
  while IFS= read -r path; do
    [[ -d "$path" && ! -L "$path" && "$path" != *[[:cntrl:]]* ]] || continue
    app=$(archive_info "$path" ApplicationProperties.CFBundleIdentifier) || continue
    date=$(archive_info "$path" CreationDate) || continue
    all=$(du -sk "$path" 2>/dev/null | cut -f1)
    syms=$(du -sk "$path/dSYMs" 2>/dev/null | cut -f1)
    state=ok
    [[ -n "$(find "$path/dSYMs" -maxdepth 1 -name '*.dSYM' 2>/dev/null | sed -n 1p)" ]] || state=nosyms
    printf '%s\t%s\t%s\t%s\t%s (%s)\t%s\n' "$((${all:-0} - ${syms:-0}))" "$state" "$app" "$date" \
      "$(archive_info "$path" ApplicationProperties.CFBundleShortVersionString)" \
      "$(archive_info "$path" ApplicationProperties.CFBundleVersion)" "$path"
  done | sort -t$'\t' -k3,3 -k4,4r | awk -F'\t' -v OFS='\t' '!seen[$3]++ { $2 = "newest" } { print }'
}

# "<how many> <KB>" of the rows that can go, in the whole file or below a folder
archives_total() {
  DIR="${1:-}/" awk -F'\t' '$2 == "ok" && index($6, ENVIRON["DIR"]) == 1 { n++; s += $1 } END { print n + 0, s + 0 }' "$ARCHIVES_FILE"
}

# section_if body: Xcode's own archives and the ones the project scan found
section_archives() {
  local dir="$HOME/Library/Developer/Xcode/Archives" list app count kb newest rest=0
  list=$(cat "$ARCHIVES_FILE")
  if [[ $PROJECTS_ONLY -eq 0 && -d "$dir" ]]; then
    list+=$'\n'"$(find "$dir" -name '*.xcarchive' -prune -print 2>/dev/null)"
    rest=$(du -sk "$dir" 2>/dev/null | cut -f1)
  fi
  : > "$ARCHIVES_FILE"
  if command -v plutil >/dev/null 2>&1 && xcrun -f dwarfdump >/dev/null 2>&1; then
    archive_rows <<< "$list" > "$ARCHIVES_FILE"
  fi
  while IFS=$'\t' read -r app count newest kb; do
    printf '  %8s  %s: %d older archive(s), without counting the dSYMs  %s(newest: %s)%s\n' \
      "$(human_bytes $((kb * 1024)))" "$app" "$count" "$C_DIM" "$newest" "$C_RESET"
  done < <(awk -F'\t' -v OFS='\t' '
    $2 == "newest" { newest[$3] = $5 ", " substr($4, 1, 10) } $2 == "ok" { n[$3]++; s[$3] += $1 }
    END { for (app in n) print app, n[app], newest[app], s[app] }' "$ARCHIVES_FILE" | sort -t$'\t' -k4,4rn)
  read -r count kb <<< "$(archives_total)"
  if [[ $count -gt 0 ]]; then
    note "The dSYMs are what crash reports need. The newest archive of each app always stays whole."
    register_opp $((kb * 1024)) REVIEW "" "$(picker_desc "$ARCHIVES_ACTION" "$count")" "$ARCHIVES_ACTION"
  fi
  read -r count kb <<< "$(archives_total "$dir")"
  # Without a path: the item above is about a part of the same folder
  register_opp $(((${rest:-0} - kb) * 1024)) REVIEW "" "Xcode/Archives$([[ $count -eq 0 ]] || echo ": the rest")" \
    "# Xcode → Window → Organizer → delete old archives"
}

# section_if body: without backups, prints nothing
section_mobilesync() {

ms="$HOME/Library/Application Support/MobileSync/Backup"
if [[ -d "$ms" ]]; then
  ms_bytes=$(run_spun "measuring MobileSync backups... (can be tens of GB)" du -sk "$ms" 2>/dev/null | awk '{print $1*1024}')
  ms_size=$(human_bytes "${ms_bytes:-0}")
  out "  ${C_DIM}Total:${C_RESET} ${C_BOLD}${ms_size}${C_RESET}"
  out ""
  run_spun "listing individual backups..." top_children "$ms" 10
  note "Delete them from Finder → your device → Manage Backups."
  register_opp "${ms_bytes:-0}" "REVIEW" "$ms" "iPhone/iPad backups (MobileSync)" "# Finder → your device → Manage Backups"
fi

}

section_browsers_macos() {

CHROME_CACHE="$HOME/Library/Caches/Google/Chrome"
CHROME_AS="$HOME/Library/Application Support/Google/Chrome"
if [[ -d "$CHROME_CACHE" || -d "$CHROME_AS" ]]; then
  section "Google Chrome — manageable caches"

  chrome_running=0
  pgrep -qx "Google Chrome" 2>/dev/null && chrome_running=1

  if [[ -d "$CHROME_CACHE" ]]; then
    bs=$(run_spun "measuring Chrome HTTP cache..." du -sk "$CHROME_CACHE" 2>/dev/null | awk '{print $1*1024}')
    printf '  %8s  %s\n' "$(human_bytes "${bs:-0}")" "HTTP/code cache (~/Library/Caches/Google/Chrome)"
    register_opp "${bs:-0}" "SAFE" "$CHROME_CACHE" "Chrome: HTTP/code cache" \
      "rm -rf \"$CHROME_CACHE\"  # with Chrome closed; regenerates as you browse"
  fi

  if [[ -d "$CHROME_AS" ]]; then
    # PWA offline cache (Service Workers), added up across all profiles
    sw_kb=$(run_spun "measuring Chrome PWA caches..." \
      du -sk "$CHROME_AS"/*/"Service Worker/CacheStorage" 2>/dev/null \
      | awk '{s+=$1} END {print s+0}')
    sw_bytes=$(( ${sw_kb:-0} * 1024 ))
    if [[ $sw_bytes -gt 0 ]]; then
      printf '  %8s  %s\n' "$(human_bytes "$sw_bytes")" "PWA offline cache (Service Worker, all profiles)"
      register_opp "$sw_bytes" "MODERATE" "$CHROME_AS" "Chrome: PWA offline cache" \
        "rm -rf \"$CHROME_AS\"/*/\"Service Worker/CacheStorage\"  # Chrome closed; PWAs re-download"
    fi

    crx_kb=$(du -sk "$CHROME_AS/component_crx_cache" 2>/dev/null | awk '{print $1}')
    crx_bytes=$(( ${crx_kb:-0} * 1024 ))
    if [[ $crx_bytes -gt 0 ]]; then
      printf '  %8s  %s\n' "$(human_bytes "$crx_bytes")" "downloaded components (component_crx_cache)"
      register_opp "$crx_bytes" "SAFE" "$CHROME_AS/component_crx_cache" "Chrome: component_crx_cache" \
        "rm -rf \"$CHROME_AS/component_crx_cache\"  # Chrome closed; re-downloads on its own"
    fi
  fi

  out ""
  chrome_cap=$(defaults read com.google.Chrome DiskCacheSize 2>/dev/null || true)
  if [[ "$chrome_cap" =~ ^[0-9]+$ && "$chrome_cap" -gt 0 ]]; then
    out "  ${C_GREEN}✓ HTTP cache capped at $(human_bytes "$chrome_cap")${C_RESET} ${C_DIM}(DiskCacheSize policy — Chrome cleans up after itself)${C_RESET}"
  else
    out "  ${C_YELLOW}Tip:${C_RESET} cap the Chrome cache permanently (it then cleans up after itself):"
    out "    ${C_BOLD}defaults write com.google.Chrome DiskCacheSize -int 2147483648${C_RESET}  ${C_DIM}# 2 GB; takes effect after restarting Chrome${C_RESET}"
    register_tip 0 "Cap the Chrome cache at 2 GB (it then cleans up after itself)" \
      "defaults write com.google.Chrome DiskCacheSize -int 2147483648  # takes effect after restarting Chrome"
  fi
  if [[ $chrome_running -eq 1 ]]; then
    note "  ⚠ Chrome is open — the rm commands above need Chrome closed."
  fi
  note "  (Extensions, File System and IndexedDB are site/extension data, not cache — left out.)"
fi

}

# --- Homebrew -----------------------------------------------------------------

# section_if body: without brew, prints nothing
section_homebrew() {

if command -v brew >/dev/null 2>&1; then
  bc="$(brew --cache 2>/dev/null)"
  if [[ -n "$bc" && -d "$bc" ]]; then
    bc_kb=$(run_spun "measuring Homebrew cache..." du -sk "$bc" 2>/dev/null | awk '{print $1}')
    out "  Cache: ${C_BOLD}$(human_bytes $(( ${bc_kb:-0} * 1024 )))${C_RESET}  ${C_DIM}($bc)${C_RESET}"
  fi
  # Installed formulae (on Linux they live in /home/linuxbrew, outside $HOME)
  bp="$(brew --prefix 2>/dev/null)"
  if [[ -n "$bp" && -d "$bp/Cellar" ]]; then
    cellar_kb=$(run_spun "measuring Homebrew Cellar..." du -sk "$bp/Cellar" 2>/dev/null | awk '{print $1}')
    out "  Installed: ${C_BOLD}$(human_bytes $(( ${cellar_kb:-0} * 1024 )))${C_RESET}  ${C_DIM}($bp/Cellar)${C_RESET}"
    brew_orphans=$(brew autoremove -n 2>/dev/null | grep -oE 'Would autoremove [0-9]+' | grep -oE '[0-9]+$')
    if [[ "${brew_orphans:-0}" -gt 0 ]]; then
      out "  ${C_YELLOW}Orphaned dependencies (${brew_orphans}):${C_RESET} ${C_BOLD}brew autoremove${C_RESET}"
      register_tip 0 "Homebrew: orphaned dependencies installed (${brew_orphans})" \
        "brew autoremove  # removes what no installed formula uses"
    fi
  fi
  out ""

  # Dry-run with the SAME flags as the real command (-s and --prune=all),
  # otherwise the estimate is misleading (the default cleanup only removes >120 days).
  #
  # Conservative → 'brew cleanup -n'              (only >120 days)
  # Aggressive   → 'brew cleanup -ns --prune=all' (everything, including the current version in the cache)
  brew_default=$(run_spun "brew cleanup -n (default, >120 days)..." brew cleanup -n 2>&1)
  brew_full=$(run_spun "brew cleanup -ns --prune=all (aggressive)..." brew cleanup -ns --prune=all 2>&1)

  brew_default_pot=$(printf '%s\n' "$brew_default" | grep -iE 'approximately|would free' | tail -1)
  brew_full_pot=$(printf '%s\n' "$brew_full"    | grep -iE 'approximately|would free' | tail -1)
  brew_full_count=$(printf '%s\n' "$brew_full"  | grep -c -E '^Would remove' || true)

  if [[ -z "$brew_default_pot" && -z "$brew_full_pot" ]]; then
    out "  ${C_GREEN}Nothing to clean${C_RESET} ${C_DIM}(not even the aggressive brew cleanup finds anything to remove)${C_RESET}"
    return 0
  fi

  out "  ${C_DIM}Conservative mode (brew cleanup):${C_RESET}"
  if [[ -n "$brew_default_pot" ]]; then
    out "    ${brew_default_pot}"
  else
    out "    ${C_GREEN}Nothing to clean.${C_RESET}"
  fi
  out ""
  out "  ${C_BOLD}Aggressive mode (brew cleanup -s --prune=all):${C_RESET}"
  if [[ -n "$brew_full_pot" ]]; then
    out "    ${C_YELLOW}${brew_full_pot}${C_RESET}"
    if [[ ${brew_full_count:-0} -gt 0 ]]; then
      out "    ${C_DIM}(${brew_full_count} item(s) would be removed)${C_RESET}"
    fi
    # Registers it as an opportunity by extracting the size ("approximately 7.3GB")
    brew_size_str=$(echo "$brew_full_pot" | grep -oE '[0-9.]+[[:space:]]*[KMGT]?B' | head -1 | tr -d ' ')
    if [[ -n "$brew_size_str" ]]; then
      brew_bytes=$(parse_size_to_bytes "$brew_size_str")
      # path = brew cache: dedups with the same folder seen in the caches section
      register_opp "${brew_bytes:-0}" "SAFE" "${bc:-}" "Homebrew (cleanup -s --prune=all)" "brew cleanup -s --prune=all"
    fi
  else
    out "    ${C_GREEN}Nothing to clean.${C_RESET}"
  fi

  out ""
  out "  ${C_GREEN}To actually clean up (pick one):${C_RESET}"
  out "    ${C_BOLD}brew cleanup${C_RESET}                      ${C_DIM}# conservative${C_RESET}"
  out "    ${C_BOLD}brew cleanup -s --prune=all${C_RESET}       ${C_DIM}# aggressive, frees a lot more${C_RESET}"
fi

}

# --- Docker / OrbStack / Colima / Podman --------------------------------------

# section_if body: with no container runtime at all, prints nothing
section_containers() {

# Detects installed runtimes (even if they aren't running)
has_orbstack=0; has_docker_desktop=0; has_colima=0; has_podman=0
if [[ $OS == macos ]]; then
  [[ -d /Applications/OrbStack.app ]] && has_orbstack=1
  [[ -d /Applications/Docker.app ]] && has_docker_desktop=1
else
  [[ -d /opt/docker-desktop ]] && has_docker_desktop=1
  command -v podman >/dev/null 2>&1 && has_podman=1
fi
command -v colima >/dev/null 2>&1 && has_colima=1

docker_running=0
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  docker_running=1
fi

# On Linux the daemon may be running while the user has no permission on the socket
docker_no_perm=0
if [[ $OS == linux && $docker_running -eq 0 ]] \
   && command -v docker >/dev/null 2>&1 && [[ -S /var/run/docker.sock ]]; then
  docker_no_perm=1
fi

if [[ $docker_running -eq 1 ]]; then
  out "  ${C_DIM}docker system df:${C_RESET}"
  docker_df_failed=0
  if container_df docker Docker; then
    out ""
    if docker_list=$(docker_items); then
      while IFS=$'\t' read -r bytes risk desc cmd; do
        [[ ${bytes:-0} -gt 0 ]] || continue
        printf '  %8s  %s  %s[%s]%s\n' "$(human_bytes "$bytes")" "$desc" "$C_DIM" "$risk" "$C_RESET"
        printf '            %s↳ %s%s\n' "$C_DIM" "$cmd" "$C_RESET"
        register_opp "$bytes" "$risk" "" "$desc" "$cmd"
      done <<< "$docker_list"
    else
      register_blind "Docker: what each kind of data would free wasn't measured, because 'docker system df -v' failed"
    fi
  else
    docker_df_failed=1
  fi
  dead_containers "$docker_df_failed"
elif [[ $has_orbstack -eq 1 ]]; then
  out "  ${C_YELLOW}⚠ OrbStack is installed but not running.${C_RESET}"
  out "  ${C_DIM}Containers/images/volumes may be taking up a lot of space.${C_RESET}"
  out ""
  out "  To include this analysis:"
  out "    1. Start OrbStack: ${C_BOLD}open -a OrbStack${C_RESET}"
  out "    2. Wait for its menu bar icon to be ready"
  out "    3. Run ${C_BOLD}hogspot${C_RESET} again"
  register_blind "OrbStack stopped: containers, images and volumes weren't measured (open -a OrbStack and run again)"
elif [[ $has_docker_desktop -eq 1 ]]; then
  out "  ${C_YELLOW}⚠ Docker Desktop is installed but not running.${C_RESET}"
  out "  To include it: ${C_BOLD}open -a Docker${C_RESET}, wait for it to start and run hogspot again."
  register_blind "Docker Desktop stopped: images and volumes weren't measured (open -a Docker and run again)"
elif [[ $has_colima -eq 1 ]]; then
  out "  ${C_YELLOW}⚠ Colima is installed but not running.${C_RESET}"
  out "  To start it: ${C_BOLD}colima start${C_RESET}, then run hogspot again."
  register_blind "Colima stopped: images and volumes weren't measured (colima start and run again)"
elif [[ $docker_no_perm -eq 1 ]]; then
  out "  ${C_YELLOW}⚠ The Docker daemon is up, but your user has no access to its socket.${C_RESET}"
  out "  To include this analysis: ${C_BOLD}sudo usermod -aG docker \"$(id -un)\"${C_RESET} (log in again), or run with sudo."
  register_blind "Docker: your user can't access the socket, so what prune would free wasn't measured"
elif [[ $OS == linux && -d /var/lib/docker ]]; then
  out "  ${C_YELLOW}⚠ Docker is installed but the daemon isn't running.${C_RESET}"
  out "  To start it: ${C_BOLD}sudo systemctl start docker${C_RESET}, then run hogspot again."
  register_blind "Docker stopped: what prune would free wasn't measured (sudo systemctl start docker and run again)"
fi

# /var/lib/docker is where everything lives on Linux — measured even with the daemon stopped.
# On Docker 29+ images live in the containerd store (/var/lib/containerd).
# With the daemon up, the reclaimable above is already the freeable part and
# the on-disk size is just information (registering both would count twice).
if [[ $OS == linux ]]; then
  docker_risk="REVIEW"; [[ $docker_running -eq 1 ]] && docker_risk="-"
  podman_risk="REVIEW"; [[ $has_podman -eq 1 ]] && podman_risk="-"
  sys_report_dir /var/lib/docker "$docker_risk" "Docker (/var/lib/docker: images, volumes, build cache)" \
    "docker system prune -a  # with the daemon running; it leaves the volumes"
  sys_report_dir /var/lib/containerd "$docker_risk" "containerd (/var/lib/containerd: Docker 29+ images)" \
    "docker image prune -a  # with the daemon running"
  sys_report_dir /var/lib/containers "$podman_risk" "Podman (/var/lib/containers)" \
    "podman system prune -a"
fi

# Podman runs without a daemon: it can be queried directly
if [[ $has_podman -eq 1 ]]; then
  out ""
  out "  ${C_DIM}podman system df:${C_RESET}"
  if container_df podman Podman; then
    podman_bytes=$(container_df_bytes podman Reclaimable "Images|Containers")
    register_opp "${podman_bytes:-0}" "REVIEW" "" "Podman (reclaimable images/containers)" \
      "podman system prune -a  # it leaves the volumes; see them with podman volume ls"
  fi
  out "  ${C_GREEN}To clean up:${C_RESET} ${C_BOLD}podman system prune -a${C_RESET}"
fi

}

# =============================================================================
# REPORT
# =============================================================================

GENERATED_AT=$(date '+%Y-%m-%d %H:%M:%S')

print_header() {
  out "${C_BOLD}╭──────────────────────────────────────────────────────────╮${C_RESET}"
  out "${C_BOLD}│  hogspot — spot the disk hogs                            │${C_RESET}"
  out "${C_BOLD}╰──────────────────────────────────────────────────────────╯${C_RESET}"
  out "${C_DIM}Generated at $GENERATED_AT${C_RESET}"
  out "${C_DIM}System: $(os_label)${C_RESET}"
}

# Scans everything and prints the full report, section by section. Every
# freeable finding goes to $OPPS_FILE; the summary at the end comes from there.
full_report() {

if [[ $PROJECTS_ONLY -eq 1 ]]; then
  section "Project scan"
  printf '  Folder: %s\n' "$PROJECT_ROOT"
  run_spun "scanning projects..." scan_projects
  [[ $OS != macos ]] || section_if "Xcode archives" section_archives
  return
fi

if [[ $OS == macos ]] && ! has_full_disk_access; then
  out ""
  out "${C_YELLOW}⚠ Terminal has no Full Disk Access — areas like Mail/Messages/Safari won't be"
  out "  counted and the report may come out low. Enable it in: System Settings →"
  out "  Privacy & Security → Full Disk Access → your terminal.${C_RESET}"
  register_blind "No Full Disk Access: Mail, Messages and Safari were left out (System Settings → Privacy & Security → Full Disk Access)"
elif [[ $OS == linux && $EUID -ne 0 ]] && ! system_dirs_readable; then
  out ""
  out "${C_YELLOW}⚠ No root — system areas (/var/lib/docker, journal, /var/crash) aren't"
  out "  readable and the report may come out low. To count everything (still read-only):"
  out "    ${C_BOLD}sudo HOME=\"$HOME\" $0${C_RESET}${C_YELLOW}${C_RESET}"
fi

# --- Disk overview ---
section "Main disk overview"
if [[ $OS == macos ]]; then
  disk_overview_macos
else
  disk_overview_linux
  root_map_linux
fi

# --- Local snapshots ---
if [[ $OS == macos ]]; then
  section_if "Local Time Machine snapshots" snapshots_macos
else
  section_if "Local snapshots (ZFS / Timeshift / Btrfs)" snapshots_linux
fi

# --- Top-level folders of the home ---
section "Top $TOP_N folders in \$HOME"
run_spun "scanning \$HOME..." top_children "$HOME" "$TOP_N" "$HOME_DU" "$HOME_DU_ERRORS"

# --- Where the whole disk went (after the home, to measure it only once) ---
if [[ $OS == macos ]]; then
  if [[ $QUICK -eq 0 ]]; then
    root_map_macos
  else
    register_blind "--quick leaves out what the folders outside your home take up"
  fi
fi

# --- Downloads ---
dl_label=$(tilde "$DOWNLOADS_DIR")
section "Downloads — big files (>100 MB)"
if [[ -d "$DOWNLOADS_DIR" ]]; then
  dl_bytes=$(run_spun "measuring $dl_label..." du -sk "$DOWNLOADS_DIR" 2>/dev/null | awk '{printf "%.0f\n", $1*1024}')
  dl_total=$(human_bytes "${dl_bytes:-0}")
  out "  ${C_DIM}Folder total ($dl_label):${C_RESET} ${C_BOLD}${dl_total}${C_RESET}"
  out ""
  run_spun "looking for files >100MB in $dl_label..." big_files "$DOWNLOADS_DIR" 100 3 "$TOP_N"
  if same_fs "$DOWNLOADS_DIR" "$HOME"; then
    register_opp "${dl_bytes:-0}" "REVIEW" "$DOWNLOADS_DIR" "$dl_label (review big files)" \
      "# see the biggest ones with: ls -lhS \"$DOWNLOADS_DIR\" | head"
  else
    dl_mount=$(df -P "$DOWNLOADS_DIR" 2>/dev/null | awk 'NR==2 {print $NF}')
    out ""
    note "  It lives on another filesystem ($dl_mount) —"
    note "  deleting here frees no space on the home disk; left out of the summary."
    register_blind "$dl_label ($(human_bytes "${dl_bytes:-0}")) is on another disk ($dl_mount): cleaning it frees no space here"
  fi
fi

# --- Trash (only shows up with something inside) ---
status "Trash"
trash_total_bytes=0
trash_main=""
trash_lines=""
while IFS= read -r tb; do
  [[ -n "$tb" && -e "$tb" ]] || continue
  [[ -n "$trash_main" ]] || trash_main="$tb"
  b=$(du -sk "$tb" 2>/dev/null | awk '{print $1*1024}')
  [[ ${b:-0} -ge $((MIN_LIST_KB * 1024)) ]] || continue
  trash_total_bytes=$((trash_total_bytes + b))
  trash_lines+="$(printf '  %8s  %s' "$(human_bytes "$b")" "$tb")"$'\n'
done < <(trash_locations)
trash_cmd=$(empty_trash_cmd)
if [[ $trash_total_bytes -gt 0 ]]; then
  section "Trash"
  printf '%s' "$trash_lines"
  note "Empty it from the file manager or: $trash_cmd"
fi
register_opp "$trash_total_bytes" "SAFE" "${trash_main:-$HOME/.Trash}" "Trash (all volumes)" "$trash_cmd"

# --- User caches ---
cache_label=$(tilde "$CACHE_DIR")
section "$cache_label — top $TOP_N"
run_spun "scanning $cache_label..." top_children_register "$CACHE_DIR" "$TOP_N" "SAFE" "Cache" 'rm -rf "{}"'
out ""
note "Deleting things in $cache_label is usually safe — apps regenerate them."
note "Exceptions are marked with their risk next to them (cloned git repositories$([[ $OS == macos ]] && printf ', iCloud/system'))."
note "Items with their own cleanup command (pip, uv, go, Homebrew...) show it in the summary."

# --- App data (Application Support / ~/.local/share) ---
appdata_label=$(tilde "$APPDATA_DIR")
if [[ $OS == macos ]]; then
  appdata_tag="Application Support"
  appdata_cmd='# review from the app: {}'
else
  appdata_tag="App data"
  appdata_cmd='# app data (not cache) — review first: {}'
fi
section "$appdata_label — top $TOP_N"
run_spun "scanning $appdata_label... (may take a while)" top_children_register "$APPDATA_DIR" "$TOP_N" "REVIEW" "$appdata_tag" "$appdata_cmd"

# --- Sandboxes / packaged apps ---
if [[ $OS == macos ]]; then
  containers_macos
else
  containers_linux
fi

# --- Logs (on Linux they are in the "System" section, next to the journal) ---
if [[ $OS == macos ]]; then
  section "~/Library/Logs — top 10"
  run_spun "scanning ~/Library/Logs..." top_children "$HOME/Library/Logs" 10
fi

# --- Xcode / iOS (macOS) ---
if [[ $OS == macos ]]; then
  section_if "~/Library/Developer (Xcode, simulators)" section_dev_xcode
  if [[ $QUICK -eq 0 ]]; then
    section_if "Temporary files" section_temp_macos
  else
    register_blind "--quick leaves out the temporary folders"
  fi
  section_if "iPhone/iPad backups (MobileSync)" section_mobilesync
fi

# --- System: packages, logs and crashes (Linux) ---
if [[ $OS == linux ]]; then
  section_linux_system
fi

# --- Scattered dev caches ---
section "Dev tool caches (top level of \$HOME)"
# format: dir|risk|command. The dir is what the command deletes, not its parent:
# 'npm cache clean' empties _cacache and leaves _npx, often the bigger one.
declare -a dev_dirs=(
  '.npm/_cacache|SAFE|npm cache clean --force'
  '.npm/_npx|SAFE|rm -rf "$HOME/.npm/_npx"  # packages npx downloaded; it reinstalls them when used (restart MCP servers and tools running from it)'
  '.pnpm-store|SAFE|pnpm store prune'
  '.yarn/cache|SAFE|yarn cache clean'
  '.cargo|REVIEW|# holds binaries installed in ~/.cargo/bin; do not delete it whole'
  '.gradle/caches|MODERATE|rm -rf "$HOME/.gradle/caches"  # a rebuild downloads them again'
  '.gradle/wrapper/dists|MODERATE|# Gradle versions; keep only the ones your projects use'
  '.m2/repository|MODERATE|rm -rf "$HOME/.m2/repository"  # deps download again on the next build'
  '.ivy2|MODERATE|# ivy/sbt deps; download again on the next build'
  '.sbt|MODERATE|# sbt caches; regenerate on the next build'
  '.pyenv|REVIEW|# installed Python versions; deleting breaks virtualenvs'
  '.rbenv|REVIEW|# installed Ruby versions'
  '.nvm|MODERATE|# in your shell (nvm is a function, not a binary): nvm cache clear; nvm uninstall <old-version>'
  '.rustup|MODERATE|rustup toolchain uninstall <old>  # list them with: rustup toolchain list'
  '.bun/install/cache|SAFE|bun pm cache rm'
  'go/pkg/mod|MODERATE|go clean -modcache'
  '.minikube|MODERATE|minikube delete --all'
  '.vagrant.d|MODERATE|vagrant box prune'
  '.docker|REVIEW|# Docker config/state; use docker system prune instead of deleting it'
)
if [[ $OS == macos ]]; then
  dev_dirs+=(
    '.cache|MODERATE|# may hold big models/downloads (huggingface, uv, etc); review first'
    '.cocoapods|MODERATE|pod cache clean --all'
    'Library/pnpm|MODERATE|pnpm store prune'
    '.colima|REVIEW|# Colima VM disk (holds your images and volumes)'
    '.lima|REVIEW|# Lima VM disks'
    '.orbstack|REVIEW|# OrbStack data; clean it up with docker prune while it runs'
  )
else
  # On Linux ~/.cache is already the user caches section — not repeated here.
  dev_dirs+=(
    '.local/share/pnpm|MODERATE|pnpm store prune'
    '.local/share/virtualenvs|REVIEW|# pipenv virtualenvs; recreate them with pipenv install'
    '.local/share/containers|REVIEW|# Podman images/volumes: podman system prune -a'
    '.local/lib|REVIEW|# Python packages installed with pip --user'
    '.nv|SAFE|rm -rf "$HOME/.nv/ComputeCache"  # CUDA kernel cache; regenerates'
    '.conda|MODERATE|conda clean --all'
  )
fi
for entry in "${dev_dirs[@]}"; do
  IFS='|' read -r d dev_risk dev_cmd <<< "$entry"
  p="$HOME/$d"
  [[ -e "$p" ]] || continue
  b=$(du -sk "$p" 2>/dev/null | awk '{print $1*1024}')
  [[ ${b:-0} -ge $((MIN_LIST_KB * 1024)) ]] || continue
  printf "  %8s  ~/%s\n" "$(human_bytes "$b")" "$d"
  case "$d" in
    .pnpm-store)                    pnpm_stores "$p" "$dev_risk" && continue ;;
    Library/pnpm|.local/share/pnpm) pnpm_stores "$p/store" "$dev_risk" && continue ;;
  esac
  if [[ $DETAIL -eq 1 ]] && detail_dev_cache "$d" "$p"; then
    continue  # the breakdown already registered more specific opportunities
  fi
  register_opp "${b:-0}" "$dev_risk" "$p" "Dev cache: ~/$d" "$dev_cmd"
done

# Claude Code: the native installer keeps each whole version (~300 MB) in
# versions/, and session transcripts only go away after cleanupPeriodDays
cc_versions="${XDG_DATA_HOME:-$HOME/.local/share}/claude/versions"
if [[ -d "$cc_versions" ]]; then
  cc_current=$(basename "$(readlink -f "$HOME/.local/bin/claude" 2>/dev/null)")
  # without the installer's link, the version in use is the most recent one
  if [[ -z "$cc_current" || ! -f "$cc_versions/$cc_current" ]]; then
    # shellcheck disable=SC2012  # version names (2.1.310) have no spaces
    cc_current=$(ls -t "$cc_versions" 2>/dev/null | head -1)
  fi
  # Without knowing which one is in use, suggest nothing (an empty ! -name would match all)
  cc_old_n=0
  [[ -n "$cc_current" ]] && \
    read -r cc_old_kb cc_old_n <<< "$(find "$cc_versions" -mindepth 1 -maxdepth 1 -type f ! -name "$cc_current" \
        -exec du -k {} + 2>/dev/null | awk '{ s += $1; n++ } END { print s+0, n+0 }')"
  if [[ ${cc_old_n:-0} -gt 0 ]]; then
    printf "  %8s  %s\n" "$(human_bytes $((cc_old_kb * 1024)))" \
      "$(tilde "$cc_versions") (${cc_old_n} old Claude Code version(s); in use: $cc_current)"
    cc_cmd="find \"$cc_versions\" -maxdepth 1 -type f ! -name \"$cc_current\" -delete  # keeps $cc_current, the one in use"
    shell_safe "$cc_current" || cc_cmd="# delete the old versions by hand: $cc_cmd"
    register_opp $((cc_old_kb * 1024)) "SAFE" "$cc_versions" "Claude Code: ${cc_old_n} old version(s)" "$cc_cmd"
  fi
fi
cc_projects="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"
if [[ -d "$cc_projects" ]]; then
  cc_kb=$(du -sk "$cc_projects" 2>/dev/null | awk '{print $1}')
  if [[ ${cc_kb:-0} -gt 0 ]]; then
    printf "  %8s  %s\n" "$(human_bytes $((cc_kb * 1024)))" "$(tilde "$cc_projects") (Claude Code transcripts)"
    register_opp $((cc_kb * 1024)) "REVIEW" "$cc_projects" "Claude Code: session transcripts" \
      "# lower \"cleanupPeriodDays\" in ~/.claude/settings.json (default: 30 days); older sessions drop out of /resume"
  fi
fi

if [[ $QUICK -eq 1 ]]; then
  [[ -z "$CLAUDE_ROOTS" ]] || register_blind "--quick: the temporary files of Claude Code sessions weren't measured"
else
  scan_claude_sessions
  if [[ -s "$SESSIONS_FILE" ]]; then
    out ""
    note "Temporary files of Claude Code sessions:"
    while IFS=$'\t' read -r kb p; do
      printf "  %8s  %s\n" "$(human_bytes $((kb * 1024)))" "$p"
    done < "$SESSIONS_FILE"
    read -r cc_n cc_kb <<< "$(awk '{ s += $1 } END { print NR, s }' "$SESSIONS_FILE")"
    register_opp $((cc_kb * 1024)) "$(picker_risk "$SESSIONS_ACTION")" "" "$(picker_desc "$SESSIONS_ACTION" "$cc_n")" "$SESSIONS_ACTION"
  fi
fi

if [[ $DETAIL -eq 0 ]]; then
  out ""
  note "Run with --detail to see the breakdown and commands per subfolder."
fi

# --- Homebrew ---
section_if "Homebrew" section_homebrew

# --- Docker / OrbStack / Colima ---
section_if "Docker / containers" section_containers

# --- Browsers ---
if [[ $OS == macos ]]; then
  section_browsers_macos
else
  section_browsers_linux
fi

# --- Projects: node_modules, build artifacts and worktrees ---
if [[ $QUICK -eq 0 ]]; then
  section "Projects in \$HOME — node_modules, builds and worktrees"
  run_spun "scanning projects in \$HOME (may take 30s-2min)..." scan_projects
else
  register_blind "--quick: node_modules, builds, worktrees and files >1 GB across \$HOME weren't scanned"
fi
[[ $OS != macos ]] || section_if "Xcode archives" section_archives

# --- Huge stray files in ~ ---
if [[ $QUICK -eq 0 ]]; then
  section "Huge stray files in \$HOME (>1 GB, depth ≤5)"
  run_spun "looking for files >1GB in \$HOME (may take a while)..." big_files_register "$HOME" 1024 5 "$TOP_N" "REVIEW" "Big file"
fi


}  # end of full_report

# =============================================================================
# SUMMARY
# =============================================================================

# Summary items in the order they appear (the number in the menu is index + 1).
# Grouped by risk — SAFE, MODERATE, REVIEW, TWEAK — and by size.
IT_BYTES=() IT_RISK=() IT_PATH=() IT_DESC=() IT_CMD=() IT_DONE=() IT_SHARED=()
SUM_SAFE=0 SUM_MODERATE=0 SUM_REVIEW=0
SMALL_STATS=""   # "risk<TAB>count<TAB>bytes" of the items below MIN_SUMMARY_BYTES

# The rows of every picker
picker_rows() {
  local action
  for action in "${PICKERS[@]}"; do cat "$(picker_file "$action")"; done
}

# Project folders stay selectable even inside another item such as Downloads.
# Its remaining bytes belong to that item. Measure its covered folders together
# so hard links within the parent are deducted only once.
account_project_paths() {
  local projects=() bytes risk path desc cmd project covered kb
  while IFS=$'\t' read -r kb project; do projects+=("$project"); done < <(picker_rows)
  if [[ -z "${projects[0]:-}" ]]; then
    cat "$OPPS_FILE"
    return
  fi
  while IFS=$'\037' read -r bytes risk path desc cmd; do
    if [[ -n "$path" && "$risk" != TWEAK ]]; then
      covered=""
      for project in "${projects[@]}"; do
        [[ "$path" == "$project" || "$path" == "$project"/* ]] && continue 2
        [[ "$project" == "${path%/}/"* ]] && covered+="$project"$'\n'
      done
      if [[ -n "$covered" ]]; then
        kb=$(printf '%s' "$covered" | group_size_kb)
        bytes=$((bytes - kb * 1024))
        [[ $bytes -gt 0 ]] || continue
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$bytes" "$risk" "$path" "$desc" "$cmd"
  done < <(tr '\t' '\037' < "$OPPS_FILE")
}

build_items() {
  local kept g bytes risk path desc cmd
  [[ -s "$OPPS_FILE" ]] || return 0

  # Dedup by path containment: an item inside another registered item is
  # dropped (the ancestor already counts those bytes). Exception: if the descendant
  # covers >=90% of the ancestor, it replaces it — same space with more
  # specific advice (e.g. MobileSync/Backup inside Application Support).
  kept=$(account_project_paths | awk -F'\t' '{print $3 "/\t" $0}' |
    LC_ALL=C sort -t$'\t' -k1,1 -k6,6 | cut -f2- | awk -F'\t' '
    function flush() { if (root_line != "") print root_line }
    BEGIN { root_path = ""; root_line = "" }
    {
      bytes = $1 + 0; path = $3
      if (path == "") { print; next }   # no path: goes straight through
      if (root_path != "" && (path == root_path || index(path, root_path "/") == 1)) {
        if (root_bytes > 0 && bytes >= 0.9 * root_bytes) root_line = $0
        next
      }
      flush()
      root_path = path; root_bytes = bytes; root_line = $0
    }
    END { flush() }
  ')

  read -r SUM_SAFE SUM_MODERATE SUM_REVIEW <<< "$(awk -F'\t' '
    { s[$2] += $1 }
    END { printf "%.0f %.0f %.0f\n", s["SAFE"]+0, s["MODERATE"]+0, s["REVIEW"]+0 }
  ' <<< "$kept")"

  # Biggest first, one line per description (in case the same item gets in
  # twice); the small ones become a statistic, the rest become items. \037 as
  # separator: read would collapse consecutive tabs, and the path may be empty.
  kept=$(sort -t$'\t' -k1,1nr <<< "$kept" | awk -F'\t' '!seen[$4]++')
  SMALL_STATS=$(awk -F'\t' -v min="$MIN_SUMMARY_BYTES" '
    $2 != "TWEAK" && $5 !~ /^# Choose .* in the interactive menu/ && $1 < min { n[$2]++; b[$2] += $1 }
    END { for (r in n) printf "%s\t%d\t%.0f\n", r, n[r], b[r] }
  ' <<< "$kept")
  while IFS=$'\037' read -r g bytes risk path desc cmd; do
    [[ -n "$risk" ]] || continue
    IT_BYTES+=("$bytes"); IT_RISK+=("$risk"); IT_PATH+=("$path")
    IT_DESC+=("$desc"); IT_CMD+=("$cmd"); IT_DONE+=(0); IT_SHARED+=(0)
  done < <(awk -F'\t' -v OFS=$'\037' -v min="$MIN_SUMMARY_BYTES" '
      $2 != "TWEAK" && $5 !~ /^# Choose .* in the interactive menu/ && $1 < min { next }
      { g = ($2 == "SAFE") ? 1 : ($2 == "MODERATE") ? 2 : ($2 == "REVIEW") ? 3 : 4
        print g, $1, $2, $3, $4, $5 }
    ' <<< "$kept" | sort -s -t$'\037' -k1,1n)
}

# An item whose tool doesn't run becomes an instruction that says why, instead
# of a command that fails after the confirmation. Each tool is asked once.
check_item_tools() {
  local i tool problem asked=$'\n' re='^[A-Za-z0-9_][A-Za-z0-9_.+-]*$'
  for ((i = 0; i < ${#IT_CMD[@]}; i++)); do
    item_runnable "$i" || continue
    read -r tool _ <<< "$(cmd_code "${IT_CMD[i]}")"
    [[ "$tool" =~ $re && "$tool" != sudo ]] || continue
    if [[ "$asked" != *$'\n'"$tool"$'\t'* ]]; then
      asked+="$tool"$'\t'"$(tool_problem "$tool")"$'\n'
    fi
    problem=${asked#*$'\n'"$tool"$'\t'}
    problem=${problem%%$'\n'*}
    [[ -z "$problem" ]] || IT_CMD[i]="# $problem. When it works, run: ${IT_CMD[i]}"
  done
}

risk_color() {
  case "$1" in
    SAFE)     printf '%s' "$C_GREEN" ;;
    MODERATE) printf '%s' "$C_YELLOW" ;;
    REVIEW)   printf '%s' "$C_RED" ;;
    *)        printf '%s' "$C_CYAN" ;;
  esac
}

risk_meaning() {
  case "$1" in
    SAFE)     echo "regenerates on its own" ;;
    MODERATE) echo "costs a re-download or rebuild" ;;
    REVIEW)   echo "your call: may contain your data" ;;
    *)        echo "tweaks and extras; not counted in the totals above" ;;
  esac
}

risk_title() {
  case "$1" in
    TWEAK) echo "OTHER ACTIONS" ;;
    *)     echo "$1" ;;
  esac
}

# Disk where the items free space (on macOS, the Data volume of the APFS container)
main_fs_path() {
  if [[ $OS == macos && -d /System/Volumes/Data ]]; then
    echo /System/Volumes/Data
  else
    echo /
  fi
}

# fs_stats <path> → "size_kb used_kb free_kb" (APFS: used = size - free)
fs_stats() {
  df -Pk "$1" 2>/dev/null | awk -v mac="$([[ $OS == macos ]] && echo 1)" '
    NR == 2 { print $2, (mac ? $2 - $4 : $3), $4 }'
}

avail_kb() {
  df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }'
}

# $HOME on a disk separate from the main one (dedicated /home): each item frees
# space on its own disk, and it can't all be added up into one "free after"
home_on_other_disk() {
  [[ $OS == linux ]] && ! same_fs "$HOME" /
}

# free_delta <label> <free_kb before> <path> — how much the disk gained
free_delta() {
  local after delta change
  after=$(avail_kb "$3")
  if ! [[ "$after" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]]; then
    printf '  Free space change (%s): unavailable\n' "$1"
    return
  fi
  delta=$(( (after - $2) * 1024 ))
  if [[ $delta -gt 0 ]]; then
    change="+$(human_bytes "$delta")"
  elif [[ $delta -lt 0 ]]; then
    change="-$(human_bytes "$((-delta))")"
  else
    change="no change"
  fi
  printf '  %sFree now (%s): %s (%s)%s\n' "$C_BOLD" "$1" "$(human_bytes "$((after * 1024))")" "$change" "$C_RESET"
}

# How much of these files (separated by NUL) is in blocks that some other file
# also uses. No command of macOS says it, but the system can: this is
# getattrlist(2) with ATTR_CMNEXT_PRIVATESIZE, through the perl it comes with.
# Two clones that go together count as shared: the estimate errs on the low side.
apfs_shared_kb() {
  [[ -x /usr/bin/perl ]] || { echo 0; return; }
  # shellcheck disable=SC2016  # perl variables
  /usr/bin/perl -0 -ne '
    chomp; my @st = lstat or next;
    my $used = $st[12] * 512;
    # struct attrlist: 5 groups, only forkattr set; the answer is a length and an off_t
    my ($ask, $answer) = (pack("SSL5", 5, 0, 0, 0, 0, 0, 0x8), "\0" x 16);
    syscall(220, $_, $ask, $answer, 16, 0x21) == 0 or next;
    my $own = unpack("q", substr($answer, 4, 8));
    $shared += $used - $own if $own >= 0 && $own < $used;
    END { printf "%d\n", $shared / 1024 }' 2>/dev/null
}

# shared_kb <folder>... — how much of these folders may stay on disk after they
# are deleted, because something else uses the same data: hard links, clones and,
# on Btrfs, snapshots (mise and pnpm install from their cache this way).
# Btrfs compression can't be measured without root.
shared_kb() {
  local links clones=0 btrfs
  # "file links blocks": it stays when it has more links than the ones in here
  links=$(
    if [[ $OS == macos ]]; then find "$@" -type f -links +1 -exec stat -f '%d:%i %l %b' {} + 2>/dev/null
    else find "$@" -type f -links +1 -printf '%D:%i %n %b\n' 2>/dev/null; fi \
      | awk '{ here[$1]++; links[$1] = $2; blocks[$1] = $3 }
             END { for (f in here) if (links[f] > here[f]) s += blocks[f]; printf "%.0f\n", s / 2 }')
  [[ $OS == macos ]] && clones=$(find "$@" -type f -links 1 -print0 2>/dev/null | apfs_shared_kb)
  if [[ $OS == linux && "$(stat -f -c %T "$1" 2>/dev/null)" == btrfs ]] \
     && btrfs=$(btrfs_bin); then
    # Columns: total, exclusive, shared within the set, name
    clones=$("$btrfs" filesystem du -s --raw "$@" 2>/dev/null \
      | awk '$1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ { s += $1 - $2 } END { printf "%.0f\n", s / 1024 }')
  fi
  echo $(( ${links:-0} + ${clones:-0} ))
}

# Measures the shared part of an item the user chose (too slow for the whole scan)
measure_shared() {
  local i="$1" path="${IT_PATH[$1]}" kb
  IT_SHARED[i]=0
  [[ ${IT_BYTES[i]} -gt 0 && "${IT_RISK[i]}" != TWEAK && "$path" != *'*'* && -d "$path" ]] || return 0
  is_upper_bound "${IT_CMD[i]}" && return 0
  kb=$(run_spun "checking what $(tilde "$path") shares with other files..." shared_kb "$path")
  [[ "${kb:-0}" =~ ^[0-9]+$ && ${kb:-0} -ge $MIN_LIST_KB ]] || return 0
  IT_SHARED[i]=$((kb * 1024 < IT_BYTES[i] ? kb * 1024 : IT_BYTES[i]))
}

# Command that lists the snapshots of a filesystem type (nothing if it has none)
snapshots_cmd() {
  case "$1" in
    btrfs)
      if command -v snapper >/dev/null 2>&1; then echo "sudo snapper list"
      else echo "sudo btrfs subvolume list -s /"; fi ;;
    zfs) echo "zfs list -t snapshot" ;;
  esac
}

# Where an item frees space, or nothing when that isn't known. The items without
# a path got their size from a tool, which also knows the folder.
item_place() {
  local path="${IT_PATH[$1]}"
  if [[ -z "$path" ]]; then
    case "$(cmd_code "${IT_CMD[$1]}")" in
      "docker "*)          path=$(as_home_owner docker info -f '{{.DockerRootDir}}' 2>/dev/null) ;;
      "podman "*)          path=$(as_home_owner podman info -f '{{.Store.GraphRoot}}' 2>/dev/null) ;;
      "sudo paccache "*)   path=$(pacman-conf CacheDir 2>/dev/null | head -n 1) ;;
      "sudo journalctl "*) path=/var/log/journal ;;
      "sudo apt"*)         path=/usr ;;
    esac
  fi
  path=${path%%\**}
  [[ -n "$path" && -e "$path" ]] && printf '%s\n' "$path"
  return 0
}

# Which snapper config keeps snapshots of a folder: "config<TAB>what it keeps",
# "-" when none does and "?" when it can't tell. A snapshot has a single Btrfs
# subvolume, each with its own device number: one of / has nothing of a /home
# that is another subvolume.
snapshots_of() {
  local configs config dir dev kept
  configs=$([[ -n "$1" && "$(stat -f -c %T "$1" 2>/dev/null)" == btrfs ]] && snapper_configs)
  if [[ -z "$configs" ]] || ! dev=$(stat -L -c %d "$1" 2>/dev/null); then echo "?"; return 0; fi
  while IFS=$'\t' read -r config dir; do
    kept=$(stat -L -c %d "$dir" 2>/dev/null) || { echo "?"; return 0; }
    [[ "$kept" == "$dev" ]] && { printf '%s\t%s\n' "$config" "$dir"; return 0; }
  done <<< "$configs"
  echo "-"
}

# How to get back what snapper's snapshots hold of the places that were cleaned
# (see report_gain). Fails when they have none of it.
snapper_held_hint() {
  local config dir bytes nums limit found=1
  while IFS=$'\t' read -r config dir bytes; do
    [[ -n "$config" ]] || continue
    nums=$(snapper_list "$config" | free_snapshots)   # only root gets an answer
    [[ "$nums" != none ]] || continue
    found=0
    note "    snapper keeps snapshots of $dir, where $(human_bytes "$bytes") of this was. They hold every file"
    note "    older than them: that space only comes back when all of those go, the latest too."
    note "    To get it back, finish cleaning and then trade them for a new one. You keep a way back"
    note "    to the system of today, and lose the way back to the system of those days:"
    [[ -n "$nums" ]] || out "      ${C_BOLD}sudo snapper -c $config list${C_RESET}   ${C_DIM}# the numbers, all but 0${C_RESET}"
    out "      ${C_BOLD}$(snapshot_swap_cmd "$config" "${nums:-<numbers>}")${C_RESET}"
    limit=$(awk -F'"' '$1 == "NUMBER_CLEANUP=" { on = $2 } $1 == "NUMBER_LIMIT=" { n = $2 }
                       END { if (on == "yes" && n ~ /^[0-9]+$/) print n }' "/etc/snapper/configs/$config" 2>/dev/null)
    [[ -n "$limit" ]] && note "    Or wait: snapper deletes the old ones as new ones come, and keeps the last $limit."
  done < <(awk -F'\t' 'NF == 4 { b[$3 FS $4] += $1 } END { for (k in b) printf "%s\t%.0f\n", k, b[k] }' <<< "$1")
  return $found
}

# What may be holding the space of files that were already deleted.
# space_held_hint <path> <cleaned, as in report_gain>
space_held_hint() {
  local fs="" list="" compressed=0
  if [[ $OS == macos ]]; then
    if [[ "$(tmutil listlocalsnapshots / 2>/dev/null)" == *com.apple.TimeMachine* ]]; then
      note "    Local Time Machine snapshots may still hold it; macOS deletes them on its own."
      note "    To see them: tmutil listlocalsnapshots /"
      return 0
    fi
  else
    # not df -T: it doesn't know the type of a Btrfs subvolume without its own mount
    fs=$(stat -f -c %T "$1" 2>/dev/null)
    [[ "$(findmnt -no OPTIONS -T "$1" 2>/dev/null)" == *compress* ]] && compressed=1
  fi
  list=$(snapshots_cmd "$fs")
  if [[ "$fs" == btrfs ]] && snapper_held_hint "$2"; then
    :
  elif [[ "$fs" == btrfs && -n "$2" && "$2" != *$'\t?'* ]]; then
    note "    It isn't snapper: it has no snapshot of the folders that were cleaned."
    if [[ $compressed -eq 1 ]]; then
      note "    This disk compresses files: a folder looks bigger than the space it takes, so this may"
      note "    be all there was to get back."
      compressed=0
    fi
    note "    Or a program still has the deleted files open, until you restart it. To see the big ones:"
    out "      ${C_BOLD}${DELETED_OPEN_CMD}${C_RESET}"
  elif [[ -n "$list" ]]; then
    note "    Snapshots ($fs) may still hold it: the space only comes back when they go too."
    note "    To see them: $list"
    note "    They are your restore points: delete only the ones you won't go back to."
  else
    note "    Part of it may be shared with other folders, on another disk or open in a program,"
    note "    or the command found less to delete than the size of the folder suggests."
  fi
  [[ $compressed -eq 1 ]] && note "    This disk also compresses files: a folder looks bigger than the space it takes."
  return 0
}

# Shows how much each disk gained and says so when it is far from expected.
# cleaned has a line per folder: "bytes<TAB>shared bytes<TAB>answer of snapshots_of".
# report_gain <expected bytes> <cleaned> <label> <free_kb before> <path> [<label> <before> <path>]...
report_gain() {
  local expected="$1" cleaned="$2" tries=0 gain after i shared hint
  shift 2
  local disks=("$@")
  while :; do
    gain=0
    for ((i = 0; i < ${#disks[@]}; i += 3)); do
      # Btrfs only returns the space of deleted files at its next commit (up to 30 s)
      if [[ $tries -eq 0 ]]; then
        if [[ $OS == linux ]]; then sync -f "${disks[i+2]}" 2>/dev/null; else sync 2>/dev/null; fi
      fi
      after=$(avail_kb "${disks[i+2]}")
      [[ "$after" =~ ^[0-9]+$ && "${disks[i+1]}" =~ ^[0-9]+$ ]] || continue
      gain=$((gain + (after - disks[i+1]) * 1024))
    done
    # Small cleanups get lost in what other programs write meanwhile
    [[ $expected -ge $MIN_SUMMARY_BYTES && $gain -lt $((expected * 8 / 10)) && $tries -lt 10 ]] || break
    [[ $tries -eq 0 ]] && note "  Waiting for the disk to give the space back..."
    sleep 1
    tries=$((tries + 1))
  done
  for ((i = 0; i < ${#disks[@]}; i += 3)); do
    free_delta "${disks[i]}" "${disks[i+1]}" "${disks[i+2]}"
  done
  if [[ $expected -ge $MIN_SUMMARY_BYTES && $gain -lt $((expected * 8 / 10)) ]]; then
    printf '  %s⚠ Expected ~%s, but the disk gained %s.%s\n' "$C_YELLOW" "$(human_bytes "$expected")" \
      "$(if [[ $gain -gt 0 ]]; then echo "only $(human_bytes "$gain")"; else echo nothing; fi)" "$C_RESET"
    space_held_hint "${disks[2]}" "$cleaned"
    return 0
  fi
  # The gain is the expected one, but without what snapshots were known to share
  shared=$(awk -F'\t' 'NF == 4 { s += $2 } END { printf "%.0f\n", s }' <<< "$cleaned")
  if [[ $shared -ge $MIN_SUMMARY_BYTES ]] && hint=$(snapper_held_hint "$cleaned"); then
    printf '  %s⚠ %s is shared and may still be on the disk.%s\n' "$C_YELLOW" "$(human_bytes "$shared")" "$C_RESET"
    printf '%s\n' "$hint"
  fi
  return 0
}

# disk_line <path> <label>
disk_line() {
  local size used avail pct denom
  read -r size used avail <<< "$(fs_stats "$1")"
  [[ "${size:-0}" -gt 0 ]] || return 0
  denom=$(( used + avail > 0 ? used + avail : 1 ))
  pct=$(( (used * 100 + denom - 1) / denom ))
  printf '  %s%s: %s of %s used (%d%%) — %s free%s\n' "$C_BOLD" "$2" \
    "$(human_bytes $((used * 1024)))" "$(human_bytes $((size * 1024)))" "$pct" \
    "$(human_bytes $((avail * 1024)))" "$C_RESET"
}

# Executable part of a suggested command (without the trailing comment)
CMD_SEP='  # '
cmd_code() {
  [[ "${1:0:1}" == "#" ]] && return 0
  printf '%s\n' "${1%%"$CMD_SEP"*}"
}

# The command's trailing comment — or the whole command, when it is just an instruction
cmd_note() {
  local c="$1"
  if [[ "${c:0:1}" == "#" ]]; then
    c="${c#\#}"
    printf '%s\n' "${c# }"
  elif [[ "$c" == *"$CMD_SEP"* ]]; then
    printf '%s\n' "${c#*"$CMD_SEP"}"
  fi
}

# Can the menu run this item? Not when the command is just an instruction, has
# a blank to fill in (<project>, <id>) or the path has a character that would
# turn into code inside the quotes.
item_runnable() {
  local code re='<[^<> ]+>'
  code=$(cmd_code "${IT_CMD[$1]}")
  [[ -n "$code" ]] || return 1
  [[ "$code" =~ $re ]] && return 1
  # shellcheck disable=SC2016  # literal $( and backtick: command substitution
  [[ "$code" == *'$('* || "$code" == *'`'* ]] && return 1
  [[ -z "${IT_PATH[$1]}" ]] || shell_safe "${IT_PATH[$1]}"
}

# pnpm decides what to prune and may share blocks with projects: the size of
# the store is the most it can free, not an estimate. The size of a snapshot
# doesn't discount compression.
is_upper_bound() {
  [[ "$1" == *"pnpm store prune"* || "$1" == "sudo snapper -c "*" delete "* ]]
}

# frees_text <bytes> <1 = upper bound>
frees_text() {
  if [[ $1 -le 0 ]]; then printf 'frees almost nothing'
  elif [[ $2 -eq 1 ]]; then printf 'frees up to %s' "$(human_bytes "$1")"
  else printf 'frees ~%s' "$(human_bytes "$1")"; fi
}

# Numbered list, by risk group. $1 = 1 shows each item's command
# (without the menu, it's the only way to get to it).
print_items() {
  local show_cmds="$1" risk i n=${#IT_DESC[@]} any small_n small_b total
  for risk in SAFE MODERATE REVIEW TWEAK; do
    any=0
    for ((i = 0; i < n; i++)); do [[ "${IT_RISK[$i]}" == "$risk" ]] && any=1 && break; done
    small_n=0 small_b=0
    read -r small_n small_b <<< "$(awk -F'\t' -v r="$risk" '$1 == r { print $2, $3 }' <<< "$SMALL_STATS")"
    [[ $any -eq 1 || ${small_n:-0} -gt 0 ]] || continue

    total=""
    case "$risk" in
      SAFE)     total=$SUM_SAFE ;;
      MODERATE) total=$SUM_MODERATE ;;
      REVIEW)   total=$SUM_REVIEW ;;
    esac
    out ""
    printf '  %s%s%s%s %s— %s%s' "$C_BOLD" "$(risk_color "$risk")" "$(risk_title "$risk")" "$C_RESET" \
      "$C_DIM" "$(risk_meaning "$risk")" "$C_RESET"
    [[ -n "$total" ]] && printf ' %s(%s in total)%s' "$C_DIM" "$(human_bytes "$total")" "$C_RESET"
    printf '\n'

    for ((i = 0; i < n; i++)); do
      [[ "${IT_RISK[$i]}" == "$risk" ]] || continue
      local size=""
      [[ ${IT_BYTES[$i]} -gt 0 ]] && size=$(human_bytes "${IT_BYTES[$i]}")
      printf '   %s%3d.%s %9s  %s' "$C_BOLD" $((i + 1)) "$C_RESET" "$size" "${IT_DESC[$i]}"
      if [[ ${IT_DONE[$i]} -eq 1 ]]; then
        printf '  %s✓ done%s' "$C_GREEN" "$C_RESET"
      elif [[ $show_cmds -eq 0 ]] && is_project_action "${IT_CMD[$i]}"; then
        printf '  %s(choose folders)%s' "$C_DIM" "$C_RESET"
      elif [[ $show_cmds -eq 0 ]] && ! item_runnable "$i"; then
        printf '  %s(manual)%s' "$C_DIM" "$C_RESET"
      elif is_upper_bound "${IT_CMD[$i]}"; then
        printf '  %s(at most)%s' "$C_DIM" "$C_RESET"
      fi
      printf '\n'
      [[ $show_cmds -eq 1 ]] && printf '                 %s↳ %s%s\n' "$C_DIM" "${IT_CMD[$i]}" "$C_RESET"
    done
    [[ ${small_n:-0} -gt 0 ]] && printf '                 %s+%d item(s) smaller than %s (%s)%s\n' \
      "$C_DIM" "$small_n" "$(human_bytes "$MIN_SUMMARY_BYTES")" "$(human_bytes "$small_b")" "$C_RESET"
  done
  return 0
}

print_summary() {
  local show_cmds="$1" main same_fs=1 line
  main=$(main_fs_path)

  section "Summary"
  if [[ $PROJECTS_ONLY -eq 1 ]]; then
    main="$PROJECT_ROOT"
    disk_line "$main" "Disk for $(tilde "$main")"
    [[ $OS == macos ]] && same_fs=0  # the scan may include mounted volumes
  elif [[ $OS == macos ]]; then
    disk_line "$main" "Disk (APFS container)"
  else
    disk_line / "Disk (/)"
    if home_on_other_disk; then
      disk_line "$HOME" "\$HOME ($(df -P "$HOME" 2>/dev/null | awk 'NR==2 {print $NF}'))"
      same_fs=0
    fi
  fi
  out ""

  if [[ $((SUM_SAFE + SUM_MODERATE + SUM_REVIEW)) -eq 0 ]]; then
    out "  ${C_GREEN}Nothing worth cleaning.${C_RESET}"
  else
    local acc risk sum label
    acc=$(avail_kb "$main")
    acc=$(( ${acc:-0} * 1024 ))
    if [[ $same_fs -eq 1 ]]; then
      printf '  %-16s %10s %14s\n' "You can free" "frees" "free after"
    else
      printf '  %s\n' "You can free"
    fi
    for risk in SAFE MODERATE REVIEW; do
      case "$risk" in
        SAFE)     sum=$SUM_SAFE;     label="  SAFE" ;;
        MODERATE) sum=$SUM_MODERATE; label="+ MODERATE" ;;
        REVIEW)   sum=$SUM_REVIEW;   label="+ REVIEW" ;;
      esac
      acc=$((acc + sum))
      printf '  %s%-16s%s %10s' "$(risk_color "$risk")" "$label" "$C_RESET" \
        "$( [[ $sum -gt 0 ]] && human_bytes "$sum" || echo "-")"
      [[ $same_fs -eq 1 ]] && printf ' %14s' "$(human_bytes "$acc")"
      printf '   %s%s%s\n' "$C_DIM" "$(risk_meaning "$risk")" "$C_RESET"
    done
    note "  (estimates: overlapping items count once)"
  fi

  if [[ -n "${IT_DESC[0]:-}" ]]; then
    section "What can be cleaned"
    print_items "$show_cmds" | sed '1{/^$/d;}'
  fi

  if [[ -s "$BLIND_FILE" ]]; then
    out ""
    out "  ${C_YELLOW}Not counted:${C_RESET}"
    while IFS= read -r line; do
      printf '    · %s\n' "$line"
    done < <(awk '!seen[$0]++' "$BLIND_FILE")
  fi
  return 0
}

# Full report + summary, without colors, in a markdown file
write_report() {
  {
    echo "# hogspot report — $GENERATED_AT"
    echo ""
    echo '```'
    { print_header; cat "$FULL_OUT"; print_summary 1; } | sed -E $'s/\x1b\\[[0-9;]*m//g'
    echo '```'
  } > "$1"
}

# =============================================================================
# MENU
# =============================================================================

# "1 3 5-7" or "1,3" → unique indexes (base 0); fails if anything is invalid
parse_selection() {
  local tok a b k n="$2" tokens=() seen=()
  read -r -a tokens <<< "${1//,/ }"
  [[ -n "${tokens[0]:-}" ]] || return 1
  for tok in "${tokens[@]}"; do
    [[ "$tok" =~ ^0*([1-9][0-9]*)(-0*([1-9][0-9]*))?$ ]] || return 1
    a=${BASH_REMATCH[1]}
    b=${BASH_REMATCH[3]:-$a}
    # Reject oversized numbers before shell arithmetic can wrap them.
    [[ ${#a} -le ${#n} && ${#b} -le ${#n} ]] || return 1
    [[ $a -le $b && $b -le $n ]] || return 1
    for ((k = a; k <= b; k++)); do
      [[ -n "${seen[k]:-}" ]] && continue
      seen[k]=1
      echo $((k - 1))
    done
  done
}

# confirm <question> [word] — without a word accepts y/yes; with one, only that word
confirm() {
  local ans
  if [[ -n "${2:-}" ]]; then
    printf '  %s Type %s%s%s to confirm: ' "$1" "$C_BOLD" "$2" "$C_RESET"
    read -r ans || return 1
    [[ "$ans" == "$2" ]]
  else
    printf '  %s [y/N] ' "$1"
    read -r ans || return 1
    case "$ans" in y|Y|yes|Yes|YES) return 0 ;; esac
    return 1
  fi
}

# confirm_default <question> — Enter means yes. Only for questions where yes
# is the choice that loses nothing.
confirm_default() {
  local ans
  printf '  %s [Y/n] ' "$1"
  read -r ans || return 0
  case "$ans" in n|N|no|No|NO) return 1 ;; esac
  return 0
}

# Biggest items inside a directory (for an item's details)
inner_top() {
  du -sk "$1"/* "$1"/.[!.]* 2>/dev/null | sort -rn | head -5
}

# show_item <index> <1 = look inside the folder>
show_item() {
  local i="$1" code note path="${IT_PATH[$1]}" size="" kb p
  [[ ${IT_BYTES[$i]} -gt 0 ]] && size=$(human_bytes "${IT_BYTES[$i]}")
  [[ -n "$size" ]] && is_upper_bound "${IT_CMD[$i]}" && size="up to $size"
  code=$(cmd_code "${IT_CMD[$i]}")
  note=$(cmd_note "${IT_CMD[$i]}")
  out ""
  printf '  %s%d. %s%s  %s%s%s%s  %s\n' "$C_BOLD" $((i + 1)) "${IT_DESC[$i]}" "$C_RESET" \
    "$C_BOLD" "$(risk_color "${IT_RISK[$i]}")" "$(risk_title "${IT_RISK[$i]}")" "$C_RESET" "$size"
  printf '     %s%s%s\n' "$C_DIM" "$(risk_meaning "${IT_RISK[$i]}")" "$C_RESET"
  [[ -n "$path" ]] && printf '     where:    %s\n' "$(tilde "$path")"
  [[ ${IT_SHARED[$i]} -gt 0 ]] && \
    printf '     shared:   %s is also used by other files and may stay on disk\n' "$(human_bytes "${IT_SHARED[$i]}")"
  if item_runnable "$i"; then
    printf '     command:  %s%s%s\n' "$C_BOLD" "$code" "$C_RESET"
    [[ -n "$note" ]] && printf '     note:     %s\n' "$note"
  else
    [[ -n "$code" ]] && printf '     command:  %s\n' "$code"
    [[ -n "$note" ]] && printf '     how:      %s\n' "$note"
    printf '     %s(manual: hogspot does not run this one — follow the instruction above)%s\n' "$C_DIM" "$C_RESET"
  fi
  if [[ "$2" == 1 && -n "$path" && "$path" != *'*'* && -d "$path" && -r "$path" ]]; then
    local inner
    inner=$(run_spun "looking inside $(tilde "$path")..." inner_top "$path")
    if [[ -n "$inner" ]]; then
      printf '     biggest inside:\n'
      while IFS=$'\t' read -r kb p; do
        [[ -n "$kb" ]] && printf '     %9s  %s%s%s\n' "$(human_bytes $((kb * 1024)))" "$C_DIM" "$(basename "$p")" "$C_RESET"
      done <<< "$inner"
    fi
  fi
  return 0
}

# Runs the (already confirmed) items by index and shows how much the disk gained
run_items() {
  local i code rc main label="disk" expected=0 disks=() wt problem repo="" branch="" commit="" docker=0 cleaned="" kept
  main=$(main_fs_path)
  if [[ $PROJECTS_ONLY -eq 1 ]]; then
    main="$PROJECT_ROOT"; label=$(tilde "$main")
  elif [[ $OS == linux ]]; then
    label="/"
    home_on_other_disk && disks=("\$HOME" "$(avail_kb "$HOME")" "$HOME")
  fi
  disks=("$label" "$(avail_kb "$main")" "$main" ${disks[@]+"${disks[@]}"})
  for i in "$@"; do
    code=$(cmd_code "${IT_CMD[$i]}")
    out ""
    wt=""
    if [[ "${IT_DESC[i]}" == "Temporary: "* ]]; then
      # A program may have started to use it since the scan
      load_open_files
      problem=$(temp_problem "${IT_PATH[i]}")
      if [[ -n "$problem" ]]; then
        printf '  %s⚠ %s was kept. %s.%s\n' "$C_YELLOW" "${IT_PATH[i]}" "$problem" "$C_RESET"
        continue
      fi
    fi
    if [[ "$code" == "git -C "*" worktree remove "* ]]; then
      # Things may have changed since the scan
      wt="${IT_PATH[i]}"
      load_open_files
      problem=$(worktree_problem "$wt")
      if [[ -n "$problem" ]]; then
        printf '  %s⚠ %s was kept. %s.%s\n' "$C_YELLOW" "$(tilde "$wt")" "$problem" "$C_RESET"
        continue
      fi
      repo=$(worktree_main "$wt")
      branch=$(wt_git "$wt" symbolic-ref -q HEAD)
      commit=$(wt_git "$wt" rev-parse HEAD)
    fi
    printf '  %s$ %s%s\n' "$C_BOLD" "$code" "$C_RESET"
    kept="?"   # asked before: the folder may be gone afterwards
    [[ $OS == linux ]] && kept=$(snapshots_of "$(item_place "$i")")
    if [[ "$code" == sudo\ * ]]; then bash -c "$code"; else as_home_owner bash -c "$code"; fi
    rc=$?
    if [[ $rc -eq 0 ]]; then
      # Tweaks free space later, and an upper bound promises nothing,
      # and on macOS Docker frees space inside its own disk image
      [[ "$code" == docker\ * ]] && docker=1
      if [[ "${IT_RISK[i]}" != TWEAK && ! ( $OS == macos && "$code" == docker\ * ) ]] && ! is_upper_bound "${IT_CMD[i]}"; then
        expected=$((expected + IT_BYTES[i] - IT_SHARED[i]))
        cleaned+="${IT_BYTES[i]}"$'\t'"${IT_SHARED[i]}"$'\t'"$kept"$'\n'
      fi
      set_item_bytes "$i" 0
      IT_DONE[i]=1
      printf '  %s✓ %s%s\n' "$C_GREEN" "${IT_DESC[$i]}" "$C_RESET"
      if [[ -n "$wt" && -n "$branch" ]]; then
        if [[ "$(wt_git "$repo" rev-parse -q --verify "$branch")" == "$commit" ]]; then
          note "    The branch ${branch#refs/heads/} is still at ${commit:0:9}."
        else
          printf '  %s⚠ The branch %s is not at %s anymore. To bring it back: git branch <name> %s%s\n' \
            "$C_YELLOW" "${branch#refs/heads/}" "${commit:0:9}" "$commit" "$C_RESET"
        fi
      fi
    else
      printf '  %s✗ %s — exited with code %d%s\n' "$C_RED" "${IT_DESC[$i]}" "$rc" "$C_RESET"
    fi
  done
  out ""
  report_gain "$expected" "$cleaned" "${disks[@]}"
  if [[ $docker -eq 1 ]]; then
    [[ $OS != macos ]] || note "  Docker keeps its data in a disk image, which may take a while to shrink and give the space back."
    refresh_docker_items
  fi
  refresh_project_items
  return 0
}

# The caller uses a subshell to pin the original parent before removing a
# literal directory entry. Reject symlink swaps and recheck build markers.
enter_project_parent() {
  local path="$1" action="$2" parent="${1%/*}" root="${PROJECT_ROOT%/}" leaf="${1##*/}" expected
  if [[ "$action" == "$SESSIONS_ACTION" ]]; then
    is_claude_session "$path" && cd -P -- "$parent" && [[ "$PWD" == "$parent" && -d "$leaf" && ! -L "$leaf" ]]
    return
  fi
  [[ "$path" == "$root/"* ]] || return 1
  cd -P -- "${parent:-/}" || return 1
  expected="${PROJECT_PHYSICAL_ROOT%/}${parent#"$root"}"
  [[ "$PWD" == "${expected:-/}" ]] || return 1
  [[ -e "$leaf" && ! -L "$leaf" ]] || return 1
  if [[ "$action" == "$NATIVE_ACTION" ]]; then
    [[ "${PWD##*/}" == build || "${PWD##*/}" == builds ]] && native_project "${PWD%/*}"
    return
  fi
  [[ -d "$leaf" ]] || return 1
  if [[ "$action" == "$DERIVED_ACTION" ]]; then
    is_derived_data "$leaf"
  elif [[ "$action" == "$NODE_MODULES_ACTION" ]]; then
    [[ "$leaf" == node_modules ]]
  else
    case "$leaf" in
      .next|.nuxt|.svelte-kit|.turbo|.parcel-cache) return 0 ;;
      target) [[ -f Cargo.toml || -f pom.xml ]] ;;
      *) return 1 ;;
    esac
  fi
}

# Small files of a build whose content is nowhere in the repository, separated
# by NUL: a probe script, a saved game, notes. Known build output is skipped.
# When git can't tell, every one of them counts.
small_unsaved() {
  local dir="${1%/*}" files=() file states state i=0
  while IFS= read -r -d '' file; do
    # git reads one path per line
    if [[ "$file" == *$'\n'* ]]; then printf '%s\0' "$file"; else files+=("$file"); fi
  done < <(find "$1" \( -name .git -o -name .godot -o -name .gradle -o -name node_modules -o -name __pycache__ \
      -o -name DerivedData -o -name '*.noindex' -o -name SDKExplicitPrecompiledModules -o -name intermediates \
      -o -name '*.app' -o -name '*.xcarchive' -o -name '*.framework' -o -name '*.xcframework' -o -name '*.dSYM' \
      -o -name '*.o' -o -name '*.d' -o -name '*.class' -o -name '*.dex' -o -name '*.pcm' \) -prune -o \
      -type f -size +0 -size -2049 -print0 2>/dev/null)
  [[ -n "${files[0]:-}" ]] || return 0
  # Absolute paths: git resolves the relative ones from the root of the repository
  states=$(printf '%s\n' "${files[@]}" \
    | as_home_owner git -C "$dir/" hash-object --no-filters --stdin-paths 2>/dev/null \
    | as_home_owner env GIT_NO_LAZY_FETCH=1 git -C "$dir/" cat-file --batch-check='%(objecttype)' 2>/dev/null)
  if [[ $(grep -c . <<< "$states") -ne ${#files[@]} ]]; then
    printf '%s\0' "${files[@]}"
    return 0
  fi
  while IFS= read -r state; do
    [[ "$state" == blob ]] || printf '%s\0' "${files[i]}"
    i=$((i + 1))
  done <<< "$states"
}

# Copies the small unsaved files of the builds to kept/, next to them, and
# compares each copy. When anything goes wrong it undoes the copies and fails.
# keep_small_files <build>...
keep_small_files() {
  local build dest file target made=() n=0 failed=""
  for build in "$@"; do
    dest="${build%/*}/kept"
    if [[ -L "$dest" || -e "$dest/${build##*/}" || -L "$dest/${build##*/}" ]]; then
      printf '  %s✗ %s already exists.%s\n' "$C_RED" "$(tilde "$dest/${build##*/}")" "$C_RESET"
      return 1
    fi
  done
  for build in "$@"; do
    dest="${build%/*}/kept/${build##*/}"
    while IFS= read -r -d '' file; do
      target="$dest${file#"$build"}"
      [[ "${made[${#made[@]}-1]:-}" == "$dest" ]] || made+=("$dest")
      if ! as_home_owner mkdir -p -- "${target%/*}" || ! as_home_owner cp -p -- "$file" "$target" ||
         ! cmp -s -- "$file" "$target"; then
        failed="$file"
        break 2
      fi
      n=$((n + 1))
    done < <(small_unsaved "$build")
  done
  if [[ -n "$failed" ]]; then
    printf '  %s✗ Could not copy %s%s\n' "$C_RED" "$(tilde "$failed")" "$C_RESET"
    as_home_owner rm -rf -- "${made[@]}"
    return 1
  fi
  [[ $n -gt 0 ]] || return 0
  printf '  %s✓ Kept %d small file(s) in %s%s\n' "$C_GREEN" "$n" "$(tilde "${made[0]%/*}")" "$C_RESET"
  if as_home_owner git -C "${made[0]%/*}" check-ignore -q . 2>/dev/null; then
    note "    git ignores that folder. Move out of it what you want in the repository."
  fi
}

# Lists the files that running programs have open, once for all the folders to
# check. OPEN_KNOWN stays 0 when lsof is missing or fails: then nobody knows,
# which is not the same as "nothing is open".
OPEN_KNOWN=0
load_open_files() {
  local args=(-nP -w -Fn) line list backslash=$'\\'
  OPEN_KNOWN=0
  : > "$OPEN_FILE"
  command -v lsof >/dev/null 2>&1 || return 0
  [[ $EUID -eq 0 ]] || args+=(-u "$EUID")
  list=$(lsof "${args[@]}" 2>/dev/null) || return 0
  list=$(printf '%s\n' "$list" | sed -n 's|^n/|/|p')
  # lsof writes what the locale can't print as \xNN, and a backslash as \\
  { printf '%s\n' "$list" | grep -vF "$backslash"
    printf '%s\n' "$list" | grep -F "$backslash" | while IFS= read -r line; do printf '%b\n' "$line"; done
  } | grep '^/' > "$OPEN_FILE"
  [[ -s "$OPEN_FILE" ]] && OPEN_KNOWN=1
  return 0
}

# Does a running program have this folder, or something in it, open?
folder_in_use() {
  local parent
  parent=$(CDPATH='' cd -P -- "${1%/*}/" 2>/dev/null && printf '%s' "$PWD") || return 1
  # The macOS disk usually ignores case, and the path may have been typed
  DIR="${parent%/}/${1##*/}" awk -v nocase="$([[ $OS == macos ]] && echo 1)" '
    BEGIN { dir = ENVIRON["DIR"]; if (nocase) dir = tolower(dir) }
    { file = nocase ? tolower($0) : $0
      if (file == dir || index(file, dir "/") == 1) { found = 1; exit } }
    END { exit !found }' "$OPEN_FILE"
}

# Why git says this folder isn't disposable (nothing when it is)
git_problem() {
  local parent="${1%/*}" dir tracked
  dir=$(CDPATH='' cd -P -- "$parent/" 2>/dev/null && printf '%s' "$PWD") || return 0
  while [[ -n "$dir" && ! -e "$dir/.git" ]]; do dir=${dir%/*}; done
  [[ -n "$dir" || -e /.git ]] || return 0   # not in a repository
  if ! command -v git >/dev/null 2>&1 ||
     ! tracked=$(as_home_owner git --literal-pathspecs -C "$parent/" ls-files -- "${1##*/}" 2>/dev/null | sed -n 1p); then
    echo "couldn't ask git whether it holds tracked files"
  elif [[ -n "$tracked" ]]; then
    echo "holds files tracked by git"
  fi
}

# check_folder <path> <action> — can this folder of a picker be deleted now?
# Fails with the reason in PROBLEM. Call load_open_files first.
PROBLEM=""
check_folder() {
  PROBLEM=""
  if ! (enter_project_parent "$1" "$2"); then PROBLEM="moved or changed since the scan"
  elif folder_in_use "$1"; then PROBLEM="in use by a running program"
  else PROBLEM=$(git_problem "$1"); fi
  if [[ -z "$PROBLEM" && "$2" == "$NATIVE_ACTION" && -n "$(find "$1" -name .git -prune -print 2>/dev/null | sed -n 1p)" ]]; then
    PROBLEM="holds a git repository"
  fi
  [[ -n "$PROBLEM" || "$2" != "$SESSIONS_ACTION" ]] || PROBLEM=$(session_problem "$1")
  [[ -z "$PROBLEM" ]]
}

remove_project_folder() (
  enter_project_parent "$1" "$2" || return 1
  if [[ $EUID -eq 0 && -n "${SUDO_USER:-}" ]]; then
    sudo -u "$SUDO_USER" rm -rf -- "${1##*/}"
  else
    rm -rf -- "${1##*/}"
  fi
)

# Use the nearest lockfile, including a workspace lock above a package.
restore_hint() {
  local dir="$1" boundary="$2" lock install locks cmd
  while [[ -n "$dir" ]]; do
    locks="" cmd=""
    for lock in npm-shrinkwrap.json package-lock.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb; do
      [[ -f "$dir/$lock" ]] || continue
      locks="${locks:+$locks, }$lock"
      case "$lock" in
        npm-shrinkwrap.json|package-lock.json) install="npm ci" ;;
        pnpm-lock.yaml) install="pnpm install --frozen-lockfile" ;;
        yarn.lock) install="yarn install" ;;
        bun.lock*) install="bun install --frozen-lockfile" ;;
      esac
      if [[ -z "$cmd" || "$cmd" == "$install" ]]; then cmd="$install"; else cmd=ambiguous; fi
    done
    if [[ -n "$locks" ]]; then
      if [[ "$cmd" == ambiguous ]]; then
        printf '         Lockfiles: %s in %s (check the package manager)\n' "$locks" "$(tilde "$dir")"
      elif [[ ! -f "$dir/package.json" ]]; then
        printf '         Lockfile: %s in %s (package.json missing)\n' "$locks" "$(tilde "$dir")"
      elif [[ "$dir" != "$1" && ! -f "$dir/pnpm-workspace.yaml" ]] &&
           ! grep -Eq '"workspaces"[[:space:]]*:' "$dir/package.json"; then
        printf '         Lockfile: %s in %s (verify this project belongs to that workspace)\n' "$locks" "$(tilde "$dir")"
      else
        printf '         Restore: %s in %s (%s)\n' "$cmd" "$(tilde "$dir")" "$locks"
      fi
      return
    fi
    [[ "$dir" == "$boundary" || "$dir" == / ]] && break
    dir=${dir%/*}; dir=${dir:-/}
  done
  printf '         Restore: no lockfile found. See the project instructions.\n'
}

project_context() {
  local parent="${1%/*}" repo="" commit changes state
  parent=$(cd -P -- "${parent:-/}" && pwd -P) || return
  if command -v git >/dev/null 2>&1; then
    repo=$(git -C "$parent" rev-parse --show-toplevel 2>/dev/null) || repo=""
  fi
  if [[ -n "$repo" ]]; then
    commit=$(git -C "$parent" log -1 --format=%cs -- . 2>/dev/null)
    if changes=$(git --no-optional-locks -c core.fsmonitor=false -C "$parent" status --porcelain -- . 2>/dev/null); then
      if [[ -n "$changes" ]]; then state="local changes"; else state="clean"; fi
    else
      state="status unavailable"
    fi
    printf '         Git: last commit %s, %s\n' "${commit:-unavailable}" "$state"
  else
    printf '         Git: no repository information\n'
  fi
  if [[ "${1##*/}" == node_modules ]]; then
    restore_hint "$parent" "${repo:-$PROJECT_PHYSICAL_ROOT}"
  fi
}

# What the picker says about a folder, below its name
picker_context() {
  local packages repos dirty unpushed
  if [[ "$2" == "$SESSIONS_ACTION" ]]; then
    read -r repos dirty unpushed <<< "$(unsaved_repos "$1")"
    [[ $repos -gt 0 ]] || return 0
    if [[ $((dirty + unpushed)) -eq 0 ]]; then
      note "         Git: $repos repositories, nothing unsaved"
    else
      printf '         %sGit: %d repositories, %d with uncommitted changes, %d with commits on no remote%s\n' \
        "$C_YELLOW" "$repos" "$dirty" "$unpushed" "$C_RESET"
    fi
  elif [[ "$2" == "$DERIVED_ACTION" ]]; then
    packages=$(find "$1/Build/Products" -maxdepth 2 -name '*.app' -prune 2>/dev/null | sed 's|.*/||' | sort -u | paste -s -d , -)
    [[ -z "$packages" ]] || printf '         %sHolds built apps: %s%s\n' "$C_YELLOW" "${packages//,/, }" "$C_RESET"
  elif [[ "$2" == "$NATIVE_ACTION" ]]; then
    packages=$(release_packages "$1")
    [[ -z "$packages" ]] || printf '         %sHolds packages: %s%s\n' "$C_YELLOW" "$packages" "$C_RESET"
  else
    project_context "$1"
  fi
}

set_item_bytes() {
  local i="$1" bytes="$2" delta
  delta=$((bytes - IT_BYTES[i]))
  case "${IT_RISK[i]}" in
    SAFE) SUM_SAFE=$((SUM_SAFE + delta)) ;;
    MODERATE) SUM_MODERATE=$((SUM_MODERATE + delta)) ;;
    REVIEW) SUM_REVIEW=$((SUM_REVIEW + delta)) ;;
  esac
  IT_BYTES[i]=$bytes
}

# Refresh only the original candidates. Keep menu numbers stable, including
# when the user selected several actions in the same prompt.
refresh_project_items() {
  local action file remaining kb path sizes i n count bytes
  [[ -n "$(picker_rows)" ]] || return 0
  for action in "${PICKERS[@]}"; do
    file=$(picker_file "$action")
    remaining=""
    while IFS=$'\t' read -r kb path; do
      (enter_project_parent "$path" "$action") && remaining+="$path"$'\n'
    done < "$file"
    rank_project_dirs "$file" <<< "$remaining"
  done
  sizes=$(project_group_sizes)
  for ((i=0; i<${#IT_CMD[@]}; i++)); do
    is_project_action "${IT_CMD[i]}" && [[ "${IT_CMD[i]}" != "$ARCHIVES_ACTION" ]] || continue
    for ((n = 0; n < ${#PICKERS[@]}; n++)); do [[ "${PICKERS[n]}" == "${IT_CMD[i]}" ]] && break; done
    read -r count bytes <<< "$(awk -F'\t' -v n="$n" '$1 == n {print $2, $3}' <<< "$sizes")"
    set_item_bytes "$i" "${bytes:-0}"
    IT_DESC[i]=$(picker_desc "${IT_CMD[i]}" "${count:-0}")
    IT_DONE[i]=$(( ${count:-0} == 0 ))
  done
}

# What Docker can free changes with each cleanup: without a container, its image
# can go too. The items keep their numbers.
refresh_docker_items() {
  local list i cmd line bytes risk desc
  list=$(docker_items) || return 0
  for ((i = 0; i < ${#IT_CMD[@]}; i++)); do
    [[ "${IT_DESC[i]}" == Docker* && "${IT_CMD[i]}" == docker\ * ]] || continue
    cmd=$(cmd_code "${IT_CMD[i]}")
    [[ "$cmd" != "docker rm -v "* ]] || cmd="docker rm -v"
    line=$(awk -F'\t' -v cmd="$cmd" 'index($4 " ", cmd " ") == 1 { print; exit }' <<< "$list")
    set_item_bytes "$i" 0
    IFS=$'\t' read -r bytes risk desc cmd <<< "$line"
    if [[ ${bytes:-0} -gt 0 ]]; then
      IT_RISK[i]=$risk IT_DESC[i]=$desc IT_CMD[i]=$cmd IT_DONE[i]=0
      set_item_bytes "$i" "$bytes"
    else
      IT_DONE[i]=1
    fi
  done
}

# "older 30" → indexes of the rows whose last change is over 30 days old.
# parse_age <answer> <last change of each row>...
parse_age() {
  local days limit i=0
  [[ "$1" =~ ^[[:space:]]*older[[:space:]]+0*([0-9]{1,5})[[:space:]]*$ ]] || return 1
  days=${BASH_REMATCH[1]}
  shift
  limit=$(($(date +%s) - days * 86400))
  while [[ $# -gt 0 ]]; do
    [[ $1 -gt 0 && $1 -lt $limit ]] && echo "$i"
    i=$((i + 1))
    shift
  done
}

# "keep 3" → indexes of the archives that aren't among the 3 newest of their
# app. parse_keep <answer> <position of each one in its app>...
parse_keep() {
  local keep i=0
  [[ "$1" =~ ^[[:space:]]*keep[[:space:]]+0*([1-9][0-9]{0,4})[[:space:]]*$ ]] || return 1
  keep=${BASH_REMATCH[1]}
  shift
  while [[ $# -gt 0 ]]; do
    [[ $1 -le $keep ]] || echo "$i"
    i=$((i + 1))
    shift
  done
}

# UUIDs of what is given, one "<uuid> (<architecture>)" per line
uuids() {
  xcrun dwarfdump --uuid "$@" 2>/dev/null | awk '$1 == "UUID:" { print $2, $3 }' | sort -u
}

dsym_uuids() {
  local list=("$1"/dSYMs/*.dSYM)
  [[ -e "${list[0]}" ]] && uuids "${list[@]}"
}

# UUIDs of the app in an archive: its dSYMs are only useful if they have them
archived_app_uuids() {
  local app dir name
  app="$1/Products/$(archive_info "$1" ApplicationProperties.ApplicationPath)" || return 1
  dir="$app"
  [[ -f "$dir/Info.plist" ]] || dir="$app/Contents"
  name=$(archive_info "$dir" CFBundleExecutable) || return 1
  [[ "$dir" == "$app" ]] || dir="$dir/MacOS"
  uuids "$dir/$name"
}

# Replaces an archive with a folder next to it that has its dSYMs and
# Info.plist. Nothing goes until the copy is checked; $PROBLEM says why not.
slim_archive() {
  local path="$1" kept="${1%.xcarchive}.dSYMs" want app
  PROBLEM=""
  if [[ "$path" != /*.xcarchive || ! -d "$path" || -L "$path" ]]; then PROBLEM="moved or changed since the scan"; return 1; fi
  if folder_in_use "$path"; then PROBLEM="in use by a running program"; return 1; fi
  PROBLEM=$(git_problem "$path")
  [[ -z "$PROBLEM" ]] || return 1
  if [[ -e "$kept" || -L "$kept" ]]; then PROBLEM="$(tilde "$kept") already exists"; return 1; fi
  want=$(dsym_uuids "$path")
  app=$(archived_app_uuids "$path")
  if [[ -z "$want" || -z "$app" ]] || grep -qvxF -- "$want" <<< "$app"; then
    PROBLEM="its dSYMs are not the ones of the app"
    return 1
  fi
  as_home_owner mkdir -- "$kept" || { PROBLEM="could not create $(tilde "$kept")"; return 1; }
  if as_home_owner cp -Rp "$path/dSYMs" "$path/Info.plist" "$kept/" 2>/dev/null &&
     diff -rq "$path/dSYMs" "$kept/dSYMs" >/dev/null 2>&1 && cmp -s "$path/Info.plist" "$kept/Info.plist" &&
     [[ "$(dsym_uuids "$kept")" == "$want" ]]; then
    as_home_owner rm -rf -- "$path" && [[ ! -e "$path" ]] && return 0
    PROBLEM="part of it could not be deleted. The dSYMs are in $(tilde "$kept")"
  else
    as_home_owner rm -rf -- "$kept"
    PROBLEM="the copy of the dSYMs does not match"
  fi
  return 1
}

select_archives() {
  local item="$1" kb state app date version path last="" position=0 line sel i expected=0 count=0
  local paths=() sizes=() positions=() parent device devices=" " disks=()
  out ""
  printf '  %sXcode archives%s\n' "$C_BOLD" "$C_RESET"
  note "  What stays of each one is a folder next to it, with the dSYMs and Info.plist."
  while IFS=$'\t' read -r kb state app date version path; do
    [[ -d "$path" ]] || continue
    [[ "$app" == "$last" ]] || { position=0; last="$app"; out "  $app"; }
    position=$((position + 1))
    if [[ "$state" == ok ]]; then
      paths+=("$path") sizes+=("$kb") positions+=("$position")
      printf '  %3d. %10s  %s  %s  %s%s%s\n' "${#paths[@]}" "$(human_bytes $((kb * 1024)))" "${date%%T*}" "$version" \
        "$C_DIM" "$(tilde "$path")" "$C_RESET"
    else
      printf '    -  %10s  %s  %s  %s\n' "" "${date%%T*}" "$version" \
        "$([[ "$state" == newest ]] && echo "the newest: stays whole" || echo "has no dSYMs")"
    fi
  done < "$ARCHIVES_FILE"
  [[ ${#paths[@]} -gt 0 ]] || { note "  No archive can be reduced now."; return 0; }
  while :; do
    printf '  Choose archives (e.g. 1 3-5, or keep 3 to leave the 3 newest of each app whole, Enter to go back): '
    IFS= read -r line && [[ -n "$line" ]] || return 0
    if sel=$(parse_keep "$line" "${positions[@]}"); then
      [[ -z "$sel" ]] || break
      note "  No app has more than that."
      continue
    fi
    if sel=$(parse_selection "$line" "${#paths[@]}"); then break; fi
    printf '  Invalid selection. Choose numbers from 1 to %d.\n' "${#paths[@]}"
  done
  for i in $sel; do
    count=$((count + 1))
    expected=$((expected + sizes[i] * 1024))
    printf '    %s\n' "$(tilde "${paths[i]}")"
  done
  out "  ${C_YELLOW}⚠ You can't export, submit or install these versions again. Only crash reports still work.${C_RESET}"
  confirm "${C_RED}Keep only the dSYMs of $count archive(s) ($(human_bytes "$expected") less)?${C_RESET}" "yes" || { note "  Nothing was removed."; return 0; }
  load_open_files
  [[ $OPEN_KNOWN -eq 1 ]] || \
    out "  ${C_YELLOW}⚠ Couldn't check which ones are in use (lsof is missing or failed).${C_RESET}"
  for i in $sel; do
    path=${paths[i]}
    parent=${path%/*}
    device=$(stat -f %d "$parent" 2>/dev/null)
    if [[ -n "$device" && "$devices" != *" $device "* ]]; then
      devices+="$device "
      disks+=("$(tilde "$parent")" "$(avail_kb "$parent")" "$parent")
    fi
    if slim_archive "$path"; then
      printf '  %s✓ Kept only the dSYMs of %s%s\n' "$C_GREEN" "$(tilde "$path")" "$C_RESET"
    else
      expected=0   # part of it stays: nothing to compare with
      printf '  %s⚠ %s was kept: %s%s\n' "$C_YELLOW" "$(tilde "$path")" "$PROBLEM" "$C_RESET"
    fi
  done
  [[ -z "${disks[0]:-}" ]] || report_gain "$expected" "" "${disks[@]}"
  sel=$(cut -f6 "$ARCHIVES_FILE" | archive_rows)
  printf '%s\n' "$sel" > "$ARCHIVES_FILE"
  read -r count kb <<< "$(archives_total)"
  set_item_bytes "$item" $((kb * 1024))
  IT_DESC[item]=$(picker_desc "$ARCHIVES_ACTION" "$count")
  IT_DONE[item]=$((count == 0))
  printf '  Remaining: %s (%s)\n' "${IT_DESC[item]}" "$(human_bytes "${IT_BYTES[item]}")"
}

select_project_folders() {
  local item="$1" action="${IT_CMD[$1]}" file title ages=() how="1 3-5" packages="" keep="" small size_of
  local paths=() kb path modified line sel i chosen="" available=0 size="size unavailable"
  local parent device devices=" " disks=() expected=0 chosen_paths=() shared refused=0 sizes=() cleaned="" kept
  file=$(picker_file "$action")
  title=${IT_DESC[item]%%:*}
  [[ "$action" != "$NODE_MODULES_ACTION" ]] || title="Project node_modules"
  out ""
  printf '  %s%s%s\n' "$C_BOLD" "$title" "$C_RESET"
  load_open_files
  printf '       %10s  %-10s  %s\n' "Scan size" "Modified" "Folder"
  while IFS=$'\t' read -r kb path; do
    [[ -e "$path" ]] || continue
    if ! check_folder "$path" "$action"; then
      refused=$((refused + 1))
      printf '    -  %10s  %-10s  %s\n' "$(human_bytes "$((kb * 1024))")" "" "$(tilde "$path")"
      printf '         %sKept: %s%s\n' "$C_YELLOW" "$PROBLEM" "$C_RESET"
      continue
    fi
    if [[ "$action" == "$NATIVE_ACTION" || "$action" == "$SESSIONS_ACTION" ]]; then
      ages+=("$(newest_change "$path")")
      modified=$(date_of "${ages[available]}")
    elif [[ $OS == macos ]]; then
      modified=$(stat -f '%Sm' -t '%Y-%m-%d' "$path" 2>/dev/null)
    else
      modified=$(stat -c '%y' "$path" 2>/dev/null)
    fi
    paths+=("$path"); sizes+=("$kb")
    available=$((available + 1))
    printf '  %3d. %10s  %-10s  %s\n' "$available" "$(human_bytes "$((kb * 1024))")" \
      "${modified%% *}" "$(tilde "$path")"
    picker_context "$path" "$action"
  done < "$file"
  [[ -z "${ages[0]:-}" ]] || how="1 3-5, or older 30 for days without changes"
  if [[ $available -eq 0 ]]; then
    if [[ $refused -gt 0 ]]; then note "  None of these folders can be removed now."
    else note "  No scanned folders remain in this group."; fi
    refresh_project_items
    return 0
  fi
  while :; do
    printf '  Choose folders (e.g. %s, Enter to go back): ' "$how"
    IFS= read -r line && [[ -n "$line" ]] || return 0
    if [[ -n "${ages[0]:-}" ]] && sel=$(parse_age "$line" "${ages[@]}"); then
      [[ -z "$sel" ]] || break
      note "  None is that old."
      continue
    fi
    if sel=$(parse_selection "$line" "$available"); then break; fi
    printf '  Invalid selection. Choose numbers from 1 to %d.\n' "$available"
  done
  for i in $sel; do
    path=${paths[i]}
    chosen+="$path"$'\n'
    chosen_paths+=("$path")
    printf '    rm -rf -- %q\n' "$path"
    [[ "$action" != "$NATIVE_ACTION" || -z "$(release_packages "$path")" ]] || packages=1
  done
  if kb=$(printf '%s' "$chosen" | group_size_kb); then
    expected=$((kb * 1024))
    size="$(human_bytes "$expected") total"
  fi
  shared=$(run_spun "checking what they share with other files..." shared_kb "${chosen_paths[@]}")
  if [[ "${shared:-0}" =~ ^[0-9]+$ && ${shared:-0} -ge $MIN_LIST_KB ]]; then
    shared=$((shared * 1024 < expected ? shared * 1024 : expected))
    expected=$((expected - shared))
    note "  $(human_bytes "$shared") is also used by other files and may stay on disk."
  else
    shared=0
    note "  Files shared with other folders may stay on disk."
  fi
  [[ $OPEN_KNOWN -eq 1 ]] || \
    out "  ${C_YELLOW}⚠ Couldn't check which folders are in use (lsof is missing or failed). Close what uses them first.${C_RESET}"
  if [[ "$action" == "$SESSIONS_ACTION" && "$(claude_running_since)" != 0 ]]; then
    out "  ${C_YELLOW}⚠ Claude Code is running. An old session you resumed and left idle doesn't show up as in use.${C_RESET}"
  fi
  if [[ "$action" == "$NATIVE_ACTION" ]]; then
    size_of=(stat -c %s); [[ $OS == macos ]] && size_of=(stat -f %z)
    small=$(for path in "${chosen_paths[@]}"; do small_unsaved "$path"; done | xargs -0 "${size_of[@]}" 2>/dev/null \
      | awk '{ bytes += $1 } END { print NR, bytes + 0 }')
    if [[ ${small% *} -gt 0 ]]; then
      out "  They hold ${small% *} small file(s) that are not in git ($(human_bytes "${small#* }"))."
      confirm_default "Copy them to the kept folder next to each build first?" && keep=1
    fi
  fi
  [[ -z "$packages" ]] || \
    out "  ${C_YELLOW}⚠ Some of them hold packages or archives. A new build may not give you the same ones.${C_RESET}"
  if [[ "${IT_RISK[item]}" == REVIEW ]]; then
    confirm "${C_RED}Remove the selected folders ($size)? What you delete won't come back.${C_RESET}" "yes" || { note "  Nothing was removed."; return 0; }
  else
    confirm "Remove the selected folders ($size)?" || { note "  Nothing was removed."; return 0; }
  fi
  if [[ -n "$keep" ]] && ! keep_small_files "${chosen_paths[@]}"; then
    note "  Nothing was removed."
    return 0
  fi
  # The answer may have taken a while
  load_open_files
  for i in $sel; do
    path=${paths[i]}
    if ! check_folder "$path" "$action"; then
      expected=0   # part of it stays: nothing to compare with
      printf '  %s⚠ Could not remove %s: %s%s\n' "$C_YELLOW" "$(tilde "$path")" "$PROBLEM" "$C_RESET"
      continue
    fi
    parent=${path%/*}
    parent=${parent:-/}
    if [[ $OS == macos ]]; then device=$(stat -f %d "$parent" 2>/dev/null); else device=$(stat -c %d "$parent" 2>/dev/null); fi
    if [[ -n "$device" && "$devices" != *" $device "* ]]; then
      devices+="$device "
      disks+=("$(tilde "$parent")" "$(avail_kb "$parent")" "$parent")
    fi
    if [[ "$action" == "$SESSIONS_ACTION" ]] && ! remove_linked_worktrees "$path"; then
      expected=0
      printf '  %s⚠ Could not remove %s: git refused to remove a worktree in it%s\n' "$C_YELLOW" "$(tilde "$path")" "$C_RESET"
      continue
    fi
    kept="?"
    [[ $OS == linux ]] && kept=$(snapshots_of "$path")
    if remove_project_folder "$path" "$action"; then
      cleaned+="$((sizes[i] * 1024))"$'\t'"$shared"$'\t'"$kept"$'\n'
      shared=0   # measured for all of them together: counts once
      printf '  %s✓ Removed %s%s\n' "$C_GREEN" "$(tilde "$path")" "$C_RESET"
    else
      expected=0   # part of it stayed: nothing to compare with
      printf '  %s✗ Could not remove %s%s\n' "$C_RED" "$(tilde "$path")" "$C_RESET"
    fi
  done
  [[ -n "${disks[0]:-}" ]] && report_gain "$expected" "$cleaned" "${disks[@]}"
  refresh_project_items
  printf '  Remaining: %s (%s)\n' "${IT_DESC[item]}" "$(human_bytes "${IT_BYTES[item]}")"
}

# Shows the details of the chosen items and offers to run the ones that have a command
select_items() {
  local sel i count run=() bytes=0 sized=0 review=0 upper=0 prompt
  if ! sel=$(parse_selection "$1" "${#IT_DESC[@]}") || [[ -z "$sel" ]]; then
    printf '  %sNot a valid choice: "%s". Use numbers from the list (1 to %d), like 2 or 1 3 5-7.%s\n' \
      "$C_YELLOW" "$1" "${#IT_DESC[@]}" "$C_RESET"
    return 0
  fi
  count=$(printf '%s\n' "$sel" | grep -c .)
  for i in $sel; do
    if is_project_action "${IT_CMD[i]}"; then
      if [[ "${IT_CMD[i]}" == "$ARCHIVES_ACTION" ]]; then select_archives "$i"; else select_project_folders "$i"; fi
      count=$((count - 1))
    fi
  done
  [[ $count -gt 0 ]] || return 0
  for i in $sel; do
    is_project_action "${IT_CMD[i]}" && continue
    [[ ${IT_DONE[i]} -eq 0 ]] && item_runnable "$i" && measure_shared "$i"
    show_item "$i" "$([[ $count -le 3 ]] && echo 1 || echo 0)"
    [[ ${IT_DONE[$i]} -eq 1 ]] && { note "     (already run in this session)"; continue; }
    item_runnable "$i" || continue
    run+=("$i")
    [[ ${IT_BYTES[i]} -gt 0 ]] && sized=1
    bytes=$((bytes + IT_BYTES[i] - IT_SHARED[i]))
    [[ "${IT_RISK[$i]}" == REVIEW ]] && review=1
    is_upper_bound "${IT_CMD[i]}" && upper=1
  done
  out ""
  if [[ -z "${run[0]:-}" ]]; then
    note "  Nothing here for hogspot to run."
    return 0
  fi
  prompt="Run ${#run[@]} command(s)"
  [[ $sized -eq 1 ]] && prompt+=" ($(frees_text "$bytes" "$upper"))"
  if [[ $review -eq 1 ]]; then
    confirm "${C_RED}${prompt}? Includes a REVIEW item: what it deletes won't come back.${C_RESET}" "yes" || { note "  Nothing was run."; return 0; }
  else
    confirm "${prompt}?" || { note "  Nothing was run."; return 0; }
  fi
  run_items "${run[@]}"
}

# Every SAFE item hogspot knows how to run, in a single confirmation
run_all_safe() {
  local i n=${#IT_DESC[@]} run=() bytes=0 upper=0
  out ""
  for ((i = 0; i < n; i++)); do
    [[ "${IT_RISK[$i]}" == SAFE && ${IT_DONE[$i]} -eq 0 ]] || continue
    item_runnable "$i" || continue
    run+=("$i")
    measure_shared "$i"
    bytes=$((bytes + IT_BYTES[i] - IT_SHARED[i]))
    is_upper_bound "${IT_CMD[i]}" && upper=1
    printf '   %s%3d.%s %9s  %s' "$C_BOLD" $((i + 1)) "$C_RESET" "$(human_bytes "${IT_BYTES[$i]}")" "${IT_DESC[$i]}"
    [[ ${IT_SHARED[i]} -gt 0 ]] && printf '  %s(%s shared)%s' "$C_DIM" "$(human_bytes "${IT_SHARED[i]}")" "$C_RESET"
    printf '\n'
    printf '                 %s$ %s%s\n' "$C_DIM" "$(cmd_code "${IT_CMD[$i]}")" "$C_RESET"
  done
  if [[ -z "${run[0]:-}" ]]; then
    note "  No pending SAFE item that hogspot knows how to run."
    return 0
  fi
  out ""
  confirm "Run these ${#run[@]} command(s) ($(frees_text "$bytes" "$upper"))?" || { note "  Nothing was run."; return 0; }
  run_items "${run[@]}"
}

view_full_report() {
  if command -v less >/dev/null 2>&1; then
    { print_header; cat "$FULL_OUT"; } | less -R
  else
    print_header; cat "$FULL_OUT"
  fi
}

save_report_prompt() {
  local def f
  def="$DOWNLOADS_DIR/hogspot-$(date +%F).md"
  printf '  Save to [%s]: ' "$(tilde "$def")"
  read -r f || return 0
  f="${f:-$def}"
  [[ "$f" == \~/* ]] && f="$HOME/${f#\~/}"
  if write_report "$f" 2>/dev/null; then
    printf '  %s✓ Report saved to %s%s\n' "$C_GREEN" "$f" "$C_RESET"
  else
    printf '  %s✗ Could not write to %s%s\n' "$C_RED" "$f" "$C_RESET"
  fi
}

menu() {
  local line
  [[ -n "${IT_DESC[0]:-}" ]] || return 0
  out ""
  out "  Type numbers from the list (e.g. ${C_BOLD}2${C_RESET} or ${C_BOLD}1 3 5-7${C_RESET}) to see details and clean up."
  out "  ${C_BOLD}a${C_RESET} runs all SAFE · ${C_BOLD}l${C_RESET} shows the list · ${C_BOLD}r${C_RESET} full report · ${C_BOLD}s${C_RESET} saves to a file · ${C_BOLD}Enter${C_RESET} quits"
  out "  ${C_DIM}Nothing runs without your confirmation.${C_RESET}"
  while :; do
    printf '\n  %s›%s ' "$C_CYAN" "$C_RESET"
    read -r line || { out ""; return 0; }
    line=$(printf '%s' "$line" | awk '{$1 = $1; print}')   # trims spaces
    case "$line" in
      ""|q|Q|quit|exit) return 0 ;;
      a|A) run_all_safe ;;
      l|L) print_items 0 ;;
      r|R) view_full_report ;;
      s|S) save_report_prompt ;;
      *) select_items "$line" ;;
    esac
  done
}

# =============================================================================
# MAIN
# =============================================================================

CLAUDE_ROOTS=$(claude_tmp_roots)   # here: the scan runs in a subshell, and the menu needs it too
print_header
if [[ $FULL -eq 1 ]]; then
  full_report | tee "$FULL_OUT"
else
  # Without a status line (no color or no TTY), say the wait is normal
  [[ $SHOW_STATUS -eq 0 && -t 2 ]] && printf '  scanning... (may take a few minutes)\n' >&2
  full_report > "$FULL_OUT"
fi
[[ $SHOW_STATUS -eq 1 ]] && printf '\r\033[K' >&2
SHOW_STATUS=0 STATUS_MSG=""

build_items
check_item_tools
print_summary $((1 - MENU))
out ""
out "${C_GREEN}✓ Scan finished in ${SECONDS} s.${C_RESET}"

if [[ -n "$REPORT_FILE" ]]; then
  if write_report "$REPORT_FILE"; then
    out "${C_GREEN}Full report saved to: $REPORT_FILE${C_RESET}"
  else
    printf 'Could not write the report to %s\n' "$REPORT_FILE" >&2
  fi
fi

if [[ $MENU -eq 1 ]]; then
  menu
elif [[ $FULL -eq 0 && -z "$REPORT_FILE" ]]; then
  note "Tip: --full shows the report section by section; --report FILE saves everything."
fi
