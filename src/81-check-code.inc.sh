# ------------------------------------------------------------- --check-code --
#
# The offline validator for a setup code somebody ELSE minted.
#
# Why it exists. A gateway that supports Conduck natively mints its own
# `conduck-setup:v1:…` code instead of running this wizard, and hands it to a
# phone. A wrong code either imports and then fails in the app, or is refused on
# import with nothing more than "this setup code is damaged" — and neither tells
# the builder what to fix. This command reads ONE code, grades it against the
# rules the app applies on import (PAYLOAD.md, every one of them) plus one rule
# the app does NOT apply, and names the first rule it breaks as a fixed category
# a script can key on.
#
# The one extra rule, and why this validator is stricter than the importer by
# design. A code minted BY a gateway is a code for a PHONE, and a phone cannot
# reach an address that only names "this machine": loopback (127.0.0.0/8, ::1),
# the unspecified address (0.0.0.0, ::) and `localhost` in every spelling all
# resolve to whichever device is asking. The app still imports such a code on
# purpose — Conduck on the same Mac as its gateway is a real setup, and 127.0.0.1
# is its correct address — so refusing it here is not app parity, it is a
# statement about who is minting. The category names the fact:
# address-only-reachable-from-the-gateway-itself. url_is_self_only_host is the
# whole of that tier, and it is not part of url_is_local_host for exactly this
# reason. It reads every spelling the platform's own resolver reads — decimal,
# octal, hex and short IPv4 forms, long, zero-padded, IPv4-mapped and
# IPv4-compatible IPv6 forms — because a tier that recognised only `127.0.0.1`
# would be bypassed by exactly the codes it exists to refuse.
#
# Where else it is stricter than the app, on purpose and by policy rather than
# by Foundation's rules — each is the safe direction for a tool that can only
# refuse, and MANUAL.md names every one of them: base64 must be padded exactly
# (the app re-pads a short one and, its decoder ignoring trailing `=`, imports a
# long one — measured; the syntax is graded here explicitly, because python's own
# decoder forgives excess padding on the interpreter macOS ships and refuses it
# on a newer one, and a verdict must not depend on which python3 is on PATH);
# `gateway.auth` must be written, and must be bearer or none (the app
# reads a missing or unknown value as bearer); a token or credential may carry
# no control character; a key may not appear twice in one object (the app's
# parser keeps one of the two — this validator will not bet on which); a JSON
# number may not be WRITTEN in more than CHECK_CODE_MAX_NUMBER_CHARS characters
# (the only number in a v1 code is `v`, and a literal that long cannot be a
# version; Foundation's parser has a limit of its own on the length of an
# integer literal — measured: 165 digits parse, 166 do not, while every
# exponent form parses — and the validator, which can only refuse, stops well
# short of it rather than model an irregular boundary. The VALUE is not
# bounded: a 39-digit integer under an ignored key imports, and is graded
# valid); and an address is held to pairing_url_shape_ok's grammar, which
# --emit-code applies to its own --url before it mints, so the reference minter
# and this validator agree by construction. Three more shapes the app imports
# and then misreads or quietly repairs are refused here: a gateway URL ending
# in /v1 (the app appends /v1/… itself and would request /v1/v1/…; --emit-code
# strips the tail before it mints), a token under auth none (the app drops
# it), and JSON null for a conditional field (the app reads null as absent;
# PAYLOAD.md says omitted, not null).
#
# What it deliberately does NOT do:
#   * send a request or read saved state — connectivity and certificate trust are
#     the checks' job, and every pass line says both are unchecked;
#   * print the code, the token, the credential or either URL back — the code IS
#     the key, and a verdict that quoted it would put the key in every log that
#     captured the run. Every failure line names a FIELD, never a value;
#   * repair its input — no re-padding of base64 (the app re-pads; PAYLOAD.md says
#     padded), nothing trimmed inside the code, no byte dropped on the way in —
#     because a validator that fixed what it graded would pass codes that do not
#     exist. Whitespace AROUND the line comes off, exactly as the app takes it off
#     on paste, with the app's own whitespace set;
#   * take the code on argv — argv is readable by every process on the host via
#     ps, the same reason there is no --token flag. stdin (one line) or the
#     hidden prompt, and validate_cli refuses `--check-code <code>` at exit 2;
#   * write anything — no file, no saved state, and nothing carrying the code or
#     an address ever passes through a here-document, because bash 3.2 (the macOS
#     system shell) spools every here-document to a file under /var/tmp. The one
#     here-document left in this module is the grader's own program text;
#   * trace — run_check_code switches bash's own xtrace off before the code is
#     read and back on when it returns, so `bash -x` shows the dispatch and never
#     the code, the base64 or an address crossing a command substitution. That
#     covers the code this command READS; the argument parser runs before it and
#     is outside the promise — a code or an address put on argv by mistake is
#     traced by bash as the loop walks it, before the refusal fires, exactly as
#     `ps` already shows it (which is the reason the code is never an argument).
#
# It reuses the address helpers every minter in this tool applies —
# url_has_userinfo, pairing_url_shape_ok, url_is_local_host, doctor_accept_url —
# the URL-text rule they share (PAIRING_URL_TEXT_PY: python so the locale cannot
# change its answer, and a fixed byte range so the interpreter's Unicode tables
# cannot either) and the app-mirror display-text rule --emit-code grades names
# and model ids with, so there is no second interpretation of any rule in here: a
# change to one of them reaches this command without anybody remembering to.
#
# Output contract — a script keys on the FIRST line of stdout and the exit status:
#   pass    stdout "valid: …"                                     exit 0
#   fail    stdout "invalid: <category>" + ONE plain-English line  exit 1
#   usage   stderr "Usage error: …" — a code on argv, a stray flag  exit 2
#   nothing to grade — empty stdin, EOF or Enter at the prompt, no python3:
#           stderr "Error: …", no verdict line                     exit 1
#   q at the hidden prompt — the stop notice goes to stderr        exit 3
# The categories — a fixed vocabulary, one kebab-case token per verdict
# (MANUAL.md § "Validate a setup code" is the reader's copy, states the order a
# code is graded in, and the suite asserts the two lists agree):
#   payload-too-large · not-a-setup-code · unsupported-version · malformed-base64
#   · malformed-json · number-literal-too-long · missing-required-field
#   · field-wrong-type · null-instead-of-omitted · field-value-not-allowed
#   · bearer-token-missing · keyless-code-carries-token · custom-name-missing
#   · text-too-long · control-characters-in-text · url-userinfo-present
#   · url-scheme-not-allowed · url-host-invalid · gateway-url-ends-in-v1
#   · address-only-reachable-from-the-gateway-itself
#   · plain-http-host-not-local-only · file-server-url-invalid

# The bound on one code, in BYTES, applied BEFORE anything is decoded: stdin is
# read no further than this, and a longer line is refused as payload-too-large
# rather than handed to base64 and JSON. Bytes and not characters, because the
# two shells this runs on count differently (bash 3.2's `read -n` counts bytes,
# `${#var}` counts characters) and a bound that counted one while reading the
# other could read a line partway and grade the part. A real code runs 380-550
# bytes, a QR cannot carry more than ~2,950 bytes at all, and the longest
# legitimate paste — two long URLs, a JWT-sized key and a file credential — stays
# under a quarter of this.
CHECK_CODE_MAX_BYTES=8192
# How far past its own allowance the intake reads an over-bound line before it
# stops, in BYTES. An over-bound line is drained to its newline so a caller sharing
# the descriptor reads the NEXT line as the next code — but a producer that never
# sends a newline and never closes the pipe would hold that drain forever, so it
# is bounded. At the bound the drain stops, the descriptor is left mid-line, and
# the verdict is payload-too-large as it already was: a line this long is not a
# paste, and a tail left to the caller is the lesser harm against a command that
# never returns. Four times the line bound — the shared-pipe case in the suite
# drains a line of twice the bound in full, and nothing legitimate comes near
# either.
CHECK_CODE_MAX_DRAIN_BYTES=32768
# The bound on one JSON number LITERAL, in characters of the literal as written
# (sign, digits, point and exponent included), applied by the parser as it reads
# — anywhere in the document, ignored keys included. The only number a v1 code
# carries is `v`, so a literal past this is never a version; and Foundation's own
# parser refuses an integer literal past a limit of its own (measured on the app's
# toolchain: a 165-digit integer parses, a 166-digit one does not; every exponent
# form parses, and only a non-finite result is refused — the finite rule below).
# That boundary is irregular and is not modelled here: the validator, which can
# only refuse, stops well short of it. It bounds the LITERAL and never the value —
# a 39-digit integer is graded valid, because the app imports it.
CHECK_CODE_MAX_NUMBER_CHARS=40
CHECK_CODE_LINE=""

# The verdict for a code that breaks a rule: the category line a script keys on,
# then ONE sentence for the person, naming a field and never a value. Exits 1 — the
# status this tool gives every completed check that failed.
check_code_verdict() { # check_code_verdict <category> <plain-English line>
  printf 'invalid: %s\n%s\n' "$1" "$2"
  exit 1
}

# The two- or three-line answer a helper prints, split into CC_L1 CC_L2 CC_L3 by
# parameter expansion and nothing else. Not `read` from a here-document: bash 3.2
# writes every here-document to a file under /var/tmp before reading it back,
# and these lines carry the code and both addresses. A missing line is empty.
CC_L1=""; CC_L2=""; CC_L3=""
check_code_split() { # check_code_split <text> -> CC_L1 CC_L2 CC_L3
  local s="$1" nl=$'\n'
  CC_L1="${s%%"$nl"*}"; s="${s#"$CC_L1"}"; s="${s#"$nl"}"
  CC_L2="${s%%"$nl"*}"; s="${s#"$CC_L2"}"; s="${s#"$nl"}"
  CC_L3="${s%%"$nl"*}"
}

# The file server's address folds every shape defect into ONE category, because
# the fix is the same edit whichever rule it broke and the sentence names the rule
# anyway. The self-only tier keeps its own name on BOTH URLs: it is the one rule
# the app does not apply, and a builder has to be able to see that it is this
# validator's verdict and not the importer's.
check_code_url_refuse() { # check_code_url_refuse <gateway|file-server> <category> <why>
  local category="$2"
  if [ "$1" = "file-server" ] && [ "$category" != "address-only-reachable-from-the-gateway-itself" ]; then
    category="file-server-url-invalid"
  fi
  check_code_verdict "$category" "$3"
}

# Grade one address with the helpers the minters use, in an order that names the
# FIRST rule it breaks. Every step is a call into an existing helper; nothing here
# reads a host on its own.
check_code_grade_url() { # check_code_grade_url <gateway|file-server> <url>
  local which="$1" url="$2" label rest authority scheme=""
  case "$which" in gateway) label="gateway.url" ;; *) label="fileServer.url" ;; esac
  # Userinfo first, on both schemes, before the scheme is graded — the order
  # doctor_accept_url keeps, for its reason: http://192.168.1.1@evil.example is a
  # REMOTE host wearing a private address as a username.
  if url_has_userinfo "$url"; then
    check_code_url_refuse "$which" url-userinfo-present "$label carries a user:password@ part. A credential never rides inside an address — the app refuses the whole code over it."
  fi
  case "$url" in
    [Hh][Tt][Tt][Pp][Ss]://*) scheme=https ;;
    [Hh][Tt][Tt][Pp]://*)     scheme=http ;;
    *) check_code_url_refuse "$which" url-scheme-not-allowed "$label must start with https://, or with http:// toward an address only the local network reaches." ;;
  esac
  rest="${url#*://}"
  authority="${rest%%[/?#]*}"
  # The ONE address grammar this tool holds a code's URL to — the same call
  # --emit-code makes before it mints, so a code this tool printed can never be a
  # code this tool refuses. Stricter than the app's URL parser on purpose (an
  # underscore, a non-ASCII label, port 0 or 99999, a space in the path are all
  # read by the app and refused here) — the safe direction for a tool that can
  # only ever refuse. (The structural pass already refused an address that is not
  # one unbroken line of visible ASCII text, 0x21-0x7E, or whose bracketed literal
  # is not an IPv6 address.
  # A zone id on that literal is admissible in RFC 6874's `%25` spelling only.)
  if ! pairing_url_shape_ok "$url"; then
    check_code_url_refuse "$which" url-host-invalid "$label has no usable host: it needs a hostname of letters, digits, dots and hyphens (or a bracketed IPv6 literal, with any zone id spelled %25zone), an optional :port in 1-65535, and nothing else before the path."
  fi
  if url_is_self_only_host "$authority"; then
    check_code_url_refuse "$which" address-only-reachable-from-the-gateway-itself "$label names the machine that is asking — loopback, the unspecified address, or localhost, in any spelling — so on a phone it names the phone. Use the address other devices reach the gateway on. (The app itself still imports such a code, for Conduck on the same Mac as its gateway.)"
  fi
  if [ "$scheme" = "http" ] && ! url_is_local_host "$authority"; then
    check_code_url_refuse "$which" plain-http-host-not-local-only "$label is plain http toward an address the app will not send an unencrypted request to. $URL_PLAIN_HTTP_HINT"
  fi
  # The gateway's own rule, LAST so every rule the app applies is named first:
  # a /v1 tail (gateway_url_ends_in_v1, beside pairing_url_shape_ok — --emit-code
  # refuses the same tail before it mints).
  if [ "$which" = "gateway" ] && gateway_url_ends_in_v1 "$url"; then
    check_code_url_refuse "$which" gateway-url-ends-in-v1 "$label ends in /v1 (or /v1/models, /v1/chat/completions). The app appends /v1/… itself, so write the base address the tail hangs off."
  fi
  # The gate every minter in this tool applies, as the last word. Everything above
  # only names WHICH rule an address breaks; this is the rule.
  doctor_accept_url "$url" >/dev/null 2>&1 ||
    check_code_url_refuse "$which" url-host-invalid "$label is not an address this tool would mint a code for."
  return 0
}

# The structural pass: base64, JSON, every field rule PAYLOAD.md states, and the
# app-mirror display-text rule, in python3 — the interpreter this tool already
# requires and the one --emit-code builds the payload with. It answers on THREE
# LINES so the shell never has to split a value: "ok" / gateway URL / file-server
# URL (empty when there is no lane), or "fail" / category / plain-English line.
# The two URLs are the only values that cross back into the shell, and both are
# refused here if they carry whitespace or a control character, so a value can
# never span or forge a line. Nothing else — not the token, not the credential, not
# a name — leaves this process, and no failure line quotes a value.
#
# It also walks the WHOLE document — ignored keys included — for what the app's
# parser refuses before a single field is read: a string carrying a lone
# surrogate, a number that is not finite, nesting past Foundation's own limit —
# and, as it parses, a number literal written in more characters than
# CHECK_CODE_MAX_NUMBER_CHARS, the validator's own bound short of Foundation's.
# Unknown keys are ignored, as PAYLOAD.md promises, but "ignored" means "not
# read", never "not parsed" — and a key written twice in one object is refused
# wherever it sits, because the two parsers involved do not agree on which of the
# two values wins and a validator must not guess.
#
# The base64 rides the environment, as the token rides it into
# build_pairing_payload_json: readable only by this user's own processes, and gone
# when the interpreter exits. The interpreter's stderr is closed off: a traceback
# is not a verdict, and the shell reports an empty answer as the fixed runtime
# failure it is.
check_code_grade_payload() { # check_code_grade_payload <base64> -> three lines (see above)
  CC_B64="$1" CC_NAME_MAX="$PAYLOAD_NAME_MAX_SCALARS" CC_MODEL_MAX="$PAYLOAD_MODEL_MAX_SCALARS" \
  CC_NUMBER_MAX="$CHECK_CODE_MAX_NUMBER_CHARS" \
  PAYLOAD_DISPLAY_TEXT_PY="$PAYLOAD_DISPLAY_TEXT_PY" PAIRING_URL_TEXT_PY="$PAIRING_URL_TEXT_PY" python3 - <<'PY' 2>/dev/null
import base64, binascii, ipaddress, json, os, re, sys

exec(os.environ["PAYLOAD_DISPLAY_TEXT_PY"])   # grade_display_text(text, cap) — the app's rule, shared with --emit-code
exec(os.environ["PAIRING_URL_TEXT_PY"])       # url_text_ok(s) — the URL-text rule, shared with --emit-code (pairing_url_text_ok)
NAME_MAX = int(os.environ["CC_NAME_MAX"])
MODEL_MAX = int(os.environ["CC_MODEL_MAX"])
NUMBER_MAX = int(os.environ["CC_NUMBER_MAX"])   # CHECK_CODE_MAX_NUMBER_CHARS — the literal, never the value
MISSING = object()
# Foundation's JSONSerialization stops at 512 nested containers (measured: 512
# nested objects parse, 513 do not; a chain of arrays is allowed one level more,
# which this bound does not extend to them — one level of over-refusal on a shape
# no code has, in the safe direction). A real code nests two levels. Refusing
# here is also what keeps a hostile line out of the interpreter's own recursion
# limit, which json.loads reports as RecursionError below.
MAX_DEPTH = 512

def fail(category, why):
    sys.stdout.write("fail\n%s\n%s\n" % (category, why))
    raise SystemExit(0)

def credential_ok(s):
    # credential_value_safe's rule: non-empty, every character printable. A control
    # character in a key is never deliberate — it is a newline or a tab picked up by
    # however the key was copied — and no request carrying it can succeed.
    return bool(s) and all(c.isprintable() for c in s)

# url_text_ok (shared, above): an address is one unbroken line of visible ASCII
# text, 0x21-0x7E. This is what keeps the value on one line when it crosses back
# to the shell, and it is one of the named places this validator is stricter than
# the app's URL parser, which percent-encodes a space and reads a non-ASCII label
# rather than refuse either.

def url_authority_ok(s):
    # A bracketed literal has to BE an IPv6 address, with nothing but an optional
    # :port after the bracket — URL(string:) returns nil for `[fd00]` and for
    # `[fd00::1]junk]:443`, and the shell helpers, which read only the first
    # hextet, would otherwise pass both. Everything else about the authority is the
    # shell's to grade, in the documented order; userinfo included, which is why an
    # `@` steps aside here.
    if "://" not in s:
        return True
    authority = re.split(r"[/?#]", s.split("://", 1)[1], 1)[0]
    if "@" in authority or not authority.startswith("["):
        return True
    m = re.match(r"\[([^\]]*)\](?::([0-9]{1,5}))?$", authority)
    if m is None:
        return False
    literal = m.group(1).split("%", 1)[0]
    try:
        ipaddress.IPv6Address(literal)
    except ValueError:
        return False
    return True

def get(d, key):
    return d.get(key, MISSING)

def display_field(label, text, cap, empty_category, empty_why):
    verdict = grade_display_text(text, cap)
    if verdict == "ok ":
        if empty_category:
            fail(empty_category, empty_why)
        return
    if verdict.startswith("long "):
        fail("text-too-long", "%s is over %d characters once trimmed; the app refuses the whole code over it." % (label, cap))
    if verdict.startswith("hostile "):
        fail("control-characters-in-text", "%s carries a control or text-direction scalar (%s); the app refuses the whole code over it." % (label, verdict.split()[1]))

# The base64 syntax, graded here and not left to the decoder: a length that is a
# multiple of four, the standard alphabet, and at most two `=` and only at the
# end. b64decode(validate=True) refuses a wrong alphabet on every interpreter but
# forgives EXCESS padding on python 3.9 — the /usr/bin/python3 macOS ships — and
# refuses it on 3.11+, so a verdict that leaned on the decoder changed with the
# interpreter on PATH. (The app imports an over-padded code — Foundation's
# decoder ignores a run of trailing `=` — so this is a policy refusal, stricter
# than the app: the padding rule is exact, and a minter that emits a stray `=`
# has a bug worth naming.)
b64 = os.environ["CC_B64"]
if len(b64) % 4 != 0 or re.match(r"^[A-Za-z0-9+/]+={0,2}$", b64) is None:
    fail("malformed-base64", "The part after conduck-setup:v1: is not standard base64: one unwrapped line, the + / alphabet, and = padding to a multiple of four — no fewer and no more; this validator does not re-pad.")
try:
    raw = base64.b64decode(b64, validate=True)
except (binascii.Error, ValueError):
    fail("malformed-base64", "The part after conduck-setup:v1: is not standard base64: one unwrapped line, the + / alphabet, and = padding to a multiple of four — no fewer and no more; this validator does not re-pad.")
try:
    text = raw.decode("utf-8")
except UnicodeDecodeError:
    fail("malformed-json", "The payload decodes, but it is not UTF-8 text.")

def no_constants(name):
    raise ValueError(name)

# Every object in the document, ignored ones included, is built here so a
# repeated key is seen before either value can win. The decoder hands over keys
# already unescaped, so "url" and "url" are the same key here as they are to
# the app. The sentence names the fact and never the key.
def no_repeated_keys(pairs):
    built = {}
    for key, value in pairs:
        if key in built:
            fail("malformed-json", "A key appears twice in one object. The app's parser keeps one of the two values and this validator will not guess which, so the whole code is refused — write every key once.")
        built[key] = value
    return built

# Every number in the document, ignored keys included, is bounded as WRITTEN —
# the parse hooks receive the literal text, so the length is graded before the
# value exists. The value itself is not bounded (the app imports a 39-digit
# integer, and refusing it would refuse a code that imports); the LITERAL is,
# because the only number a v1 code carries is `v`, and Foundation's own parser
# refuses an integer literal past a limit of its own that this bound stays well
# inside (the constant's comment has the measurement).
def number_literal(literal, make):
    if len(literal) > NUMBER_MAX:
        fail("number-literal-too-long", "A number in the payload is written in more than %d characters. The only number a conduck-setup:v1 code carries is v, and the app's parser has a limit of its own on a literal that long, so it is refused here first." % NUMBER_MAX)
    return make(literal)

try:
    obj = json.loads(text, parse_constant=no_constants, object_pairs_hook=no_repeated_keys,
                     parse_int=lambda s: number_literal(s, int),
                     parse_float=lambda s: number_literal(s, float))
except (ValueError, RecursionError):
    fail("malformed-json", "The payload does not parse as JSON.")
if not isinstance(obj, dict):
    fail("malformed-json", "The payload is JSON, but not a JSON object.")

# Everything in the document, ignored keys included, has to be JSON the app's
# parser accepts. Walked with an explicit stack so the walk itself cannot run out
# of interpreter recursion on the input it is refusing. Integer VALUES are not
# bounded here: Foundation represents an integer of any size the literal bound
# above lets through (measured, 20 digits and beyond), so bounding the value would
# refuse a code the app imports.
stack = [(obj, 1)]
while stack:
    node, depth = stack.pop()
    # Containers are what nest; a scalar one level inside the deepest allowed
    # container is fine, and counting it would refuse a document the app takes.
    if depth > MAX_DEPTH and isinstance(node, (dict, list)):
        fail("malformed-json", "The payload nests deeper than the app's parser accepts (%d levels), so the app refuses it." % MAX_DEPTH)
    if isinstance(node, dict):
        items = list(node.items())
        for k, v in items:
            stack.append((k, depth))
            stack.append((v, depth + 1))
    elif isinstance(node, list):
        for v in node:
            stack.append((v, depth + 1))
    elif isinstance(node, str):
        try:
            node.encode("utf-8")
        except UnicodeEncodeError:
            fail("malformed-json", "A string in the payload carries a lone surrogate; the app's parser refuses it.")
    elif isinstance(node, float):
        if node != node or node in (float("inf"), float("-inf")):
            fail("malformed-json", "A number in the payload is not finite; the app's parser refuses it.")

# v — present, a JSON integer, and 1. The app reads a missing v as corruption and
# any other value as a version it cannot import.
v = get(obj, "v")
if v is MISSING:
    fail("missing-required-field", "v is missing.")
if isinstance(v, bool) or not isinstance(v, int):
    fail("field-wrong-type", "v is not a JSON integer.")
if v != 1:
    fail("unsupported-version", "v is not 1 — this validator grades conduck-setup:v1 only.")

gw = get(obj, "gateway")
if gw is MISSING:
    fail("missing-required-field", "gateway is missing.")
if not isinstance(gw, dict):
    fail("field-wrong-type", "gateway is not a JSON object.")

kind = get(gw, "kind")
if kind is MISSING:
    fail("missing-required-field", "gateway.kind is missing.")
if not isinstance(kind, str):
    fail("field-wrong-type", "gateway.kind is not a string.")
if kind not in ("openclaw", "hermes", "custom"):
    fail("field-value-not-allowed", "gateway.kind is not openclaw, hermes or custom.")

url = get(gw, "url")
if url is MISSING:
    fail("missing-required-field", "gateway.url is missing.")
if not isinstance(url, str):
    fail("field-wrong-type", "gateway.url is not a string.")
if not url_text_ok(url):
    fail("url-host-invalid", "gateway.url is empty, or is not one unbroken line of visible ASCII text — it carries a space, a line break, a control character or a character outside ASCII.")
if not url_authority_ok(url):
    fail("url-host-invalid", "gateway.url has a bracketed host that is not a valid IPv6 literal, or something other than an optional :port after the bracket.")

# auth — PAYLOAD.md names two values and says token rides only under bearer. The
# app reads a missing OR unknown auth as bearer (fail closed); a native minter is
# held to writing one of the two, because a code that relies on that default
# reads as keyless to everyone who inspects it.
auth = get(gw, "auth")
if auth is MISSING:
    fail("missing-required-field", "gateway.auth is missing — write bearer or none.")
if not isinstance(auth, str):
    fail("field-wrong-type", "gateway.auth is not a string.")
if auth not in ("bearer", "none"):
    fail("field-value-not-allowed", "gateway.auth is not bearer or none.")
if auth == "bearer":
    token = get(gw, "token")
    if token is MISSING or token is None:
        fail("bearer-token-missing", "gateway.auth is bearer but gateway.token is missing — the app never imports an unauthenticated bearer gateway.")
    if not isinstance(token, str):
        fail("field-wrong-type", "gateway.token is not a string.")
    if token == "":
        fail("bearer-token-missing", "gateway.auth is bearer but gateway.token is empty — the app never imports an unauthenticated bearer gateway.")
    if not credential_ok(token):
        fail("control-characters-in-text", "gateway.token carries a control character — almost always a newline or tab picked up when the key was copied.")
# A token under auth=none is dropped by the app; a native minter is held to not
# writing one, because a code that carries a key it says it does not use reads
# as either a wrong auth or a leaked key to anyone who inspects it.
if auth == "none" and "token" in gw:
    fail("keyless-code-carries-token", "gateway.auth is none but gateway.token is present. A keyless code carries no token — leave the key out, or write auth bearer.")

# name — required, non-empty once trimmed, and display-clean for a custom gateway;
# ignored by the app for the two builtin kinds, so not graded there.
if kind == "custom":
    name = get(gw, "name")
    if name is MISSING or name is None:
        fail("custom-name-missing", "gateway.kind is custom but gateway.name is missing — the app shows a custom gateway by its name.")
    if not isinstance(name, str):
        fail("field-wrong-type", "gateway.name is not a string.")
    display_field("gateway.name", name, NAME_MAX, "custom-name-missing",
                  "gateway.kind is custom but gateway.name is empty once trimmed — the app shows a custom gateway by its name.")

# model — an optional hint. A non-string degrades to nil in the app and an empty
# one is an absent hint; a string is held to the display rule. null is refused:
# the app reads it as absent, and PAYLOAD.md says a conditional field is
# omitted, never null — the same rule the delivery fields and transport get.
NULL_WHY = "%s is null. A conditional field is omitted, never null — the app reads null as absent, and a native minter is held to leaving the key out."
model = get(gw, "model")
if model is None:
    fail("null-instead-of-omitted", NULL_WHY % "gateway.model")
if model is not MISSING and isinstance(model, str):
    display_field("gateway.model", model, MODEL_MAX, None, None)

# fileServer — optional as a whole; when the key is present at all (null included)
# it must be an object carrying an address and a non-empty credential. The three
# delivery hints degrade to unstated on a wrong type, as they do in the app.
fs_url = ""
fs = get(obj, "fileServer")
if fs is not MISSING:
    if not isinstance(fs, dict):
        fail("field-wrong-type", "fileServer is present but is not a JSON object — omit the key entirely for a gateway with no file lane.")
    fs_url = get(fs, "url")
    if fs_url is MISSING:
        fail("missing-required-field", "fileServer.url is missing.")
    if not isinstance(fs_url, str):
        fail("field-wrong-type", "fileServer.url is not a string.")
    if not url_text_ok(fs_url):
        fail("file-server-url-invalid", "fileServer.url is empty, or is not one unbroken line of visible ASCII text — it carries a space, a line break, a control character or a character outside ASCII.")
    if not url_authority_ok(fs_url):
        fail("file-server-url-invalid", "fileServer.url has a bracketed host that is not a valid IPv6 literal, or something other than an optional :port after the bracket.")
    cred = get(fs, "credential")
    if cred is MISSING or cred is None:
        fail("missing-required-field", "fileServer.credential is missing — a file lane always carries its credential.")
    if not isinstance(cred, str):
        fail("field-wrong-type", "fileServer.credential is not a string.")
    if cred == "":
        fail("missing-required-field", "fileServer.credential is empty — a file lane always carries its credential.")
    if not credential_ok(cred):
        fail("control-characters-in-text", "fileServer.credential carries a control character — almost always a newline or tab picked up when it was copied.")
    for key in ("folderCapable", "autoDeliver", "filenamePolicy"):
        if key in fs and fs[key] is None:
            fail("null-instead-of-omitted", NULL_WHY % ("fileServer." + key))

# transport is informational and any value, or none, imports — null excepted,
# for the rule above. Unknown keys anywhere are ignored — the tolerant decode
# PAYLOAD.md promises.
if "transport" in obj and obj["transport"] is None:
    fail("null-instead-of-omitted", NULL_WHY % "transport")
sys.stdout.write("ok\n%s\n%s\n" % (url, fs_url))
PY
}

# The intake: one line of bytes, bounded before it is read whole, with nothing
# dropped and nothing repaired. Bash cannot do this on its own — its `read` counts
# bytes on one shell and characters on another, and it silently discards a NUL —
# so the line goes through python3 from whichever source it came. Answers with two
# lines: a status word, then the line trimmed with the app's own whitespace set
# (payload_trim, shared with the display-text rule).
#   ok · too-large · nul · not-utf8 · empty
#   and, from the hidden prompt only: explain · quit · eof
#
# One byte per read(2), never a buffered readline: a buffered reader drains
# whatever the pipe holds past the newline, and a caller that shares its stdin
# with this command would lose everything after the code. This reads up to the
# bound plus the two bytes a CRLF ending may add and one to prove an overflow — a
# line that fills the whole allowance without ending is over the bound whatever
# follows it — and not one byte past the newline. A line over the bound is then
# read to ITS newline (or end of input) and discarded, on the pipe exactly as at
# the prompt: a refusal that abandoned the line partway would leave its tail in
# the pipe, and a caller reading the next code from the same descriptor would
# read that tail as the next code. The drain is bounded by
# CHECK_CODE_MAX_DRAIN_BYTES: a line that kept coming without a newline would
# otherwise hold this command for as long as it came, so past that many further
# bytes the drain stops and the refusal is payload-too-large as it already was.
# On a pipe the rest of that line is then left to the caller; at the prompt it is
# flushed from the terminal's input queue. The bound is on bytes, not time: a
# producer that goes silent mid-line without closing the pipe holds the read, as
# it would hold the first read of any line.
#
# With a prompt (stdin is a terminal), the same program is the prompt: it puts
# the terminal in non-canonical mode with echo off and reads the line itself, so
# the bytes reach the grader exactly as pasted. bash's `read -s` — ask_secret —
# would drop a NUL before anything here could see it, and the terminal's
# canonical line editor would cap a paste at 1,024 bytes on macOS, under this
# command's own bound; so this is the one prompt in the tool that does not go
# through ask_secret, and it keeps the same three controls: Enter on nothing
# stops, i explains, q stops the run. Backspace and DEL take a byte back, ^U the
# whole line, ^D on an empty line is end of input (^C still interrupts — ISIG
# stays on). Software flow control (IXON) is off for the read as well: with it
# on, a ^S or ^Q byte inside a paste is eaten by the line discipline — the first
# also freezes the terminal until the second — and the code would be graded with
# a byte missing; restored with everything else in the same finally. Whatever
# the terminal still holds once the line is read — a paste that carried more
# than one line, or the tail of an over-bound one past the drain bound — plus
# whatever arrives in a short quiet period after it (a paste an emulator hands
# over in chunks) is discarded before the terminal is handed back, so no byte
# pasted after the code lands at the shell prompt as a command; a chunk that
# arrives later than that is beyond this command. The prompt text
# and the newline that closes the hidden line go to the terminal directly; the
# interpreter's stderr stays closed off.
#
# `python3 -c`, not a heredoc: the line arrives on the interpreter's stdin, so the
# program cannot (`python3 -` would read its own source from the same descriptor
# and find the pipe already at end of file).
check_code_intake() { # check_code_intake [prompt] — stdin -> two lines: <status> / <trimmed line>
  CC_MAX="$CHECK_CODE_MAX_BYTES" CC_MAX_DRAIN="$CHECK_CODE_MAX_DRAIN_BYTES" CC_PROMPT="${1:-}" PAYLOAD_DISPLAY_TEXT_PY="$PAYLOAD_DISPLAY_TEXT_PY" python3 -c '
import os, sys
exec(os.environ["PAYLOAD_DISPLAY_TEXT_PY"])
limit = int(os.environ["CC_MAX"])
drain_limit = int(os.environ["CC_MAX_DRAIN"])
prompt = os.environ["CC_PROMPT"]

def answer(status, line=""):
    sys.stdout.write("%s\n%s\n" % (status, line))
    raise SystemExit(0)

def read_line(fd, hidden):
    # -> (bytes, how) where how is line / eof / over
    data = bytearray()
    while True:
        if len(data) > limit + 2:
            return bytes(data), "over"
        b = os.read(fd, 1)
        if not b:
            return bytes(data), "eof"
        if b == b"\n":
            return bytes(data), "line"
        if hidden:
            if b in (b"\x7f", b"\x08"):
                del data[-1:]
                continue
            if b == b"\x15":
                del data[:]
                continue
            if b == b"\x04":
                return bytes(data), "eof"
        data += b

def drain_line(fd):
    # -> True when the drain stopped at its bound, False at the newline or at
    # end of input. The rest of an over-bound line, so the descriptor is left at
    # the start of the NEXT line — and no further than drain_limit bytes, so a
    # line that keeps coming cannot hold this read for as long as it comes. Past
    # the limit the descriptor is left mid-line; the verdict is payload-too-large
    # either way.
    left = drain_limit
    while left > 0:
        b = os.read(fd, 1)
        if not b or b == b"\n":
            return False
        left -= 1
    return True

def drain_quiet(fd, quiet, limit):
    # Whatever else arrives within `quiet` seconds of the last byte, for at
    # most `limit` seconds in all: a paste the emulator hands over in chunks
    # lands after the newline that ended the line, and a chunk that arrived
    # once this process is gone would reach the shell instead. Discarded.
    end = time.monotonic() + limit
    while time.monotonic() < end:
        r, _, _ = select.select([fd], [], [], quiet)
        if not r or not os.read(fd, 4096):
            return

if prompt:
    import select, signal, termios, time
    fd = 0
    try:
        tty = os.open("/dev/tty", os.O_WRONLY)
    except OSError:
        tty = 2
    old = termios.tcgetattr(fd)
    hidden = termios.tcgetattr(fd)
    hidden[0] = hidden[0] & ~termios.IXON
    hidden[3] = hidden[3] & ~(termios.ECHO | termios.ICANON)
    hidden[6][termios.VMIN] = 1
    hidden[6][termios.VTIME] = 0
    # SIGTERM and SIGHUP unwind through the finally below instead of ending the
    # process with echo and canonical mode still off — which would leave the
    # shell that ran this typing blind until `stty sane`. The signal is re-raised
    # with its default disposition once the terminal is back, so the exit status
    # is the one the signal gives. (SIGINT already unwinds: KeyboardInterrupt.)
    class Stop(Exception):
        pass
    def on_signal(signo, frame):
        raise Stop(signo)
    for signo in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signo, on_signal)
    # Armed BEFORE the prompt shows, so a paste that answers the prompt the
    # moment it appears is read here and never by the canonical line editor.
    # TCSANOW: a paste that arrived earlier still stays queued.
    termios.tcsetattr(fd, termios.TCSANOW, hidden)
    os.write(tty, prompt.encode("utf-8"))
    try:
        try:
            data, how = read_line(fd, True)
            if how == "over" and drain_line(fd):
                # The drain hit its bound with the paste still queued: discard
                # what the terminal holds, so it does not land at the shell
                # prompt once the terminal is handed back below.
                try:
                    termios.tcflush(fd, termios.TCIFLUSH)
                except termios.error:
                    pass
            drain_quiet(fd, 0.1, 1.0)
        finally:
            # Unconditional, and BEFORE the mode is restored: switching back to
            # canonical mode re-reads whatever is still queued, and anything
            # pasted after the first line would then reach the shell as input.
            try:
                termios.tcflush(fd, termios.TCIFLUSH)
            except termios.error:
                pass
            termios.tcsetattr(fd, termios.TCSANOW, old)
            try:
                os.write(tty, b"\n")
            except OSError:
                pass
    except Stop as stop:
        signo = stop.args[0]
        signal.signal(signo, signal.SIG_DFL)
        os.kill(os.getpid(), signo)
        raise SystemExit(128 + signo)
    if how == "eof":
        answer("eof")
    if data in (b"i", b"I"):
        answer("explain")
    if data in (b"q", b"Q"):
        answer("quit")
else:
    data, how = read_line(0, False)
    if how == "over":
        drain_line(0)
if how == "line" and data.endswith(b"\r"):
    data = data[:-1]
if len(data) > limit:
    answer("too-large")
if b"\x00" in data:
    answer("nul")
try:
    line = data.decode("utf-8")
except UnicodeDecodeError:
    answer("not-utf8")
line = payload_trim(line)
if line == "":
    answer("empty")
answer("ok", line)
' 2>/dev/null
}

# `i` at the hidden prompt. A function rather than a catalogue id, because
# explain_prompt resolves a function name first and this panel belongs to the
# module that owns the prompt.
explain_check_code_paste() {
  explain_panel \
    "Paste the setup code you want checked" \
    "It is graded here, offline, against the rules the app applies on import — plus one: an address that only names this machine (loopback, 0.0.0.0, localhost) is refused, because the phone that scans the code cannot reach it." \
    "Reads the code hidden, decodes it, and prints one verdict line: valid, or invalid with the first rule it breaks. It sends nothing, saves nothing, and never prints the code, the key or an address back." \
    "" \
    "Nothing changes on this machine. A verdict of valid says nothing about whether the gateway answers or its certificate is trusted — run --check-adapter or --check-server against the address for that." \
    "The code is the whole conduck-setup:v1:… string — the text beside the QR. Nothing appears while you paste; that is deliberate. Enter with nothing pasted stops without checking anything."
}

# One code, from wherever it is: a hidden prompt when a person is at the keyboard,
# otherwise stdin. Either way the bytes go through check_code_intake, and stdout
# stays untouched until there is a verdict to put on it — the note a person sees
# before the prompt goes to stderr, the prompt itself to the terminal, because a
# captured stdout must begin with the verdict on the TTY path exactly as it does
# on the piped one (quit_run keeps that too: its stop notice goes to stderr for
# this command). CI=1 does not enter into it — there is no question here a
# machine would have to answer.
check_code_read() { # -> CHECK_CODE_LINE (trimmed), or a verdict, or a runtime failure
  local status prompt at_prompt=false
  CHECK_CODE_LINE=""
  if [ -t 0 ]; then
    at_prompt=true
    printf '\n  The code is read hidden and never shown again; a verdict names a rule, never a value.\n' >&2
    # The prompt line ask_secret would render, with the same control legend —
    # read by check_code_intake rather than ask_secret, for the reason its header
    # gives. The three controls are answered HERE, in the parent shell, where a q
    # can stop the run (exit 3) and EOF can die with the shared reason.
    prompt="  Paste the setup code to check (hidden) (Enter = stop, check nothing; $(control_keys false)): "
    while true; do
      status=$(check_code_intake "$prompt") || die "Could not read the code (python3 failed)."
      check_code_split "$status"
      case "$CC_L1" in
        explain) explain_prompt explain_check_code_paste >&2; continue ;;
        quit)    quit_run ;;
        eof)     die "$NO_ANSWER" ;;
      esac
      break
    done
  else
    status=$(check_code_intake) || die "Could not read the code (python3 failed)."
    check_code_split "$status"
  fi
  [ -n "$CC_L1" ] || die "Could not read the code (python3 printed nothing)."
  case "$CC_L1" in
    ok) CHECK_CODE_LINE="$CC_L2"; return 0 ;;
    too-large)
      check_code_verdict payload-too-large "The line is longer than $CHECK_CODE_MAX_BYTES bytes. A real code runs a few hundred; nothing past this bound is decoded." ;;
    nul)
      check_code_verdict not-a-setup-code "The line is not text — it carries a NUL byte — so it is not a setup code." ;;
    not-utf8)
      check_code_verdict not-a-setup-code "The line is not UTF-8 text, so it is not a setup code." ;;
    empty)
      if $at_prompt; then die "No code was pasted, so there is nothing to check."; fi
      die "No setup code arrived on stdin. Pipe exactly one line holding the code (bash conduck-connect.sh --check-code < code.txt) — never pass it as an argument, which is world-readable via ps." ;;
    *) die "Could not read the code (unexpected intake output)." ;;
  esac
}

run_check_code() {
  # python3 reads and decodes the payload. Named individually rather than through
  # preflight, which would additionally demand curl and openssl: this command opens
  # no socket and mints nothing, and refusing to grade a code on a box that lacks
  # the tools for setting one up would be the dead end --emit-code's own check
  # exists to avoid.
  need python3 || die "--check-code decodes the payload with python3, and this host doesn't have it."
  # bash's own trace off from here: under `bash -x` every command substitution
  # and assignment below would print the code, its base64 and both addresses to
  # stderr — the one channel a log captures. Restored on the way out, so a traced
  # run still shows everything that is not the code.
  local traced=false
  case "$-" in *x*) traced=true; set +x ;; esac
  check_code_read
  local line="$CHECK_CODE_LINE"
  case "$line" in
    conduck-setup:*) ;;
    *) check_code_verdict not-a-setup-code "The line does not start with conduck-setup: — it is not a setup code at all." ;;
  esac
  # <version> ":" <base64>. Base64 never contains a colon, so the first one is the
  # separator — the app splits it the same way.
  local body="${line#conduck-setup:}" version b64
  case "$body" in
    *:*) version="${body%%:*}"; b64="${body#*:}" ;;
    *)   version="$body"; b64="" ;;
  esac
  [ "$version" = "v$PAYLOAD_VERSION" ] ||
    check_code_verdict unsupported-version "The segment after conduck-setup: is not v$PAYLOAD_VERSION. This validator grades v$PAYLOAD_VERSION codes only — either the code names another version, or the prefix is mistyped."
  [ -n "$b64" ] ||
    check_code_verdict malformed-base64 "Nothing follows conduck-setup:v$PAYLOAD_VERSION: — the base64 payload is missing."

  local graded
  graded=$(check_code_grade_payload "$b64") || die "Could not grade the payload (python3 failed)."
  [ -n "$graded" ] || die "Could not grade the payload (python3 printed nothing)."
  check_code_split "$graded"
  case "$CC_L1" in
    fail) check_code_verdict "$CC_L2" "$CC_L3" ;;
    ok)   ;;
    *)    die "Could not grade the payload (unexpected grader output)." ;;
  esac
  check_code_grade_url gateway "$CC_L2"
  [ -z "$CC_L3" ] || check_code_grade_url file-server "$CC_L3"
  if $traced; then set -x; fi
  say "valid: meets the native-minting rules for conduck-setup:v$PAYLOAD_VERSION — connectivity and certificate trust are unchecked"
  return 0
}
