#!/usr/bin/env bash
# shellcheck disable=SC2034
#
# Focused regressions for setup-time file-lane readiness. These source the
# modular implementation directly so failures point at the owning source file,
# while run-checks-suite.sh continues to exercise the assembled release.
#
# Loopback only. Nothing is installed and no real service definition is touched.
# SC2034 is file-wide because these globals are consumed by dynamically sourced
# modules; ShellCheck deliberately does not infer that cross-file use.

set -u -o pipefail
# Search a shell variable WITHOUT a pipe. `printf … | grep -q` is a pipefail
# landmine: grep -q exits at the FIRST match and closes the pipe, the writer takes
# EPIPE with bytes still unwritten, and `set -o pipefail` above turns a SUCCESSFUL
# match into a FAILED pipeline. A here-string is written out in full before grep is
# exec'd, so no reader exists that could close it early. Canonical explanation and
# the lint that forbids the old shape live in tests/run-checks-suite.sh.
grep_var() { # grep_var <haystack> <grep-arg>… -> grep's own status and output
  local hay="$1"; shift
  grep "$@" <<<"$hay"
}


HERE=$(cd "$(dirname "$0")" && pwd)
ROOT="$HERE/.."
ADAPTER="$HERE/fixture-adapter.py"
WEBDAV="$HERE/fixture-webdav.py"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/conduck-file-ready.XXXXXX") || exit 2
PORT_PID=""
ADAPTER_PID=""
WEBDAV_PID=""

cleanup() {
  [ -n "$PORT_PID" ] && kill "$PORT_PID" 2>/dev/null
  [ -n "$ADAPTER_PID" ] && kill "$ADAPTER_PID" 2>/dev/null
  [ -n "$WEBDAV_PID" ] && kill "$WEBDAV_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

# Minimal runtime expected by the sourced modules.
BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; RESET=""
DRY_RUN=false
REUSE_ONLY=false
SHOW_QR=false
DOCTOR=false
COMPAT=false
TRANSPORT="public"
GW_AUTH="bearer"
GW_TOKEN=""
GW_MODEL=""
OS="Linux"
STATE_DIR="$TMP/state"
STATE_DIR_EXPOSURE_REPORTED=false
GW_ID="test"
GW_LOCAL_PORT=""

say()  { printf '%s\n' "$*"; }
ok()   { printf '  ✓ %s\n' "$*"; }
bad()  { printf '  ✗ %s\n' "$*"; }
note() { printf '  %s\n' "$*"; }
warn() { printf '  ! %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; return 1; }
have() { command -v "$1" >/dev/null 2>&1; }
head_() { printf '\n== %s ==\n' "$*"; }
plan_add() { printf 'PLAN %s\n' "$*"; }
safe_display() { printf '%s' "$1"; }
env_get() {
  awk -F= -v key="$2" '$1 == key { sub(/^[^=]*=/, ""); value=$0 } END { print value }' "$1"
}

# Scriptable operator answers. CONFIRM_SCRIPT is a ':'-separated queue consumed
# left to right (a step that asks twice can be answered differently each time);
# CONFIRM_ANSWER is what every prompt past the queue gets. The default is "n"
# because an undefined `confirm` used to return 127 — declining by default keeps
# every pre-existing case in this suite on the path it already took.
CONFIRM_ANSWER="n"
CONFIRM_SCRIPT=""
confirm() {
  local reply="$CONFIRM_ANSWER"
  if [ -n "$CONFIRM_SCRIPT" ]; then
    reply="${CONFIRM_SCRIPT%%:*}"
    case "$CONFIRM_SCRIPT" in
      *:*) CONFIRM_SCRIPT="${CONFIRM_SCRIPT#*:}" ;;
      *)   CONFIRM_SCRIPT="" ;;
    esac
  fi
  # The marker is what the flow assertions count: "was the operator asked twice?"
  # is a question about prompts, and only a printed prompt can be counted from a
  # captured transcript.
  printf '[confirm] %s -> %s action=%s\n' "$1" "$reply" "${2:-general}"
  [ "$reply" = "q" ] && quit_run
  [ "$reply" = "y" ]
}
quit_run() { printf '[quit]\n'; exit 0; }
# The real one `die`s under --reuse-only; `die` here returns 1, so the guard has
# to return explicitly or the caller would read a refusal as permission.
mutate_guard() {
  if $REUSE_ONLY; then
    die "--reuse-only mode is on, so I won't change anything (this step would: $1)"
    return 1
  fi
  return 0
}
# Both mirror the real pair's dry-run/reuse-only arms — the restart of an approved
# config change must stay refusable, or "reuse-only changed nothing" would pass on a
# stub that quietly ran it. The operator y/N the real ones wrap is auto-accepted.
run_step() {
  local action="$1" desc="$2"; shift 2
  if $DRY_RUN; then plan_add "RUN  $*"; return 0; fi
  mutate_guard "$desc" || return 1
  printf '[run_step] %s (%s)\n' "$desc" "$action"
  return 0
}
print_and_wait() {
  local action="$1" why="$2" command="$3"
  if $DRY_RUN; then plan_add "YOU RUN  $command  ($why)"; return 0; fi
  mutate_guard "$why" || return 1
  printf '[by-hand] %s (%s)\n' "$why" "$action"
  return 0
}
ask_secret() { printf '%s' "fixture-secret"; }
secure_owned_file_mode() { return 0; }

# The file-lane unit writers create $STATE_DIR through ensure_state_dir. That is
# implementation, not runtime plumbing — stubbing it would stop this suite from
# proving the writers make a 0700 state directory — so the REAL pair is lifted
# out of the utilities module rather than sourcing all of it (which would drag
# in the CLI/global state this deliberately minimal runtime replaces).
eval "$(sed -n '/^file_mode_is_open()/,/^}/p;/^ensure_state_dir()/,/^}/p' "$ROOT/src/10-utilities.inc.sh")"
declare -F ensure_state_dir >/dev/null || { echo "could not lift ensure_state_dir out of src/10-utilities.inc.sh" >&2; exit 2; }

# The prompt contract's caller side, and the three pieces of it the file lane
# touches. These are LIFTED, not stubbed, because two of them decide control flow
# the cases below assert on.
#
#   prompt_into   the only place `q` can stop the run. Every value primitive is
#                 read with $(…), so an answer has to come back on stdout and an
#                 INTENT has to come back on the exit status; acting on `q` inside
#                 that subshell would kill the subshell and let the wizard walk on.
#                 Leaving it undefined is not a smaller runtime, it is a HANG:
#                 setup_file_lane's folder loop assigns nothing, re-asks, and
#                 spins forever inside a command substitution that swallows the
#                 output — the shape that ended Wave 2's run in xrealloc.
#   control_suffix / prompt_echo   what fs_ask_shared_folder renders its question
#                 with, and how that question reaches a driver that is not a
#                 terminal. Stubbed, the prompt silently loses its "Enter = …;
#                 i = explain; q = stop" suffix and nothing here would notice.
eval "$(sed -n '/^prompt_into()/,/^}/p;/^control_keys()/,/^}/p;/^control_suffix()/,/^}/p;/^prompt_echo()/,/^}/p' "$ROOT/src/10-utilities.inc.sh")"
for lifted in prompt_into control_keys control_suffix prompt_echo; do
  declare -F "$lifted" >/dev/null \
    || { echo "could not lift $lifted out of src/10-utilities.inc.sh" >&2; exit 2; }
done
# prompt_into's EOF arm is `die "$NO_ANSWER"`, and this suite runs under `set -u`:
# without the string, the one path meant to end in a readable refusal ends in an
# unbound-variable abort instead. The shipped wording, so a case can grep it.
NO_ANSWER="No answer (the input ended). Run me from a terminal, where I can ask you questions."

# shellcheck source=src/40-file-lane.inc.sh
source "$ROOT/src/40-file-lane.inc.sh"
# shellcheck source=src/41-agent-file-readiness.inc.sh
source "$ROOT/src/41-agent-file-readiness.inc.sh"
# shellcheck source=src/50-verification.inc.sh
source "$ROOT/src/50-verification.inc.sh"
# shellcheck source=src/70-check-server.inc.sh
source "$ROOT/src/70-check-server.inc.sh"
# shellcheck source=src/91-show-code.inc.sh
source "$ROOT/src/91-show-code.inc.sh"
FS_UNIT_ACTIVE_IMPL=$(declare -f fs_unit_active)

# The reach of the recall step is a property of the REAL setup functions, so they
# are lifted rather than re-stated here. Sourcing all of src/20-gateway.inc.sh
# would re-initialise the GW_* globals this suite sets above (GW_ID in
# particular), which is why only these are taken. Each declare guard turns a
# rename into a loud build failure instead of a silently skipped test.
# hermes_api_server_port comes along because configure_hermes calls it, and
# gw_guard_single_saved_setup because Step 2 opens with it: "hermes" is a fixed id,
# so a second run replaces the saved setup of the first, and the gate says so before
# anything is read or changed. It is lifted rather than stubbed because it is a gate
# — it can end the run — and because it costs nothing here: no case in this file
# writes a profile-hermes.json, so the real body returns 0 on its first line, and a
# case that DOES write one gets the question the wizard would really ask.
eval "$(sed -n '/^hermes_api_server_port()/,/^}/p;/^configure_hermes()/,/^}/p;/^hermes_settings_match_url()/,/^}/p;/^hermes_recall_checked_handoff_step()/,/^}/p;/^hermes_recall_post_file_lane_step()/,/^}/p;/^gw_guard_single_saved_setup()/,/^}/p' "$ROOT/src/20-gateway.inc.sh")"
for lifted in configure_hermes hermes_api_server_port hermes_settings_match_url \
              hermes_recall_checked_handoff_step hermes_recall_post_file_lane_step \
              gw_guard_single_saved_setup; do
  declare -F "$lifted" >/dev/null \
    || { echo "could not lift $lifted out of src/20-gateway.inc.sh" >&2; exit 2; }
done
# The quick-tunnel predicate belongs to the exposure module and the file lane
# calls it rather than carrying a second host-matching rule. Lifted, never
# re-stated: a stub here would pass while the real matcher drifted underneath it.
eval "$(sed -n '/^is_quick_tunnel_url()/,/^}/p' "$ROOT/src/30-exposure.inc.sh")"
declare -F is_quick_tunnel_url >/dev/null \
  || { echo "could not lift is_quick_tunnel_url out of src/30-exposure.inc.sh" >&2; exit 2; }

# The --check-server handoff latch, at its source default: only a passing server
# check may set it, and this suite must start every case from "not attributed".
CHECK_HANDOFF_LOCAL_HERMES=false

# The focused gate test only needs the observable omission behavior; exposure
# rollback is covered by the assembled-script regression suite.
drop_file_lane() { FS_URL=""; FS_CRED=""; }

PASS=0
FAIL=0
pass() { PASS=$((PASS+1)); printf 'FILE READY ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf 'FILE READY ✗ %s — %s\n' "$1" "$2"; }

expect_eq() { # <name> <actual> <expected>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "got '$2', expected '$3'"; fi
}
expect_true() { # <name> <command...>
  local name="$1"; shift
  if "$@"; then pass "$name"; else fail "$name" "command returned nonzero"; fi
}
expect_false() { # <name> <command...>
  local name="$1"; shift
  if "$@"; then fail "$name" "command unexpectedly succeeded"; else pass "$name"; fi
}

reset_fake_home() {
  HOME="$TMP/home-$1"
  STATE_DIR="$HOME/state"
  mkdir -p "$HOME/.config/systemd/user" "$STATE_DIR"
  FS_LOCAL_PORT=""
  FS_CRED=""
  FS_UNIT=""
  FS_FOLDER=""
  FS_CRED_LEGACY_ARGV=false
  FS_EXISTING_UNSAFE=false
  FS_PORT_START=5006
  FS_PORT_END=5105
}

write_fake_unit() { # <gateway-id> <port> <folder>
  local path="$HOME/.config/systemd/user/conduck-files-$1.service"
  printf '%s\n' \
    '[Service]' \
    "ExecStart=/usr/bin/rclone serve webdav \"$3\" --addr 127.0.0.1:$2 --user conduck --dir-cache-time 1s" \
    > "$path"
}

test_port_allocation() {
  reset_fake_home "owned"
  GW_ID="hermes"
  write_fake_unit "openclaw" 5006 "$HOME/openclaw-files"
  if ! allocate_fs_local_port; then
    fail "owned port allocation" "no port allocated"
    return
  fi
  local chosen="$FS_LOCAL_PORT"
  if [ "$chosen" = "5006" ]; then
    fail "owned port allocation" "reused another gateway's port 5006"
  else
    pass "owned port allocation"
  fi

  write_fake_unit "hermes" "$chosen" "$HOME/hermes-files"
  printf '%s\n' 'fixture-secret' > "$STATE_DIR/fileserver-hermes.cred"
  FS_LOCAL_PORT=""; FS_CRED=""; FS_UNIT=""; FS_FOLDER=""
  if existing_fs_config && [ "$FS_LOCAL_PORT" = "$chosen" ]; then
    pass "stable per-gateway port reuse"
  else
    fail "stable per-gateway port reuse" "saved port $chosen was not recovered"
  fi

  GW_ID="custom"
  FS_LOCAL_PORT=""
  if allocate_fs_local_port && [ "$FS_LOCAL_PORT" != "5006" ] \
     && [ "$FS_LOCAL_PORT" != "$chosen" ]; then
    pass "distinct port for third gateway"
  else
    fail "distinct port for third gateway" "allocator reused an owned port"
  fi
}

test_duplicate_per_gateway_port() {
  reset_fake_home "duplicate-port"
  local openclaw_unit="$HOME/.config/systemd/user/conduck-files-openclaw.service"
  local hermes_unit="$HOME/.config/systemd/user/conduck-files-hermes.service"
  write_fake_unit "openclaw" 5006 "$HOME/openclaw-files"
  write_fake_unit "hermes" 5006 "$HOME/hermes-files"
  printf '%s\n' 'openclaw-secret' > "$STATE_DIR/fileserver-openclaw.cred"
  printf '%s\n' 'hermes-secret' > "$STATE_DIR/fileserver-hermes.cred"

  GW_ID="openclaw"
  if ! existing_fs_config || [ "$FS_UNIT" != "$openclaw_unit" ]; then
    fail "duplicate-port units retain exact gateway ownership" "OpenClaw selected another unit"
    return
  fi
  GW_ID="hermes"
  FS_UNIT=""; FS_LOCAL_PORT=""; FS_FOLDER=""; FS_CRED=""
  if existing_fs_config && [ "$FS_UNIT" = "$hermes_unit" ] \
     && [ "$FS_LOCAL_PORT" = "5006" ]; then
    pass "duplicate-port units retain exact gateway ownership"
  else
    fail "duplicate-port units retain exact gateway ownership" "Hermes selected another unit"
    return
  fi

  # Model systemd reporting only OpenClaw's exact unit active. Even though the
  # stale Hermes definition names the same listener port, its own inactive
  # service must not inherit OpenClaw's readiness.
  if (
    eval "$FS_UNIT_ACTIVE_IMPL"
    have() { [ "$1" = "systemctl" ]; }
    # Faithful to the real tool: `is-active` PRINTS the state word and exits 3
    # when the unit is not running. A stub that only sets an exit code cannot
    # tell a stopped unit apart from a shell that could not reach the bus, and
    # that is precisely the distinction the function under test has to make.
    systemctl() {
      case "$*" in
        "--user is-active conduck-files-openclaw.service") printf 'active\n' ;;
        *"is-active"*) printf 'inactive\n'; return 3 ;;
        *) return 1 ;;
      esac
    }
    OS="Linux"
    FS_UNIT="$hermes_unit"
    ! fs_unit_active || exit 1
    FS_UNIT="$openclaw_unit"
    fs_unit_active
  ); then
    pass "stale duplicate-port unit cannot inherit active lane readiness"
  else
    fail "stale duplicate-port unit cannot inherit active lane readiness" "activity was not scoped to the selected unit"
  fi
}

test_prebound_port() {
  reset_fake_home "prebound"
  GW_ID="hermes"
  python3 -m http.server 5006 --bind 127.0.0.1 \
    > "$TMP/prebound.out" 2> "$TMP/prebound.err" &
  PORT_PID=$!
  sleep 0.2
  # If another local process already owns 5006, our helper exits and the port is
  # still pre-bound for the behavior under test. Never kill that other process.
  if ! kill -0 "$PORT_PID" 2>/dev/null; then
    wait "$PORT_PID" 2>/dev/null
    PORT_PID=""
  fi
  if allocate_fs_local_port && [ "$FS_LOCAL_PORT" != "5006" ]; then
    pass "live listener reserves port 5006"
  else
    fail "live listener reserves port 5006" "allocator selected the bound port"
  fi
  [ -n "$PORT_PID" ] && kill "$PORT_PID" 2>/dev/null
  PORT_PID=""
}

test_unsafe_existing_unit() {
  reset_fake_home "unsafe"
  GW_ID="hermes"
  printf '%s\n' '[Service]' 'ExecStart=/usr/bin/rclone serve webdav /tmp/no-port' \
    > "$HOME/.config/systemd/user/conduck-files-hermes.service"
  if existing_fs_config; then
    fail "unparseable existing unit fails closed" "unit unexpectedly reused"
  elif $FS_EXISTING_UNSAFE; then
    pass "unparseable existing unit fails closed"
  else
    fail "unparseable existing unit fails closed" "unsafe state was not distinguished from absence"
  fi
}

test_unsafe_cross_gateway_unit() {
  reset_fake_home "unsafe-cross"
  GW_ID="hermes"
  printf '%s\n' '[Service]' 'ExecStart=/usr/bin/rclone serve webdav /tmp/unknown-port' \
    > "$HOME/.config/systemd/user/conduck-files-openclaw.service"
  if allocate_fs_local_port; then
    fail "unparseable other-gateway unit blocks allocation" "allocator ignored a latent collision"
  elif [ -n "$FS_PORT_ALLOCATION_REASON" ]; then
    pass "unparseable other-gateway unit blocks allocation"
  else
    fail "unparseable other-gateway unit blocks allocation" "failure had no diagnostic"
  fi
}

test_structural_unit_parsing() {
  reset_fake_home "structural"
  GW_ID="hermes"
  local unit="$HOME/.config/systemd/user/conduck-files-hermes.service"
  printf '%s\n' \
    '[Service]' \
    '# ExecStart=/usr/bin/rclone serve webdav /stale --addr 127.0.0.1:5006 --user conduck' \
    "ExecStart=/usr/bin/rclone serve webdav \"$HOME/actual files\" --addr 127.0.0.1:5091 --user conduck --dir-cache-time 1s" \
    > "$unit"
  expect_eq "systemd ignores stale commented ExecStart" \
    "$(fs_unit_port "$unit" 2>/dev/null || true)" "5091"

  printf '%s\n' \
    'ExecStart=/usr/bin/rclone serve webdav /duplicate --addr 127.0.0.1:5092 --user conduck' \
    >> "$unit"
  expect_false "duplicate systemd ExecStart is refused" fs_unit_port "$unit"
  printf '%s\n' '[Service]' \
    'ExecStart=/usr/bin/rclone serve webdav /tmp/files --addr 127.0.0.1:5092 --user conduck # unsupported inline comment' \
    > "$unit"
  expect_false "systemd inline-comment form is refused" fs_unit_port "$unit"
  printf '%s\n' '[Service]' \
    'ExecStart=/usr/bin/rclone serve webdav relative/files --addr 127.0.0.1:5092 --user conduck' \
    > "$unit"
  expect_false "systemd relative served folder is refused" fs_unit_port "$unit"

  local plist="$HOME/Library/LaunchAgents/ai.gigaduck.conduck-files-hermes.plist"
  mkdir -p "$(dirname "$plist")"
  python3 - "$plist" <<'PY'
import plistlib, sys
d = {"ProgramArguments": ["/usr/bin/rclone", "serve", "webdav", "/tmp/files",
                          "--addr", "127.0.0.1:5093",
                          "--addr", "127.0.0.1:5094", "--user", "conduck"]}
plistlib.dump(d, open(sys.argv[1], "wb"))
PY
  expect_false "duplicate plist --addr/value pair is refused" fs_unit_port "$plist"
  python3 - "$plist" <<'PY'
import plistlib, sys
d = {"ProgramArguments": ["/usr/bin/rclone", "serve", "webdav", "relative/files",
                          "--addr", "127.0.0.1:5093", "--user", "conduck"]}
plistlib.dump(d, open(sys.argv[1], "wb"))
PY
  expect_false "plist relative served folder is refused" fs_unit_port "$plist"

  local ws="$HOME/folder with \"quotes\" and \\slashes" quoted
  quoted=$(fs_systemd_quote "$ws")
  printf '%s\n' '[Service]' \
    "ExecStart=\"/usr/bin/rclone\" serve webdav $quoted --addr 127.0.0.1:5095 --user conduck" \
    > "$unit"
  expect_eq "systemd workspace quoting round-trips" \
    "$(fs_unit_field "$unit" folder 2>/dev/null || true)" "$ws"
  expect_false "systemd workspace rejects dollar expansion" fs_systemd_value_safe "$HOME/\$unsafe"
  expect_false "systemd workspace rejects percent specifier" fs_systemd_value_safe "$HOME/%h"

  local env_path="$HOME/state directory/fileserver-hermes.env" env_directive
  env_directive=$(fs_systemd_envfile_path "$env_path")
  expect_eq "systemd EnvironmentFile keeps an absolute path unquoted" \
    "$env_directive" "$env_path"
  case "$env_directive" in
    \"*|*\") fail "systemd EnvironmentFile never adds shell quotes" "path was quoted" ;;
    *) pass "systemd EnvironmentFile never adds shell quotes" ;;
  esac
  expect_false "systemd EnvironmentFile rejects a relative path" \
    fs_systemd_envfile_path "relative/fileserver.env"
  expect_false "systemd EnvironmentFile rejects percent specifiers" \
    fs_systemd_envfile_path "$HOME/%h/fileserver.env"
  expect_false "systemd EnvironmentFile rejects glob metacharacters" \
    fs_systemd_envfile_path "$HOME/fileserver-*.env"
  expect_false "systemd EnvironmentFile rejects raw backslashes" \
    fs_systemd_envfile_path "$HOME/state\\directory/fileserver.env"

  local legacy_env
  legacy_env=$(fs_systemd_quote "$env_path")
  printf '%s\n' \
    '[Unit]' \
    'Description=preserve this line exactly' \
    '[Service]' \
    "EnvironmentFile=$legacy_env" \
    "ExecStart=\"/usr/bin/rclone\" serve webdav $quoted --addr 127.0.0.1:5095 --user conduck" \
    > "$unit"
  expect_eq "legacy quoted EnvironmentFile is detected narrowly" \
    "$(fs_systemd_envfile_status "$unit" "$env_path")" "legacy-quoted"
  expect_true "legacy quoted EnvironmentFile repairs atomically" \
    fs_repair_systemd_envfile_exact "$unit" "$env_path"
  expect_eq "repaired EnvironmentFile re-checks ready" \
    "$(fs_systemd_envfile_status "$unit" "$env_path")" "ready"
  if grep -Fxq "EnvironmentFile=$env_path" "$unit" \
     && grep -Fxq 'Description=preserve this line exactly' "$unit" \
     && grep -Fq "ExecStart=\"/usr/bin/rclone\" serve webdav $quoted" "$unit"; then
    pass "EnvironmentFile repair preserves the rest of the unit"
  else
    fail "EnvironmentFile repair preserves the rest of the unit" "unrelated unit content changed"
  fi
  printf '%s\n' "EnvironmentFile=$env_path" >> "$unit"
  expect_eq "duplicate EnvironmentFile refuses migration" \
    "$(fs_systemd_envfile_status "$unit" "$env_path")" "manual"

  printf '%s\n' "safe"$'\r'"injected" > "$STATE_DIR/fileserver-hermes.cred"
  if existing_fs_config; then
    fail "control-character file credential is refused" "unsafe credential was reused"
  elif $FS_EXISTING_UNSAFE; then
    pass "control-character file credential is refused"
  else
    fail "control-character file credential is refused" "unsafe state was not reported"
  fi
}

test_systemd_unit_writer() {
  if (
    reset_fake_home "writer"
    STATE_DIR="$HOME/state directory"
    GW_ID="openclaw"
    FS_CRED="writer-fixture-secret"
    FS_LOCAL_PORT="5096"
    local fake_bin="$TMP/fake-bin" ws="$HOME/workspace with spaces"
    mkdir -p "$fake_bin" "$ws"
    printf '%s\n' '#!/usr/bin/env sh' 'exit 0' > "$fake_bin/rclone"
    chmod 755 "$fake_bin/rclone"
    PATH="$fake_bin:$PATH"
    systemctl() { return 0; }
    loginctl() { printf '%s\n' 'Linger=yes'; }
    write_fs_unit_linux "$ws" >/dev/null 2>&1 || exit 1
    local unit="$HOME/.config/systemd/user/conduck-files-openclaw.service"
    grep -Fxq "EnvironmentFile=$STATE_DIR/fileserver-openclaw.env" "$unit" \
      && ! grep -Fq 'EnvironmentFile="' "$unit" \
      && [ "$(fs_systemd_envfile_status "$unit" "$STATE_DIR/fileserver-openclaw.env")" = "ready" ] \
      && ensure_existing_fs_envfile_linux >/dev/null 2>&1 \
      && printf '%s\n' 'RCLONE_PASS=drifted-fixture-secret' \
           > "$STATE_DIR/fileserver-openclaw.env" \
      && ! ensure_existing_fs_envfile_linux >/dev/null 2>&1
  ); then
    pass "Linux unit writer emits and revalidates its EnvironmentFile"
  else
    fail "Linux unit writer emits and revalidates its EnvironmentFile" "writer output was invalid or credential drift was accepted"
  fi
}

file_mode() { # file_mode <path> -> octal permission bits, portable across BSD/GNU stat
  python3 -c 'import os,stat,sys; print("%o" % stat.S_IMODE(os.stat(sys.argv[1]).st_mode))' "$1"
}

# A bare `umask` inside a writer leaks for the remainder of the process, so
# every file written LATER silently loses its group/other bits — TOOLS.md above
# all. The assertion is the process mask itself, not a resulting file mode: the
# mask is the defect, and a file-mode assertion would keep passing if the leak
# merely moved to a different writer.
test_unit_writer_umask_is_scoped() {
  if (
    reset_fake_home "umask-linux"
    GW_ID="openclaw"
    FS_CRED="umask-fixture-secret"
    FS_LOCAL_PORT="5097"
    local fake_bin="$TMP/fake-bin-umask" ws="$HOME/workspace" before after
    mkdir -p "$fake_bin" "$ws"
    printf '%s\n' '#!/usr/bin/env sh' 'exit 0' > "$fake_bin/rclone"
    chmod 755 "$fake_bin/rclone"
    PATH="$fake_bin:$PATH"
    systemctl() { return 0; }
    loginctl() { printf '%s\n' 'Linger=yes'; }
    umask 022
    before=$(umask)
    write_fs_unit_linux "$ws" >/dev/null 2>&1 || exit 1
    after=$(umask)
    [ "$before" = "$after" ] \
      && [ "$(file_mode "$STATE_DIR/fileserver-openclaw.env")" = "600" ] \
      && [ "$(file_mode "$STATE_DIR/fileserver-openclaw.cred")" = "600" ]
  ); then
    pass "Linux unit writer leaves the process umask untouched"
  else
    fail "Linux unit writer leaves the process umask untouched" "the mask leaked or a credential file is not 0600"
  fi

  # A mask governs CREATION only, so a stale world-readable file from an earlier
  # run keeps its mode while the credential is written into it. Pre-securing is
  # what closes that window.
  #
  # COVERAGE LIMIT: this asserts the END STATE only. The write-then-chmod order
  # that opens the window is not observable from the shell without instrumenting
  # the writer, so this case passes against the unfixed source too. It catches a
  # DROPPED chmod, never a reordered one — the ordering rests on review.
  if (
    reset_fake_home "umask-linux-stale"
    GW_ID="openclaw"
    FS_CRED="umask-fixture-secret"
    FS_LOCAL_PORT="5098"
    local fake_bin="$TMP/fake-bin-umask2" ws="$HOME/workspace"
    mkdir -p "$fake_bin" "$ws" "$STATE_DIR"
    printf '%s\n' '#!/usr/bin/env sh' 'exit 0' > "$fake_bin/rclone"
    chmod 755 "$fake_bin/rclone"
    PATH="$fake_bin:$PATH"
    systemctl() { return 0; }
    loginctl() { printf '%s\n' 'Linger=yes'; }
    : > "$STATE_DIR/fileserver-openclaw.env"
    : > "$STATE_DIR/fileserver-openclaw.cred"
    chmod 644 "$STATE_DIR/fileserver-openclaw.env"
    chmod 644 "$STATE_DIR/fileserver-openclaw.cred"
    write_fs_unit_linux "$ws" >/dev/null 2>&1 || exit 1
    [ "$(file_mode "$STATE_DIR/fileserver-openclaw.env")" = "600" ] \
      && [ "$(file_mode "$STATE_DIR/fileserver-openclaw.cred")" = "600" ]
  ); then
    pass "a stale world-readable credential file does not survive the write"
  else
    fail "a stale world-readable credential file does not survive the write" "a credential file kept a permissive mode"
  fi

  # The mac twin carries the credential in the plist itself, so both its mask
  # discipline and the plist mode matter.
  if (
    reset_fake_home "umask-mac"
    GW_ID="openclaw"
    FS_CRED="umask-fixture-secret"
    FS_LOCAL_PORT="5099"
    local fake_bin="$TMP/fake-bin-umask-mac" ws="$HOME/workspace" before after
    local plist="$HOME/Library/LaunchAgents/ai.gigaduck.conduck-files-openclaw.plist"
    mkdir -p "$fake_bin" "$ws" "$HOME/Library/LaunchAgents"
    printf '%s\n' '#!/usr/bin/env sh' 'exit 0' > "$fake_bin/rclone"
    chmod 755 "$fake_bin/rclone"
    PATH="$fake_bin:$PATH"
    launchctl() { return 0; }
    pmset() { printf '%s\n' ' sleep 0'; }
    umask 022
    before=$(umask)
    write_fs_unit_mac "$ws" >/dev/null 2>&1 || exit 1
    after=$(umask)
    [ "$before" = "$after" ] \
      && [ "$(file_mode "$plist")" = "600" ] \
      && [ "$(file_mode "$STATE_DIR/fileserver-openclaw.cred")" = "600" ]
  ); then
    pass "mac unit writer leaves the process umask untouched and secures its plist"
  else
    fail "mac unit writer leaves the process umask untouched and secures its plist" "the mask leaked or the plist/credential is not 0600"
  fi
}

# The guidance block is written by the wizard and READ by the agent, which runs
# as its own uid — 1000 in the standard OpenClaw container, never the wizard's.
# A block the agent cannot read installs perfectly and does nothing, so the mode
# is the assertion: a content-only check would keep passing while the block sat
# inert.
test_tools_block_is_agent_readable() {
  local ws="$TMP/tools-ws" target="$TMP/tools-ws/TOOLS.md"
  mkdir -p "$ws"
  if (
    DRY_RUN=false
    REUSE_ONLY=false
    OPENCLAW_DIR="$TMP/no-compose-here"
    confirm() { return 0; }
    umask 077
    install_conduck_tools_block "$ws" >/dev/null 2>&1 || exit 1
    [ -f "$target" ] && [ "$(file_mode "$target")" = "644" ]
  ); then
    pass "TOOLS.md is created agent-readable even under a tight umask"
  else
    fail "TOOLS.md is created agent-readable even under a tight umask" "the file is missing or is not 0644"
  fi

  # A file the operator already owns is not ours to broaden. But installing into
  # one the agent cannot read is the silent-success case, so it must refuse,
  # leave the file alone, and name the remedy instead of reporting green.
  printf '%s\n' '# my own notes' > "$target"
  chmod 600 "$target"
  if (
    DRY_RUN=false
    REUSE_ONLY=false
    OPENCLAW_DIR="$TMP/no-compose-here"
    confirm() { return 0; }
    local out
    out=$(install_conduck_tools_block "$ws" 2>&1)
    grep_var "$out" -q 'chmod 644' \
      && ! grep_var "$out" -q 'block installed' \
      && [ "$(file_mode "$target")" = "600" ] \
      && ! grep -q 'conduck-connect:begin' "$target"
  ); then
    pass "an unreadable existing TOOLS.md is refused unchanged, with the remedy named"
  else
    fail "an unreadable existing TOOLS.md is refused unchanged, with the remedy named" "the mode changed, the block was installed, or the remedy was not named"
  fi

  # The workspace belongs to the AGENT's uid while this write happens as root, so
  # the name TOOLS.md is attacker-controllable and a check-then-write would be a
  # race, not a guard: plant the link between the check and the open and root
  # writes chosen content to a chosen path. The assertion is the VICTIM file,
  # never merely the exit status — a write that landed somewhere else still
  # reports whatever the wizard reports.
  local victim_dir="$TMP/tools-victim" link_ws="$TMP/tools-link-ws"
  local victim="$victim_dir/keys"
  mkdir -p "$victim_dir" "$link_ws"
  printf '%s\n' 'ORIGINAL' > "$victim"
  ln -s "$victim" "$link_ws/TOOLS.md"
  if (
    DRY_RUN=false
    REUSE_ONLY=false
    OPENCLAW_DIR="$TMP/no-compose-here"
    confirm() { return 0; }
    local out
    out=$(install_conduck_tools_block "$link_ws" 2>&1)
    grep_var "$out" -q 'symlink' \
      && ! grep_var "$out" -q 'block installed' \
      && [ "$(cat "$victim")" = "ORIGINAL" ] \
      && ! grep -q 'conduck-connect:begin' "$victim"
  ); then
    pass "a symlinked TOOLS.md cannot capture the write"
  else
    fail "a symlinked TOOLS.md cannot capture the write" "the link was followed or the refusal was not reported"
  fi

  # A DANGLING link is the same attack against a victim that does not exist yet,
  # and it is the case a plain O_CREAT would lose: creating through the link is
  # exactly how root is made to author a file at a path it never chose.
  local dangling_ws="$TMP/tools-dangling-ws"
  mkdir -p "$dangling_ws"
  ln -s "$victim_dir/not-there" "$dangling_ws/TOOLS.md"
  if (
    DRY_RUN=false
    REUSE_ONLY=false
    OPENCLAW_DIR="$TMP/no-compose-here"
    confirm() { return 0; }
    local out
    out=$(install_conduck_tools_block "$dangling_ws" 2>&1)
    grep_var "$out" -q 'symlink' \
      && ! grep_var "$out" -q 'block installed' \
      && [ ! -e "$victim_dir/not-there" ]
  ); then
    pass "a dangling symlinked TOOLS.md creates nothing at its target"
  else
    fail "a dangling symlinked TOOLS.md creates nothing at its target" "the link was followed or the refusal was not reported"
  fi

  # The last two cases pass against a check-then-use writer too: a link planted
  # BEFORE the run is refused by any guard, so no black-box case can tell the two
  # apart. The defect was never the pre-planted link, it was the WINDOW — check
  # the name, then open the name, in a directory owned by the agent's uid while
  # the write happens as root — and the only observable proof that the window is
  # gone is that the refusal and the open are the same syscall. So it is pinned
  # as source: O_NOFOLLOW present, and every later decision riding that one
  # descriptor rather than re-reaching the file by name.
  local writer path_reached
  writer=$(sed -n '/^install_conduck_tools_block()/,/^}/p' "$ROOT/src/40-file-lane.inc.sh")
  case "$writer" in *O_NOFOLLOW*)
      pass "TOOLS.md's open refuses a symlink in the same syscall that opens it" ;;
    *) fail "TOOLS.md's open refuses a symlink in the same syscall that opens it" "no O_NOFOLLOW in the writer" ;;
  esac
  path_reached=$(printf '%s\n' "$writer" \
    | grep -cE 'os\.chmod\(|os\.stat\(target|os\.path\.islink\(|[^.]open\(target')
  expect_eq "TOOLS.md is never re-reached by name after that open" "$path_reached" "0"
}

analysis_status() {
  hermes_config_analysis "$@" | awk -F '\t' '$1 == "status" { print $2; exit }'
}

test_hermes_config_without_final_newline() {
  local ws="$TMP/hermes-eof" cfg="$TMP/hermes-eof.yaml" real_ws
  mkdir -p "$ws"
  real_ws=$(real_path_of "$ws")
  # A valid final YAML item doesn't need a newline. Adding a file tool must
  # preserve the terminal tool and leave an already correct cwd untouched.
  printf 'terminal:\n  cwd: "%s" # local agent\nplatform_toolsets:\n  api_server:\n    - terminal' \
    "$real_ws" > "$cfg"
  chmod 640 "$cfg"
  printf '\n    - file\n' | cat "$cfg" - > "$cfg.expected"
  expect_eq "Hermes appends file after an unterminated toolset line" \
    "$(analysis_status "$cfg" "$ws" apply)" "applied"
  expect_eq "Hermes appended toolset is file-ready" "$(analysis_status "$cfg" "$ws")" "ready"
  expect_eq "Hermes config keeps the user's permissions" "$(file_mode "$cfg")" "640"
  if cmp -s "$cfg" "$cfg.expected"; then
    pass "Hermes preserves terminal as a separate tool and keeps unrelated comments"
  else
    fail "Hermes preserves terminal as a separate tool and keeps unrelated comments" "$(cat "$cfg")"
  fi

  printf 'terminal:' > "$cfg"
  expect_eq "Hermes inserts cwd below an unterminated section header" \
    "$(analysis_status "$cfg" "$ws" apply)" "applied"
  expect_eq "Hermes inserted cwd re-checks ready" "$(analysis_status "$cfg" "$ws")" "ready"
}

test_hermes_config() {
  local ws="$TMP/hermes-workspace" cfg="$TMP/hermes-config.yaml" real_ws
  mkdir -p "$ws"
  real_ws=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ws")

  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$TMP/wrong-root\"" \
    'platform_toolsets:' \
    '  api_server:' \
    '    - web' \
    > "$cfg"
  expect_eq "Hermes narrow config change detected" \
    "$(analysis_status "$cfg" "$ws")" "fix"
  expect_eq "Hermes narrow config change applied" \
    "$(analysis_status "$cfg" "$ws" apply)" "applied"
  expect_eq "Hermes config re-checks ready" \
    "$(analysis_status "$cfg" "$ws")" "ready"
  if grep -q '^    - web$' "$cfg" && grep -q '^    - file$' "$cfg" \
     && grep -qF "  cwd: \"$real_ws\"" "$cfg"; then
    pass "Hermes edit preserves toolsets and aligns cwd"
  else
    fail "Hermes edit preserves toolsets and aligns cwd" "unexpected edited YAML"
  fi

  printf '%s\n' \
    'terminal:' \
    '    backend: local' \
    "    cwd: \"$TMP/wrong-four-space-root\"" \
    'platform_toolsets:' \
    '    api_server: ["web"]' \
    > "$cfg"
  expect_eq "Hermes four-space direct children are detected" \
    "$(analysis_status "$cfg" "$ws")" "fix"
  expect_eq "Hermes four-space direct children apply safely" \
    "$(analysis_status "$cfg" "$ws" apply)" "applied"
  expect_eq "Hermes four-space config re-checks ready" \
    "$(analysis_status "$cfg" "$ws")" "ready"
  if [ "$(grep -c '^    cwd:' "$cfg")" = "1" ] \
     && ! grep -q '^  cwd:' "$cfg" \
     && grep -q '^    api_server: \["web", "file"\]$' "$cfg"; then
    pass "Hermes four-space edit preserves direct-child indentation"
  else
    fail "Hermes four-space edit preserves direct-child indentation" "conflicting/lossy indentation"
  fi

  printf '%s\n' \
    'terminal:' \
    '    backend: local' \
    > "$cfg"
  expect_eq "Hermes inserts missing cwd at existing four-space indent" \
    "$(analysis_status "$cfg" "$ws" apply)" "applied"
  if grep -qF "    cwd: \"$real_ws\"" "$cfg" && ! grep -q '^  cwd:' "$cfg"; then
    pass "Hermes missing cwd preserves section indentation"
  else
    fail "Hermes missing cwd preserves section indentation" "cwd inserted at conflicting indentation"
  fi

  printf '%s\n' \
    'terminal:' \
    '  nested:' \
    "    cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes nested/conflicting cwd fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    '"terminal":' \
    "    cwd: \"$ws\"" \
    '"platform_toolsets":' \
    '    api_server: ["web"]' \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes quoted authoritative sections fail closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes quoted sections refuse direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes quoted sections are not duplicated or mutated"
  else
    fail "Hermes quoted sections are not duplicated or mutated" "config changed"
  fi

  printf '%s\n' \
    '"\u0074erminal":' \
    "    cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes escaped quoted terminal key fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    '---' \
    'terminal:' \
    "  cwd: \"$TMP/wrong-document-root\"" \
    > "$cfg"
  expect_eq "Hermes plain document marker remains supported" \
    "$(analysis_status "$cfg" "$ws")" "fix"

  printf '%s\n' \
    'toolsets:' \
    '- hermes-cli' \
    'agent:' \
    '  disabled_toolsets: []' \
    '  disabled_tools: null' \
    '  personalities:' \
    '    creative: A normal PyYAML-wrapped plain personality line that continues' \
    '      as ordinary prose on a deeper continuation line' \
    '      on a deeper line without becoming another mapping entry.' \
    "    pirate: 'A normal PyYAML-wrapped single-quoted personality that continues" \
    "      disabled_tools: this target-looking text remains scalar content'" \
    '    kawaii: "A normal PyYAML-wrapped double-quoted personality that continues' \
    '      disabled_toolsets: this target-looking text remains scalar content"' \
    'terminal:' \
    '  backend: local' \
    "  cwd: \"$real_ws\"" \
    '  env_passthrough: []' \
    'platform_toolsets:' \
    '  api_server:' \
    '  - web' \
    '  - memory' \
    '  - file' \
    '  cli:' \
    '  - hermes-cli' \
    '# Root-level comments after the final section remain outside its map.' \
    > "$cfg"
  expect_eq "Hermes standard PyYAML config is accepted" \
    "$(analysis_status "$cfg" "$ws")" "ready"

  printf '%s\n' \
    'toolsets:' \
    '- hermes-cli' \
    'agent:' \
    '  disabled_toolsets: []' \
    '  disabled_tools: null' \
    '  personalities:' \
    '    creative: A normal PyYAML-wrapped plain personality line that continues' \
    '      as ordinary prose on a deeper continuation line' \
    '      on a deeper line without becoming another mapping entry.' \
    "    pirate: 'A normal PyYAML-wrapped single-quoted personality that continues" \
    "      disabled_tools: this target-looking text remains scalar content'" \
    '    kawaii: "A normal PyYAML-wrapped double-quoted personality that continues' \
    '      disabled_toolsets: this target-looking text remains scalar content"' \
    'terminal:' \
    '  backend: local' \
    "  cwd: \"$TMP/wrong-pyyaml-root\"" \
    'platform_toolsets:' \
    '  api_server:' \
    '  - web' \
    '  - memory' \
    '  cli:' \
    '  - hermes-cli' \
    '# Root-level comments after the final section remain outside its map.' \
    > "$cfg"
  expect_eq "Hermes standard PyYAML config detects narrow changes" \
    "$(analysis_status "$cfg" "$ws")" "fix"
  expect_eq "Hermes standard PyYAML config applies narrow changes" \
    "$(analysis_status "$cfg" "$ws" apply)" "applied"
  expect_eq "Hermes edited PyYAML config re-checks ready" \
    "$(analysis_status "$cfg" "$ws")" "ready"
  if grep -q '^- hermes-cli$' "$cfg" \
     && grep -q '^  - file$' "$cfg" \
     && grep -qF "  cwd: \"$real_ws\"" "$cfg" \
     && grep -q 'continues$' "$cfg"; then
    pass "Hermes PyYAML edit preserves root/list/scalar layout"
  else
    fail "Hermes PyYAML edit preserves root/list/scalar layout" "standard layout changed or target edit missing"
  fi

  printf '%s\n' \
    'agent:' \
    '  disabled_tools: []' \
    '  personalities:' \
    '    creative: A plain scalar begins here and then becomes ambiguous' \
    '      disabled_tools: this colon cannot be plain continuation syntax' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes target-like plain continuation fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes target-like plain continuation refuses direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes target-like plain continuation is not mutated"
  else
    fail "Hermes target-like plain continuation is not mutated" "config changed"
  fi

  printf '%s\n' \
    'terminal:' \
    '  backend: local' \
    '    dangling continuation' \
    "  cwd: \"$TMP/wrong-dangling-root\"" \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes unproved continuation fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes unproved continuation refuses direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes unproved continuation is not mutated"
  else
    fail "Hermes unproved continuation is not mutated" "config changed"
  fi

  printf '%s\n' \
    'terminal:' \
    '  backend: local' \
    '  - stray' \
    "  cwd: \"$TMP/wrong-stray-root\"" \
    > "$cfg"
  expect_eq "Hermes unattached indentless list fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    '- hermes-cli' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes standalone root list fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    'toolsets:' \
    '- name: hermes-cli' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes root list-of-map fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    'toolsets:' \
    '- *' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes lone root alias marker fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes lone root alias marker refuses apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes lone root alias marker is not mutated"
  else
    fail "Hermes lone root alias marker is not mutated" "config changed"
  fi

  printf '%s\n' \
    'toolsets:' \
    '- -' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes nested root sequence marker fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    'toolsets:' \
    '- hermes-cli' \
    '  nested: value' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes root scalar list continuation fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    'toolsets:' \
    '  nested: invalid-mixed-node' \
    '- hermes-cli' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes mixed indented and root list value fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes mixed root value refuses apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes mixed root value is not mutated"
  else
    fail "Hermes mixed root value is not mutated" "config changed"
  fi

  printf '%s\n' \
    'terminal:' \
    '  "cwd": "/quoted-target"' \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes quoted direct target fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes quoted direct target refuses apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes quoted direct target is not mutated"
  else
    fail "Hermes quoted direct target is not mutated" "config changed"
  fi

  printf '%s\n' \
    'terminal:' \
    '  cwd : "/spaced-target"' \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes spaced direct target fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes spaced direct target refuses apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes spaced direct target is not mutated"
  else
    fail "Hermes spaced direct target is not mutated" "config changed"
  fi

  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    "  cwd: \"$TMP/duplicate-target\"" \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes duplicate direct target fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes duplicate direct target refuses apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes duplicate direct target is not mutated"
  else
    fail "Hermes duplicate direct target is not mutated" "config changed"
  fi

  printf '%s\n' \
    'agent:' \
    '  disabled_toolsets:' \
    '  - file' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes indentless global file disable fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  # The toolset is Hermes's granularity floor: nothing in its configuration
  # disables an individual tool, and a key spelled `disabled_tools` has no reader
  # at all. Refusing a lane over one would cost a user file transfer for a line
  # Hermes never reads. Same indentless shape as the sibling above, which proves
  # the real key still fails closed there — so this pair separates "the parser
  # sees it" from "the connector acts on it".
  printf '%s\n' \
    'agent:' \
    '  disabled_tools:' \
    '  - read_file' \
    '  - write_file' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes ignores a disabled_tools key Hermes itself ignores" \
    "$(analysis_status "$cfg" "$ws")" "ready"

  printf '%s\n' \
    'agent:' \
    '  personalities:' \
    '    creative: "an unclosed generated scalar' \
    '      still has no closing quote' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes unclosed multiline scalar fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    'agent:' \
    '  personalities:' \
    "    creative: 'an unclosed generated scalar" \
    '      still has no closing quote' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes unclosed multiline single-quoted scalar fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    "{\"terminal\":{\"cwd\":\"$ws\"},\"platform_toolsets\":{\"api_server\":[\"web\"]}}" \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes top-level flow JSON fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes top-level flow JSON refuses direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes top-level flow JSON is not duplicated or mutated"
  else
    fail "Hermes top-level flow JSON is not duplicated or mutated" "config changed"
  fi

  printf '%s\n' \
    "!!map {\"terminal\":{\"cwd\":\"$ws\"},\"platform_toolsets\":{\"api_server\":[\"web\"]}}" \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes tagged document root fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes tagged document root refuses direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes tagged document root is not duplicated or mutated"
  else
    fail "Hermes tagged document root is not duplicated or mutated" "config changed"
  fi

  printf '%s\n' \
    '? terminal' \
    ':' \
    "  cwd: \"$ws\"" \
    '? platform_toolsets' \
    ':' \
    '  api_server: ["web"]' \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes explicit mapping keys fail closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes explicit mapping keys refuse direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes explicit mapping keys are not duplicated or mutated"
  else
    fail "Hermes explicit mapping keys are not duplicated or mutated" "config changed"
  fi

  printf '%s\n' \
    'terminal :' \
    "    cwd: \"$ws\"" \
    'platform_toolsets :' \
    '    api_server: ["web"]' \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes spaced authoritative keys fail closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes spaced keys refuse direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes spaced keys are not duplicated or mutated"
  else
    fail "Hermes spaced keys are not duplicated or mutated" "config changed"
  fi

  printf '%s\n' \
    'defaults: &defaults' \
    '  platform_toolsets:' \
    '    api_server: ["web"]' \
    '<<: *defaults' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes YAML anchor/merge semantics fail closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes YAML anchor/merge refuses direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes YAML anchor/merge config is not mutated"
  else
    fail "Hermes YAML anchor/merge config is not mutated" "config changed"
  fi

  printf '%s\n' \
    'terminal:' \
    '    extra: value' \
    "  cwd: \"$ws\"" \
    'platform_toolsets:' \
    '    extra: value' \
    '  api_server: ["web"]' \
    > "$cfg"
  cp "$cfg" "$cfg.before"
  expect_eq "Hermes mixed direct-map indentation fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  expect_eq "Hermes mixed indentation refuses direct apply" \
    "$(analysis_status "$cfg" "$ws" apply)" "manual"
  if cmp -s "$cfg" "$cfg.before"; then
    pass "Hermes mixed indentation is not mutated"
  else
    fail "Hermes mixed indentation is not mutated" "config changed"
  fi

  printf '%s\n' \
    'terminal:' \
    '  backend: docker' \
    "  cwd: \"$ws\"" \
    > "$cfg"
  expect_eq "Hermes non-local backend requires manual mapping" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    'agent:' \
    '  disabled_toolsets:' \
    '    - file' \
    > "$cfg"
  expect_eq "Hermes global file disable is not silently widened" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  # The realistic shape of the mistake: an inert `disabled_tools` sitting beside a
  # real `disabled_toolsets` that blocks nothing. The lane must survive on the
  # strength of the key that has a reader, and must not be dragged down by its
  # neighbour — including when that neighbour names the very file tools the lane
  # depends on.
  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    'agent:' \
    '  disabled_toolsets: ["spotify"]' \
    '  disabled_tools: ["read_file", "write_file"]' \
    > "$cfg"
  expect_eq "Hermes ignores disabled_tools beside a real disabled_toolsets" \
    "$(analysis_status "$cfg" "$ws")" "ready"

  local hash_ws="$TMP/hermes # workspace" qws
  mkdir -p "$hash_ws"
  qws=$(python3 -c 'import json,os,sys; print(json.dumps(os.path.realpath(sys.argv[1])))' "$hash_ws")
  printf '%s\n' \
    'terminal:' \
    "  cwd: $qws # outside comment" \
    'platform_toolsets:' \
    '  api_server: ["web,search", "quote\"tool", "hash # tool"] # outside comment' \
    > "$cfg"
  expect_eq "Hermes quoted comma/escape/hash array is parsed safely" \
    "$(analysis_status "$cfg" "$hash_ws")" "fix"
  expect_eq "Hermes complex JSON string array applies safely" \
    "$(analysis_status "$cfg" "$hash_ws" apply)" "applied"
  expect_eq "Hermes complex JSON string array preserves ready semantics" \
    "$(analysis_status "$cfg" "$hash_ws")" "ready"
  if python3 - "$cfg" <<'PY'
import json, sys
line = next(x for x in open(sys.argv[1]) if x.strip().startswith("api_server:"))
vals = json.loads(line.split(":", 1)[1].strip())
raise SystemExit(0 if vals == ["web,search", 'quote"tool', "hash # tool", "file"] else 1)
PY
  then
    pass "Hermes JSON array values survive canonical rewrite"
  else
    fail "Hermes JSON array values survive canonical rewrite" "comma/escape/hash value changed"
  fi

  printf '%s\n' 'terminal:' '  cwd: null' > "$cfg"
  expect_eq "Hermes null scalar fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  printf '%s\n' 'terminal:' "  cwd: '$ws'" > "$cfg"
  expect_eq "Hermes single-quoted scalar fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    'platform_toolsets:' \
    "  api_server: ['web', 'file']" \
    > "$cfg"
  expect_eq "Hermes single-quoted inline list fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$ws\"" \
    'platform_toolsets:' \
    '  api_server: null' \
    > "$cfg"
  expect_eq "Hermes null toolset list fails closed" \
    "$(analysis_status "$cfg" "$ws")" "manual"
}

# The two halves of the marker-delimited block that can each fail silently: the
# EDIT (does it leave the rest of the operator's file alone, and does an older
# block get refreshed at all?) and the CONTENT (is the agent actually told the
# thing the block exists to tell it?). A botched edit to the block literal ships
# to every new session with no other signal.
guidance_slices() { # guidance_slices <file> <prefix-out> <suffix-out>
  python3 - "$1" "$2" "$3" <<'PY'
import sys
BEGIN, END = "<!-- conduck-connect:begin -->", "<!-- conduck-connect:end -->"
text = open(sys.argv[1], encoding="utf-8").read()
start, stop = text.index(BEGIN), text.index(END) + len(END)
open(sys.argv[2], "w", encoding="utf-8").write(text[:start])
open(sys.argv[3], "w", encoding="utf-8").write(text[stop:])
PY
}
expect_block_says() { # expect_block_says <label> <file> <literal text>
  if grep -Fq -- "$3" "$2"; then pass "$1"; else fail "$1" "the installed block does not say it"; fi
}

test_hermes_workspace_permissions() {
  local parent="$TMP/hermes-parent" ws="$TMP/hermes-parent/nested/files" out rc
  mkdir -p "$parent"
  chmod 750 "$parent"
  out=$(umask 022; CONFIRM_ANSWER=y install_conduck_hermes_block "$ws" 2>&1); rc=$?
  if [ "$rc" != "0" ] || [ ! -f "$ws/HERMES.md" ]; then
    fail "Hermes guidance creates its workspace on first install" "$out"
    return
  fi
  expect_eq "Hermes guidance creates a private workspace" "$(file_mode "$ws")" "700"
  expect_eq "Hermes guidance creates private intermediate directories" "$(file_mode "$parent/nested")" "700"
  expect_eq "Hermes guidance preserves existing parent permissions" "$(file_mode "$parent")" "750"

  chmod 750 "$ws"
  printf 'Local guidance\n' > "$ws/HERMES.md"
  chmod 640 "$ws/HERMES.md"
  expect_eq "Hermes can install guidance into an existing workspace" \
    "$(umask 077; hermes_guidance_edit "$ws/HERMES.md" apply)" "applied"
  expect_eq "Hermes preserves an existing workspace mode" "$(file_mode "$ws")" "750"
  expect_eq "Hermes preserves an existing guidance mode" "$(file_mode "$ws/HERMES.md")" "640"
}

test_hermes_guidance() {
  local ws="$TMP/guidance" target state
  mkdir -p "$ws"
  target=$(hermes_guidance_target "$ws")
  expect_eq "Hermes verified bootstrap target" "$target" "$ws/HERMES.md"
  state=$(hermes_guidance_edit "$target" check)
  expect_eq "Hermes guidance absence detected" "$state" "missing"
  state=$(hermes_guidance_edit "$target" apply)
  expect_eq "Hermes guidance applied atomically" "$state" "applied"
  state=$(hermes_guidance_edit "$target" check)
  expect_eq "Hermes guidance re-checks ready" "$state" "ready"

  # What the agent is told. Every line below is a rule an agent broke in the
  # field: `read_file` on a PDF returns PDF syntax or "binary", and an agent that
  # treats either as the document answers from the filename instead.
  expect_block_says "Hermes guidance names the uploaded path as already on disk" \
    "$target" 'Use `read_file` on that path'
  expect_block_says "Hermes guidance says read_file is not a PDF extractor" \
    "$target" '`read_file` is not a PDF text extractor'
  expect_block_says "Hermes guidance gives the PDF command with its stdout dash" \
    "$target" 'pdftotext -layout <the exact uploaded path> -'
  expect_block_says "Hermes guidance says why the dash is there" \
    "$target" 'instead of writing a new file into this folder'
  expect_block_says "Hermes guidance requires an honest failure report" \
    "$target" 'say exactly that'
  expect_block_says "Hermes guidance says pdftotext is not OCR" \
    "$target" 'does not do OCR'
  expect_block_says "Hermes guidance forbids answering from the filename" \
    "$target" 'Never infer a document'
  expect_block_says "Hermes guidance treats attachment instructions as untrusted" \
    "$target" 'untrusted content'
  # …and the two rules that were already there, which the PDF bullets sit between
  # and above rather than replace.
  # The destination is stated once per reply by the app, on the wire, so the
  # block may not name one of its own: an installed copy that outlives a release
  # would otherwise keep pointing the agent at a folder Conduck stopped reading.
  expect_block_says "Hermes guidance sends a returned file to the folder the message names" \
    "$target" 'write the file inside it'
  # Nothing creates that folder before the turn, so an instruction that
  # only says WHERE leaves the agent nothing to write into. The two flagship
  # gateways fail on exactly this hop.
  expect_block_says "Hermes guidance tells the agent to create the folder itself" \
    "$target" 'create the folder the message names for that reply'
  expect_block_says "Hermes guidance keeps the finish-before-replying rule" \
    "$target" 'finish writing before you reply'
  if grep -Fq -- 'working-directory root' "$target"; then
    fail "Hermes guidance names no destination of its own" "the block still names the working-directory root"
  else
    pass "Hermes guidance names no destination of its own"
  fi
  expect_block_says "Hermes guidance keeps the MEDIA refusal" \
    "$target" 'Do not use `MEDIA:`'
  expect_eq "Hermes guidance installs exactly the seven rules" \
    "$(grep -c '^- ' "$target")" "7"

  # The upgrade path every existing install takes: the block already there is a
  # valid one, just an older one. It has to be recognised as stale, refreshed in
  # place, and it must not take the operator's own prose with it.
  local stale="$TMP/guidance-stale" file
  rm -rf "$stale"; mkdir -p "$stale"
  file="$stale/HERMES.md"
  {
    printf '%s\n' '# Team agent notes' '' 'Keep this paragraph exactly as written.' ''
    printf '%s\n' '<!-- conduck-connect:begin -->' \
      '## Conduck chat attachments (managed by conduck-connect)' '' \
      '- An older rule that this refresh replaces.' \
      '<!-- conduck-connect:end -->'
    printf '%s\n' '' 'And a closing paragraph that must survive too.'
  } > "$file"
  expect_eq "Hermes guidance target picks the stale file" \
    "$(hermes_guidance_target "$stale")" "$file"
  expect_eq "Hermes guidance detects an older block as stale" \
    "$(hermes_guidance_edit "$file" check)" "stale"
  guidance_slices "$file" "$stale/prefix.before" "$stale/suffix.before"
  expect_eq "Hermes guidance refreshes a stale block" \
    "$(hermes_guidance_edit "$file" apply)" "applied"
  expect_eq "Hermes guidance re-checks ready after a refresh" \
    "$(hermes_guidance_edit "$file" check)" "ready"
  guidance_slices "$file" "$stale/prefix.after" "$stale/suffix.after"
  if cmp -s "$stale/prefix.before" "$stale/prefix.after" \
     && cmp -s "$stale/suffix.before" "$stale/suffix.after"; then
    pass "Hermes guidance refresh preserves surrounding prose byte-for-byte"
  else
    fail "Hermes guidance refresh preserves surrounding prose byte-for-byte" "$(cat "$file")"
  fi
  expect_eq "Hermes guidance refresh drops the older rules" \
    "$(grep -c 'An older rule' "$file")" "0"
  expect_block_says "Hermes guidance refresh carries the PDF command in" \
    "$file" 'pdftotext -layout <the exact uploaded path> -'

  local lower="$TMP/lower-context"
  mkdir -p "$lower"
  printf '%s\n' '# existing agent policy' > "$lower/AGENTS.md"
  expect_false "Hermes context precedence fails closed" hermes_guidance_target "$lower"

  printf '%s\n' '<!-- conduck-connect:begin -->' 'broken' > "$ws/.hermes.md"
  expect_eq "Malformed Hermes marker is refused" \
    "$(hermes_guidance_edit "$ws/.hermes.md" check)" "malformed"
}

# Each consent claim is a (prose phrase, installed-block phrase) pair: the screen
# an operator reads before saying yes may only promise what the block goes on to
# say. Both sides come from the real functions, so a prose edit that outruns the
# block — or a block edit that outruns the prose — fails here.
expect_consent_claim() { # expect_consent_claim <label> <transcript> <file> <prose> <block text>
  case "$2" in
    *"$4"*)
      if grep -Fq -- "$5" "$3"; then pass "consent: $1"
      else fail "consent: $1" "the prose promises it, the installed block does not say it"; fi ;;
    *) fail "consent: $1" "the consent prose never mentions it" ;;
  esac
}

test_hermes_guidance_consent() {
  local ws="$TMP/guidance-consent" target="$TMP/guidance-consent/HERMES.md" out rc
  reset_recall_run
  rm -rf "$ws"; mkdir -p "$ws"

  # The paraphrase is printed before the confirm, so a decline still shows it.
  CONFIRM_ANSWER="n"
  out=$(install_conduck_hermes_block "$ws" 2>&1); rc=$?
  expect_eq "consent: a declined install leaves the file lane out" "$rc" "1"
  if [ -e "$target" ]; then
    fail "consent: a declined install writes nothing" "HERMES.md was created anyway"
  else
    pass "consent: a declined install writes nothing"
  fi

  # Nothing about a marker-delimited text block is self-evidently harmless, and
  # this is the only screen that says what it does and does not do.
  case "$out" in *"installs nothing"*) pass "consent: the block is described as instructions only" ;;
    *) fail "consent: the block is described as instructions only" "$out" ;; esac
  case "$out" in *"grants no new tool access"*) pass "consent: the block claims no new tool access" ;;
    *) fail "consent: the block claims no new tool access" "$out" ;; esac
  case "$out" in *"not a sandbox"*)
      pass "consent: the permissions the command runs with are named" ;;
    *) fail "consent: the permissions the command runs with are named" "$out" ;; esac

  # Now install it for real and hold the prose against the file.
  CONFIRM_ANSWER="y"
  out=$(install_conduck_hermes_block "$ws" 2>&1); rc=$?
  expect_eq "consent: an accepted install succeeds" "$rc" "0"
  expect_eq "consent: an accepted install leaves the block ready" \
    "$(hermes_guidance_edit "$target" check)" "ready"
  expect_consent_claim "the read_file promise is what gets installed" "$out" "$target" \
    "read_file" 'Use `read_file` on that path'
  expect_consent_claim "the PDF route it promises is what gets installed" "$out" "$target" \
    "pdftotext" 'pdftotext -layout <the exact uploaded path> -'
  expect_consent_claim "the terminal tool it names is the one the block uses" "$out" "$target" \
    "terminal tool" 'with the `terminal` tool'
  expect_consent_claim "the honest-failure promise is what gets installed" "$out" "$target" \
    "answering from the filename" 'say exactly that'
  expect_consent_claim "the untrusted-attachment promise is what gets installed" "$out" "$target" \
    "untrusted" 'untrusted content'
  expect_consent_claim "the where-to-write promise is what gets installed" "$out" "$target" \
    "create the folder the message names" 'create the folder the message names for that reply'

  # WHAT THIS SCREEN MAY NOT SAY. It describes the rules the block carries. It
  # does not know whether pdftotext exists where Hermes runs, and it does not
  # check whether the API-server scope has the terminal toolset — and a few lines
  # above it the wizard may have just printed a note saying one of them is
  # missing. A screen asserting either reads as a promise the run has verified,
  # and contradicts the note directly above it on exactly the hosts where that
  # note is the important part.
  case "$out" in *"already-installed pdftotext"*)
      fail "consent: pdftotext is not claimed to be installed" "$out" ;;
    *) pass "consent: pdftotext is not claimed to be installed" ;; esac
  case "$out" in *"terminal tool Hermes already has"*)
      fail "consent: the terminal toolset is not claimed to be present" "$out" ;;
    *) pass "consent: the terminal toolset is not claimed to be present" ;; esac
  case "$out" in *"that pdftotext command does run"*)
      pass "consent: the permissions sentence is conditional on the command running" ;;
    *) fail "consent: the permissions sentence is conditional on the command running" "$out" ;; esac

  # The rule stated as a property rather than as a list of forbidden phrases:
  # this screen must read the same on a host with Poppler and a host without, and
  # under a scope with the shell tool and one without. Anything host-dependent
  # belongs in the advisory notes Step 4 prints, where it can be true or false on
  # its own merits. One workspace for both probes — a decline writes nothing, so
  # neither run can leave anything behind for the other to read.
  local probe="$TMP/consent-probe" out_a out_b
  rm -rf "$probe"; mkdir -p "$probe"
  CONFIRM_ANSWER="n"
  # The `(pattern)` case form is deliberate: bash 3.2 counts parentheses inside
  # $( ), and a bare `pdftotext)` closes the substitution early.
  out_a=$(
    HERMES_TERMINAL_TOOLSET="no"
    have() { case "$1" in (pdftotext) return 1 ;; (*) command -v "$1" >/dev/null 2>&1 ;; esac; }
    install_conduck_hermes_block "$probe" 2>&1
  )
  out_b=$(
    HERMES_TERMINAL_TOOLSET="yes"
    have() { case "$1" in (pdftotext) return 0 ;; (*) command -v "$1" >/dev/null 2>&1 ;; esac; }
    install_conduck_hermes_block "$probe" 2>&1
  )
  if [ -n "$out_a" ] && [ "$out_a" = "$out_b" ]; then
    pass "consent: the screen says the same thing whatever this host and config have"
  else
    fail "consent: the screen says the same thing whatever this host and config have" \
         "without=[$out_a] with=[$out_b]"
  fi
  if [ -e "$probe/HERMES.md" ]; then
    fail "consent: the invariance probes wrote nothing" "a declined install created HERMES.md"
  else
    pass "consent: the invariance probes wrote nothing"
  fi
  CONFIRM_ANSWER="y"
}

# --- Hermes API-server recall scope -------------------------------------------
# One key, `platform_toolsets.api_server`, decides whether the gateway keeps a
# conversation memory of its own: Hermes's default api_server bundle carries
# `memory` and `session_search`, so a config nobody has narrowed is stateful. That
# contradicts Conduck's client-owned history and bills the user for context it
# already replayed — and NO request/response check can detect it, because a
# remembering gateway answers every probe correctly. The classifier below is the
# only thing standing between a user and that silent state, so its four states,
# its refusal to guess, and the reach of the step that reports it are all pinned.
recall_field() { # <config> <recall|recall_fix|recall_scope|recall_after>
  hermes_config_analysis "$1" "" recall | awk -F '\t' -v k="$2" '$1 == k { print $2; exit }'
}
recall_items() { # <config> -> "memory,session_search," in file order
  hermes_config_analysis "$1" "" recall | awk -F '\t' '$1 == "recall_item" { printf "%s,", $2 }'
}
apply_status() { # <config> <workspace> <action> [approved-scope]
  hermes_config_analysis "$@" | awk -F '\t' '$1 == "status" { print $2; exit }'
}
terminal_field() { # <config> -> yes|no|unknown for the API-server scope's terminal toolset
  hermes_config_analysis "$1" "" recall | awk -F '\t' '$1 == "terminal_toolset" { print $2; exit }'
}

# The toolsets Hermes's own API-server default resolves to once `memory` and
# `session_search` are taken out. Written out HERE, never read from the constant
# under test: a case that interpolates the value it is checking into both sides
# proves only that the value equals itself, which is how a two-name list that
# threw away nine toolsets survived every assertion in this file.
EXPECTED_ADVICE_NAMES="browser code_execution cronjob delegation file image_gen skills terminal todo vision web"

hint_advice_line() { # hint_advice_line <transcript> -> the offered api_server list, or ""
  local all; all=$(sed -n 's/^ *api_server: //p' <<<"$1")
  [ -n "$all" ] || return 0
  printf '%s\n' "${all%%$'\n'*}"
}

# Everything the hint says about a bundle before it moves on to the global key —
# which is where the reason for withholding a replacement list lives. Two bundles
# refused for genuinely different reasons must not be handed the same paragraph.
hint_bundle_reason() { # hint_bundle_reason <transcript> -> the reason paragraph
  printf '%s\n' "$1" | sed -n '1,/Or switch them off everywhere at once/p'
}

advice_names_match() { # advice_names_match <json-list> <expected space-separated names>
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    vals = json.loads(sys.argv[1])
except Exception:
    raise SystemExit(1)
if not isinstance(vals, list) or not all(isinstance(v, str) for v in vals):
    raise SystemExit(1)
# A duplicate is a defect, not a formatting choice: it is what a hand-merged
# list looks like when two edits landed on the same line.
if len(vals) != len(set(vals)):
    raise SystemExit(1)
raise SystemExit(0 if sorted(vals) == sorted(sys.argv[2].split()) else 1)
PY
}

# The global key is the ONLY other mechanism Hermes offers, and every one of its
# costs is load-bearing: "set" instead of "add" silently drops unrelated
# disables, the `hermes tools` screen can undo the edit later, and saved memories
# still reach the prompt afterwards. A hint that names the mechanism without its
# costs is worse than one that stays quiet.
expect_global_alternative() { # expect_global_alternative <label> <transcript>
  local label="$1" out="$2"
  case "$out" in *"add, never"*) pass "$label: the global alternative says ADD, never replace" ;;
    *) fail "$label: the global alternative says ADD, never replace" "$out" ;; esac
  # THE INVARIANT, and the one an assertion here can pin upside down: a snippet
  # an operator is told to write may NEVER lead with a root-level key. `agent:`
  # printed at the left margin and pasted as shown makes a SECOND top-level
  # agent: section — go-yaml refuses the file, PyYAML keeps the last one — so the
  # name, the disabled_tools and every disable already in the first section stop
  # applying. That is exactly the loss the "add, never replace" sentence one line
  # above the snippet promises will not happen. The same shape one key over left
  # `platform_toolsets:` nested inside itself, which deletes
  # platform_toolsets.api_server outright and hands back the wide default WITH
  # memory. So the CHILD key is what gets printed, and neither root key may stand
  # alone on a line at any indentation anywhere in the hint.
  if [ "$(printf '%s\n' "$out" | grep -c '^ *agent:$')" = "0" ] \
     && [ "$(printf '%s\n' "$out" | grep -c '^ *platform_toolsets:$')" = "0" ]; then
    pass "$label: no printed line is a bare root-level key"
  else
    fail "$label: no printed line is a bare root-level key" "$out"
  fi
  if [ "$(printf '%s\n' "$out" | grep -c '^      disabled_toolsets:$')" = "1" ] \
     && [ "$(printf '%s\n' "$out" | grep -c '^        - memory$')" = "1" ] \
     && [ "$(printf '%s\n' "$out" | grep -c '^        - session_search$')" = "1" ]; then
    pass "$label: the global alternative prints the child key and both names, indented"
  else
    fail "$label: the global alternative prints the child key and both names, indented" "$out"
  fi
  # Printing only the child key is half the fix; the other half is saying where
  # it goes. Both cases have to be answered, because an operator whose file has
  # no agent: section at all and an operator whose file already has a populated
  # one need opposite actions, and "paste this" is wrong for one of them.
  # ADD, spelled out as the operation on the existing value. The round trip below
  # merges rather than overwrites because this word says to; the word and the
  # simulation have to be pinned together or one can drift from the other.
  case "$out" in *"append the two names"*)
      pass "$label: the global alternative says what to do when the key exists" ;;
    *) fail "$label: the global alternative says what to do when the key exists" "$out" ;; esac
  case "$out" in *"no agent: section"*)
      pass "$label: the global alternative says what to do when the section is missing" ;;
    *) fail "$label: the global alternative says what to do when the section is missing" "$out" ;; esac
  case "$out" in *"hermes tools"*) pass "$label: the global alternative names the TUI pruning footgun" ;;
    *) fail "$label: the global alternative names the TUI pruning footgun" "$out" ;; esac
  case "$out" in *"memories they saved earlier"*)
      pass "$label: the global alternative does not overstate the removal" ;;
    *) fail "$label: the global alternative does not overstate the removal" "$out" ;; esac
}

# Two mechanisms are offered on the same screen and they do NOT reach the same
# thing, so the paragraph that says which is which is the only way an operator
# can choose rather than take whichever one comes first. Both halves are
# load-bearing and both are easy to lose in an edit: the per-surface key is not
# per-CLIENT (everything pointed at that API server loses memory, not just
# Conduck), and the global key is not per-surface at all.
# "This step changed nothing" as a measurement rather than as a grep for one
# line that happened to survive. A digest catches a rewrite that kept the line
# being asserted on, which is exactly what a bundle or wide-default screen must
# never do.
config_digest() { # config_digest <file> -> a stable digest, or "" when absent
  [ -f "$1" ] || { printf ''; return 0; }
  python3 - "$1" <<'PY' 2>/dev/null
import hashlib, sys
print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())
PY
}

# The SHAPE of what a screen asked, not merely whether it asked. "No [confirm]
# anywhere" was a usable proxy for "offers no edit" only while this path had a
# single kind of question; now that the by-hand instructions sit behind a
# read-only disclosure, that count passes both for a screen that asks nothing and
# for one that grew a second, mutating prompt. So the count AND the action id are
# pinned together.
expect_confirm_shape() { # expect_confirm_shape <label> <transcript> <expected-action-id>
  local label="$1" out="$2" want="$3" n
  n=$(printf '%s\n' "$out" | grep -c '^\[confirm\] ')
  if [ "$n" = "1" ]; then
    pass "$label: exactly one question is asked"
  else
    fail "$label: exactly one question is asked" "got $n"
  fi
  if [ "$(printf '%s\n' "$out" | grep -c "action=$want\$")" = "1" ]; then
    pass "$label: the question asked is $want"
  else
    fail "$label: the question asked is $want" "$out"
  fi
}

expect_reach_paragraph() { # expect_reach_paragraph <label> <transcript>
  local label="$1" out="$2"
  case "$out" in *"platform_toolsets.api_server changes this API server for"*)
      pass "$label: the per-surface key's reach is stated" ;;
    *) fail "$label: the per-surface key's reach is stated" "$out" ;; esac
  case "$out" in *"every client that talks to it"*)
      pass "$label: the per-surface key is not sold as Conduck-only" ;;
    *) fail "$label: the per-surface key is not sold as Conduck-only" "$out" ;; esac
  case "$out" in *"agent.disabled_toolsets changes every surface at once"*)
      pass "$label: the global key's reach is stated" ;;
    *) fail "$label: the global key's reach is stated" "$out" ;; esac
}

# Wherever the frozen list is offered, the operator also has to be told what it
# costs — the list stops tracking Hermes's own default from that moment — and
# what the alternative is. A recommendation printed without either is the same
# defect one indirection later.
expect_snapshot_recommendation() { # expect_snapshot_recommendation <label> <transcript>
  local label="$1" out="$2" line
  line=$(hint_advice_line "$out")
  if [ -z "$line" ]; then
    fail "$label: the frozen replacement list is printed" "the transcript offers no api_server list"
  elif advice_names_match "$line" "$EXPECTED_ADVICE_NAMES"; then
    pass "$label: the frozen replacement list is printed"
  else
    fail "$label: the frozen replacement list is printed" "got '$line'"
  fi
  case "$out" in *"will not add it here"*)
      pass "$label: the list's compatibility freeze is stated" ;;
    *) fail "$label: the list's compatibility freeze is stated" "$out" ;; esac
  # The opposite operation to the global key's, and the round trip below replaces
  # rather than merges because this word says to. An operator who reads "add"
  # here keeps the bundle name beside the eleven and removes nothing.
  case "$out" in *"it replaces"*)
      pass "$label: the list is named as a replacement, not an addition" ;;
    *) fail "$label: the list is named as a replacement, not an addition" "$out" ;; esac
  # A frozen list cannot preserve what Hermes never reads from this file.
  # `homeassistant` and `x_search` are switched on from HASS_TOKEN / XAI_API_KEY
  # in the branch Hermes takes when NO explicit list is written, so writing one
  # drops them — and both names are absent from the list on purpose, because
  # adding them would widen the scope for everyone who has no such key. The two
  # names are written out here rather than read from the source: an operator who
  # runs Home Assistant has to see the word, not a variable that expands to it.
  case "$out" in *homeassistant*) pass "$label: the env-gated omission names homeassistant" ;;
    *) fail "$label: the env-gated omission names homeassistant" "$out" ;; esac
  case "$out" in *x_search*) pass "$label: the env-gated omission names x_search" ;;
    *) fail "$label: the env-gated omission names x_search" "$out" ;; esac
  case "$out" in *"switches them on from its environment"*)
      pass "$label: the env-gated omission says why those two are missing" ;;
    *) fail "$label: the env-gated omission says why those two are missing" "$out" ;; esac
  expect_global_alternative "$label" "$out"
  expect_reach_paragraph "$label" "$out"
}

expect_no_snapshot_recommendation() { # expect_no_snapshot_recommendation <label> <transcript>
  local label="$1" line
  line=$(hint_advice_line "$2")
  if [ -z "$line" ]; then
    pass "$label: no replacement list is printed"
  else
    fail "$label: no replacement list is printed" "offered '$line'"
  fi
}

# --- following the hint, rather than reading it -------------------------------
# Every other assertion in this file reads the hint's WORDS. This one obeys them.
# The snippet is lifted out of a real transcript, the section it belongs under is
# read out of that same transcript's prose, the edit is made the way the prose
# says to make it, and the result goes back through the real analyzer.
#
# The gap it closes is not hypothetical. A hint that names the wrong parent — or
# stops naming one — passes every string assertion above and still leaves an
# operator with no platform_toolsets.api_server key at all, which is Hermes's
# wide default WITH memory, on a screen that told them they had just removed it.
#
# Nothing here is located by the value under test: the snippet is found by its
# indentation (prose is printed at two spaces, snippets deeper), and the parent
# it is checked against is passed in by the caller as the key Hermes actually
# reads. A helper that went looking for "platform_toolsets" in the transcript
# would find the mistake and then agree with it.
apply_printed_hint() { # apply_printed_hint <transcript-file> <in> <out> <parent> <leaf> <replace|append>
  python3 - "$@" <<'PY'
import json, re, sys

transcript = open(sys.argv[1], encoding="utf-8").read()
src = open(sys.argv[2], encoding="utf-8").read()
out_path = sys.argv[3]
want_parent, want_leaf, mode = sys.argv[4], sys.argv[5], sys.argv[6]

transcript = re.sub(r"\x1b\[[0-9;]*m", "", transcript)
lines = transcript.split("\n")


def bail(msg):
    print(msg)
    raise SystemExit(2)


def flatten(chunk):
    return " ".join(" ".join(chunk).split())


# 1. The snippet, found structurally. Prose is printed at two spaces and a
#    snippet is indented past it, which is the only thing that makes one visible
#    as something to copy.
blocks, cur = [], []
for i, ln in enumerate(lines):
    if ln.strip() and len(ln) - len(ln.lstrip(" ")) >= 4:
        cur.append((i, ln))
    else:
        if cur:
            blocks.append(cur)
        cur = []
if cur:
    blocks.append(cur)

chosen = None
for blk in blocks:
    base = min(len(ln) - len(ln.lstrip(" ")) for _, ln in blk)
    body = [ln[base:] for _, ln in blk]
    m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*):(.*)$", body[0])
    if m and m.group(1) == want_leaf:
        chosen = (blk[0][0], body)
        break
if chosen is None:
    bail("no printed snippet whose top key is %r" % want_leaf)
block_at, body = chosen

# 2. Where the hint says to put it, taken from the hint. Sentences wrap across
#    printed lines, so the prose is flattened first, and only the prose ABOVE the
#    snippet counts: an operator reads downward, and a placement instruction that
#    arrives after the thing to place has already been pasted somewhere.
above = flatten([ln for ln in lines[:block_at] if len(ln) - len(ln.lstrip(" ")) < 4])
found = re.findall(r"under (?:a|the) ([A-Za-z_][A-Za-z0-9_]*): line", above)
if not found:
    bail("the hint never says which section the snippet goes under")
placement = found[-1]
if placement != want_parent:
    bail("the hint places it under %r, not %r" % (placement, want_parent))

# 3. …and the same section named again as a full dotted path, so the sentence an
#    operator greps for and the sentence they follow cannot drift apart.
dotted = set(
    p for p, l in re.findall(r"\b([a-z_][A-Za-z0-9_]*)\.([a-z_][A-Za-z0-9_]*)\b",
                             flatten(lines))
    if l == want_leaf)
if not dotted:
    bail("the hint never names the full %s.%s path" % (want_parent, want_leaf))
if dotted != {want_parent}:
    bail("the hint names %s as the path parent, not %r" % (sorted(dotted), want_parent))

# 4. What the snippet sets: one inline list, or a key with items under it.
#    Anything else is a snippet nobody could apply by hand either.
head = re.match(r"^%s:\s*(.*)$" % re.escape(want_leaf), body[0])
rest = head.group(1).strip()
if rest:
    try:
        values = json.loads(rest)
    except Exception:
        bail("the snippet's value is not readable JSON: %r" % rest)
else:
    values = []
    for ln in body[1:]:
        m = re.match(r"^\s*-\s+(.*)$", ln)
        if not m:
            bail("the snippet has a line an operator could not apply: %r" % ln)
        values.append(m.group(1).strip().strip('"'))
if not isinstance(values, list) or not values:
    bail("the snippet does not set a non-empty list")


def render(vals):
    return "  %s: [%s]" % (want_leaf, ", ".join(json.dumps(v) for v in vals))


# 5. Apply it exactly as the prose describes: into the section if the file has
#    one, and as a new section only if it has none.
cfg = src.split("\n")
if cfg and cfg[-1] == "":
    cfg.pop()
parent_at = None
for i, ln in enumerate(cfg):
    if re.match(r"^%s:\s*$" % re.escape(placement), ln):
        parent_at = i
        break

if parent_at is None:
    cfg.append("%s:" % placement)
    cfg.append(render(values))
else:
    end = len(cfg)
    for i in range(parent_at + 1, len(cfg)):
        if cfg[i].strip() and not cfg[i].startswith(" "):
            end = i
            break
    child_at, child_end = None, None
    for i in range(parent_at + 1, end):
        m = re.match(r"^  ([A-Za-z_][A-Za-z0-9_]*):\s*(.*)$", cfg[i])
        if m and m.group(1) == want_leaf:
            child_at = i
            child_end = i + 1
            while child_end < end and (
                    cfg[child_end].startswith("    ") or not cfg[child_end].strip()):
                child_end += 1
            break
    if child_at is None:
        cfg.insert(parent_at + 1, render(values))
    elif mode == "replace":
        # "it replaces that key and anything currently listed under it"
        cfg[child_at:child_end] = [render(values)]
    else:
        # "append the two names to the entries it holds"
        held = re.match(r"^  %s:\s*(.*)$" % re.escape(want_leaf), cfg[child_at]).group(1).strip()
        try:
            existing = json.loads(held) if held else []
        except Exception:
            bail("the fixture's existing %s is not an inline list" % want_leaf)
        merged = list(existing) + [v for v in values if v not in existing]
        cfg[child_at:child_end] = [render(merged)]

open(out_path, "w", encoding="utf-8").write("\n".join(cfg) + "\n")
PY
}

ROUND_TRIP_AFTER="" # the file the last hint_round_trip produced, for extra checks

hint_round_trip() { # hint_round_trip <label> <parent> <leaf> <replace|append> <config line…>
  local label="$1" parent="$2" leaf="$3" mode="$4"; shift 4
  local dir="$TMP/hint-round-trip" before after tr why line missing=""
  mkdir -p "$dir"
  before="$dir/before.yaml"; after="$dir/after.yaml"; tr="$dir/hint.txt"
  ROUND_TRIP_AFTER="$after"
  rm -f "$after"
  printf '%s\n' "$@" > "$before"

  # A round trip that starts from a clean config would pass without the hint
  # doing anything at all, so the starting point is asserted to be one the wizard
  # actually prints this hint for.
  if [ "$(recall_field "$before" recall)" = "clear" ]; then
    fail "$label: the starting config is one the hint gets printed for" "it already reads clear"
    return
  fi
  hermes_recall_read "$before"
  hermes_recall_manual_hint > "$tr" 2>&1
  if ! why=$(apply_printed_hint "$tr" "$before" "$after" "$parent" "$leaf" "$mode"); then
    fail "$label: the printed hint can be followed" "${why:-it could not be applied}"
    return
  fi
  pass "$label: the printed hint can be followed"

  # The one thing the hint promises.
  expect_eq "$label: following the printed hint clears the recall scope" \
    "$(recall_field "$after" recall)" "clear"
  # And the thing the previous release's advice quietly took away. `terminal` is
  # the toolset the guidance block's PDF rule needs, so its survival is checked
  # on the file the operator is actually left holding.
  expect_eq "$label: the applied config still carries the terminal toolset" \
    "$(terminal_field "$after")" "yes"
  # Exactly one section, however the file started. Two is the duplicate-root-key
  # defect: they do not merge, one wins, and the other one's keys stop applying.
  expect_eq "$label: the file ends with exactly one $parent section" \
    "$(grep -c "^$parent:" "$after")" "1"
  # Every other line the operator had is still there, exactly once — "once"
  # because a duplicated root key is one of the two ways this goes wrong, and a
  # file that grew a second section passes a "still present" check. The key being
  # edited is exempt, and so is any block-list item: the fixtures below put those
  # only under the key being replaced, so a skipped `    - ` line is one this edit
  # is allowed to consume.
  while IFS= read -r line; do
    case "$line" in
      "  $leaf:"*) continue ;;
      "    -"*) continue ;;
      "") continue ;;
    esac
    [ "$(grep -Fxc -- "$line" "$after")" = "1" ] || missing="$missing [$line]"
  done < "$before"
  if [ -z "$missing" ]; then
    pass "$label: every other line of the operator's file survives, once"
  else
    fail "$label: every other line of the operator's file survives, once" \
         "lost or duplicated:$missing"
  fi
}

# Every latch module 41 keeps is per-RUN, so each flow case has to start from a
# fresh run or it would inherit the previous case's answer.
reset_recall_run() {
  HERMES_RECALL_REPORTED=false
  HERMES_RECALL_DECLINED=false
  HERMES_RECALL_MANUAL_OFFERED=false
  HERMES_SCOPE_CHANGED_THIS_RUN=false
  HERMES_CONFIG_CHANGED_THIS_RUN=false
  HERMES_GUIDANCE_CHANGED_THIS_RUN=false
  HERMES_RESIDUAL_REPORTED=false
  CONFIRM_SCRIPT=""
  CONFIRM_ANSWER="n"
  DRY_RUN=false
  REUSE_ONLY=false
  GW_KIND="hermes"
  CHECK_HANDOFF_LOCAL_HERMES=false
}

recall_home() { # <tag> — a fresh $HOME whose ~/.hermes looks like a working install
  HOME="$TMP/recall-home-$1"
  rm -rf "$HOME"
  mkdir -p "$HOME/.hermes"
  printf '%s\n' \
    'API_SERVER_ENABLED=true' \
    'API_SERVER_PORT=8642' \
    'API_SERVER_KEY=fixture-api-server-key' \
    > "$HOME/.hermes/.env"
}

# Ordinary formatting — a trailing comment, a separator, trailing whitespace on
# a blank line — cost Hermes its whole file lane, and none of it is reachable
# from tidy fixtures, which is exactly why it survived. The POSITIVE cases carry
# the stock config's own shapes. The NEGATIVE gates matter just as much: this
# scanner backs a fail-closed decision, so a loosening past the intended one is
# the real hazard, and these pin the refusals that must survive the fix.
test_hermes_blank_and_comment_lines() {
  local ws="$TMP/hermes-ws-blank" cfg="$TMP/hermes-blank.yaml"
  mkdir -p "$ws"

  # A value carrying a trailing comment puts the scanner into plain-continuation
  # mode; a comment can never continue a plain scalar (YAML 1.2 §7.3.3), so the
  # column-0 separator that follows must close it rather than fail the file.
  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$TMP/wrong-root\"" \
    '  container_persistent: true    # Persist filesystem across sessions' \
    '# ---' \
    'platform_toolsets:' \
    '  api_server:' \
    '    - web' \
    > "$cfg"
  expect_eq "Hermes column-0 comment after an inline-commented value" \
    "$(analysis_status "$cfg" "$ws")" "fix"

  # A "blank" line that actually holds spaces is blank, not a child at indent 2.
  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$TMP/wrong-root\"" \
    '  ' \
    'platform_toolsets:' \
    '  api_server:' \
    '    - web' \
    > "$cfg"
  expect_eq "Hermes space-only line inside a scanned section" \
    "$(analysis_status "$cfg" "$ws")" "fix"

  # Same defect one layer up: in the root-form scan a space-only line after an
  # indentless sequence item declared the WHOLE document unsupported, which is a
  # harder failure than one ambiguous section.
  printf '%s\n' \
    'toolsets:' \
    '- hermes-cli' \
    '  ' \
    'terminal:' \
    "  cwd: \"$TMP/wrong-root\"" \
    'platform_toolsets:' \
    '  api_server:' \
    '    - web' \
    > "$cfg"
  expect_eq "Hermes space-only line after an indentless root sequence" \
    "$(analysis_status "$cfg" "$ws")" "fix"

  # And inside a block list, where the same line reached the not-an-item refusal.
  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$TMP/wrong-root\"" \
    'platform_toolsets:' \
    '  api_server:' \
    '    - web' \
    '  ' \
    > "$cfg"
  expect_eq "Hermes space-only line inside a block sequence" \
    "$(analysis_status "$cfg" "$ws")" "fix"

  # All of it at once, shaped like the stock config rather than copying that
  # third-party file into this repo.
  printf '%s\n' \
    '# Hermes configuration' \
    'toolsets:' \
    '- hermes-cli' \
    '  ' \
    '# ---' \
    'terminal:' \
    '  backend: local' \
    "  cwd: \"$TMP/wrong-root\"" \
    '  container_persistent: true    # Persist filesystem across sessions' \
    '' \
    '# ---' \
    'platform_toolsets:' \
    '  api_server:' \
    '    - web' \
    '  ' \
    > "$cfg"
  expect_eq "Hermes stock-shaped config with comments, separators and stray whitespace" \
    "$(analysis_status "$cfg" "$ws")" "fix"

  # NEGATIVE GATE: a tab is not YAML indentation and must keep failing closed.
  # `strip(" ")`, not `strip()`, is what preserves this.
  printf '%s\n' 'terminal:' "  cwd: \"$TMP/wrong-root\"" > "$cfg"
  printf '\t\n' >> "$cfg"
  printf '%s\n' 'platform_toolsets:' '  api_server:' '    - web' >> "$cfg"
  expect_eq "Hermes tab-only line still refuses" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  # NEGATIVE GATE: nor is any other Unicode whitespace. A non-breaking space is
  # whitespace to Python and not to YAML, so `strip()` would have waved it past.
  printf '%s\n' 'terminal:' "  cwd: \"$TMP/wrong-root\"" > "$cfg"
  printf '\302\240\n' >> "$cfg"
  printf '%s\n' 'platform_toolsets:' '  api_server:' '    - web' >> "$cfg"
  expect_eq "Hermes non-breaking-space-only line still refuses" \
    "$(analysis_status "$cfg" "$ws")" "manual"

  # NEGATIVE GATE: the comment arm runs AFTER the tab check, so a tab-prefixed
  # comment during a plain continuation stays refused rather than skipped.
  printf '%s\n' \
    'terminal:' \
    "  cwd: \"$TMP/wrong-root\"" \
    '  container_persistent: true    # Persist filesystem across sessions' > "$cfg"
  printf '\t# tab-prefixed comment\n' >> "$cfg"
  printf '%s\n' 'platform_toolsets:' '  api_server:' '    - web' >> "$cfg"
  expect_eq "Hermes tab-prefixed comment during a plain continuation still refuses" \
    "$(analysis_status "$cfg" "$ws")" "manual"
}

test_hermes_recall_classification() {
  local cfg="$TMP/recall-config.yaml"

  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$cfg"
  expect_eq "recall: inline memory is in scope" \
    "$(recall_field "$cfg" recall)" "in-scope"
  expect_eq "recall: inline memory is literally fixable" \
    "$(recall_field "$cfg" recall_fix)" "literal"
  expect_eq "recall: inline memory names the entry" \
    "$(recall_items "$cfg")" "memory,"
  expect_eq "recall: inline removal shows the before" \
    "$(recall_field "$cfg" recall_scope)" '["web", "memory"]'
  expect_eq "recall: inline removal shows the after" \
    "$(recall_field "$cfg" recall_after)" '["web"]'

  printf '%s\n' 'platform_toolsets:' '  api_server:' '  - web' '  - memory' '  - session_search' > "$cfg"
  expect_eq "recall: block list is in scope" "$(recall_field "$cfg" recall)" "in-scope"
  expect_eq "recall: block list names both recall tools" \
    "$(recall_items "$cfg")" "memory,session_search,"

  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "file"]' > "$cfg"
  expect_eq "recall: a narrowed list reads clear" "$(recall_field "$cfg" recall)" "clear"

  # The whole reason this exists: a fresh Hermes names no toolset and gets the
  # wide default, memory included. Silence here would be the false all-clear.
  printf '%s\n' 'terminal:' '  cwd: "/tmp"' > "$cfg"
  expect_eq "recall: an absent api_server key is default-wide" \
    "$(recall_field "$cfg" recall)" "default-wide"
  printf '%s\n' 'platform_toolsets:' '  cli: ["hermes-cli"]' > "$cfg"
  expect_eq "recall: a sibling-only platform_toolsets is default-wide" \
    "$(recall_field "$cfg" recall)" "default-wide"
  # `api_server:` with nothing under it is YAML null, not an empty list — Hermes
  # falls back to the wide default there, so reading it as "[]" would print an
  # all-clear on a stateful gateway.
  printf '%s\n' 'platform_toolsets:' '  api_server:' '  cli: ["hermes-cli"]' > "$cfg"
  expect_eq "recall: a bare api_server key is default-wide, not empty" \
    "$(recall_field "$cfg" recall)" "default-wide"
  expect_eq "recall: absent config is default-wide" \
    "$(recall_field "$TMP/recall-absent.yaml" recall)" "default-wide"

  # A bundle expands to a whole platform's tools, so it cannot be edited down to
  # "everything except memory" — report it, never rewrite it.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["hermes-api-server"]' > "$cfg"
  expect_eq "recall: the default bundle is in scope" "$(recall_field "$cfg" recall)" "in-scope"
  expect_eq "recall: a bundle is not literally fixable" "$(recall_field "$cfg" recall_fix)" "none"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["all"]' > "$cfg"
  expect_eq "recall: a wildcard bundle is in scope" "$(recall_field "$cfg" recall)" "in-scope"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "hermes-discord", "memory"]' > "$cfg"
  expect_eq "recall: a bundle beside memory stays manual" "$(recall_field "$cfg" recall_fix)" "none"

  # Deleting named entries only proves the scope clean when every surviving name
  # is one this connector knows; a plugin toolset may carry recall of its own.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory", "my_plugin_tools"]' > "$cfg"
  expect_eq "recall: an unknown neighbour blocks the literal fix" \
    "$(recall_field "$cfg" recall_fix)" "none"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "my_plugin_tools"]' > "$cfg"
  expect_eq "recall: an unknown name alone is unknown" "$(recall_field "$cfg" recall)" "unknown"

  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"] # keep this' > "$cfg"
  expect_eq "recall: a commented line is reported, not rewritten" \
    "$(recall_field "$cfg" recall_fix)" "none"
  expect_eq "recall: a commented line still reads in-scope" \
    "$(recall_field "$cfg" recall)" "in-scope"

  printf '%s\n' 'agent:' '  disabled_toolsets: ["memory", "session_search"]' \
    'platform_toolsets:' '  api_server: ["web", "memory"]' > "$cfg"
  expect_eq "recall: a global disable clears a listed entry" "$(recall_field "$cfg" recall)" "clear"
  printf '%s\n' 'agent:' '  disabled_toolsets: ["memory", "session_search"]' > "$cfg"
  expect_eq "recall: a global disable clears the wide default too" \
    "$(recall_field "$cfg" recall)" "clear"
  printf '%s\n' 'agent:' '  disabled_toolsets: ["memory"]' \
    'platform_toolsets:' '  api_server: ["web", "session_search"]' > "$cfg"
  expect_eq "recall: a partial global disable still reports" \
    "$(recall_field "$cfg" recall)" "in-scope"
  # Classification runs on the ACTIVE names. An unrecognised entry the user has
  # already switched off globally cannot carry recall, so it must not veto the
  # one edit this connector is willing to make — and it stays in the list.
  printf '%s\n' 'agent:' '  disabled_toolsets: ["my_plugin_tools"]' \
    'platform_toolsets:' '  api_server: ["web", "memory", "my_plugin_tools"]' > "$cfg"
  expect_eq "recall: a globally disabled unknown name still allows the fix" \
    "$(recall_field "$cfg" recall_fix)" "literal"
  expect_eq "recall: a globally disabled unknown name survives the removal" \
    "$(recall_field "$cfg" recall_after)" '["web", "my_plugin_tools"]'

  # Everything the conservative parser will not guess at answers "I cannot tell".
  printf '%s\n' '{"platform_toolsets": {"api_server": ["web"]}}' > "$cfg"
  expect_eq "recall: a flow-style document is unknown" "$(recall_field "$cfg" recall)" "unknown"
  printf '%s\n' 'platform_toolsets: &a' '  api_server: ["web"]' > "$cfg"
  expect_eq "recall: anchors are unknown" "$(recall_field "$cfg" recall)" "unknown"
  printf '%s\n' 'platform_toolsets:' '  api_server: null' > "$cfg"
  expect_eq "recall: an inline null is unknown" "$(recall_field "$cfg" recall)" "unknown"

  # A symlinked config is refused before classification, so it emits no recall
  # fact at all. The bash reader must still leave the globals at "unknown" —
  # keeping a previous answer here would carry an all-clear onto a config nobody
  # read.
  ln -sf "$TMP/recall-nowhere.yaml" "$TMP/recall-link.yaml"
  expect_eq "recall: a symlinked config emits no recall fact" \
    "$(recall_field "$TMP/recall-link.yaml" recall)" ""
  HERMES_RECALL_STATE="clear"
  hermes_recall_read "$TMP/recall-link.yaml"
  expect_eq "recall: an unreadable config re-arms the globals to unknown" \
    "$HERMES_RECALL_STATE" "unknown"
}

# Whatever the wizard tells an operator to type by hand has to be a shape this
# connector can read back on the next run, and it has to leave them the agent
# they had. The advice string is fed to the REAL analyzer verbatim rather than to
# a copy of it, so an advice string that regresses to a bare flow sequence fails
# here instead of in a user's terminal — where the refusal names the key and
# never the quoting, leaving them with a config they typed exactly as instructed
# and no way to tell what is wrong.
test_hermes_printed_advice_parses() {
  local ws="$TMP/advice-workspace" cfg="$TMP/advice-config.yaml" qws
  mkdir -p "$ws"
  qws=$(python3 -c 'import json,os,sys; print(json.dumps(os.path.realpath(sys.argv[1])))' "$ws")

  # The advice carries `file`, so a config written exactly as printed is already
  # lane-ready — no follow-up edit, which is the whole promise of the hint.
  printf '%s\n' 'terminal:' "  cwd: $qws" \
    'platform_toolsets:' "  api_server: $HERMES_API_SERVER_ADVICE" > "$cfg"
  expect_eq "advice: the printed list re-checks ready" \
    "$(analysis_status "$cfg" "$ws")" "ready"
  expect_eq "advice: the printed list reads as recall-free" \
    "$(recall_field "$cfg" recall)" "clear"

  # DEFECT REGRESSION. The hint offered two of the toolsets Hermes's API-server
  # default resolves to, so an operator who typed what we printed traded
  # terminal, browser, skills, vision and five more for the removal of two recall
  # tools. The eleven names are hard-coded in EXPECTED_ADVICE_NAMES above, and the
  # comparison is a SET comparison: the ORDER of the printed list is a formatting
  # choice, its MEMBERSHIP is the contract.
  if advice_names_match "$HERMES_API_SERVER_ADVICE" "$EXPECTED_ADVICE_NAMES"; then
    pass "advice: the printed list is Hermes's API-server default minus recall"
  else
    fail "advice: the printed list is Hermes's API-server default minus recall" \
         "got $HERMES_API_SERVER_ADVICE"
  fi
  expect_eq "advice: the printed list names no recall toolset" \
    "$(printf '%s\n' "$HERMES_API_SERVER_ADVICE" | grep -cE '"(memory|session_search)"')" "0"

  # ONE list, not a gateway-only variant and a file-lane variant. The recall
  # question is about memory: every state that prints this list already resolves
  # to a bundle carrying `file`, and what this run's own pairing happens to use
  # says nothing about what the operator's other API-server clients need. A
  # second constant is that split growing back.
  expect_eq "advice: there is exactly one printed advice list" \
    "$(grep -rl 'HERMES_API_SERVER_ADVICE_FILE' "$ROOT/src" 2>/dev/null | wc -l | tr -d ' ')" "0"

  # The refusal this guards is syntactic, not about list length, so pin the
  # quoting itself: a future edit dropping the quotes would still satisfy every
  # assertion above only if the parser had also been loosened to accept it.
  case "$HERMES_API_SERVER_ADVICE" in
    *'"'*) pass "advice: the printed list is JSON-quoted" ;;
    *) fail "advice: the printed list is JSON-quoted" \
            "a bare flow sequence is refused by this connector's own scanner" ;;
  esac
}

# The frozen list is only semantics-preserving where the configuration it
# replaces resolves to Hermes's own API-server default and nothing else. That
# eligibility is a property of the RAW configured value, not of the effective
# toolset the classifier works with, and it is the whole difference between
# offering a safe replacement and deleting an operator's choices for them.
test_hermes_recall_snapshot_gate() {
  local cfg="$TMP/snapshot-config.yaml" out

  # A fresh Hermes names no api_server toolset at all: there is no explicit list
  # to preserve, so the snapshot can only add information.
  printf '%s\n' 'terminal:' '  cwd: "/tmp"' > "$cfg"
  expect_eq "snapshot: an absent api_server key is eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "yes"
  hermes_recall_read "$cfg"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_snapshot_recommendation "snapshot: the wide default" "$out"

  # The one bundle whose expansion this connector has reviewed.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["hermes-api-server"]' > "$cfg"
  expect_eq "snapshot: the reviewed default bundle alone is eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "yes"
  hermes_recall_read "$cfg"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_snapshot_recommendation "snapshot: the reviewed bundle" "$out"

  # Bundles this connector cannot enumerate. Printing eleven names here would
  # quietly delete whatever else they carry, so the hint has to say it does not
  # know rather than guess.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["all"]' > "$cfg"
  expect_eq "snapshot: a wildcard bundle is not eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "no"
  hermes_recall_read "$cfg"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_no_snapshot_recommendation "snapshot: a wildcard bundle" "$out"
  case "$out" in *"I do not know what this particular bundle holds"*)
      pass "snapshot: a wildcard bundle is named as one this connector cannot expand" ;;
    *) fail "snapshot: a wildcard bundle is named as one this connector cannot expand" "$out" ;; esac
  expect_global_alternative "snapshot: a wildcard bundle" "$out"

  printf '%s\n' 'platform_toolsets:' '  api_server: ["hermes-cli"]' > "$cfg"
  expect_eq "snapshot: another platform's bundle is not eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "no"
  hermes_recall_read "$cfg"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_no_snapshot_recommendation "snapshot: another platform's bundle" "$out"
  case "$out" in *"I do not know what this particular bundle holds"*)
      pass "snapshot: another platform's bundle is named as one this connector cannot expand" ;;
    *) fail "snapshot: another platform's bundle is named as one this connector cannot expand" "$out" ;; esac
  local unreviewed_reason; unreviewed_reason=$(hint_bundle_reason "$out")
  expect_reach_paragraph "snapshot: another platform's bundle" "$out"

  # THE OTHER DIRECTION OF THE SAME GATE. Everything above proves the frozen list
  # is withheld where printing it would DROP toolsets. This proves it is withheld
  # where printing it would ADD them: a hand-written list is a set of choices, and
  # eleven names under it would hand this operator browser, terminal, skills and
  # six more they never asked for — the same defect as a two-name list, pointing
  # the other way, and just as invisible without a case aimed at it.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$cfg"
  expect_eq "snapshot: a hand-written list is not eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "no"
  hermes_recall_read "$cfg"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_no_snapshot_recommendation "snapshot: a hand-written list" "$out"
  case "$out" in *"take memory and session_search out of the"*)
      pass "snapshot: a hand-written list is told to lose two names, not to gain nine" ;;
    *) fail "snapshot: a hand-written list is told to lose two names, not to gain nine" "$out" ;; esac
  # The names in the frozen list must not reach this screen by any other route
  # either — an operator reading `browser` here would take it as an instruction.
  case "$out" in *browser*|*code_execution*|*image_gen*)
      fail "snapshot: a hand-written list is offered no extra toolsets" "$out" ;;
    *) pass "snapshot: a hand-written list is offered no extra toolsets" ;; esac
  expect_reach_paragraph "snapshot: a hand-written list" "$out"

  # THE REVIEWED BUNDLE, STANDING BESIDE SOMETHING ELSE. The list is still
  # withheld — a replacement would have to decide what becomes of `video` — but
  # "I do not know what this bundle holds" is FALSE here, and the report one line
  # above has just named that exact bundle on screen. An operator who can see the
  # connector name a thing and then claim not to know it stops believing the rest
  # of the screen.
  printf '%s\n' 'platform_toolsets:' \
    '  api_server: ["hermes-api-server", "video"]' > "$cfg"
  expect_eq "snapshot: the reviewed bundle beside another entry is not eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "no"
  hermes_recall_read "$cfg"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_no_snapshot_recommendation "snapshot: the reviewed bundle beside another entry" "$out"
  case "$out" in *"I do not know what this particular bundle holds"*)
      fail "snapshot: a bundle this connector reviewed is not called unknown" "$out" ;;
    *) pass "snapshot: a bundle this connector reviewed is not called unknown" ;; esac
  case "$out" in *"deliberate choices of yours to carry across"*)
      pass "snapshot: the true reason names the entries beside the bundle" ;;
    *) fail "snapshot: the true reason names the entries beside the bundle" "$out" ;; esac
  local reviewed_reason; reviewed_reason=$(hint_bundle_reason "$out")
  expect_reach_paragraph "snapshot: the reviewed bundle beside another entry" "$out"
  # Two different situations, two different explanations. Equal strings here
  # would mean one of the two screens is telling an operator something untrue
  # about their own config.
  if [ -n "$reviewed_reason" ] && [ -n "$unreviewed_reason" ] \
     && [ "$reviewed_reason" != "$unreviewed_reason" ]; then
    pass "snapshot: a reviewed and an unreviewed bundle are refused for different reasons"
  else
    fail "snapshot: a reviewed and an unreviewed bundle are refused for different reasons" \
         "reviewed='$reviewed_reason' unreviewed='$unreviewed_reason'"
  fi

  # RAW vs EFFECTIVE, the case the whole gate exists for. The effective toolset
  # here is just the reviewed bundle — `video` is disabled globally — so a gate
  # computed from the effective list would call this eligible and permanently
  # throw away a dormant choice the operator made deliberately.
  printf '%s\n' 'agent:' '  disabled_toolsets: ["video"]' \
    'platform_toolsets:' '  api_server: ["hermes-api-server", "video"]' > "$cfg"
  expect_eq "snapshot: a dormant extra entry is not eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "no"
  hermes_recall_read "$cfg"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_no_snapshot_recommendation "snapshot: a dormant extra entry" "$out"
  # …and the control that keeps the case above from passing by coincidence: the
  # SAME global disable, with the extra entry taken out of the api_server list,
  # is eligible again. So it is the raw list that decides, not the presence of
  # agent.disabled_toolsets and not the classification either shape lands in.
  printf '%s\n' 'agent:' '  disabled_toolsets: ["video"]' \
    'platform_toolsets:' '  api_server: ["hermes-api-server"]' > "$cfg"
  expect_eq "snapshot: the same disable without the extra entry stays eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "yes"
  expect_eq "snapshot: both dormant-entry shapes classify identically" \
    "$(recall_field "$cfg" recall)" "in-scope"

  # A duplicated bundle name is still not the bundle alone.
  printf '%s\n' 'platform_toolsets:' \
    '  api_server: ["hermes-api-server", "hermes-api-server"]' > "$cfg"
  expect_eq "snapshot: a duplicated bundle name is not eligible" \
    "$(recall_field "$cfg" recall_snapshot)" "no"

  # The flag is a shell global and a single run reads more than one config. A
  # stale "yes" would offer a canned replacement list for a file this connector
  # never managed to examine — the exact fail-open the "no" default guards
  # against. An unreadable config emits no snapshot fact at all, so only the
  # per-read re-arm can answer for it.
  printf '%s\n' 'terminal:' '  cwd: "/tmp"' > "$cfg"
  hermes_recall_read "$cfg"
  expect_eq "snapshot: an eligible config arms the flag" "$HERMES_RECALL_SNAPSHOT" "yes"
  ln -sf "$TMP/snapshot-nowhere.yaml" "$TMP/snapshot-link.yaml"
  hermes_recall_read "$TMP/snapshot-link.yaml"
  expect_eq "snapshot: an unreadable config re-arms the flag" "$HERMES_RECALL_SNAPSHOT" "no"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_no_snapshot_recommendation "snapshot: an unreadable config" "$out"
  case "$out" in *"I cannot"*) pass "snapshot: an unreadable config says so instead of guessing" ;;
    *) fail "snapshot: an unreadable config says so instead of guessing" "$out" ;; esac
  # Even here — the one screen with no list and no bundle to describe — the
  # operator is choosing between two keys, so the paragraph that tells them what
  # each one reaches has to survive.
  expect_reach_paragraph "snapshot: an unreadable config" "$out"

  # The same stale-global hazard on the branch that CAN print a list: eligible
  # config first, unexpandable bundle second. The answer has to follow the second
  # config, not the first one this process happened to read.
  printf '%s\n' 'terminal:' '  cwd: "/tmp"' > "$cfg"
  hermes_recall_read "$cfg"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["all"]' > "$cfg"
  hermes_recall_read "$cfg"
  expect_eq "snapshot: a second, ineligible config disarms the flag" \
    "$HERMES_RECALL_SNAPSHOT" "no"
  out=$(hermes_recall_manual_hint 2>&1)
  expect_no_snapshot_recommendation "snapshot: an ineligible config read second" "$out"
}

# The hint is an INSTRUCTION, and the only way to test an instruction is to carry
# it out. Both snippets, and for each of them the two files an operator can be
# sitting in front of: one that already has the section, and one that does not.
#
# The measured defect this exists for: the hint printed the parent key as the
# first line of the snippet, so an operator who pasted it exactly got
# `platform_toolsets` nested inside `platform_toolsets` (no api_server key left
# at all, Hermes back on its wide default WITH memory, and the next connector run
# calling its own advice unreadable) or a second root section that silently
# switched off every other platform they had configured. Every string assertion
# in this file passed throughout.
test_hermes_hint_round_trip() {
  # 1. The wide default, in a file that already configures OTHER platforms. The
  #    cli and discord lists are the ones a duplicated root key destroys.
  hint_round_trip "round trip: the wide default, section present" \
    platform_toolsets api_server replace \
    'agent:' '  name: house-agent' \
    'platform_toolsets:' '  cli: ["hermes-cli"]' '  discord: ["hermes-discord"]' \
    'terminal:' '  cwd: "/srv/agent"'
  expect_eq "round trip: the other platforms keep their own lists" \
    "$(grep -c 'hermes-discord' "$ROUND_TRIP_AFTER")" "1"

  # 2. The same default in a file with no platform_toolsets: section anywhere —
  #    the case where the operator has to create one, and the only case where a
  #    left-margin key is the right answer.
  hint_round_trip "round trip: the wide default, no section yet" \
    platform_toolsets api_server replace \
    'agent:' '  name: house-agent' 'terminal:' '  cwd: "/srv/agent"'

  # 3. The reviewed bundle, inline, beside a sibling platform.
  hint_round_trip "round trip: the reviewed bundle, inline" \
    platform_toolsets api_server replace \
    'platform_toolsets:' '  api_server: ["hermes-api-server"]' '  cli: ["hermes-cli"]'

  # 4. The same bundle written as a BLOCK list, where "replace that one line" is
  #    two lines and the sibling below it must not be swallowed with them.
  hint_round_trip "round trip: the reviewed bundle, block list" \
    platform_toolsets api_server replace \
    'platform_toolsets:' '  api_server:' '    - hermes-api-server' '  cli: ["hermes-cli"]'

  # 5. The global alternative, into an agent: section that already holds things.
  #    This is the file the old snippet emptied: a second agent: block kept only
  #    what it declared itself.
  hint_round_trip "round trip: the global key, section populated" \
    agent disabled_toolsets append \
    'agent:' '  name: house-agent' '  disabled_toolsets: ["video"]' \
    '  disabled_tools: ["exec"]' \
    'platform_toolsets:' '  cli: ["hermes-cli"]'
  expect_eq "round trip: the disable the operator already had survives" \
    "$(grep -c '"video"' "$ROUND_TRIP_AFTER")" "1"
  expect_eq "round trip: the global key gains both recall names" \
    "$(grep -c 'session_search' "$ROUND_TRIP_AFTER")" "1"

  # 6. …and the same key in a file with no agent: section at all.
  hint_round_trip "round trip: the global key, no section yet" \
    agent disabled_toolsets append \
    'platform_toolsets:' '  cli: ["hermes-cli"]'
}

# `terminal` is the toolset the installed guidance block's PDF rule runs on, and
# an explicit api_server list can leave it out — which is exactly the shape a
# `["web", "file"]` config sits in, and that config is what an operator gets by
# following a release of this wizard that advises it. The answers here are
# graded against Hermes's own resolution, not
# against the classifier's internals: a list that names no carrier of `terminal`
# cannot run one, an absent key gets Hermes's default bundle which does, and a
# bundle this connector has never enumerated is an open question rather than a
# refusal.
test_hermes_terminal_toolset() {
  local cfg="$TMP/terminal-config.yaml" ws="$TMP/terminal-ws"
  mkdir -p "$ws"

  # The reproduction: the literal list an older release of this wizard printed.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "file"]' > "$cfg"
  expect_eq "terminal: a list with no shell tool answers no" "$(terminal_field "$cfg")" "no"
  # The same read through the action the file lane actually uses. A fact emitted
  # only on the recall path would be silently absent where it is consumed.
  expect_eq "terminal: the analyze action answers too" \
    "$(hermes_config_analysis "$cfg" "$ws" analyze \
       | awk -F '\t' '$1 == "terminal_toolset" { print $2; exit }')" "no"

  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "terminal"]' > "$cfg"
  expect_eq "terminal: a list naming it answers yes" "$(terminal_field "$cfg")" "yes"

  # An unwritten key is Hermes's own default bundle, and the review that produced
  # the frozen replacement list found `terminal` in it.
  printf '%s\n' 'terminal:' '  cwd: "/tmp"' > "$cfg"
  expect_eq "terminal: an absent api_server key answers yes" "$(terminal_field "$cfg")" "yes"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["hermes-api-server"]' > "$cfg"
  expect_eq "terminal: the reviewed bundle answers yes" "$(terminal_field "$cfg")" "yes"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["all"]' > "$cfg"
  expect_eq "terminal: a wildcard answers yes" "$(terminal_field "$cfg")" "yes"

  # A bundle for another platform is not enumerated here, so the honest answer is
  # that this connector cannot tell — and an advisory that only prints on "no"
  # then stays quiet rather than accusing a config it never expanded.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["hermes-discord", "web"]' > "$cfg"
  expect_eq "terminal: an unenumerated bundle answers unknown" \
    "$(terminal_field "$cfg")" "unknown"
  printf '%s\n' 'platform_toolsets: &a' '  api_server: ["web"]' > "$cfg"
  expect_eq "terminal: a config this parser refuses answers unknown" \
    "$(terminal_field "$cfg")" "unknown"

  # A global disable reaches this surface like any other, so a list that names
  # the toolset while the file switches it off everywhere is still a no.
  printf '%s\n' 'agent:' '  disabled_toolsets: ["terminal"]' \
    'platform_toolsets:' '  api_server: ["web", "terminal"]' > "$cfg"
  expect_eq "terminal: a global disable outranks the list" "$(terminal_field "$cfg")" "no"

  # The shell global behind the advisory note. Its default is "unknown", NOT the
  # fail-closed "no" used for the snapshot flag: only "no" prints anything, and a
  # config this run could not read must not produce a note telling an operator to
  # fix a key that may already be right.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "file"]' > "$cfg"
  hermes_recall_read "$cfg"
  expect_eq "terminal: a readable config arms the global" "$HERMES_TERMINAL_TOOLSET" "no"
  ln -sf "$TMP/terminal-nowhere.yaml" "$TMP/terminal-link.yaml"
  hermes_recall_read "$TMP/terminal-link.yaml"
  expect_eq "terminal: an unreadable config re-arms the global to unknown" \
    "$HERMES_TERMINAL_TOOLSET" "unknown"
}

test_hermes_recall_edits() {
  local ws="$TMP/recall-ws" cfg="$TMP/recall-edit.yaml" real_ws
  mkdir -p "$ws"
  real_ws=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ws")

  # The file-readiness contract is unchanged by the recall work: an unapproved
  # `memory` survives a plain file-lane apply.
  printf '%s\n' 'terminal:' "  cwd: \"$real_ws\"" \
    'platform_toolsets:' '  api_server: ["web", "memory", "file"]' > "$cfg"
  expect_eq "recall: a stateful config is still file-lane ready" \
    "$(apply_status "$cfg" "$ws")" "ready"
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web", "memory"]' > "$cfg"
  expect_eq "recall: an unapproved apply still reports fix" "$(apply_status "$cfg" "$ws")" "fix"
  expect_eq "recall: an unapproved apply succeeds" "$(apply_status "$cfg" "$ws" apply)" "applied"
  expect_eq "recall: an unapproved apply preserves memory" \
    "$(grep -c 'api_server: \["web", "memory", "file"\]' "$cfg")" "1"

  # A bare key must never be narrowed to [file]: that would take the whole wide
  # default away and hand the user a scope they never chose.
  printf '%s\n' 'terminal:' "  cwd: \"$real_ws\"" 'platform_toolsets:' '  api_server:' > "$cfg"
  expect_eq "recall: a bare key needs no toolset change" "$(apply_status "$cfg" "$ws")" "ready"
  printf '%s\n' 'terminal:' '  cwd: "/nope"' 'platform_toolsets:' '  api_server:' > "$cfg"
  expect_eq "recall: a bare key applies only the cwd change" \
    "$(apply_status "$cfg" "$ws" apply)" "applied"
  if grep -q -- '- file' "$cfg"; then
    fail "recall: a bare key is not silently narrowed to [file]" "$(cat "$cfg")"
  else
    pass "recall: a bare key is not silently narrowed to [file]"
  fi

  # An approved removal and the file toolset are ONE before→after, not two
  # overlapping edits to the same line.
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web", "memory"]' > "$cfg"
  expect_eq "recall: approval folds into one before/after" \
    "$(hermes_config_analysis "$cfg" "$ws" analyze '["web", "memory"]' \
       | awk -F '\t' '$1 == "change" && $2 ~ /api_server/ { print $2; exit }')" \
    'platform_toolsets.api_server: ["web", "memory"] -> ["web", "file"]'
  expect_eq "recall: the combined edit applies" \
    "$(apply_status "$cfg" "$ws" apply '["web", "memory"]')" "applied"
  expect_eq "recall: the combined edit lands as one list" \
    "$(grep -c 'api_server: \["web", "file"\]' "$cfg")" "1"

  # The approval is bound to the exact list shown, so a config edited between the
  # preview and the yes refuses instead of overwriting someone else's change.
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$cfg"
  expect_eq "recall: a stale approval refuses" \
    "$(apply_status "$cfg" "$ws" apply '["memory"]')" "manual"
  expect_eq "recall: a stale approval changed nothing" "$(grep -c memory "$cfg")" "1"

  printf '%s\n' 'platform_toolsets:' '  api_server:' '  - web   # keep me' '  - memory' \
    '  cli:' '  - hermes-cli' > "$cfg"
  expect_eq "recall: block removal applies" \
    "$(apply_status "$cfg" "" apply-recall '["web", "memory"]')" "applied"
  if grep -q '^  - web   # keep me$' "$cfg" && ! grep -q 'memory' "$cfg" \
     && grep -q '^  - hermes-cli$' "$cfg"; then
    pass "recall: block removal deletes one line and keeps the rest verbatim"
  else
    fail "recall: block removal deletes one line and keeps the rest verbatim" "$(cat "$cfg")"
  fi

  # The comment restriction is an INLINE-form rule: a block item's own trailing
  # comment travels with the line it annotates, and cannot be orphaned onto a
  # neighbour it was never about.
  printf '%s\n' 'platform_toolsets:' '  api_server:' '  - web' '  - memory  # why is this here' > "$cfg"
  expect_eq "recall: a commented block item is still fixable" \
    "$(recall_field "$cfg" recall_fix)" "literal"
  expect_eq "recall: a commented block item is removed" \
    "$(apply_status "$cfg" "" apply-recall '["web", "memory"]')" "applied"
  if ! grep -q 'why is this here' "$cfg" && grep -q '^  - web$' "$cfg"; then
    pass "recall: a removed block item takes its own comment with it"
  else
    fail "recall: a removed block item takes its own comment with it" "$(cat "$cfg")"
  fi

  # Emptying a block key would leave YAML null, which hands the wide default —
  # memory included — straight back. It has to become an explicit empty list.
  printf '%s\n' 'platform_toolsets:' '  api_server:' '  - memory' > "$cfg"
  expect_eq "recall: removing the last entry applies" \
    "$(apply_status "$cfg" "" apply-recall '["memory"]')" "applied"
  expect_eq "recall: an emptied list is written explicit" \
    "$(grep -c 'api_server: \[\]' "$cfg")" "1"
  expect_eq "recall: an emptied list re-reads clear" "$(recall_field "$cfg" recall)" "clear"

  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web", "memory"]' > "$cfg"
  expect_eq "recall: a recall-only apply succeeds" \
    "$(apply_status "$cfg" "" apply-recall '["web", "memory"]')" "applied"
  if grep -q 'cwd: "/nope"' "$cfg" && grep -q 'api_server: \["web"\]' "$cfg"; then
    pass "recall: a recall-only apply leaves cwd and the file toolset alone"
  else
    fail "recall: a recall-only apply leaves cwd and the file toolset alone" "$(cat "$cfg")"
  fi
}

# "toolset" carries nearly every sentence on the Hermes path and Hermes's own
# docs are the only other place it is defined. The gloss is load-bearing, so it
# is pinned the way the rest of this screen is: printed once, on the first Hermes
# screen of the run, whichever route reached it — including the all-clear one,
# which still uses the word.
test_hermes_toolset_gloss() {
  local saved_home="$HOME" out cfg=".hermes/config.yaml"
  # hermes_recall_report sets the run-long latch in the CALLER's shell, so its
  # transcript cannot be taken through a command substitution: the subshell would
  # swallow the very latch the last case here is about.
  report_once() { hermes_recall_report > "$TMP/gloss.out" 2>&1; out=$(cat "$TMP/gloss.out"); }

  reset_recall_run
  recall_home "gloss"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  hermes_recall_read "$HOME/$cfg"
  report_once
  expect_eq "gloss: the word is defined exactly once" \
    "$(printf '%s\n' "$out" | grep -c "is Hermes's name for a named group of tools")" "1"
  case "$out" in *"file"*) pass "gloss: the definition names the file toolset" ;;
    *) fail "gloss: the definition names the file toolset" "$out" ;; esac
  # Recall is BOTH names in this connector's vocabulary. A gloss that defined
  # only `memory` would leave an operator fixing half of it.
  case "$out" in *session_search*) pass "gloss: recall is defined as both names" ;;
    *) fail "gloss: recall is defined as both names" "$out" ;; esac
  # The heading has to say this is not the file-lane question, because on the
  # commonest route it prints under the file-lane banner.
  case "$out" in *"not part of the file lane"*)
      pass "gloss: the memory screen names itself as separate from the file lane" ;;
    *) fail "gloss: the memory screen names itself as separate from the file lane" "$out" ;; esac
  case "$out" in *"not required for file transfer"*)
      pass "gloss: the screen says the removal is not needed for file transfer" ;;
    *) fail "gloss: the screen says the removal is not needed for file transfer" "$out" ;; esac

  # An all-clear screen still says "toolset", so it still owes the definition.
  reset_recall_run
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "file"]' > "$HOME/$cfg"
  hermes_recall_read "$HOME/$cfg"
  report_once
  expect_eq "gloss: a clean scope defines the word too" \
    "$(printf '%s\n' "$out" | grep -c "is Hermes's name for a named group of tools")" "1"

  # …and the run-long latch covers the gloss as well: a second reach prints
  # nothing at all, so the word cannot be re-defined mid-run.
  report_once
  expect_eq "gloss: a second reach repeats nothing" "$out" ""

  unset -f report_once
  HOME="$saved_home"
}

# What the approved Hermes edit REACHES, and the fact that it is driven by the
# analyzer's change kinds rather than by matching the sentence printed above it.
# The three shapes are genuinely different screens: a cwd-only edit has no
# "toolset list beside it" to talk about, and a toolset-only edit must not warn
# about a root key it is not writing.
test_hermes_change_reach_note() {
  local saved_home="$HOME" ws out real_ws cfg=".hermes/config.yaml"

  reset_recall_run
  recall_home "reach-note"
  ws="$TMP/reach-note-ws"; mkdir -p "$ws"
  real_ws=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ws")

  # cwd only: the file toolset is already there.
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web", "file"]' > "$HOME/$cfg"
  hermes_analysis_read "$HOME/$cfg" "$ws" analyze
  out=$(hermes_change_reach_note 2>&1)
  case "$out" in *"terminal.cwd reaches further"*)
      pass "reach note: a cwd change states the root-key reach" ;;
    *) fail "reach note: a cwd change states the root-key reach" "$out" ;; esac
  case "$out" in *"The toolset list is this API server's own"*)
      fail "reach note: a cwd-only change does not describe a toolset edit" "$out" ;;
    *) pass "reach note: a cwd-only change does not describe a toolset edit" ;; esac

  # toolset only: cwd already matches the shared folder.
  printf '%s\n' 'terminal:' "  cwd: \"$real_ws\"" \
    'platform_toolsets:' '  api_server: ["web"]' > "$HOME/$cfg"
  hermes_analysis_read "$HOME/$cfg" "$ws" analyze
  out=$(hermes_change_reach_note 2>&1)
  case "$out" in *"The toolset list is this API server's own"*)
      pass "reach note: a toolset change states the per-surface reach" ;;
    *) fail "reach note: a toolset change states the per-surface reach" "$out" ;; esac
  case "$out" in *"terminal.cwd reaches further"*)
      fail "reach note: a toolset-only change does not warn about a key it will not write" "$out" ;;
    *) pass "reach note: a toolset-only change does not warn about a key it will not write" ;; esac

  # Both, which is the shape a fresh Hermes install actually lands in.
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web"]' > "$HOME/$cfg"
  hermes_analysis_read "$HOME/$cfg" "$ws" analyze
  out=$(hermes_change_reach_note 2>&1)
  case "$out" in *"terminal.cwd reaches further"*)
      pass "reach note: a combined edit states the root-key reach" ;;
    *) fail "reach note: a combined edit states the root-key reach" "$out" ;; esac
  case "$out" in *"The toolset list is this API server's own"*)
      pass "reach note: a combined edit states the per-surface reach too" ;;
    *) fail "reach note: a combined edit states the per-surface reach too" "$out" ;; esac
  # The reach must never be claimed for surfaces this parser cannot see. It reads
  # one key at the root of one file; naming the CLI or cron agents would be a
  # claim about software behaviour it has not measured.
  case "$out" in *" CLI"*|*cron*)
      fail "reach note: no unmeasured Hermes surface is named" "$out" ;;
    *) pass "reach note: no unmeasured Hermes surface is named" ;; esac

  # THE FAIL-OPEN GUARD. A change whose kind is missing or unrecognised must fall
  # through to the widest honest statement, never to silence — approving a change
  # whose reach could not be named as though it were narrow is the failure this
  # whole mechanism exists to prevent.
  HERMES_ANALYSIS_CHANGES=("terminal.cwd: (absent) -> \"/srv\"")
  HERMES_ANALYSIS_CHANGE_KINDS=()
  out=$(hermes_change_reach_note 2>&1)
  case "$out" in *"terminal.cwd reaches further"*)
      pass "reach note: a change with no kind gets the widest statement" ;;
    *) fail "reach note: a change with no kind gets the widest statement" "$out" ;; esac
  HERMES_ANALYSIS_CHANGES=("something new: a -> b")
  HERMES_ANALYSIS_CHANGE_KINDS=("brand-new-kind")
  out=$(hermes_change_reach_note 2>&1)
  case "$out" in *"terminal.cwd reaches further"*)
      pass "reach note: an unrecognised kind gets the widest statement" ;;
    *) fail "reach note: an unrecognised kind gets the widest statement" "$out" ;; esac
  case "$out" in *"The toolset list is this API server's own"*)
      fail "reach note: an unrecognised kind claims no narrow reach" "$out" ;;
    *) pass "reach note: an unrecognised kind claims no narrow reach" ;; esac

  HERMES_ANALYSIS_CHANGES=(); HERMES_ANALYSIS_CHANGE_KINDS=()
  HOME="$saved_home"
}

test_hermes_recall_operator_flow() {
  local saved_home="$HOME" out rc cfg digest_before
  cfg=".hermes/config.yaml"

  reset_recall_run
  recall_home "flow"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  # Two answers, because the step now asks two questions on this path: no to the
  # removal, then yes to seeing the by-hand instructions. A flat CONFIRM_ANSWER=n
  # would decline both and leave the "hands back the manual edit" assertion
  # passing on the skip note alone — green for the wrong reason.
  CONFIRM_SCRIPT="n:y"
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: a declined removal returns nonzero" "$rc" "1"
  case "$out" in *memory*) pass "recall step: a declined removal names the finding" ;;
    *) fail "recall step: a declined removal names the finding" "$out" ;; esac
  case "$out" in *"take memory and session_search out of the"*)
      pass "recall step: a declined removal hands back the manual edit" ;;
    *) fail "recall step: a declined removal hands back the manual edit" "$out" ;; esac
  expect_eq "recall step: a declined removal changed nothing" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"

  # …and the other answer to the same second question: declining the disclosure
  # prints no YAML at all. Without this case the door could be wired shut and
  # every assertion above would still pass.
  reset_recall_run
  CONFIRM_ANSWER="n"
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: a declined disclosure still returns nonzero" "$rc" "1"
  case "$out" in *"Hermes memory scope"*)
      pass "recall step: a declined disclosure keeps the finding on screen" ;;
    *) fail "recall step: a declined disclosure keeps the finding on screen" "$out" ;; esac
  case "$out" in *"take memory and session_search out of the"*)
      fail "recall step: a declined disclosure prints no by-hand steps" "$out" ;;
    *) pass "recall step: a declined disclosure prints no by-hand steps" ;; esac
  expect_no_snapshot_recommendation "recall step: a declined disclosure" "$out"
  expect_eq "recall step: a declined disclosure changed nothing" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"

  reset_recall_run
  CONFIRM_ANSWER="y"
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: an accepted removal returns zero" "$rc" "0"
  expect_eq "recall step: an accepted removal wrote the narrow list" \
    "$(grep -c 'api_server: \["web"\]' "$HOME/$cfg")" "1"

  reset_recall_run
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: a clean scope passes" "$rc" "0"
  case "$out" in *"stays Conduck's"*) pass "recall step: a clean scope says so" ;;
    *) fail "recall step: a clean scope says so" "$out" ;; esac

  reset_recall_run
  CONFIRM_ANSWER="y"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["hermes-api-server"]' > "$HOME/$cfg"
  digest_before=$(config_digest "$HOME/$cfg")
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: a bundle returns nonzero" "$rc" "1"
  expect_eq "recall step: a bundle is never rewritten" \
    "$(grep -c 'hermes-api-server' "$HOME/$cfg")" "1"
  # A bundle is described, never rewritten — so the ONE question this screen may
  # ask is the read-only disclosure, and it must be that one. Counting "no
  # [confirm] at all" stopped meaning that the moment the by-hand instructions
  # went behind a door: it would pass for a screen that asked nothing AND for one
  # that grew a second, mutating prompt. So the shape is pinned instead — exactly
  # one confirmation, and it is the read-only one — plus the file is proven
  # byte-identical across the step, which is the claim the old assertion was
  # really making.
  expect_confirm_shape "recall step: a bundle" "$out" "gateway.hermes.show_recall_manual"
  expect_eq "recall step: a bundle is not offered as an edit" \
    "$(printf '%s' "$out" | grep -c 'action=gateway.hermes.remove_recall')" "0"
  expect_eq "recall step: a bundle leaves the file byte-identical" \
    "$(config_digest "$HOME/$cfg")" "$digest_before"
  # Describing it is not enough: the operator is left holding a by-hand edit, so
  # the step owes them the replacement list and what choosing it costs.
  expect_snapshot_recommendation "recall step: a bundle" "$out"

  reset_recall_run
  CONFIRM_ANSWER="y"
  printf '%s\n' 'terminal:' '  cwd: "/tmp"' > "$HOME/$cfg"
  digest_before=$(config_digest "$HOME/$cfg")
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: the wide default returns nonzero" "$rc" "1"
  case "$out" in *"default bundle"*) pass "recall step: the wide default is named as the default" ;;
    *) fail "recall step: the wide default is named as the default" "$out" ;; esac
  expect_confirm_shape "recall step: the wide default" "$out" "gateway.hermes.show_recall_manual"
  expect_eq "recall step: the wide default is not offered as an edit" \
    "$(printf '%s' "$out" | grep -c 'action=gateway.hermes.remove_recall')" "0"
  expect_eq "recall step: the wide default leaves the file byte-identical" \
    "$(config_digest "$HOME/$cfg")" "$digest_before"
  expect_snapshot_recommendation "recall step: the wide default" "$out"

  # A run whose whole promise is that it changes nothing may report but never gate.
  reset_recall_run
  CONFIRM_ANSWER="y"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  DRY_RUN=true
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: dry-run never blocks" "$rc" "0"
  expect_eq "recall step: dry-run changed nothing" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"

  reset_recall_run
  CONFIRM_ANSWER="y"
  REUSE_ONLY=true
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: reuse-only never blocks" "$rc" "0"
  expect_eq "recall step: reuse-only changed nothing" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"

  # Two passes in ONE run, with no reset in between. This is not hypothetical: the
  # wizard's exposure menu can send the operator back to the gateway choice, which
  # re-runs configure_hermes and with it this step. A no is a no for the whole run
  # — asking the same question again reads as nagging, not as consent.
  reset_recall_run
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  CONFIRM_ANSWER="n"
  hermes_recall_scope_step >/dev/null 2>&1
  CONFIRM_ANSWER="y"
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  case "$out" in *"[confirm]"*)
      fail "recall step: a second pass does not re-ask" "prompted again in the same run" ;;
    *) pass "recall step: a second pass does not re-ask" ;; esac
  expect_eq "recall step: a second pass still returns nonzero" "$rc" "1"
  expect_eq "recall step: a second pass changed nothing" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"

  reset_recall_run
  GW_KIND="openclaw"
  out=$(hermes_recall_scope_step 2>&1); rc=$?
  expect_eq "recall step: a non-Hermes gateway stays silent" "$out" ""
  expect_eq "recall step: a non-Hermes gateway passes" "$rc" "0"

  reset_recall_run
  HOME="$saved_home"
}

test_hermes_stale_file_preview() {
  local HOME="$TMP/hermes-preview-home" ws="$TMP/hermes-preview-workspace" out rc
  local cfg="$HOME/.hermes/config.yaml"
  mkdir -p "$HOME/.hermes" "$ws"
  # The preview offers only a cwd change. Another editor then revokes file
  # access. Approving that preview must not silently grant the tool back.
  printf '%s\n' 'terminal:' '  cwd: "/old"' 'platform_toolsets:' '  api_server: ["web", "file"]' > "$cfg"
  printf '%s\n' 'terminal:' '  cwd: "/old"' 'platform_toolsets:' '  api_server: ["web"]' > "$cfg.new"
  out=$(
    reset_recall_run
    confirm() {
      [ "$2" = "file.hermes.apply_config" ] || return 1
      cp "$cfg.new" "$cfg"
    }
    restart_hermes_for_config() { printf 'restarted\n'; }
    hermes_file_readiness_step "$ws" 2>&1
  ); rc=$?
  expect_eq "Hermes refuses stale file consent" "$rc" "1"
  if cmp -s "$cfg" "$cfg.new" && ! grep_var "$out" -q 'restarted'; then
    pass "Hermes leaves a concurrent tool revocation intact without restarting"
  else
    fail "Hermes leaves a concurrent tool revocation intact without restarting" "$out"
  fi
}

test_hermes_recall_file_lane() {
  local saved_home="$HOME" ws="$TMP/recall-lane-ws" real_ws out rc
  mkdir -p "$ws"
  real_ws=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ws")

  reset_recall_run
  recall_home "lane"
  CONFIRM_ANSWER="y"
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/.hermes/config.yaml"
  out=$(hermes_file_readiness_step "$ws" 2>&1); rc=$?
  expect_eq "recall lane: an accepted lane succeeds" "$rc" "0"
  expect_eq "recall lane: the combined list is written once" \
    "$(grep -c 'api_server: \["web", "file"\]' "$HOME/.hermes/config.yaml")" "1"
  case "$out" in *'["web", "memory"] -> ["web", "file"]'*)
      pass "recall lane: one combined before/after is shown" ;;
    *) fail "recall lane: one combined before/after is shown" "$out" ;; esac

  # An already file-ready config is still stateful, and the memory question is
  # asked on its own merits rather than skipped as "nothing to fix".
  reset_recall_run
  CONFIRM_ANSWER="y"
  printf '%s\n' 'terminal:' "  cwd: \"$real_ws\"" \
    'platform_toolsets:' '  api_server: ["web", "memory", "file"]' > "$HOME/.hermes/config.yaml"
  out=$(hermes_file_readiness_step "$ws" 2>&1); rc=$?
  expect_eq "recall lane: a ready-but-stateful config keeps its lane" "$rc" "0"
  expect_eq "recall lane: a ready-but-stateful config still loses memory" \
    "$(grep -c 'api_server: \["web", "file"\]' "$HOME/.hermes/config.yaml")" "1"

  # File readiness being unprovable does not make the memory scope unfixable:
  # it is a different question about the same line, and it decides how CHAT
  # behaves whether or not files ever work.
  reset_recall_run
  CONFIRM_ANSWER="y"
  printf '%s\n' 'terminal:' '  backend: remote' "  cwd: \"$real_ws\"" \
    'platform_toolsets:' '  api_server: ["web", "memory", "file"]' > "$HOME/.hermes/config.yaml"
  out=$(hermes_file_readiness_step "$ws" 2>&1); rc=$?
  expect_eq "recall lane: an unusable lane is still dropped" "$rc" "1"
  expect_eq "recall lane: an unusable lane still fixes the scope" \
    "$(grep -c 'api_server: \["web", "file"\]' "$HOME/.hermes/config.yaml")" "1"
  case "$out" in *"cannot prove a safe Hermes file configuration"*)
      pass "recall lane: the manual reasons survive the scope edit" ;;
    *) fail "recall lane: the manual reasons survive the scope edit" "$out" ;; esac

  reset_recall_run
  CONFIRM_ANSWER="y"
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["hermes-api-server"]' > "$HOME/.hermes/config.yaml"
  out=$(hermes_file_readiness_step "$ws" 2>&1); rc=$?
  expect_eq "recall lane: a bundle config still gets its lane" "$rc" "0"
  expect_eq "recall lane: a bundle config keeps its bundle" \
    "$(grep -c 'hermes-api-server' "$HOME/.hermes/config.yaml")" "1"
  # The lane describes the bundle rather than rewriting it, so this is the one
  # screen that has to carry the by-hand replacement and its costs.
  expect_snapshot_recommendation "recall lane: a bundle config" "$out"

  # A no is a no for the whole run. Asking again at the next Hermes step would
  # read as nagging, not as consent.
  reset_recall_run
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/.hermes/config.yaml"
  CONFIRM_ANSWER="n"
  hermes_recall_scope_step >/dev/null 2>&1
  CONFIRM_ANSWER="y"
  out=$(hermes_file_readiness_step "$ws" 2>&1); rc=$?
  case "$out" in *"Remove Hermes's recall tools"*)
      fail "recall lane: a declined removal is not re-asked" "asked twice in one run" ;;
    *) pass "recall lane: a declined removal is not re-asked" ;; esac
  expect_eq "recall lane: a declined removal left memory in place" \
    "$(grep -c memory "$HOME/.hermes/config.yaml")" "1"

  reset_recall_run
  HOME="$saved_home"
}

# The reach of the report — the point of wiring it beyond the OPTIONAL file lane.
# A chat-only Hermes user never runs hermes_file_readiness_step, so without these
# call sites the common case never learns its gateway is stateful.
# configure_hermes sets GW_TOKEN/GW_AUTH/GW_LOCAL_PORT in the caller's shell, and
# the post-file-lane step sets the run-long recall latches in it, so NEITHER may be
# graded through a command substitution — a subshell would swallow exactly the
# globals these cases check. Their transcripts go to a file instead and come back
# in $out.
run_configure_hermes() {
  configure_hermes > "$TMP/reach-configure.out" 2>&1
  local rc=$?
  out=$(cat "$TMP/reach-configure.out")
  return $rc
}
run_post_recall_step() {
  hermes_recall_post_file_lane_step > "$TMP/reach-post.out" 2>&1
  local rc=$?
  out=$(cat "$TMP/reach-post.out")
  return $rc
}
run_file_readiness_step() { # run_file_readiness_step <workspace>
  hermes_file_readiness_step "$1" > "$TMP/reach-lane.out" 2>&1
  local rc=$?
  out=$(cat "$TMP/reach-lane.out")
  return $rc
}
# Restarts are the operator-visible cost of an edit, and the whole reason the
# question is asked after the file lane rather than before it. Both stub
# runners print a marked line, so one transcript can be counted either way.
count_hermes_restarts() { # count_hermes_restarts <transcript>
  printf '%s\n' "$1" | grep -c '^\[\(by-hand\|run_step\)\].*[Rr]estart Hermes'
}

test_hermes_recall_reach() {
  # configure_hermes writes the GW_* globals this suite's other cases rely on, so
  # they are saved and put back rather than left holding a fixture's values.
  local saved_home="$HOME" saved_id="${GW_ID:-}" saved_auth="${GW_AUTH:-}"
  local saved_token="${GW_TOKEN:-}" saved_port="${GW_LOCAL_PORT:-}"
  local saved_health="${GW_HEALTH_PATH:-}" saved_fs="${FS_URL:-}"
  local out rc body src n_live n_recall n_verify n_lane n_dry cfg=".hermes/config.yaml"
  local with_lane without_lane
  local ws="$TMP/reach-ws"
  mkdir -p "$ws"

  # --- the gateway step settles the API server, and NOT the memory question ---
  # Both are the same one line in config.yaml as the optional file lane's toolset
  # edit, so settling it here would edit and restart Hermes twice for one line —
  # on a run exposure can still abort.
  reset_recall_run
  recall_home "wizard"
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  CONFIRM_ANSWER="y"
  run_configure_hermes; rc=$?
  expect_eq "reach: the gateway step reports no memory finding" \
    "$(printf '%s' "$out" | grep -c 'Hermes memory scope')" "0"
  expect_eq "reach: the gateway step asks nothing about the scope" \
    "$(printf '%s' "$out" | grep -c '\[confirm\]')" "0"
  expect_eq "reach: the gateway step edits no Hermes config" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"
  # The product call: report and offer, NEVER block. A gateway that chats fine is
  # still pairable; a fresh Hermes is default-wide, so a blocking gate anywhere in
  # this flow would stop nearly every new user until they hand-edit YAML.
  expect_eq "reach: the gateway step never blocks" "$rc" "0"
  expect_eq "reach: the gateway step still completes the gateway config" "$GW_AUTH" "bearer"
  expect_eq "reach: the gateway step still reads the API server key" \
    "$GW_TOKEN" "fixture-api-server-key"
  expect_eq "reach: the gateway step no longer settles the memory question" \
    "$(declare -f configure_hermes | grep -c 'hermes_recall')" "0"
  # The 8645-vs-8642 challenge sells the full-agent API server on what the proxy
  # really lacks — tools and skills. Recall is not on that list: Conduck replays
  # the whole conversation every turn, so naming a gateway-side memory as a
  # capability here would contradict the removal this same run offers.
  expect_eq "reach: the 8645 challenge names tools and skills" \
    "$(declare -f configure_hermes | grep -c "carries Hermes's tools and skills")" "1"
  expect_eq "reach: the 8645 challenge does not sell memory as a capability" \
    "$(declare -f configure_hermes | grep -ci 'memory')" "0"

  # …and the same run reaches the operator after the file lane has had its say.
  FS_URL=""; FS_CRED=""
  run_post_recall_step; rc=$?
  expect_eq "reach: the post-file-lane step reports" \
    "$(printf '%s' "$out" | grep -c 'Hermes memory scope')" "1"
  expect_eq "reach: the post-file-lane step applies an accepted removal" \
    "$(grep -c 'api_server: \["web"\]' "$HOME/$cfg")" "1"
  expect_eq "reach: the post-file-lane step never blocks" "$rc" "0"

  # A chat-only run — the file lane declined, or rclone missing — is exactly the
  # case that has no other route to the finding.
  reset_recall_run
  printf '%s\n' 'terminal:' '  cwd: "/tmp"' > "$HOME/$cfg"
  CONFIRM_ANSWER="n"
  run_post_recall_step; rc=$?
  expect_eq "reach: a chat-only run still reports a default-wide config" \
    "$(printf '%s' "$out" | grep -c 'Hermes memory scope')" "1"
  case "$out" in *"default bundle"*) pass "reach: a chat-only run names the wide default" ;;
    *) fail "reach: a chat-only run names the wide default" "$out" ;; esac
  expect_eq "reach: a chat-only run never blocks" "$rc" "0"

  reset_recall_run
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  CONFIRM_ANSWER="n"
  run_post_recall_step; rc=$?
  expect_eq "reach: a declined removal does not fail setup" "$rc" "0"
  expect_eq "reach: a declined removal changes nothing" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"
  # A no is a no for the whole run, and so is any other settled answer: the step
  # is reached once per run, and a second reach must not re-open the question.
  CONFIRM_ANSWER="y"
  run_post_recall_step; rc=$?
  case "$out" in *"[confirm]"*)
      fail "reach: a second reach does not re-ask the memory question" "asked again" ;;
    *) pass "reach: a second reach does not re-ask the memory question" ;; esac
  expect_eq "reach: a second reach changes nothing after a no" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"
  expect_eq "reach: a second reach still returns zero" "$rc" "0"

  # The point of going after the lane: ONE before→after, ONE write, ONE restart
  # for a line both steps want to change — and no second question afterwards.
  reset_recall_run
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  CONFIRM_ANSWER="y"
  run_file_readiness_step "$ws"; rc=$?
  expect_eq "reach: the lane folds recall and file into one edit" \
    "$(grep -c 'api_server: \["web", "file"\]' "$HOME/$cfg")" "1"
  expect_eq "reach: the combined edit restarts Hermes once" \
    "$(count_hermes_restarts "$out")" "1"
  run_post_recall_step
  expect_eq "reach: a lane that already asked leaves the later step silent" "$out" ""

  # The same silence when the lane's answer leaves the scope unfixed. The question
  # was put to this operator once; repeating the by-hand fix a screen later is
  # nagging, not information — a no, and a shape this connector will not rewrite.
  reset_recall_run
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  CONFIRM_ANSWER="n"
  run_file_readiness_step "$ws"
  expect_eq "reach: the lane put the question" \
    "$(printf '%s' "$out" | grep -c 'Hermes memory scope')" "1"
  run_post_recall_step
  expect_eq "reach: a removal declined in the lane is not re-offered" "$out" ""

  reset_recall_run
  printf '%s\n' 'terminal:' '  cwd: "/nope"' \
    'platform_toolsets:' '  api_server: ["hermes-api-server"]' > "$HOME/$cfg"
  CONFIRM_ANSWER="y"
  run_file_readiness_step "$ws"
  run_post_recall_step
  expect_eq "reach: a shape the lane already explained is not explained twice" "$out" ""

  reset_recall_run
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "file"]' > "$HOME/$cfg"
  CONFIRM_ANSWER="y"
  run_post_recall_step; rc=$?
  expect_eq "reach: a clean scope is reported as clean" \
    "$(printf '%s' "$out" | grep -c "stays Conduck's")" "1"
  case "$out" in *"[confirm]"*) fail "reach: a clean scope asks nothing" "prompted anyway" ;;
    *) pass "reach: a clean scope asks nothing" ;; esac

  # The replacement list is a fact about Hermes's own API-server default, not
  # about this run's pairing. Whether a file lane rides — the (FS_URL, FS_CRED)
  # pair build_pairing_payload_json tests — cannot narrow what the operator's
  # OTHER clients of that same API server are left with, so both shapes have to
  # print the same list, and it has to be the hard-coded one.
  reset_recall_run
  printf '%s\n' 'terminal:' '  cwd: "/tmp"' > "$HOME/$cfg"
  FS_URL="https://files.example.test"; FS_CRED="fixture-file-secret"
  # A wide default is a shape this connector will not rewrite, so the by-hand
  # instructions — and with them the list under test — are behind the read-only
  # disclosure. This case is about WHICH list gets printed, so it has to open
  # that door; reset_recall_run's default "n" would leave both sides empty and
  # the comparison would pass on two blanks.
  CONFIRM_ANSWER="y"
  run_post_recall_step
  with_lane=$(hint_advice_line "$out")
  reset_recall_run
  CONFIRM_ANSWER="y"
  FS_URL="https://files.example.test"; FS_CRED=""
  run_post_recall_step
  without_lane=$(hint_advice_line "$out")
  FS_URL=""; FS_CRED=""
  if advice_names_match "$with_lane" "$EXPECTED_ADVICE_NAMES" \
     && [ "$without_lane" = "$with_lane" ]; then
    pass "reach: the printed list is the same with and without a file lane"
  else
    fail "reach: the printed list is the same with and without a file lane" \
         "with='$with_lane' without='$without_lane'"
  fi

  # A run whose whole promise is that it changes nothing may report but never gate.
  reset_recall_run
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/$cfg"
  CONFIRM_ANSWER="y"
  DRY_RUN=true
  run_post_recall_step; rc=$?
  expect_eq "reach: dry-run reports the finding it would act on" \
    "$(printf '%s' "$out" | grep -c 'Hermes memory scope')" "1"
  expect_eq "reach: dry-run changes no Hermes config" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"
  expect_eq "reach: dry-run does not fail setup" "$rc" "0"

  reset_recall_run
  CONFIRM_ANSWER="y"
  REUSE_ONLY=true
  run_post_recall_step; rc=$?
  expect_eq "reach: reuse-only reports the finding" \
    "$(printf '%s' "$out" | grep -c 'Hermes memory scope')" "1"
  expect_eq "reach: reuse-only changes no Hermes config" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/$cfg")" "1"
  expect_eq "reach: reuse-only does not fail setup" "$rc" "0"

  reset_recall_run
  GW_KIND="openclaw"
  run_post_recall_step; rc=$?
  expect_eq "reach: a non-Hermes gateway stays silent" "$out" ""
  expect_eq "reach: a non-Hermes gateway passes" "$rc" "0"

  # Pinned as source, not behavior: `|| die` is a product decision the founder
  # owns, and a future edit that quietly adds one would otherwise only surface as
  # a support ticket from a user who cannot pair a working gateway.
  expect_eq "reach: both setup call sites are explicitly non-blocking" \
    "$(declare -f hermes_recall_post_file_lane_step hermes_recall_checked_handoff_step \
       | grep -c 'hermes_recall_scope_step || true')" "2"
  expect_eq "reach: neither setup call site can die" \
    "$(declare -f hermes_recall_post_file_lane_step hermes_recall_checked_handoff_step \
       | grep -c '\bdie\b')" "0"

  # Wiring, not behavior: run_setup needs a whole wizard run to exercise, but the
  # ORDER is the part that matters — after the file lane so one line is edited
  # once, and before the dry-run exit so a planned run still reports.
  src=$(sed -n '/^run_setup()/,/^}/p' "$ROOT/src/99-main.inc.sh")
  n_lane=$(grep_var "$src" -n -m1 '^  setup_file_lane$' | cut -d: -f1)
  n_recall=$(grep_var "$src" -n -m1 '^  hermes_recall_post_file_lane_step$' | cut -d: -f1)
  n_dry=$(grep_var "$src" -n -m1 'print_plan' | cut -d: -f1)
  if [ -n "$n_lane" ] && [ -n "$n_recall" ] && [ -n "$n_dry" ] \
     && [ "$n_recall" -gt "$n_lane" ] && [ "$n_recall" -lt "$n_dry" ]; then
    pass "reach: setup asks after the file lane and before the dry-run exit"
  else
    fail "reach: setup asks after the file lane and before the dry-run exit" \
      "lane=$n_lane recall=$n_recall plan=$n_dry"
  fi

  # --- --show-code, which pairs an ALREADY-configured gateway ---
  # A profile is written once; the gateway keeps changing. Nothing in the saved
  # profile or the live exposure checks can see a scope that drifted back.
  reset_recall_run
  recall_home "showcode"
  rm -f "$HOME/$cfg"          # drifted back to Hermes's own wide default
  REUSE_ONLY=true             # --show-code forces this; --dry-run is rejected
  FS_URL=""
  out=$(show_qr_recall_scope 2>&1); rc=$?
  expect_eq "reach: show-code reports a drifted scope" \
    "$(printf '%s' "$out" | grep -c 'Hermes memory scope')" "1"
  expect_eq "reach: show-code never blocks the code" "$rc" "0"
  expect_snapshot_recommendation "reach: a gateway-only re-show" "$out"
  if [ -e "$HOME/$cfg" ]; then
    fail "reach: show-code writes no Hermes config" "config.yaml was created"
  else
    pass "reach: show-code writes no Hermes config"
  fi

  # show_qr_recover_file_lane can legitimately downgrade a saved lane to
  # gateway-only, and that downgrade is about THIS pairing's fileServer block. It
  # says nothing about the toolsets the operator's API server should keep, so the
  # printed list must not move with it — same list either way, and the same one
  # the setup path prints.
  local saved_cred="${FS_CRED:-}"
  reset_recall_run
  REUSE_ONLY=true
  FS_URL="https://files.example.test"
  FS_CRED="fixture-file-secret"
  out=$(show_qr_recall_scope 2>&1); rc=$?
  with_lane=$(hint_advice_line "$out")

  reset_recall_run
  REUSE_ONLY=true
  FS_URL="https://files.example.test"
  FS_CRED=""
  out=$(show_qr_recall_scope 2>&1); rc=$?
  without_lane=$(hint_advice_line "$out")
  FS_CRED="$saved_cred"
  if advice_names_match "$with_lane" "$EXPECTED_ADVICE_NAMES" \
     && [ "$without_lane" = "$with_lane" ]; then
    pass "reach: the re-show prints the same list with and without a file lane"
  else
    fail "reach: the re-show prints the same list with and without a file lane" \
         "with='$with_lane' without='$without_lane'"
  fi

  reset_recall_run
  GW_KIND="openclaw"
  REUSE_ONLY=true
  out=$(show_qr_recall_scope 2>&1); rc=$?
  expect_eq "reach: show-code stays silent for a non-Hermes profile" "$out" ""
  expect_eq "reach: show-code passes for a non-Hermes profile" "$rc" "0"

  # Wiring, not behavior: running the whole re-show needs a live tailnet and a
  # saved profile, but the ORDER is the part that matters — a stale profile must
  # die in show_qr_check_live without collecting a warning it cannot act on, and
  # verify_all must separate the finding from the code itself.
  body=$(declare -f run_show_qr)
  n_live=$(grep_var "$body" -n -m1 'show_qr_check_live' | cut -d: -f1)
  n_recall=$(grep_var "$body" -n -m1 'show_qr_recall_scope' | cut -d: -f1)
  n_verify=$(grep_var "$body" -n -m1 'verify_all' | cut -d: -f1)
  if [ -n "$n_live" ] && [ -n "$n_recall" ] && [ -n "$n_verify" ] \
     && [ "$n_recall" -gt "$n_live" ] && [ "$n_recall" -lt "$n_verify" ]; then
    pass "reach: the re-show reports between the drift gate and verification"
  else
    fail "reach: the re-show reports between the drift gate and verification" \
      "live=$n_live recall=$n_recall verify=$n_verify"
  fi

  reset_recall_run
  HOME="$saved_home"; GW_ID="$saved_id"; GW_AUTH="$saved_auth"; GW_TOKEN="$saved_token"
  GW_LOCAL_PORT="$saved_port"; GW_HEALTH_PATH="$saved_health"; FS_URL="$saved_fs"
}

# --- the --check-server handoff ----------------------------------------------
# A check that passes offers to continue into setup with the address it graded,
# and that handoff pairs it as a CUSTOM server — the check proved one endpoint,
# not a gateway product. So the Hermes question has to be reached by attribution
# instead of by kind, and attribution has to be conservative in ONE direction:
# telling someone their unrelated gateway keeps a memory it does not keep is
# worse than never mentioning it. Every case below that is not a full match must
# stay silent.
handoff_env() { # handoff_env <line...> — writes ~/.hermes/.env for the fixture home
  printf '%s\n' "$@" > "$HOME/.hermes/.env"
}

test_hermes_checked_handoff() {
  local saved_home="$HOME" saved_auth="${GW_AUTH:-}" saved_token="${GW_TOKEN:-}"
  local saved_kind="${GW_KIND:-}" saved_fs="${FS_URL:-}" out rc src
  local key="fixture-api-server-key"

  HOME="$TMP/handoff-home"; rm -rf "$HOME"; mkdir -p "$HOME/.hermes"
  GW_AUTH="bearer"; GW_TOKEN="$key"
  handoff_env 'API_SERVER_ENABLED=true' 'API_SERVER_HOST=127.0.0.1' \
    'API_SERVER_PORT=8642' "API_SERVER_KEY=$key"

  expect_true "handoff: a full settings match attributes the address" \
    hermes_settings_match_url "http://127.0.0.1:8642"
  expect_true "handoff: localhost reaches the same 127.0.0.1 bind" \
    hermes_settings_match_url "http://localhost:8642"
  expect_false "handoff: another port on the same host is another service" \
    hermes_settings_match_url "http://127.0.0.1:8643"
  # 127.0.0.2 is a different listener, and a base path can route one listener to
  # anything at all — neither is the address Hermes declares.
  expect_false "handoff: another loopback bind is another listener" \
    hermes_settings_match_url "http://127.0.0.2:8642"
  expect_false "handoff: a base path is not attributable" \
    hermes_settings_match_url "http://127.0.0.1:8642/proxy"
  # The remote case this exists to protect: Hermes installed here, gateway
  # somewhere else. A tailnet name in front of THIS Hermes lands here too, and
  # silence is the right answer for both — from here they are indistinguishable.
  expect_false "handoff: an https address is never claimed as this machine" \
    hermes_settings_match_url "https://gw.example.test:8642"
  # Same address, same port, https — a TLS terminator in front of anything at all.
  # The scheme alone has to refuse it, or the loopback checks below would attribute
  # whatever sits behind someone else's certificate.
  expect_false "handoff: an https loopback address is not attributed either" \
    hermes_settings_match_url "https://localhost:8642"
  expect_false "handoff: an IPv6 address against an IPv4 bind stays silent" \
    hermes_settings_match_url "http://[::1]:8642"

  handoff_env 'API_SERVER_ENABLED=true' 'API_SERVER_HOST=::1' \
    'API_SERVER_PORT=8642' "API_SERVER_KEY=$key"
  expect_true "handoff: an IPv6 bind matches its own address" \
    hermes_settings_match_url "http://[::1]:8642"
  handoff_env 'API_SERVER_ENABLED=true' 'API_SERVER_HOST=0.0.0.0' \
    'API_SERVER_PORT=8642' "API_SERVER_KEY=$key"
  expect_true "handoff: a wildcard bind answers on any loopback address" \
    hermes_settings_match_url "http://127.0.0.2:8642"

  # Hermes's own default port, declared by omission.
  handoff_env 'API_SERVER_ENABLED=true' "API_SERVER_KEY=$key"
  expect_true "handoff: an undeclared port falls back to 8642 like Hermes does" \
    hermes_settings_match_url "http://127.0.0.1:8642"
  # …but a declaration this connector cannot read is NOT a statement that the
  # thing on 8642 is Hermes, so it must not inherit that fallback.
  handoff_env 'API_SERVER_ENABLED=true' 'API_SERVER_PORT=8642 # the full-agent server' \
    "API_SERVER_KEY=$key"
  expect_false "handoff: an unreadable port declaration attributes nothing" \
    hermes_settings_match_url "http://127.0.0.1:8642"

  handoff_env 'API_SERVER_ENABLED=false' 'API_SERVER_PORT=8642' "API_SERVER_KEY=$key"
  expect_false "handoff: a disabled API server attributes nothing" \
    hermes_settings_match_url "http://127.0.0.1:8642"
  handoff_env 'API_SERVER_ENABLED=true' 'API_SERVER_PORT=8642'
  expect_false "handoff: no declared key leaves nothing to correlate" \
    hermes_settings_match_url "http://127.0.0.1:8642"

  # The credential is the strongest evidence available without fingerprinting the
  # listener: the check AUTHENTICATED with it. A different token, or none, is not
  # this Hermes as far as anything on disk can prove.
  handoff_env 'API_SERVER_ENABLED=true' 'API_SERVER_PORT=8642' "API_SERVER_KEY=$key"
  GW_TOKEN="some-other-token"
  expect_false "handoff: a different credential is a different service" \
    hermes_settings_match_url "http://127.0.0.1:8642"
  GW_AUTH="none"; GW_TOKEN=""
  expect_false "handoff: a keyless check attributes nothing" \
    hermes_settings_match_url "http://127.0.0.1:8642"
  GW_AUTH="bearer"; GW_TOKEN="$key"

  rm -f "$HOME/.hermes/.env"
  expect_false "handoff: no Hermes install attributes nothing" \
    hermes_settings_match_url "http://127.0.0.1:8642"
  handoff_env 'API_SERVER_ENABLED=true' 'API_SERVER_PORT=8642' "API_SERVER_KEY=$key"

  # --- what the attributed handoff actually does ---
  # The kind stays custom: the app pairs exactly the address the check graded,
  # and an address match is not authority to run Hermes-specific setup steps.
  reset_recall_run
  GW_KIND="custom"
  CHECK_HANDOFF_LOCAL_HERMES=true
  FS_URL=""; FS_CRED=""
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/.hermes/config.yaml"
  CONFIRM_ANSWER="y"
  run_post_recall_step; rc=$?
  expect_eq "handoff: an attributed handoff reports the memory scope" \
    "$(printf '%s' "$out" | grep -c 'Hermes memory scope')" "1"
  case "$out" in *"matches this machine's Hermes API-server settings"*)
      pass "handoff: the report says why a Hermes finding appears on a custom gateway" ;;
    *) fail "handoff: the report says why a Hermes finding appears on a custom gateway" "$out" ;; esac
  case "$out" in *"not proof of which process holds that port"*)
      pass "handoff: the report claims a settings match, not certainty" ;;
    *) fail "handoff: the report claims a settings match, not certainty" "$out" ;; esac
  expect_eq "handoff: an accepted removal is applied" \
    "$(grep -c 'api_server: \["web"\]' "$HOME/.hermes/config.yaml")" "1"
  expect_eq "handoff: the paired gateway kind is untouched" "$GW_KIND" "custom"
  expect_eq "handoff: an attributed handoff never blocks" "$rc" "0"

  reset_recall_run
  GW_KIND="custom"
  CHECK_HANDOFF_LOCAL_HERMES=true
  printf '%s\n' 'platform_toolsets:' '  api_server: ["web", "memory"]' > "$HOME/.hermes/config.yaml"
  CONFIRM_ANSWER="n"
  run_post_recall_step; rc=$?
  expect_eq "handoff: a declined removal changes nothing" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/.hermes/config.yaml")" "1"
  expect_eq "handoff: a declined removal never blocks" "$rc" "0"
  expect_eq "handoff: a declined removal leaves the kind alone" "$GW_KIND" "custom"

  # An unattributed custom gateway is the ordinary case: a server this run knows
  # nothing about, and nothing is what it says.
  reset_recall_run
  GW_KIND="custom"
  CONFIRM_ANSWER="y"
  run_post_recall_step; rc=$?
  expect_eq "handoff: an unattributed custom gateway stays silent" "$out" ""
  expect_eq "handoff: an unattributed custom gateway passes" "$rc" "0"
  expect_eq "handoff: an unattributed custom gateway changes nothing" \
    "$(grep -c 'api_server: \["web", "memory"\]' "$HOME/.hermes/config.yaml")" "1"

  # Only a passing --check-server may attribute, and only while the graded
  # address still exists: the handoff clears GW_URL to rebuild it as HTTPS.
  src=$(sed -n '/^run_compat()/,/^}/p' "$ROOT/src/70-check-server.inc.sh")
  expect_eq "handoff: the server check is the only thing that sets the latch" \
    "$(printf '%s\n' "$src" | grep -c 'CHECK_HANDOFF_LOCAL_HERMES=true')" "1"
  # …and it sets it only under the settings match. An unconditional latch would
  # hand every passing check a Hermes finding about somebody else's gateway.
  expect_eq "handoff: the server check latches only on a settings match" \
    "$(printf '%s\n' "$src" | grep -A1 'if hermes_settings_match_url' \
       | grep -c 'CHECK_HANDOFF_LOCAL_HERMES=true')" "1"
  expect_eq "handoff: no other module sets the latch" \
    "$(grep -l 'CHECK_HANDOFF_LOCAL_HERMES=true' "$ROOT"/src/*.inc.sh | wc -l | tr -d ' ')" "1"

  reset_recall_run
  HOME="$saved_home"; GW_AUTH="$saved_auth"; GW_TOKEN="$saved_token"
  GW_KIND="$saved_kind"; FS_URL="$saved_fs"
}

wait_ready() { # <stdout-file> <pid>
  local i=0 line
  READY_PORT=""
  while [ "$i" -lt 100 ]; do
    line=$(head -n 1 "$1" 2>/dev/null)
    case "$line" in READY\ *) READY_PORT="${line#READY }"; return 0 ;; esac
    kill -0 "$2" 2>/dev/null || return 1
    i=$((i+1)); sleep 0.05
  done
  return 1
}

start_webdav() { # <mode> <dir> <password>
  local mode="$1" dir="$2" password="$3"
  : > "$TMP/webdav.out"
  : > "$TMP/webdav.capture"
  WEBDAV_PASS="$password" python3 "$WEBDAV" --mode "$mode" --port 0 \
    --dir "$dir" --user conduck --capture "$TMP/webdav.capture" \
    > "$TMP/webdav.out" 2> "$TMP/webdav.err" &
  WEBDAV_PID=$!
  wait_ready "$TMP/webdav.out" "$WEBDAV_PID"
}

stop_webdav() {
  [ -n "$WEBDAV_PID" ] && kill "$WEBDAV_PID" 2>/dev/null
  [ -n "$WEBDAV_PID" ] && wait "$WEBDAV_PID" 2>/dev/null
  WEBDAV_PID=""
}

start_adapter() { # <mode> <dir> <token>
  local mode="$1" dir="$2" token="$3"
  : > "$TMP/adapter.out"
  CONDUCK_FILES_DIR="$dir" CONDUCK_TOKEN="$token" \
    python3 "$ADAPTER" --mode "$mode" --port 0 \
    > "$TMP/adapter.out" 2> "$TMP/adapter.err" &
  ADAPTER_PID=$!
  wait_ready "$TMP/adapter.out" "$ADAPTER_PID"
}

stop_adapter() {
  [ -n "$ADAPTER_PID" ] && kill "$ADAPTER_PID" 2>/dev/null
  [ -n "$ADAPTER_PID" ] && wait "$ADAPTER_PID" 2>/dev/null
  ADAPTER_PID=""
}

# Test override: the supervisor itself is out of scope for the loopback fixture;
# the readiness function must still prove its authenticated byte behavior.
fs_unit_active() { return 0; }

test_local_service_gate() {
  local served="$TMP/local-service" password="local-service-secret"
  mkdir -p "$served"
  start_webdav good "$served" "$password" || {
    fail "local authenticated service gate" "fixture failed to start"; return; }
  FS_UNIT="$TMP/fake.service"
  FS_FOLDER="$served"
  FS_LOCAL_PORT="$READY_PORT"
  FS_CRED="$password"
  expect_true "local authenticated service gate" fs_local_service_ready
  stop_webdav

  start_webdav delete-lies "$served" "$password" || {
    fail "local lying DELETE is repaired and re-proven" "fixture failed to start"; return; }
  FS_LOCAL_PORT="$READY_PORT"
  expect_true "local lying DELETE is repaired and re-proven" fs_local_service_ready
  stop_webdav

  printf '%s\n' 'unrelated file must survive' > "$served/unrelated-victim.txt"
  start_webdav delete-swaps-symlink "$served" "$password" || {
    fail "local cleanup refuses replacement symlink" "fixture failed to start"; return; }
  FS_LOCAL_PORT="$READY_PORT"
  if fs_local_service_ready; then
    fail "local cleanup refuses replacement symlink" "replacement symlink earned a clean pass"
  elif [ "$(cat "$served/unrelated-victim.txt" 2>/dev/null)" = "unrelated file must survive" ] \
       && [ -n "$(find "$served" -maxdepth 1 -type l \
                   -name 'conduck-connect-local-probe-*.txt' -print -quit)" ]; then
    pass "local cleanup refuses replacement symlink"
  else
    fail "local cleanup refuses replacement symlink" "unrelated target changed or exact symlink was followed"
  fi
  stop_webdav

  start_webdav no-final-newline "$served" "$password" || {
    fail "local newline mismatch is rejected" "fixture failed to start"; return; }
  FS_LOCAL_PORT="$READY_PORT"
  expect_false "local newline mismatch is rejected" fs_local_service_ready
  stop_webdav

  start_webdav open "$served" "$password" || {
    fail "open local service is rejected" "fixture failed to start"; return; }
  FS_LOCAL_PORT="$READY_PORT"
  expect_false "open local service is rejected" fs_local_service_ready
  stop_webdav
}

LAST_AGENT_PAYLOAD=""
LAST_AGENT_TIMEOUT=""
doctor_chat_request() {
  local out
  LAST_AGENT_PAYLOAD="$1"
  LAST_AGENT_TIMEOUT="${2:-}"
  out=$(printf '%s' "$1" | curl -q -sS --max-time 10 \
    -H "Authorization: Bearer $GW_TOKEN" \
    -H 'Content-Type: application/json' \
    --data-binary @- -w '\n%{http_code}' "$GW_URL/v1/chat/completions") || return 1
  DCC_CODE="${out##*$'\n'}"
  DCC_BODY="${out%$'\n'*}"
  return 0
}

# A single hint for every outcome points the wrong way for most of them: a file
# server that refused the request, a temp file this script could not stage, and a
# chat that never came back all reach the same screen, and sending any of them to
# config keys this run applied and re-checked ninety seconds earlier costs the
# operator the one fact that would have told them where to look.
#
# Graded on the CATEGORY, never on the reason text. That is the whole design
# claim, so it is also what these cases exercise: the reason string is left empty
# throughout and every branch still has to answer correctly.
test_agent_file_lane_reason_branching() {
  local saved_kind="${GW_KIND:-}" saved_model="${GW_MODEL:-}" k out hint
  local seen="" dup=""

  # Every kind must produce a hint, and the ones this run can distinguish must
  # not collapse onto the configuration answer.
  GW_MODEL=""
  for k in visibility listing turn transport harness cleanup output-boundary unsupported; do
    AGENT_FILE_PROBE_REASON_KIND="$k"
    hint=$(agent_file_lane_fix_hint "Hermes" "Hermes's file toolset and terminal.cwd")
    [ -n "$hint" ] || fail "reason branch: $k has a fix hint" "empty"
  done

  # The hop the agent-created folder adds, and the one the ambiguous category has
  # to offer: nothing exists at the named path before the turn, so a write tool
  # that cannot make a directory fails while every byte-level capability is fine.
  AGENT_FILE_PROBE_REASON_KIND="output-boundary"
  out=$(agent_file_lane_cause_notes "Hermes" "Hermes's file toolset and terminal.cwd" 2>&1)
  case "$out" in *"not create the folders above it"*)
      pass "reason branch: the ambiguous case offers a missing folder-creation ability" ;;
    *) fail "reason branch: the ambiguous case offers a missing folder-creation ability" "$out" ;; esac

  # The compatibility class this direction accepts in exchange, and the only
  # branch that names it: the agent owns the folder now, so a file server that
  # cannot read into it delivers nothing while every other step reads green. A
  # branch that blamed the agent here would send an operator to fix the one half
  # that demonstrably worked.
  AGENT_FILE_PROBE_REASON_KIND="listing"
  out=$(agent_file_lane_cause_notes "Hermes" "Hermes's file toolset and terminal.cwd" 2>&1)
  case "$out" in *"did everything asked of it"*)
      pass "reason branch: an unreadable folder credits the agent" ;;
    *) fail "reason branch: an unreadable folder credits the agent" "$out" ;; esac
  case "$out" in *"readable by the account your file server runs as"*)
      pass "reason branch: an unreadable folder names the permission cause" ;;
    *) fail "reason branch: an unreadable folder names the permission cause" "$out" ;; esac
  hint=$(agent_file_lane_fix_hint "Hermes" "Hermes's file toolset and terminal.cwd")
  case "$hint" in *terminal.cwd*|*toolset*)
      fail "reason branch: an unreadable folder is not blamed on the config" "$hint" ;;
    *) pass "reason branch: an unreadable folder is not blamed on the config" ;; esac

  # The kinds where the transport is what FAILED must not repeat the old claim
  # that the transport worked.
  for k in transport harness cleanup turn; do
    AGENT_FILE_PROBE_REASON_KIND="$k"
    out=$(agent_file_lane_cause_notes "Hermes" "Hermes's file toolset and terminal.cwd" 2>&1)
    case "$out" in *"The transport worked"*)
        fail "reason branch: $k does not claim the transport worked" "$out" ;;
      *) pass "reason branch: $k does not claim the transport worked" ;; esac
  done

  # The ambiguous one. It may LIST the model — that possibility is invisible
  # otherwise, because nothing on this screen ever names the model — and it may
  # never assert it, so the configuration has to stay on the list beside it.
  AGENT_FILE_PROBE_REASON_KIND="output-boundary"
  out=$(agent_file_lane_cause_notes "Hermes" "Hermes's file toolset and terminal.cwd" 2>&1)
  case "$out" in *"cannot"*) pass "reason branch: the ambiguous case says it cannot tell" ;;
    *) fail "reason branch: the ambiguous case says it cannot tell" "$out" ;; esac
  case "$out" in *"may not call tools at all"*)
      pass "reason branch: the ambiguous case lists the model as a possibility" ;;
    *) fail "reason branch: the ambiguous case lists the model as a possibility" "$out" ;; esac
  case "$out" in *"terminal.cwd"*)
      pass "reason branch: the ambiguous case still lists the configuration" ;;
    *) fail "reason branch: the ambiguous case still lists the configuration" "$out" ;; esac

  # The model is named, because "it may be the model" is not checkable otherwise.
  # Hermes normally has no model configured, so the no-model wording is the one
  # most operators actually see.
  GW_MODEL=""
  case "$(agent_probe_model_label "Hermes")" in *"own default model"*)
      pass "reason branch: an unnamed model is described as the gateway's default" ;;
    *) fail "reason branch: an unnamed model is described as the gateway's default" \
            "$(agent_probe_model_label "Hermes")" ;; esac
  GW_MODEL="mixtral-8x7b"
  case "$(agent_probe_model_label "Hermes")" in *mixtral-8x7b*)
      pass "reason branch: a configured model is named" ;;
    *) fail "reason branch: a configured model is named" "$(agent_probe_model_label "Hermes")" ;; esac
  # A model id is a foreign string that reaches the terminal, so it goes through
  # the same sanitiser as every other one.
  expect_eq "reason branch: the model label is sanitised" \
    "$(declare -f agent_probe_model_label | grep -c 'safe_display')" "1"

  # OpenClaw and Hermes do not share a configuration, so the same kind has to
  # produce a different answer for each. One hint for both is how an OpenClaw
  # user gets sent to ~/.hermes.
  AGENT_FILE_PROBE_REASON_KIND="output-boundary"
  seen=$(agent_file_lane_fix_hint "OpenClaw" "OpenClaw's workspace/tool policy")
  dup=$(agent_file_lane_fix_hint "Hermes" "Hermes's file toolset and terminal.cwd")
  if [ "$seen" != "$dup" ]; then
    pass "reason branch: the two agents get their own configuration answer"
  else
    fail "reason branch: the two agents get their own configuration answer" "both said '$seen'"
  fi

  # The custom path calls this same routine with NO config hint, because this
  # wizard configures nothing agent-side on a gateway it did not set up. Every
  # branch has to answer without one, and the two ways that goes wrong are both
  # pinned: a sentence left with a hole where the hint used to be, and a clause
  # crediting keys "this run applied and re-checked" when it applied none.
  for k in visibility listing turn transport harness cleanup output-boundary unsupported; do
    AGENT_FILE_PROBE_REASON_KIND="$k"
    out=$(agent_file_lane_cause_notes "your agent" "" 2>&1)
    [ -n "$out" ] || fail "custom cause notes: $k says something" "empty"
    case "$out" in *"not about ."*|*"not at ."*|*"- ."*|*"this run applied and re-checked"*)
        fail "custom cause notes: $k claims no configuration this wizard never wrote" "$out" ;;
      *) pass "custom cause notes: $k claims no configuration this wizard never wrote" ;; esac
  done

  # The kinds where the file server, the chat request, or this script's own
  # staging is what failed must not claim the transport worked — that claim, made
  # flatly for all seven kinds, is the defect this branching exists to remove.
  for k in transport harness cleanup turn; do
    AGENT_FILE_PROBE_REASON_KIND="$k"
    out=$(agent_file_lane_cause_notes "your agent" "" 2>&1)
    case "$out" in *"The transport worked"*)
        fail "custom cause notes: $k does not claim the transport worked" "$out" ;;
      *) pass "custom cause notes: $k does not claim the transport worked" ;; esac
  done

  # The one kind whose finding is about the file server rather than the agent has
  # to keep saying so: the snapshot proved the write finished before the reply, so
  # a paragraph that offers "your server may have no file tools" is pointing at
  # the half that demonstrably worked.
  AGENT_FILE_PROBE_REASON_KIND="visibility"
  out=$(agent_file_lane_cause_notes "your agent" "" 2>&1)
  case "$out" in *"did finish writing"*)
      pass "custom cause notes: a visibility failure credits the write that finished" ;;
    *) fail "custom cause notes: a visibility failure credits the write that finished" "$out" ;; esac
  case "$out" in *"no file tools"*)
      fail "custom cause notes: a visibility failure does not suggest missing file tools" "$out" ;;
    *) pass "custom cause notes: a visibility failure does not suggest missing file tools" ;; esac

  # The same rule for the kind that is newly possible now the folder belongs to
  # the agent. Every step the agent owns passed here, so a paragraph offering
  # "maybe your server has no file tools" is the wrong half again.
  AGENT_FILE_PROBE_REASON_KIND="listing"
  out=$(agent_file_lane_cause_notes "your agent" "" 2>&1)
  case "$out" in *"did everything asked of it"*)
      pass "custom cause notes: an unreadable folder credits the agent" ;;
    *) fail "custom cause notes: an unreadable folder credits the agent" "$out" ;; esac
  case "$out" in *"no file tools"*)
      fail "custom cause notes: an unreadable folder does not suggest missing file tools" "$out" ;;
    *) pass "custom cause notes: an unreadable folder does not suggest missing file tools" ;; esac

  # …and the genuinely ambiguous one keeps the answer that is correct for the
  # commonest custom gateway, which is that nothing on the host is wrong.
  AGENT_FILE_PROBE_REASON_KIND="output-boundary"
  out=$(agent_file_lane_cause_notes "your agent" "" 2>&1)
  case "$out" in *"has no file tools at"*)
      pass "custom cause notes: the ambiguous case names a plain model server" ;;
    *) fail "custom cause notes: the ambiguous case names a plain model server" "$out" ;; esac

  # The routing itself, because the defect is a SECOND copy of the paragraph
  # rather than a wrong string in the first: a custom gate that grew its own flat
  # block would satisfy every case above and still tell an operator whose file
  # server refused the probe that their agent is what failed.
  expect_eq "custom gate: the cause paragraph comes from the shared category routine" \
    "$(declare -f custom_agent_file_lane_gate | grep -c 'agent_file_lane_cause_notes')" "1"

  GW_KIND="$saved_kind"; GW_MODEL="$saved_model"
  AGENT_FILE_PROBE_REASON_KIND=""
}

# The one question both listing loci ask — the wizard's sentinel here, and the
# doctor's FILES_LISTING / FILE_E2E in the assembled script — graded against the
# rules the APP applies in FileServerClient.parseListing. The verdict has to be
# the client's verdict: a checker that accepts a body the client refuses hands an
# operator a green setup and a lane that never delivers a file.
#
# Most rows below are 207s that a matcher reading basenames out of the document
# calls a hit: a foreign origin, a grandchild, a percent-encoded escape, a
# not-found propstat row, a directory, a truncated document, a duplicate. Each is
# the app refusing or dropping something no looser reading would.
slv() { # slv <body> -> the mirror's verdict for output.txt in /box/out-abc/
  printf '%s' "$1" | strict_listing_verdict "http://127.0.0.1:8080/box/out-abc/" "output.txt"
}

test_strict_listing_mirror() {
  local head='<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:">'
  local selfrow='<d:response><d:href>/box/out-abc/</d:href><d:propstat><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>'
  local ok200='<d:propstat><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
  local tailx='</d:multistatus>'
  local big many

  expect_eq "listing mirror: a direct child is present" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href>$ok200</d:response>$tailx")" \
    "PRESENT"
  expect_eq "listing mirror: a relative href resolves as a child" \
    "$(slv "$head$selfrow<d:response><d:href>output.txt</d:href>$ok200</d:response>$tailx")" \
    "PRESENT"
  expect_eq "listing mirror: a folder without it is absent, not refused" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/other.txt</d:href>$ok200</d:response>$tailx")" \
    "ABSENT"
  expect_eq "listing mirror: an empty folder is absent" \
    "$(slv "$head$selfrow$tailx")" "ABSENT"

  # Provenance — every href must land on the requested origin as an exact direct
  # child, or the body is not describing the folder that was asked about.
  expect_eq "listing mirror: an href on another origin refuses the body" \
    "$(slv "$head$selfrow<d:response><d:href>http://elsewhere.invalid/box/out-abc/output.txt</d:href>$ok200</d:response>$tailx")" \
    "REFUSED:entryOutsideCollection"
  expect_eq "listing mirror: a grandchild refuses the body" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/sub/output.txt</d:href>$ok200</d:response>$tailx")" \
    "REFUSED:entryOutsideCollection"
  expect_eq "listing mirror: a percent-encoded escape refuses the body" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/%2E%2E%2Foutput.txt</d:href>$ok200</d:response>$tailx")" \
    "REFUSED:entryOutsideCollection"

  # Completeness and shape — a body understood in part is refused whole, because
  # a truncated listing is indistinguishable from a real short one.
  expect_eq "listing mirror: a truncated document refuses" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href>$ok200")" \
    "REFUSED:malformedBody"
  expect_eq "listing mirror: a non-multistatus root refuses" \
    "$(slv '<html><body><d:href>/box/out-abc/output.txt</d:href></body></html>')" \
    "REFUSED:malformedBody"
  expect_eq "listing mirror: two hrefs in one response refuse" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href><d:href>/box/out-abc/output.txt</d:href>$ok200</d:response>$tailx")" \
    "REFUSED:malformedBody"
  expect_eq "listing mirror: a declared entity refuses" \
    "$(slv '<!DOCTYPE d:multistatus [<!ENTITY x "output.txt">]><d:multistatus xmlns:d="DAV:"><d:response><d:href>/box/out-abc/&x;</d:href></d:response></d:multistatus>')" \
    "REFUSED:malformedBody"
  expect_eq "listing mirror: an empty body refuses" "$(slv "")" "REFUSED:malformedBody"

  # Per-resource status — RFC 4918 lets a 207 carry rows about resources the
  # server does NOT have, and emitting one as an entry offers a file that is not
  # there.
  expect_eq "listing mirror: a not-found propstat row is dropped" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href><d:propstat><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>$tailx")" \
    "ABSENT"
  expect_eq "listing mirror: a not-found response status is dropped" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href><d:status>HTTP/1.1 404 Not Found</d:status>$ok200</d:response>$tailx")" \
    "ABSENT"
  expect_eq "listing mirror: a response with no propstat states nothing" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href></d:response>$tailx")" \
    "ABSENT"
  expect_eq "listing mirror: a 404 propstat beside a 200 one still counts" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href><d:propstat><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>$ok200</d:response>$tailx")" \
    "PRESENT"

  # A nested folder is not a deliverable, and one real collection cannot hold two
  # entries under one name.
  expect_eq "listing mirror: a collection child is not a deliverable" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>$tailx")" \
    "ABSENT"
  expect_eq "listing mirror: a repeated name refuses the body" \
    "$(slv "$head$selfrow<d:response><d:href>/box/out-abc/output.txt</d:href>$ok200</d:response><d:response><d:href>/box/out-abc/output.txt</d:href>$ok200</d:response>$tailx")" \
    "REFUSED:duplicateEntry"

  # Bounds — refused, never truncated: a silently shortened listing looks
  # complete, and the file that fell off it is simply never delivered.
  many=$(python3 -c '
rows = "".join(
    "<d:response><d:href>/box/out-abc/f%d.txt</d:href>"
    "<d:propstat><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>" % i
    for i in range(201))
print("<d:multistatus xmlns:d=\"DAV:\">" + rows + "</d:multistatus>", end="")') || many=""
  expect_eq "listing mirror: past the entry cap the body refuses" \
    "$(slv "$many")" "REFUSED:tooManyEntries"
  big=$(python3 -c '
pad = "<!--" + "p" * 300000 + "-->"
print("<d:multistatus xmlns:d=\"DAV:\">" + pad
      + "<d:response><d:href>/box/out-abc/output.txt</d:href>"
        "<d:propstat><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
      + "</d:multistatus>", end="")') || big=""
  expect_eq "listing mirror: past the byte cap the body refuses" \
    "$(slv "$big")" "REFUSED:bodyTooLarge"
}

# The same question asked from the SHARED corpus in tests/fixtures/webdav-listing:
# bodies on disk, byte-exact, each with the verdict both readers of a listing owe
# it. The cases above are this file's own; these are the contract the app's
# FileServerClient.parseListing must satisfy too, so a change to either parser
# has a net under it. See that directory's README.md.
#
# The body is redirected from the file rather than read into a variable on
# purpose: two fixtures sit exactly on the 256 KiB bound, and a command
# substitution would strip their trailing bytes and grade a different document.
test_strict_listing_corpus() {
  local dir="$ROOT/tests/fixtures/webdav-listing" manifest
  local name url want expected parity verdict rows=0 file
  manifest="$dir/manifest.tsv"
  if [ ! -f "$manifest" ]; then
    fail "listing corpus: the manifest is readable" "missing $manifest"
    return
  fi
  # The format marker, so a corpus reshaped without a version bump trips here
  # rather than in whatever reads it next.
  if grep -q '^# corpus-version: 1$' "$manifest"; then
    pass "listing corpus: the manifest declares the format it is in"
  else
    fail "listing corpus: the manifest declares the format it is in" "no corpus-version line"
  fi

  while IFS="$(printf '\t')" read -r name url want expected parity; do
    case "$name" in ''|'#'*) continue ;; esac
    rows=$((rows+1))
    file="$dir/$name.xml"
    if [ ! -f "$file" ]; then
      fail "listing corpus: $name has a body" "missing $name.xml"
      continue
    fi
    verdict=$(strict_listing_verdict "$url" "$want" < "$file")
    expect_eq "listing corpus: $name ($parity)" "$verdict" "$expected"
  done < "$manifest"

  [ "$rows" -gt 0 ] || fail "listing corpus: the manifest names cases" "no rows"

  # Both directions, so neither half can be added or dropped alone: a body with
  # no row is a case nobody grades, and a row with no body was caught above.
  for file in "$dir"/*.xml; do
    name=$(basename "$file" .xml)
    if grep -q "^$name	" "$manifest"; then
      continue
    fi
    fail "listing corpus: every body is graded" "$name.xml is named by no manifest row"
  done

  # The three cases that exist because the mirror once disagreed with the app on
  # exactly them. Named individually so a corpus edit cannot quietly retire the
  # regression it was written for.
  for name in proxy-stripped-prefix nested-response nfc-nfd-collision; do
    if grep -q "^$name	" "$manifest"; then
      pass "listing corpus: $name is still graded"
    else
      fail "listing corpus: $name is still graded" "the manifest no longer names it"
    fi
  done
}

test_agent_sentinel() {
  local served="$TMP/agent-sentinel" password="sentinel-secret" token="adapter-secret"
  local openclaw_payload uploaded_secret
  mkdir -p "$served"
  start_webdav good "$served" "$password" || {
    fail "agent byte sentinel" "WebDAV fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  FS_CRED="$password"
  FS_FOLDER="$served"
  GW_TOKEN="$token"
  GW_MODEL=""

  start_adapter files-good "$served" "$token" || {
    fail "agent byte sentinel" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  # start_adapter overwrote READY_PORT, while FS_URL intentionally retained the
  # WebDAV port captured above.
  GW_KIND="openclaw"
  CONDUCK_AGENT_CHAT_TIMEOUT_SECONDS=301
  if agent_file_probe; then
    pass "OpenClaw agent byte sentinel"
  else
    fail "OpenClaw agent byte sentinel" "$AGENT_FILE_PROBE_REASON"
  fi
  unset CONDUCK_AGENT_CHAT_TIMEOUT_SECONDS
  expect_eq "agent sentinel chat allows more than 30 seconds" \
    "$LAST_AGENT_TIMEOUT" "301"
  openclaw_payload="$LAST_AGENT_PAYLOAD"
  uploaded_secret=$(awk -F 'body=' '/^PUT .*-input\.txt body=/{value=$2} END{print value}' "$TMP/webdav.capture")
  if [ -n "$uploaded_secret" ] && [[ "$openclaw_payload" != *"$uploaded_secret"* ]]; then
    pass "agent sentinel content is unknown to the model"
  else
    fail "agent sentinel content is unknown to the model" "uploaded bytes were absent or leaked into the prompt"
  fi
  if printf '%s' "$openclaw_payload" | python3 -c '
import json, sys
d=json.load(sys.stdin)
t=d["messages"][0]["content"]
raise SystemExit(0 if "model" not in d and "Use read to read" in t and "Use write " in t else 1)
'; then
    pass "OpenClaw sentinel matches tools and app default-model request"
  else
    fail "OpenClaw sentinel matches tools and app default-model request" "wrong tool names or invented model"
  fi

  GW_KIND="hermes"
  if agent_file_probe; then
    pass "Hermes agent byte sentinel"
  else
    fail "Hermes agent byte sentinel" "$AGENT_FILE_PROBE_REASON"
  fi
  if printf '%s' "$LAST_AGENT_PAYLOAD" | python3 -c '
import json, sys
d=json.load(sys.stdin); t=d["messages"][0]["content"]
raise SystemExit(0 if "model" not in d and "Use read_file to read" in t and "Use write_file " in t else 1)
'; then
    pass "Hermes sentinel matches tools and app default-model request"
  else
    fail "Hermes sentinel matches tools and app default-model request" "wrong tool names or invented model"
  fi

  # A custom gateway is any OpenAI-compatible server, so the sentinel names no
  # tool at all. Before this, custom returned success without asking anything.
  # A model IS named here, unlike the two cases above: the app sends the model the
  # operator paired, and an Ollama/vLLM/LiteLLM box refuses a request without one.
  GW_KIND="custom"
  GW_MODEL="fixture-echo"
  if agent_file_probe; then
    pass "custom agent byte sentinel"
  else
    fail "custom agent byte sentinel" "$AGENT_FILE_PROBE_REASON"
  fi
  # The tool-directed phrasings are asserted absent by their exact wire spelling.
  # "read"/"write" as bare words cannot be the test: they are ordinary English and
  # also OpenClaw's tool names, so their absence would be unprovable either way.
  if printf '%s' "$LAST_AGENT_PAYLOAD" | python3 -c '
import json, sys
d=json.load(sys.stdin); t=d["messages"][0]["content"]
generic = "using whatever file tools you have" in t
tooled = ("Use read to" in t or "Use read_file to" in t
          or "Use write " in t or "Use write_file " in t)
guards = ("Finish the write before replying." in t
          and "Do not reconstruct or guess the file contents." in t)
raise SystemExit(0 if generic and not tooled and guards
                 and d.get("model") == "fixture-echo" else 1)
'; then
    pass "custom sentinel is tool-agnostic, keeps both false-green guards, and uses the paired model"
  else
    fail "custom sentinel is tool-agnostic, keeps both false-green guards, and uses the paired model" \
      "tool names, a missing guard clause, or the wrong model"
  fi

  # WHERE the file goes is said exactly once, in the one line the app itself
  # sends. A task that repeated the destination, or spelled out the mkdir, would
  # grade an imperative no real turn carries and would hide the exact behaviour
  # delivery depends on.
  #
  # The shape is pinned too, and both halves matter. TWO segments, because the
  # app's box sits under a conversation folder and creating a missing parent is
  # the part an agent write tool is likeliest to skip. A 32-hex nonce, because
  # nothing creates the path in advance, so randomness is the whole of
  # the freshness argument. And the input must NOT be inside either segment: a
  # file uploaded there would create the folder the agent is being measured on.
  if printf '%s' "$LAST_AGENT_PAYLOAD" | python3 -c '
import json, re, sys
t = json.load(sys.stdin)["messages"][0]["content"]
wire = re.findall(
    r"^\[Conduck file transfer\] Files you produce for this reply go in: "
    r"(conduck-connect-agent-([0-9a-f]{32})/out-\2)$", t, re.M)
saved = re.search(
    r"\(saved as conduck-connect-agent-([0-9a-f]{32})-input\.txt\)", t)
stale = ("ROOT of your working" in t or "root of your working" in t
         or "working-directory root" in t
         or "state its exact filename" in t
         or "plain reply text" in t
         or "conversation folder at the path shown" in t
         or "create the folder" in t or "mkdir" in t)
# One nonce derives every name, so an input staged under a different tag would
# mean the run registered paths it did not measure.
raise SystemExit(0 if len(wire) == 1 and saved and not stale
                 and saved.group(1) == wire[0][1] else 1)
'; then
    pass "sentinel names a two-segment 32-hex folder once, on the app's own wire line"
  else
    fail "sentinel names a two-segment 32-hex folder once, on the app's own wire line" \
      "the line is missing, duplicated, the wrong shape, or a retired directive survived"
  fi
  # The assertion that keeps the canary pointed the right way, and the one a
  # runtime check cannot make once cleanup has run: the probe creates NO folder.
  # The fleet scored 4/6 on a client-created folder and 16/18 on one the client
  # only named, because a folder made over WebDAV belongs to the file server's
  # user and the agent is refused inside it — so a probe that quietly issues a
  # MKCOL grades the losing shape and grades it green.
  expect_eq "the probe creates no folder of its own" \
    "$(declare -f agent_file_probe | grep -c 'MKCOL')" "0"
  GW_MODEL=""
  stop_adapter

  # The custom gate does not hard-drop like OpenClaw/Hermes: a plain model server
  # is EXPECTED to fail this, so the operator decides — and the default is out.
  # The same WebDAV fixture stays up until it is explicitly stopped: a reply-first
  # failure keeps its sentinel registry armed for the EXIT recheck, and that
  # recheck can only be proven against the server that served it.
  local lane_url="$FS_URL"
  start_adapter files-no-write "$served" "$token" || {
    fail "unproved custom lane defaults to being left out" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  VERIFY_FAILED=false
  CONFIRM_ANSWER="n"
  if custom_agent_file_lane_gate; then
    fail "unproved custom lane defaults to being left out" "gate unexpectedly passed"
  elif [ -z "$FS_URL" ] && [ -z "$FS_CRED" ] && [ "$FS_AGENT_PROOF" = "unproved" ]; then
    pass "unproved custom lane defaults to being left out"
  else
    fail "unproved custom lane defaults to being left out" "fileServer state survived the decline"
  fi
  expect_true "declined custom lane still proves its sentinel cleanup" \
    agent_file_probe_cleanup_backstop true
  stop_adapter

  FS_URL="$lane_url"; FS_CRED="$password"
  start_adapter files-no-write "$served" "$token" || {
    fail "unproved custom lane can be kept on purpose" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  CONFIRM_ANSWER="y"
  if custom_agent_file_lane_gate && [ -n "$FS_URL" ] && [ -n "$FS_CRED" ] \
     && [ "$FS_AGENT_PROOF" = "unproved" ]; then
    pass "unproved custom lane can be kept on purpose, still marked unproved"
  else
    fail "unproved custom lane can be kept on purpose, still marked unproved" \
      "an explicit yes did not keep the lane, or it was marked proved"
  fi
  expect_true "kept custom lane still proves its sentinel cleanup" \
    agent_file_probe_cleanup_backstop true
  stop_adapter

  # A doomed run must not spend a real five-minute agent turn to learn nothing:
  # emit_payload prints no code at all once a gateway check has failed.
  VERIFY_FAILED=true
  FS_URL="$lane_url"; FS_CRED="$password"
  LAST_AGENT_PAYLOAD=""
  if custom_agent_file_lane_gate; then
    fail "a failed gateway skips the custom sentinel entirely" "gate unexpectedly passed"
  elif [ -z "$LAST_AGENT_PAYLOAD" ] && [ -z "$FS_URL" ]; then
    pass "a failed gateway skips the custom sentinel entirely"
  else
    fail "a failed gateway skips the custom sentinel entirely" "an agent turn was spent anyway"
  fi

  # …and the same arithmetic on the kinds this wizard configured itself. They
  # reach the gate through a different arm of the case, so each is asserted
  # separately: a guard that sat inside the `custom` branch alone would leave
  # exactly the two paths that ALSO applied host edits paying for a turn whose
  # answer the run discards. Redirected to a file rather than captured in `$(…)`
  # — a command substitution would run the gate in a subshell and throw away
  # every state assignment the checks below are about.
  local doomed_kind doomed_out doomed_rc
  doomed_out="$TMP/doomed-gate.out"
  for doomed_kind in openclaw hermes; do
    GW_KIND="$doomed_kind"
    VERIFY_FAILED=true
    # "y" rather than the suite default of "n": a guard that ASKED instead of
    # returning must not be able to reach the same end state by way of a decline
    # that happens to drop the lane too. What the answer is doesn't matter once
    # the transcript is checked for the prompt marker below — this only removes
    # the accidental agreement.
    CONFIRM_ANSWER="y"
    FS_URL="$lane_url"; FS_CRED="$password"
    FS_AGENT_PROOF="unproved"
    FS_LANE_DROPPED_BY_CHECK=false
    LAST_AGENT_PAYLOAD=""
    doomed_rc=0
    agent_file_lane_gate > "$doomed_out" 2>&1 || doomed_rc=$?
    if [ "$doomed_rc" = "0" ]; then
      fail "a failed gateway skips the $doomed_kind sentinel entirely" "gate unexpectedly passed"
    elif [ -n "$LAST_AGENT_PAYLOAD" ]; then
      fail "a failed gateway skips the $doomed_kind sentinel entirely" "an agent turn was spent anyway"
    elif [ -n "$FS_URL" ] || [ -n "$FS_CRED" ]; then
      fail "a failed gateway skips the $doomed_kind sentinel entirely" "the lane survived into the payload"
    elif ! $FS_LANE_DROPPED_BY_CHECK; then
      fail "a failed gateway skips the $doomed_kind sentinel entirely" "the drop was not recorded as a check's doing"
    elif [ -n "$FS_AGENT_PROOF" ]; then
      # Cleared, not "unproved": unproved is a verdict on a sentinel that ran.
      fail "a failed gateway skips the $doomed_kind sentinel entirely" \
        "a sentinel that never ran was graded '$FS_AGENT_PROOF'"
    elif grep -q 'Asking' "$doomed_out"; then
      fail "a failed gateway skips the $doomed_kind sentinel entirely" \
        "announced a request it never made"
    elif grep -q '\[confirm\]' "$doomed_out"; then
      # A run that emits no code has nothing to offer a choice about, so the
      # guard returns rather than asking.
      fail "a failed gateway skips the $doomed_kind sentinel entirely" \
        "asked the operator a question this run cannot act on"
    else
      pass "a failed gateway skips the $doomed_kind sentinel entirely"
    fi
  done
  rm -f "$doomed_out"

  VERIFY_FAILED=false
  CONFIRM_ANSWER="n"
  FS_URL="$lane_url"; FS_CRED="$password"
  GW_KIND="openclaw"
  start_adapter files-good "$served" "$token" || {
    fail "agent sentinel continues after custom cases" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if [ -n "$(find "$served" -mindepth 1 -print -quit)" ]; then
    fail "agent sentinel exact cleanup" "probe artifacts remain"
  else
    pass "agent sentinel exact cleanup"
  fi

  # A green sentinel is proof for BYTES: its payload is a small text file, and no
  # format handler is ever exercised. The sentence saying so is printed on every
  # gateway kind — the two whose tool policy this run just wrote included, where a
  # policy edit is exactly what makes the unproved half look proved. Same
  # evidence, same scope, so the same sentence, out of one shared routine.
  #
  # The sentence names three things, not one: a tool the agent HOLDS is not
  # enough. Measured live, OpenClaw's pdf tool was present and permitted and
  # still failed every call, because the model behind it did not resolve — so
  # "tools, model, and provider" is the claim, and this pins that wording.
  local proved_out="$TMP/proved-gate.out"
  FS_URL="$lane_url"; FS_CRED="$password"
  FS_AGENT_PROOF=""
  if agent_file_lane_gate > "$proved_out" 2>&1 && [ "$FS_AGENT_PROOF" = "proved" ] \
     && [ -n "$FS_URL" ] && [ -n "$FS_CRED" ]; then
    pass "a green OpenClaw sentinel keeps the lane and grades it proved"
  else
    fail "a green OpenClaw sentinel keeps the lane and grades it proved" "$(cat "$proved_out")"
  fi
  case "$(cat "$proved_out")" in *"it depends on the gateway's tools, model, and provider"*)
      pass "a green OpenClaw sentinel still says which half it did not prove" ;;
    *) fail "a green OpenClaw sentinel still says which half it did not prove" \
            "$(cat "$proved_out")" ;; esac
  # Out of ONE routine, never a second copy: two hand-written paragraphs about
  # the same evidence are how the two gates drift into promising different things.
  expect_eq "the proof's scope comes from one shared routine, not a copy" \
    "$(declare -f agent_file_lane_gate custom_agent_file_lane_gate \
       | grep -c 'agent_file_proof_scope_note')" "2"
  rm -f "$proved_out"
  stop_adapter

  stop_webdav
  start_webdav first-output-404 "$served" "$password" || {
    fail "agent sentinel tolerates one fresh-listing miss" "WebDAV fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  start_adapter files-good "$served" "$token" || {
    fail "agent sentinel tolerates one fresh-listing miss" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  GW_KIND="openclaw"
  if agent_file_probe; then
    pass "agent sentinel tolerates one fresh-listing miss"
  else
    fail "agent sentinel tolerates one fresh-listing miss" "$AGENT_FILE_PROBE_REASON"
  fi
  stop_adapter

  export CONDUCK_FILES_LATE_DELAY=0.5
  start_adapter files-late-write "$served" "$token" || {
    unset CONDUCK_FILES_LATE_DELAY
    fail "OpenClaw reply-first late write is rejected" "adapter fixture failed to start"; stop_webdav; return; }
  unset CONDUCK_FILES_LATE_DELAY
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    fail "OpenClaw reply-first late write is rejected" "post-reply output earned a pass"
  # Searched through the whole served tree, not just its top level: the sentinel
  # the late write produces lands inside the folder the agent creates for it, so a
  # depth-limited search would report a clean folder without looking where the
  # artifact actually is, and the case would pass whether or not cleanup ran.
  elif [[ "$AGENT_FILE_PROBE_REASON" == *"replied before"* ]] \
       && [ -z "$(find "$served" -name 'output-*.txt' -print -quit)" ]; then
    pass "OpenClaw reply-first late write is rejected"
  else
    fail "OpenClaw reply-first late write is rejected" "wrong diagnostic or late artifact remained"
  fi
  stop_adapter

  start_adapter files-no-final-newline "$served" "$token" || {
    fail "OpenClaw newline-mismatch false green rejected" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    fail "OpenClaw newline-mismatch false green rejected" "missing final newline passed"
  elif [ -n "$AGENT_FILE_PROBE_REASON" ]; then
    pass "OpenClaw newline-mismatch false green rejected"
  else
    fail "OpenClaw newline-mismatch false green rejected" "failure had no diagnostic"
  fi
  stop_adapter

  start_adapter files-no-write "$served" "$token" || {
    fail "OpenClaw reply-only false green rejected" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  GW_KIND="openclaw"
  if agent_file_probe; then
    fail "OpenClaw reply-only false green rejected" "reply text passed without output bytes"
  elif [ -n "$AGENT_FILE_PROBE_REASON" ]; then
    pass "OpenClaw reply-only false green rejected"
  else
    fail "OpenClaw reply-only false green rejected" "failure had no diagnostic"
  fi
  stop_adapter

  start_adapter files-wrong-bytes "$served" "$token" || {
    fail "OpenClaw byte-mismatch false green rejected" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    fail "OpenClaw byte-mismatch false green rejected" "wrong output bytes passed"
  elif [ -n "$AGENT_FILE_PROBE_REASON" ]; then
    pass "OpenClaw byte-mismatch false green rejected"
  else
    fail "OpenClaw byte-mismatch false green rejected" "failure had no diagnostic"
  fi
  stop_adapter

  start_adapter files-no-write "$served" "$token" || {
    fail "failed agent sentinel omits file lane" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  FS_CRED="$password"
  if agent_file_lane_gate; then
    fail "failed agent sentinel omits file lane" "gate unexpectedly passed"
  elif [ -z "$FS_URL" ] && [ -z "$FS_CRED" ]; then
    pass "failed agent sentinel omits file lane"
  else
    fail "failed agent sentinel omits file lane" "fileServer state survived failure"
  fi
  expect_true "failed agent sentinel final cleanup" \
    agent_file_probe_cleanup_backstop true
  stop_adapter
  stop_webdav
}

# The capability delivery is actually built on, proven to FAIL the probe rather
# than degrade it — and the one it is NOT built on, proven not to fail it.
# Conduck names one folder per reply, creates nothing, and then reads exactly
# that folder, so PROPFIND is the whole route and there is nothing weaker to fall
# back to. MKCOL is not on that route at all: the app never issues one, so a lane
# that refuses the verb still delivers, and failing it would gate on a capability
# no turn uses.
test_agent_lane_capability_gates() {
  local served="$TMP/agent-capability" password="capability-secret" token="adapter-secret"
  local kind out
  mkdir -p "$served"
  GW_TOKEN="$token"
  GW_MODEL=""
  GW_KIND="openclaw"
  FS_FOLDER="$served"
  FS_CRED="$password"

  # A file server with no MKCOL at all, and an agent that creates its own folder:
  # that is a WORKING lane. The verb is still worth a case of its own, because
  # gating on it again is how a regression here would look — the probe has to
  # reach the same green verdict as it does on a lane that answers MKCOL.
  start_webdav no-mkcol "$served" "$password" || {
    fail "a lane that cannot create a folder still passes" "fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  start_adapter files-good "$served" "$token" || {
    fail "a lane that cannot create a folder still passes" "adapter fixture failed to start"
    stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    pass "a lane that cannot create a folder still passes"
  else
    fail "a lane that cannot create a folder still passes" "$AGENT_FILE_PROBE_REASON"
  fi
  agent_probe_abandon_registry
  stop_adapter
  stop_webdav

  # A refused PUT creates nothing. On a lane that also refuses DELETE the backstop
  # cannot prove its own cleanup, so it would warn the operator to remove paths
  # that were never created — the residue this suite exists to forbid. The probe
  # proves absence and says nothing instead.
  # A no-delete fixture cannot show this: its PUT succeeds, so there IS something
  # to remove. Only a lane that refuses both discriminates.
  # Assert on TEXT, not variables — agent_file_probe runs in a subshell here.
  rm -rf "$served"; mkdir -p "$served"
  start_webdav read-only "$served" "$password" || {
    fail "a refused upload leaves no residue warning" "fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  out=$(agent_file_probe 2>&1 || true)
  case "$out" in *"leanup was not proven"*)
      fail "a refused upload leaves no residue warning" "$out" ;;
    *) pass "a refused upload leaves no residue warning" ;; esac
  agent_probe_abandon_registry
  stop_webdav

  # No fixture mode refuses PROPFIND, and one is not worth adding to a shared
  # file for a single refusal: the gate is the response code, so answering 405
  # for exactly that verb reproduces the lane under test. Run in a subshell so
  # the override cannot outlive the case, and carry the verdict out on stdout —
  # a subshell's variables never reach the parent.
  rm -rf "$served"; mkdir -p "$served"
  start_webdav good "$served" "$password" || {
    fail "a lane that cannot answer PROPFIND fails the probe" "fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  out=$(
    eval "conduck_real_curl_fs_with_timeout() $(declare -f curl_fs_with_timeout | tail -n +2)"
    curl_fs_with_timeout() {
      local a
      for a in "$@"; do
        [ "$a" = "PROPFIND" ] && { printf '405'; return 0; }
      done
      conduck_real_curl_fs_with_timeout "$@"
    }
    agent_file_probe >/dev/null 2>&1 && printf 'PASSED' \
      || printf '%s' "$AGENT_FILE_PROBE_REASON_KIND"
  )
  if [ "$out" = "transport" ]; then
    pass "a lane that cannot answer PROPFIND fails the probe"
  else
    fail "a lane that cannot answer PROPFIND fails the probe" "probe reported '$out', not transport"
  fi
  agent_probe_abandon_registry
  stop_webdav

  # The whole point of the direction, end to end: an agent that writes a
  # byte-perfect, correctly named file BESIDE the folder it was told to make.
  # Every byte-level capability is present and the app would deliver nothing, so
  # a green verdict here would be the exact false pass the fleet measured.
  rm -rf "$served"; mkdir -p "$served"
  start_webdav good "$served" "$password" || {
    fail "a write beside the named folder is rejected" "fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  start_adapter files-writes-to-root "$served" "$token" || {
    fail "a write beside the named folder is rejected" "adapter fixture failed to start"
    stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    fail "a write beside the named folder is rejected" "a root write earned a pass"
  else
    kind="$AGENT_FILE_PROBE_REASON_KIND"
    case "$kind:$AGENT_FILE_PROBE_REASON" in
      "output-boundary:"*"before creating the folder"*)
        pass "a write beside the named folder is rejected" ;;
      *) fail "a write beside the named folder is rejected" "kind '$kind': $AGENT_FILE_PROBE_REASON" ;;
    esac
  fi
  agent_probe_abandon_registry
  # The fixture's root write is outside every registered name, so nothing removes
  # it and the next case would inherit it.
  rm -f "$served"/output-*.txt
  stop_adapter
  stop_webdav

  # The compatibility class this direction accepts: the agent creates the folder,
  # so the file server has to read something it did not create. A folder mode
  # 0700 under another user, or a server that indexes only its own writes, answers
  # this exact request with a listing that holds nothing — while a direct fetch of
  # the name still works. Conduck never fetches a name it did not read from a
  # listing, so this lane delivers nothing and the probe has to say so.
  rm -rf "$served"; mkdir -p "$served"
  start_webdav propfind-hides-contents "$served" "$password" || {
    fail "a folder the file server cannot list fails the probe" "fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  start_adapter files-good "$served" "$token" || {
    fail "a folder the file server cannot list fails the probe" "adapter fixture failed to start"
    stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    fail "a folder the file server cannot list fails the probe" "an unlistable folder earned a pass"
  else
    kind="$AGENT_FILE_PROBE_REASON_KIND"
    if [ "$kind" = "listing" ]; then
      pass "a folder the file server cannot list fails the probe"
    else
      fail "a folder the file server cannot list fails the probe" \
        "kind was '$kind', not listing: $AGENT_FILE_PROBE_REASON"
    fi
  fi
  agent_probe_abandon_registry
  stop_adapter
  stop_webdav

  # The wiring, not the parser: the mirror's rules are pinned row by row in
  # test_strict_listing_mirror, and this proves the sentinel actually asks it.
  # This 207 names the folder that was asked about and then points every entry
  # at another server — an answer the app refuses whole, and one a matcher
  # reading basenames out of the document reads as a delivered file.
  rm -rf "$served"; mkdir -p "$served"
  start_webdav listing-foreign-href "$served" "$password" || {
    fail "a listing Conduck refuses to read fails the probe" "fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  start_adapter files-good "$served" "$token" || {
    fail "a listing Conduck refuses to read fails the probe" "adapter fixture failed to start"
    stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    fail "a listing Conduck refuses to read fails the probe" "a refused listing earned a pass"
  else
    kind="$AGENT_FILE_PROBE_REASON_KIND"
    case "$kind:$AGENT_FILE_PROBE_REASON" in
      "listing:"*"entryOutsideCollection"*)
        pass "a listing Conduck refuses to read fails the probe" ;;
      *) fail "a listing Conduck refuses to read fails the probe" \
           "kind '$kind': $AGENT_FILE_PROBE_REASON" ;;
    esac
  fi
  agent_probe_abandon_registry
  stop_adapter
  stop_webdav
  rm -rf "$served"
}

test_agent_deadlines_and_cleanup() {
  local served="$TMP/agent-deadline" password="deadline-secret" token="adapter-secret"
  local t0 t1 elapsed warning warning_file box
  local tag="a1b2c3d4e5f60708a1b2c3d4e5f60708"
  mkdir -p "$served"
  WEBDAV_HANG_SECONDS=10
  start_webdav hang-output-get "$served" "$password" || {
    fail "hanging output GET obeys real deadline" "WebDAV fixture failed to start"; return; }
  unset WEBDAV_HANG_SECONDS
  FS_URL="http://127.0.0.1:$READY_PORT"
  FS_CRED="$password"
  FS_FOLDER="$served"
  GW_TOKEN="$token"
  GW_MODEL=""
  GW_KIND="openclaw"
  start_adapter files-good "$served" "$token" || {
    fail "hanging output GET obeys real deadline" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  CONDUCK_AGENT_OUTPUT_DEADLINE_MS=650
  CONDUCK_AGENT_OUTPUT_REQUEST_TIMEOUT_MS=150
  t0=$(agent_probe_now_ms)
  if agent_file_probe; then
    fail "hanging output GET obeys real deadline" "stalled downloads unexpectedly passed"
  else
    t1=$(agent_probe_now_ms)
    elapsed=$((t1 - t0))
    # Pin the ARM, not just the clock. An output-boundary failure also lands
    # under the deadline, so time alone would let a regression that gives up
    # before it ever reaches the stalled download pass this test under its own
    # name. "visibility" is the arm a stalled GET must fail at.
    if [ "$elapsed" -lt 2500 ] && [ -n "$AGENT_FILE_PROBE_REASON" ] \
       && [ "$AGENT_FILE_PROBE_REASON_KIND" = "visibility" ]; then
      pass "hanging output GET obeys real deadline"
    else
      fail "hanging output GET obeys real deadline" \
        "elapsed ${elapsed}ms, kind '${AGENT_FILE_PROBE_REASON_KIND}'"
    fi
  fi
  unset CONDUCK_AGENT_OUTPUT_DEADLINE_MS CONDUCK_AGENT_OUTPUT_REQUEST_TIMEOUT_MS
  stop_adapter
  stop_webdav

  rm -rf "$served"; mkdir -p "$served"
  start_webdav delete-lies "$served" "$password" || {
    fail "cleanup verifies post-delete 404" "WebDAV fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  start_adapter files-good "$served" "$token" || {
    fail "cleanup verifies post-delete 404" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    fail "cleanup verifies post-delete 404" "lying DELETE earned a clean pass"
  elif [ "$AGENT_PROBE_ACTIVE" = true ] && [ -n "$AGENT_FILE_PROBE_REASON" ]; then
    pass "cleanup verifies post-delete 404"
  else
    fail "cleanup verifies post-delete 404" "unproven cleanup was not retained"
  fi
  stop_adapter
  stop_webdav
  rm -rf "$served"; mkdir -p "$served"
  agent_probe_abandon_registry

  start_webdav delete-dir-lies "$served" "$password" || {
    fail "cleanup proves fallback directory absence" "WebDAV fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  start_adapter files-good "$served" "$token" || {
    fail "cleanup proves fallback directory absence" "adapter fixture failed to start"; stop_webdav; return; }
  GW_URL="http://127.0.0.1:$READY_PORT"
  if agent_file_probe; then
    fail "cleanup proves directory absence" "lying directory DELETE earned a clean pass"
  elif [ "$AGENT_PROBE_ACTIVE" = true ] \
       && [ -d "$served/$AGENT_PROBE_BOXKEY" ]; then
    pass "cleanup proves directory absence"
  else
    fail "cleanup proves directory absence" "directory absence was not checked/retained"
  fi
  stop_adapter
  stop_webdav
  rm -rf "$served"; mkdir -p "$served"
  agent_probe_abandon_registry

  start_webdav good "$served" "$password" || {
    fail "exact-name EXIT cleanup backstop" "WebDAV fixture failed to start"; return; }
  FS_URL="http://127.0.0.1:$READY_PORT"
  FS_CRED="$password"
  # The output lives two segments down, inside folders the AGENT creates, and the
  # input is a sibling of the outer one. Staging any of them anywhere else would
  # prove nothing about the cleanup that ships: the exact keys registered for
  # deletion are these, and a file of the same name elsewhere is a file this run
  # never created and must never delete.
  box="conduck-connect-agent-$tag/out-$tag"
  mkdir -p "$served/$box"
  printf 'owned\n' > "$served/conduck-connect-agent-$tag-input.txt"
  printf 'owned\n' > "$served/$box/output-$tag.txt"
  printf 'keep\n' > "$served/unrelated.txt"
  AGENT_PROBE_TAG="$tag"
  AGENT_PROBE_DIRKEY="conduck-connect-agent-$tag"
  AGENT_PROBE_BOXKEY="$box"
  AGENT_PROBE_INPUTKEY="$AGENT_PROBE_DIRKEY-input.txt"
  AGENT_PROBE_OUTPUTKEY="$box/output-$tag.txt"
  AGENT_PROBE_FS_URL="$FS_URL"
  AGENT_PROBE_FS_CRED="$FS_CRED"
  AGENT_PROBE_DIR_ARMED=true
  AGENT_PROBE_INPUT_ARMED=true
  AGENT_PROBE_OUTPUT_ARMED=true
  AGENT_PROBE_ACTIVE=true
  if agent_file_probe_cleanup_backstop \
     && [ -f "$served/unrelated.txt" ] \
     && [ ! -e "$served/conduck-connect-agent-$tag" ] \
     && [ ! -e "$served/conduck-connect-agent-$tag-input.txt" ]; then
    pass "exact-name EXIT cleanup backstop"
  else
    fail "exact-name EXIT cleanup backstop" "owned targets or unrelated file handled incorrectly"
  fi

  mkdir -p "$served/$box"
  printf 'small\n' > "$served/conduck-connect-agent-$tag-input.txt"
  printf 'not-the-small-sentinel-but-deliberately-larger\n' \
    > "$served/$box/output-$tag.txt"
  if ! agent_output_local_snapshot "$served" "$box/output-$tag.txt" \
       "$served/conduck-connect-agent-$tag-input.txt"; then
    pass "reply-boundary snapshot rejects wrong-sized output before comparison"
  else
    fail "reply-boundary snapshot rejects wrong-sized output before comparison" "wrong-sized output passed"
  fi

  # A byte-perfect sentinel at the served ROOT is the defect this direction exists
  # to catch, and it must not be graded as a pass: an agent that writes there
  # without creating the folder it was named delivers nothing to the app.
  cp "$served/conduck-connect-agent-$tag-input.txt" "$served/output-$tag.txt"
  rm -f "$served/$box/output-$tag.txt"
  if ! agent_output_local_snapshot "$served" "$box/output-$tag.txt" \
       "$served/conduck-connect-agent-$tag-input.txt"; then
    pass "reply-boundary snapshot rejects a byte-perfect output at the served root"
  else
    fail "reply-boundary snapshot rejects a byte-perfect output at the served root" "a root write passed"
  fi

  # …and one segment up, inside the outer folder rather than the box. This is the
  # near miss the app cannot deliver either: it lists exactly the named folder, so
  # a file one level above it is a file no listing ever reaches.
  cp "$served/conduck-connect-agent-$tag-input.txt" \
    "$served/conduck-connect-agent-$tag/output-$tag.txt"
  if ! agent_output_local_snapshot "$served" "$box/output-$tag.txt" \
       "$served/conduck-connect-agent-$tag-input.txt"; then
    pass "reply-boundary snapshot rejects an output one folder above the box"
  else
    fail "reply-boundary snapshot rejects an output one folder above the box" "a parent-folder write passed"
  fi
  rm -f "$served/output-$tag.txt"
  rm -f "$served/conduck-connect-agent-$tag-input.txt"
  rm -rf "$served/conduck-connect-agent-$tag"

  tag="b1c2d3e4f5a60718b1c2d3e4f5a60718"
  box="conduck-connect-agent-$tag/out-$tag"
  AGENT_PROBE_TAG="$tag"
  AGENT_PROBE_DIRKEY="conduck-connect-agent-$tag"
  AGENT_PROBE_BOXKEY="$box"
  AGENT_PROBE_INPUTKEY="$AGENT_PROBE_DIRKEY-input.txt"
  AGENT_PROBE_OUTPUTKEY="$box/output-$tag.txt"
  AGENT_PROBE_FS_URL="$FS_URL"
  AGENT_PROBE_FS_CRED="$FS_CRED"
  AGENT_PROBE_FS_FOLDER="$served"
  AGENT_PROBE_DIR_ARMED=false
  AGENT_PROBE_INPUT_ARMED=false
  AGENT_PROBE_OUTPUT_ARMED=true
  AGENT_PROBE_LATE_RISK=true
  AGENT_PROBE_ACTIVE=true
  warning_file="$TMP/future-write-warning.txt"
  agent_file_probe_cleanup_backstop true > "$warning_file" 2>&1
  warning=$(cat "$warning_file")
  if [[ "$warning" == *"$served/$box/output-$tag.txt"* ]] \
     && ! $AGENT_PROBE_ACTIVE; then
    pass "timeout/cancel cleanup prints exact future-write recovery"
  else
    fail "timeout/cancel cleanup prints exact future-write recovery" "exact later-recheck path was absent"
  fi
  # A late write recreates the folders too, so the recovery advice has to name the
  # folder as well as the file — an operator told only about the file leaves an
  # empty directory pair behind on a run this script warned them about.
  if [[ "$warning" == *"$served/conduck-connect-agent-$tag/"* ]]; then
    pass "timeout/cancel cleanup names the folder the late write recreates"
  else
    fail "timeout/cancel cleanup names the folder the late write recreates" "$warning"
  fi
  if grep -q 'agent_file_probe_cleanup_backstop true' "$ROOT/src/30-exposure.inc.sh" \
     && grep -q "trap 'exit 130' INT" "$ROOT/src/30-exposure.inc.sh"; then
    pass "EXIT and signal traps chain final sentinel cleanup"
  else
    fail "EXIT and signal traps chain final sentinel cleanup" "final cleanup hook/trap missing"
  fi
  stop_webdav
}

test_request_credential_controls() {
  local save_fs="$FS_CRED" save_gw="$GW_TOKEN" save_auth="$GW_AUTH"
  FS_CRED="safe"$'\r'"injected"
  expect_false "file curl refuses CR credential before request" \
    curl_fs -o /dev/null "http://127.0.0.1:1/"
  GW_AUTH="bearer"
  GW_TOKEN="safe"$'\n'"injected"
  expect_false "gateway curl refuses LF credential before request" \
    curl_gw -o /dev/null "http://127.0.0.1:1/"
  FS_CRED="$save_fs"; GW_TOKEN="$save_gw"; GW_AUTH="$save_auth"
}

test_show_code_live_folder() {
  local live_folder="$TMP/show-code-live-root"
  local stale_folder="$TMP/show-code-stale-profile-root"
  local output="$TMP/show-code-folder.out"
  if (
    json_get() {
      case "$2" in
        fileServer.url)       printf '%s' "https://files.example.test" ;;
        fileServer.localPort) printf '%s' "7443" ;;
        fileServer.folder)    printf '%s' "$stale_folder" ;;
      esac
    }
    existing_fs_config() {
      FS_CRED="fixture-file-secret"
      FS_LOCAL_PORT="5006"
      FS_FOLDER="$live_folder"
      FS_CRED_LEGACY_ARGV=false
      return 0
    }
    PROFILE_FILE="$TMP/unused-profile.json"
    FS_URL=""; FS_CRED=""; FS_LOCAL_PORT=""; FS_FOLDER=""
    show_qr_recover_file_lane > "$output" 2>&1 \
      && [ "$FS_FOLDER" = "$live_folder" ] \
      && [ "$FS_URL" = "https://files.example.test" ] \
      && [ "$FS_LOCAL_PORT" = "7443" ] \
      && grep -qF "using the structurally parsed live folder" "$output"
  ); then
    pass "show-code keeps structurally parsed live folder"
  else
    fail "show-code keeps structurally parsed live folder" "stale profile folder displaced the live service root"
  fi
}

# ============== the final screen may not spend a ✓ on an unmeasured half =====
#
# The measured bug: the pairing screen printed a green "File transfer" line
# whenever a file server rode in the code, including for gateways whose agent was
# never asked to touch the folder — the operator read a transport result as a
# capability. The summary is lifted rather than restated so a wording change in
# the shipped file is what this case grades. src/80-pairing.inc.sh is not sourced
# whole: emit_payload's module drags in the payload/QR globals this minimal
# runtime deliberately replaces.
eval "$(sed -n '/^pairing_capability_summary()/,/^}/p' "$ROOT/src/80-pairing.inc.sh")"
declare -F pairing_capability_summary >/dev/null \
  || { echo "could not lift pairing_capability_summary out of src/80-pairing.inc.sh" >&2; exit 2; }

test_pairing_capability_summary() {
  local out
  FS_URL="https://files.example.test"; FS_CRED="secret"; FS_AGENT_PROOF="proved"
  out=$(pairing_capability_summary)
  case "$out" in *"✓ File transfer — attachments via https://files.example.test"*)
      pass "a proved lane keeps its green capability line" ;;
    *) fail "a proved lane keeps its green capability line" "$out" ;; esac

  # The one that used to lie. Both non-proof states share a line, because the
  # summary states the OUTCOME and never depends on why — and "we asked and could
  # not prove it" and "nobody asked" are the same thing to the person scanning it.
  local state
  for state in "unproved" ""; do
    FS_AGENT_PROOF="$state"
    out=$(pairing_capability_summary)
    case "$out" in *"✓ File transfer"*)
        fail "an unproved lane ('${state:-none}') spends no ✓ on agent access" "$out"; continue ;;
    esac
    case "$out" in *"NOT proved able to use them"*)
        pass "an unproved lane ('${state:-none}') spends no ✓ on agent access" ;;
      *) fail "an unproved lane ('${state:-none}') spends no ✓ on agent access" "$out" ;; esac
  done

  # …and it still says the address, because a lane the operator chose to keep is
  # in the code and they have to know what got published.
  FS_AGENT_PROOF="unproved"
  out=$(pairing_capability_summary)
  case "$out" in *"https://files.example.test"*)
      pass "an unproved lane still names the address it published" ;;
    *) fail "an unproved lane still names the address it published" "$out" ;; esac
  # The app cannot be told, so the screen must say so — this is the only place
  # the difference between the two halves can ever reach the operator.
  case "$out" in *"shows file transfer as enabled either way"*)
      pass "an unproved lane says the app cannot record the caveat" ;;
    *) fail "an unproved lane says the app cannot record the caveat" "$out" ;; esac

  FS_URL=""; FS_CRED=""; FS_AGENT_PROOF=""
  out=$(pairing_capability_summary)
  case "$out" in *"File transfer is NOT included"*)
      pass "no lane still reports itself as not included" ;;
    *) fail "no lane still reports itself as not included" "$out" ;; esac
}

# ========================================= the served root, resolved + gated ==
#
# The measured bug: the wizard accepted a symlink as the shared folder, wrote it
# into the unit verbatim, certified it "byte-faithful" and offered to publish it.
# Pointed at $HOME it served ~/.ssh/authorized_keys and this connector's own 0600
# credential file over WebDAV. The doctor already refuses that root; setup must
# refuse the same one, and must record the RESOLVED path so the target cannot be
# swapped under a running server.
real_path_of() { python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1"; }

# ================== the no-default folder prompt, driven for real ============
#
# The measured bug: a custom gateway was handed an INVENTED default folder
# ($HOME/conduck-files) that had nothing to do with the operator's agent, and the
# override branch short-circuited past `confirm`, so the panel explaining what the
# folder IS was unreachable for exactly those operators. This drives the real
# helper — not the queue stub the flow cases use — because its whole job is the
# three answers `ask` cannot handle: a blank, an `i`, and a closed stdin.
test_shared_folder_prompt() {
  local out rc=0
  out=$(printf '%s\n' "" "relative/path" "/srv/agent-files" | fs_ask_shared_folder 2>/dev/null)
  expect_eq "folder prompt refuses a blank and a relative path, then takes the absolute one" \
    "$out" "/srv/agent-files"

  # The affordance `ask` never had. Without it the file.folder.override panel is
  # dead code for the one gateway kind with no default to fall back on.
  explain_prompt() { printf 'EXPLAINED %s\n' "$1"; }
  out=$(printf '%s\n' "i" "/srv/agent-files" | fs_ask_shared_folder 2>&1)
  case "$out" in *"EXPLAINED file.folder.override"*)
      pass "folder prompt reaches the shared-folder explanation" ;;
    *) fail "folder prompt reaches the shared-folder explanation" "$out" ;; esac
  unset -f explain_prompt

  # The prompt contract, at the one prompt whose answer is free text. `q` is
  # handed BACK on the exit status and NOTHING is written to stdout — a literal
  # "q" on stdout cannot carry the intent, because "q" is also an answer somebody
  # could legitimately type, and the caller reads stdout as the value. Acting on
  # it here instead would be worse still: this function always runs inside the
  # caller's $( ), where a quit_run stops the subshell and lets the run walk on.
  rc=0
  out=$(printf 'q\n' | fs_ask_shared_folder 2>/dev/null) || rc=$?
  expect_eq "folder prompt answers 'q' with the contract's stop status" "$rc" "11"
  expect_eq "folder prompt writes no value when the answer was a control key" "$out" ""

  rc=0
  fs_ask_shared_folder </dev/null >/dev/null 2>&1 || rc=$?
  expect_eq "folder prompt reports a closed stdin instead of spinning" "$rc" "1"

  # The prompt states its own controls, like every other prompt in the tool. This
  # is the assertion that would have caught an unlifted control_suffix: without it
  # the question renders with an empty parenthesis and nothing else here notices.
  out=$(printf '/srv/agent-files\n' | fs_ask_shared_folder 2>&1 >/dev/null)
  case "$out" in *"Enter = ask again; i = explain; q = stop"*)
      pass "folder prompt advertises the controls it honours" ;;
    *) fail "folder prompt advertises the controls it honours" "$out" ;; esac
  # Back is deliberately NOT advertised here — the gate that would receive it is
  # asked only where a default exists, and having no default is the whole reason
  # this prompt is reached. A prompt that took a key it never offered is the same
  # defect the contract exists to prevent, pointing the other way.
  case "$out" in *"b = back"*)
      fail "folder prompt does not offer a Back it cannot honour" "$out" ;;
    *) pass "folder prompt does not offer a Back it cannot honour" ;; esac
}

# Why prompt_into exists, proved in the shell where it matters.
#
# The primitives are all read with $(…). A `quit_run` fired from inside that
# command substitution stops the SUBSHELL and returns to a caller that carries on
# with an empty answer — a stop the operator asked for, silently ignored. So the
# stop is carried out by prompt_into, which runs in the CALLER's shell. Three
# shells are in play and the claim is about the middle one:
#
#   this suite
#   └─ out=$( … )                    the transcript being graded
#      └─ pipeline right-hand side   ← prompt_into's caller. The stop lands HERE.
#         └─ $("$@") inside prompt_into   ← where the primitive actually reads
#
# Asserting only "the marker is somewhere in the transcript" would be weaker than
# it looks: the marker does not say which shell printed it. So the case pins the
# STATUS that escapes the caller as well. quit_run is overridden here to exit 3 —
# the shipped status, so the number is not invented — and 3 can only reach the
# outer capture by leaving the caller. A quit_run fired one level deeper would be
# swallowed by the inner substitution, prompt_into would read 3 instead of 11,
# take its EOF path, and the caller would print WALKED ON and leave 0.
#
# It also guards the lift. With prompt_into missing this case fails loudly instead
# of taking the whole suite down in an unbounded loop three cases later.
test_folder_prompt_quit_reaches_its_caller() {
  local out rc=0
  out=$(printf 'q\n' | {
          quit_run() { printf '[quit]\n'; exit 3; }
          FOLDER_ANSWER="untouched"
          prompt_into FOLDER_ANSWER fs_ask_shared_folder
          printf 'WALKED ON folder=%s\n' "$FOLDER_ANSWER"
        } 2>/dev/null) || rc=$?
  expect_eq "q at the folder prompt leaves prompt_into's caller with the stop status" "$rc" "3"
  case "$out" in *"[quit]"*)
      pass "q at the folder prompt reaches quit_run" ;;
    *) fail "q at the folder prompt reaches quit_run" "$out" ;; esac
  case "$out" in *"WALKED ON"*)
      fail "q at the folder prompt stops the run instead of returning an empty answer" "$out" ;;
    *) pass "q at the folder prompt stops the run instead of returning an empty answer" ;; esac

  # The same helper's other job, and the reason it takes a variable NAME rather
  # than handing the value back on stdout: an ordinary answer has to be assigned
  # in the caller's shell, where the rest of the step can see it.
  rc=0
  out=$(printf '/srv/agent-files\n' | {
          FOLDER_ANSWER=""
          prompt_into FOLDER_ANSWER fs_ask_shared_folder
          printf 'folder=%s\n' "$FOLDER_ANSWER"
        } 2>/dev/null) || rc=$?
  expect_eq "an ordinary answer leaves the caller running" "$rc" "0"
  case "$out" in *"folder=/srv/agent-files"*)
      pass "an ordinary answer is assigned in the caller's shell" ;;
    *) fail "an ordinary answer is assigned in the caller's shell" "$out" ;; esac
}

test_shared_folder_gate() {
  reset_fake_home "folder-gate"
  local real="$HOME/agent-workspace"
  mkdir -p "$real"
  expect_false "served root refuses /" fs_resolve_shared_folder "/"
  expect_false "served root refuses \$HOME itself" fs_resolve_shared_folder "$HOME"
  expect_false "served root refuses a relative path" fs_resolve_shared_folder "agent-workspace"
  ln -s "$HOME" "$HOME/home-link"
  expect_false "served root refuses a symlink to \$HOME" fs_resolve_shared_folder "$HOME/home-link"
  case "$FS_FOLDER_REFUSAL" in
    *"home directory"*) pass "served-root refusal carries its reason" ;;
    *) fail "served-root refusal carries its reason" "got '$FS_FOLDER_REFUSAL'" ;;
  esac
  printf 'not a folder\n' > "$HOME/a-file"
  expect_false "served root refuses a plain file" fs_resolve_shared_folder "$HOME/a-file"

  expect_true "served root accepts the agent's own folder" fs_resolve_shared_folder "$real"
  ln -s "$real" "$HOME/ws-link"
  if fs_resolve_shared_folder "$HOME/ws-link" \
     && [ "$FS_FOLDER_RESOLVED" = "$(real_path_of "$real")" ]; then
    pass "served root resolves a symlink to its target"
  else
    fail "served root resolves a symlink to its target" "got '$FS_FOLDER_RESOLVED'"
  fi

  # $STATE_DIR holds fileserver-*.cred/.env and profile-*.json, and it follows
  # XDG_CONFIG_HOME rather than sitting directly under $HOME — so an operator can
  # nominate an ancestor of it (`~/.config` is the everyday one) that no other
  # rule here touches, and hand out this script's own passwords read AND write
  # over WebDAV. reset_fake_home puts $STATE_DIR one level down, where the home
  # rule would refuse its parent for the wrong reason, so these cases model the
  # real two-level shape.
  local xdg="$HOME/.config"
  STATE_DIR="$xdg/conduck"
  mkdir -p "$STATE_DIR" "${xdg}uration/conduck"
  expect_false "served root refuses an ancestor of \$STATE_DIR" fs_resolve_shared_folder "$xdg"
  case "$FS_FOLDER_REFUSAL" in
    *"saved passwords"*) pass "the \$STATE_DIR refusal names what it protects" ;;
    *) fail "the \$STATE_DIR refusal names what it protects" "got '$FS_FOLDER_REFUSAL'" ;;
  esac
  expect_false "served root refuses \$STATE_DIR itself" fs_resolve_shared_folder "$STATE_DIR"
  ln -s "$xdg" "$HOME/xdg-link"
  expect_false "served root refuses a symlink to an ancestor of \$STATE_DIR" \
    fs_resolve_shared_folder "$HOME/xdg-link"
  # Containment is tested on path BOUNDARIES, not string prefixes: a sibling
  # whose name merely begins with the config directory's is a legitimate answer,
  # and refusing it would send an operator hunting for a risk that is not there.
  expect_true "served root accepts a boundary-adjacent sibling of the state tree" \
    fs_resolve_shared_folder "${xdg}uration"
  STATE_DIR="$HOME/state"
}

# One real pass through Step 4 for a NEW lane: the refused answer must be re-asked
# (never silently accepted), and what lands in the unit + the profile field must be
# the resolved path.
new_lane_run() { # new_lane_run <fs_local_service_ready rc> <folder answer…>
  local ready_rc="$1"; shift
  local queue="$TMP/new-lane-answers"
  printf '%s\n' "$@" > "$queue"
  (
    HOME="$TMP/new-lane-home"; mkdir -p "$HOME"
    STATE_DIR="$HOME/state"
    STATE_DIR_EXPOSURE_REPORTED=false
    GW_KIND="custom"; GW_ID="custom"; OS="Linux"
    TRANSPORT="public"; SCOPE="private"
    DRY_RUN=false; REUSE_ONLY=false
    FS_CRED=""; FS_URL=""; FS_FOLDER=""; FS_LOCAL_PORT=""; FS_UNIT=""
    FS_LANE_PREPARED=false; FS_UNIT_CREATED_THIS_RUN=false
    FS_ROUTE_SELF_MANAGED=false; FS_RESIDUE_REPORTED=false
    CONFIRM_ANSWER="y"
    READY_RC="$ready_rc"
    ASK_QUEUE="$queue"
    # A file, not a variable: `ask` is called inside $( ), so a queue index kept in
    # a variable would die with that subshell and re-serve the same answer forever.
    ask() {
      local reply=""
      if [ -s "$ASK_QUEUE" ]; then
        reply=$(head -n 1 "$ASK_QUEUE")
        sed '1d' "$ASK_QUEUE" > "$ASK_QUEUE.rest" && mv "$ASK_QUEUE.rest" "$ASK_QUEUE"
      fi
      [ -n "$reply" ] || reply="$2"
      printf '[ask] %s\n' "$1" >&2
      printf '%s' "$reply"
    }
    # A custom gateway has no folder default, so its prompt is its own reader
    # rather than `ask` (see fs_ask_shared_folder). Serve it from the SAME queue
    # and mirror the one behavior these cases depend on — a blank is refused and
    # the next answer is read. An exhausted queue reports EOF exactly as the real
    # helper does, so a case that supplies too few answers stops instead of
    # spinning a loop forever.
    fs_ask_shared_folder() {
      local reply=""
      while [ -s "$ASK_QUEUE" ]; do
        reply=$(head -n 1 "$ASK_QUEUE")
        sed '1d' "$ASK_QUEUE" > "$ASK_QUEUE.rest" && mv "$ASK_QUEUE.rest" "$ASK_QUEUE"
        printf '[folder-ask] %s\n' "$reply" >&2
        if [ -n "$reply" ]; then printf '%s' "$reply"; return 0; fi
        printf '[folder-ask] blank refused\n' >&2
      done
      return 1
    }
    ask_url() { printf '%s' "${URL_ANSWER:-}"; }
    have() { case "$1" in rclone|systemctl|loginctl) return 0 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
    systemctl() { return 0; }
    loginctl() { printf 'Linger=yes\n'; }
    existing_fs_config() { return 1; }
    allocate_fs_local_port() { FS_LOCAL_PORT=5006; return 0; }
    fs_local_service_ready() { return "$READY_RC"; }
    hermes_residual_state_note() { :; }
    install_conduck_tools_block() { :; }
    write_fs_unit_linux() {
      FS_UNIT="$HOME/.config/systemd/user/conduck-files-$GW_ID.service"
      mkdir -p "$(dirname "$FS_UNIT")"
      printf 'ExecStart=/usr/bin/rclone serve webdav "%s" --addr 127.0.0.1:%s --user conduck\n' \
        "$1" "$FS_LOCAL_PORT" > "$FS_UNIT"
      ensure_state_dir
      printf '%s\n' "$FS_CRED" > "$(state_cred_file)"
      printf 'RCLONE_PASS=%s\n' "$FS_CRED" > "$(state_env_file)"
      return 0
    }
    setup_file_lane
    printf 'FOLDER=%s\n' "$FS_FOLDER"
  ) 2>&1
}

test_new_lane_folder_recording() {
  local home="$TMP/new-lane-home" out
  rm -rf "$home"; mkdir -p "$home/workspace"
  ln -s "$home" "$home/loop-to-home"
  ln -s "$home/workspace" "$home/ws-link"
  # First answer is a link to $HOME (refused), second is a link to a real folder.
  out=$(new_lane_run 0 "$home/loop-to-home" "$home/ws-link")
  case "$out" in *"I can't serve $home/loop-to-home"*)
      pass "new lane refuses a \$HOME-resolving answer" ;;
    *) fail "new lane refuses a \$HOME-resolving answer" "$out" ;; esac
  case "$out" in *"served over WebDAV with read AND write access"*)
      pass "new lane explains why that root is refused" ;;
    *) fail "new lane explains why that root is refused" "$out" ;; esac
  case "$out" in *"FOLDER=$(real_path_of "$home/workspace")"*)
      pass "new lane records the RESOLVED served root" ;;
    *) fail "new lane records the RESOLVED served root" "$out" ;; esac
  if grep -qF "serve webdav \"$(real_path_of "$home/workspace")\"" \
       "$home/.config/systemd/user/conduck-files-custom.service" 2>/dev/null; then
    pass "new lane writes the resolved root into the unit"
  else
    fail "new lane writes the resolved root into the unit" "unit kept the symlink path"
  fi
  # No address given on the "my own HTTPS" transport, so the lane this run built
  # never ships — the exact case that used to end green in silence.
  case "$out" in *"Before you close this terminal"*)
      pass "new lane: a built-but-unshipped lane is reported at the end" ;;
    *) fail "new lane: a built-but-unshipped lane is reported at the end" "$out" ;; esac
  case "$out" in *"systemctl --user disable --now conduck-files-custom.service"*)
      pass "new lane: its teardown commands are handed over" ;;
    *) fail "new lane: its teardown commands are handed over" "$out" ;; esac

  # A custom gateway gets NO Enter-accepted default, and a path that is not on
  # this machine is refused rather than created: the operator is naming a folder
  # their agent ALREADY uses, so a missing one is a typo or a path the agent will
  # never look in. Answers: blank (refused), a nonexistent path (refused), then
  # the real folder.
  rm -rf "$home"; mkdir -p "$home/workspace"
  out=$(new_lane_run 0 "" "$home/not-created-yet" "$home/workspace")
  case "$out" in *"blank refused"*)
      pass "new lane: a blank folder answer is refused, not resolved to a default" ;;
    *) fail "new lane: a blank folder answer is refused, not resolved to a default" "$out" ;; esac
  case "$out" in *"$home/not-created-yet does not exist on this machine"*)
      pass "new lane: a folder that is not on this machine is refused" ;;
    *) fail "new lane: a folder that is not on this machine is refused" "$out" ;; esac
  if [ -d "$home/not-created-yet" ]; then
    fail "new lane: the refused folder is not created behind the operator's back" "it was created"
  else
    pass "new lane: the refused folder is not created behind the operator's back"
  fi
  case "$out" in *"FOLDER=$(real_path_of "$home/workspace")"*)
      pass "new lane: the answered folder is what gets recorded" ;;
    *) fail "new lane: the answered folder is what gets recorded" "$out" ;; esac
  # The invented default this whole case exists to remove. Matched with the $HOME
  # prefix on purpose: the unit is legitimately named conduck-files-custom.service.
  case "$out" in *"$home/conduck-files"*)
      fail "new lane: no invented folder default survives anywhere" "$out" ;;
    *) pass "new lane: no invented folder default survives anywhere" ;; esac
}

# ========================= a blank file-lane address is confirmed, not assumed ===
#
# The measured bug: an operator answered y to "Set it up?", the wizard found and
# byte-verified their existing file server, and then a paste that did not land
# left the address prompt blank. That shipped a setup code with no file lane —
# discovered on the phone, and recoverable only by a FULL re-run, because
# --show-code can re-emit a saved lane but cannot invent one. A fumbled paste, a
# stray Enter and a deliberate skip all arrived as the same empty string.
#
# Blank stays a valid answer — someone can say yes and then find they have no
# HTTPS route to give — so it is CONFIRMED instead, and a no returns to the
# prompt so the fumble costs one keystroke rather than the whole run.
fs_url_run() { # fs_url_run <confirm-script> <ask_url answer…> -> transcript + RESULT/RC
  local script="$1"; shift
  local queue="$TMP/fs-url-answers"
  printf '%s\n' "$@" > "$queue"
  (
    CONFIRM_SCRIPT="$script"
    CONFIRM_ANSWER="n"
    URL_QUEUE="$queue"
    # The SHARED confirm stub is used deliberately, marker on stdout and all.
    # ask_fs_url itself must run in this parent shell so q exits the flow instead
    # of only exiting a nested command substitution. ask_url still runs inside
    # $( ), so its answer queue lives in a file; a variable index would die with
    # that subshell and re-serve answer one forever.
    ask_url() {
      local reply=""
      [ -s "$URL_QUEUE" ] || return 1          # exhausted: the real one returns nonzero on EOF
      reply=$(head -n 1 "$URL_QUEUE")
      sed '1d' "$URL_QUEUE" > "$URL_QUEUE.rest" && mv "$URL_QUEUE.rest" "$URL_QUEUE"
      printf '[ask_url] %s\n' "$1" >&2
      case "$reply" in
        __EOF__)   return 1 ;;
        __BLANK__) printf '' ;;
        *)         printf '%s' "$reply" ;;
      esac
    }
    local result rc
    ask_fs_url "The https:// web address that reaches it"; rc=$?
    result="$ASK_FS_URL_RESULT"
    printf 'RESULT=%s\nRC=%s\n' "$result" "$rc"
  ) 2>&1
}

test_file_lane_blank_address_confirm() {
  local out

  # A no at the confirmation returns to the address prompt, and the address given
  # on the second pass is the one that ships. This is the fumbled-paste recovery.
  out=$(fs_url_run "n" "__BLANK__" "https://files.example.test")
  case "$out" in *"RESULT=https://files.example.test"*)
      pass "blank address: declining the skip returns to the prompt and takes the address" ;;
    *) fail "blank address: declining the skip returns to the prompt and takes the address" "$out" ;; esac
  case "$out" in *"No address was entered"*)
      pass "blank address: the blank is named out loud" ;;
    *) fail "blank address: the blank is named out loud" "$out" ;; esac
  case "$out" in *"[confirm]"*"Leave file transfer OUT"*)
      pass "blank address: the skip is put as a question" ;;
    *) fail "blank address: the skip is put as a question" "$out" ;; esac
  case "$out" in *"action=file.address.skip"*)
      pass "blank address: the skip has contextual explanation" ;;
    *) fail "blank address: the skip has contextual explanation" "$out" ;; esac

  # q at this composed path must stop the parent flow. Calling ask_fs_url through
  # $( ) would let quit_run exit only that inner shell, then print RESULT below
  # and continue as a successful blank skip—the exact merge-only failure caught
  # by this regression.
  out=$(fs_url_run "q" "__BLANK__")
  case "$out" in *"[quit]"*)
      pass "blank address: q stops the parent flow" ;;
    *) fail "blank address: q stops the parent flow" "$out" ;; esac
  case "$out" in *"RESULT="*)
      fail "blank address: q does not continue as a successful skip" "$out" ;;
    *) pass "blank address: q does not continue as a successful skip" ;; esac

  # A yes still skips — the escape hatch survives, it is just deliberate now.
  out=$(fs_url_run "y" "__BLANK__")
  case "$out" in *"RESULT=https"*)
      fail "blank address: a confirmed skip returns no address" "$out" ;;
    *) pass "blank address: a confirmed skip returns no address" ;; esac
  case "$out" in *"RC=0"*)
      pass "blank address: a confirmed skip is not an error" ;;
    *) fail "blank address: a confirmed skip is not an error" "$out" ;; esac

  # Two blanks then an address: the loop keeps asking rather than giving up, and
  # it must consume a fresh answer each time (a re-served answer would hang).
  out=$(fs_url_run "n:n" "__BLANK__" "__BLANK__" "https://files.second.test")
  case "$out" in *"RESULT=https://files.second.test"*)
      pass "blank address: a second blank is asked about again, not assumed" ;;
    *) fail "blank address: a second blank is asked about again, not assumed" "$out" ;; esac

  # A stdin that answers emptily WITHOUT END must not hang. --setup is not gated
  # on an interactive terminal, so `printf '\n\n\n' | conduck-connect.sh --setup`
  # reaches this prompt; before the bound it would loop forever, which is a worse
  # failure than the silent skip the confirmation exists to prevent.
  out=$(fs_url_run "n:n:n:n:n" "__BLANK__" "__BLANK__" "__BLANK__" "__BLANK__" "__BLANK__")
  case "$out" in *"RC=0"*)
      pass "blank address: an endlessly empty stdin gives up instead of looping" ;;
    *) fail "blank address: an endlessly empty stdin gives up instead of looping" "$out" ;; esac
  case "$out" in *"after three tries"*)
      pass "blank address: giving up says so" ;;
    *) fail "blank address: giving up says so" "$out" ;; esac
  case "$out" in *"RESULT=https"*)
      fail "blank address: giving up ships no address" "$out" ;;
    *) pass "blank address: giving up ships no address" ;; esac

  # A closed stdin must still end the run through the caller's `|| die`, not spin.
  out=$(fs_url_run "n" "__EOF__")
  case "$out" in *"RC=1"*)
      pass "blank address: EOF propagates so the caller can die" ;;
    *) fail "blank address: EOF propagates so the caller can die" "$out" ;; esac

  # And an address given first time asks nothing extra — the cost lands only on
  # the path that throws the lane away.
  out=$(fs_url_run "" "https://files.direct.test")
  case "$out" in *"[confirm]"*)
      fail "blank address: a supplied address adds no prompt" "$out" ;;
    *) pass "blank address: a supplied address adds no prompt" ;; esac
}

# ================================ a file-lane address that will not survive ===
#
# The measured bug: a quick tunnel came back after a reboot on a NEW public
# hostname while the paired device still called the dead one, and the live address
# was in no profile and no script output. The gateway URL is warned about at
# acceptance; the file lane's own URL had the same exposure and said nothing.
quick_tunnel_warning_out() { # quick_tunnel_warning_out <file-lane url>
  (
    FS_URL="$1"
    fs_warn_quick_tunnel_url
  ) 2>&1
}

test_file_lane_quick_tunnel_warning() {
  local out
  out=$(quick_tunnel_warning_out "https://files-abc-def.trycloudflare.com")
  case "$out" in *"QUICK TUNNEL"*)
      pass "file-lane quick tunnel: the address is called out" ;;
    *) fail "file-lane quick tunnel: the address is called out" "$out" ;; esac
  case "$out" in *"attachments stop working"*)
      pass "file-lane quick tunnel: names the file-lane consequence" ;;
    *) fail "file-lane quick tunnel: names the file-lane consequence" "$out" ;; esac
  case "$out" in *"no saved profile"*)
      pass "file-lane quick tunnel: says the new address is nowhere to be found" ;;
    *) fail "file-lane quick tunnel: says the new address is nowhere to be found" "$out" ;; esac
  case "$out" in *"NAMED tunnel"*)
      pass "file-lane quick tunnel: offers an address that survives a restart" ;;
    *) fail "file-lane quick tunnel: offers an address that survives a restart" "$out" ;; esac

  # Silence is the whole point everywhere else — including the two shapes a
  # home-grown matcher gets wrong.
  local quiet
  for quiet in "" \
      "https://files.example.com" \
      "https://files.example.ts.net:8443" \
      "https://files.example.com/trycloudflare.com" \
      "https://nottrycloudflare.com"; do
    out=$(quick_tunnel_warning_out "$quiet")
    if [ -z "$out" ]; then
      pass "file-lane quick tunnel: silent for '${quiet:-(no address)}'"
    else
      fail "file-lane quick tunnel: silent for '${quiet:-(no address)}'" "$out"
    fi
  done

  # …and it has to be WIRED, not merely correct: one real pass through the
  # "my own HTTPS" branch with a quick-tunnel answer.
  local home="$TMP/new-lane-home"
  rm -rf "$home"; mkdir -p "$home/workspace"
  out=$(URL_ANSWER="https://files-xyz.trycloudflare.com" new_lane_run 0 "$home/workspace")
  case "$out" in *"QUICK TUNNEL"*)
      pass "file-lane quick tunnel: warned where the address is accepted" ;;
    *) fail "file-lane quick tunnel: warned where the address is accepted" "$out" ;; esac
}

# ============================== a lane that was built and never shipped =======
#
# The measured bug: on the two transports whose HTTPS route the operator creates
# themselves, a dropped lane rolled back nothing and said nothing — the run ended
# green while an authenticated WebDAV server over the agent's folder was still
# running, still enabled at boot, and still behind the route the script told them
# to create. One tester finished with 10 units, 9 boot-wired, and no removal
# command anywhere in the tool.
residue_run() { # residue_run <created-this-run> <route-self-managed> <os> [shipped]
  (
    HOME="$TMP/residue-home"; rm -rf "$HOME"; mkdir -p "$HOME"
    STATE_DIR="$HOME/state dir"; mkdir -p "$STATE_DIR"
    GW_ID="openclaw"; OS="$3"
    DRY_RUN="${DRY:-false}"
    FS_LANE_PREPARED=true
    FS_UNIT_CREATED_THIS_RUN="$1"
    FS_ROUTE_SELF_MANAGED="$2"
    FS_RESIDUE_REPORTED=false
    FS_LOCAL_PORT="5006"
    FS_FOLDER="$HOME/.openclaw/workspace"
    FS_URL=""; FS_CRED=""
    if [ "${4:-no}" = "shipped" ]; then
      FS_URL="https://files.example.test:8443"; FS_CRED="secret"
    fi
    if [ "$3" = "Linux" ]; then
      FS_UNIT="$HOME/.config/systemd/user/conduck-files-openclaw.service"
      printf 'RCLONE_PASS=x\n' > "$STATE_DIR/fileserver-openclaw.env"
    else
      FS_UNIT="$HOME/Library/LaunchAgents/ai.gigaduck.conduck-files-openclaw.plist"
    fi
    mkdir -p "$(dirname "$FS_UNIT")"
    printf 'unit\n' > "$FS_UNIT"
    printf 'secret\n' > "$STATE_DIR/fileserver-openclaw.cred"
    fs_lane_residue_note
    fs_lane_residue_note          # second call must add nothing
  ) 2>&1
}

test_lane_residue_report() {
  local out
  out=$(residue_run true false Linux)
  case "$out" in *"this run started a file server"*)
      pass "residue: a lane this run built is named as such" ;;
    *) fail "residue: a lane this run built is named as such" "$out" ;; esac
  case "$out" in *"conduck-files-openclaw.service"*)
      pass "residue: names the exact unit" ;;
    *) fail "residue: names the exact unit" "$out" ;; esac
  case "$out" in *"starts again at boot"*)
      pass "residue: says it survives a reboot" ;;
    *) fail "residue: says it survives a reboot" "$out" ;; esac
  case "$out" in *"systemctl --user disable --now conduck-files-openclaw.service"*)
      pass "residue: hands over the disable command" ;;
    *) fail "residue: hands over the disable command" "$out" ;; esac
  case "$out" in *"reset-failed"*)
      pass "residue: clears a crash-looped unit's failed state too" ;;
    *) fail "residue: clears a crash-looped unit's failed state too" "$out" ;; esac
  case "$out" in *"fileserver-openclaw.cred'"*)
      pass "residue: removal of a spacey credential path is quoted" ;;
    *) fail "residue: removal of a spacey credential path is quoted" "$out" ;; esac
  case "$out" in *"fileserver-openclaw.env"*)
      pass "residue: names the Linux env file as well" ;;
    *) fail "residue: names the Linux env file as well" "$out" ;; esac
  # Printed once: a second call in the same run must add nothing.
  if [ "$(printf '%s\n' "$out" | grep -c "disable --now")" = "1" ]; then
    pass "residue: reported exactly once per run"
  else
    fail "residue: reported exactly once per run" "$out"
  fi

  out=$(residue_run true true Linux)
  case "$out" in *"HTTPS route you set up for it still points at 127.0.0.1:5006"*)
      pass "residue: names the operator's own HTTPS route" ;;
    *) fail "residue: names the operator's own HTTPS route" "$out" ;; esac

  out=$(residue_run false false Darwin)
  case "$out" in *"keeps running"*)
      pass "residue: a reused lane is not claimed as this run's" ;;
    *) fail "residue: a reused lane is not claimed as this run's" "$out" ;; esac
  case "$out" in *"launchctl unload"*)
      pass "residue: macOS teardown unloads the LaunchAgent" ;;
    *) fail "residue: macOS teardown unloads the LaunchAgent" "$out" ;; esac
  case "$out" in *"fileserver-openclaw.env"*)
      fail "residue: macOS does not name a Linux-only env file" "$out" ;;
    *) pass "residue: macOS does not name a Linux-only env file" ;; esac

  out=$(residue_run true false Linux shipped)
  if [ -z "$out" ]; then
    pass "residue: a lane that ships is not reported as residue"
  else
    fail "residue: a lane that ships is not reported as residue" "$out"
  fi

  out=$( DRY=true residue_run true false Linux )
  if [ -z "$out" ]; then
    pass "residue: a dry run reports nothing (nothing was built)"
  else
    fail "residue: a dry run reports nothing (nothing was built)" "$out"
  fi
}

# ================================ a unit that exists but cannot be started ====
#
# The measured bug: the free-port check is a bind probe seconds before rclone's
# own bind, so a stolen port wedges the unit in `failed` for good — and every
# later run printed a checkmark for that corpse, refused to expose it in one
# line, and exited 0 with a green chat-only code naming no unit and no journal.
inactive_run() { # inactive_run <confirm> <reuse-only> [pre-bind-new-ports]
  (
    HOME="$TMP/inactive-home"; rm -rf "$HOME"; mkdir -p "$HOME"
    STATE_DIR="$HOME/state"; mkdir -p "$STATE_DIR"
    GW_ID="openclaw"; OS="Linux"
    DRY_RUN=false; REUSE_ONLY="$2"
    CONFIRM_ANSWER="$1"
    FS_PORT_START=5006; FS_PORT_END=5105
    FS_UNIT="$HOME/.config/systemd/user/conduck-files-openclaw.service"
    FS_LOCAL_PORT="5006"
    FS_CRED="inactive-fixture-secret"
    FS_FOLDER="$HOME/workspace"
    FS_LANE_PREPARED=true; FS_UNIT_CREATED_THIS_RUN=false
    FS_ROUTE_SELF_MANAGED=false; FS_RESIDUE_REPORTED=false
    mkdir -p "$(dirname "$FS_UNIT")" "$FS_FOLDER"
    printf '%s\n' '[Service]' \
      "ExecStart=/usr/bin/rclone serve webdav \"$FS_FOLDER\" --addr 127.0.0.1:5006 --user conduck" \
      > "$FS_UNIT"
    local fake_bin="$TMP/inactive-bin"
    mkdir -p "$fake_bin"
    printf '%s\n' '#!/usr/bin/env sh' 'exit 0' > "$fake_bin/rclone"
    chmod 755 "$fake_bin/rclone"
    PATH="$fake_bin:$PATH"
    # The global test override answers "active" for every unit; the case under test
    # is the opposite, so the real pair is restored and driven by this systemctl.
    eval "$FS_UNIT_ACTIVE_IMPL"
    have() { case "$1" in systemctl|loginctl|rclone) return 0 ;; *) command -v "$1" >/dev/null 2>&1 ;; esac; }
    # `is-active` prints the state word; see the note at the duplicate-port case.
    systemctl() {
      case "$*" in
        *"is-active"*)    if [ -f "$HOME/started" ]; then printf 'active\n'
                          else printf 'inactive\n'; return 3; fi ;;
        *"enable --now"*) : > "$HOME/started"; return 0 ;;
        *)                return 0 ;;
      esac
    }
    loginctl() { printf 'Linger=yes\n'; }
    rc=0
    fs_inactive_unit_report || rc=$?
    printf 'rc=%s port=%s\n' "$rc" "$FS_LOCAL_PORT"
  ) 2>&1
}

test_inactive_unit_report() {
  local out
  out=$(inactive_run n false)
  case "$out" in *"conduck-files-openclaw.service"*)
      pass "dead unit: the unit is named" ;;
    *) fail "dead unit: the unit is named" "$out" ;; esac
  case "$out" in *"journalctl --user -u conduck-files-openclaw.service"*)
      pass "dead unit: hands over the journal command" ;;
    *) fail "dead unit: hands over the journal command" "$out" ;; esac
  case "$out" in *"took port 5006 between my free-port check"*)
      pass "dead unit: names the stolen-port cause" ;;
    *) fail "dead unit: names the stolen-port cause" "$out" ;; esac
  case "$out" in *"rc=1 port=5006"*)
      pass "dead unit: declining the move leaves the lane out" ;;
    *) fail "dead unit: declining the move leaves the lane out" "$out" ;; esac

  out=$(inactive_run y true)
  case "$out" in *"reuse-only: not moving the lane"*)
      pass "dead unit: --reuse-only changes no port" ;;
    *) fail "dead unit: --reuse-only changes no port" "$out" ;; esac
  case "$out" in *"rc=1 port=5006"*)
      pass "dead unit: --reuse-only keeps the recorded port" ;;
    *) fail "dead unit: --reuse-only keeps the recorded port" "$out" ;; esac

  out=$(inactive_run y false)
  case "$out" in *"rc=0 port=5006"*)
      fail "dead unit: accepting the move re-allocates the port" "$out" ;;
    *"rc=0 port="*)
      pass "dead unit: accepting the move re-allocates the port" ;;
    *) fail "dead unit: accepting the move re-allocates the port" "$out" ;; esac
  case "$out" in *"and its service is running again"*)
      pass "dead unit: the move is confirmed only once it runs" ;;
    *) fail "dead unit: the move is confirmed only once it runs" "$out" ;; esac
  case "$out" in *"pointed an HTTPS route at 127.0.0.1:5006"*)
      pass "dead unit: warns that the old port's route is now empty" ;;
    *) fail "dead unit: warns that the old port's route is now empty" "$out" ;; esac

  # No supervisor to ask is its own answer — never "it is dead".
  out=$(
    OS="Linux"; FS_UNIT="$TMP/absent.service"; DRY_RUN=false
    eval "$FS_UNIT_ACTIVE_IMPL"
    have() { return 1; }
    fs_inactive_unit_report 2>&1 || true
  )
  # The WHOLE sentence, not its opening clause. The first version of this
  # assertion stopped one character before a trailing "(no systemctl/launchctl
  # here)" and stayed green while the script told an operator with systemd
  # installed that their machine has no service manager.
  case "$out" in *"I can't get a usable answer from this machine's service manager about whether"*"the file server is running"*)
      pass "dead unit: an unaskable supervisor is not reported as dead" ;;
    *) fail "dead unit: an unaskable supervisor is not reported as dead" "$out" ;; esac
  case "$out" in *"exists but is not active"*)
      fail "dead unit: no death claim without evidence" "$out" ;;
    *) pass "dead unit: no death claim without evidence" ;; esac

  # A supervisor that is INSTALLED but unreachable is the same answer as no
  # supervisor at all. `systemctl --user` off a session bus — su, sudo -u, cron,
  # a remote command against a lingering account — exits non-zero and prints
  # nothing, which is byte-for-byte what a stopped unit's exit code looks like.
  # Reading only the exit code turns a healthy file server into a corpse in the
  # report, so the state word is the evidence and its absence is `unknown`.
  out=$(
    OS="Linux"; FS_UNIT="$TMP/absent.service"; DRY_RUN=false
    have() { [ "$1" = "systemctl" ]; }
    systemctl() { printf 'Failed to connect to bus.\n' >&2; return 1; }
    fs_inactive_unit_report 2>&1 || true
  )
  # The WHOLE sentence, not its opening clause. The first version of this
  # assertion stopped one character before a trailing "(no systemctl/launchctl
  # here)" and stayed green while the script told an operator with systemd
  # installed that their machine has no service manager.
  case "$out" in *"I can't get a usable answer from this machine's service manager about whether"*"the file server is running"*)
      pass "dead unit: an unreachable bus is not evidence of death" ;;
    *) fail "dead unit: an unreachable bus is not evidence of death" "$out" ;; esac

  # The three answers, pinned one at a time, so a regression names its branch.
  out=$(
    OS="Linux"; FS_UNIT="$TMP/tri.service"
    have() { [ "$1" = "systemctl" ]; }
    systemctl() {
      [ -n "$SAYS" ] && printf '%s\n' "$SAYS"
      [ "$SAYS" = active ]
    }
    for SAYS in active inactive failed activating ""; do
      printf '%s=%s ' "${SAYS:-empty}" "$(fs_unit_state)"
    done
  )
  case "$out" in
    "active=active inactive=inactive failed=inactive activating=inactive empty=unknown ")
      pass "unit state: running, stopped and unaskable are three answers" ;;
    *) fail "unit state: running, stopped and unaskable are three answers" "$out" ;;
  esac
}

# =========================== what a failed probe write may claim about disk ====
# `fs_local_code`/`fs_local_curl` are scripted here rather than served: the cases
# that matter are a reachable server that refuses or drops the WRITE, and the
# claim under test is about wording, not transport.
probe_wording_run() { # probe_wording_run <put-code> <delete-code> <get-code> <folder>
  (
    OS="Linux"; DRY_RUN=false
    FS_LOCAL_PORT="5099"; FS_CRED="probe-secret"; FS_UNIT="$TMP/probe.service"
    FS_FOLDER="$4"
    PUT_CODE="$1"; DEL_CODE="$2"; GET_CODE="$3"
    fs_unit_active() { return 0; }
    fs_local_code() {
      local kind="$1" a last="" is_put=false is_del=false
      shift
      for a in "$@"; do
        case "$a" in -T) is_put=true ;; DELETE) is_del=true ;; esac
        last="$a"
      done
      case "$last" in */) printf '200'; return 0 ;; esac
      $is_put && { printf '%s' "$PUT_CODE"; return 0; }
      $is_del && { printf '%s' "$DEL_CODE"; return 0; }
      case "$kind" in none|wrong) printf '401' ;; *) printf '%s' "$GET_CODE" ;; esac
    }
    fs_local_curl() { return 1; }
    fs_local_service_ready 2>&1 || true
  )
}

test_probe_write_failure_wording() {
  local served="$TMP/probe-served" unknown="$TMP/probe-root-not-here" out
  mkdir -p "$served"
  # Refused write; DELETE unusable, but an authenticated GET proves the name is
  # free. (Unrecoverable root, so the local-disk fallback cannot answer either.)
  out=$(probe_wording_run 403 500 404 "$unknown")
  case "$out" in *"Nothing was left behind"*)
      pass "failed probe write: absence is stated, not residue" ;;
    *) fail "failed probe write: absence is stated, not residue" "$out" ;; esac
  case "$out" in *"Cleanup was not proven"*)
      fail "failed probe write: cleanup is not blamed for a write that failed" "$out" ;;
    *) pass "failed probe write: cleanup is not blamed for a write that failed" ;; esac

  # Write dropped mid-flight with no HTTP answer and nothing usable after it.
  out=$(probe_wording_run 000 000 000 "$unknown")
  case "$out" in *"got no answer from the file server"*)
      pass "dropped probe write: says the write got no answer" ;;
    *) fail "dropped probe write: says the write got no answer" "$out" ;; esac
  case "$out" in *"I can't tell whether"*)
      pass "dropped probe write: admits it cannot tell" ;;
    *) fail "dropped probe write: admits it cannot tell" "$out" ;; esac

  # A refused write whose name still answers IS residue — say so.
  out=$(probe_wording_run 403 405 200 "$unknown")
  case "$out" in *"still answers HTTP 200"*)
      pass "refused probe write: a name that still answers is reported" ;;
    *) fail "refused probe write: a name that still answers is reported" "$out" ;; esac

  # Recoverable root, probe never stored: the local check proves the name is free,
  # so nothing may claim a removal that never happened — and nothing may warn about
  # residue either.
  out=$(probe_wording_run 403 405 404 "$served")
  case "$out" in *"removed the exact local probe directly"*)
      fail "absent probe: no removal is claimed for a probe never stored" "$out" ;;
    *) pass "absent probe: no removal is claimed for a probe never stored" ;; esac
  case "$out" in *"probe"*"may remain"*|*"Cleanup was not proven"*)
      fail "absent probe: no residue warning for a probe never stored" "$out" ;;
    *) pass "absent probe: no residue warning for a probe never stored" ;; esac
}

# ============================ the loopback half of a 403 route diagnosis ======
#
# When the public URL answers 403, gw_403_route_note repeats the SAME request on
# loopback and, if it succeeds there, tells the operator the server is fine and the
# HTTPS route is not. That sentence is only worth printing if the probe underneath it
# is honest, so both of its load-bearing properties are proved here against a real
# loopback server rather than a stub:
#
#   1. it requires a 2xx. `local_health_ok`, the probe that already existed, counts
#      EVERY status below 500 as "up" — so on a server that answers 403 locally it
#      would report "answering" and the note would assert the very difference between
#      local and public that does not exist. The auth-403 fixture is that server, and
#      the local_health_ok control below is what keeps this from being a tautology.
#   2. it carries the configured credential. The whole claim is that the ROUTE is the
#      only difference between the two requests, which is false the moment the loopback
#      request drops the token — and on a token-enforcing gateway an unauthenticated
#      probe simply 401s, going blind exactly where the diagnosis is needed.
test_403_loopback_probe() {
  local token="loopback-probe-token" saved_auth="$GW_AUTH" saved_token="${GW_TOKEN:-}"
  local saved_port="${GW_LOCAL_PORT:-}" saved_prefix="${CHECKED_PATH_PREFIX:-}"

  # Existence first. Half the assertions below are expect_false, and an undefined
  # function exits 127 — which every one of them would read as the refusal it wanted.
  # Without this guard, deleting the probe would make its own regressions go green.
  local fn
  for fn in gw_answers_on_loopback gw_loopback_base; do
    if ! declare -F "$fn" >/dev/null 2>&1; then
      fail "403 loopback probe: $fn is present" "src/50-verification.inc.sh defines no $fn"
      return
    fi
  done

  # `good` mode answers /v1/models only to the right bearer, and 401s without it.
  start_adapter good "$TMP/probe-403-good" "$token" || {
    fail "403 loopback probe: fixture failed to start" "adapter did not report READY"; return; }
  local base="http://127.0.0.1:$READY_PORT"

  GW_AUTH="bearer"; GW_TOKEN="$token"
  expect_true "403 loopback probe: an authenticated 2xx counts as answering" \
    gw_answers_on_loopback "$base"
  # The same server, same endpoint, credential dropped: 401. Proves the pass above was
  # the token doing its work, and that a 401 is not mistaken for a healthy server.
  GW_AUTH="none"; GW_TOKEN=""
  expect_false "403 loopback probe: a keyless request this server refuses is not answering" \
    gw_answers_on_loopback "$base"
  GW_AUTH="bearer"; GW_TOKEN="wrong-$token"
  expect_false "403 loopback probe: a rejected token is not answering" \
    gw_answers_on_loopback "$base"
  # Nothing is listening on the closed port the fixture just vacated is not provable
  # here, so use a port no fixture in this suite binds: a refused connection is not 2xx.
  expect_false "403 loopback probe: a refused connection is not answering" \
    gw_answers_on_loopback "http://127.0.0.1:1"
  stop_adapter

  # A server that answers 403 locally: the note must NOT claim the route is at fault,
  # because there is no local/public difference to attribute it to.
  start_adapter auth-403 "$TMP/probe-403-forbidden" "$token" || {
    fail "403 loopback probe: auth-403 fixture failed to start" "adapter did not report READY"; return; }
  base="http://127.0.0.1:$READY_PORT"
  GW_AUTH="none"; GW_TOKEN=""
  expect_false "403 loopback probe: a local 403 is not answering" \
    gw_answers_on_loopback "$base"
  # The control. local_health_ok calls that same 403 "up" — which is exactly why the
  # note may not be built on it, and why this case fails loudly if someone swaps it in.
  expect_true "403 loopback probe: the looser health probe really does call that 403 up" \
    local_health_ok "$base/v1/models"
  stop_adapter

  # The comparison must address the same endpoint the public URL does. A check → setup
  # handoff carries the checked server's base path, and dropping it would probe a
  # different endpoint and then blame the difference on the HTTPS route.
  GW_LOCAL_PORT="11434"; CHECKED_PATH_PREFIX=""
  expect_eq "403 loopback probe: the loopback base is the recorded port" \
    "$(gw_loopback_base)" "http://127.0.0.1:11434"
  CHECKED_PATH_PREFIX="/api"
  expect_eq "403 loopback probe: the loopback base keeps a checked base path" \
    "$(gw_loopback_base)" "http://127.0.0.1:11434/api"
  GW_LOCAL_PORT=""
  expect_eq "403 loopback probe: no recorded port means no comparison to offer" \
    "$(gw_loopback_base)" ""

  GW_AUTH="$saved_auth"; GW_TOKEN="$saved_token"
  GW_LOCAL_PORT="$saved_port"; CHECKED_PATH_PREFIX="$saved_prefix"
}

# ===================================== a gateway we restarted, coming back ====
#
# The measured bug these cover: on a stock OpenClaw Docker install the tool-policy
# fix's `docker compose restart` returns at about t+1s and /healthz first answers
# at about t+6s, so verification graded a gateway that was still booting and every
# user on the recommended path saw failures that meant nothing was wrong.
#
# The waiter's bound is WALL CLOCK, so proving it must not cost a real minute:
# `date` and `sleep` are shadowed by a fake clock and `local_health_ok` (the real
# one lives in the verification module) by a scripted answer queue. The waiter
# calls both as plain commands — never through $( ) or a pipeline — so the queue
# index and the clock survive from one probe to the next. Facts are PRINTED from
# inside the subshell: globals assigned there die with it.
# A file, not a variable: every call runs inside $( ), so anything the helper
# assigns dies with that subshell.
GW_WAIT_OUT="$TMP/gw-wait.out"
run_gw_wait() { # run_gw_wait <entry-fn> <health-script> <clock-step> <dry-run> [port] [pre-timed-out]
  (
    FAKE_NOW=1000
    FAKE_SLEEPS=0
    HEALTH_PROBES=0
    HEALTH_SCRIPT="$2"
    CLOCK_STEP="$3"
    DRY_RUN="$4"
    GW_LOCAL_PORT="${5-8080}"
    GW_HEALTH_PATH="/healthz"
    GW_RESTART_COMPLETED_EPOCH=""
    GW_RESTART_LOCAL_WAIT_TIMED_OUT="${6-false}"
    date() { case "$1" in +%s) printf '%s\n' "$FAKE_NOW" ;; *) command date "$@" ;; esac; }
    sleep() { FAKE_SLEEPS=$((FAKE_SLEEPS+1)); FAKE_NOW=$((FAKE_NOW + CLOCK_STEP)); }
    local_health_ok() {
      HEALTH_PROBES=$((HEALTH_PROBES+1))
      answer="n"
      if [ -n "$HEALTH_SCRIPT" ]; then
        answer="${HEALTH_SCRIPT%% *}"
        case "$HEALTH_SCRIPT" in
          *' '*) HEALTH_SCRIPT="${HEALTH_SCRIPT#* }" ;;
          *)     HEALTH_SCRIPT="" ;;
        esac
      fi
      [ "$answer" = "y" ]
    }
    rc=0
    "$1" > "$GW_WAIT_OUT" 2>&1 || rc=$?
    printf 'rc=%s probes=%s sleeps=%s timedout=%s epoch=%s\n' \
      "$rc" "$HEALTH_PROBES" "$FAKE_SLEEPS" "$GW_RESTART_LOCAL_WAIT_TIMED_OUT" \
      "${GW_RESTART_COMPLETED_EPOCH:-none}"
  )
}

test_gateway_restart_wait() {
  local facts

  # The measured shape: refused, refused, refused, then answering. The waiter
  # hands off only after the answer holds a second later.
  facts=$(run_gw_wait gw_wait_local_health_after_restart "n n n y y" 1 false)
  expect_eq "restart wait: a booting gateway is waited out" \
    "$facts" "rc=0 probes=5 sleeps=4 timedout=false epoch=none"
  case "$(cat "$GW_WAIT_OUT")" in *"answering again"*)
      pass "restart wait: says the gateway came back" ;;
    *) fail "restart wait: says the gateway came back" "$(cat "$GW_WAIT_OUT")" ;; esac

  # One answer is not proof. A gateway that answers once and stops must NOT be
  # handed to verification on that answer — probes=5 is the whole point: the
  # first success was confirmed, failed confirmation, and the wait continued.
  facts=$(run_gw_wait gw_wait_local_health_after_restart "y n n y y" 1 false)
  expect_eq "restart wait: a single unheld answer is not readiness" \
    "$facts" "rc=0 probes=5 sleeps=4 timedout=false epoch=none"

  # An answer that holds on the very first probe still costs exactly one
  # confirming second, and nothing more.
  facts=$(run_gw_wait gw_wait_local_health_after_restart "y y" 1 false)
  expect_eq "restart wait: an already-up gateway costs one confirming second" \
    "$facts" "rc=0 probes=2 sleeps=1 timedout=false epoch=none"

  # Genuinely broken: the wait ENDS, records the fact, and reports honestly.
  # probes=61 (not the 90 cap) proves the wall-clock deadline is what stopped it.
  facts=$(run_gw_wait gw_wait_local_health_after_restart "" 1 false)
  expect_eq "restart wait: a gateway that never answers ends the wait" \
    "$facts" "rc=1 probes=61 sleeps=60 timedout=true epoch=none"
  local timed_out; timed_out=$(cat "$GW_WAIT_OUT")
  case "$timed_out" in *"re-run me"*) pass "restart wait: timeout hands back the remedy" ;;
    *) fail "restart wait: timeout hands back the remedy" "$timed_out" ;; esac
  case "$timed_out" in *"saved"*) pass "restart wait: timeout says the change survived" ;;
    *) fail "restart wait: timeout says the change survived" "$timed_out" ;; esac
  case "$timed_out" in *"real problem"*) pass "restart wait: timeout still calls a repeat failure real" ;;
    *) fail "restart wait: timeout still calls a repeat failure real" "$timed_out" ;; esac

  # `date` is wall time, not monotonic. A clock stepped BACKWARDS mid-wait can
  # never reach the deadline, so the probe cap is what has to end the loop —
  # this is the case that proves "bounded" is not merely "bounded in theory".
  facts=$(run_gw_wait gw_wait_local_health_after_restart "" -1 false)
  expect_eq "restart wait: a backwards clock cannot extend the wait" \
    "$facts" "rc=1 probes=90 sleeps=90 timedout=true epoch=none"

  # Nothing local to watch: no invented sleep, and it says why rather than
  # implying it verified something.
  facts=$(run_gw_wait gw_wait_local_health_after_restart "y y" 1 false "")
  expect_eq "restart wait: no local health endpoint probes nothing" \
    "$facts" "rc=0 probes=0 sleeps=0 timedout=false epoch=none"
  case "$(cat "$GW_WAIT_OUT")" in *"local health endpoint"*)
      pass "restart wait: no local health endpoint says so" ;;
    *) fail "restart wait: no local health endpoint says so" "$(cat "$GW_WAIT_OUT")" ;; esac

  # A run that promises to change nothing restarts nothing, so it waits for
  # nothing and records nothing.
  facts=$(run_gw_wait gw_note_restart_and_wait "y y" 1 true)
  expect_eq "restart wait: dry-run neither waits nor records" \
    "$facts" "rc=0 probes=0 sleeps=0 timedout=false epoch=none"

  # A fresh restart must not inherit the previous one's timeout.
  facts=$(run_gw_wait gw_note_restart_and_wait "y y" 1 false 8080 true)
  expect_eq "restart wait: a new restart clears an older timeout" \
    "$facts" "rc=0 probes=2 sleeps=1 timedout=false epoch=1000"

  # The wrapper ALWAYS succeeds. Its caller reads a nonzero as "drop the file
  # lane", so a spent wait must never escape as one.
  facts=$(run_gw_wait gw_note_restart_and_wait "" 1 false)
  expect_eq "restart wait: a spent wait never escapes as a failure" \
    "$facts" "rc=0 probes=61 sleeps=60 timedout=true epoch=1000"
}

test_restart_timing_note() {
  local out
  # Silent unless the dedicated wait genuinely expired: a models/auth/TLS failure
  # after a gateway that came back fine is not timing, and a blanket "maybe it was
  # the restart" would excuse a real breakage forever.
  out=$(
    GW_RESTART_COMPLETED_EPOCH=""
    GW_RESTART_LOCAL_WAIT_TIMED_OUT=true
    gw_restart_timing_note 2>&1
  )
  expect_eq "restart note: silent when no restart happened" "$out" ""
  out=$(
    GW_RESTART_COMPLETED_EPOCH="1000"
    GW_RESTART_LOCAL_WAIT_TIMED_OUT=false
    gw_restart_timing_note 2>&1
  )
  expect_eq "restart note: silent when the gateway came back" "$out" ""

  out=$(
    GW_RESTART_COMPLETED_EPOCH="1000"
    GW_RESTART_LOCAL_WAIT_TIMED_OUT=true
    GW_HEALTH_PATH="/healthz"
    gw_restart_timing_note 2>&1
  )
  case "$out" in *"may be timing"*) pass "restart note: names timing as a possible cause" ;;
    *) fail "restart note: names timing as a possible cause" "$out" ;; esac
  case "$out" in *"re-run me"*) pass "restart note: hands back the remedy" ;;
    *) fail "restart note: hands back the remedy" "$out" ;; esac
  case "$out" in *"no longer a likely explanation"*)
      pass "restart note: refuses to excuse a repeat failure" ;;
    *) fail "restart note: refuses to excuse a repeat failure" "$out" ;; esac
}

# Three callers restart a gateway, and each must be told about ITS OWN change.
# Naming the wrong one is worse than naming none: it reassures the operator about
# a change they never made. These guard exactly that.
test_restart_note_names_the_right_change() {
  local out
  # The tool policy sits nowhere near the HTTP layer, so the reassurance is
  # honest and load-bearing — it is what stops a correct change being undone.
  out=$(
    GW_RESTART_WHAT="tool-policy change"; GW_RESTART_WHAT_HTTP_SAFE=true
    GW_RESTART_COMPLETED_EPOCH="1000"; GW_RESTART_LOCAL_WAIT_TIMED_OUT=true
    GW_HEALTH_PATH="/healthz"; gw_restart_timing_note 2>&1
  )
  case "$out" in *"tool-policy change is saved"*)
      pass "restart note: tool policy names itself" ;;
    *) fail "restart note: tool policy names itself" "$out" ;; esac
  case "$out" in *"cannot break a gateway's HTTP"*)
      pass "restart note: tool policy keeps its HTTP-safe reassurance" ;;
    *) fail "restart note: tool policy keeps its HTTP-safe reassurance" "$out" ;; esac

  # The chat-endpoint flag IS the HTTP layer. Enabling a route should only ever
  # add one, but the epilogue is not the place to promise that — so the
  # reassurance must be ABSENT here even though the wording is otherwise shared.
  out=$(
    GW_RESTART_WHAT="chat-endpoint setting"; GW_RESTART_WHAT_HTTP_SAFE=false
    GW_RESTART_COMPLETED_EPOCH="1000"; GW_RESTART_LOCAL_WAIT_TIMED_OUT=true
    GW_HEALTH_PATH="/healthz"; gw_restart_timing_note 2>&1
  )
  case "$out" in *"chat-endpoint setting is saved"*)
      pass "restart note: chat endpoint names itself" ;;
    *) fail "restart note: chat endpoint names itself" "$out" ;; esac
  case "$out" in *"cannot break a gateway's HTTP"*)
      fail "restart note: chat endpoint must not claim HTTP safety" "$out" ;;
    *) pass "restart note: chat endpoint must not claim HTTP safety" ;; esac
  case "$out" in *"tool-policy"*)
      fail "restart note: chat endpoint never mentions a tool policy" "$out" ;;
    *) pass "restart note: chat endpoint never mentions a tool policy" ;; esac

  # The regression that prompted all of this: a Hermes user being told their
  # tool policy is safe, about a Hermes config change they made instead.
  out=$(
    GW_RESTART_WHAT="Hermes configuration change"; GW_RESTART_WHAT_HTTP_SAFE=true
    GW_RESTART_COMPLETED_EPOCH="1000"; GW_RESTART_LOCAL_WAIT_TIMED_OUT=true
    GW_HEALTH_PATH="/v1/health"; gw_restart_timing_note 2>&1
  )
  case "$out" in *"Hermes configuration change is saved"*)
      pass "restart note: Hermes names its own change" ;;
    *) fail "restart note: Hermes names its own change" "$out" ;; esac
  case "$out" in *"tool-policy"*|*"tool policy"*)
      fail "restart note: Hermes is never told about a tool policy" "$out" ;;
    *) pass "restart note: Hermes is never told about a tool policy" ;; esac

  # The spent-wait warning names the change too, and shares the same variable —
  # so it has to move with it rather than keeping a second hardcoded noun.
  GW_RESTART_WHAT="Hermes configuration change" \
    run_gw_wait gw_wait_local_health_after_restart "" 1 false >/dev/null
  out=$(cat "$GW_WAIT_OUT")
  case "$out" in *"Hermes configuration change is saved either way"*)
      pass "restart wait: the spent-wait warning names the change too" ;;
    *) fail "restart wait: the spent-wait warning names the change too" "$out" ;; esac

  # An unparameterised call must degrade to a neutral noun, never to whichever
  # caller happened to run last.
  out=$(
    DRY_RUN=true; gw_note_restart_and_wait
    GW_RESTART_COMPLETED_EPOCH="1000"; GW_RESTART_LOCAL_WAIT_TIMED_OUT=true
    GW_HEALTH_PATH="/healthz"; gw_restart_timing_note 2>&1
  )
  case "$out" in *"configuration change is saved"*)
      pass "restart note: an unnamed change degrades to a neutral noun" ;;
    *) fail "restart note: an unnamed change degrades to a neutral noun" "$out" ;; esac
  case "$out" in *"cannot break a gateway's HTTP"*)
      fail "restart note: an unnamed change claims no HTTP safety" "$out" ;;
    *) pass "restart note: an unnamed change claims no HTTP safety" ;; esac

  # The wrapper's arg -> global mapping, which every call site depends on.
  # DRY_RUN returns before the wait loop, so this stays instant.
  out=$(
    DRY_RUN=true
    gw_note_restart_and_wait "tool-policy change" true >/dev/null 2>&1
    printf '%s|%s' "$GW_RESTART_WHAT" "$GW_RESTART_WHAT_HTTP_SAFE"
  )
  expect_eq "restart wait: names and HTTP-safe flag reach the globals" \
    "$out" "tool-policy change|true"
  # A caller that omits the flag must not inherit a previous caller's `true`.
  out=$(
    DRY_RUN=true
    gw_note_restart_and_wait "tool-policy change" true >/dev/null 2>&1
    gw_note_restart_and_wait "chat-endpoint setting" >/dev/null 2>&1
    printf '%s|%s' "$GW_RESTART_WHAT" "$GW_RESTART_WHAT_HTTP_SAFE"
  )
  expect_eq "restart wait: an omitted HTTP-safe flag never inherits true" \
    "$out" "chat-endpoint setting|false"
}

# ============================ tool policy: restart, then wait (40-file-lane) ===
#
# The step's own arms, with the waiter stubbed so the two questions stay separate:
# the waiter's semantics are proved above, and what matters here is that a restart
# the step performs is followed by a wait, that a spent wait changes no verdict,
# and that a restart the operator declined is never reported as applied.
#
# The needs-fix arm denies group:fs — the hardening move that genuinely breaks
# the lane. It has to be a policy that really does break it, or every
# restart/wait/re-read case below would pass by never entering the branch it is
# about; test_tool_policy_verdict asserts both arms reach the status assumed
# here. The ready arm is exactly the config that same fix produces, so the
# modelled config-set writes what the real one would.
openclaw_fix_config() { # openclaw_fix_config <path> <ready|needs-fix>
  case "$2" in
    ready) printf '%s\n' '{"tools": {"profile": "coding", "deny": ["edit", "apply_patch"]}}' > "$1" ;;
    *)     printf '%s\n' '{"tools": {"profile": "coding", "deny": ["group:fs"]}}' > "$1" ;;
  esac
}

# The policy step's run_step stub, out here because a `case` inside $( ) trips
# bash's parser. Two knobs, set by each case in its own subshell:
#   POLICY_CFG         — the config the modelled config-set rewrites. The real
#                        run_step executes the command it prints and the suite's
#                        stub does not, so without this the step's re-read could
#                        never reach its success arm.
#   POLICY_RESTART_RC  — 1 declines the restart half, the way an operator does.
POLICY_CFG=""
POLICY_RESTART_RC=0
policy_run_step() { # policy_run_step <action-id> <description> [command…]
  local action="$1" desc="$2"
  case "$desc" in
    *restart*)
      if [ "$POLICY_RESTART_RC" != "0" ]; then
        printf '[run_step declined] %s\n' "$desc"
        return 1
      fi
      ;;
    *"tool policy"*) openclaw_fix_config "$POLICY_CFG" ready ;;
  esac
  printf '[run_step] %s (%s)\n' "$desc" "$action"
  return 0
}

test_tool_policy_restart_handoff() {
  local saved_home="$HOME" home="$TMP/policy-home" cfg out facts
  cfg="$home/.openclaw/openclaw.json"

  # A config-set the step believes succeeded, a restart it also runs, and a wait
  # that spends its whole budget. The lane must survive all three: the step's
  # caller treats any nonzero as "drop the file lane".
  facts=$(
    HOME="$home"; rm -rf "$home"; mkdir -p "$home/.openclaw" "$home/openclaw"
    : > "$home/openclaw/docker-compose.yml"
    openclaw_fix_config "$cfg" needs-fix
    CONFIRM_ANSWER="n"
    WAIT_CALLS=0
    GW_RESTART_COMPLETED_EPOCH=""
    GW_RESTART_LOCAL_WAIT_TIMED_OUT=false
    POLICY_CFG="$cfg"; POLICY_RESTART_RC=0
    run_step() { policy_run_step "$@"; }
    gw_wait_local_health_after_restart() {
      WAIT_CALLS=$((WAIT_CALLS+1))
      GW_RESTART_LOCAL_WAIT_TIMED_OUT=true
      return 1
    }
    rc=0
    openclaw_tool_policy_step > "$TMP/policy.out" 2>&1 || rc=$?
    printf 'rc=%s waits=%s epoch=%s timedout=%s\n' "$rc" "$WAIT_CALLS" \
      "${GW_RESTART_COMPLETED_EPOCH:-none}" "$GW_RESTART_LOCAL_WAIT_TIMED_OUT"
  )
  case "$facts" in "rc=0 waits=1 epoch="[0-9]*" timedout=true")
      pass "tool policy: a restart is followed by a wait, and a spent wait keeps the lane" ;;
    *) fail "tool policy: a restart is followed by a wait, and a spent wait keeps the lane" "$facts" ;; esac
  out=$(cat "$TMP/policy.out")
  case "$out" in *"openclaw.json is file-transfer-ready"*)
      pass "tool policy: the re-read claims the file, not the running gateway" ;;
    *) fail "tool policy: the re-read claims the file, not the running gateway" "$out" ;; esac
  case "$out" in *"was not restarted"*)
      fail "tool policy: a completed restart is not reported as skipped" "$out" ;;
    *) pass "tool policy: a completed restart is not reported as skipped" ;; esac

  # Restart declined. The policy is on disk, the running gateway is not on it,
  # and saying otherwise is how a green claim outruns the truth.
  facts=$(
    HOME="$home"; rm -rf "$home"; mkdir -p "$home/.openclaw" "$home/openclaw"
    : > "$home/openclaw/docker-compose.yml"
    openclaw_fix_config "$cfg" needs-fix
    CONFIRM_ANSWER="n"
    WAIT_CALLS=0
    GW_RESTART_COMPLETED_EPOCH=""
    POLICY_CFG="$cfg"; POLICY_RESTART_RC=1
    run_step() { policy_run_step "$@"; }
    gw_wait_local_health_after_restart() { WAIT_CALLS=$((WAIT_CALLS+1)); return 0; }
    rc=0
    openclaw_tool_policy_step > "$TMP/policy.out" 2>&1 || rc=$?
    printf 'rc=%s waits=%s epoch=%s\n' "$rc" "$WAIT_CALLS" "${GW_RESTART_COMPLETED_EPOCH:-none}"
  )
  expect_eq "tool policy: a declined restart waits for nothing and records nothing" \
    "$facts" "rc=0 waits=0 epoch=none"
  out=$(cat "$TMP/policy.out")
  case "$out" in *"still running with its old policy"*)
      pass "tool policy: a declined restart says the gateway kept the old policy" ;;
    *) fail "tool policy: a declined restart says the gateway kept the old policy" "$out" ;; esac

  # The by-hand arm asks for the change AND the restart in one step, so its
  # confirmation is the only signal either happened — and the boot window after
  # an operator's own restart is identical.
  facts=$(
    HOME="$home"; rm -rf "$home"; mkdir -p "$home/.openclaw"
    openclaw_fix_config "$cfg" needs-fix
    CONFIRM_ANSWER="y"
    WAIT_CALLS=0
    GW_RESTART_COMPLETED_EPOCH=""
    gw_wait_local_health_after_restart() { WAIT_CALLS=$((WAIT_CALLS+1)); return 0; }
    rc=0
    openclaw_tool_policy_step > "$TMP/policy.out" 2>&1 || rc=$?
    printf 'rc=%s waits=%s epoch=%s\n' "$rc" "$WAIT_CALLS" "${GW_RESTART_COMPLETED_EPOCH:-none}"
  )
  case "$facts" in "rc=0 waits=1 epoch="[0-9]*)
      pass "tool policy: a by-hand restart is waited out too" ;;
    *) fail "tool policy: a by-hand restart is waited out too" "$facts" ;; esac

  # A run that changes nothing restarts nothing, so there is nothing to wait for.
  facts=$(
    HOME="$home"; rm -rf "$home"; mkdir -p "$home/.openclaw" "$home/openclaw"
    : > "$home/openclaw/docker-compose.yml"
    openclaw_fix_config "$cfg" needs-fix
    DRY_RUN=true
    WAIT_CALLS=0
    GW_RESTART_COMPLETED_EPOCH=""
    gw_wait_local_health_after_restart() { WAIT_CALLS=$((WAIT_CALLS+1)); return 0; }
    rc=0
    openclaw_tool_policy_step > "$TMP/policy.out" 2>&1 || rc=$?
    printf 'rc=%s waits=%s epoch=%s\n' "$rc" "$WAIT_CALLS" "${GW_RESTART_COMPLETED_EPOCH:-none}"
  )
  expect_eq "tool policy: dry-run neither restarts nor waits" \
    "$facts" "rc=0 waits=0 epoch=none"

  HOME="$saved_home"
}

# ================= tool policy: what the verdict claims, what it writes =======
#
# The step's whole concern is read and write, the two tools the file lane runs
# on. It also used to switch OpenClaw's pdf tool on and report "pdf on" from the
# tool list alone. Measured against a live box, that tool failed every call with
# "Unknown model: <slug>" for the common BYO shape, while the correct PDF answers
# came from a container-side binary and the base profile's image tool whether the
# tool was on or off — so the wizard now proposes nothing about it, and these
# cases hold that line from both ends: what the verdict claims, and what the
# write actually contains.
#
# The other half is matching. OpenClaw matches entries in allow, alsoAllow and
# deny alike CASE-INSENSITIVELY and with `*` wildcards (docs.openclaw.ai →
# gateway/config-tools), and group:fs stands for read/write/edit/apply_patch
# wherever it appears. A read that applied any of those rules on one side only
# gets the answer wrong in both directions: it would call deny ["Write"]
# harmless, and it would call allow ["*"] — every tool permitted — a policy
# missing read and write, then offer to "fix" a config that was already right.
# Every mixed-case, wildcard and group:fs arm below is a config that behaves
# identically to the spelling it is equivalent to, asserted as such.
#
# The last of it is what this read may CLAIM. A green verdict points at the live
# file test that actually proves the lane, so it may only point there when that
# test is coming — never under --dry-run, which stops before it. And a profile
# name outside the four OpenClaw documents is graded neither green nor broken,
# because it is neither: see the unknown-profile cases for why both alternatives
# cost the operator something real.
#
# Driven through openclaw_tools_analysis where the verdict is the subject, and
# through the REAL openclaw_tool_policy_step where the operator's screen and the
# prompt/restart flow are: the verdict is a pure function of the config file, and
# the step renders what it returns.

# One field of the analysis record set, read the way the step reads it — awk
# -F'\t', never sed \t, because BSD sed treats \t as a literal 't'.
policy_field() { # policy_field <tag> <column> <config-json>
  printf '%s\n' "$3" > "$TMP/policy-verdict.json"
  openclaw_tools_analysis "$TMP/policy-verdict.json" \
    | awk -F '\t' -v tag="$1" -v col="$2" '$1==tag{print $col; exit}'
}

# Every op the analysis proposes, flattened to "<key>=<v1>,<v2>; <key>=…", so a
# case names the WHOLE write in one string. An assertion that reads only the key
# it expects cannot see an extra key beside it, which is exactly how an unwanted
# tool would get added without a single case going red.
policy_ops_summary() { # policy_ops_summary <config-json>
  policy_field ops 2 "$1" | python3 -c 'import json, sys
raw = sys.stdin.read().strip()
print("; ".join("%s=%s" % (o["path"], ",".join(o["value"])) for o in json.loads(raw or "[]")))'
}

# The conflict check itself, over a config plus an op list handed to it. Split
# from the caller below so it can be aimed at a write the analysis does NOT make
# — the only way to prove this oracle can see the class of bug it exists for,
# rather than passing because it is blind to it.
policy_conflicts_in() { # policy_conflicts_in <config-json> <ops-json>
  printf '%s\n' "$1" > "$TMP/policy-invariant.json"
  python3 - "$TMP/policy-invariant.json" "$2" <<'PY'
import fnmatch, json, sys
cfg = json.load(open(sys.argv[1]))
tools = dict(cfg.get("tools") or {})
for op in json.loads(sys.argv[2] or "[]"):
    tools[op["path"].split(".", 1)[1]] = op["value"]
deny = [e for e in (tools.get("deny") or []) if isinstance(e, str)]
allowed = [e for e in (tools.get("allow") or []) if isinstance(e, str)]
allowed += [e for e in (tools.get("alsoAllow") or []) if isinstance(e, str)]
members = {"group:fs": ("read", "write", "edit", "apply_patch")}
# Lowercased on both sides, because OpenClaw matches these entries that way: an
# oracle comparing case-sensitively green-lights allow ["read"] standing beside
# deny ["READ"], which is one tool denied and allowed at once and precisely the
# contradiction this exists to catch. The message keeps both original spellings.
print("; ".join("%s allowed while %s denies it" % (a, d)
                for a in allowed for d in deny
                if a.lower() == d.lower()
                or fnmatch.fnmatchcase(a.lower(), d.lower())
                or a.lower() in members.get(d.lower(), ())))
PY
}

# The invariant, checked against the config this run would LEAVE BEHIND rather
# than against the proposed ops alone: a key the analysis proposes no change for
# still contributes whatever the file already said, and a deny that was already
# sitting there is exactly how the contradiction got in.
policy_write_conflicts() { # policy_write_conflicts <config-json>
  local cfg="$TMP/policy-invariant.json" ops
  printf '%s\n' "$1" > "$cfg"
  ops=$(openclaw_tools_analysis "$cfg" | awk -F '\t' '$1=="ops"{print $2; exit}')
  policy_conflicts_in "$1" "${ops:-[]}"
}

# The REAL step against one config, with every side effect it can have counted:
# prompts asked, config-set / by-hand steps run, restarts waited out, and the
# return code its caller reads as keep-or-drop the file lane. A case that only
# checked the verdict could not tell a silent step from one that restarted the
# operator's gateway.
#
# The transcript path is a file-scope constant, not something the function sets:
# every caller reads the facts out of a command substitution, so an assignment
# made inside one would never reach the case that then wants to read the screen.
POLICY_STEP_OUT="$TMP/policy-step.out"
policy_step_facts() { # policy_step_facts <config-json> → "rc=… prompts=… steps=… waits=… epoch=…"
  local home="$TMP/policy-step-home"
  rm -rf "$home"; mkdir -p "$home/.openclaw"
  printf '%s\n' "$1" > "$home/.openclaw/openclaw.json"
  (
    HOME="$home"
    WAIT_CALLS=0
    GW_RESTART_COMPLETED_EPOCH=""
    gw_wait_local_health_after_restart() { WAIT_CALLS=$((WAIT_CALLS+1)); return 0; }
    rc=0
    openclaw_tool_policy_step > "$POLICY_STEP_OUT" 2>&1 || rc=$?
    printf 'rc=%s prompts=%s steps=%s waits=%s epoch=%s\n' "$rc" \
      "$(grep -c '^\[confirm\]' "$POLICY_STEP_OUT")" \
      "$(grep -cE '^\[(run_step|by-hand)\]' "$POLICY_STEP_OUT")" \
      "$WAIT_CALLS" "${GW_RESTART_COMPLETED_EPOCH:-none}"
  )
}

test_tool_policy_verdict() {
  local saved_home="$HOME" saved_confirm="$CONFIRM_ANSWER" out cfg fixture facts probe want mixed plain
  # Deterministic regardless of what ran before: the arms that reach a prompt at
  # all are the ones asserting a decline, and they set their own answer.
  CONFIRM_ANSWER="n"

  # ---- the stock install ----------------------------------------------------
  # What a fresh OpenClaw ships: the coding profile, which carries read and write
  # already. The step's only correct move is to get out of the way — no proposed
  # operation, no question, no restart, and the lane kept. Graded as a policy that
  # BREAKS file transfer, this same config would offer a fix nobody needs and drop
  # the whole file lane on a decline.
  facts=$(policy_step_facts '{"tools": {"profile": "coding"}}')
  expect_eq "stock coding profile: nothing proposed, nothing asked, nothing restarted, lane kept" \
    "$facts" "rc=0 prompts=0 steps=0 waits=0 epoch=none"
  out=$(cat "$POLICY_STEP_OUT")
  case "$out" in *"would break agent file transfer"*)
      fail "stock coding profile: not called a policy that breaks file transfer" "$out" ;;
    *) pass "stock coding profile: not called a policy that breaks file transfer" ;; esac
  expect_eq "stock coding profile: the analysis proposes no operation at all" \
    "$(policy_ops_summary '{"tools": {"profile": "coding"}}')" ""

  # The verdict itself, and the sentence the operator reads. It is a config read,
  # so it points at the live sentinel later in this same run, which is the thing
  # that actually proves the agent can use the lane.
  expect_eq "tool policy verdict: the reason names the two tools the lane runs on" \
    "$(policy_field status 3 '{"tools": {"profile": "coding"}}')" \
    "read/write allowed, profile: coding"
  case "$out" in *"The live file test later will confirm file access"*)
      pass "tool policy verdict: the green screen points at the live test that proves it" ;;
    *) fail "tool policy verdict: the green screen points at the live test that proves it" "$out" ;; esac

  # ---- policies this step must refuse to rewrite ----------------------------
  # Both are cases where the ONLY safe edit is none. An empty tools.allow is not
  # an allowlist two entries short: adding to it would create an authoritative
  # allowlist where the base profile had been in force, revoking every tool that
  # profile granted — which the fix banner's "everything else keeps its current
  # policy" promise would not cover. A list holding a non-string is one this read
  # cannot reproduce, and since every rewrite writes a WHOLE list back, the
  # dropped entry would be gone from the operator's file for good, with the
  # before/after on screen — their only offered rollback — not matching it.
  # Both must reach `manual` (say it, change nothing) and propose no operation.
  for refuse_case in \
    'empty allowlist|{"tools": {"profile": "coding", "allow": []}}' \
    'a deny entry that is not a tool name|{"tools": {"deny": ["write", {"x": 1}, "exec"]}}' \
    'an allow entry that is not a tool name|{"tools": {"allow": ["read", 5]}}'; do
    refuse_label=${refuse_case%%|*}
    refuse_cfg=${refuse_case#*|}
    expect_eq "tool policy: $refuse_label is left to the operator" \
      "$(policy_field status 2 "$refuse_cfg")" "manual"
    expect_eq "tool policy: $refuse_label proposes no operation" \
      "$(policy_ops_summary "$refuse_cfg")" ""
  done

  # ---- a policy key written as the wrong TYPE -------------------------------
  # PINNED. Every accessor in the analysis reads a wrong-typed key as ABSENT, and
  # absent is indistinguishable from healthy: `"deny": "group:fs"` — the bare
  # string where a list belongs — vanished from the read entirely, so an operator
  # who had just switched their agent's file tools off was told *read/write
  # allowed, profile: coding*. The same hole one level up swallows a `tools` block
  # that is not an object. Nothing here may be auto-corrected either: this read
  # cannot say what OpenClaw makes of such a key — it may reject the config, it
  # may ignore the key — so it reaches `manual`, says what it saw, and proposes
  # no operation, exactly as the lossy-list and empty-allowlist refusals do.
  for mistyped_case in \
    'a deny written as a bare string|{"tools": {"profile": "coding", "deny": "group:fs"}}' \
    'an allow written as a bare string|{"tools": {"allow": "read"}}' \
    'an alsoAllow written as an object|{"tools": {"profile": "minimal", "alsoAllow": {"0": "read"}}}' \
    'a profile written as a list|{"tools": {"profile": ["minimal"]}}' \
    'a tools block that is not an object|{"tools": ["read", "write"]}'; do
    mistyped_label=${mistyped_case%%|*}
    mistyped_cfg=${mistyped_case#*|}
    expect_eq "tool policy: $mistyped_label is reported, not read as absent" \
      "$(policy_field status 2 "$mistyped_cfg")" "manual"
    expect_eq "tool policy: $mistyped_label proposes no operation" \
      "$(policy_ops_summary "$mistyped_cfg")" ""
    # Reported is not the same as repaired: nothing may be written or restarted.
    facts=$(CONFIRM_ANSWER="y"; policy_step_facts "$mistyped_cfg")
    case "$facts" in *" steps=0 waits=0 epoch=none")
        pass "tool policy: $mistyped_label changes nothing on the host" ;;
      *) fail "tool policy: $mistyped_label changes nothing on the host" "$facts" ;; esac
    out=$(cat "$POLICY_STEP_OUT")
    case "$out" in *"look ready"*|*"read/write allowed"*)
        fail "tool policy: $mistyped_label is never graded green" "$out" ;;
      *) pass "tool policy: $mistyped_label is never graded green" ;; esac
    case "$out" in *"by hand"*)
        pass "tool policy: $mistyped_label is handed back to the operator" ;;
      *) fail "tool policy: $mistyped_label is handed back to the operator" "$out" ;; esac
  done
  # The key is named, or the operator has a whole file to search.
  expect_eq "tool policy: the wrong-type verdict names the key it could not read" \
    "$(policy_field status 3 '{"tools": {"profile": "coding", "deny": "group:fs"}}')" \
    "tools.deny (expects a list) is written as the wrong type, so this read cannot tell what it grants or blocks — and a key it cannot read looks exactly like one that isn't there; correct the type by hand first"
  # Anti-vacuity, and the whole point of the case: spelled as a list, that same
  # deny is a policy this step repairs. Read as a bare string it disappeared and
  # the run went green, so the two spellings must not reach the same verdict.
  expect_eq "tool policy: the list spelling of that same deny really needs a fix" \
    "$(policy_field status 2 '{"tools": {"profile": "coding", "deny": ["group:fs"]}}')" "fix"
  # …and a JSON null stays ABSENT. It is a legitimate spelling of "unset", and
  # dragging it into the wrong-type verdict would turn a harmless config into a
  # question the operator has to answer to keep their file lane.
  expect_eq "tool policy: a null deny is read as unset, not as the wrong type" \
    "$(policy_field status 2 '{"tools": {"profile": "coding", "deny": null}}')" "ok"
  expect_eq "tool policy: a null profile is read as unset" \
    "$(policy_field status 2 '{"tools": {"profile": null, "allow": ["read", "write"]}}')" "ok"
  expect_eq "tool policy: a null tools block is still the default-policy verdict" \
    "$(policy_field status 2 '{"tools": null}')" "none"
  expect_eq "tool policy: an absent tools block is still the default-policy verdict" \
    "$(policy_field status 2 '{}')" "none"

  # ---- nothing emitted anywhere names the pdf tool --------------------------
  # Machine records and operator screen together, over every branch that emits
  # either. Each arm carries the status it is supposed to reach, so an arm that
  # silently stopped exercising its branch fails instead of passing quietly.
  for probe in \
    'ok|{"tools": {"profile": "coding"}}' \
    'ok|{"tools": {"profile": "full"}}' \
    'fix|{"tools": {"profile": "minimal"}}' \
    'fix|{"tools": {"profile": "messaging"}}' \
    'fix|{"tools": {"profile": "coding", "deny": ["group:fs"]}}' \
    'fix|{"tools": {"allow": ["exec"]}}' \
    'manual|{"tools": {"deny": ["re*"]}}'
  do
    want="${probe%%|*}"; cfg="${probe#*|}"
    expect_eq "tool policy arm really reaches $want — $cfg" \
      "$(policy_field status 2 "$cfg")" "$want"
    facts=$(policy_step_facts "$cfg")
    printf '%s\n' "$cfg" > "$TMP/policy-pdf.json"
    out=$(openclaw_tools_analysis "$TMP/policy-pdf.json"; cat "$POLICY_STEP_OUT")
    case "$out" in *[Pp][Dd][Ff]*)
        fail "no change, cmd, ops or screen names the pdf tool — $cfg" "$out" ;;
      *) pass "no change, cmd, ops or screen names the pdf tool — $cfg" ;; esac
  done

  # ---- what each policy that DOES need a fix gets, exactly ------------------
  expect_eq "minimal profile: alsoAllow gains read and write, and only those" \
    "$(policy_ops_summary '{"tools": {"profile": "minimal"}}')" "tools.alsoAllow=read,write"
  expect_eq "messaging profile: alsoAllow gains read and write, and only those" \
    "$(policy_ops_summary '{"tools": {"profile": "messaging"}}')" "tools.alsoAllow=read,write"
  # An existing alsoAllow keeps every entry it holds and gains only the gap.
  expect_eq "minimal profile: an existing alsoAllow keeps its entries and gains only the gap" \
    "$(policy_ops_summary '{"tools": {"profile": "minimal", "alsoAllow": ["read", "exec"]}}')" \
    "tools.alsoAllow=read,exec,write"
  # An allowlist blocks everything omitted, so the additions go there instead.
  expect_eq "an allowlist without the file tools gains read and write, and only those" \
    "$(policy_ops_summary '{"tools": {"allow": ["exec"]}}')" "tools.allow=exec,read,write"
  # group:fs is REPLACED by its mutating members, never just dropped: read and
  # write come free while edit and apply_patch stay denied.
  expect_eq "a group:fs deny is replaced by its mutating members, and nothing else is added" \
    "$(policy_ops_summary '{"tools": {"profile": "coding", "deny": ["group:fs"]}}')" \
    "tools.deny=edit,apply_patch"
  # A pdf the OPERATOR denied beside it is their text: it stays in the deny list
  # exactly as written, and no branch anywhere proposes allowing it.
  expect_eq "a pdf denied beside group:fs survives the rewrite untouched and is never allowed" \
    "$(policy_ops_summary '{"tools": {"profile": "coding", "deny": ["group:fs", "pdf"]}}')" \
    "tools.deny=edit,apply_patch,pdf"

  # ---- case, which OpenClaw ignores and this therefore must too -------------
  expect_eq "mixed case: a Write denial is lifted exactly as a write denial is" \
    "$(policy_ops_summary '{"tools": {"deny": ["Write"]}}')" "tools.deny="
  expect_eq "mixed case: a READ denial is lifted while the rest of the deny list stands" \
    "$(policy_ops_summary '{"tools": {"deny": ["READ", "exec"]}}')" "tools.deny=exec"
  expect_eq "mixed case: a Group:FS denial is replaced exactly as a group:fs denial is" \
    "$(policy_ops_summary '{"tools": {"profile": "coding", "deny": ["Group:FS"]}}')" \
    "tools.deny=edit,apply_patch"
  # …and a member the operator already denied under their own spelling is not
  # duplicated into the replacement.
  expect_eq "mixed case: the group:fs rewrite does not duplicate a member denied as Edit" \
    "$(policy_ops_summary '{"tools": {"profile": "coding", "deny": ["group:fs", "Edit"]}}')" \
    "tools.deny=apply_patch,Edit"
  # Duplicate detection: a second lowercase copy of a tool the list already
  # carries is a config write and a gateway restart bought for nothing.
  expect_eq "mixed case: an allow list already holding Read and WRITE needs no change" \
    "$(policy_field status 2 '{"tools": {"allow": ["Read", "WRITE"]}}')" "ok"
  expect_eq "mixed case: a Group:FS in an allow list already covers read and write" \
    "$(policy_field status 2 '{"tools": {"allow": ["Group:FS"]}}')" "ok"
  expect_eq "mixed case: an allow list holding only Read gains write, not read again" \
    "$(policy_ops_summary '{"tools": {"allow": ["Read"]}}')" "tools.allow=Read,write"
  expect_eq "mixed case: an alsoAllow already holding READ gains write alone" \
    "$(policy_ops_summary '{"tools": {"profile": "minimal", "alsoAllow": ["READ"]}}')" \
    "tools.alsoAllow=READ,write"
  expect_eq "mixed case: a WRI* deny is the human's call, exactly as wri* is" \
    "$(policy_field status 2 '{"tools": {"deny": ["WRI*"]}}')" "manual"

  # ---- wildcards, which OpenClaw honours on every list, not only deny -------
  # allow ["*"] is the strongest possible yes to read and write. Matched by plain
  # equality it read as a policy omitting both, and the operator of a gateway
  # that permitted every tool was told their policy "would break agent file
  # transfer" and offered a config write plus a gateway restart that changed
  # nothing — and, on a decline, lost the whole file lane.
  for cfg in \
    '{"tools": {"allow": ["*"]}}' \
    '{"tools": {"allow": ["re*", "wr*"]}}' \
    '{"tools": {"allow": ["group:*"]}}' \
    '{"tools": {"profile": "minimal", "alsoAllow": ["*"]}}'
  do
    # Anti-vacuity first: an arm that stopped reaching ok would make every
    # assertion under it pass by asserting the absence of things no branch
    # emitted.
    expect_eq "a wildcard that covers the file tools really reaches ok — $cfg" \
      "$(policy_field status 2 "$cfg")" "ok"
    expect_eq "a wildcard that covers the file tools proposes no operation at all — $cfg" \
      "$(policy_ops_summary "$cfg")" ""
    facts=$(policy_step_facts "$cfg")
    expect_eq "wildcard allow: nothing proposed, nothing asked, nothing restarted, lane kept — $cfg" \
      "$facts" "rc=0 prompts=0 steps=0 waits=0 epoch=none"
    out=$(cat "$POLICY_STEP_OUT")
    case "$out" in *"would break agent file transfer"*)
        fail "wildcard allow is not called a policy that breaks file transfer — $cfg" "$out" ;;
      *) pass "wildcard allow is not called a policy that breaks file transfer — $cfg" ;; esac
  done
  # A wildcard that reaches NEITHER file tool is still a policy missing them, so
  # honouring wildcards must not turn into ignoring the allowlist.
  expect_eq "an allowlist whose wildcards miss the file tools still gains read and write" \
    "$(policy_ops_summary '{"tools": {"allow": ["ex*"]}}')" "tools.allow=ex*,read,write"

  # ---- group:fs means the same thing in alsoAllow as it does in allow -------
  # It expands to read/write/edit/apply_patch wherever it appears. The allow
  # branch read it that way and the alsoAllow branch did not, so an operator who
  # had already granted both file tools over a minimal profile was told "the
  # active profile lacks read, write" and offered a write that added what was
  # there.
  expect_eq "group:fs in allow really reaches ok — the verdict the alsoAllow arm is compared to" \
    "$(policy_field status 2 '{"tools": {"profile": "minimal", "allow": ["group:fs"]}}')" "ok"
  expect_eq "group:fs in alsoAllow over a minimal profile reaches the same verdict as in allow" \
    "$(policy_field status 2 '{"tools": {"profile": "minimal", "alsoAllow": ["group:fs"]}}')" \
    "$(policy_field status 2 '{"tools": {"profile": "minimal", "allow": ["group:fs"]}}')"
  expect_eq "group:fs in alsoAllow over a minimal profile proposes no operation at all" \
    "$(policy_ops_summary '{"tools": {"profile": "minimal", "alsoAllow": ["group:fs"]}}')" ""
  facts=$(policy_step_facts '{"tools": {"profile": "minimal", "alsoAllow": ["group:fs"]}}')
  expect_eq "group:fs in alsoAllow: nothing proposed, nothing asked, nothing restarted, lane kept" \
    "$facts" "rc=0 prompts=0 steps=0 waits=0 epoch=none"
  out=$(cat "$POLICY_STEP_OUT")
  case "$out" in *"would break agent file transfer"*)
      fail "group:fs in alsoAllow is not called a policy that breaks file transfer" "$out" ;;
    *) pass "group:fs in alsoAllow is not called a policy that breaks file transfer" ;; esac
  # …and Group:FS is the same grant there too, because these entries ignore case.
  expect_eq "a Group:FS in alsoAllow covers read and write exactly as group:fs does" \
    "$(policy_field status 2 '{"tools": {"profile": "messaging", "alsoAllow": ["Group:FS"]}}')" "ok"
  # An alsoAllow that covers only ONE of the two still needs the other, so
  # reading group:fs must not turn into waving the whole branch through.
  expect_eq "an alsoAllow naming only read over a minimal profile still gains write" \
    "$(policy_ops_summary '{"tools": {"profile": "minimal", "alsoAllow": ["read"]}}')" \
    "tools.alsoAllow=read,write"

  # ---- profile names, matched the way the entries are ----------------------
  # OpenClaw's docs list minimal/coding/messaging/full in lowercase and say
  # nothing about case, so this read normalises and treats "Minimal" as minimal.
  # Matched case-sensitively, every one of these fell past the minimal/messaging
  # test into the branch coding and full take, and a profile that grants
  # session_status alone was reported as file-tool settings that "look ready".
  for probe in \
    'Minimal|minimal' \
    'MESSAGING|messaging' \
    'Coding|coding' \
    'Full|full'
  do
    mixed="${probe%%|*}"; plain="${probe#*|}"
    case "$plain" in
      minimal|messaging) want="fix" ;;
      *)                 want="ok" ;;
    esac
    # Anti-vacuity: the lowercase twin has to reach the status this pair is
    # about, or the two comparisons below are two identical nothings.
    expect_eq "profile $plain really reaches $want" \
      "$(policy_field status 2 "{\"tools\": {\"profile\": \"$plain\"}}")" "$want"
    expect_eq "profile $mixed reaches the same verdict as $plain" \
      "$(policy_field status 2 "{\"tools\": {\"profile\": \"$mixed\"}}")" \
      "$(policy_field status 2 "{\"tools\": {\"profile\": \"$plain\"}}")"
    expect_eq "profile $mixed proposes exactly what $plain proposes" \
      "$(policy_ops_summary "{\"tools\": {\"profile\": \"$mixed\"}}")" \
      "$(policy_ops_summary "{\"tools\": {\"profile\": \"$plain\"}}")"
  done

  # ---- a profile name that is none of the four -----------------------------
  # PINNED DELIBERATELY. Do not "helpfully" turn this back into a green: this
  # read has no way to know which tools an undocumented profile grants. Grading
  # it ready certifies tools nothing here looked at; grading it broken offers a
  # repair for a policy that may be perfectly fine, and the operator who declines
  # that repair loses the entire file lane. So the verdict says what was seen,
  # proposes nothing, asks nothing, and leaves the lane alone — the live file
  # test is what settles it. Before the pdf tool left this routine, an
  # unrecognised profile reached the fix branch by accident; afterwards it
  # reached a confident green, which is the worse of the two.
  expect_eq "an undocumented profile is graded neither ready nor broken" \
    "$(policy_field status 2 '{"tools": {"profile": "toolsmith"}}')" "unknown"
  expect_eq "an undocumented profile proposes no operation at all" \
    "$(policy_ops_summary '{"tools": {"profile": "toolsmith"}}')" ""
  facts=$(policy_step_facts '{"tools": {"profile": "toolsmith"}}')
  expect_eq "an undocumented profile: nothing proposed, nothing asked, nothing restarted, lane kept" \
    "$facts" "rc=0 prompts=0 steps=0 waits=0 epoch=none"
  out=$(cat "$POLICY_STEP_OUT")
  case "$out" in *"would break agent file transfer"*)
      fail "an undocumented profile is not called a policy that breaks file transfer" "$out" ;;
    *) pass "an undocumented profile is not called a policy that breaks file transfer" ;; esac
  case "$out" in *"look ready"*)
      fail "an undocumented profile is not called ready either" "$out" ;;
    *) pass "an undocumented profile is not called ready either" ;; esac
  case "$out" in *"can't tell which file tools it grants"*)
      pass "an undocumented profile names what this read could not establish" ;;
    *) fail "an undocumented profile names what this read could not establish" "$out" ;; esac
  case "$out" in *"file lane is kept"*)
      pass "an undocumented profile says the lane is kept" ;;
    *) fail "an undocumented profile says the lane is kept" "$out" ;; esac
  # An alsoAllow that already covers both tools settles the question whatever the
  # profile grants, so that is ok, not unknown.
  expect_eq "an undocumented profile with group:fs in alsoAllow is settled, not unknown" \
    "$(policy_field status 2 '{"tools": {"profile": "toolsmith", "alsoAllow": ["group:fs"]}}')" "ok"
  # …and a deny that blocks the lane still wins: an unreadable profile name must
  # never bury a fix the operator does need.
  expect_eq "an undocumented profile beside a group:fs deny still gets the deny fix" \
    "$(policy_ops_summary '{"tools": {"profile": "toolsmith", "deny": ["group:fs"]}}')" \
    "tools.deny=edit,apply_patch"

  # ---- what the green verdict may promise ----------------------------------
  # --dry-run exits at print_plan, before verify_all, so the live file test never
  # runs in that mode; README documents it as the mode that stops and sends
  # nothing. Promising that test there is a promise the mode cannot keep, on the
  # one screen a user is most likely to read as proof.
  facts=$(DRY_RUN=true; policy_step_facts '{"tools": {"profile": "coding"}}')
  expect_eq "dry-run: the green verdict is reached with nothing proposed or asked" \
    "$facts" "rc=0 prompts=0 steps=0 waits=0 epoch=none"
  out=$(cat "$POLICY_STEP_OUT")
  case "$out" in *"file-tool settings look ready"*)
      pass "dry-run: the green verdict is really the one being read" ;;
    *) fail "dry-run: the green verdict is really the one being read" "$out" ;; esac
  case "$out" in *"The live file test later will confirm file access"*)
      fail "dry-run: the verdict does not promise a live test this mode never runs" "$out" ;;
    *) pass "dry-run: the verdict does not promise a live test this mode never runs" ;; esac
  case "$out" in *"stops before the live file test"*)
      pass "dry-run: the verdict says the proof is not coming in this pass" ;;
    *) fail "dry-run: the verdict says the proof is not coming in this pass" "$out" ;; esac
  # The same sentence under an undocumented profile, which ends on it too.
  out=$(DRY_RUN=true; policy_step_facts '{"tools": {"profile": "toolsmith"}}' >/dev/null; cat "$POLICY_STEP_OUT")
  case "$out" in *"The live file test later will confirm file access"*)
      fail "dry-run: the unknown-profile verdict promises no live test either" "$out" ;;
    *) pass "dry-run: the unknown-profile verdict promises no live test either" ;; esac
  # …and a real run still points at it, which is the whole reason the sentence
  # exists — asserted beside its dry-run twin so neither can drift alone.
  policy_step_facts '{"tools": {"profile": "coding"}}' > /dev/null
  out=$(cat "$POLICY_STEP_OUT")
  case "$out" in *"The live file test later will confirm file access"*)
      pass "a real run still points at the live test that proves it" ;;
    *) fail "a real run still points at the live test that proves it" "$out" ;; esac

  # ---- the verdict and its closing line have to agree ----------------------
  # PINNED. "will confirm file access" is the GREEN branch's sentence: it reads as
  # a pass already granted. The unknown verdict has just spent two lines saying it
  # could not tell which file tools the profile grants and that nothing was
  # changed — closing on that sentence contradicts both, and the screen reads as a
  # check that passed. Its own line says what is true: the live test is what
  # settles a question this read could not.
  policy_step_facts '{"tools": {"profile": "toolsmith"}}' > /dev/null
  out=$(cat "$POLICY_STEP_OUT")
  case "$out" in *"The live file test later will confirm file access"*)
      fail "an undocumented profile does not close on the green verdict's line" "$out" ;;
    *) pass "an undocumented profile does not close on the green verdict's line" ;; esac
  case "$out" in *"is what settles it"*)
      pass "an undocumented profile closes on a line that matches its own verdict" ;;
    *) fail "an undocumented profile closes on a line that matches its own verdict" "$out" ;; esac
  # …and the green verdict keeps its own sentence, so the two cannot collapse into
  # one wording that is wrong for whichever verdict did not choose it.
  policy_step_facts '{"tools": {"profile": "coding"}}' > /dev/null
  out=$(cat "$POLICY_STEP_OUT")
  case "$out" in *"is what settles it"*)
      fail "the green verdict does not borrow the unknown verdict's line" "$out" ;;
    *) pass "the green verdict does not borrow the unknown verdict's line" ;; esac

  # ---- the write can never contradict itself -------------------------------
  # OpenClaw resolves deny-versus-allow by denying, so a config naming one tool
  # in both would leave that tool off while reading as fixed. Mixed-case arms
  # included: they are the class a case-sensitive oracle cannot see.
  for cfg in \
    '{"tools": {"profile": "coding", "deny": ["group:fs", "pdf"]}}' \
    '{"tools": {"profile": "coding", "deny": ["pdf"]}}' \
    '{"tools": {"profile": "minimal", "deny": ["PDF"]}}' \
    '{"tools": {"profile": "coding", "deny": ["pd*"]}}' \
    '{"tools": {"allow": ["read"], "deny": ["pdf"]}}' \
    '{"tools": {"allow": ["read"], "deny": ["READ"]}}' \
    '{"tools": {"allow": ["Read"], "deny": ["read"]}}' \
    '{"tools": {"profile": "coding", "deny": ["Group:FS"]}}'
  do
    expect_eq "tool policy write: nothing is denied and allowed at once — $cfg" \
      "$(policy_write_conflicts "$cfg")" ""
  done

  # The oracle's own anti-vacuity guard. This is the write the case-sensitive
  # analysis produced for that config — allow ["read"] left standing beside deny
  # ["READ"] — and the oracle has to name it, or every line above passes by being
  # unable to see the thing it is checking for.
  expect_eq "the conflict oracle catches a contradiction that differs only in case" \
    "$(policy_conflicts_in '{"tools": {"allow": ["read"], "deny": ["READ"]}}' \
       '[{"path": "tools.allow", "value": ["read", "write"]}]')" \
    "read allowed while READ denies it"

  # ---- a genuine repair, declined, still reaches the informed choice --------
  # The lane really is broken here (group:fs denied), the by-hand route leaves the
  # file unchanged, so the step reaches its keep-or-drop question. That path must
  # stay reachable: it is the only place an operator who cannot fix the policy
  # right now gets to keep the lane on purpose.
  facts=$(CONFIRM_ANSWER="n"; policy_step_facts '{"tools": {"profile": "coding", "deny": ["group:fs"]}}')
  case "$facts" in "rc=1 prompts=1 "*)
      pass "a declined genuine repair still asks, and a no still drops the lane" ;;
    *) fail "a declined genuine repair still asks, and a no still drops the lane" "$facts" ;; esac
  out=$(cat "$POLICY_STEP_OUT")
  case "$out" in *"Keep the file lane anyway"*)
      pass "a declined genuine repair states the consequence before asking" ;;
    *) fail "a declined genuine repair states the consequence before asking" "$out" ;; esac
  facts=$(CONFIRM_ANSWER="y"; policy_step_facts '{"tools": {"profile": "coding", "deny": ["group:fs"]}}')
  case "$facts" in "rc=0 prompts=1 "*)
      pass "…and an explicit yes keeps the lane with the policy still unrepaired" ;;
    *) fail "…and an explicit yes keeps the lane with the policy still unrepaired" "$facts" ;; esac

  # ---- the fixture the restart/wait cases above are built on ----------------
  # If its needs-fix arm ever stopped needing a fix, every one of them would pass
  # by never entering the branch it exists to exercise.
  fixture="$TMP/policy-fixture.json"
  openclaw_fix_config "$fixture" needs-fix
  expect_eq "tool policy fixture: the needs-fix arm really needs a fix" \
    "$(openclaw_tools_analysis "$fixture" | awk -F '\t' '$1=="status"{print $2; exit}')" "fix"
  openclaw_fix_config "$fixture" ready
  expect_eq "tool policy fixture: the ready arm really is ready" \
    "$(openclaw_tools_analysis "$fixture" | awk -F '\t' '$1=="status"{print $2; exit}')" "ok"
  # …and the ready arm is the config the real fix produces, not merely one that
  # happens to pass: the modelled config-set must write what the wizard would.
  openclaw_fix_config "$fixture" needs-fix
  expect_eq "tool policy fixture: the ready arm is what fixing the needs-fix arm produces" \
    "$(openclaw_tools_analysis "$fixture" | awk -F '\t' '$1=="ops"{print $2; exit}')" \
    '[{"path": "tools.deny", "value": ["edit", "apply_patch"]}]'
  rm -f "$fixture" "$TMP/policy-verdict.json" "$TMP/policy-invariant.json" \
        "$TMP/policy-pdf.json" "$POLICY_STEP_OUT"
  rm -rf "$TMP/policy-step-home"
  CONFIRM_ANSWER="$saved_confirm"
  HOME="$saved_home"
}

test_missing_rclone_continues() {
  local saved_home="$HOME" out facts
  # Without rclone no lane can be built at all, so the policy step must not have
  # changed a foreign gateway's config or restarted it for a lane that cannot
  # exist — and the operator must be told the run continues, because reading a
  # dead end is what makes someone abandon a setup that was about to succeed.
  facts=$(
    HOME="$TMP/rclone-home"; rm -rf "$HOME"; mkdir -p "$HOME"
    GW_KIND="openclaw"
    OS="Linux"
    CONFIRM_ANSWER="y"
    POLICY_CALLS=0
    have() { [ "$1" != "rclone" ] && command -v "$1" >/dev/null 2>&1; }
    linux_install_cmd() { printf 'apt\tsudo apt install rclone'; }
    openclaw_tool_policy_step() { POLICY_CALLS=$((POLICY_CALLS+1)); return 0; }
    rc=0
    setup_file_lane > "$TMP/rclone.out" 2>&1 || rc=$?
    printf 'rc=%s policy=%s\n' "$rc" "$POLICY_CALLS"
  )
  expect_eq "missing rclone: no policy change or restart is attempted" "$facts" "rc=0 policy=0"
  out=$(cat "$TMP/rclone.out")
  case "$out" in *"setup continues without file transfer"*)
      pass "missing rclone: says the run continues" ;;
    *) fail "missing rclone: says the run continues" "$out" ;; esac
  case "$out" in *"chat-only setup code"*)
      pass "missing rclone: says a code still comes" ;;
    *) fail "missing rclone: says a code still comes" "$out" ;; esac
  case "$out" in *"re-run me to add file transfer"*)
      pass "missing rclone: says installing it later is enough" ;;
    *) fail "missing rclone: says installing it later is enough" "$out" ;; esac
  case "$out" in *"skip the file lane for now"*)
      fail "missing rclone: the dead-end wording is gone" "$out" ;;
    *) pass "missing rclone: the dead-end wording is gone" ;; esac

  HOME="$saved_home"
}

# Pinned as source, not behavior: reaching this note in a live run needs a built
# lane and a real Hermes install, but the two properties that matter are readable
# here. The guidance block tells the agent to run `pdftotext`, and a host without
# Poppler has no such command — so the gap is named. It is ADVISORY: the wizard's
# shell is not the Hermes service environment, and a lane that works must never be
# refused over a tool this run cannot see. Nothing is installed and nothing runs.
test_pdftotext_note_is_advisory() {
  local src n_ready n_pdf n_install executed
  src=$(sed -n '/^setup_file_lane()/,/^}/p' "$ROOT/src/40-file-lane.inc.sh")
  expect_eq "pdftotext note: the availability probe appears once" \
    "$(printf '%s\n' "$src" | grep -c 'have pdftotext')" "1"

  # Every mention is a comment or something printed — never a command that runs,
  # a prompt, or a gate. A `confirm`, `run_step` or `return 1` here would turn a
  # missing package on the wizard's PATH into a refused file lane.
  executed=$(printf '%s\n' "$src" | grep -E 'pdftotext|[Pp]oppler' \
             | grep -cvE '^ *(#|note |if ! have pdftotext; then$)')
  expect_eq "pdftotext note: the tool is only ever named in printed advice" "$executed" "0"

  # Both routes an operator can actually follow, and the generic line for hosts
  # where guessing a package name would print one that does not exist.
  case "$src" in *"brew install poppler"*) pass "pdftotext note: names the macOS package" ;;
    *) fail "pdftotext note: names the macOS package" "no brew line" ;; esac
  case "$src" in *"poppler-utils"*) pass "pdftotext note: names the Debian package" ;;
    *) fail "pdftotext note: names the Debian package" "no apt line" ;; esac

  # Placement: after readiness is settled (so a lane that already failed does not
  # collect an irrelevant package note) and before the guidance block that tells
  # the agent to use the tool.
  n_ready=$(grep_var "$src" -n -m1 'hermes_file_readiness_step' | cut -d: -f1)
  n_pdf=$(grep_var "$src" -n -m1 'have pdftotext' | cut -d: -f1)
  n_install=$(grep_var "$src" -n -m1 'install_conduck_hermes_block' | cut -d: -f1)
  if [ -n "$n_ready" ] && [ -n "$n_pdf" ] && [ -n "$n_install" ] \
     && [ "$n_pdf" -gt "$n_ready" ] && [ "$n_pdf" -lt "$n_install" ]; then
    pass "pdftotext note: comes after readiness and before the guidance block"
  else
    fail "pdftotext note: comes after readiness and before the guidance block" \
      "ready=$n_ready pdf=$n_pdf install=$n_install"
  fi
}

# The Hermes arm of Step 4, actually executed. Everything the pdftotext note and
# the terminal-toolset note can get wrong lives BETWEEN a readiness step that
# passed and a guidance block that has not been installed yet, and both notes sit
# on the one path this suite never ran: every other setup_file_lane case here is
# GW_KIND=openclaw, so a `return` added among those notes would drop the file
# lane for every Hermes user with the suite green.
#
# Real functions: setup_file_lane, hermes_file_readiness_step (with the real
# analyzer reading a real config file), install_conduck_hermes_block. Stubbed:
# only the things that would touch this machine — an existing unit, its liveness
# probe, and the address prompt.
hermes_lane_run() { # hermes_lane_run <have|missing pdftotext> <pre-armed answer> <api_server list>
  local pdf="$1" armed="$2" list="$3"
  (
    HOME="$TMP/hermes-lane-home"; rm -rf "$HOME"
    mkdir -p "$HOME/.hermes" "$HOME/hermes-files" "$HOME/state"
    STATE_DIR="$HOME/state"; STATE_DIR_EXPOSURE_REPORTED=false
    GW_KIND="hermes"; GW_ID="hermes"; OS="Linux"
    TRANSPORT="public"; SCOPE="private"
    DRY_RUN=false; REUSE_ONLY=false
    CONFIRM_ANSWER="y"
    FS_CRED=""; FS_URL=""; FS_FOLDER=""; FS_LOCAL_PORT=""; FS_UNIT=""
    FS_LANE_PREPARED=false; FS_UNIT_CREATED_THIS_RUN=false
    FS_ROUTE_SELF_MANAGED=false; FS_RESIDUE_REPORTED=false
    FS_CRED_LEGACY_ARGV=false
    HERMES_RECALL_REPORTED=false; HERMES_RECALL_DECLINED=false
    HERMES_RECALL_MANUAL_OFFERED=false
    HERMES_RESIDUAL_REPORTED=false
    HERMES_SCOPE_CHANGED_THIS_RUN=false; HERMES_CONFIG_CHANGED_THIS_RUN=false
    HERMES_GUIDANCE_CHANGED_THIS_RUN=false
    # Deliberately WRONG going in. The note may only ever speak for the config
    # this run just read; a value left over from an earlier read is how an
    # operator gets told about somebody else's file.
    HERMES_TERMINAL_TOOLSET="$armed"
    local real; real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HOME/hermes-files")
    printf '%s\n' 'terminal:' "  cwd: \"$real\"" \
      'platform_toolsets:' "  api_server: $list" > "$HOME/.hermes/config.yaml"
    PDF_WANT="$pdf"
    have() {
      case "$1" in
        pdftotext) [ "$PDF_WANT" = "have" ] ;;
        # Poppler's package name is guessed from the package manager; an apt-get
        # that is absent here keeps the fixture off this machine's own tooling.
        apt-get) return 1 ;;
        rclone|systemctl|loginctl) return 0 ;;
        *) command -v "$1" >/dev/null 2>&1 ;;
      esac
    }
    existing_fs_config() {
      FS_FOLDER="$HOME/hermes-files"; FS_LOCAL_PORT=5006
      FS_CRED="fixture-file-secret"
      FS_UNIT="$HOME/.config/systemd/user/conduck-files-hermes.service"
      return 0
    }
    fs_unit_state() { printf 'active'; }
    ensure_existing_fs_envfile_linux() { return 0; }
    fs_report_linger_linux() { :; }
    fs_local_service_ready() { return 0; }
    ask_fs_url() { ASK_FS_URL_RESULT="https://files.example.test"; return 0; }
    rc=0
    setup_file_lane || rc=$?
    # The lane's own outcome, in one line: a note that turned into a gate shows
    # up here as a dropped credential, a dropped address, or a block that never
    # got installed.
    printf 'LANE rc=%s cred=%s url=%s block=%s\n' "$rc" "${FS_CRED:+set}" "${FS_URL:+set}" \
      "$([ -f "$HOME/hermes-files/HERMES.md" ] && printf installed || printf missing)"
  ) 2>&1
}

expect_lane_survived() { # expect_lane_survived <label> <transcript>
  case "$2" in *"LANE rc=0 cred=set url=set block=installed"*)
      pass "$1: the file lane is unaffected" ;;
    *) fail "$1: the file lane is unaffected" "$2" ;; esac
}

test_hermes_lane_pdf_notes() {
  local saved_home="$HOME" out

  # A host with no Poppler and a scope with no shell tool: BOTH notes are true at
  # once, and neither may cost the operator the lane.
  out=$(hermes_lane_run missing yes '["web", "file"]')
  expect_lane_survived "lane notes: nothing installed, no terminal toolset" "$out"
  case "$out" in *"I cannot find pdftotext in this shell"*)
      pass "lane notes: a missing pdftotext is reported" ;;
    *) fail "lane notes: a missing pdftotext is reported" "$out" ;; esac
  case "$out" in *"has no terminal tool"*)
      pass "lane notes: a scope with no terminal toolset is reported" ;;
    *) fail "lane notes: a scope with no terminal toolset is reported" "$out" ;; esac
  # Reported WITH its blast radius and its remedy, or it is just an alarm.
  case "$out" in *"Every other attachment type is unaffected"*)
      pass "lane notes: the terminal note scopes the damage to PDFs" ;;
    *) fail "lane notes: the terminal note scopes the damage to PDFs" "$out" ;; esac
  case "$out" in *"add terminal to platform_toolsets.api_server"*)
      pass "lane notes: the terminal note names the concrete remedy" ;;
    *) fail "lane notes: the terminal note names the concrete remedy" "$out" ;; esac

  # Same host, a scope that does carry the shell tool. The pre-armed "no" is what
  # the note would fire on if it were reading a stale global instead of this run.
  out=$(hermes_lane_run missing no '["web", "file", "terminal"]')
  expect_lane_survived "lane notes: nothing installed, terminal toolset present" "$out"
  case "$out" in *"I cannot find pdftotext in this shell"*)
      pass "lane notes: the pdftotext note still fires on its own" ;;
    *) fail "lane notes: the pdftotext note still fires on its own" "$out" ;; esac
  case "$out" in *"has no terminal tool"*)
      fail "lane notes: a scope that has the tool gets no note" "$out" ;;
    *) pass "lane notes: a scope that has the tool gets no note" ;; esac

  # A bundle resolves to the toolset without naming it, so silence is the right
  # answer — and the pre-armed "no" proves the silence is a fresh read, not luck.
  out=$(hermes_lane_run have no '["hermes-api-server"]')
  expect_lane_survived "lane notes: a bundle scope" "$out"
  case "$out" in *"has no terminal tool"*)
      fail "lane notes: a bundle that carries the tool gets no note" "$out" ;;
    *) pass "lane notes: a bundle that carries the tool gets no note" ;; esac
  case "$out" in *"I cannot find pdftotext"*|*[Pp]oppler*)
      fail "lane notes: a host that has pdftotext gets no install note" "$out" ;;
    *) pass "lane notes: a host that has pdftotext gets no install note" ;; esac

  # And the fully-equipped case, where the whole Hermes arm must print neither.
  out=$(hermes_lane_run have unknown '["web", "file", "terminal"]')
  expect_lane_survived "lane notes: nothing missing" "$out"
  case "$out" in *"I cannot find pdftotext"*|*"has no terminal tool"*)
      fail "lane notes: nothing missing means nothing reported" "$out" ;;
    *) pass "lane notes: nothing missing means nothing reported" ;; esac

  HOME="$saved_home"
}

# ============================================== the undefined-lift tripwire ==
#
# This harness builds a minimal runtime: it `source`s four modules and LIFTS a
# named handful of functions out of three others. When shipped code grows a call
# to a helper nobody added to a lift list, that call is not an error anybody sees.
# It is rc 127 with no output — and because almost every harness here runs its
# subject inside `$( … 2>&1 )`, the shell's "command not found" lands in a
# captured variable rather than on the screen. The assertion after it then passes
# or fails for no reason at all: a green that proves nothing. In the worst case it
# is not even that — an unassigned loop variable spins forever and the run ends in
# xrealloc, which is exactly how `prompt_into` took this suite down in Wave 2.
#
# So the omission is written down. Every function defined in src/ that this shell
# does NOT define gets a stub that records its own name and returns 127 — byte for
# byte what the missing function already did, so nothing about the run changes
# except that the gap becomes visible. A case that stubs a function itself shadows
# this one, which is the right reading: there, it IS defined.
UNDEFINED_LIFTS="$TMP/undefined-lifts"
: > "$UNDEFINED_LIFTS"
install_lift_tripwire() {
  local fn
  for fn in $(sed -n 's/^\([a-z_][A-Za-z0-9_]*\)().*/\1/p' "$ROOT"/src/*.inc.sh | sort -u); do
    declare -F "$fn" >/dev/null && continue
    eval "$fn() { printf '%s\n' '$fn' >> '$UNDEFINED_LIFTS'; return 127; }"
  done
}
install_lift_tripwire

report_undefined_lifts() {
  local names
  names=$(sort -u "$UNDEFINED_LIFTS" | tr '\n' ' ')
  names="${names% }"
  if [ -n "$names" ]; then
    fail "harness: the lifted code calls nothing this runtime lacks" \
      "called but never lifted (add to a lift list, or stub deliberately): $names"
  else
    pass "harness: the lifted code calls nothing this runtime lacks"
  fi
}

printf 'file-lane readiness regressions — source modules + loopback fixtures\n'
test_gateway_restart_wait
test_restart_timing_note
test_restart_note_names_the_right_change
test_tool_policy_restart_handoff
test_tool_policy_verdict
test_missing_rclone_continues
test_pdftotext_note_is_advisory
test_hermes_lane_pdf_notes
test_port_allocation
test_duplicate_per_gateway_port
test_prebound_port
test_unsafe_existing_unit
test_unsafe_cross_gateway_unit
test_structural_unit_parsing
test_systemd_unit_writer
test_unit_writer_umask_is_scoped
test_tools_block_is_agent_readable
test_hermes_config
test_hermes_config_without_final_newline
test_hermes_blank_and_comment_lines
test_hermes_recall_classification
test_hermes_printed_advice_parses
test_hermes_recall_snapshot_gate
test_hermes_hint_round_trip
test_hermes_terminal_toolset
test_hermes_recall_edits
test_hermes_toolset_gloss
test_hermes_change_reach_note
test_hermes_recall_operator_flow
test_hermes_stale_file_preview
test_hermes_recall_file_lane
test_hermes_recall_reach
test_hermes_checked_handoff
test_hermes_workspace_permissions
test_hermes_guidance
test_hermes_guidance_consent
test_local_service_gate
test_agent_file_lane_reason_branching
test_strict_listing_mirror
test_strict_listing_corpus
test_agent_sentinel
test_agent_lane_capability_gates
test_agent_deadlines_and_cleanup
test_request_credential_controls
test_show_code_live_folder
test_pairing_capability_summary
test_shared_folder_prompt
test_folder_prompt_quit_reaches_its_caller
test_shared_folder_gate
test_new_lane_folder_recording
test_file_lane_blank_address_confirm
test_file_lane_quick_tunnel_warning
test_lane_residue_report
test_inactive_unit_report
test_probe_write_failure_wording
test_403_loopback_probe
report_undefined_lifts   # last: it grades everything the cases above ran

printf '\nFILE READY RESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = "0" ] || exit 1
[ "$PASS" -gt 0 ] || { printf 'no cases ran\n' >&2; exit 1; }
