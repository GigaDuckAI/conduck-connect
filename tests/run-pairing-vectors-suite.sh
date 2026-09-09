#!/usr/bin/env bash
#
# run-pairing-vectors-suite.sh — the conformance suite for the frozen pairing
# vectors in tests/fixtures/pairing-vectors.json.
#
# A gateway that supports Conduck natively mints its own `conduck-setup:v1:…`
# code instead of running this wizard. The vectors are the published statement of
# what such a code must contain (PAYLOAD.md, "Minting a code for another
# device"), and this suite proves the two tools that ship here agree with them:
#
#   * --emit-code, the minter: for every accept vector with inputs, the code it
#     prints decodes to the vector's `expected` object — compared as JSON, key
#     order and Unicode escaping free, which is the only equality a native minter
#     is held to; for the three `exact` vectors the bytes match too;
#   * --check-code, the validator: every minted or encoded accept vector gets the
#     `mint` verdict the vector states (and the category, when it fails), and every
#     `refuse` vector is refused with the category the vector names.
#
# It also holds the fixture to its own contract before a single case runs —
# every code that carries its decoded payload really decodes to it, every token
# is a placeholder, every host is an example or private/loopback literal, every
# reason is in the validator's vocabulary, and the spec anchor the fixture cites
# exists — because a vector file that drifts from what it claims is worse than
# none: a native minter would be graded against a lie.
#
# Hermetic: no fixture server, no network, no saved state — --emit-code and
# --check-code are the two commands here that never open a socket. Runs on bash
# 3.2 (macOS's system shell): no associative arrays, no mapfile.
#
#   bash tests/run-pairing-vectors-suite.sh                      # everything
#   bash tests/run-pairing-vectors-suite.sh custom-unicode-name  # just these ids
#
# Exit 0 = every case green; 1 = a case failed; 2 = the harness could not start.

set -u -o pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../conduck-connect.sh"
FIXTURES="$HERE/fixtures/pairing-vectors.json"
PAYLOAD_DOC="$HERE/../PAYLOAD.md"
MANUAL_DOC="$HERE/../MANUAL.md"
[ -f "$SCRIPT" ] || { echo "missing $SCRIPT" >&2; exit 2; }
[ -f "$FIXTURES" ] || { echo "missing $FIXTURES" >&2; exit 2; }
[ -f "$PAYLOAD_DOC" ] || { echo "missing $PAYLOAD_DOC" >&2; exit 2; }
[ -f "$MANUAL_DOC" ] || { echo "missing $MANUAL_DOC" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "python3 is required" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/conduck-pairing-vectors.XXXXXX") || exit 2
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

ONLY="$*"
PASS=0
FAIL=0
# Every --emit-code and --check-code run gets this HOME and no XDG_CONFIG_HOME, so
# nothing a case does can read or touch the real saved setups on this machine.
HOME_DIR="$TMP/home"
mkdir -p "$HOME_DIR"

# The unit separator carries the plan: it is not IFS whitespace, so an EMPTY field
# survives `read` (a tab would collapse two empties into one and shift every field
# after it), and the plan step refuses any value that contains it.
US=$(printf '\037')

fail_case() { # fail_case <name> <why>
  FAIL=$((FAIL+1))
  printf 'SUITE ✗ %s — %s\n' "$1" "$2"
  [ -s "$TMP/doctor.out" ] && sed 's/^/    | /' "$TMP/doctor.out" | tail -n 25
  return 0
}
pass_case() { # pass_case <name>
  PASS=$((PASS+1))
  printf 'SUITE ✓ %s\n' "$1"
}
wants() { # wants <name> -> 0 when the run includes this case
  [ -z "$ONLY" ] && return 0
  case " $ONLY " in *" $1 "*) return 0 ;; esac
  return 1
}

# ---------------------------------------------------------------- the plan --
#
# python3 reads the fixture ONCE, holds it to its contract, and writes one line
# per case for the shell to drive. It fails the whole run — exit 2, nothing
# graded — on any contract violation, naming it, because a fixture that does not
# say what it claims must not be allowed to grade anything.
#
# Line shapes (fields separated by US):
#   accept  id minter import mint mintReason minterReason code url auth token kind name model transport fsUrl fsCred sentinels
#   exact   id code url auth token kind name model transport fsUrl fsCred
#   refuse  id code reason sentinels
# `code` on an accept line is the code the validator grades when the minter does
# not produce one (minter refuses / none), encoded from `expected` here. The
# sentinels are the values a verdict must never print: the token, the credential,
# and every address authority in the payload.
plan_fixture() { # plan_fixture -> $TMP/plan, or a message on stderr and status 1
  python3 - "$FIXTURES" > "$TMP/plan" <<'PY'
import base64, ipaddress, json, re, sys

REASONS = {
    "payload-too-large", "not-a-setup-code", "unsupported-version", "malformed-base64",
    "malformed-json", "missing-required-field", "field-wrong-type", "null-instead-of-omitted",
    "field-value-not-allowed", "bearer-token-missing", "keyless-code-carries-token",
    "custom-name-missing", "text-too-long", "control-characters-in-text",
    "url-userinfo-present", "url-scheme-not-allowed", "url-host-invalid", "gateway-url-ends-in-v1",
    "address-only-reachable-from-the-gateway-itself", "plain-http-host-not-local-only",
    "file-server-url-invalid",
}
PREFIX = "conduck-setup:v1:"
US = "\x1f"

def die(msg):
    sys.stderr.write("fixture contract: %s\n" % msg)
    raise SystemExit(1)

def field_ok(v):
    return not any(c in v for c in (US, "\n", "\r", "\t"))

def authority(url):
    if "://" not in url:
        return ""
    return re.split(r"[/?#]", url.split("://", 1)[1], maxsplit=1)[0]

def host_allowed(auth):
    h = auth
    if h.startswith("["):
        lit = h[1:h.index("]")] if "]" in h else h[1:]
        try:
            a = ipaddress.IPv6Address(lit.split("%", 1)[0])
        except ValueError:
            return False
        return a.is_loopback or a.is_unspecified or a.is_private or a.is_link_local
    if "@" in h:
        h = h.split("@", 1)[1]
    if h.count(":") == 1:
        h = h.split(":", 1)[0]
    h = h.rstrip(".")
    try:
        a = ipaddress.IPv4Address(h)
    except ValueError:
        return (h in ("localhost", "local", "nas") or h.endswith(".local")
                or h.endswith(".example.com") or h.endswith(".example.test")
                or h == "")   # a hostless URL is a refuse vector, not a real host
    return (a.is_loopback or a.is_private or a.is_unspecified or a.is_link_local
            or a in ipaddress.ip_network("100.64.0.0/10"))

def encode(obj):
    text = json.dumps(obj, separators=(",", ":"))
    return PREFIX + base64.b64encode(text.encode("utf-8")).decode("ascii")

def walk_urls(obj):
    gw = obj.get("gateway") if isinstance(obj, dict) else None
    urls = []
    if isinstance(gw, dict) and isinstance(gw.get("url"), str):
        urls.append(gw["url"])
    fs = obj.get("fileServer") if isinstance(obj, dict) else None
    if isinstance(fs, dict) and isinstance(fs.get("url"), str):
        urls.append(fs["url"])
    return urls

def secrets_of(obj):
    out = []
    gw = obj.get("gateway") if isinstance(obj, dict) else None
    if isinstance(gw, dict) and isinstance(gw.get("token"), str) and gw["token"]:
        out.append(gw["token"])
    fs = obj.get("fileServer") if isinstance(obj, dict) else None
    if isinstance(fs, dict) and isinstance(fs.get("credential"), str) and fs["credential"]:
        out.append(fs["credential"])
    return out

def check_secret(s, where):
    if "not-a-real" not in s:
        die("%s: a token or credential must be an obvious placeholder containing 'not-a-real'" % where)

def sentinels_for(obj):
    vals = []
    for s in secrets_of(obj):
        # A multi-line secret cannot be grepped whole; its first line is the sentinel.
        vals.append(s.split("\n", 1)[0])
    for u in walk_urls(obj):
        a = authority(u)
        if a:
            vals.append(a)
    for v in vals:
        if not field_ok(v) or " " in v:
            die("a sentinel value carries a separator: %r" % v)
    return " ".join(vals)

with open(sys.argv[1], "rb") as f:
    doc = json.loads(f.read().decode("utf-8"))

if doc.get("revision") != 1:
    die("revision must be 1")
if doc.get("canonical") != "tests/fixtures/pairing-vectors.json":
    die("canonical must name this file's repo-relative path")
if doc.get("spec") != "PAYLOAD.md#minting-a-code-for-another-device":
    die("spec must cite PAYLOAD.md#minting-a-code-for-another-device")
for key in ("accept", "exact", "refuse"):
    if not isinstance(doc.get(key), list) or not doc[key]:
        die("%s must be a non-empty list" % key)

seen = set()
def unique(cid):
    if not isinstance(cid, str) or not re.match(r"^[a-z0-9][a-z0-9-]*$", cid):
        die("case id %r is not a kebab-case word" % (cid,))
    if cid in seen:
        die("duplicate case id %s" % cid)
    seen.add(cid)

lines = []
for c in doc["accept"]:
    cid = c.get("id"); unique(cid)
    minter = c.get("minter", "mints")
    if minter not in ("mints", "refuses", "none"):
        die("%s: minter must be mints, refuses or none" % cid)
    if c.get("import") != "accept":
        die("%s: an accept vector states import: accept" % cid)
    mint = c.get("mint")
    if mint not in ("pass", "fail"):
        die("%s: mint must be pass or fail" % cid)
    reason = c.get("mintReason", "")
    if mint == "fail" and reason not in REASONS:
        die("%s: mintReason %r is not in the validator's vocabulary" % (cid, reason))
    if mint == "pass" and reason:
        die("%s: a passing vector carries no mintReason" % cid)
    exp = c.get("expected")
    if not isinstance(exp, dict):
        die("%s: expected must be a JSON object" % cid)
    for s in secrets_of(exp):
        check_secret(s, cid)
    for u in walk_urls(exp):
        if not host_allowed(authority(u)):
            die("%s: host %r is not an example, .local, or private/loopback literal" % (cid, authority(u)))
    inputs = c.get("inputs")
    minter_reason = c.get("minterReason", "")
    if minter == "none":
        if inputs is not None:
            die("%s: minter none takes no inputs" % cid)
        inputs = {}
    else:
        if not isinstance(inputs, dict):
            die("%s: inputs must be an object" % cid)
        if minter == "refuses" and not minter_reason:
            die("%s: minter refuses needs minterReason" % cid)
        if minter == "mints" and minter_reason:
            die("%s: minterReason belongs to minter refuses only" % cid)
    fs = inputs.get("fileServer") or {}
    url = inputs.get("url", "")
    auth = inputs.get("auth", "")
    token = inputs.get("token", "")
    if minter != "none":
        if auth not in ("bearer", "none"):
            die("%s: inputs.auth must be bearer or none" % cid)
        if auth == "bearer" and not token:
            die("%s: bearer inputs carry a token" % cid)
        if auth == "none" and token:
            die("%s: keyless inputs carry no token" % cid)
        if inputs.get("kind") not in ("openclaw", "hermes", "custom"):
            die("%s: inputs.kind must be openclaw, hermes or custom" % cid)
        if token:
            check_secret(token, cid)
        if fs and not (isinstance(fs.get("url"), str) and isinstance(fs.get("credential"), str) and fs["credential"]):
            die("%s: inputs.fileServer needs url and credential" % cid)
        if fs:
            check_secret(fs["credential"], cid)
    code = "" if minter == "mints" else encode(exp)
    fields = ["accept", cid, minter, "accept", mint, reason, minter_reason, code,
              url, auth, token, inputs.get("kind", ""), inputs.get("name", ""),
              inputs.get("model", ""), inputs.get("transport", ""),
              fs.get("url", ""), fs.get("credential", ""), sentinels_for(exp)]
    lines.append(fields)

for c in doc["exact"]:
    cid = c.get("id"); unique(cid)
    inputs = c.get("inputs")
    code = c.get("code")
    text = c.get("json")
    if not isinstance(inputs, dict) or not isinstance(code, str) or not isinstance(text, str):
        die("%s: an exact vector carries inputs, json and code" % cid)
    if not code.startswith(PREFIX):
        die("%s: code does not start with %s" % (cid, PREFIX))
    try:
        decoded = base64.b64decode(code[len(PREFIX):], validate=True).decode("utf-8")
    except Exception:
        die("%s: code is not padded standard base64 of UTF-8 text" % cid)
    if decoded != text:
        die("%s: code does not decode to its json" % cid)
    obj = json.loads(text)
    for s in secrets_of(obj):
        check_secret(s, cid)
    for u in walk_urls(obj):
        if not host_allowed(authority(u)):
            die("%s: host %r is not allowed" % (cid, authority(u)))
    fs = inputs.get("fileServer") or {}
    lines.append(["exact", cid, code, inputs.get("url", ""), inputs.get("auth", ""),
                  inputs.get("token", ""), inputs.get("kind", ""), inputs.get("name", ""),
                  inputs.get("model", ""), inputs.get("transport", ""),
                  fs.get("url", ""), fs.get("credential", "")])

for c in doc["refuse"]:
    cid = c.get("id"); unique(cid)
    code = c.get("code")
    if not isinstance(code, str) or not code:
        die("%s: a refuse vector carries its code" % cid)
    if c.get("import") != "refuse":
        die("%s: a refuse vector states import: refuse" % cid)
    reason = c.get("reason")
    if reason not in REASONS:
        die("%s: reason %r is not in the validator's vocabulary" % (cid, reason))
    payload = c.get("payload")
    sentinels = ""
    if payload is not None:
        if not code.startswith(PREFIX):
            die("%s: a vector with a payload wraps it as %s" % (cid, PREFIX))
        try:
            decoded = base64.b64decode(code[len(PREFIX):], validate=True).decode("utf-8")
        except Exception:
            die("%s: code is not padded standard base64 of UTF-8 text" % cid)
        if decoded != payload:
            die("%s: code does not decode to its payload" % cid)
        try:
            obj = json.loads(payload)
        except ValueError:
            obj = None
        if isinstance(obj, dict):
            for s in secrets_of(obj):
                check_secret(s, cid)
            for u in walk_urls(obj):
                if not host_allowed(authority(u)):
                    die("%s: host %r is not allowed" % (cid, authority(u)))
            sentinels = sentinels_for(obj)
    lines.append(["refuse", cid, code, reason, sentinels])

for fields in lines:
    for v in fields:
        if not field_ok(v):
            die("a plan field carries a separator or a line break in case %s" % fields[1])
    sys.stdout.write(US.join(fields) + "\n")
sys.stdout.write("counts%s%d%s%d%s%d\n" % (US, len(doc["accept"]), US, len(doc["exact"]), US, len(doc["refuse"])))
PY
}

# ------------------------------------------------------------- the drivers --

# One --emit-code run from a vector's inputs. Secrets ride the environment, as the
# command requires; --keyless says what auth: none means; every other input is a
# flag. stdout -> $TMP/mint.out, stderr -> $TMP/mint.err.
mint_run() { # mint_run <url> <auth> <token> <kind> <name> <model> <transport> <fsUrl> <fsCred>
  local url="$1" auth="$2" token="$3" kind="$4" name="$5" model="$6" transport="$7" fs_url="$8" fs_cred="$9"
  local -a eenv=() eargs=(--emit-code --url "$url" --kind "$kind")
  if [ "$auth" = "none" ]; then eargs+=(--keyless); else eenv+=("CONDUCK_TOKEN=$token"); fi
  [ -n "$name" ] && eargs+=(--name "$name")
  [ -n "$model" ] && eargs+=(--model "$model")
  [ -n "$transport" ] && eargs+=(--transport "$transport")
  if [ -n "$fs_url" ]; then eargs+=(--files-url "$fs_url"); eenv+=("CONDUCK_FILES_PASS=$fs_cred"); fi
  local rc=0
  env -u XDG_CONFIG_HOME -u CONDUCK_TOKEN -u CONDUCK_FILES_PASS -u CONDUCK_FILES_USER \
      HOME="$HOME_DIR" TERM=dumb ${eenv[@]+"${eenv[@]}"} \
      bash "$SCRIPT" "${eargs[@]}" > "$TMP/mint.out" 2>"$TMP/mint.err" </dev/null || rc=$?
  return "$rc"
}

# One --check-code run over one code, on stdin, the way a script drives it.
check_run() { # check_run <code> -> stdout in $TMP/cc.out, stderr in $TMP/cc.err
  local rc=0
  printf '%s\n' "$1" | env -u XDG_CONFIG_HOME -u CI HOME="$HOME_DIR" TERM=dumb \
    bash "$SCRIPT" --check-code > "$TMP/cc.out" 2>"$TMP/cc.err" || rc=$?
  return "$rc"
}

# stdout is one line and that line is a v1 code — asserted before anything reads it.
mint_stdout_is_one_code() { # mint_stdout_is_one_code <name> -> 0 iff it holds
  local n
  n=$(wc -l < "$TMP/mint.out" | tr -d ' ')
  if [ "$n" != "1" ]; then
    fail_case "$1" "--emit-code stdout carried $n line(s), expected exactly the code"; return 1
  fi
  if ! grep -qE '^conduck-setup:v1:[A-Za-z0-9+/]+=*$' "$TMP/mint.out"; then
    fail_case "$1" "--emit-code stdout is not a bare v1 setup code"; return 1
  fi
  return 0
}

# The semantic comparison a native minter is held to: the minted code decodes to
# a JSON object EQUAL to the vector's `expected` — key order and Unicode escaping
# free. Prints "same", or a two-line diagnostic.
mint_matches_expected() { # mint_matches_expected <id> -> stdout
  python3 - "$FIXTURES" "$1" "$TMP/mint.out" <<'PY'
import base64, json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
want = next(c["expected"] for c in doc["accept"] if c["id"] == sys.argv[2])
line = open(sys.argv[3], "rb").read().decode("utf-8", "replace").strip()
prefix = "conduck-setup:v1:"
try:
    got = json.loads(base64.b64decode(line[len(prefix):], validate=True))
except Exception as exc:
    sys.stdout.write("UNDECODABLE %s\n" % exc); raise SystemExit(0)
if got == want:
    sys.stdout.write("same\n")
else:
    sys.stdout.write("DIFFERENT\n got  %s\n want %s\n" % (
        json.dumps(got, sort_keys=True, separators=(",", ":")),
        json.dumps(want, sort_keys=True, separators=(",", ":"))))
PY
}

# The assertions every graded code shares: the exit status, the first line, the
# line count, a silent stderr, and — on every row — no payload value in either
# stream: not the token, not the credential, not an address, not the base64.
check_assert() { # check_assert <name> <rc> <valid|invalid: cat> <code> <sentinels> -> 0 iff it holds
  local name="$1" rc="$2" want_first="$3" code="$4" sentinels="$5" first lines b64 s want_exit
  cat "$TMP/cc.out" "$TMP/cc.err" > "$TMP/doctor.out"
  case "$want_first" in valid) want_exit=0 ;; *) want_exit=1 ;; esac
  if [ "$rc" != "$want_exit" ]; then
    fail_case "$name" "--check-code exit $rc, expected $want_exit"; return 1
  fi
  first=$(head -n 1 "$TMP/cc.out")
  lines=$(wc -l < "$TMP/cc.out" | tr -d ' ')
  case "$want_first" in
    valid)
      case "$first" in "valid: "*) ;; *) fail_case "$name" "first line is not a valid: verdict: $first"; return 1 ;; esac
      if [ "$lines" != "1" ]; then
        fail_case "$name" "a pass printed $lines line(s), expected exactly one"; return 1
      fi ;;
    *)
      if [ "$first" != "$want_first" ]; then
        fail_case "$name" "first line '$first', expected '$want_first'"; return 1
      fi
      if [ "$lines" != "2" ]; then
        fail_case "$name" "a refusal printed $lines line(s), expected the category line and one sentence"; return 1
      fi ;;
  esac
  if [ -s "$TMP/cc.err" ]; then
    fail_case "$name" "a graded code wrote to stderr"; return 1
  fi
  for s in $sentinels; do
    if grep -qF -- "$s" "$TMP/doctor.out"; then
      fail_case "$name" "a verdict quoted payload content"; return 1
    fi
  done
  # The code itself, whatever its prefix — a wrong-prefix or wrong-version vector
  # has no `conduck-setup:v1:` to strip, and a guard keyed on that prefix alone
  # would pass a verdict that echoed those two verbatim. Then the part after the
  # second colon (the base64 of a v1 code, the body of any other), so a verdict
  # that quoted the body without its prefix is caught too. Both only when there
  # IS a body: a code that is the bare prefix (base64-empty) carries nothing a
  # verdict could leak, and the sentence that names the prefix is not an echo.
  b64="${code#*:*:}"
  # One grep, two patterns: a `|| grep -q` chain reads as a pipe to the checks
  # suite's own pipe-search lint.
  if [ "$b64" != "$code" ] && [ "${#b64}" -ge 8 ] && grep -qF -e "$code" -e "$b64" "$TMP/doctor.out"; then
    fail_case "$name" "a verdict printed the code back"; return 1
  fi
  return 0
}

# ------------------------------------------------------------------ cases --

run_accept_case() { # run_accept_case <plan fields…>
  local id="$1" minter="$2" mint="$4" reason="$5" minter_reason="$6" code="$7"
  local url="$8" auth="$9" token="${10}" kind="${11}" name="${12}" model="${13}" transport="${14}" fs_url="${15}" fs_cred="${16}" sentinels="${17}"
  local rc=0 verdict want
  : > "$TMP/doctor.out"
  case "$minter" in
    mints)
      mint_run "$url" "$auth" "$token" "$kind" "$name" "$model" "$transport" "$fs_url" "$fs_cred" || rc=$?
      cat "$TMP/mint.out" "$TMP/mint.err" > "$TMP/doctor.out"
      if [ "$rc" != "0" ]; then
        fail_case "$id" "--emit-code exit $rc, expected 0"; return
      fi
      mint_stdout_is_one_code "$id" || return
      verdict=$(mint_matches_expected "$id")
      if [ "$verdict" != "same" ]; then
        fail_case "$id" "the minted payload is not the vector's expected object:
$verdict"; return
      fi
      # The key never rides stderr: the warning names WHAT the code carries, never
      # the value. (A keyless vector has no token to leak.)
      if [ -n "$token" ] && grep -qF -- "$token" "$TMP/mint.err"; then
        fail_case "$id" "--emit-code printed the token to stderr"; return
      fi
      if [ -n "$fs_cred" ] && grep -qF -- "$fs_cred" "$TMP/mint.err"; then
        fail_case "$id" "--emit-code printed the file-server credential to stderr"; return
      fi
      code=$(cat "$TMP/mint.out") ;;
    refuses)
      # The minter declines this shape by policy, at exit 2, naming the reason —
      # and mints nothing. The validator then grades the code encoded from
      # `expected`, which is the vector's real subject.
      mint_run "$url" "$auth" "$token" "$kind" "$name" "$model" "$transport" "$fs_url" "$fs_cred" || rc=$?
      cat "$TMP/mint.out" "$TMP/mint.err" > "$TMP/doctor.out"
      if [ "$rc" != "2" ]; then
        fail_case "$id" "--emit-code exit $rc, expected the usage refusal (2)"; return
      fi
      if grep -qF 'conduck-setup:v' "$TMP/mint.out"; then
        fail_case "$id" "a refused invocation printed a setup code anyway"; return
      fi
      if ! grep -qF -- "$minter_reason" "$TMP/mint.err"; then
        fail_case "$id" "the refusal did not name its reason ('$minter_reason')"; return
      fi ;;
    none) ;;
  esac
  [ -n "$code" ] || { fail_case "$id" "no code to grade (harness error)"; return; }
  rc=0
  check_run "$code" || rc=$?
  case "$mint" in pass) want=valid ;; *) want="invalid: $reason" ;; esac
  check_assert "$id" "$rc" "$want" "$code" "$sentinels" || return
  pass_case "$id"
}

run_exact_case() { # run_exact_case <plan fields…>
  local id="$1" code="$2" url="$3" auth="$4" token="$5" kind="$6" name="$7" model="$8" transport="$9" fs_url="${10}" fs_cred="${11}"
  local rc=0 got
  : > "$TMP/doctor.out"
  mint_run "$url" "$auth" "$token" "$kind" "$name" "$model" "$transport" "$fs_url" "$fs_cred" || rc=$?
  cat "$TMP/mint.out" "$TMP/mint.err" > "$TMP/doctor.out"
  if [ "$rc" != "0" ]; then
    fail_case "$id" "--emit-code exit $rc, expected 0"; return
  fi
  mint_stdout_is_one_code "$id" || return
  got=$(cat "$TMP/mint.out")
  if [ "$got" != "$code" ]; then
    fail_case "$id" "--emit-code did not reproduce the exact code the fixture pins (the fixture is orientation-only, but it must be TRUE)"; return
  fi
  pass_case "$id"
}

run_refuse_case() { # run_refuse_case <id> <code> <reason> <sentinels>
  local id="$1" code="$2" reason="$3" sentinels="$4" rc=0
  : > "$TMP/doctor.out"
  check_run "$code" || rc=$?
  check_assert "$id" "$rc" "invalid: $reason" "$code" "$sentinels" || return
  pass_case "$id"
}

# The fixture's pointers are real: the spec section it cites exists under the
# exact heading other documents link to, and every reason it uses is a row of the
# manual's reason table — the reader's copy of the validator's vocabulary.
run_doc_parity_case() {
  local name="pairing-vectors-cite-real-docs" reasons r
  : > "$TMP/doctor.out"
  if ! grep -qF '## Minting a code for another device' "$PAYLOAD_DOC"; then
    fail_case "$name" "PAYLOAD.md has no '## Minting a code for another device' heading, which the fixture's spec field cites"; return
  fi
  if ! grep -qF 'tests/fixtures/pairing-vectors.json' "$PAYLOAD_DOC"; then
    fail_case "$name" "PAYLOAD.md does not point at tests/fixtures/pairing-vectors.json"; return
  fi
  reasons=$(python3 - "$FIXTURES" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
seen = set()
for c in doc["accept"]:
    if c.get("mintReason"): seen.add(c["mintReason"])
for c in doc["refuse"]:
    seen.add(c["reason"])
sys.stdout.write("\n".join(sorted(seen)) + "\n")
PY
)
  for r in $reasons; do
    if ! grep -qF -- "| \`$r\` |" "$MANUAL_DOC"; then
      fail_case "$name" "reason '$r' is used by the fixture but is not a row of MANUAL.md's reason table"; return
    fi
  done
  pass_case "$name"
}

# The base64 verdicts under the interpreter macOS ships. python 3.9's b64decode
# forgives excess padding where 3.11+ refuses it, and a validator that leaned on
# the decoder answered `valid:` for an over-padded code on a stock Mac and
# `invalid:` on a Mac with a newer python3 first on PATH. (The app imports such a
# code — its decoder ignores trailing `=` — so the refusal is the validator's own
# exact-padding rule, stricter than the app; what must not vary is the verdict.)
# So every refuse vector whose reason is malformed-base64, plus each byte-pinned
# exact code with one and with two `=` appended, is graded here with PATH cut
# down to the system directories, and must be malformed-base64. Skipped, not
# failed, where /usr/bin/python3 does not exist or is a stub that cannot run
# (macOS without the command-line tools); on Linux it is simply the
# distribution's python3 and the case still runs.
run_stock_python_base64_case() {
  local name="pairing-vectors-base64-under-stock-python3" code reason rc verdict n=0 f2 extra
  # Its own HOME, and no bytecode cache: Apple's /usr/bin/python3 writes its
  # stdlib .pyc files under ~/Library/Caches/com.apple.python, which would land
  # in the shared HOME and read as --emit-code having written something.
  local home="$TMP/home-stock-python"
  mkdir -p "$home"
  : > "$TMP/doctor.out"
  if [ ! -x /usr/bin/python3 ] || ! /usr/bin/python3 -c 'import sys' >/dev/null 2>&1; then
    printf 'SUITE · %s — skipped: no runnable /usr/bin/python3 on this host\n' "$name"
    return
  fi
  # Every code to grade, one per line: "<label> <code>" — codes carry no spaces.
  {
    while IFS="$US" read -r f1 f2 f3 f4 f5; do
      case "$f1" in
        refuse) [ "$f4" = "malformed-base64" ] && printf '%s %s\n' "$f2" "$f3" ;;
        exact)  for extra in = ==; do printf '%s+%s %s%s\n' "$f2" "$extra" "$f3" "$extra"; done ;;
      esac
    done < "$TMP/plan"
  } > "$TMP/stock-codes"
  reason="malformed-base64"
  while read -r f2 code; do
    n=$((n+1))
    rc=0
    printf '%s\n' "$code" | env -u XDG_CONFIG_HOME -u CI HOME="$home" TERM=dumb PATH=/usr/bin:/bin PYTHONDONTWRITEBYTECODE=1 \
      bash "$SCRIPT" --check-code > "$TMP/cc.out" 2>"$TMP/cc.err" || rc=$?
    verdict=$(head -n 1 "$TMP/cc.out")
    printf '%s (%s): rc=%s %s\n' "$f2" "$(/usr/bin/python3 -c 'import sys; sys.stdout.write(sys.version.split()[0])')" "$rc" "$verdict" >> "$TMP/doctor.out"
    if [ "$rc" != "1" ] || [ "$verdict" != "invalid: $reason" ]; then
      fail_case "$name" "$f2 under /usr/bin/python3: exit $rc, first line '$verdict' — expected exit 1 and 'invalid: $reason'"; return
    fi
  done < "$TMP/stock-codes"
  if [ "$n" -lt 4 ]; then
    fail_case "$name" "only $n code(s) were graded — the fixture no longer carries the malformed-base64 and exact vectors this case derives its codes from"; return
  fi
  pass_case "$name"
}

# `bash -x` traces every command substitution and assignment to stderr — the one
# channel a log captures — and the code, its base64 and both addresses cross
# several of them inside --check-code. The command switches xtrace off before it
# reads the code and back on when it returns, so a traced run shows the dispatch
# and never the code. Asserted on a minted code with a token AND a file lane, on a
# pass and on a refusal, with the trace proven present so the assertion is not
# vacuous.
run_xtrace_silent_case() {
  local name="pairing-vectors-check-code-under-bash-x" code b64 rc
  : > "$TMP/doctor.out"
  mint_run "https://ai.example.com" bearer "not-a-real-token-0001" openclaw "" "" "" "https://files.example.com" "not-a-real-credential-0002" || {
    fail_case "$name" "could not mint the probe code"; return; }
  code=$(cat "$TMP/mint.out"); b64="${code#conduck-setup:v1:}"
  rc=0
  printf '%s\n' "$code" | env -u XDG_CONFIG_HOME -u CI HOME="$HOME_DIR" TERM=dumb \
    bash -x "$SCRIPT" --check-code > "$TMP/cc.out" 2>"$TMP/cc.err" || rc=$?
  cp "$TMP/cc.err" "$TMP/doctor.out"
  if [ "$rc" != "0" ] || ! grep -qF 'valid: meets the native-minting rules' "$TMP/cc.out"; then
    fail_case "$name" "under bash -x the code exited $rc without a pass verdict"; return
  fi
  if ! grep -q '^+' "$TMP/cc.err"; then
    fail_case "$name" "bash -x produced no trace at all, so nothing here proves the code stayed out of it"; return
  fi
  if grep -qF -e "$b64" -e 'not-a-real-token-0001' -e 'not-a-real-credential-0002' -e 'ai.example.com' -e 'files.example.com' "$TMP/cc.err"; then
    fail_case "$name" "bash -x traced the code, a secret or an address to stderr"; return
  fi
  # A refusal too: the loopback code is refused AFTER the base64 and both
  # addresses have crossed the shell.
  rc=0
  code=$(printf 'conduck-setup:v1:%s' "$(printf '%s' '{"v":1,"gateway":{"kind":"openclaw","url":"https://127.0.0.1:8480","auth":"bearer","token":"not-a-real-token-0001"},"transport":"public"}' | base64 | tr -d '\n')")
  b64="${code#conduck-setup:v1:}"
  printf '%s\n' "$code" | env -u XDG_CONFIG_HOME -u CI HOME="$HOME_DIR" TERM=dumb \
    bash -x "$SCRIPT" --check-code > "$TMP/cc.out" 2>"$TMP/cc.err" || rc=$?
  cat "$TMP/cc.err" >> "$TMP/doctor.out"
  if [ "$rc" != "1" ] || [ "$(head -n 1 "$TMP/cc.out")" != "invalid: address-only-reachable-from-the-gateway-itself" ]; then
    fail_case "$name" "under bash -x the loopback code exited $rc with '$(head -n 1 "$TMP/cc.out")'"; return
  fi
  if grep -qF -e "$b64" -e 'not-a-real-token-0001' -e '127.0.0.1' "$TMP/cc.err"; then
    fail_case "$name" "bash -x traced the refused code, its token or its address to stderr"; return
  fi
  pass_case "$name"
}

# --emit-code left the isolated HOME untouched across every mint above: no
# profile, no state directory, nothing.
run_writes_nothing_case() {
  local name="pairing-vectors-mint-nothing-written" n
  : > "$TMP/doctor.out"
  n=$(find "$HOME_DIR" -type f | wc -l | tr -d ' ')
  if [ "$n" != "0" ]; then
    find "$HOME_DIR" -type f > "$TMP/doctor.out"
    fail_case "$name" "--emit-code wrote $n file(s) under its HOME"; return
  fi
  pass_case "$name"
}

# ------------------------------------------------------------------- run --

if ! plan_fixture; then
  echo "SUITE ✗ pairing-vectors-fixture-contract — the fixture violates its own contract (see above)" >&2
  exit 2
fi

ACCEPT_N=0; EXACT_N=0; REFUSE_N=0
WANT_ACCEPT=""; WANT_EXACT=""; WANT_REFUSE=""
# Vectors that actually RAN, as opposed to the planned counts above: a filtered
# run whose ids match nothing must say so rather than report the planning check
# alone as "1 passed".
RAN=0
# Fields are read positionally; every plan line carries the count its shape names,
# and the plan step refuses a value that could split or join a field.
while IFS="$US" read -r f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 f13 f14 f15 f16 f17 f18; do
  case "$f1" in
    accept)
      ACCEPT_N=$((ACCEPT_N+1))
      wants "$f2" || continue
      RAN=$((RAN+1))
      run_accept_case "$f2" "$f3" "$f4" "$f5" "$f6" "$f7" "$f8" "$f9" "$f10" "$f11" "$f12" "$f13" "$f14" "$f15" "$f16" "$f17" "$f18" ;;
    exact)
      EXACT_N=$((EXACT_N+1))
      wants "$f2" || continue
      RAN=$((RAN+1))
      run_exact_case "$f2" "$f3" "$f4" "$f5" "$f6" "$f7" "$f8" "$f9" "$f10" "$f11" "$f12" ;;
    refuse)
      REFUSE_N=$((REFUSE_N+1))
      wants "$f2" || continue
      RAN=$((RAN+1))
      run_refuse_case "$f2" "$f3" "$f4" "$f5" ;;
    counts)
      WANT_ACCEPT="$f2"; WANT_EXACT="$f3"; WANT_REFUSE="$f4" ;;
    *)
      echo "SUITE ✗ pairing-vectors-plan — unknown plan line shape '$f1'" >&2
      exit 2 ;;
  esac
done < "$TMP/plan"

# Non-vacuous: every vector in the fixture reached the loop above. A plan that
# dropped a vector would pass for free forever.
if [ "$ACCEPT_N" != "$WANT_ACCEPT" ] || [ "$EXACT_N" != "$WANT_EXACT" ] || [ "$REFUSE_N" != "$WANT_REFUSE" ]; then
  FAIL=$((FAIL+1))
  printf 'SUITE ✗ pairing-vectors-all-planned — planned %s/%s/%s vectors, fixture holds %s/%s/%s (accept/exact/refuse)\n' \
    "$ACCEPT_N" "$EXACT_N" "$REFUSE_N" "$WANT_ACCEPT" "$WANT_EXACT" "$WANT_REFUSE"
else
  pass_case "pairing-vectors-all-planned"
fi

if wants pairing-vectors-cite-real-docs; then run_doc_parity_case; fi
if wants pairing-vectors-base64-under-stock-python3; then run_stock_python_base64_case; fi
if wants pairing-vectors-check-code-under-bash-x; then run_xtrace_silent_case; fi
if wants pairing-vectors-mint-nothing-written; then run_writes_nothing_case; fi

# A filter that matched no vector and no named case ran nothing — a typo in an id
# must not read as a green run.
if [ -n "$ONLY" ] && [ "$RAN" = "0" ] && ! wants pairing-vectors-cite-real-docs && ! wants pairing-vectors-base64-under-stock-python3 \
   && ! wants pairing-vectors-check-code-under-bash-x && ! wants pairing-vectors-mint-nothing-written; then
  FAIL=$((FAIL+1))
  printf 'SUITE ✗ pairing-vectors-filter — no vector or case is named "%s" (see the ids in %s)\n' "$ONLY" "$FIXTURES"
fi

printf '\nSUITE RESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = "0" ] || exit 1
[ "$PASS" -gt 0 ] || { echo "no cases ran" >&2; exit 1; }
exit 0
