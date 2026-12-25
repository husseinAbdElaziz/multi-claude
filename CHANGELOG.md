# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.7.1] - 2026-12-25

### Fixed

- One profile can run in more than one terminal.

### Changed

- A second run of a profile leaves the links in its config dir alone. Only the first run remakes them.
- `mcc uninstall` no longer holds the profiles while its question is open. A profile that is started meanwhile stops the uninstall.

## [0.7.0] - 2026-12-25

mcc is stricter now. Where it used to guess or stay quiet, it stops and says why.

### Read this first

These can break a setup that worked before:

1. The macOS binaries need **macOS 15 or newer**.
2. Arguments for claude must come **after `--`**. An unknown option is an error.
3. A `provider.json` that mcc cannot use **stops the launch**. Before, mcc quietly ran claude against Anthropic.
4. Profile names are **exact**. `mcc Work` no longer runs `work`.
5. `mcc ui` only works through **the link it prints**.

### Added

- `mcc -- <args>` and `mcc default` run the default profile.
- `mcc help`, and `--help` after any command.
- A warning when `settings.json` sets `ANTHROPIC_BASE_URL`. Claude Code would use that value and skip your provider.
- `mcc ui`: the model is optional, and "Fetch Models" also works for Anthropic-style providers.

### Changed

#### Running claude

- **Command line:** an unknown option or an extra argument is an error (exit code 2). Before, it was ignored.
- **Profile names:** a name cannot be a command word (`new`, `ls`, ...) or start with `-`.
- **Providers:** a `provider.json` that cannot be read, has an unknown `type`, or has an `api_url` without `http://` or `https://` stops the launch with the reason.
- **Claude models** go to your own `ANTHROPIC_BASE_URL` when you have one (a company gateway), not always to Anthropic.
- **Questions** (`[y/N]`) go to stderr. So `mcc work -- -p "..." > out.txt` never puts a question into your output.

#### Other commands

- **Update check:** after you say no, mcc asks again a day later, not on every run.
- **`mcc ls`** is sorted and prints to stdout.
- **`mcc uninstall`** refuses while a profile is running.
- **Install script:** it stops when it cannot check the checksum. Before, only a wrong sum stopped it.
- **Build:** Zig 0.17.1 (was 0.16.0).

### Fixed

#### Custom providers

- Streaming answers arrive as the provider sends them, not in bursts. A cut-off answer is an error now, not "complete".
- `openai_compat`: the whole prompt and all tool results are sent. Before, only the first text block was.
- `openai_compat`: token usage is reported, and provider errors show the real reason.
- `count_tokens` on an `anthropic_compat` provider no longer runs a real, billed completion.
- A provider whose `model` is a Claude model (like a gateway that serves `claude-sonnet-4-6`) gets its requests now. Before, they went to Anthropic.

#### Stopping mcc

- The proxy lives as long as mcc: it never stays behind, and Ctrl-C does not kill it too early.
- `kill <mcc>` or a closed terminal stops claude too. Before, claude kept running without its proxy.
- Ctrl-Z gives the shell back, and `fg` continues mcc and claude.
- mcc ends the way claude ended: same exit code, or same signal. So a shell loop still stops on Ctrl-C.

#### Profiles

- A launch no longer deletes a link you made yourself inside a profile (like `projects` on another disk).
- `~/.multi-claude`, its `profiles` dir or a profile can be a link to another disk. Before, mcc did not list such a profile, or stopped with `NotDir`. A link that leads nowhere is a clear error now.
- `mcc delete` and `mcc uninstall` remove only the link of linked data and say where the data still is. Before, they said "deleted" while it stayed on disk.
- `mcc new` and `mcc delete` are safe when two run at once, or when one is stopped half way. `mcc delete` refuses a profile that is running.
- A damaged `manifest.zon` is an error now. Before, it quietly turned an isolated profile into a shared one.

#### Other commands

- `mcc update`, `mcc uninstall` and the install script no longer report success when they failed.
- The update check cannot hang a launch. It gives up after a few seconds.
- `mcc doctor` finds a `claude` file that cannot be run, and keeps checking when the profiles dir cannot be read.
- A question (`[y/N]`) only reads the first line. So a pasted block cannot answer "yes" by accident.
- An error mcc has no own words for is one clear line, not a stack trace.

### Security

- Your `ANTHROPIC_API_KEY` and Claude login are never sent to a custom provider.
- The provider key is not sent along on a redirect to another host, or from HTTPS to plain HTTP.
- `mcc ui`: every call needs the token of this run. So another web page cannot read or change your provider keys.
- `mcc ui`: config files with keys are private (mode 0600) from the start.
- `ANTHROPIC_CUSTOM_HEADERS` you set yourself are kept.

## [0.6.1] - 2026-06-13

### Fixed

- Custom models behind a redirecting `http://` provider URL now work again (regression in 0.6.0). Two problems stacked on the proxy's request-forwarding path: the outbound client was rebuilt without the CA-bundle/clock pre-load (the 0.6.0 fix only covered model discovery), and — more importantly — the proxy never followed the redirect. ngrok and similar gateways answer a plain-HTTP `api_url` with a `307` to HTTPS, and `std.http.Client` can't follow that once the POST body has been streamed (it returns `error.RedirectRequiresResend`). The result was an endless retry loop with no request ever reaching the model. The forwarder now uses the shared CA-preloaded client and follows up to 3 redirects itself, replaying the in-memory body to the new URL. (Setting the provider URL to `https://` directly still avoids the extra round-trip.)

## [0.6.0] - 2026-06-13

### Fixed

- UI and proxy servers now rebind their port immediately on restart. After Ctrl+C the listening socket lingers in `TIME_WAIT`, and without `SO_REUSEADDR` the next `mcc ui`/proxy launch failed with `error: AddressInUse` for a minute or two. Both long-running listeners now set `reuse_address`, so a restart binds right away. (`findFreePort` keeps the default so it still detects genuinely free ports.)
- `http` → `https` redirects no longer panic in the proxy and web HTTP clients. `std.http.Client` only loads the system CA bundle on its first HTTPS request; when the first request was plain HTTP and the server redirected to HTTPS, the handshake read an unset `client.now` and crashed. The CA bundle and clock are now pre-loaded, so redirects (e.g. provider model fetching) work.

## [0.5.2] - 2026-06-07

### Fixed

- Update check no longer prompts a downgrade. The launcher compared the running version against GitHub's `releases/latest` for inequality only, so a stale or lagging remote release (e.g. local `v0.5.1`, remote `v0.5.0`) triggered an `Update mcc v0.5.1 -> v0.5.0` prompt. Versions are now compared numerically segment by segment; the prompt and `mcc update` only proceed when the remote is strictly newer (`mcc update --force` still reinstalls).

## [0.5.1] - 2026-06-07

### Fixed

- Custom models with a provider-routing prefix now work. Claude Code prepends segments to the model id (e.g. `anthropic/lmstudio/cyankiwi/Qwen3.6-27B-AWQ-INT4`); the proxy now matches the configured id as a suffix at a `/` boundary and rewrites the outbound request to the bare id, so the provider no longer returns `404 model does not exist`. Exact ids, globs, and `*` wildcards are unchanged.
- `mcc` (the default profile) now honors a globally-configured provider (`~/.multi-claude/provider.json`): it routes through the proxy and forces the configured model via `--model`, the same as a named profile — no profile creation required. With no provider configured it still launches `claude` directly.

## [0.5.0] - 2026-06-07

### Added

- Provider config UI now has an **API Format** dropdown (OpenAI-compatible vs Anthropic-compatible), so the endpoint's protocol is chosen explicitly instead of always defaulting to Anthropic. New providers default to OpenAI-compatible (Ollama, LM Studio, OpenAI, OpenRouter, vLLM).
- Provider config UI now has a **model dropdown** with a **Fetch Models** button that queries the provider's `/models` endpoint (`GET /api/fetch-models`) and lists available models. Selecting a model is now required before saving when an API URL is set.

### Fixed

- Custom (non-`claude-*`) models now route correctly: the launcher routes both `openai_compat` and `anthropic_compat` providers through the local proxy, so requests reach the configured endpoint instead of falling back to Anthropic.
- `anthropic_compat` providers no longer trigger Claude Code's "Detected a custom API key" prompt — routing through the proxy keeps `ANTHROPIC_API_KEY` out of Claude Code's environment.
- Model fetch (UI and proxy auto-discovery) no longer panics on `GET /models`: send a bodiless request instead of a zero-length body (which tripped a `requestHasBody()` assertion), and request `identity` encoding so responses aren't gzipped.

## [0.4.0] - 2026-06-07

### Added

- Update check on launch: when running a profile (`mcc` / `mcc <profile>`), mcc checks GitHub for a newer release and, on an interactive terminal, asks whether to update now (`y` runs `mcc update`; `n` continues). Never updates automatically. The check is throttled to at most once per 24h (cached in `~/.multi-claude/.update_check`) and bounded by a short network timeout; non-interactive shells (pipes/CI) print a one-line notice instead of prompting and never block.

### Security

- Proxy now requires a per-run secret on every request, passed via a custom header (`X-Mcc-Proxy-Secret`) so no other local process or browser page can drive the proxy with the user's real credential. Claude Code's own Anthropic auth flows through untouched for `claude-*` passthrough; the gate header is stripped before forwarding upstream.
- Provider config UI (`/api/`) now rejects cross-site requests (CSRF) via `Sec-Fetch-Site`/`Origin` checks, and validates profile names against an allowlist to block path traversal.
- Config files holding API keys are written `0600` (owner-only).
- UI escapes interpolated profile names to prevent XSS.

## [0.3.0] - 2026-06-05

### Added

- Custom provider support via `provider.json` per profile: set a custom `api_url`, `api_key`, and `model`.
- `openai_compat` provider type: routes requests through a local proxy that translates between Anthropic and OpenAI Chat Completions APIs, enabling LM Studio, vLLM, and compatible endpoints.
- `anthropic_compat` provider type: direct base URL and API key override, no proxy required.
- `mcc web <profile>` command: local web UI for managing provider configuration.

## [0.2.0]

### Added

- `mcc update` command to update an installer-based install to the latest release in place (reuses `install.sh` for OS/arch detection and checksum verification). Compares the installed version against the latest GitHub release and skips the download when already current (`--force` to reinstall anyway). Detects Homebrew-managed installs and defers to `brew upgrade mcc`.
- `mcc uninstall` command to remove mcc's data directory (`~/.multi-claude`) and the binary, with a confirmation prompt (`--yes`/`-y` to skip). Detects Homebrew-managed installs and defers to `brew uninstall`; never touches `~/.claude`.

## [0.1.0] - 2026-06-01

Initial release.

### Added

- `mcc` CLI for running multiple Claude Code profiles on one device, built in Zig 0.16.0 as a single dependency-free binary.
- Default profile passthrough: bare `mcc` runs `claude` against the real `~/.claude`, untouched.
- Profile commands: `mcc <profile>`, `mcc new <profile>`, `mcc delete <profile>`, `mcc ls`, `mcc which <profile>`, and `mcc doctor`.
- Share-everything model: profiles symlink `settings.json`, `CLAUDE.md`, `skills/`, and `plugins/` to `~/.claude` while keeping auth and live session state private.
- `--no-share` flag to create fully isolated profiles.
- Per-profile advisory locking (`flock` on `run.lock`) to guard against running the same profile twice.
- Guardrails: reserved `default` profile name, unknown-profile suggestions (Levenshtein), and delete that never touches shared data.
- Pass-through of extra arguments to `claude` via `--`.
- Homebrew formula (`Formula/mcc.rb`) and tap-based installation.
- `install.sh` installer for macOS, Linux, and WSL with OS/arch detection and checksum verification.
- Release automation (`.github/workflows/release.yml`): cross-compiled static binaries for `macos-arm64`, `macos-x64`, `linux-x64`, and `linux-arm64`, published to GitHub Releases with `SHA256SUMS`.
- Build-time version injection via `-Dversion` so `mcc --version` matches the released tag.

### Platform support

- macOS and Linux (including WSL). Native Windows is not supported because profile sharing relies on symlinks.

[Unreleased]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.7.0...HEAD
[0.7.0]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.6.1...v0.7.0
[0.6.1]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.5.2...v0.6.0
[0.5.2]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/husseinAbdElaziz/multi-claude/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/husseinAbdElaziz/multi-claude/releases/tag/v0.1.0
