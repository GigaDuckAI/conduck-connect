<p align="center">
  <img src="https://conduck.com/conduck-icon-128.png" width="72" height="72" alt="Conduck app icon" />
</p>

<h1 align="center">conduck-connect</h1>

<p align="center"><strong>Connect your self-hosted AI to Conduck — without guessing at HTTPS, compatibility, or file transfer.</strong></p>

<p align="center">
  A guided setup tool that runs on your own Mac or Linux server.<br />
  It checks the route, tests your real AI, and hands you a setup code to scan in Conduck.
</p>

<p align="center">
  <a href="https://github.com/gigaduckai/conduck-connect/releases/latest"><img src="https://img.shields.io/github/v/release/gigaduckai/conduck-connect?sort=semver&label=release" alt="Latest conduck-connect release" /></a>
  <a href="https://github.com/gigaduckai/conduck-connect/actions/workflows/ci.yml"><img src="https://github.com/gigaduckai/conduck-connect/actions/workflows/ci.yml/badge.svg" alt="Continuous integration status" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/gigaduckai/conduck-connect" alt="Apache-2.0 license" /></a>
</p>

<p align="center">
  <a href="#quick-start">Quick start</a>
  ·
  <a href="https://conduck.com/setup/">Setup guide</a>
  ·
  <a href="MANUAL.md">Full manual</a>
  ·
  <a href="https://conduck.com">Get Conduck</a>
</p>

`conduck-connect` is the companion setup tool for [Conduck](https://conduck.com), the native Apple client for your own AI. Run it on the machine where your AI lives — a VPS, a home server, or an always-on Mac — not on your iPhone. It works with any server that speaks the OpenAI chat API, and recognizes OpenClaw and Hermes on its own.

[![How conduck-connect works: set up once on your server, then Conduck talks directly to your AI, with conduck-connect out of the path.](docs/images/conduck-connect-how-it-works.png)](docs/images/conduck-connect-how-it-works.png)

## Quick start

Download the latest release, preview what setup would do, then run it:

```bash
curl -fsSLO https://github.com/gigaduckai/conduck-connect/releases/latest/download/conduck-connect.sh
bash conduck-connect.sh --setup --dry-run   # changes nothing, sends nothing
bash conduck-connect.sh --setup
```

It's one readable Bash script (macOS or Linux, Bash 3.2+, no `chmod` needed). Want to check it first? See [Read it before you run it](MANUAL.md#read-it-before-you-run-it) for pinned downloads, checksums, and a guided source review.

## What setup asks you

<table>
<tr>
<td width="50%" valign="top">
<h3>1 · Which AI?</h3>
<p>OpenClaw, Hermes, or another OpenAI-compatible server. It finds your server and helps turn on its chat API if needed.</p>
</td>
<td width="50%" valign="top">
<h3>2 · How will your devices reach it?</h3>
<p>Private Tailscale, public Tailscale Funnel or Cloudflare Tunnel, or an address you already have. It explains each route and asks before exposing anything.</p>
</td>
</tr>
<tr>
<td width="50%" valign="top">
<h3>3 · Do you want full file exchange?</h3>
<p>Optional: a shared folder behind a password-protected WebDAV server. Chat and inline attachments work without it.</p>
</td>
<td width="50%" valign="top">
<h3>4 · Check, then pair</h3>
<p>Tests models, chat, images, and files if chosen. Then shows a QR code to scan on iPhone or iPad, or a code to paste on Mac.</p>
</td>
</tr>
</table>

Every prompt says what Enter does. Press **i** to explain, **b** to go back, **q** to quit. Configuration changes always need your OK.

> [!IMPORTANT]
> The setup code is a password, not a receipt. It carries your AI server's token and, if configured, the file-server login. Treat every QR code, screenshot, and pasted copy accordingly.

## More it can do

| Command | What it does |
|---|---|
| `--check-server <url>` | Checks whether existing software (Ollama, vLLM, LiteLLM…) behaves the way Conduck needs |
| `--check-adapter <url>` | Checks a server built for Conduck against the stricter [adapter contract](https://conduck.com/setup/adapter/v1/) |
| `--list` | Shows your saved setups, without printing secrets |
| `--edit [id]` | Changes one setting and re-tests what it affects |
| `--forget <id>` | Removes one setup — never your AI server, shared folder, or paired devices |
| `--help` | Every command, option, and exit status |

Checks send real requests, which may use paid model quota, but don't change your server's configuration. Pass tokens through `CONDUCK_TOKEN`, never as a command-line argument. Scripting it? Read the [command reference](MANUAL.md#public-commands-and-flags) and the [automation contract](AGENTS.md#for-ai-tools-driving-this-script) first.

## Trust model

| | What conduck-connect does |
|---|---|
| **Telemetry** | None. No Conduck server is in the path |
| **Changes** | Shows each change and asks before touching your gateway, config, or network exposure |
| **Exposure** | Names each route and its consequences; refuses to publish a server that has no key unless you use the expert override |
| **Secrets** | Never saves your gateway token; stores file-server credentials with restricted permissions |
| **Traffic** | Talks only to the servers you name, plus Tailscale or Cloudflare if you choose them |
| **Installs** | Nothing. It never installs an AI server, Tailscale, `cloudflared`, or `rclone` for you |

[WHAT-IT-TOUCHES.md](WHAT-IT-TOUCHES.md) lists every file, service, port, request, and how to undo each one.

**Requirements:** macOS or Linux, Bash 3.2+, `curl`, `python3`, `openssl`. Conduck needs HTTPS with a certificate your device trusts, or plain HTTP to a private IP address (or the machine's `.local` name) on your local network — the wizard steers you to a route that works. Details: [Reaching your gateway](MANUAL.md#reaching-your-gateway).

## Documentation

- [Manual](MANUAL.md) — every command, the checks, HTTPS routes, manual WebDAV, and [troubleshooting](MANUAL.md#troubleshooting) keyed to the exact messages the tool prints
- [What it touches](WHAT-IT-TOUCHES.md) — the full inventory of changes and undo paths
- [Setup code format](PAYLOAD.md) — the versioned `conduck-setup:v1` wire format, including rules for servers that mint codes themselves
- [Security](SECURITY.md) — threat model, credential handling, private vulnerability reporting
- [AI and automation](AGENTS.md#for-ai-tools-driving-this-script) — what a machine may drive and where a human takes over

## Contributing

The source is the numbered modules in [`src/`](src/), joined in `src/manifest.txt` order into the generated `conduck-connect.sh`. Edit a module, never the root script — CI rejects drift. See [CONTRIBUTING.md](CONTRIBUTING.md) before changing the tool.

**Release boundary.** Quick start downloads the latest published release, not `main`. This checkout's source is at `v0.17.1`. The [releases page](https://github.com/gigaduckai/conduck-connect/releases) is the authority on what users can download.

Questions and setup help: [Conduck Discord](https://conduck.com/discord/). Bugs: GitHub issues. Security issues: privately via [SECURITY.md](SECURITY.md).

## License

`conduck-connect` is licensed under [Apache-2.0](LICENSE). The embedded Project Nayuki QR Code generator remains under its MIT license; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

The Conduck name is not covered by the code license. [TRADEMARKS.md](TRADEMARKS.md) explains permitted references and fork identity.
