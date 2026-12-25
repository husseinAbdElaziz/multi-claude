# mcc — Multi-Claude CLI

Use more than one [Claude Code](https://claude.ai/code) account on one machine. For example a work account and a personal one, at the same time.

- Each profile has its own login and its own sessions.
- All profiles share your settings, plugins, skills and memory from `~/.claude`.
- Your normal `claude` setup is never touched.
- A profile can use another model provider (LM Studio, Ollama, OpenRouter, ...).

mcc is one small binary with no dependencies.

## Install

mcc runs on **macOS**, **Linux** and **WSL**. Native Windows is not supported, because mcc needs symlinks.

### Homebrew

```bash
brew tap husseinAbdElaziz/tap
brew install mcc
```

### Install script

```bash
curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/multi-claude/main/install.sh | bash
```

The script picks the right binary for your machine, checks its checksum, and puts it in `/usr/local/bin` (or `~/.local/bin` when that is not writable). If the checksum cannot be checked, nothing is installed.

Want another version or another place? Set `MCC_VERSION` or `MCC_INSTALL_DIR`:

```bash
MCC_VERSION=0.1.0 MCC_INSTALL_DIR="$HOME/bin" \
  bash -c "$(curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/multi-claude/main/install.sh)"
```

## Quick Start

```bash
mcc new work     # 1. make a profile called "work"
mcc work         # 2. run claude with it
mcc              # your normal claude, same as before
```

A new profile has its own login. The first time, claude asks you to log in: use the account you want for this profile.

Want a profile that shares nothing with `~/.claude`?

```bash
mcc new work --no-share
```

## Commands

| Command                        | What it does                                             |
| ------------------------------ | -------------------------------------------------------- |
| `mcc`                          | Run claude with the **default** profile (same as `claude`) |
| `mcc <profile>`                | Run claude with that profile                             |
| `mcc new <profile>`            | Make a new profile that shares with `~/.claude`          |
| `mcc new <profile> --no-share` | Make a profile that shares nothing                       |
| `mcc delete <profile>`         | Delete a profile (never the default)                     |
| `mcc ls`                       | List all profiles                                        |
| `mcc which <profile>`          | Show the config dir of a profile                         |
| `mcc doctor`                   | Check that everything is set up right                    |
| `mcc ui [--port <n>]`          | Open the provider page in your browser (port 8989)       |
| `mcc update`                   | Update mcc to the latest release                         |
| `mcc uninstall`                | Remove mcc's data and binary (never `~/.claude`)         |
| `mcc help`                     | Show help                                                |

### Arguments for claude

Put them after `--`:

```bash
mcc work -- --resume
mcc -- --resume            # default profile
```

Everything before `--` is for mcc. An option or argument mcc does not know is an error, so a typo never runs the wrong thing.

### Options

| Flag               | What it does         |
| ------------------ | -------------------- |
| `--help`, `-h`     | Show help            |
| `--version`, `-v`  | Show version         |
| `--verbose`, `-vv` | Show debug messages  |

## What is shared

The default profile is your real `~/.claude`. mcc does not touch it.

Every other profile has its own config dir. Some things in it are links to `~/.claude`, the rest is private.

**Shared with `~/.claude`:**

- `settings.json` — your settings
- `CLAUDE.md` — global memory
- `skills/` — global skills
- `plugins/` — plugins and marketplaces

**Private to each profile:**

- Login and account
- Sessions, history, todos and projects

With `--no-share` nothing is shared. The profile stands fully alone.

## Other model providers

A profile can talk to another model endpoint: LM Studio, Ollama, vLLM, OpenRouter, a company gateway, and so on.

1. Run `mcc ui`. It opens a page in your browser.
2. Pick **Default (all profiles)** or one profile.
3. Fill in the API format, the URL, the key and the model. **Fetch Models** lists the models of the provider.
4. Save.
5. Run `mcc <profile>` as usual.

```bash
mcc ui                  # port 8989
mcc ui --port 9000      # another port
```

`mcc ui` prints a link like `http://127.0.0.1:8989/#token=...`. The page only works through that link, and the token is new on every run. So no other web page can get at your API keys.

On a machine you share with other users: they can see the link in the process list while the browser is being opened. On Linux that can be for as long as the browser runs.

### The `provider.json` file

The page writes a `provider.json` file. You can also write it yourself. There is one per profile, and a global one at `~/.multi-claude/provider.json`. A profile without its own file uses the global one.

| Field     | What it is                            |
| --------- | ------------------------------------- |
| `api_url` | Base URL of the endpoint              |
| `api_key` | API key for the endpoint              |
| `model`   | Model name to ask for (optional)      |
| `type`    | `anthropic_compat` or `openai_compat` |

- **`anthropic_compat`** — the endpoint speaks the Anthropic Messages API. Requests are forwarded as they are, with `api_key` sent as `Authorization: Bearer`.
- **`openai_compat`** — the endpoint speaks the OpenAI Chat Completions API (LM Studio, Ollama, vLLM, OpenRouter, ...). Requests and answers are translated, streaming included.

A file that cannot be read, has an unknown `type`, or has an `api_url` without `http://` or `https://` stops the launch with an error.

### Which request goes where

When a profile has a provider, `mcc` starts a small proxy on `127.0.0.1` next to `claude`. The proxy only accepts requests from that `claude` (a new secret on every run).

- With a `model` set: `mcc` starts claude with `--model <model>`, and requests for that model go to the provider.
- With no `model` set: every model that is not `claude-*` goes to the provider.
- All other requests go where they go without `mcc`: to your own `ANTHROPIC_BASE_URL` when it is set in your shell (a company gateway), else to Anthropic.
- Your Claude login and `ANTHROPIC_API_KEY` are never sent to the provider.

### Limits

- Do not set `ANTHROPIC_BASE_URL` in the `env` block of `settings.json`. Claude Code prefers that value over the proxy. `mcc` warns when it sees this.
- `openai_compat`: images, documents and thinking blocks are not sent. The model gets a short note where an image or document was.
- `openai_compat`: token counting is an estimate.

## Update

```bash
mcc update          # does nothing when you are on the latest release
mcc update --force  # install again anyway
```

- `mcc update` gets the latest release, checks its checksum and replaces the binary. It needs `curl` or `wget`.
- Installed with Homebrew? Then use `brew update && brew upgrade mcc`. `mcc update` tells you so.
- Once a day `mcc` also looks for a new release when it starts claude, and tells you. In a terminal it asks whether to update now.
- A binary that is not called `mcc` (a copy like `mcc-dev`) is never replaced.

## Uninstall

```bash
mcc uninstall          # asks first
mcc uninstall --yes    # does not ask
```

- This removes `~/.multi-claude` (all profiles) and the `mcc` binary. Your real `~/.claude` is never touched.
- Close all running profiles first. `mcc uninstall` refuses while one is running.
- Installed with Homebrew? The binary stays, and mcc points you to `brew uninstall mcc`.
- If the data cannot be removed, the binary stays, so you can run `mcc uninstall` again.

## Good to know

**Running**

- Profiles can run at the same time. One profile can also run in more than one terminal.
- Ctrl-C, Ctrl-Z and `fg` work as they do with `claude` alone. `mcc` ends with claude's exit code.
- `kill <mcc>` or a closed terminal stops `claude` too. The proxy never outlives `mcc`.

**Names**

- Profile names are exact: `Work` and `work` are two names, also on a Mac.
- `default` and mcc's command words (`new`, `ls`, ...) cannot be profile names.
- An unknown profile fails with a "did you mean ...?" hint when a similar name exists.

**Deleting**

- `mcc delete` only removes the profile dir. Nothing in `~/.claude` is touched.
- `mcc delete` refuses a profile that is running.
- If a delete is stopped half way, `mcc doctor` says so and the same `mcc delete <name>` finishes it. Until then the name cannot be used for a new profile.
- A profile whose `manifest.zon` cannot be read is not started. mcc does not guess whether it is shared or isolated.

## Data on another disk

You can keep mcc's data somewhere else with a link. Each of these can be a link to a dir in another place:

- `~/.multi-claude`
- its `profiles` dir
- one profile
- the `config` dir of a profile

What mcc does with links:

- A link that leads nowhere (the disk is not plugged in): mcc stops and says so. `mcc ls` and `mcc doctor` show it, and `mcc delete <name>` removes the link of a profile.
- `mcc delete` and `mcc uninstall` never follow a link. Only the link is removed, and mcc tells you where the data still is.
- A link you put in a private place yourself (for example `projects` on another disk) is kept. So is a real file or dir you put in a shared place.
- When a disk is mounted on `~/.multi-claude`, `mcc uninstall` removes its files and the dir itself stays.

## Directory Layout

```
~/.claude/                          # DEFAULT profile (untouched)
  settings.json  CLAUDE.md  skills/  plugins/

~/.multi-claude/
  profiles/
    personal/
      manifest.zon                  # profile metadata
      config/                       # the CLAUDE_CONFIG_DIR of this profile
        settings.json  -> ~/.claude/settings.json   (symlink)
        skills/        -> ~/.claude/skills           (symlink)
        plugins/       -> ~/.claude/plugins          (symlink)
        sessions/                          (private dir)
      run.lock                         # held while the profile runs, so it is not deleted then
```

## Building

Requires [Zig 0.17.1](https://ziglang.org/). No other dependencies.

```bash
# Debug build
zig build

# Release build
zig build -Doptimize=ReleaseSafe
cp zig-out/bin/mcc /usr/local/bin/

# Run tests
zig build test

# Run the end-to-end test (offline, needs python3)
zig build smoke
```

The end-to-end test runs the real binary with a fake `claude` and a fake provider from `tests/smoke/`. It makes no real API call.

## Platform Support

- **macOS**: Supported (the release binaries need macOS 15 or newer)
- **Linux**: Supported (WSL too)
- **Windows**: Not supported, because mcc needs symlinks

## License

MIT
