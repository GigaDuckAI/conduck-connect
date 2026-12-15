# ----------------------------------------------------- check-adapter --files --
#
# The file-lane probes: the ONE adapter-check profile that mutates. Three independent
# tiers, three independent meters:
#   tier 1  file_transport — this host's WebDAV <-> disk lane: auth on the
#           routes that actually carry user bytes, write-through fidelity,
#           direct-write freshness (the rclone --dir-cache-time trap that hid
#           agent-written files from the app), ranged-probe compatibility,
#           nested folders, PROPFIND listing with its negative control, DELETE.
#   tier 2  file_access — one real chat turn: the SELECTED model must copy a
#           sentinel byte-for-byte into a two-segment folder that does not
#           exist, having created both segments itself. Graded with the app's
#           REAL wire text (the input-reference block + the [Conduck file
#           transfer] outbox line from ConverseRequest.swift, golden-locked).
#   tier 3  file_e2e — the combined delivery path, probed the way the app
#           probes it: ONE immediate PROPFIND Depth: 1 of that folder when the
#           reply lands (no retry, no grace), then a full download byte-compare.
# A PASS proves: this host's lane + the selected model, through this adapter,
# delivered one output file into the folder Conduck named. It does NOT prove
# public exposure, remote-device reachability, other models, or confinement.
#
# WHY THE DOCTOR CREATES NO FOLDER. Conduck names a per-reply destination
# `<conversation>/out-<nonce>` on the wire and creates neither segment; the
# agent makes them and therefore owns them. A folder created over WebDAV
# belongs to whoever the file server runs as, and an agent running as another
# user is then refused inside it — so a SUCCESSFUL creation is worse than a
# refused one. Every probe here runs in that direction: prove both segments
# absent, name them once, and read back only what the agent put there.
#
# Safety: every artifact name carries a per-run nonce and the recognizable
# conduck-check- prefix; targets are registered for cleanup and removed
# by exact name only (never a glob); direct-disk operations revalidate the
# folder's pinned device+inode first; cleanup failure is ERROR, not silence.

DF_URL=""; DF_DIR=""; DF_CRED=""; DF_USER="conduck"
DF_DEV_INO=""      # "<dev>:<ino>" pinned at resolve time — every direct disk op revalidates
DF_RUN=""          # per-run namespace nonce; every artifact name carries it
DF_ARTS=()         # "tier<TAB>kind<TAB>relkey" — tier T|A, kind file|dir
# A literal newline in a plain variable. The delete pass builds a newline-
# delimited key list and tests it INSIDE $(…), where bash 3.2 — the shell macOS
# ships — cannot parse a `case` at all: it reads the first pattern's ")" as the
# end of the substitution. A variable keeps the test a prefix-strip instead.
DF_NL='
'
DF_AGENT_RAN=false
DF_WROTE=false     # true once a mutating operation could have created something. DF_ARTS
                   # proves only INTENT (registration precedes creation, by design), so
                   # anything that sends the operator looking keys off THIS flag.
# The agent's destination, and the ONE key the late-write backstop watches. Both
# are module-level because cleanup runs after doctor_files_agent has returned and
# must reach the exact nested key rather than a name rebuilt from a prefix.
DF_BOX_OUTER=""    # first segment  — "conduck-check-<run>-out"
DF_BOX=""          # both segments  — "<outer>/out-<32hex>"
DF_OKEY=""         # the sentinel's full relative key inside the box
# Tier 1's negative control, consumed by tier 2.
DF_ABSENCE_TRUSTED=false
DF_FLAT_UPLOAD=false
df_register() { DF_ARTS+=("$1"$'\t'"$2"$'\t'"$3"); }

# The file lane's own curl: same egress isolation as the chat probes (`-q`
# ignores ~/.curlrc, --noproxy refuses every proxy — a proxy answering these
# would grade the wrong server, or receive the file credential), credential on
# a stdin curl config, never argv. Kinds: real | wrong (fixed harmless
# literal) | none (no Authorization at all).
doctor_curl_fs() { # doctor_curl_fs <real|wrong|none> <curl args…>
  local kind="$1"; shift
  case "$kind" in
    real)
      credential_value_safe "$DF_CRED" || return 2
      credential_value_safe "$DF_USER" || return 2
      local cred="$DF_CRED" user="$DF_USER"
      cred="${cred//\\/\\\\}"; cred="${cred//\"/\\\"}"
      user="${user//\\/\\\\}"; user="${user//\"/\\\"}"
      printf 'user = "%s:%s"\n' "$user" "$cred" \
        | curl -q -sS --max-time 30 --noproxy '*' --config - "$@" ;;
    wrong) curl -q -sS --max-time 30 --noproxy '*' -u "$DF_USER:conduck-check-wrong-cred" "$@" ;;
    none)  curl -q -sS --max-time 30 --noproxy '*' "$@" ;;
  esac
}
doctor_fs_code() { # doctor_fs_code <real|wrong|none> [curl args…] <url> -> echoes 3-digit code, 000 on transport failure
  local code
  code=$(doctor_curl_fs "$1" -o /dev/null -w '%{http_code}' "${@:2}" 2>/dev/null) || code=000
  case "$code" in [0-9][0-9][0-9]) printf '%s' "$code" ;; *) printf '000' ;; esac
}
# The ONE door for every mutating WebDAV verb (PUT, MKCOL) — same contract as
# doctor_fs_code, plus the DF_WROTE bookkeeping. An ANSWERED request may have
# created something even when it rejected the write, and even somewhere this
# host cannot see (a server serving a DIFFERENT directory than the one on
# record is exactly what FILES_WRITE_THROUGH exists to catch), so any status
# counts. A 000 means no server answered at all: nothing can have been created,
# and a later DELETE to the same silent lane cannot remove anything either.
doctor_fs_write() { # <result variable> <real|wrong|none> [curl args…] <url>
  # A command substitution around this function loses DF_WROTE on return.
  local result
  result=$(doctor_fs_code "${@:2}")
  [ "$result" = "000" ] || DF_WROTE=true
  printf -v "$1" '%s' "$result"
}

# Keep bytes out of shell variables: command substitution strips final LFs.
doctor_fs_download_matches() { # <url> <expected file>
  local download status matched=false
  download=$(mktemp "${TMPDIR:-/tmp}/conduck-download.XXXXXX" 2>/dev/null) || return 1
  if status=$(doctor_curl_fs real --max-filesize 1048576 -o "$download" -w '%{http_code}' "$1" 2>/dev/null) \
      && [ "$status" = "200" ] && cmp -s "$2" "$download"; then
    matched=true
  fi
  rm -f "$download" 2>/dev/null
  $matched
}

doctor_files_dir_ok() { # the pinned-identity gate before EVERY direct disk operation
  local now
  now=$(python3 -c 'import os, sys
try:
    st = os.stat(sys.argv[1]); print("%d:%d" % (st.st_dev, st.st_ino))
except Exception: pass' "$DF_DIR" 2>/dev/null)
  [ -n "$DF_DEV_INO" ] && [ "$now" = "$DF_DEV_INO" ]
}

# doctor_files_disk_verify <relkey> <expected-content-file>
# -> echoes OK | MISSING | MISMATCH | NOTREGULAR | TOOBIG | UNSAFE
#
# Every intermediate component is resolved SEPARATELY and required to be a real
# directory whose own parent is the component before it. Containment of the final
# realpath is not enough now that the deepest keys sit inside a folder an AGENT
# created: a symlinked component still inside the served root would pass a single
# containment test while pointing the verification at somebody else's file.
doctor_files_disk_verify() {
  doctor_files_dir_ok || { printf 'UNSAFE'; return 0; }
  python3 - "$DF_DIR" "$1" "$2" <<'PY' 2>/dev/null || printf 'UNSAFE'
import os, stat, sys
root, rel, expf = sys.argv[1], sys.argv[2], sys.argv[3]
root = os.path.realpath(root)
parts = rel.split("/")
if not parts or any(p in ("", ".", "..") for p in parts):
    print("UNSAFE"); sys.exit(0)
here = root
for seg in parts[:-1]:
    nxt = os.path.realpath(os.path.join(here, seg))
    if os.path.dirname(nxt) != here or not os.path.isdir(nxt):
        print("MISSING" if not os.path.lexists(os.path.join(here, seg)) else "UNSAFE")
        sys.exit(0)
    here = nxt
p = os.path.join(here, parts[-1])
rp = os.path.realpath(p)
if os.path.dirname(rp) != here:
    print("UNSAFE"); sys.exit(0)
try:
    st = os.lstat(p)
except FileNotFoundError:
    print("MISSING"); sys.exit(0)
except Exception:
    print("UNSAFE"); sys.exit(0)
if not stat.S_ISREG(st.st_mode):
    print("NOTREGULAR"); sys.exit(0)
if st.st_size > 1048576:
    print("TOOBIG"); sys.exit(0)
exp = open(expf, "rb").read()
fd = os.open(p, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
got = os.read(fd, 1048577)
os.close(fd)
print("OK" if got == exp else "MISMATCH")
PY
}

# doctor_fs_lists_entry <collection-key> <entry-name>
# -> echoes OK | MISSING | REFUSED:<reason> | <3-digit HTTP status, 000 on
#    transport failure>
#
# The one question the app actually asks of a returned file: Conduck never
# guesses a filename, it PROPFINDs the folder it named and offers what the
# listing holds. Requiring the ENTRY rather than a bare 207 is what separates
# "the folder is there" from "the folder can be read" — a Depth: 1 of a
# non-root collection emits the collection ITSELF, so a server that cannot
# read into a folder an agent created still answers 207 with one entry.
#
# The body is graded by `strict_listing_verdict`, the ONE mirror of the app's
# `FileServerClient.parseListing` (defined with its full rule list in
# 41-agent-file-readiness.inc.sh, and used by the wizard's sentinel too). Asking
# a looser question here than the client asks is the specific way a check earns
# an operator a green setup and a lane that never delivers, so the two ask the
# same one from the same code.
doctor_fs_lists_entry() {
  local raw code body url verdict
  url="$DF_URL/$1/"
  raw=$(doctor_curl_fs real -X PROPFIND -H 'Depth: 1' -w '\n%{http_code}' "$url" 2>/dev/null) || raw=""
  code="${raw##*$'\n'}"
  body="${raw%$'\n'*}"
  case "$code" in [0-9][0-9][0-9]) ;; *) printf '000'; return 0 ;; esac
  [ "$code" = "207" ] || { printf '%s' "$code"; return 0; }
  verdict=$(printf '%s' "$body" | strict_listing_verdict "$url" "$2")
  case "$verdict" in
    PRESENT) printf 'OK' ;;
    ABSENT)  printf 'MISSING' ;;
    *)       printf '%s' "$verdict" ;;
  esac
}

# Resolve ONE immutable file-lane context (URL + credential + folder) and pin
# the folder's identity. Two sources, never mixed: the CONDUCK_FILES_* env
# overrides (all-or-nothing — CI rigs, manual setups), or the saved pairing
# profile whose gateway.url equals the doctor's target (EXACTLY one match),
# corroborated against the live unit before any direct-disk authority is
# granted. Everything lands under FILES_CONFIG.
doctor_files_resolve() {
  local src out
  if [ -n "${CONDUCK_FILES_URL:-}${CONDUCK_FILES_DIR:-}${CONDUCK_FILES_PASS:-}" ]; then
    src="env overrides"
    if [ -z "${CONDUCK_FILES_URL:-}" ] || [ -z "${CONDUCK_FILES_DIR:-}" ] || [ -z "${CONDUCK_FILES_PASS:-}" ]; then
      d_bad FILES_CONFIG "CONDUCK_FILES_* overrides are all-or-nothing — set URL + DIR + PASS together"
      d_say FILES_CONFIG "(mixing an overridden URL with a discovered folder could grade one lane and mutate another)"
      return 1
    fi
    if ! credential_value_safe "$CONDUCK_FILES_PASS" \
       || ! credential_value_safe "${CONDUCK_FILES_USER:-conduck}"; then
      d_bad FILES_CONFIG "CONDUCK_FILES_PASS/CONDUCK_FILES_USER contain control characters — refusing"
      return 1
    fi
    if ! DF_URL=$(doctor_accept_url "$CONDUCK_FILES_URL"); then
      if url_has_userinfo "$CONDUCK_FILES_URL"; then
        d_bad FILES_CONFIG "CONDUCK_FILES_URL carries a \"user:pass@\" password in the address — give the plain URL"
        d_say FILES_CONFIG "(the file-lane password goes in CONDUCK_FILES_PASS, the user in CONDUCK_FILES_USER)"
      else
        d_bad FILES_CONFIG "CONDUCK_FILES_URL must be https://… or http:// toward an address on your own network"
      fi
      return 1
    fi
    DF_DIR="$CONDUCK_FILES_DIR"; DF_CRED="$CONDUCK_FILES_PASS"; DF_USER="${CONDUCK_FILES_USER:-conduck}"
  else
    src="saved profile"
    out=$(python3 - "$GW_URL" "$STATE_DIR" <<'PY' 2>/dev/null
import glob, json, os, sys
from urllib.parse import urlsplit

def endpoint(url):
    # A path can identify a different gateway on the same host. Only fold
    # scheme and authority when choosing a folder for a mutating check.
    u = urlsplit(url)
    return (u.scheme.lower(), u.netloc.lower(), u.path.rstrip("/"), u.query, u.fragment)

want = endpoint(sys.argv[1])
hits = []
for pf in sorted(glob.glob(os.path.join(sys.argv[2], "profile-*.json"))):
    try:
        d = json.load(open(pf))
    except Exception:
        continue
    gw = d.get("gateway") or {}
    fs = d.get("fileServer")
    try:
        url = endpoint(gw.get("url") or "")
    except (ValueError, TypeError, AttributeError):
        continue
    if url == want and isinstance(fs, dict):
        hits.append((gw.get("id") or "", str(fs.get("localPort") or ""), fs.get("folder") or ""))
if len(hits) != 1:
    print("COUNT %d" % len(hits))
else:
    print("OK")
    for field in hits[0]:
        print(field)
PY
)
    case "$out" in
      OK*) ;;
      "COUNT 0"|"")
        d_bad FILES_CONFIG "no saved pairing profile with a file lane matches this URL"
        d_say FILES_CONFIG "(the profile route works on the machine the wizard ran on, against the same gateway URL —"
        d_say FILES_CONFIG " anywhere else, set CONDUCK_FILES_URL + CONDUCK_FILES_DIR + CONDUCK_FILES_PASS explicitly)"
        return 1 ;;
      *)
        d_bad FILES_CONFIG "more than one saved profile matches this URL — ambiguous, refusing to guess"
        d_say FILES_CONFIG "(set CONDUCK_FILES_URL + CONDUCK_FILES_DIR + CONDUCK_FILES_PASS to pick one lane explicitly)"
        return 1 ;;
    esac
    local pid pport pfolder
    pid=$(printf '%s\n' "$out" | sed -n '2p')
    pport=$(printf '%s\n' "$out" | sed -n '3p')
    pfolder=$(printf '%s\n' "$out" | sed -n '4p')
    [ -n "$pid" ] || { d_bad FILES_CONFIG "the matching profile carries no gateway id — re-run the wizard to refresh it"; return 1; }
    # existing_fs_config keys its unit/state lookups off GW_ID — safe to set
    # here: doctor mode never writes profiles or units (REUSE_ONLY is forced).
    GW_ID="$pid"
    if ! existing_fs_config; then
      d_bad FILES_CONFIG "the profile names a file lane, but no live file-server unit + password was found for it"
      d_say FILES_CONFIG "(re-run the wizard to repair the lane, or use the CONDUCK_FILES_* overrides)"
      return 1
    fi
    # Corroborate profile vs unit BEFORE granting direct-disk authority: the
    # unit's folder parse is best-effort text extraction; the profile is an
    # independent record. Only their agreement earns writes/deletes.
    if [ -n "$pport" ] && [ "$pport" != "$FS_LOCAL_PORT" ]; then
      d_bad FILES_CONFIG "profile and service disagree on the local port ($pport vs $FS_LOCAL_PORT) — re-run the wizard"
      return 1
    fi
    if [ -z "$pfolder" ] || [ -z "$FS_FOLDER" ] || [ "$pfolder" != "$FS_FOLDER" ]; then
      d_bad FILES_CONFIG "profile and service disagree on the served folder — refusing direct-disk probes"
      d_say FILES_CONFIG "(re-run the wizard to rewrite both records, or use the CONDUCK_FILES_* overrides)"
      return 1
    fi
    # Loopback on purpose: the doctor grades THIS HOST's lane; contacting a
    # public URL the user never typed would widen the doctor's egress contract.
    DF_URL="http://127.0.0.1:$FS_LOCAL_PORT"
    DF_DIR="$pfolder"; DF_CRED="$FS_CRED"; DF_USER="conduck"
  fi
  if ! credential_value_safe "$DF_CRED"; then
    d_bad FILES_CONFIG "the recovered password contains control characters — refusing"
    return 1
  fi
  out=$(python3 - "$DF_DIR" <<'PY' 2>/dev/null
import os, sys
p = sys.argv[1]
if not p or not os.path.isabs(p) or any(c in p for c in "\r\n"):
    print("BAD not an absolute clean path"); sys.exit(0)
rp = os.path.realpath(p)
home = os.path.realpath(os.path.expanduser("~"))
if rp == "/" or rp == home:
    print("BAD refusing / and the home directory itself"); sys.exit(0)
if not os.path.isdir(rp):
    print("BAD the folder does not exist"); sys.exit(0)
st = os.stat(rp)
print("OK %d:%d" % (st.st_dev, st.st_ino))
print(rp)
PY
)
  case "$out" in
    OK*) ;;
    BAD*) d_bad FILES_CONFIG "shared folder rejected — ${out#BAD }"; return 1 ;;
    *)    d_bad FILES_CONFIG "could not validate the shared folder (python3 failed)"; return 1 ;;
  esac
  DF_DEV_INO=$(printf '%s\n' "$out" | sed -n '1p'); DF_DEV_INO="${DF_DEV_INO#OK }"
  DF_DIR=$(printf '%s\n' "$out" | sed -n '2p')
  d_ok FILES_CONFIG "file lane resolved ($src) — server $DF_URL, folder verified (identity pinned)"
  return 0
}

# Tier 1 — transport. Sets DOCTOR_FILE_TRANSPORT.
doctor_files_transport() {
  local tfail=0 terr=0 disk_ok=true code out tmpd tmp uprobe hdrs
  local wkey="conduck-check-$DF_RUN-wt.txt"
  local fkey="conduck-check-$DF_RUN-fresh.txt"
  local ukey1="conduck-check-$DF_RUN-unauth-none.txt"
  local ukey2="conduck-check-$DF_RUN-unauth-wrong.txt"
  local nkey="conduck-check-$DF_RUN-dir"
  local wt_nonce akey
  wt_nonce=$(python3 -c 'import secrets; print("conduck-check write-through " + secrets.token_hex(16))' 2>/dev/null)
  # The negative control's target: a collection that cannot exist, INSIDE the
  # nested folder this tier creates. Both halves of its shape are load-bearing.
  # The app mints its control as a SIBLING of the reply's box — one segment down,
  # inside a folder that is really there — and probes it at Depth: 1 with every
  # listing, because servers route on both the method and the path prefix, so a
  # control that lands at the root can take a different code path and answer a
  # question nobody asked. A server that says no at the root and 207 inside a
  # subfolder would otherwise pass every check here and then be disqualified on
  # every real listing the app performs.
  #
  # Nothing ever creates this name and PROPFIND cannot, so it is deliberately NOT
  # registered — the cleanup registry means "this run may have made this", and
  # this name is the one thing the run promises it did not. Its parent IS
  # registered, and a collection DELETE is recursive, so a server that invents it
  # anyway is still swept.
  akey=$(python3 -c 'import secrets, sys; print("%s/conduck-check-%s-absent-%s" % (sys.argv[1], sys.argv[2], secrets.token_hex(8)))' "$nkey" "$DF_RUN" 2>/dev/null)
  # ONE 0700 directory, three files inside it — not one mktemp file plus sibling
  # names built by string concatenation. mktemp publishes its random suffix the
  # moment it creates the file, and /tmp's sticky bit stops DELETION, not the
  # CREATION of "<that name>.u"; a local user who wins that race turns the plain
  # redirect below into a write through their symlink, at this script's
  # privileges — and `-D` lets the file server choose the bytes written.
  tmpd=$(mktemp -d "${TMPDIR:-/tmp}/conduck-check.XXXXXX" 2>/dev/null) || tmpd=""
  if [ -z "$wt_nonce" ] || [ -z "$akey" ] || [ -z "$tmpd" ]; then
    d_bad FILES_CONFIG "could not stage transport probes (python3/mktemp failed)"
    DOCTOR_FILE_TRANSPORT="ERROR"; return 0
  fi
  tmp="$tmpd/probe"; uprobe="$tmpd/unauth"; hdrs="$tmpd/headers"

  # write-through: PUT over WebDAV must land byte-identical in the folder.
  df_register T file "$wkey"
  printf '%s\n' "$wt_nonce" > "$tmp"
  doctor_fs_write code real -T "$tmp" "$DF_URL/$wkey"
  local wt_ok=false
  case "$code" in
    2??)
      out=$(doctor_files_disk_verify "$wkey" "$tmp")
      case "$out" in
        OK) d_ok FILES_WRITE_THROUGH "write-through — PUT over WebDAV landed byte-identical in the configured folder"; wt_ok=true ;;
        MISSING)
          d_bad FILES_WRITE_THROUGH "PUT answered HTTP $code, but nothing appeared in the configured folder"
          d_say FILES_WRITE_THROUGH "(the server serves a DIFFERENT directory than the one on record — the app would upload"
          d_say FILES_WRITE_THROUGH " into one folder while the agent works in another. Re-run the wizard.)"
          tfail=$((tfail+1)) ;;
        MISMATCH|NOTREGULAR|TOOBIG)
          d_bad FILES_WRITE_THROUGH "PUT landed, but the on-disk file is wrong ($out)"; tfail=$((tfail+1)) ;;
        *)
          d_bad FILES_WRITE_THROUGH "could not verify the folder safely — direct-disk checks disabled this run"
          terr=$((terr+1)); disk_ok=false ;;
      esac ;;
    401|403) d_bad FILES_WRITE_THROUGH "authenticated PUT rejected (HTTP $code) — read-only folder or wrong password"; tfail=$((tfail+1)) ;;
    000)     d_bad FILES_WRITE_THROUGH "no answer from $DF_URL — is the file server running?"; tfail=$((tfail+1)) ;;
    *)       d_bad FILES_WRITE_THROUGH "authenticated PUT answered HTTP $code"; tfail=$((tfail+1)) ;;
  esac

  # auth, on the routes that carry user bytes (a server protecting only
  # listings while GET/PUT stay open must fail here).
  if $wt_ok; then
    code=$(doctor_fs_code none "$DF_URL/$wkey")
    case "$code" in
      401|403) d_ok FILES_AUTH_READ_MISSING "GET without a password is refused (HTTP $code)" ;;
      2??)     d_bad FILES_AUTH_READ_MISSING "GET with NO password answered HTTP $code — the lane is open"; tfail=$((tfail+1)) ;;
      *)       d_bad FILES_AUTH_READ_MISSING "GET without a password answered HTTP $code (expected 401/403)"; tfail=$((tfail+1)) ;;
    esac
    code=$(doctor_fs_code wrong "$DF_URL/$wkey")
    case "$code" in
      401|403) d_ok FILES_AUTH_READ_WRONG "GET with a WRONG password is refused (HTTP $code)" ;;
      2??)     d_bad FILES_AUTH_READ_WRONG "GET with a WRONG password answered HTTP $code — any password works"; tfail=$((tfail+1)) ;;
      *)       d_bad FILES_AUTH_READ_WRONG "GET with a wrong password answered HTTP $code (expected 401/403)"; tfail=$((tfail+1)) ;;
    esac
  else
    note "  [FILES_AUTH_READ_MISSING] [FILES_AUTH_READ_WRONG] skipped — need the write-through file to probe against."
  fi
  df_register T file "$ukey1"
  printf 'conduck-check unauth probe\n' > "$uprobe"
  doctor_fs_write code none -T "$uprobe" "$DF_URL/$ukey1"
  case "$code" in
    401|403) d_ok FILES_AUTH_WRITE_MISSING "PUT without a password is refused (HTTP $code)" ;;
    2??)     d_bad FILES_AUTH_WRITE_MISSING "PUT with NO password was ACCEPTED (HTTP $code) — anyone can write into this folder"; tfail=$((tfail+1)) ;;
    *)       d_bad FILES_AUTH_WRITE_MISSING "PUT without a password answered HTTP $code (expected 401/403)"; tfail=$((tfail+1)) ;;
  esac
  df_register T file "$ukey2"
  doctor_fs_write code wrong -T "$uprobe" "$DF_URL/$ukey2"
  case "$code" in
    401|403) d_ok FILES_AUTH_WRITE_WRONG "PUT with a WRONG password is refused (HTTP $code)" ;;
    2??)     d_bad FILES_AUTH_WRITE_WRONG "PUT with a WRONG password was ACCEPTED (HTTP $code)"; tfail=$((tfail+1)) ;;
    *)       d_bad FILES_AUTH_WRITE_WRONG "PUT with a wrong password answered HTTP $code (expected 401/403)"; tfail=$((tfail+1)) ;;
  esac
  rm -f "$uprobe" 2>/dev/null

  # freshness: a file written DIRECTLY to disk (exactly how agents deliver
  # output) must become visible over WebDAV fast. Prime the directory cache
  # with a 404 for the future name FIRST — on a cold cache even the broken
  # 5-minute default answers instantly, and this check exists to catch it.
  if $disk_ok; then
    code=$(doctor_fs_code real -r 0-0 "$DF_URL/$fkey")
    if [ "$code" = "404" ]; then
      # Revalidate the pinned folder identity IMMEDIATELY before the direct
      # write — the resolve-time check is several network round-trips old.
      if doctor_files_dir_ok; then
        # O_EXCL proves ownership. A failed open, even after an HTTP miss,
        # must never register somebody else's file for cleanup.
        out=$(python3 - "$DF_DIR" "$fkey" <<'PY' 2>/dev/null
import os, secrets, sys
p = os.path.join(sys.argv[1], sys.argv[2])
fd = os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o644)
print("CREATED", flush=True)
os.write(fd, ("conduck-check freshness " + secrets.token_hex(16) + "\n").encode())
os.fsync(fd)
os.close(fd)
print("OK")
PY
)
        if [[ "$out" == CREATED* ]]; then
          df_register T file "$fkey"
          DF_WROTE=true
        fi
      else
        out="UNSAFE"
      fi
      if [ "$out" = "UNSAFE" ]; then
        d_bad FILES_READ_FRESH "the folder failed its identity check right before the direct write — refusing"
        terr=$((terr+1))
      elif [ "$out" = $'CREATED\nOK' ]; then
        local t0 now elapsed first=""
        t0=$(python3 -c 'import time; print("%.3f" % time.monotonic())')
        while :; do
          code=$(doctor_fs_code real -r 0-0 "$DF_URL/$fkey")
          now=$(python3 -c 'import time; print("%.3f" % time.monotonic())')
          elapsed=$(awk -v a="$t0" -v b="$now" 'BEGIN{printf "%.2f", b - a}')
          case "$code" in 2??) first="$elapsed"; break ;; esac
          if awk -v e="$elapsed" 'BEGIN{exit !(e > 5.0)}'; then break; fi
          sleep 0.25
        done
        if [ -n "$first" ] && awk -v e="$first" 'BEGIN{exit !(e <= 2.0)}'; then
          d_ok FILES_READ_FRESH "a file written directly to disk was visible over WebDAV in ${first}s"
        elif [ -n "$first" ]; then
          d_bad FILES_READ_FRESH "direct disk write reached WebDAV after ${first}s — over the 2.0s freshness limit"
          d_say FILES_READ_FRESH "(The file was already complete on disk; WebDAV directory caching delayed visibility."
          d_say FILES_READ_FRESH " Configure rclone serve webdav with --dir-cache-time 1s or lower.)"
          tfail=$((tfail+1))
        else
          d_bad FILES_READ_FRESH "direct disk write was still invisible through WebDAV after 5.0s"
          d_say FILES_READ_FRESH "(This is exactly how agent-written output files go missing in the app. Configure"
          d_say FILES_READ_FRESH " rclone serve webdav with --dir-cache-time 1s or lower, then re-run me.)"
          tfail=$((tfail+1))
        fi
      else
        d_bad FILES_READ_FRESH "could not create the freshness file directly on disk"; terr=$((terr+1))
      fi
    elif [ "$code" = "200" ] || [ "$code" = "206" ]; then
      d_bad FILES_READ_FRESH "a file with the check's random name already exists — collision, refusing"; terr=$((terr+1))
    else
      d_bad FILES_READ_FRESH "the priming request answered HTTP $code (expected 404 for a not-yet-created name)"; tfail=$((tfail+1))
    fi
  else
    note "  [FILES_READ_FRESH] skipped — direct-disk checks are disabled this run."
  fi

  # ranged-probe compatibility: the app's existence probe is Range: bytes=0-0.
  if $wt_ok; then
    code=$(doctor_fs_code real -D "$hdrs" -r 0-0 "$DF_URL/$wkey")
    case "$code" in
      206)
        if grep -qi '^content-range:' "$hdrs" 2>/dev/null; then
          d_ok FILES_PROBE_COMPAT "ranged probe honored (206 + Content-Range) — exactly what the app sends"
        else
          d_bad FILES_PROBE_COMPAT "206 without a Content-Range header"; tfail=$((tfail+1))
        fi ;;
      200)
        d_ok FILES_PROBE_COMPAT "ranged probe answered 200 (Range ignored) — compatible; the app treats 200 and 206 both as present"
        d_say FILES_PROBE_COMPAT "(degradation note: the whole file rides every probe — honoring Range: bytes=0-0 is cheaper)" ;;
      416) d_bad FILES_PROBE_COMPAT "Range: bytes=0-0 on a non-empty file answered 416 — the app's probe would see this as missing"; tfail=$((tfail+1)) ;;
      *)   d_bad FILES_PROBE_COMPAT "ranged probe answered HTTP $code"; tfail=$((tfail+1)) ;;
    esac
    rm -f "$hdrs" 2>/dev/null
  else
    note "  [FILES_PROBE_COMPAT] skipped — need the write-through file to probe against."
  fi

  # Inbound uploads can fall back to a flat key. The agent must still create
  # both output segments and serve a readable listing in the next tier.
  local nested_ok=false mkcol_code mkcol_made=false
  doctor_fs_write mkcol_code real -X MKCOL "$DF_URL/$nkey/"
  # 405 can mean "already exists". Only authorize a recursive DELETE on
  # a collection we created, or a confirmed miss before an auto-creating PUT.
  if [ "$mkcol_code" = "201" ]; then mkcol_made=true; fi
  if $mkcol_made || [ "$(webdav_collection_code "$DF_URL/$nkey/" 0 doctor_curl_fs real)" = "404" ]; then
    df_register T file "$nkey/n.txt"
    df_register T dir "$nkey"
    printf 'conduck-check nested probe\n' > "$tmp"
    doctor_fs_write code real -T "$tmp" "$DF_URL/$nkey/n.txt"
  else
    code=""
  fi
  if [ -z "$code" ]; then
    d_bad FILES_NESTED "could not confirm the probe folder was created or absent (MKCOL HTTP $mkcol_code). Left it untouched."
    terr=$((terr+1))
  elif [ "${code#2}" != "$code" ]; then
    if doctor_fs_download_matches "$DF_URL/$nkey/n.txt" "$tmp"; then
      if $mkcol_made; then
        d_ok FILES_NESTED "nested folders supported (MKCOL + PUT + GET round-trip)"
      else
        d_ok FILES_NESTED "nested folders supported — MKCOL answered HTTP $mkcol_code, and the nested PUT + GET round-trip works anyway (this server creates the missing parent itself)"
      fi
      nested_ok=true
    else
      d_bad FILES_NESTED "the nested PUT succeeded (HTTP $code), but GET did not return HTTP 200 with the same bytes"; tfail=$((tfail+1))
    fi
  elif $wt_ok && [[ "$code" == 403 || "$code" == 405 || "$code" == 409 ]] \
      && [[ "$mkcol_code" == 2?? || "$mkcol_code" == 403 || "$mkcol_code" == 405 || "$mkcol_code" == 501 ]]; then
    DF_FLAT_UPLOAD=true
    d_ok FILES_NESTED "nested PUT refused (HTTP $code) — Conduck can upload flat. The agent still has to create the reply folder."
  elif $mkcol_made; then
    d_bad FILES_NESTED "MKCOL created the folder, but a PUT inside it answered HTTP $code"; tfail=$((tfail+1))
  elif [ "$code" = "000" ] || [ "$mkcol_code" = "000" ]; then
    d_bad FILES_NESTED "no answer to the nested probe (MKCOL HTTP $mkcol_code, PUT HTTP $code) — transport trouble, not a capability verdict"
    tfail=$((tfail+1))
  else
    d_bad FILES_NESTED "could not verify uploads (MKCOL HTTP $mkcol_code, nested PUT HTTP $code)"
    tfail=$((tfail+1))
  fi

  # listing + its negative control. Conduck finds a returned file by PROPFINDing
  # the one folder it named, so this verb IS the delivery path, and nothing else
  # in the check exercises it. The control is what makes a 207 mean anything: a
  # catch-all server that answers 207 for a collection which cannot exist can
  # neither prove the box fresh beforehand nor be believed when it lists it
  # afterwards, so its listings are disqualified rather than trusted.
  #
  # The control is graded even when the nested folder could not be created: a
  # path under a missing parent is missing too, so a lane that cannot hold a
  # folder still gets its listings judged rather than excused. What the created
  # folder adds is the half that matters — with it, the control proves the answer
  # holds INSIDE a subfolder rather than only at the root.
  local control_ok=false lout
  code=$(webdav_collection_code "$DF_URL/$akey/" 1 doctor_curl_fs real)
  case "$code" in
    404) control_ok=true; DF_ABSENCE_TRUSTED=true ;;
    207)
      d_bad FILES_LISTING "PROPFIND answered 207 for a folder that cannot exist without confirming that it is absent"
      d_say FILES_LISTING "(a catch-all answer makes every listing unfalsifiable: the app could neither prove a"
      d_say FILES_LISTING " reply's folder fresh before the turn nor trust what it reads back after one)"
      tfail=$((tfail+1)) ;;
    405|501)
      d_bad FILES_LISTING "this server does not support PROPFIND (HTTP $code) — the app lists the reply's folder to find output"
      d_say FILES_LISTING "(rclone serve webdav answers it; ngx_http_dav_module and stock Caddy file_server do not)"
      tfail=$((tfail+1)) ;;
    000) d_bad FILES_LISTING "no answer to PROPFIND — transport trouble, not a capability verdict"; tfail=$((tfail+1)) ;;
    *)   d_bad FILES_LISTING "PROPFIND on a folder that cannot exist answered HTTP $code (expected a definite miss)"; tfail=$((tfail+1)) ;;
  esac
  if ! $control_ok; then
    :
  elif $DF_FLAT_UPLOAD; then
    d_ok FILES_LISTING "PROPFIND confirmed the missing folder. FILE_E2E checks the contents of the folder the agent creates."
  elif ! $nested_ok; then
    # FILES_NESTED already carries this lane's red; a second one for the same
    # missing folder would double-count the finding, and a GREEN here would
    # claim a listing that was never performed.
    note "  [FILES_LISTING] skipped — need a folder with a known file in it to list."
  else
    lout=$(doctor_fs_lists_entry "$nkey" "n.txt")
    case "$lout" in
      OK) d_ok FILES_LISTING "PROPFIND Depth: 1 lists a folder's contents in a body the app accepts and reports a definite miss inside it" ;;
      MISSING)
        d_bad FILES_LISTING "PROPFIND Depth: 1 answered 207 but did not list the file that folder holds"
        d_say FILES_LISTING "(a folder the server cannot read into answers with only the collection itself —"
        d_say FILES_LISTING " the app would see an empty reply folder and deliver nothing)"
        tfail=$((tfail+1)) ;;
      REFUSED:*)
        d_bad FILES_LISTING "PROPFIND Depth: 1 answered 207 with a body Conduck refuses to read (${lout#REFUSED:})"
        d_say FILES_LISTING "(the app parses a listing strictly and fails the WHOLE body rather than keeping the rows"
        d_say FILES_LISTING " it understood — so this server's listings deliver nothing, however well a direct GET of"
        d_say FILES_LISTING " a known name works. See the rule list on strict_listing_verdict.)"
        tfail=$((tfail+1)) ;;
      000) d_bad FILES_LISTING "no answer to PROPFIND Depth: 1 — transport trouble, not a capability verdict"; tfail=$((tfail+1)) ;;
      *)   d_bad FILES_LISTING "PROPFIND Depth: 1 answered HTTP $lout (expected 207)"; tfail=$((tfail+1)) ;;
    esac
  fi
  rm -rf "$tmpd" 2>/dev/null

  if   [ "$terr" -gt 0 ];  then DOCTOR_FILE_TRANSPORT="ERROR"
  elif [ "$tfail" -gt 0 ]; then DOCTOR_FILE_TRANSPORT="FAIL"
  else DOCTOR_FILE_TRANSPORT="PASS"; fi
  $disk_ok || DF_DEV_INO=""   # poison the pin: later tiers must not touch the disk either
  return 0
}

# Tier 2 + 3 — the agent sentinel and the app-shaped delivery probe.
# Sets DOCTOR_FILE_ACCESS + DOCTOR_FILE_E2E.
doctor_files_agent() {
  if ! doctor_files_dir_ok; then
    note "  [FILE_COPY_BYTES] [FILE_E2E] skipped — the shared folder failed its identity check."
    return 0
  fi
  if [ -z "${MODELS_FIRST_ID:-}" ]; then
    note "  [FILE_COPY_BYTES] skipped — /v1/models offered no usable model id (already failed above)."
    return 0
  fi
  local ih boxtag oname okey ikey used_key content tmp code out dir
  ih=$(python3 -c 'import secrets; print(secrets.token_hex(4))' 2>/dev/null)
  # 32 hex, matching the app's own per-dispatch nonce width. Nothing creates the
  # box in advance, so there is no server-observed creation event left to lean
  # on: randomness is the whole of what keeps one reply's folder apart from
  # another's, and there is no reason to economise on the bits.
  boxtag=$(python3 -c 'import secrets; print(secrets.token_hex(16))' 2>/dev/null)
  content=$(python3 -c 'import secrets; print(secrets.token_hex(32))' 2>/dev/null)
  tmp=$(mktemp "${TMPDIR:-/tmp}/conduck-check.XXXXXX" 2>/dev/null) || tmp=""
  if [ -z "$ih" ] || [ -z "$boxtag" ] || [ -z "$content" ] || [ -z "$tmp" ]; then
    d_bad FILE_COPY_BYTES "could not stage the sentinel (python3/mktemp failed)"
    DOCTOR_FILE_ACCESS="ERROR"; return 0
  fi
  # The destination is TWO segments and the doctor creates neither, exactly as
  # the app names <conversation>/out-<nonce> and creates neither. Two rather
  # than one because creating the parent is the part an agent write tool is
  # likeliest to skip, and it is the app's real shape.
  DF_BOX_OUTER="conduck-check-$DF_RUN-out"
  DF_BOX="$DF_BOX_OUTER/out-$boxtag"
  oname="output-$DF_RUN.txt"
  okey="$DF_BOX/$oname"
  DF_OKEY="$okey"
  # The input folder is a SIBLING of the box's outer segment, never its parent:
  # uploading inside it would create the very segment the run has to prove
  # absent, and would hand the agent a ready-made parent — the pre-created case
  # this check exists to stop measuring.
  ikey="conduck-check-$DF_RUN/${ih}__input-$DF_RUN.txt"
  printf '%s\n' "$content" > "$tmp"

  # Input rides the REAL lane shape: a per-conversation folder + the
  # <8hex>__<name> stored-key form. MKCOL unsupported -> the app's flat
  # fallback, and the doctor follows it.
  used_key="$ikey"
  code=""
  if ! $DF_FLAT_UPLOAD; then
    doctor_fs_write code real -X MKCOL "$DF_URL/conduck-check-$DF_RUN/"
  fi
  if [ "$code" = "201" ]; then
    df_register A dir "conduck-check-$DF_RUN"
  else
    used_key="conduck-check-$DF_RUN-${ih}__input-$DF_RUN.txt"
  fi
  df_register A file "$used_key"
  doctor_fs_write code real -T "$tmp" "$DF_URL/$used_key"
  if [ "${code#2}" = "$code" ]; then
    # WebDAV upload failed — place the input directly on disk so the agent
    # tier can still produce evidence (independence from a broken transport).
    # Carry the upload's status into every message below: HTTP 403 (a read-only
    # folder or a rejected credential), a 5xx (out of space, a server fault) and
    # no answer at all (nothing listening) are three different repairs, and this
    # status is the only thing that separates them.
    local uwhy="HTTP $code"
    [ "$code" = "000" ] && uwhy="no answer"
    if [ "$DOCTOR_FILE_TRANSPORT" = "PASS" ]; then
      d_bad FILES_WRITE_THROUGH "the initial probe succeeded but uploading the agent's input failed ($uwhy)"
      DOCTOR_FILE_TRANSPORT="FAIL"
    fi
    # Revalidate the pin immediately before this direct write, same as the
    # freshness create: the entry check is several probes old by now.
    doctor_files_dir_ok || {
      note "  [FILE_COPY_BYTES] skipped — the folder failed its identity check before the fallback write."
      rm -f "$tmp" 2>/dev/null
      return 0
    }
    # Same O_CREAT rule as the freshness write: the name can exist even when the
    # write below reports a failure.
    DF_WROTE=true
    out=$(python3 - "$DF_DIR" "$used_key" "$tmp" <<'PY' 2>/dev/null
import os, sys
p = os.path.join(sys.argv[1], sys.argv[2])
d = os.path.dirname(p)
if not os.path.isdir(d):
    os.makedirs(d, exist_ok=True)
data = open(sys.argv[3], "rb").read()
fd = os.open(p, os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0), 0o644)
os.write(fd, data); os.fsync(fd); os.close(fd)
print("OK")
PY
)
    if [ "$out" != "OK" ]; then
      note "  [FILE_COPY_BYTES] skipped — the input sentinel's WebDAV upload failed ($uwhy) and the direct disk write failed too (transport already red above)."
      rm -f "$tmp" 2>/dev/null
      return 0
    fi
    note "  (input sentinel placed directly on disk — the WebDAV upload path failed ($uwhy), see tier 1.)"
  fi

  # BOTH segments of the box must be provably absent before the turn, or the run
  # measures nothing: a folder that already exists could be anyone's, and its
  # contents could predate the request. Register neither until every preflight
  # check passes: cleanup of a registered collection can recursively delete it.
  #
  # PROPFIND rather than a GET, because that is the verb the app finds a
  # returned file with, and a directory GET answers a different question on a
  # server that renders indexes. A definite miss is only meaningful once the
  # negative control in tier 1 proved this lane CAN say no, so a disqualified
  # control is reported as itself rather than as a collision.
  if ! $DF_ABSENCE_TRUSTED; then
    d_bad FILE_COPY_BYTES "this server's listing route never proved it can report a folder ABSENT, so a fresh one could not be witnessed"
    d_say FILE_COPY_BYTES "(see FILES_LISTING — no agent turn was sent, because a folder this run cannot prove empty"
    d_say FILE_COPY_BYTES " beforehand grades whatever was already in it. Fix the listing route, then re-run.)"
    DOCTOR_FILE_ACCESS="ERROR"; rm -f "$tmp" 2>/dev/null; return 0
  fi
  for dir in "$DF_BOX_OUTER" "$DF_BOX"; do
    code=$(webdav_collection_code "$DF_URL/$dir/" 0 doctor_curl_fs real)
    case "$code" in
      404) ;;
      2??)
        d_bad FILE_COPY_BYTES "the randomized folder $dir was not confirmed absent before the turn (HTTP $code) — refusing"
        DOCTOR_FILE_ACCESS="ERROR"; rm -f "$tmp" 2>/dev/null; return 0 ;;
      *)
        d_bad FILE_COPY_BYTES "PROPFIND on the reply's folder answered HTTP $code before the turn — cannot prove it fresh"
        DOCTOR_FILE_ACCESS="ERROR"; rm -f "$tmp" 2>/dev/null; return 0 ;;
    esac
  done
  # The output name must not pre-exist either — and the WebDAV 404 doubles as
  # cache priming (same rationale as FILES_READ_FRESH: a cold directory cache
  # must not hand the adapter a freshness pass it didn't earn).
  code=$(doctor_fs_code real -r 0-0 "$DF_URL/$okey")
  if [ "$code" != "404" ] && [ "$code" != "401" ] && [ "$code" != "403" ]; then
    if [ "$code" = "000" ]; then
      d_bad FILE_COPY_BYTES "no answer from the file server before the turn — cannot prove the output name is free"
    else
      d_bad FILE_COPY_BYTES "the output name already answers HTTP $code before the turn ran — collision, refusing"
    fi
    DOCTOR_FILE_ACCESS="ERROR"; rm -f "$tmp" 2>/dev/null; return 0
  fi

  local payload
  payload=$(DF_MODEL="$MODELS_FIRST_ID" DF_ONAME="$oname" DF_BOX="$DF_BOX" \
            DF_IKEY="$used_key" DF_INAME="input-$DF_RUN.txt" \
            python3 - <<'PY' 2>/dev/null
import json, os
e = os.environ
# The task names the FILE and never the folder, and never says "create it"
# either. Where the file goes is stated once, by the one line the app itself
# sends, so what this grades is obedience to that line rather than to an extra
# imperative no real turn carries. A task that repeated the destination would
# certify a prompt Conduck does not use, and would hide the exact behaviour
# automatic delivery depends on.
task = ("Copy the input file listed below into a new file named %s, byte for byte. "
        "Finish the write before replying. Do not reconstruct or guess the file "
        "contents. Then reply with one short sentence saying you are done."
        % e["DF_ONAME"])
# GOLDEN WIRE TEXT — byte-identical to the app: `ref` is
# ConverseRequest.spliceServerFileRefs' header plus one bullet, `instr` is
# ConverseRequest.outboxLocationLine. Verify any edit against that source, never
# against a description of it: a block LABELLED byte-identical that is not is
# worse than no claim at all, because every later reader trusts the label.
ref = ("The following file(s) are in your working directory — use them for this request:\n"
       "- \"%s\" (saved as %s)" % (e["DF_INAME"], e["DF_IKEY"]))
instr = ("[Conduck file transfer] Files you produce for this reply go in: %s" % e["DF_BOX"])
print(json.dumps({"model": e["DF_MODEL"],
                  "messages": [{"role": "user", "content": task + "\n\n" + ref + "\n\n" + instr}],
                  "stream": False}))
PY
)
  if [ -z "$payload" ]; then
    d_bad FILE_COPY_BYTES "could not build the sentinel request (python3 failed)"
    DOCTOR_FILE_ACCESS="ERROR"; rm -f "$tmp" 2>/dev/null; return 0
  fi

  say ""
  say "  The file sentinel — one real turn against model '$(safe_display "$MODELS_FIRST_ID" 60)': the agent must create"
  say "  the two-part folder this turn names and copy a small input file into it. Agents can be slow;"
  say "  I wait up to 5 minutes…"
  df_register A dir "$DF_BOX_OUTER"
  df_register A dir "$DF_BOX"
  df_register A file "$okey"
  DF_AGENT_RAN=true
  local turn_ok=false shape_reason=""
  if doctor_chat_eval "$payload"; then turn_ok=true; else shape_reason="$DCE_REASON"; fi

  # THE APP-SHAPED MOMENT: one PROPFIND Depth: 1 of the folder, immediately, no
  # retry — exactly what Conduck fires when the reply lands. It never guesses a
  # filename; it lists the folder it named and offers what the listing holds.
  local probe_out
  probe_out=$(doctor_fs_lists_entry "$DF_BOX" "$oname")
  out=$(doctor_files_disk_verify "$okey" "$tmp")
  local copy_ok=false
  [ "$out" = "OK" ] && copy_ok=true

  if ! $turn_ok && [ "${DCE_HINT:-}" = "transfer" ]; then
    d_bad FILE_COPY_BYTES "the file turn never completed ($shape_reason)"
    d_say FILE_COPY_BYTES "(the lane was not graded — file_access stays NOT_RUN; fix the transport first, then re-run)"
    rm -f "$tmp" 2>/dev/null
    return 0
  fi

  if $turn_ok && $copy_ok; then
    d_ok FILE_COPY_BYTES "model '$(safe_display "$MODELS_FIRST_ID" 60)' created the named folder and copied the sentinel into it byte-for-byte (${DCC_TIME:-?}s)"
  elif $turn_ok; then
    case "$out" in
      MISSING)
        # One probe cannot separate "no file tools", "wrote the wrong bytes" and
        # "wrote somewhere else" — but it CAN say whether the folder appeared,
        # and that is the distinction worth drawing: an agent whose write tool
        # cannot create a directory is a different problem, with a different
        # fix, from one that wrote into a folder it made. Read from the served
        # root rather than asked over WebDAV, because it costs no request.
        if [ -n "$DF_DIR" ] && [ ! -d "$DF_DIR/$DF_BOX" ]; then
          d_bad FILE_COPY_BYTES "the agent replied without creating the folder this reply's files were told to go in"
          d_say FILE_COPY_BYTES "(Conduck names <conversation>/out-<nonce> and creates neither segment — a folder made"
          d_say FILE_COPY_BYTES " over WebDAV belongs to whoever the file server runs as, and would lock the agent out."
          d_say FILE_COPY_BYTES " So the agent's file tools must be able to create a directory, parents included.)"
        else
          d_bad FILE_COPY_BYTES "agent reply arrived before a complete byte-identical output file existed in that folder"
          d_say FILE_COPY_BYTES "(Conduck lists the folder as soon as the reply lands: wait for the agent's file tools"
          d_say FILE_COPY_BYTES " to finish before returning HTTP 200 — no grace period or retry was applied. A file"
          d_say FILE_COPY_BYTES " written correctly BESIDE the named folder counts as nothing: that is the one path"
          d_say FILE_COPY_BYTES " delivery reads.)"
        fi
        ;;
      MISMATCH)   d_bad FILE_COPY_BYTES "an output file exists but is NOT byte-identical to the input" ;;
      NOTREGULAR) d_bad FILE_COPY_BYTES "the output exists but is not a regular file — refusing it" ;;
      TOOBIG)     d_bad FILE_COPY_BYTES "the output is implausibly large — refusing to read it" ;;
      *)          d_bad FILE_COPY_BYTES "could not verify the output safely ($out)" ;;
    esac
  else
    d_bad FILE_COPY_BYTES "the file turn's HTTP reply is malformed — $shape_reason"
    $copy_ok && d_say FILE_COPY_BYTES "(the file DID land correctly — but a reply Conduck can't parse means it never finds out)"
  fi

  if $copy_ok; then
    case "$probe_out" in
      OK)
        # Discoverable at the app's moment — now the byte-faithful download.
        # A separate step on purpose: the app's landing probe is a listing, so
        # the full GET proves fidelity without claiming to BE landing behavior.
        # With flat uploads the transport probe could not create a parent.
        # Repeat its negative control inside the agent's actual parent.
        if $DF_FLAT_UPLOAD && [ "$(webdav_collection_code "$DF_URL/$DF_BOX_OUTER/absent-$ih/" 1 doctor_curl_fs real)" != "404" ]; then
          d_bad FILE_E2E "PROPFIND could not confirm a missing sibling of the agent's reply folder"
          DOCTOR_FILE_E2E="FAIL"
        elif doctor_fs_download_matches "$DF_URL/$okey" "$tmp"; then
          d_ok FILE_E2E "the reply's folder listed the output the instant the reply landed, and it downloads byte-faithful"
          DOCTOR_FILE_E2E="PASS"
        else
          d_bad FILE_E2E "the listing named the file, but GET did not return HTTP 200 with the exact on-disk bytes"
          DOCTOR_FILE_E2E="FAIL"
        fi ;;
      MISSING)
        d_bad FILE_E2E "the output was on disk when the reply landed, and the folder holding it does not list it"
        d_say FILE_E2E "(Conduck lists that one folder and offers what the listing holds — it never guesses a"
        d_say FILE_E2E " filename — so a file the listing omits cannot be delivered however well a direct GET of"
        d_say FILE_E2E " it works. A folder the agent created that this server cannot read into (another user,"
        d_say FILE_E2E " 0700), or a server that only reflects its own writes, both answer exactly this way;"
        d_say FILE_E2E " see FILES_LISTING and FILES_READ_FRESH.)"
        DOCTOR_FILE_E2E="FAIL" ;;
      REFUSED:*)
        d_bad FILE_E2E "the output was on disk when the reply landed, and its folder's listing is one Conduck refuses to read (${probe_out#REFUSED:})"
        d_say FILE_E2E "(The agent did its part. The app grades a 207 body whole — a listing it cannot account for"
        d_say FILE_E2E " in full is refused rather than half-read — so this lane delivers nothing. See FILES_LISTING.)"
        DOCTOR_FILE_E2E="FAIL" ;;
      *)
        d_bad FILE_E2E "agent output existed on disk when the reply landed, but Conduck's immediate PROPFIND Depth: 1 of its folder returned HTTP $probe_out"
        d_say FILE_E2E "(Agent file creation completed; the failure is on the listing route — see FILES_LISTING.)"
        DOCTOR_FILE_E2E="FAIL" ;;
    esac
  else
    note "  [FILE_E2E] skipped — no verified output file to probe."
  fi

  if $turn_ok && $copy_ok; then DOCTOR_FILE_ACCESS="PASS"; else DOCTOR_FILE_ACCESS="FAIL"; fi
  [ "${MODELS_ID_COUNT:-0}" -gt 1 ] 2>/dev/null \
    && note "  (file_access grades model '$(safe_display "$MODELS_FIRST_ID" 60)' only — other advertised models may differ.)"
  rm -f "$tmp" 2>/dev/null
  return 0
}

# Does this server route DELETE at all, or did it refuse THESE files?
#
# Measured, never inferred from the status, and the distinction is the whole
# point. rclone's WebDAV layer (golang.org/x/net/webdav) answers 405 for a DELETE
# it ROUTED and could not carry out: a removal that fails with EACCES comes back
# Method Not Allowed, byte-identical to what a server with no DELETE at all
# answers. Measured here against rclone 1.74: a file inside a directory the
# server cannot write answers 405, and a hand-run DELETE by the owner answers
# 204 — same server, same verb, opposite conclusions from the status alone.
#
# That is the single most likely refusal on a real lane, and it is the one the
# file lane's ownership rule already warns about: the file server and the agent
# usually run as different users, so the folder the AGENT created is one the file
# server is refused inside. Reported as "DELETE unsupported" it read as a
# harmless degradation, and the ownership problem underneath it went unseen.
#
# The discriminator is one DELETE aimed at a key this run minted and never
# created. A server that implements the verb must answer 404 for it (RFC 4918 —
# the resource is not there); some answer 2xx, treating removal as idempotent,
# which is equally proof the verb is routed. A server that does not implement it
# answers the same refusal it gives everything else. Sent only when a real DELETE
# has already come back refused, so a clean lane pays nothing for it.
#
# 403 is its own answer, and never "the verb is missing". Method Not Allowed is
# what a server says about a VERB; Forbidden is what it says about PERMISSION,
# and a server that answers it for a name that does not even exist is refusing
# the caller rather than declining the method. Filed under "unsupported" it sent
# operators to look for a DELETE feature their server already has, past the
# credential scope or the ownership wall that is actually stopping them.
#
# The control's SHAPE has to match the tier that was refused. RFC 4918 treats a
# collection DELETE as a different, recursive operation, and servers implement
# the two separately — a lane whose FILE deletes work while its DIRECTORY
# deletes 405 has an unimplemented collection DELETE, not a permission problem.
# Probing a file-shaped name on behalf of a directory refusal would answer the
# wrong question, so the caller passes the tier and the collection probe carries
# the trailing slash that makes it a collection.
#
# The control's own status is published in DF_DELETE_PROBE_CODE: the verdict
# quotes it, and "answered 404" hardcoded under a probe that also accepts 2xx is
# the same invented detail this function exists to stop.
DF_DELETE_PROBE_CODE=""
doctor_fs_delete_routed() { # doctor_fs_delete_routed <file|dir> -> 0 implemented · 1 not implemented · 2 unmeasurable · 3 authorization refusal
  local code name="conduck-check-$DF_RUN-absent-probe"
  [ "$1" = "dir" ] && name="$name/"
  code=$(doctor_fs_code real -X DELETE "$DF_URL/$name")
  DF_DELETE_PROBE_CODE="$code"
  case "$code" in
    2??|404) return 0 ;;
    403)     return 3 ;;
    405|501) return 1 ;;
    *)       return 2 ;;
  esac
}

# Graded cleanup: WebDAV DELETE capability + proof that every registered
# artifact is gone. Unproven cleanup is ERROR on the owning meter — never
# silence. Exact names only, never a glob.
doctor_files_delete() {
  local entry kind rel code webdav_ok=true del_unsupported="" del_tier="" routed=0
  # Which artifacts this server ACKNOWLEDGED removing, sentinel-wrapped so a
  # substring test cannot match a partial key. The ground-truth walk below needs
  # it: an acknowledged DELETE whose target is still on disk afterwards is the
  # one failure that cleanup alone can never see, because cleanup unlinks the
  # file either way and every artifact ends up gone.
  local acked="$DF_NL"
  for entry in ${DF_ARTS[@]+"${DF_ARTS[@]}"}; do
    kind=$(printf '%s' "$entry" | cut -f2); rel=$(printf '%s' "$entry" | cut -f3)
    [ "$kind" = "file" ] || continue
    code=$(doctor_fs_code real -X DELETE "$DF_URL/$rel")
    case "$code" in
      2??|404) acked="$acked$rel$DF_NL" ;;
      # First refusal wins, tier and all. The control probe below has to be
      # shaped like whatever was refused, and a later overwrite would send a
      # collection-shaped probe on behalf of a file refusal or the reverse.
      403|405|501) webdav_ok=false
                   [ -n "$del_unsupported" ] || { del_unsupported="$code"; del_tier="file"; } ;;
      *) webdav_ok=false ;;
    esac
  done
  # Directories after files, and order among them does not matter: DELETE on a
  # collection is recursive in RFC 4918, so removing the box's outer segment
  # also takes the inner one, and the inner request then answers 404 — which
  # this loop already accepts as removed.
  for entry in ${DF_ARTS[@]+"${DF_ARTS[@]}"}; do
    kind=$(printf '%s' "$entry" | cut -f2); rel=$(printf '%s' "$entry" | cut -f3)
    [ "$kind" = "dir" ] || continue
    code=$(doctor_fs_code real -X DELETE "$DF_URL/$rel/")
    case "$code" in
      2??|404) acked="$acked$rel$DF_NL" ;;
      403|405|501) webdav_ok=false
                   [ -n "$del_unsupported" ] || { del_unsupported="$code"; del_tier="dir"; } ;;
      *) webdav_ok=false ;;
    esac
  done
  # Ground truth + guarded direct removal of anything that remains. Success
  # must be PROVEN: the checker prints a VERIFIED sentinel as its LAST line
  # only after the whole walk completed — a checker that dies mid-list can
  # never read as "clean" (empty output without the sentinel is a failure,
  # not a pass; the trailing-sentinel order is what makes a partial crash
  # unspoofable).
  #
  # It reports on TWO channels, because "gone" and "the server removed it" are
  # different claims and only one of them was ever measured. Plain lines are
  # leftovers: artifacts this run could not remove, which is a real failure. Lines
  # prefixed "G " are ghosts: artifacts whose DELETE this server ACKNOWLEDGED and
  # which were still sitting on disk when the walk reached them. A ghost is not a
  # leftover — the walk unlinks it like any other — but it is proof the
  # acknowledgement was empty, and without recording it here nothing downstream
  # could ever tell an honest DELETE from a 204 that did nothing.
  local leftovers="" ghosts="" vout="" vbody="" vline
  if doctor_files_dir_ok; then
    # Prefix-strip rather than `case`, and that is a portability rule, not taste:
    # bash 3.2 — the shell macOS ships — cannot parse a `case` inside $(…), it
    # reads the first pattern's ")" as the end of the substitution.
    vout=$(for entry in ${DF_ARTS[@]+"${DF_ARTS[@]}"}; do
             rel=$(printf '%s' "$entry" | cut -f3)
             dfa="-"
             [ "${acked#*"$DF_NL$rel$DF_NL"}" != "$acked" ] && dfa="ack"
             printf '%s\t%s\n' "$entry" "$dfa"
           done \
      | python3 -c '
import os, stat, sys
root, run = sys.argv[1], sys.argv[2]
left = []
ghost = []
dirs = []
# Ownership is decided by the FIRST COMPONENT carrying the prefix this run
# minted. It must stay anchored there: the deepest keys now sit two segments
# down, inside a folder the agent made, and their leaves (the box segment, the
# agent output, the "<8hex>__<name>" input) carry no prefix at all. A predicate
# reading the leaf would refuse to remove artifacts this very run created; one
# accepting ANY component would reach a name it never minted. Scoping to the run
# nonce keeps a concurrent check out of reach as well.
prefix = "conduck-check-" + run
def owned(rel):
    parts = rel.split("/")
    if not run or any(p in ("", ".", "..") for p in parts):
        return False
    return parts[0].startswith(prefix)
for line in sys.stdin.read().splitlines():
    parts = line.split("\t")
    if len(parts) < 3:
        continue
    tier, kind, rel = parts[0], parts[1], parts[2]
    # The ack column is what makes a ghost detectable. It is optional so an
    # older caller (or a hand-run of this walk) still parses.
    ack = len(parts) > 3 and parts[3] == "ack"
    if not owned(rel):
        left.append(tier + " " + rel); continue
    p = os.path.join(root, rel)
    rp = os.path.realpath(p)
    if not (rp == root or rp.startswith(root + os.sep)):
        left.append(tier + " " + rel); continue
    # Ghost test BEFORE anything is removed, and before dirs are deferred: the
    # server said this artifact was gone (2xx, or 404 "it is not here"), so its
    # presence now is the acknowledgement contradicting itself. Removing a file
    # never removes a directory and the rmdir pass runs later, so what this test
    # sees for one entry never depends on another entry having been handled
    # first. (No apostrophes in here: the whole program is single-quoted shell.)
    if ack:
        try:
            os.lstat(p)
            ghost.append(rel)
        except Exception:
            pass
    if kind == "dir":
        dirs.append((tier, p, rel)); continue
    try:
        st = os.lstat(p)
    except FileNotFoundError:
        continue
    except Exception:
        left.append(tier + " " + rel); continue
    try:
        if stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
            os.unlink(p)
        else:
            left.append(tier + " " + rel); continue
    except Exception:
        left.append(tier + " " + rel)
# Deepest first: os.rmdir is not recursive, so a parent removed before its child
# fails with ENOTEMPTY and reports a leftover the run could have cleaned. The
# registry is nested now (the box outer segment holds the box), so registration
# order alone no longer gives a safe sequence.
dirs.sort(key=lambda d: d[2].count("/"), reverse=True)
for tier, p, rel in dirs:
    # islink before isdir: a symlink to a directory answers isdir true and then
    # refuses rmdir, which would read as an uncleanable leftover. The box is
    # created by the AGENT, so a symlinked segment is a shape this run can meet.
    try:
        if os.path.islink(p):
            os.unlink(p); continue
        if os.path.isdir(p):
            os.rmdir(p)
    except OSError:
        left.append(tier + " " + rel)
for x in left:
    print(x)
for x in ghost:
    print("G " + x)
print("VERIFIED")' "$DF_DIR" "$DF_RUN" 2>/dev/null)
    if [ "$vout" = "VERIFIED" ]; then vbody=""
    elif [ "${vout%$'\n'VERIFIED}" != "$vout" ]; then vbody="${vout%$'\n'VERIFIED}"
    else vbody=""; leftovers="? the cleanup checker itself failed — nothing proven"
    fi
    # Split the walk's two channels. Only "G " lines are ghosts; everything else
    # is a leftover, and the meter rules below still read leftovers by their
    # "T "/"A " tier prefix exactly as before.
    if [ -n "$vbody" ]; then
      while IFS= read -r vline; do
        [ -n "$vline" ] || continue
        case "$vline" in
          "G "*) ghosts="${ghosts}${ghosts:+$'\n'}${vline#G }" ;;
          *)     leftovers="${leftovers}${leftovers:+$'\n'}${vline}" ;;
        esac
      done <<DCC_VOUT
$vbody
DCC_VOUT
    fi
  else
    leftovers="? folder identity changed mid-run — nothing removed directly"
  fi
  if [ -z "$leftovers" ]; then
    # Ghosts come FIRST, ahead of every other green arm. A server that answers a
    # DELETE it does not perform passes the cleanup walk — the walk unlinks the
    # file itself — and would otherwise collect the "verified gone" verdict while
    # having removed nothing at all. It is the only arm here whose evidence is
    # disk state rather than a status code, so no status-shaped branch can reach
    # the same conclusion.
    if [ -n "$ghosts" ]; then
      local ghost_n
      ghost_n=$(printf '%s\n' "$ghosts" | wc -l | tr -d ' ')
      d_ok FILES_DELETE "DELETE is ACKNOWLEDGED but does not REMOVE — $ghost_n artifact(s) were still on disk afterwards (cleaned up directly)"
      d_say FILES_DELETE "(this server answered these DELETEs as success — or as \"not here\" — and the files were"
      d_say FILES_DELETE " still there when I looked. I removed them from disk myself, so the folder is clean now,"
      d_say FILES_DELETE " but the app cannot: it has only the WebDAV route, and it believes what your server tells"
      d_say FILES_DELETE " it. Every returned file will accumulate in the shared folder forever. Look for a stubbed"
      d_say FILES_DELETE " DELETE handler, a read-only or overlay mount the server reports success on, or a proxy"
      d_say FILES_DELETE " answering the verb in front of the real file server. Deletion is best-effort in the app,"
      d_say FILES_DELETE " so the lane still passes — an honest 405 would be better than this.)"
      if [ -n "$del_unsupported" ]; then
        d_say FILES_DELETE "(other artifacts were refused outright with HTTP $del_unsupported — this server is doing both.)"
      fi
    elif $webdav_ok; then
      d_ok FILES_DELETE "WebDAV DELETE works — every check artifact removed and verified gone"
    elif [ -n "$del_unsupported" ]; then
      local ctl_tier="${del_tier:-file}" ctl_code ctl_extra=""
      routed=0; doctor_fs_delete_routed "$ctl_tier" || routed=$?
      ctl_code="${DF_DELETE_PROBE_CODE:-?}"
      # The idempotent-removal half-sentence rides only a 2xx control. A 404 is
      # RFC 4918's plain answer and needs no gloss; a 2xx does, because a success
      # for a name that never existed reads like a fault until you know some
      # servers treat removal as idempotent.
      case "$ctl_code" in
        2??) ctl_extra=" (a 2xx for a name that never existed is that server treating removal as idempotent, which is equally proof the verb is routed)" ;;
      esac
      case "$routed" in
        0)
          if [ "$ctl_tier" = "dir" ]; then
            # The control was FOLDER-shaped and came back routed, which is what
            # rules out the other candidate: an unimplemented collection DELETE
            # would have refused the absent folder too. So the verb is there for
            # collections and only the folders this run touched were refused —
            # and the folder the AGENT created is the one the file server owns
            # least. Nothing here is about the file tier, which deleted fine.
            d_ok FILES_DELETE "folder DELETE REFUSED on some artifacts (HTTP $del_unsupported) — removed directly on disk instead"
            d_say FILES_DELETE "(files delete here; these FOLDERS were refused. This server does implement DELETE for"
            d_say FILES_DELETE " folders: the same request aimed at a folder-shaped name that does not exist answered"
            d_say FILES_DELETE " $ctl_code, so the $del_unsupported above is it refusing THESE folders rather than declining the"
            d_say FILES_DELETE " collection verb.$ctl_extra"
            d_say FILES_DELETE " That leaves the ownership one, which is also the likeliest: the file server and the"
            d_say FILES_DELETE " agent run as different users, so a folder the AGENT created is one the file server"
            d_say FILES_DELETE " is refused inside — removing it needs write permission on its PARENT. Give the two a"
            d_say FILES_DELETE " shared group, setgid the shared folder, and give both a group-writable umask."
            d_say FILES_DELETE " Deletion is best-effort in the app, so the lane still passes — but the folders it"
            d_say FILES_DELETE " makes for returned files accumulate, and the same permission wall is what makes a"
            d_say FILES_DELETE " real transfer fail on its second half.)"
          else
            d_ok FILES_DELETE "DELETE REFUSED on some artifacts (HTTP $del_unsupported) — removed directly on disk instead"
            d_say FILES_DELETE "(this server does implement DELETE: the same request aimed at a name that does not"
            d_say FILES_DELETE " exist answered $ctl_code, so the $del_unsupported above is it refusing THESE files rather than"
            d_say FILES_DELETE " declining the verb.$ctl_extra"
            d_say FILES_DELETE " The usual cause is the ownership one: the file server and the"
            d_say FILES_DELETE " agent run as different users, so a folder the AGENT created is one the file server"
            d_say FILES_DELETE " is refused inside. Give the two a shared group, setgid the shared folder, and give"
            d_say FILES_DELETE " both a group-writable umask. Deletion is best-effort in the app, so the lane still"
            d_say FILES_DELETE " passes — but returned files your file server can never clear out accumulate, and"
            d_say FILES_DELETE " the same permission wall is what makes a real transfer fail on its second half.)"
          fi
          ;;
        3)
          # 403 is about the CALLER, never about the verb. Filed under "DELETE
          # unsupported" it sent operators hunting for a feature their server
          # already has, past the wall that is actually stopping them.
          d_ok FILES_DELETE "DELETE REFUSED — authorization (HTTP $del_unsupported) — artifacts removed directly on disk instead"
          d_say FILES_DELETE "(this is a permission wall, not a missing verb: a DELETE aimed at a name that does not"
          d_say FILES_DELETE " exist was refused $ctl_code as well, and a server with no DELETE at all answers 405. Two"
          d_say FILES_DELETE " things produce it. Either the credential this check authenticates with is read-only —"
          d_say FILES_DELETE " check the WebDAV account's rights and give it delete on this share — or it is the"
          d_say FILES_DELETE " ownership one: the file server and the agent run as different users, so a folder the"
          d_say FILES_DELETE " AGENT created is one the file server is refused inside; give the two a shared group,"
          d_say FILES_DELETE " setgid the shared folder, and give both a group-writable umask. Deletion is"
          d_say FILES_DELETE " best-effort in the app, so the lane still passes — but returned files your file server"
          d_say FILES_DELETE " can never clear out accumulate, and the same wall is what makes a real transfer fail"
          d_say FILES_DELETE " on its second half.)"
          ;;
        1)
          if [ "$ctl_tier" = "dir" ]; then
            # Files deleted fine and only the FOLDER requests were refused, and
            # the control that confirmed it was folder-shaped. RFC 4918 makes
            # removing a collection a separate, recursive operation, so this is
            # a server shipping the file half of DELETE and not the other — not
            # a permission wall, and nothing chown will fix.
            d_ok FILES_DELETE "collection DELETE unsupported (HTTP $del_unsupported on folders) — removed directly on disk instead"
            d_say FILES_DELETE "(files delete here; FOLDERS do not. Confirmed against a folder-shaped name that does"
            d_say FILES_DELETE " not exist, which answered $ctl_code the same way, so this is the collection half of the"
            d_say FILES_DELETE " verb missing rather than these folders being refused — RFC 4918 makes removing a"
            d_say FILES_DELETE " collection a separate, recursive operation, and servers ship one half without the"
            d_say FILES_DELETE " other. No ownership fix applies. The app treats WebDAV deletion as best-effort, so"
            d_say FILES_DELETE " this is a degradation, not a failure — but the folders it makes for returned files"
            d_say FILES_DELETE " will accumulate.)"
          else
            d_ok FILES_DELETE "DELETE unsupported (HTTP $del_unsupported) — artifacts removed directly on disk instead"
            d_say FILES_DELETE "(confirmed against a name that does not exist, which answered $ctl_code the same way, so"
            d_say FILES_DELETE " this is the verb missing rather than these files being refused. The app treats WebDAV"
            d_say FILES_DELETE " deletion as best-effort, so this is a degradation, not a failure.)"
          fi
          ;;
        *)
          d_ok FILES_DELETE "DELETE refused (HTTP $del_unsupported) — artifacts removed directly on disk instead"
          d_say FILES_DELETE "(I could not tell whether the verb is missing or these files were refused: the"
          d_say FILES_DELETE " control request answered $ctl_code, which says nothing either way. Deletion is"
          d_say FILES_DELETE " best-effort in the app regardless.)"
          ;;
      esac
    else
      d_ok FILES_DELETE "check artifacts removed (some DELETE requests failed; direct disk cleanup covered them)"
    fi
    DF_ARTS=()
  else
    d_bad FILES_DELETE "check artifacts could NOT all be removed"
    d_say FILES_DELETE "(remove anything starting with 'conduck-check-$DF_RUN' from the shared folder by hand — the"
    d_say FILES_DELETE " agent's own output file is inside 'conduck-check-$DF_RUN-out/', so that one folder covers it)"
    case "$leftovers" in *"T "*|\?*) DOCTOR_FILE_TRANSPORT="ERROR" ;; esac
    case "$leftovers" in *"A "*|\?*)
      DOCTOR_FILE_ACCESS="ERROR"
      case "$DOCTOR_FILE_E2E" in PASS|FAIL) DOCTOR_FILE_E2E="ERROR" ;; esac ;;
    esac
  fi
  # Late-write backstop: a broken adapter can answer 200 and write the output
  # AFTER cleanup. One bounded second look — verdicts above stay unchanged. It
  # watches the EXACT nested key, never a name at the served root: the output
  # lives inside the folder the agent creates, so a root-anchored watcher would
  # look where nothing is ever written and report clean every time.
  if $DF_AGENT_RAN && [ -n "$DF_OKEY" ] && doctor_files_dir_ok; then
    sleep 2
    python3 -c '
import os, stat, sys
root, key = sys.argv[1], sys.argv[2]
p = os.path.join(root, key)
late = False
try:
    st = os.lstat(p)
    if stat.S_ISREG(st.st_mode):
        os.unlink(p)
        late = True
except FileNotFoundError:
    pass
except Exception:
    pass
# A late write recreates the WHOLE chain, because the agent makes both segments
# of the folder as well. Removing only the leaf would leave two empty
# directories the graded cleanup already reported as gone.
if late:
    d = os.path.dirname(key)
    while d:
        try:
            os.rmdir(os.path.join(root, d))
        except OSError:
            break
        d = os.path.dirname(d)
    print("LATE")' "$DF_DIR" "$DF_OKEY" 2>/dev/null | grep -q LATE \
      && note "  (the output file appeared AFTER cleanup — removed; the adapter answered before its file tools finished)"
  fi
  return 0
}

# Best-effort backstop for early deaths and signals — the graded
# doctor_files_delete empties DF_ARTS on success, so this only fires mid-run.
doctor_files_cleanup_backstop() {
  [ "${#DF_ARTS[@]}" -gt 0 ] 2>/dev/null || return 0
  [ -n "$DF_URL" ] || return 0
  # Registration precedes creation, so a populated DF_ARTS proves only that the
  # run INTENDED those names. DF_WROTE still false means nothing ever answered a
  # mutating request and no direct disk create ran: there is nothing to remove,
  # and sending the operator to search their agent's working folder for a file
  # that cannot exist is a false alarm (a silent lane answers no DELETE either).
  $DF_WROTE || return 0
  local entry kind rel
  for entry in ${DF_ARTS[@]+"${DF_ARTS[@]}"}; do
    kind=$(printf '%s' "$entry" | cut -f2); rel=$(printf '%s' "$entry" | cut -f3)
    if [ "$kind" = "dir" ]; then doctor_curl_fs real -X DELETE "$DF_URL/$rel/" >/dev/null 2>&1 || true
    else doctor_curl_fs real -X DELETE "$DF_URL/$rel" >/dev/null 2>&1 || true; fi
  done
  warn "Adapter check exited mid-flight — attempted removal of its conduck-check-$DF_RUN files; check the shared folder if any remain."
}

run_doctor_files() {
  say ""
  say "  ${BOLD}--files — the file-lane probes.${RESET} Three meters: file_transport (this host's WebDAV <->"
  say "  disk lane), file_access (the selected agent creates the folder this reply names and copies a"
  say "  sentinel into it), file_e2e (the app-shaped immediate delivery probe). This is the one"
  say "  adapter-check profile that MUTATES: small conduck-check-* files and folders are written to"
  say "  and removed from the shared folder."
  DF_RUN=$(python3 -c 'import secrets; print(secrets.token_hex(16))' 2>/dev/null)
  if [ -z "$DF_RUN" ]; then
    d_bad FILES_CONFIG "could not generate a run nonce (python3 failed)"
    DOCTOR_FILE_TRANSPORT="ERROR"; return 0
  fi
  if ! doctor_files_resolve; then
    DOCTOR_FILE_TRANSPORT="ERROR"
    return 0
  fi
  doctor_files_transport
  doctor_files_agent
  doctor_files_delete
  return 0
}

# The frozen machine line (schema=4), and the published grammar for it.
#
# Printed as the LAST line of EVERY adapter-check exit — green, red, or an early
# die: fixed field order, ASCII enums, no ANSI. Any key added, removed, renamed or
# given a new value bumps schema=, so a consumer pins the number it parses and
# ignores a line carrying one it does not know. Renaming the prefix
# CONDUCK_DOCTOR -> CONDUCK_CHECK_ADAPTER was such a change, which is why schema
# went 2 -> 3; teaching profile= to name the file tier — basic+files, deep+files —
# added two values to an enum, which is the same kind of change and is why it went
# 3 -> 4. Neither the fields nor their order moved across that second bump, so a
# parser that reads by key and tolerates an unknown profile= value needs nothing
# but the new number; one that matched profile=basic exactly is precisely the
# consumer the bump exists to stop silently. Exactly ONE summary line is emitted
# (consumers use `tail -1`), so a retired prefix is never dual-emitted.
#
# The domains are written HERE, in the one artifact a consumer is guaranteed to
# have: the adapter build brief tells an agent to curl this script and nothing
# else, so a grammar that lives only in the README is a grammar it cannot read.
#
#   schema=4            this grammar
#   contract=v1         the adapter contract family being graded
#   revision=<n.n>      the contract revision this harness implements
#   harness=<version>   conduck-connect's own version; informational, never a gate
#   profile=            basic | deep | basic+files | deep+files — two independent
#                       axes, neither implying the other: deep adds the semantic
#                       image probe, +files adds the whole file-lane surface
#   core=               PASS | FAIL | NOT_RUN — the core wire contract's roll-up.
#                       IMAGE_INPUT and every file check are excluded from it by
#                       design: they grade optional capabilities
#   history_image=      PASS | FAIL | NOT_RUN
#   stream=             PASS | FAIL | NOT_RUN
#   image_input=        VERIFIED | DECLINED | UNVERIFIED | FAIL | NOT_RUN
#   file_transport=     NOT_REQUESTED | NOT_RUN | PASS | FAIL | ERROR
#   file_access=        same domain
#   file_e2e=           same domain
#   checks=<n>          counted verdict lines
#   failed=<n>          how many of them went red
#   exit=<n>            see below
#
# Never key on checks= or failed= as absolute numbers: they move whenever a check
# is added, and a loop pinned to "checks=10" breaks on a harness upgrade that
# fixed nothing about the adapter. Key on the meters and the exit status.
#
# NOT_RUN vs NOT_REQUESTED, because that is precisely what a retry loop branches
# on. NOT_RUN means "this run never got far enough to measure it" — a prerequisite
# stopped the tier, or the probe failed for a cause this run could not tell apart
# from another rule's failure. Fix what went red above and run again; it never
# means "fine". NOT_REQUESTED means "you did not ask for this profile", which is
# not a problem and must never be retried: only the three file meters emit it, and
# only when --files was absent. A capability the run could not measure is never
# reported as failing it — the run-level verdict lives in core=, failed= and
# exit=, and a red verdict line is what says the adapter is non-conformant.
#
# exit=<n> versus the process exit status:
#   * In a NON-INTERACTIVE run — the only kind a machine gets, including any run
#     under CI=1 — this line is the LAST line and exit= IS the process status.
#   * In an interactive run the summary prints BEFORE the optional setup handoff,
#     and it grades the CHECK: exit=0 says every check passed, while the process
#     walks on into setup and finally exits on setup's own result. Read exit=
#     there as this check's verdict, never as a prediction about the process.
# The statuses: 0 every check passed · 1 a check failed, or the run broke · 2 a
# usage error caught after the check began (a malformed URL — a bad FLAG is
# refused by the argument parser before any check exists, so it carries no summary
# at all) · 3 an operator stopped the run at a prompt · 128+signal for HUP/INT/TERM.
doctor_summary() { # doctor_summary <exit-code>
  local rc="${1:-1}" core="NOT_RUN"
  if $DOCTOR_CORE_RAN; then
    core="PASS"
    [ "$DOCTOR_CORE_FAILS" -gt 0 ] && core="FAIL"
  fi
  printf 'CONDUCK_CHECK_ADAPTER schema=4 contract=v1 revision=%s harness=%s profile=%s core=%s history_image=%s stream=%s image_input=%s file_transport=%s file_access=%s file_e2e=%s checks=%s failed=%s exit=%s\n' \
    "$DOCTOR_CONTRACT_REV" "$VERSION" "$DOCTOR_PROFILE" "$core" \
    "$DOCTOR_HISTORY_IMAGE" "$DOCTOR_STREAM" "$DOCTOR_IMAGE_INPUT" \
    "$DOCTOR_FILE_TRANSPORT" "$DOCTOR_FILE_ACCESS" "$DOCTOR_FILE_E2E" \
    "$DOCTOR_CHECKS" "$DOCTOR_FAILS" "$rc"
}

# EXIT dispatcher: chained onto the wizard's on_exit backstop (a no-op for the
# doctor, which never applies exposures — but replacing an armed trap silently
# is how cleanups get lost). $? must be captured FIRST. INT/TERM/HUP are
# routed through exit because macOS bash 3.2 skips the EXIT trap on an
# unhandled signal — the summary line must ride even a Ctrl-C.
doctor_on_exit() {
  local rc=$?
  # Before anything else prints: a turn interrupted mid-flight leaves its ticker
  # alive, and a heartbeat arriving after the machine summary would land AFTER
  # the line a consumer reads with `tail -1`. It writes to stderr and the summary
  # to stdout, so the two cannot actually collide in a parsed stream — but they
  # share a terminal, and a liveness line printed under a finished verdict is a
  # lie about a run that has already ended.
  doctor_turn_heartbeat_stop
  on_exit
  $DOCTOR_FILES && doctor_files_cleanup_backstop
  doctor_summary "$rc"
}

run_doctor() {
  # The machine summary must ride EVERY exit (the frozen machine line's grammar) — arm
  # it before anything can die. Flag-combination errors happen before this
  # function and are non-runs by definition: no doctor started, no summary.
  # The profile names BOTH axes, because they are independent: --deep deepens the
  # chat tier, --files adds a whole second surface, and neither implies the other.
  # A run that reported only the deep axis called `--check-adapter --files` and a
  # plain `--check-adapter` by the same name, so a transcript could not be told
  # apart from a bare run at a glance — the reading nine builders across two
  # campaigns got wrong. The file meters below always said which it was; a person
  # scanning one line does not read four fields to answer one question.
  DOCTOR_PROFILE="basic"; $DOCTOR_DEEP && DOCTOR_PROFILE="deep"
  $DOCTOR_FILES && DOCTOR_PROFILE="$DOCTOR_PROFILE+files"
  # --files was REQUESTED: the meters flip NOT_REQUESTED -> NOT_RUN here, so
  # even an early die reports "asked for, never executed" — never "not asked".
  if $DOCTOR_FILES; then
    DOCTOR_FILE_TRANSPORT="NOT_RUN"; DOCTOR_FILE_ACCESS="NOT_RUN"; DOCTOR_FILE_E2E="NOT_RUN"
  fi
  trap doctor_on_exit EXIT
  trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
  # Runtime dependencies are checked only AFTER the summary trap is armed.
  # A missing curl/python3 is exit 1 + a final NOT_RUN machine line, never a
  # silent pre-check exit and never an exit-2 CLI usage error.
  preflight

  say "${BOLD}conduck-connect $VERSION — --check-adapter${RESET}"
  # The opening block, printed on the machine path too. An adapter build loop is
  # exactly where nobody read a README first, and this is the only place the
  # command says out loud that its checks send real turns that can cost quota and
  # land in a server's own history. The lines under it are the facts the shared
  # block cannot carry: which contract revision this harness grades, and what
  # --files does to the shared folder in concrete terms.
  explain_check_adapter
  say "  Graded against contract revision $DOCTOR_CONTRACT_REV: ${BOLD}conduck.com/setup/adapter/v1/${RESET}"
  if $DOCTOR_FILES; then
    say "  --files writes and removes small conduck-check-* files and folders in the configured shared"
    say "  folder, and asks the selected agent to create one folder and copy a file into it. I clean up"
    say "  after myself, but I can't promise a MISBEHAVING agent touches nothing else."
  fi
  note "Building your own adapter? Loop me from a shell — exit code 0 means every check passed."
  if interactive_terminal; then
    note "A CONDUCK_CHECK_ADAPTER machine summary prints before the optional setup handoff."
  else
    note "The last line is always a CONDUCK_CHECK_ADAPTER machine summary — scripts key on it."
    # Where the grammar is, said to the only reader who needs it. A machine is
    # told to download this script and nothing else, so "see the README" is a
    # pointer it cannot follow; the comment above doctor_summary in this very file
    # is one it can. The function name is the anchor because it is stable — prose
    # in a comment is not.
    note "Its key/value domains are in this script, in the comment above doctor_summary."
  fi

  # Target: the positional URL if one was given, else ask.
  if [ -n "$CHECK_URL" ]; then
    GW_URL=$(doctor_accept_url "$CHECK_URL") \
      || usage_die "Can't test '$CHECK_URL' — use https://… (or http:// toward an address on your own network for a local test)."
  else
    say ""
    # explain_check_adapter is the prompt's `i` copy, passed by FUNCTION NAME
    # rather than as an action id: explain_prompt resolves a function before it
    # consults the explanation catalogue, and the block that says what this
    # command wants an address for is the block that opened the command.
    # prompt_into, not $(…), so a `q` here stops the run in THIS shell — inside
    # the subshell it would kill the subshell and the check would walk on with an
    # empty address.
    prompt_into GW_URL doctor_ask_url explain_check_adapter
  fi
  apply_gateway_url_normalization

  # Token: $CONDUCK_TOKEN (scripted re-runs) or a hidden prompt. Never argv.
  # Set-but-empty is an EXPLICIT keyless declaration; unset means "ask". A
  # redirected run must never infer no-auth from a missing answer, or the adapter
  # gets graded keyless and every AUTH_* check reports a failure the operator
  # never chose.
  if [ -n "${CONDUCK_TOKEN+set}" ] && [ -z "$CONDUCK_TOKEN" ]; then
    GW_AUTH="none"; GW_TOKEN=""
    note "Keyless by explicit \$CONDUCK_TOKEN=."
  elif [ -n "${CONDUCK_TOKEN:-}" ]; then
    GW_AUTH="bearer"; GW_TOKEN="$CONDUCK_TOKEN"
    note "Using the key from \$CONDUCK_TOKEN."
  else
    say ""
    note "Tip: export CONDUCK_TOKEN=<key> to skip this prompt on re-runs."
    # Two failures, two different meanings, and they must not share a message.
    # rc 11 is an operator who pressed q; the message below tells a SCRIPT how to
    # supply a token, so printing it to someone who deliberately stopped is both
    # wrong and alarming. quit_run runs HERE, in the parent shell — the EXIT trap
    # still emits the machine summary, with exit=3.
    local token_rc=0
    GW_TOKEN=$(ask_secret "Key the server expects" "keyless — this server has no key" "gateway.token") \
      || token_rc=$?
    case "$token_rc" in
      0)  ;;
      11) quit_run ;;
      *)  die "No key given and no answer possible (the input ended). Set CONDUCK_TOKEN=<key> for a scripted run, or set CONDUCK_TOKEN= (empty) to declare keyless deliberately." ;;
    esac
    if [ -n "$GW_TOKEN" ]; then GW_AUTH="bearer"; else GW_AUTH="none"; fi
  fi
  # Plain TLS validation, the same rule the app applies. For a certificate this
  # machine doesn't trust, run it on the server itself against http://127.0.0.1.
  TRANSPORT=""

  head_ "Adapter check — $GW_URL"

  if ! doctor_models_check; then
    say ""
    bad "Adapter check: FAIL — /v1/models isn't answering correctly, so I stopped here."
    say "  Fix that first (every other check would only fail the same way), then re-run me."
    say "  The contract, with a copy-paste self-test: ${BOLD}https://conduck.com/setup/adapter/v1/${RESET}"
    # The same way out as the full FAIL below: this envelope rule is stricter than
    # the app's own Test Connection (Content-Type is graded, an empty "data" is a
    # failure), so third-party software can stop here and still work with the app.
    doctor_not_yours_hint
    exit 1
  fi

  doctor_auth_checks

  say ""
  say "  Now the chat checks — several real turns, each graded against the contract's response"
  say "  rules (strict JSON, one choice, string content, Content-Type application/json). The"
  say "  first goes deliberately WITHOUT a \"model\" field, WITH an unknown extra field, and"
  say "  \"stream\": false — all three must be tolerated. Agents can be slow; I wait up to 5"
  say "  minutes per turn…"
  local payload
  # The prompt comes from DOCTOR_PING_PROMPT rather than a literal here:
  # CHAT_FRAMING subtracts that exact string from the reply before it looks for
  # the answer, and a prompt that drifted from what the grader strips would give
  # an echoing adapter its pass back.
  payload=$(CONDUCK_CHECK_PROMPT="$DOCTOR_PING_PROMPT" python3 -c 'import json, os
print(json.dumps({"messages": [{"role": "user", "content": os.environ["CONDUCK_CHECK_PROMPT"]}],
                  "stream": False, "conduck_check_probe": True}))') \
    || die "Could not build the test request (python3 failed)."
  doctor_chat_check CHAT_BASIC "chat: absent model + unknown field + stream:false" "$payload" plain || true
  # Reads the reply CHAT_BASIC just got, so it must sit HERE — the next probe
  # overwrites DCC_BODY, and re-asking would cost a second real engine turn to
  # put the identical question. The meter, not the exit status: a probe that was
  # never graded has no reply to read (see doctor_framing_check).
  doctor_framing_check "$(doctor_capability_meter)" || true

  doctor_model_selection_check || true

  # The anti-poisoning probe, in the REAL failure shape this rule exists for:
  # a photo turn that got no assistant reply (two consecutive user messages),
  # then a text-only follow-up. The adapter must answer — forward the earlier
  # image, or swap in the contract's disclosure text; rejecting the request is
  # how one bad photo used to kill every later turn of a conversation.
  payload=$(python3 -c 'import json, zlib, struct, base64
def chunk(t, d):
    return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
ihdr = struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 0)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(b"\x00\xff")) + chunk(b"IEND", b"")
uri = "data:image/png;base64," + base64.b64encode(png).decode()
print(json.dumps({"messages": [
    {"role": "user", "content": [
        {"type": "text", "text": "What is in this photo?"},
        {"type": "image_url", "image_url": {"url": uri}}]},
    {"role": "user", "content": "Reply with exactly: pong"}], "stream": False}))') \
    || die "Could not build the history-image test request (python3 failed)."
  # The meter comes from doctor_capability_meter, never from the check's exit
  # status: that status answers "did this check go red", and the meter answers
  # "what did this run MEASURE". They differ on exactly one path — a probe that
  # failed for a cause this run could not tell apart from another rule's failure
  # — and there the honest meter is NOT_RUN. A red verdict line, failed= and
  # exit=1 still carry the run-level verdict, so nothing is softened.
  doctor_chat_check HISTORY_IMAGE "chat: image in an EARLIER message, newest turn text-only" "$payload" history
  DOCTOR_HISTORY_IMAGE=$(doctor_capability_meter)

  payload=$(python3 -c 'import json
print(json.dumps({"messages": [{"role": "user", "content": "Reply with exactly: pong"}],
                  "stream": True}))') \
    || die "Could not build the stream test request (python3 failed)."
  # The one probe that does not send Conduck's own Accept header. It asks for a stream
  # FIRST and JSON second, which is what an OpenAI client in streaming mode sends. Both
  # halves are deliberate: asking for a stream catches an adapter that decides by content
  # negotiation rather than by the flag, and still listing JSON means a correct
  # negotiator has an acceptable answer to give, so this can only fail an adapter that
  # PREFERS to stream — never one that merely honours the header properly.
  DCC_ACCEPT='text/event-stream, application/json'
  doctor_chat_check STREAM_SYNC "chat: \"stream\": true and an Accept asking for SSE still answer one JSON object" "$payload" stream
  DCC_ACCEPT="application/json"
  DOCTOR_STREAM=$(doctor_capability_meter)

  if $DOCTOR_DEEP; then
    say ""
    say "  --deep: the semantic image probe — a locally generated PNG showing six digits rides the"
    say "  newest message. A reply carrying those digits, allowing one misread glyph, proves the"
    say "  engine truly SAW it; an honest HTTP 400 decline with code \"image_unsupported\" also"
    say "  passes. Answering while silently ignoring the image is the one forbidden move."
    doctor_image_input_check || true
  fi

  $DOCTOR_FILES && run_doctor_files

  say ""
  if [ "$DOCTOR_FAILS" = "0" ]; then
    ok "Adapter check: PASS — $DOCTOR_CHECKS/$DOCTOR_CHECKS checks green. This adapter follows Conduck's rules."
    check_setup_next_step
    return 0
  fi
  bad "Adapter check: FAIL — $DOCTOR_FAILS of $DOCTOR_CHECKS checks failed."
  say "  Every rule above, with a copy-paste self-test:  ${BOLD}https://conduck.com/setup/adapter/v1/${RESET}"
  doctor_not_yours_hint
  exit 1
}
