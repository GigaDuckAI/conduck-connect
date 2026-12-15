#!/usr/bin/env python3
"""fixture-adapter.py — known-good / deliberately-broken adapter for the doctor's
regression suite (run-checks-suite.sh). stdlib only, loopback only.

This is NOT a production adapter. It exists so every doctor check can be proven
to fail for its intended reason: `--mode good` (and the `single-model` /
`text-only` variants) must pass the deep doctor with exit 0, and every other
mode sabotages one specific behavior so the matching check goes red.

Usage:
    CONDUCK_TOKEN=<token> python3 fixture-adapter.py [--port 8499] [--mode good]

The token comes from $CONDUCK_TOKEN only (never argv). Binds 127.0.0.1 only.
Prints one "READY <port>" line on stdout when listening (the runner waits for
it). No request content is ever logged.

Modes ("good" behavior unless listed):
    good                 fully conformant; advertises TWO models; reads the
                         doctor's digit PNG deterministically (VERIFIED)
    single-model         advertises ONE model and IGNORES an unknown model id
                         (the contract's single-agent leniency branch)
    text-only            declines a CURRENT-turn image with 400 + code
                         "image_unsupported"; replaces EARLIER-message images
                         with the canonical disclosure and still answers
    open                 no auth at all (for the doctor's keyless-run path)
    auth-models-none-ok  /v1/models answers without any Authorization header
    auth-models-any-token /v1/models accepts a wrong bearer token
    auth-chat-none-ok    /v1/chat/completions answers without a token
    auth-chat-any-token  /v1/chat/completions accepts a wrong token
    auth-403             /v1/models answers 403 (not 401) to a missing token
    reject-no-drain      answers a rejection (401/404/405/406/early 400) without
                         consuming the request body AND keeps the connection
                         alive — the shape contract 1.4 forbids, and the bug
                         three of five clean-room adapter builds shipped
    reject-close         never drains either, but ends every rejection with
                         Connection: close — the contract's other allowed half,
                         and the one it recommends for 401. Must stay GREEN.
    models-bare-array    /v1/models returns a bare JSON array (no envelope)
    models-empty-data    /v1/models returns {"data": []}
    models-no-id         /v1/models entries carry no usable "id" string
    models-html          /v1/models returns an HTML page
    models-slow          /v1/models answers after 16s (over the app's 15s limit)
    app-success-2xx      models answers 203 and chat answers 201; valid for the
                         Apple app, deliberately invalid for the strict contract
    chat-success-201     models answers 200 and chat answers 201, isolating the
                         doctor's exact-200 response requirement on chat
    models-redirect-307  /v1/models redirects to a valid final models route
    chat-redirect-308    chat redirects to a valid final chat route
    require-accept       authenticated routes 406 unless Accept names
                         application/json or */* (a preference LIST counts —
                         see accepts_json)
    require-model        400 when the request has no "model" field
    model-less-500       500 when the request has no "model" field, 200 with one.
                         A model-less turn CAN fail for a reason that has nothing
                         to do with the model, and --check-server's chat verdict
                         forks on exactly that: only 400/404/413/422 may be read
                         as "this server requires a model" (PASS). Everything else
                         is a real fault the app would hit too (FAIL). No other
                         mode produces that middle branch, so it was the one arm
                         of a two-way split that had never been driven end to end.
    require-long-model   same, but its only advertised model id is over 100
                         characters (opaque ids must survive pairing exactly)
    require-model-reject-history  requires a model AND 400s an EARLIER-message
                         image — the model requirement must not hide the second
                         fault, so HISTORY_IMAGE has to stay red for the REAL
                         reason once the check starts supplying a model
    require-model-drop-image  requires a model AND silently ignores a
                         current-turn image (same proof for the image probe)
    require-model-strict-fields  requires a model AND 400s an unknown field, so
                         the retry that would confirm the model requirement fails
                         too and the cause stays unattributable — the checker must
                         then say it is NOT grading the later probes rather than
                         inventing a cause for them
    strict-fields-image-413  the same unattributable setup, but ANY request
                         carrying an image answers 413. The contract spends 413 on
                         a request-size limit, so this failure has a real cause the
                         server stated plainly — the checker must report THAT, not
                         fold it into "could not tell the two rules apart"
    reject-unknown-field 400 when the request carries an unknown field
    bogus-model-200      accepts an unknown model id while advertising two
    sse-despite-false    streams SSE when "stream" is false (correct on true)
    reject-stream-true   400 when "stream" is true
    sse-on-stream-true   streams SSE when "stream" is true (correct on false)
    sse-on-accept-header streams SSE when the Accept header names text/event-stream,
                         whatever the "stream" flag says — the content-negotiating
                         shape of the defect, which a probe that only ever asks for
                         JSON cannot see. Correct for every other request it gets.
    reject-history-image 400 when an EARLIER message contains an image (the
                         clean-room poisoning bug this revision exists to kill)
    silent-drop-image    ignores a current-turn image and answers from text only
    decline-wrong-code   declines a current-turn image with 400 but NO code field
    decline-other-code   declines a current-turn image with 400 + a WRONG code
    error-missing-type   error bodies omit the "type" field
    error-nan            unknown-model decline contains a non-JSON number
    wrong-content-type   chat 200 responses carry Content-Type: text/plain
    wrong-content-type-models  /v1/models 200 carries Content-Type: text/plain
    empty-content        chat replies with "content": ""
    tool-calls           chat replies carry a tool_calls array
    many-choices         chat replies carry two choices (both fully valid)
    malformed-second-choice  chat replies carry TWO choices — choices[0] is a
                         fully valid {"message":{"content":"<string>"}}, but
                         choices[1] is {"index":1,"message":{"content":null}}
                         (content null). choices[0] alone is usable, yet the
                         Conduck app (Apple) decodes the whole [Choice] array
                         eagerly, so the null-content later choice invalidates
                         the entire reply — this must FAIL the app's decoder
                         (compat chat) even though a lenient reader would pass
    non-string-content   chat replies with parts-form (non-string) content
    bad-json             chat replies 200 with a non-JSON body
    heavy-framing        every reply is a perfectly-formed, perfectly useless
                         persona answer that never contains the word the turn
                         asked for. The envelope is flawless — strict JSON, one
                         choice, non-empty string content — so every other chat
                         check passes it; what is broken is that the adapter's
                         own prompt framing swallowed the user's instruction.
                         This is the shape a real adapter ships when it wraps
                         each turn in a system prompt or an agent scaffold, and
                         only CHAT_FRAMING can see it
    echo-exact           every reply is the newest user message returned
                         verbatim — the development echo engine the adapter
                         build brief has builders stand up first. CHAT_FRAMING
                         exempts this shape by design, so the ordinary profile
                         must reach exit 0 here
    echo-transcript      every reply is a rendered chat transcript: the user's
                         turn quoted back under a "User:" label, then an
                         "Assistant:" line answering something else entirely.
                         The prompt is IN the reply and the word it asked for
                         rides along inside it, which is exactly what a plain
                         substring search cannot tell apart from an answer.
                         CHAT_FRAMING must go RED — the exemption is for a reply
                         that IS the turn, never one that merely contains it

File-agent modes (all behave like `good` for the ordinary chat checks; they
diverge only on the doctor's --files turn — a user message carrying the
"[Conduck file transfer]" instruction — and only when $CONDUCK_FILES_DIR is
set, the shared folder the fixture-webdav server also serves):
    files-good           copy the named input file to the requested
                         output-<hex>.txt before replying, creating the folder the
                         turn's "[Conduck file transfer]" line names (the folder
                         ROOT when the caller names none), and name that output
                         file in plain reply text
    files-writes-to-root write a byte-perfect, correctly named output BESIDE the
                         named folder, at the served root, and never create that
                         folder — an agent that can write somewhere but not where
                         delivery reads
    files-no-write       reply naming the output file but never write it
    files-late-write     reply first, write the correct output ~LATE (a
                         background thread, $CONDUCK_FILES_LATE_DELAY s) — after
                         the doctor's immediate no-grace probe has already fired
    files-wrong-bytes    write the output but with different (non-identical) bytes
    files-no-final-newline write the output without the input's final newline
    files-slow           like files-good, but sleep $CONDUCK_FILES_SLOW_DELAY s
                         BEFORE replying to the file turn (a window for the
                         signal-cleanup case to SIGINT the doctor mid-turn)
"""
import argparse
import base64
import hmac
import json
import os
import re
import struct
import sys
import socketserver
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, HTTPServer


class LoopbackHTTPServer(HTTPServer):
    """HTTPServer that does not reverse-resolve its own bind address.

    http.server's server_bind() calls socket.getfqdn(host) — a REVERSE DNS
    lookup — and this fixture prints READY only after that returns. On a CI
    runner with no reverse zone for 127.0.0.1 the lookup blocks until the
    resolver gives up (~20s observed on GitHub's macOS images), the runner stops
    waiting for READY, and every case needing a fixture fails while the process
    is still alive and produces no diagnostic at all.

    server_name is read only by the CGI handlers, which this fixture does not
    use, so setting it to the bind host loses nothing.
    """

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

FILE_MODES = {"files-good", "files-no-write", "files-late-write",
              "files-wrong-bytes", "files-no-final-newline", "files-slow",
              "files-writes-to-root"}

# Every mode that rejects a chat request carrying no "model" field. Three probes
# deliberately omit it, so on a model-requiring adapter they all fail for that one
# reason — which is exactly the confusion the checker has to see through. The
# require-model-* composites pair the requirement with a SECOND, real fault, so a
# check that starts supplying a model can be proven to still catch it rather than
# to have papered over it.
REQUIRE_MODEL_MODES = {"require-model", "require-long-model",
                       "require-model-reject-history", "require-model-drop-image",
                       "require-model-strict-fields", "strict-fields-image-413"}
# Modes that 400 an unknown request field. Paired with a model requirement this is
# what makes a missing-model failure UNATTRIBUTABLE: the confirming retry carries
# the unknown field too, so it fails for the second reason and proves nothing.
STRICT_FIELD_MODES = {"reject-unknown-field", "require-model-strict-fields",
                      "strict-fields-image-413"}
LATE_DELAY = float(os.environ.get("CONDUCK_FILES_LATE_DELAY", "1.5"))
SLOW_DELAY = float(os.environ.get("CONDUCK_FILES_SLOW_DELAY", "6.0"))

# Bounds on draining the body of a request this fixture is about to reject.
# Both are load-bearing, not decoration. The cap keeps the alternative honest:
# reading an unauthenticated peer's body without limit performs exactly the work
# the rejection existed to avoid, so past the cap the connection is CLOSED
# instead — the contract's other allowed half. The timeout covers the case a
# byte cap alone cannot: a peer that announces a length and then stops sending,
# which would otherwise hold this thread open forever.
DRAIN_LIMIT = 64 * 1024
DRAIN_TIMEOUT = 5.0


def handle_file_turn(mode, files_dir, text):
    """The doctor's --files sentinel turn. Parse the requested output name and
    the stored input key from the golden wire text, act per mode, and return
    the reply string. On any parse failure fall back to a plain reply (the
    doctor's checks then fail honestly rather than the fixture crashing)."""
    m_out = re.search(r"output-[0-9a-f]+\.txt", text)
    m_in = re.search(r"\(saved as (.+?)\)", text)
    if not m_out or not m_in:
        return "I could not find the file details in the request."
    okey = m_out.group(0)
    ikey = m_in.group(1).strip()
    # A compliant agent takes the destination from the one line that states it,
    # and from nowhere else. A caller that names no folder means the served root,
    # which is what an empty box resolves to here.
    m_box = re.search(
        r"\[Conduck file transfer\] Files you produce for this reply go in: (\S+)", text)
    box = m_box.group(1) if m_box else ""
    ipath = os.path.join(files_dir, ikey)
    opath = os.path.join(files_dir, box, okey)
    rootpath = os.path.join(files_dir, okey)
    try:
        data = open(ipath, "rb").read()
    except Exception:
        data = b""

    def write(payload, path=None):
        # A compliant agent CREATES the named folder: nothing creates it in
        # advance, so a fixture that only opened the file would fail every case
        # for the one reason none of them is about. `exist_ok` because the modes
        # that write twice (late writes) reuse this path.
        target = path or opath
        parent = os.path.dirname(target)
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(target, "wb") as fh:
            fh.write(payload)

    named = "Done — I copied the input to %s." % okey
    if mode == "files-good" or mode == "files-slow":
        write(data)
        return named
    if mode == "files-no-write":
        return named
    if mode == "files-wrong-bytes":
        write(b"conduck-check-TAMPERED\n" + data)
        return named
    if mode == "files-no-final-newline":
        write(data[:-1] if data.endswith(b"\n") else data)
        return named
    if mode == "files-writes-to-root":
        # The agent writes a byte-perfect file, correctly named, beside the folder
        # it was told to create. This is the failure the canary exists for and the
        # one every earlier shape graded green: writing SOMEWHERE proves nothing
        # about the one path delivery reads.
        write(data, rootpath)
        return named
    if mode == "files-late-write":
        threading.Thread(target=lambda: (time.sleep(LATE_DELAY), write(data)),
                         daemon=True).start()
        return named
    return named

# --- digit-PNG decode (mirror of the doctor's generator geometry) ------------
# The doctor renders its digits as 5x7 glyph bitmaps at scale 16, margin 60,
# gap 64, 8-bit grayscale, black on white. Geometry is FIXED so this fixture
# can read the digits without OCR: sample each glyph cell's center pixel and
# match the 35-bit pattern against the same font table.
#
# This table is a MIRROR of image_probe_gen's FONT in src/60-check-adapter.inc.sh
# and decoding is exact — an unrecognised glyph yields None, which the fixture
# answers as a reply carrying no digits: indistinguishable from a silently
# dropped image. Drift is caught, but it is caught WEARING THE WRONG NAME. Every
# honest arm reports [IMAGE_INPUT] instead of "the tables disagree", which reads
# as the probe finding a real fault. The probe-font-mirror case pins the two
# tables against each other so the drift says so in its own words; if you are
# here because IMAGE_INPUT went red across many arms at once, check that first.
FONT = {
    "0": [0b01110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110],
    "1": [0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110],
    "2": [0b01110, 0b10001, 0b00001, 0b00010, 0b00100, 0b01000, 0b11111],
    "3": [0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110],
    "4": [0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010],
    "5": [0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110],
    "6": [0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110],
    "7": [0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000],
    "8": [0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110],
    "9": [0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100],
}
SCALE, MARGIN, GAP = 16, 60, 64
GLYPH_W, GLYPH_H = 5 * SCALE, 7 * SCALE

DISCLOSURE = ("An image was attached in this earlier message, but this adapter "
              "cannot inspect it. Do not infer its contents.")


def decode_digit_png(png):
    """Return the digit string, or None if this isn't the doctor's probe PNG.

    The digit COUNT is derived from the image width rather than hardcoded, so the
    generator can change how many it draws without this decoder going stale. Only
    the glyph table has to be mirrored by hand, and probe-font-mirror pins that.
    """
    try:
        if png[:8] != b"\x89PNG\r\n\x1a\n":
            return None
        pos, idat, w, h = 8, b"", None, None
        while pos + 8 <= len(png):
            (ln,) = struct.unpack(">I", png[pos:pos + 4])
            typ = png[pos + 4:pos + 8]
            data = png[pos + 8:pos + 8 + ln]
            pos += 12 + ln
            if typ == b"IHDR":
                w, h = struct.unpack(">II", data[:8])
                if data[8:10] != b"\x08\x00":       # 8-bit grayscale only
                    return None
            elif typ == b"IDAT":
                idat += data
            elif typ == b"IEND":
                break
        if not w or not h or not idat:
            return None
        raw = zlib.decompress(idat)
        stride = w + 1
        if len(raw) < stride * h:
            return None
        rows = []
        prev = bytearray(w)
        for y in range(h):
            f = raw[y * stride]
            line = bytearray(raw[y * stride + 1:(y + 1) * stride])
            if f == 2:                              # Up filter
                for x in range(w):
                    line[x] = (line[x] + prev[x]) & 0xFF
            elif f != 0:                            # generator uses 0; tolerate 2
                return None
            rows.append(line)
            prev = line
        inv = {tuple(v): k for k, v in FONT.items()}
        # w = 2*MARGIN + n*GLYPH_W + (n-1)*GAP  ->  solve for n
        ndig, rem = divmod(w - 2 * MARGIN + GAP, GLYPH_W + GAP)
        if rem or ndig < 1:
            return None
        out = []
        for i in range(ndig):
            x0 = MARGIN + i * (GLYPH_W + GAP)
            pat = []
            for r in range(7):
                bits = 0
                for c in range(5):
                    x = x0 + c * SCALE + SCALE // 2
                    y = MARGIN + r * SCALE + SCALE // 2
                    if y >= h or x >= w:
                        return None
                    bits = (bits << 1) | (1 if rows[y][x] < 128 else 0)
                pat.append(bits)
            d = inv.get(tuple(pat))
            if d is None:
                return None
            out.append(d)
        return "".join(out)
    except Exception:
        return None


# --- request/engine model ----------------------------------------------------

KNOWN_FIELDS = {"messages", "model", "stream", "temperature", "max_tokens",
                "top_p", "user", "n"}


class Engine:
    """The deterministic 'AI': answers the doctor's prompts exactly."""

    @staticmethod
    def reply(texts, digit_code, mode=None):
        # The framing defect, and it is deliberately answered FIRST: a heavily
        # framed adapter loses the instruction before the engine sees it, so it
        # cannot echo the digits either. Fluent, well-formed, and about nothing
        # that was asked -- which is exactly why no envelope check catches it.
        if mode == "heavy-framing":
            return ("Certainly! I'd be happy to help you with that. Let me know "
                    "if there's anything else you need.")
        # The two echo shapes, also ahead of the digit path: an echo engine has
        # no eyes either, so it cannot report an image's digits.
        #
        # echo-exact returns the newest user message and NOTHING else, which is
        # what the build brief's development echo engine does and what
        # CHAT_FRAMING deliberately exempts. echo-transcript wraps that same
        # message in a conversation rendering plus an unrelated assistant line:
        # the instruction -- and the word it asks for -- is present in the reply
        # while nothing has answered it. The pair is the whole point. They differ
        # only in what surrounds the echo, so a checker that passes both is doing
        # a substring search over the request it just sent.
        if mode == "echo-exact":
            return "\n".join(texts).strip()
        if mode == "echo-transcript":
            return ("Here is the conversation so far.\n\n"
                    "User: " + "\n".join(texts).strip() + "\n"
                    "Assistant: Of course — I'm glad to help. Let me know what "
                    "else you need and I'll take care of it.")
        if digit_code is not None:
            return digit_code
        text = "\n".join(texts).strip()
        m = re.search(r"Reply with exactly:\s*(\S+)", text)
        if m:
            return m.group(1)
        return text or "quack"


def data_url_bytes(url):
    m = re.match(r"data:[^;,]+;base64,(.*)$", url, re.S)
    if not m:
        return None
    try:
        return base64.b64decode(m.group(1))
    except Exception:
        return None


def accepts_json(headers):
    """Would a correctly picky server answer this request with JSON?

    require-accept exists to prove the checker always tells a server it wants
    JSON. It used to demand the literal string "application/json", which is a
    stricter thing and the wrong one: an Accept header is a comma-separated
    preference LIST, and `text/event-stream, application/json` asks for JSON
    perfectly well. STREAM_SYNC sends exactly that — deliberately, to catch an
    adapter that streams on content negotiation — so an exact-match fixture
    would have turned a correct probe into a 406 and called the checker broken.
    A wildcard counts too. What still 406s, which is the whole point, is a
    request that names neither: no Accept at all, or one asking only for HTML.
    """
    raw = headers.get("Accept")
    if raw is None:
        return False
    offered = [part.split(";", 1)[0].strip() for part in raw.split(",")]
    return "application/json" in offered or "*/*" in offered


def make_handler(mode, token, models):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "conduck-fixture"

        def log_message(self, fmt, *args):        # no request logging, ever
            pass

        # ---- per-request state ----
        # One handler INSTANCE serves every request on a keep-alive connection,
        # so anything tracked per request has to be reset here or request 2
        # inherits request 1's answers — which for body_read would mean skipping
        # a drain that never happened.
        def handle_one_request(self):
            self.body_read = False
            self.force_close = False
            BaseHTTPRequestHandler.handle_one_request(self)

        # ---- plumbing ----
        def send_json(self, status, obj, content_type="application/json"):
            body = json.dumps(obj).encode()
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            if self.force_close:
                self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def send_raw(self, status, body, content_type):
            body = body.encode() if isinstance(body, str) else body
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            if self.force_close:
                self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def drain_body(self):
            """Read and discard whatever is left of this request's body.

            True when the socket is clean and the connection may be reused;
            False when the body cannot be consumed SAFELY — chunked framing, an
            absent/malformed/duplicated Content-Length, one past DRAIN_LIMIT, or
            a read that stalls or ends early — in which case the caller must
            close instead. Both outcomes satisfy the contract; only doing
            neither corrupts the next request on the connection.
            """
            if self.body_read:
                return True
            self.body_read = True
            if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
                return False
            lens = self.headers.get_all("Content-Length") or []
            if not lens:
                return True                       # nothing framed, nothing left
            if len(lens) != 1:
                return False                      # conflicting framing
            raw = str(lens[0]).strip()
            if not raw.isdigit():                 # negative, "+5", "1_0", junk
                return False
            left = int(raw)
            if left > DRAIN_LIMIT:
                return False
            old = None
            try:
                old = self.connection.gettimeout()
                self.connection.settimeout(DRAIN_TIMEOUT)
                while left > 0:
                    got = self.rfile.read(min(left, 8192))
                    if not got:                   # peer stopped mid-body
                        return False
                    left -= len(got)
                return True
            except Exception:
                return False
            finally:
                try:
                    self.connection.settimeout(old)
                except Exception:
                    pass

        def reject_hygiene(self):
            """Leave the connection safe for the NEXT request.

            Contract 1.4: a response that rejects a request before that request's
            body has been consumed must read and discard the remainder, or send
            Connection: close and close after the response. Whichever half is
            taken, the bytes must not still be sitting in the socket when the
            next request is parsed. Python's http.server does neither on its own
            and only escapes the corruption while it is left in its default
            non-persistent HTTP/1.0 mode — this fixture pins HTTP/1.1, so it has
            to do the work a real adapter has to do.
            """
            if mode == "reject-no-drain":         # the deliberate bug
                return
            if mode == "reject-close" or not self.drain_body():
                self.force_close = True
                self.close_connection = True

        def send_redirect(self, status, location):
            self.send_response(status)
            self.send_header("Location", location)
            self.send_header("Content-Length", "0")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True

        # Every error answer this fixture sends goes through here, which is why
        # the connection hygiene lives here too: a rejection is exactly the
        # response that may be sent before the body was read, and routing them
        # all through one place is what makes "every early rejection" a fact
        # rather than an audit of call sites. Errors raised AFTER the body was
        # read cost nothing extra — drain_body sees body_read and returns.
        def err(self, status, message, code=None, etype="invalid_request_error"):
            e = {"message": message, "type": etype}
            if mode == "error-missing-type":
                del e["type"]
            if mode == "error-nan" and code == "model_not_found":
                e["extra"] = float("nan")
            if code:
                e["code"] = code
            self.reject_hygiene()
            self.send_json(status, {"error": e})

        def auth_ok(self, route):
            if mode == "open":
                return True
            header = self.headers.get("Authorization", "")
            none_ok = mode == ("auth-models-none-ok" if route == "models"
                               else "auth-chat-none-ok")
            any_ok = mode == ("auth-models-any-token" if route == "models"
                              else "auth-chat-any-token")
            if not header:
                if none_ok:
                    return True
                status = 403 if (mode == "auth-403" and route == "models") else 401
                self.err(status, "Missing bearer token.")
                return False
            supplied = header[7:] if header.startswith("Bearer ") else ""
            if hmac.compare_digest(supplied, token) or any_ok:
                return True
            self.err(401, "Invalid bearer token.")
            return False

        # ---- routes ----
        def do_GET(self):
            # A GET is not supposed to carry a body, and no Conduck client sends
            # one — but if one arrives it still has to come off the socket before
            # the next request is parsed, exactly like a rejected body, or this
            # persistent connection desyncs on a request that did nothing wrong.
            # Deliberately NOT routed through reject_hygiene: the reject-* modes
            # each mean one precise thing about REJECTIONS, and a successful GET
            # is not one. (do_POST needs no equivalent — it reads the body itself.)
            if not self.drain_body():
                self.force_close = True
                self.close_connection = True
            path = self.path.split("?")[0]
            final = path == "/final/v1/models"
            if path not in ("/v1/models", "/final/v1/models"):
                return self.err(404, "Unknown path.")
            if not self.auth_ok("models"):
                return
            if mode == "models-redirect-307" and not final:
                return self.send_redirect(307, "/final/v1/models")
            if mode == "require-accept" and not accepts_json(self.headers):
                return self.err(406, "Accept: application/json is required.")
            if mode == "models-slow":
                time.sleep(16)
            if mode == "models-html":
                return self.send_raw(200, "<html><body>login</body></html>", "text/html")
            if mode == "models-bare-array":
                return self.send_json(200, [{"id": m} for m in models])
            if mode == "models-empty-data":
                return self.send_json(200, {"object": "list", "data": []})
            if mode == "models-no-id":
                return self.send_json(200, {"object": "list", "data": [{"name": "x"}]})
            ct = "text/plain" if mode == "wrong-content-type-models" else "application/json"
            status = 203 if mode == "app-success-2xx" else 200
            return self.send_json(status, {"object": "list",
                                           "data": [{"id": m, "object": "model"} for m in models]},
                                  content_type=ct)

        def do_POST(self):
            path = self.path.split("?")[0]
            final = path == "/final/v1/chat/completions"
            if path not in ("/v1/chat/completions", "/final/v1/chat/completions"):
                return self.err(404, "Unknown path.")
            if not self.auth_ok("chat"):
                return
            if mode == "chat-redirect-308" and not final:
                return self.send_redirect(308, "/final/v1/chat/completions")
            if mode == "require-accept" and not accepts_json(self.headers):
                return self.err(406, "Accept: application/json is required.")
            try:
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length)
                self.body_read = True             # consumed: nothing to drain
                req = json.loads(raw)
                if not isinstance(req, dict):
                    raise ValueError
            except Exception:
                return self.err(400, "Body is not a JSON object.")

            if mode in STRICT_FIELD_MODES:
                unknown = set(req) - KNOWN_FIELDS
                if unknown:
                    return self.err(400, "Unknown request field.")

            # A request-size limit in front of the engine, answered BEFORE the model
            # check on purpose: that is the order a reverse proxy imposes it in, and
            # it is the only order in which a model-less image probe can come back
            # 413 rather than "model is required".
            if mode == "strict-fields-image-413":
                for m in (req.get("messages") or []):
                    c = m.get("content") if isinstance(m, dict) else None
                    if isinstance(c, list) and any(
                            isinstance(part, dict) and part.get("type") == "image_url"
                            for part in c):
                        return self.err(413, "Request body too large.")

            msgs = req.get("messages")
            if not isinstance(msgs, list) or not msgs:
                return self.err(400, "messages must be a non-empty array.")
            if not isinstance(msgs[-1], dict) or msgs[-1].get("role") != "user":
                return self.err(400, "Final message must have role user.")

            model = req.get("model")
            if mode in REQUIRE_MODEL_MODES and model is None:
                return self.err(400, "model is required.")
            # The middle branch of --check-server's three-way chat verdict, and
            # the only one no other mode can produce.
            #
            # The checker sends one turn WITHOUT a "model" field (the app's
            # default shape) and, if that fails, one WITH a named model. When the
            # named turn succeeds, the model-less status decides between two very
            # different verdicts:
            #
            #   400 / 404 / 413 / 422  -> PASS, "this server REQUIRES the model
            #                             field" — a configuration fact, not a
            #                             fault.
            #   anything else          -> FAIL, "the model-named turn worked, but
            #                             this failure isn't the missing-model
            #                             kind" — a transient 5xx or a 429 that
            #                             happened to clear by the second turn
            #                             must never be read as "needs a model".
            #
            # Reading a flaky server as a model-requiring one is the expensive
            # mistake here: the operator is told to configure a model in the app,
            # does it, and the intermittent fault is still there with its only
            # diagnosis now spent. So: 500 without a model, 200 with one.
            if mode == "model-less-500" and model is None:
                return self.err(500, "Upstream engine is unavailable.")
            if model is not None and model not in models:
                ignore = (mode == "bogus-model-200"
                          or (mode == "single-model" and len(models) == 1))
                if not ignore:
                    return self.err(400, "Unknown model.", code="model_not_found")
                model = None
            sel = model or models[0]

            stream = bool(req.get("stream", False))
            # Current turn vs history: images are judged by POSITION.
            digit_code = None
            for idx, m in enumerate(msgs):
                content = m.get("content") if isinstance(m, dict) else None
                if not isinstance(content, list):
                    continue
                last = idx == len(msgs) - 1
                for part in content:
                    if not isinstance(part, dict) or part.get("type") != "image_url":
                        continue
                    if last:
                        if mode == "text-only":
                            return self.err(400, "This adapter cannot read images.",
                                            code="image_unsupported")
                        if mode == "decline-wrong-code":
                            return self.err(400, "This adapter cannot read images.")
                        if mode == "decline-other-code":
                            return self.err(400, "This adapter cannot read images.",
                                            code="unsupported_image")
                        if mode not in ("silent-drop-image", "require-model-drop-image"):
                            raw = data_url_bytes((part.get("image_url") or {}).get("url", ""))
                            if raw is not None:
                                got = decode_digit_png(raw)
                                if got is not None:
                                    digit_code = got
                    else:
                        if mode in ("reject-history-image", "require-model-reject-history"):
                            return self.err(400, "Image in conversation history.")
                        # good/text-only: earlier image is forwarded (we ARE the
                        # engine, so 'forward' = accept) or disclosed — never fatal.
                        _ = DISCLOSURE  # text-only stand-in for the replacement

            texts = []
            content = msgs[-1].get("content")
            if isinstance(content, str):
                texts.append(content)
            elif isinstance(content, list):
                for part in content:
                    if isinstance(part, dict) and part.get("type") == "text":
                        texts.append(part.get("text") or "")

            files_dir = os.environ.get("CONDUCK_FILES_DIR")
            joined = "\n".join(texts)
            if files_dir and mode in FILE_MODES and "[Conduck file transfer]" in joined:
                if mode == "files-slow":
                    time.sleep(SLOW_DELAY)
                reply = handle_file_turn(mode, files_dir, joined)
            else:
                reply = Engine.reply(texts, digit_code, mode)

            sse = (mode == "sse-despite-false" and not stream) or \
                  (mode == "sse-on-stream-true" and stream) or \
                  (mode == "sse-on-accept-header"
                   and "text/event-stream" in self.headers.get("Accept", ""))
            if mode == "reject-stream-true" and stream:
                return self.err(400, "stream is not supported.")
            if sse:
                chunk = ("data: " + json.dumps({"choices": [{"delta": {"content": reply}}]})
                         + "\n\ndata: [DONE]\n\n")
                return self.send_raw(200, chunk, "text/event-stream")

            if mode == "bad-json":
                return self.send_raw(200, "not json {", "application/json")

            message = {"role": "assistant", "content": reply}
            if mode == "empty-content":
                message["content"] = ""
            if mode == "non-string-content":
                message["content"] = [{"type": "text", "text": reply}]
            if mode == "tool-calls":
                message["tool_calls"] = [{"id": "call_0", "type": "function",
                                          "function": {"name": "noop", "arguments": "{}"}}]
            choices = [{"index": 0, "message": message, "finish_reason": "stop"}]
            if mode == "many-choices":
                choices.append({"index": 1, "message": dict(message), "finish_reason": "stop"})
            if mode == "malformed-second-choice":
                # choices[0] stays fully valid; a null-content second choice
                # must sink the whole reply for the app's eager array decoder.
                choices.append({"index": 1, "message": {"content": None}})
            resp = {"id": "chatcmpl-fixture", "object": "chat.completion",
                    "created": int(time.time()), "model": sel, "choices": choices}
            ct = "text/plain" if mode == "wrong-content-type" else "application/json"
            status = 201 if mode in ("app-success-2xx", "chat-success-201") else 200
            return self.send_json(status, resp, content_type=ct)

        def do_PUT(self):
            self.err(405, "Method not allowed.")
        do_DELETE = do_PUT

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=0,
                    help="0 (default) = OS-assigned; READY line reports the real port")
    ap.add_argument("--mode", default="good")
    args = ap.parse_args()

    token = os.environ.get("CONDUCK_TOKEN", "")
    if not token and args.mode != "open":
        print("CONDUCK_TOKEN is required", file=sys.stderr)
        sys.exit(2)

    if args.mode == "single-model":
        models = ["fixture-echo"]
    elif args.mode == "require-long-model":
        models = ["org/route-" + ("opaque-model-segment-" * 8) + "final"]
    else:
        models = ["fixture-echo", "fixture-echo-2"]
    server = LoopbackHTTPServer(("127.0.0.1", args.port),
                                make_handler(args.mode, token, models))
    print("READY %d" % server.server_address[1], flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
