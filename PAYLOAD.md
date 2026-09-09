# Pairing payload — wire contract v1

The script emits a pairing code that the Conduck app imports (scan or paste). The QR and the paste string carry identical content.

```
conduck-setup:v1:<base64(minified JSON)>
```

You do not have to build one by hand. `conduck-connect.sh --emit-code --url <address>` prints exactly this string and nothing else, from what you pass on the command line, without reading saved state or sending a request — it is the same payload builder `--setup` uses, so the two produce identical bytes for identical inputs. A gateway that mints the code itself, for a phone: [Minting a code for another device](#minting-a-code-for-another-device).

The base64 is standard and unwrapped (single line). The decoded JSON:

```json
{
  "v": 1,
  "gateway": {
    "kind": "openclaw | hermes | custom",
    "name": "<custom gateways only>",
    "url": "https://…",
    "auth": "bearer | none",
    "token": "<omitted when auth is none>",
    "model": "<omitted unless setup resolved a model name>"
  },
  "fileServer": {
    "url": "https://…",
    "credential": "<password of the WebDAV user conduck>",
    "folderCapable": false,
    "autoDeliver": false,
    "filenamePolicy": "preserve"
  },
  "transport": "tailscale | funnel | cloudflare | public"
}
```

## Rules

- **`v` gates parsing.** An unknown major version means "update the app, or update the script." Unknown keys are ignored (tolerant decode).
- **Conditional fields are omitted, not null.** `name` only for custom gateways; `token` only when `auth` is `bearer`; the whole `fileServer` object only when the file lane is configured; each of the three file-delivery fields below only when its minter has something to state. `model` is present whenever setup ended up with one — because you named it with `CONDUCK_CHECK_SERVER_MODEL` and continued from that check into setup, because a check proved the gateway requires it, because the server advertised exactly one and you accepted that default, or because you typed it — and omitted when you left model selection to the app.
- **A gateway that advertises exactly ONE model may state it in `model` or leave the field out, and both codes pair.** The field is not a routing instruction: the app uses it to pre-fill its own model setting, so a code carrying the advertised id lands the app on that id and a code omitting it leaves model selection open. The request side settles the rest — an adapter advertising a single model is allowed to ignore the `model` field it receives, so the id the app ends up sending changes nothing about which model answers. State it when you want the app to show the operator the same name the gateway advertises; omit it when you would rather the app ask. Neither is more correct, and nothing downstream can tell the two apart afterwards. Where a gateway advertises **more than one**, the choice stops being free in practice: a code with no `model` leaves the app to pick, and the app has no basis for picking.
- **No URL carries userinfo.** `conduck-connect` refuses a `user:password@` address at every prompt — on both schemes — so a code it mints never puts a credential inside a routing field. The refusal is scheme-independent on purpose: `http://192.168.1.1@evil.example` is a *remote* host wearing a private address as a username, and the private-looking half is the bait.
- **A URL is `https://`, or plain `http://` toward an address only the local network reaches.** The second form exists because a large part of the self-hosting world serves plain HTTP on the local network and cannot be configured to do anything else — Ollama on port 11434 is the common case. What qualifies is a loopback or private IPv4 literal (`127.0.0.0/8`, `10/8`, `172.16/12`, `192.168/16`, `169.254/16`); an IPv6 loopback (`::1`) literal, a ULA (`fc00::/7`) or link-local (`fe80::/10`) literal, or an IPv4-mapped (`::ffff:192.168.1.1`) or IPv4-compatible (`::192.168.1.1`) form of any of the IPv4 ranges above; or a `.local` name (`localhost` and `local` included). A **single-label name never qualifies, rooted or not** — `nas`, `ollama`, `uz`, `uz.`: real one-label TLDs answer at the public DNS root with apex A records (`dig +short A uz.` → 91.212.89.8, measured), so a resolver falling through its search domains could carry the bearer token in cleartext to a public host. The `.local` spelling of that same machine, or its IP literal, is the working form. A **dotted domain name never qualifies**, however private the machine behind it is, and neither does the carrier-grade NAT range (`100.64.0.0/10`) an overlay VPN hands out: Apple refuses both from the address string before it attempts a connection, so a code carrying one would import and then fail with nothing to explain it. Three shapes were **never measured against ATS and are refused anyway**, because this path hands over a bearer token in cleartext and a shape the kernel does not confine could carry it off the network: `0.0.0.0/8` (a classic SSRF bypass string), its IPv6 twin `::`, and deprecated site-local `fec0::/10` (routable beyond the link, unlike link-local). The two unmeasured shapes that *are* kernel-confined stay admissible — `127.0.0.0/8` past `127.0.0.1`, which the kernel routes entirely to `lo0`, and `fe80::/10`, which is link-local by definition. A wrong refusal costs one message; a wrong allowance costs the token. The boundary is therefore a *prediction of the platform's answer* wherever the platform was measured and a deliberate erring toward refusal wherever it was not — not a policy either side invented — and the two sides hold it independently: the app applies it on import and on read, and `conduck-connect` applies it at every prompt that mints a code. Where the connector cannot reproduce the platform's own address grammar in shell it refuses rather than guesses, so it accepts a strict subset: a numeric host has to be a canonical four-part dotted quad, which rules out `2130706433`, `0x7f.0.0.1`, `0177.0.0.1` and `127.1` even though the app reads all four; and on the IPv6 side the IPv4-mapped and IPv4-compatible forms are refused here and unwrapped by the app. The direction is always the safe one — there is no address `conduck-connect` accepts and the app then refuses.
- **A plain-`http` address is accepted, never chosen.** It is taken when it is typed and is never suggested, defaulted to, or produced by prepending a scheme to a schemeless answer. Wherever one appears — the wizard's prompts, and every path that prints the code, `--emit-code` included — it carries a plain statement that the lane is unencrypted, because the bearer token rides every request on it.
- **The three file-delivery fields are stated only to deviate from the app's own default, and `conduck-connect` states none of them.** Every code this script mints carries a bare `{url, credential}` file-server block; the app's own "share this setup" export is the minter that fills the other three in. A missing key always means "unstated, keep the importing device's own default" — never an explicit `false` and never an empty policy — so a two-field block and a five-field block agreeing on the defaults describe the same lane.
  - **`folderCapable`** — whether the server accepts a `PUT` into a folder it has to create. A measurement of the server, not a permission, so the app applies whichever value a code states. The app's export states it only when that device itself ran a file-server test and that test said **`false`**; `true` is what an unmeasured lane already assumes, so stating it adds nothing. An importing device still ends up not-ready and must run its own test, which re-measures this from scratch.
  - **`autoDeliver`** — may this gateway put files on the device automatically. **Monotonic: a code may restrict, never grant.** The app honours a `false` and ignores a `true`, because a code is scannable input a stranger can craft and the import screen the user approves names the destination, not the permissions — so a `true` would quietly re-enable delivery on a gateway where it had been switched off, with nothing on screen having said so. Nothing is lost: `true` is already the default.
  - **`filenamePolicy`** — how a delivered file's name is treated. `preserve` is the only token in the vocabulary, so nothing states it today; the rule is written now so the day a second policy exists a code carries it without a wire revision. An unrecognised value resolves to the default rather than failing the import.
- **A device's own readiness never travels, and neither does its listing verdict.** `available` (this lane passed a test *here*) and the "this server can't list folders" verdict are both settled by the importing device's own test — the scanning device may sit on a different network and evaluates the server itself. An import therefore lands the lane not-ready and forgets whatever listing verdict the target ref used to hold, rather than inheriting either across the wire.
- **`transport` is informational.** It is your explicit path choice, and it drives display copy only — it is never load-bearing for trust.
- **The payload carries no certificate material.** Every **encrypted** endpoint in a code must present a certificate the receiving device already trusts on its own. A pin is an *additional* restriction on a connection the system already accepts; it can never rescue an untrusted chain, so there is no field through which a code could grant trust. `conduck-connect`'s verifying paths — the wizard and both checks — refuse to proceed against an `https://` endpoint whose certificate this machine does not trust. `--emit-code` sends no request at all, so it cannot make that refusal: it will mint a code for an address whose certificate the device will later reject. Run a check against the same address first if you want that proven before the code leaves the machine. A plain-`http` endpoint offers no certificate at all, so there is nothing to evaluate and nothing to pin — the app refuses a stored fingerprint paired with such an address rather than honouring the address and silently dropping the pin.
- **The token and the file-lane credential are secrets.** The code is scannable by anyone who can see your screen; the script warns you when it emits it.
- **The app hard-rejects an invalid payload — whole, never partially** (mind this if you mint codes yourself): every URL must be `https://`, or plain `http://` toward an address only the local network reaches (see the admissibility rule above), and must have a non-empty host and **no `user:password@` userinfo**; `auth: "bearer"` with a missing or empty `token` rejects (fail closed — never an unauthenticated import); `kind: "custom"` requires a nonempty `name`; a missing or non-integer `v` rejects. One admissibility rule covers every endpoint URL the app persists — gateway, file server, and custom voice endpoint alike — and it is applied on **read** as well as on import, so an endpoint stored by an older build, or synced in from a device on a different version, can never be requested either.

This contract is **locked at v1** — fields are added compatibly (tolerant decode), never repurposed.

## Minting a code for another device

A gateway, here, is the always-on server running the user's AI. One that mints this code natively lets a user pair from a machine that never downloaded `conduck-connect`. A listener on loopback is fine and stays as it is; the address the phone will use is a tunnel, tailnet or reverse proxy the operator provisions in front of it — <https://conduck.com/setup/tls/> picks the route — or a plain-`http` private-IP or `.local` address on the home network.

**These rules are stricter than the import rules above, on purpose.** The app deliberately imports a code whose address is loopback — Conduck on the same Mac as its gateway is a legitimate setup, and `127.0.0.1` is its correct address. A code minted *by* a gateway is a code for a *phone*, and on a phone that address names the phone. So a code minted for another device never carries loopback (`127.0.0.0/8`, `::1`), the unspecified address (`0.0.0.0`, `::`) or `localhost` in any spelling (`localhost`, `localhost.`, `*.localhost`) — in either URL, and in every spelling the platform's resolver reads (`127.1`, `2130706433`, `0x7f000001` and `[::ffff:127.0.0.1]` all count). A gateway usually listens on loopback, so the one address it knows about itself is exactly the one it must not write. The phone-facing address comes from an argument, or from a setting the operator set on purpose; what is forbidden is deriving it from the listening socket.

**The command is operator-invoked.** A code is minted when the operator asks for one — never at startup, never on a schedule, never as a side effect of another action. It is never written to a log, a startup banner, a status page or a crash report, and it is displayed only after a deliberate action: a subcommand, a button, a menu item.

**Keyless is a statement, never an inference.** `"auth": "none"` is written when the operator says so, or when the gateway's own resolved configuration positively states that no key is required — a keyless-by-default server's config is authoritative. What is forbidden is inferring keyless from a merely-absent credential: that code pairs the app to an authenticated gateway with no credential and fails on the phone with nothing to say why. Never invent a placeholder token to satisfy the `bearer` rule either. The token comes from the gateway's own configuration or environment — the value the gateway checks incoming requests against — and never from a command-line argument, which every process on the host can read through `ps`. Always write `auth`, and never a `token` beside `none`. The app reads a missing `auth` as `bearer` and drops a token under `none`, but a code that relies on either reads as keyless or as a leaked key to anyone who inspects it, and the validator below refuses both.

**`kind` names the gateway family.** A third-party gateway writes `"custom"` with its own product name in `name`; `openclaw` and `hermes` are reserved for those two.

**`model` is a pre-fill hint.** `payload.model` becomes the app's model setting, which becomes `request.model` on every turn — so it must be an id the gateway advertises, or fall under the single-advertised-id exemption above. The app applies it to a custom gateway only; on `openclaw` and `hermes` it is read and ignored, and `--emit-code` refuses `--model` on those kinds rather than mint a hint the app will drop.

**`fileServer` appears only when the lane exists.** Write the block only when a WebDAV server the agent can actually reach is running and the credential in the block signs in to it. `credential` is the password of the fixed WebDAV user `conduck` — no username field exists — read from configuration, never argv. The app lands an imported lane not-ready until the device's own test proves it, so a block written for a server that may exist later fails that test with nothing to explain why. Two fields, `url` and `credential`; the three delivery fields are stated only by the app's own export, as the rule above says.

**`transport` is informational.** Write the listed value that matches how the gateway is exposed (`tailscale`, `funnel`, `cloudflare`, `public`), or omit it; an unlisted value imports and is ignored.

**The gateway URL is a base.** The app appends `/v1/…` itself, so the address must not already end in `/v1`, `/v1/models` or `/v1/chat/completions`: `--emit-code` strips the tail before it mints, a native minter refuses or strips it, and `--check-code` refuses it.

**Say what the code is.** Every path in `conduck-connect` that shows a code says, beside it, that the code is a reusable credential: it carries the gateway key and, when present, the file-server password, and every copy of it — QR, screenshot, paste, log line — is a copy of the key. A native minter says the same thing at the same moment, in its own words, and over `http://` says the lane is unencrypted, as `--emit-code` does. QR rendering is optional — the string alone is conformant; when a code exceeds the QR capacity or the terminal is too narrow, print the string with a one-line note.

**Field constraints.** The caps and the trim are the app's own, mirrored in `conduck-connect` under these names:

| Field | Constraint |
|---|---|
| `gateway.name` | at most `PAYLOAD_NAME_MAX_SCALARS` scalars after the trim |
| `gateway.model` | at most `PAYLOAD_MODEL_MAX_SCALARS` scalars after the trim |
| the trim | Foundation's `whitespacesAndNewlines`, spelled out as `payload_trim` — a language's plain `strip()` is not that set (python's also eats the C0 separators the app refuses) |
| refused scalars | C0 + DEL + C1 controls, LRM/RLM, LINE/PARAGRAPH SEPARATOR and the bidi embed/override/isolate family (`grade_display_text`); the app refuses the whole code over one |

**Reachability.** Two shapes of address reach the app: `https://` with a certificate the device already trusts (the payload carries no certificate material, so a self-signed certificate is refused with no override), or plain `http://` per the admissibility rule above — minus the self-only addresses, for a code minted for another device.

**How to verify a code.** `conduck-connect` grades a code offline:

```bash
printf '%s\n' "$code" | bash conduck-connect.sh --check-code
```

- Reads one line from stdin (or a hidden prompt at a terminal) — never an argument: `--check-code <code>` is exit `2`, for the `ps` reason above.
- Prints on stdout and nothing else: `valid: …`, or `invalid: <category>` — a fixed kebab-case token — followed by one plain-English line naming the field and the rule.
- Exit `0` valid, `1` invalid, `2` usage.
- Never echoes the code, the token, the credential or either address.

It grades every import rule above, and is stricter than the app in these places:

| Rule | App | Validator |
|---|---|---|
| self-only address (loopback, unspecified, `localhost`) | imports | `address-only-reachable-from-the-gateway-itself` |
| gateway URL ending in `/v1` | imports, then requests `/v1/v1/…` | `gateway-url-ends-in-v1` |
| `token` under `auth: none` | imports, drops the token | `keyless-code-carries-token` |
| JSON `null` for a conditional field | reads it as absent | `null-instead-of-omitted` |
| `auth` missing or unknown | reads it as `bearer` | required, `bearer` or `none` |
| line longer than `CHECK_CODE_MAX_BYTES` | imports | refused before decoding |
| number literal longer than `CHECK_CODE_MAX_NUMBER_CHARS` | reads it, up to a limit of its own | refused |
| a key written twice in one object | keeps one value | refused |
| base64 padding | re-pads a short one, ignores extra `=` | exact, or refused |
| address text outside visible ASCII, host grammar, port range, zone-id spelling | reads it | refused — the same grammar `--emit-code` applies before it mints |

It checks neither connectivity nor certificate trust — `valid:` says the code will import, not that the gateway answers; `--check-adapter` or `--check-server` against the same address is the proof of that. `--emit-code` and `--check-code` part on purpose in three places: the self-only rule (the minter still writes a loopback code for Conduck on the same Mac), the line bound and the number-literal bound. The reason vocabulary, the grading order and the provenance of each rule are in [MANUAL.md](MANUAL.md#validate-a-setup-code---check-code).

**The vectors, and what conformance means.** [`tests/fixtures/pairing-vectors.json`](tests/fixtures/pairing-vectors.json) is this section as frozen data, on three axes: `minter` (what `--emit-code` does with the inputs), `import` (the app's verdict) and `mint` (`--check-code`'s). `tests/run-pairing-vectors-suite.sh` proves `--emit-code` and `--check-code` agree with every vector. A native minter is **conformant** when: (a) for every accept vector whose `mint` is `pass` and whose inputs it supports (kind, file lane), its code decodes to a JSON object equal to `expected` — `transport` ignored (informational; `--emit-code` writes `public` by default, a native minter may omit it) and minter-chosen display values (`name`, and `model` of a custom kind) compared for presence only; (b) it never emits the shape of an accept vector whose `mint` is `fail`, refusing the inputs where the vector has them; (c) the `exact` entries are orientation only; (d) refuse vectors are import failures, and `--check-code` names their first category. Equality is semantic: key order and Unicode escaping are free, and an extra key is ignored.

**Who maintains what.** Conduck owns import compatibility, the versioned vectors and the app-side test. An integrator owns its minter. A tightening ships as a vectors revision bump plus a CHANGELOG line, never as a silent change to v1 fields.
