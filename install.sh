#!/usr/bin/env bash
# mcc installer for macOS, Linux, and WSL.
#
#   curl -fsSL https://raw.githubusercontent.com/husseinAbdElaziz/multi-claude/main/install.sh | bash
#
# Environment overrides:
#   MCC_VERSION       version to install (e.g. 0.1.0); defaults to the latest release
#   MCC_INSTALL_DIR   directory to install into; defaults to /usr/local/bin or ~/.local/bin
set -euo pipefail

REPO="husseinAbdElaziz/multi-claude"
BINARY="mcc"

info() { printf '==> %s\n' "$*"; }
err() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Run a command, with sudo when the install dir needs it.
as_installer() { if [ -n "$elevate" ]; then sudo "$@"; else "$@"; fi; }

cleanup() {
  rm -rf "$tmp"
  if [ -n "$staged" ]; then
    rm -f "$staged" 2>/dev/null || { [ -n "$elevate" ] && sudo -n rm -f "$staged" 2>/dev/null; } || true
  fi
}

# All the work is in `main`, and `main` is called on the last line.
# So a download of this script that was cut off runs nothing.
main() {
  VERSION="${MCC_VERSION:-latest}"
  INSTALL_DIR="${MCC_INSTALL_DIR:-}"

  # --- detect platform ------------------------------------------------------
  os="$(uname -s)"
  case "$os" in
    Darwin) os_name="macos" ;;
    Linux)  os_name="linux" ;;
    *) err "unsupported OS '$os'. mcc supports macOS and Linux; on Windows use WSL." ;;
  esac

  arch="$(uname -m)"
  case "$arch" in
    arm64|aarch64) arch_name="arm64" ;;
    x86_64|amd64)  arch_name="x64" ;;
    *) err "unsupported architecture '$arch'." ;;
  esac

  asset="${BINARY}-${os_name}-${arch_name}.tar.gz"

  # --- resolve download URL -------------------------------------------------
  if [ "$VERSION" = "latest" ]; then
    base="https://github.com/${REPO}/releases/latest/download"
    label="latest"
  else
    v="${VERSION#v}"
    base="https://github.com/${REPO}/releases/download/v${v}"
    label="v${v}"
  fi
  url="${base}/${asset}"

  # --- pick a downloader ----------------------------------------------------
  # With time limits: a connection that hangs must not hang the install for ever.
  if command -v curl >/dev/null 2>&1; then
    fetch() { curl -fsSL --connect-timeout 10 --max-time 300 "$1" -o "$2"; }
  elif command -v wget >/dev/null 2>&1; then
    fetch() { wget -q -T 10 -t 2 -O "$2" "$1"; }
  else
    err "need either curl or wget installed."
  fi

  tmp="$(mktemp -d)"
  staged=""
  elevate=""
  trap cleanup EXIT

  info "Downloading ${asset} (${label})"
  fetch "$url" "$tmp/$asset" || err "download failed: $url"

  # --- verify checksum ------------------------------------------------------
  # Every release has a SHA256SUMS file. Nothing is installed without a match.
  fetch "${base}/SHA256SUMS" "$tmp/SHA256SUMS" || err "could not download the checksums: ${base}/SHA256SUMS"
  expected="$(awk -v f="$asset" '$2 == f {print $1}' "$tmp/SHA256SUMS")"
  [ -n "$expected" ] || err "the release has no checksum for ${asset}."
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$tmp/$asset" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$tmp/$asset" | awk '{print $1}')"
  else
    err "need sha256sum or shasum to check the download."
  fi
  [ "$expected" = "$actual" ] || err "checksum mismatch for ${asset} (expected ${expected}, got ${actual})"
  info "Checksum verified"

  # --- extract --------------------------------------------------------------
  # -o: the files belong to whoever installs, not to the user id stored in the archive.
  tar -xzof "$tmp/$asset" -C "$tmp"
  [ -f "$tmp/$BINARY" ] || err "archive did not contain '$BINARY'."

  # --- choose install directory ---------------------------------------------
  if [ -z "$INSTALL_DIR" ]; then
    if [ -d /usr/local/bin ] && [ -w /usr/local/bin ]; then
      INSTALL_DIR="/usr/local/bin"
    elif [ "$(id -u)" = "0" ]; then
      INSTALL_DIR="/usr/local/bin"
    else
      INSTALL_DIR="$HOME/.local/bin"
    fi
  fi
  mkdir -p "$INSTALL_DIR" 2>/dev/null || true

  # --- install --------------------------------------------------------------
  dest="$INSTALL_DIR/$BINARY"
  [ ! -d "$dest" ] || err "$dest is a directory. Remove it, or set MCC_INSTALL_DIR to another place."

  # Copy the new binary next to the old one, then swap it in with one rename.
  # So nobody ever starts a half-written mcc, and a failed copy leaves the old one.
  staged="$INSTALL_DIR/.$BINARY.new.$$"
  stage() { as_installer cp "$tmp/$BINARY" "$staged" && as_installer chmod 755 "$staged"; }
  if ! stage 2>/dev/null; then
    command -v sudo >/dev/null 2>&1 ||
      err "cannot write to $INSTALL_DIR. Re-run with MCC_INSTALL_DIR set to a writable path."
    info "Writing to $INSTALL_DIR requires elevated permissions"
    elevate="yes"
    as_installer mkdir -p "$INSTALL_DIR"
    stage
  fi

  # A build that cannot start on this machine must not replace one that can.
  "$staged" --version >/dev/null 2>&1 ||
    err "the new mcc does not start on this machine. Nothing was changed."

  swap_in() { as_installer mv -f "$staged" "$dest"; }
  if ! swap_in 2>/dev/null; then
    # The old binary can belong to somebody else, in a dir where only the owner may replace a file.
    [ -z "$elevate" ] && command -v sudo >/dev/null 2>&1 || err "cannot replace $dest."
    info "Replacing $dest requires elevated permissions"
    elevate="yes"
    swap_in
  fi
  staged=""

  info "Installed $BINARY to $dest"

  # --- PATH hint ------------------------------------------------------------
  case ":$PATH:" in
    *":$INSTALL_DIR:"*) ;;
    *)
      printf '\n'
      info "$INSTALL_DIR is not on your PATH. Add this to your shell profile:"
      printf '    export PATH="%s:$PATH"\n' "$INSTALL_DIR"
      ;;
  esac

  "$dest" --version 2>/dev/null || true
}

main "$@"
