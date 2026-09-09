# Contributing to conduck-connect

`conduck-connect` ships as one readable shell script that pairs a self-hosted AI
gateway with the [Conduck](https://conduck.com) app. Contributions are welcome:
bug fixes, clearer diagnostics, new gateway support, tests, and documentation
improvements alike. Thanks for taking the time.

## Sign off your commits (DCO)

This repository enforces the [Developer Certificate of Origin 1.1](https://developercertificate.org/).
Every commit must carry a `Signed-off-by` line, added with:

```
git commit -s
```

By signing off you certify the DCO — in short, that you wrote the change or
otherwise have the right to submit it under the repository's license
(Apache-2.0). That's the whole agreement: there is **no CLA** and no copyright
assignment.

Sign-off is the one **branch-protection–required check**: a DCO bot verifies
every commit on a pull request, and `main` will not accept the merge until it
passes. CI (`static`, `connector-checks`) runs on every pull request and is
expected to be green — maintainers don't merge a red PR — but it is not
currently wired as a hard protection gate, so treat it as review policy rather
than a mechanical block. Forgot to sign off? `git commit --amend -s` fixes the
last commit;
`git rebase --signoff <base>` fixes a whole branch. Push the corrected history
and the check re-runs.

Rather than rely on remembering the flag, enable the tracked hook once per clone:

```
git config core.hooksPath .githooks
```

`.githooks/prepare-commit-msg` then adds the trailer for you. It is keyed on the
commit **author** (the person who can certify the change, and not always the
committer), skipped for merge and squash messages, and idempotent — so
`git commit -s` keeps working and never produces a duplicate line.

## Development baseline

The script runs on **Linux and macOS** and must stay **Bash 3.2-compatible** —
that is the `bash` macOS still ships, so no `declare -A`, no `${var^^}`, no
`mapfile`. Its hard requirements beyond a POSIX shell are `python3`, `curl`, and
`openssl`; the optional path tools it integrates — Tailscale, `cloudflared`,
`rclone` — it uses only when already present and never installs. Keep both lists
as they are (see invariants below).

The maintainable source lives in [`src/`](src/) and is assembled
deterministically into the checked-in `conduck-connect.sh` release artifact.
Edit the relevant `*.inc.sh` module, then run:

```bash
bash scripts/build-release.sh
bash scripts/build-release.sh --check
```

Never hand-edit only the generated artifact: CI rejects source/artifact drift.

## Running tests

- **`bash scripts/build-release.sh --check`** — proves the checked-in release
  artifact is byte-identical to the modular source.
- **`bash scripts/build-release.sh --map`** — prints `module -> start_line`.
  CI lints the generated artifact, not `src/*.inc.sh` (the modules
  share variables across file boundaries, so linting them standalone reports
  ~50 spurious "appears unused" findings). Use `--map` to translate a reported
  artifact line back to its module and offset.
- **`bash scripts/test-response-fixtures.sh`** — runs the generated script's
  pure reply evaluator against the vendored Apple-authoritative corpus.
- **`bash tests/run-checks-suite.sh`** — the adapter/server/command regression
  matrix, with no external dependencies.
  Run it before every PR; behavioral changes must keep it green and add or
  update cases for what changed.
- **`bash tests/run-pairing-vectors-suite.sh`** — the pairing-vector conformance
  suite: proves `--emit-code` and `--check-code` agree with every frozen vector
  in `tests/fixtures/pairing-vectors.json`, the data form of `PAYLOAD.md`'s
  *Minting a code for another device*. Hermetic and fast; run it after any
  change to the payload builder, the validator, the URL helpers, or the fixture
  — and a vector never gets its expectation from running the minter, because
  regeneration preserves mistakes.
- **`bash tests/run-check-adapter-rclone-integration.sh`** — optional, needs `rclone`
  installed. It proves the file-lane freshness check against a real WebDAV
  server; run it by hand when you touch the file lane.

CI runs the same suite on every pull request.

## Project invariants

These are the constraints the script exists to keep. A change that breaks one is
not a bug fix — it needs prior discussion in an issue.

- **One readable release artifact.** Users download and run only
  `conduck-connect.sh`. The repository source is modular, but the generated
  script never sources fragments or helpers at runtime. Keep the generated
  artifact plain, unminified, and byte-reproducible from `src/`.
- **Zero telemetry.** The script's only outbound requests go to the user's own
  gateway and file lane. It never phones home; there is no GigaDuck server.
- **No silent privilege elevation.** Any `sudo` is shown in full first and runs
  only after an explicit confirmation — and several paths just print the command
  for the user to run themselves. The script never elevates silently or runs a
  command the user hasn't seen.
- **No new runtime dependencies** beyond `bash`/`python3`/`curl`/`openssl`
  without prior discussion. Every dependency is a host the user must already
  have; additions are deliberate.
- **Secrets never appear** in issues, test output, fixtures, or commits.
  Pairing codes (`conduck-setup:...`), bearer tokens, gateway URLs, and
  file-lane credentials are all secrets — a pairing code alone grants full
  access to the user's agent. Tests and fixtures use placeholders.
- **The vendored Nayuki QR block is third-party** (Project Nayuki, MIT) and
  stays **unmodified**. CI verifies it against a pinned checksum and asserts it
  imports only the Python standard library; a change there fails the build.
- **No self-signed path, and no certificate pinning.** Where an address is
  encrypted, the connector will not set a user up on a certificate their devices
  do not already trust. Two independent reasons, and both are permanent: App
  Transport Security lets an Apple app make certificate evaluation stricter and
  never looser, so the app refuses such a gateway below its own code; and the
  pairing payload carries no certificate field by design, because a setup code is
  entirely attacker-supplied — a pin is something a human types into the app,
  never something a tool hands it. So an `https://` address the user supplies is a
  **gate**, not a preference: it verifies, and on failure it stops and names the
  three free routes to a trusted certificate. There is no accept-anyway override,
  and one cannot be added. The suite asserts the released artifact carries no
  pinning symbol and no `selfsigned` transport, and that a saved profile naming
  either is filtered out of the menu rather than offered and then failing — while
  requiring both certificate-diagnosis helpers to survive, so a refusal is always
  explained.
- **A plain-`http` address is a different question, and it is not an exception to
  the one above.** The connector accepts `http://` toward an address only the
  local network can reach, because a large part of the self-hosting world serves
  plain HTTP there and cannot be configured to do anything else. Nothing is being
  trusted more loosely: there is no certificate, no chain and no fingerprint, so
  there is nothing to evaluate and nothing a pin could tighten — which is exactly
  why it is *not* a way in for the self-signed path, and why the app refuses a
  stored fingerprint paired with such an address instead of dropping the pin. The
  boundary itself is not negotiable and not ours: Apple decides it from the address
  string before it connects, so a dotted domain name and the carrier-grade NAT
  range are refused however private the machine behind them is. A single-label
  name is refused too, rooted or not — the platform's verdict on one was never
  measured, and this path carries a bearer token in cleartext, so a shape the
  kernel does not confine is refused rather than guessed at. Plain `http` is
  accepted when it is typed and is never suggested, defaulted to, or produced by
  prepending a scheme; every prompt that takes one, and the screen that prints the
  code, say plainly that the lane is unencrypted.

## Protocol changes need prior discussion

Several things in this script are a contract shared with the Conduck app, and
the two must not drift independently. Open an issue before changing any of them:

- the **`conduck-setup:v1`** pairing payload (see `PAYLOAD.md`);
- the adapter/server **`[CHECK_ID]`** verdict identifiers;
- the **machine-summary schemas** (`CONDUCK_CHECK_ADAPTER schema=4 …`,
  `CONDUCK_CHECK_SERVER schema=2 …`) that build scripts parse. The grammar is
  frozen per schema number — field order, names, and enum values included — so
  *any* change to it, renaming the prefix included, must bump `schema=`;
- **URL normalization**, which is pinned to the app's own fixtures;
- **URL admissibility** — which addresses may be paired at all (`url_is_local_host`
  and the prompts that call it). It is the same rule the app applies on import and
  on read, so the two cannot drift independently: accept more than the app and the
  wizard mints a code that imports and then fails, accept less and it refuses an
  address the app is happy with. `tests/run-checks-suite.sh --only
  plain-http-is-local-only` is the parity fixture. `--check-code` grades a code
  with the same helpers and adds exactly ONE tier on top (`url_is_self_only_host`:
  loopback, the unspecified address, `localhost` in any spelling), refused with
  its own reason because the app deliberately still imports such a code — keep
  that tier out of `url_is_local_host`, and keep the reason vocabulary in
  `src/81-check-code.inc.sh` and `MANUAL.md` in step (the suite asserts it);
- any current-Apple-app request/body acceptance rule used by
  `--check-server`. This parity is scoped to the directly addressed endpoint:
  diagnostics intentionally do not follow redirects or forward credentials to
  `Location` targets. Android is still work in progress and is not the
  compatibility authority yet. Reply-shape changes start in the versioned
  Apple corpus; the connector and Android vendor byte-identical snapshots.

## Pull requests

- Keep PRs **small and focused** — one change per PR reviews and lands faster.
- In the description, say what a **user sees differently** after the change, not
  just what the code does.
- **Add or update tests** where behavior changes; keep `run-checks-suite.sh`
  green.
- Rebuild `conduck-connect.sh` after every source edit and keep
  `build-release.sh --check` green.
- Update **README.md**, **MANUAL.md**, **SECURITY.md**, and
  **WHAT-IT-TOUCHES.md** whenever the script's **privilege, network, or
  persistent-state** behavior changes — those docs are the audit surface and
  must stay accurate.
- Keep the docs in **present tense** — they describe the current design, not the
  history of changes.
- Sign off every commit (see above).

For anything large — new gateway support, a refactor, a protocol change — please
open an issue to discuss the direction first. It protects your time.

## Releases

Maintainers own **versioning, tags, and releases**. Don't bump `VERSION` or add
a `CHANGELOG.md` release heading in a feature PR unless a maintainer asks — the
release is cut separately, with the checksum and license files it ships beside
the script.

A version lives in **four** places: `VERSION` in `src/00-cli.inc.sh` (rebuild
the artifact after changing it), the `## [x.y.z]` heading in `CHANGELOG.md`,
the `source is at` line in the **Release boundary** paragraph of `README.md`,
and the deliberately independent `--version` pin in the help-surface case of
`tests/run-checks-suite.sh` (independent so a forgotten bump turns a check red
instead of passing quietly). The release workflow gates the first three and
refuses the tag unless they agree; CI's suite catches the fourth. The README
one is the easiest to forget and the tag fails on it, not on the push.

## Bugs, questions, and security

- **Bugs:** open a [GitHub issue](../../issues) using the bug form. Include the
  script version, your OS and shell, and the machine-summary line if a server or
  adapter check is involved.
- **Questions and setup help:** the [Discord](https://conduck.com/discord/) is
  usually faster.
- **Security vulnerabilities:** never in a public issue. See
  [SECURITY.md](SECURITY.md) for how to report privately.

## License and trademarks

Contributions are licensed under the **Apache License 2.0**, the repository's
license. The Conduck™ name and the duck-character brand artwork are trademarks
and brand assets of GigaDuck OÜ and are **not** covered by that license.
