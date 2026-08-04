#!/usr/bin/env bash
#
# Set up agent-sandbox for the current user. No root required.
#
#   ./install.sh                        # launcher + all default tools
#   ./install.sh --no-tools             # launcher only
#   ./install.sh --tools uv,gh          # launcher + a chosen subset
#   ./install.sh --tools micromamba,gh  # a different package manager
#
# Known tools:   uv, gh, claude, opencode, micromamba
# Installed by default: uv, gh, claude, opencode
#
# uv and micromamba are the two package managers on offer; pick either, both,
# or neither. Neither is privileged by the launcher. To use a package manager
# already installed on the host instead, mount it via mounts.conf -- see
# examples/config.
#
# Everything lands under ~/.local/bin (launcher) and ~/agent-sandbox (sandbox
# root). Nothing is written outside your home directory. Re-running is safe.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX_ROOT="${AGENT_SANDBOX_ROOT:-$HOME/agent-sandbox}"
BINDIR="${AGENT_SANDBOX_BINDIR:-$HOME/.local/bin}"
TOOLS_DEFAULT="uv,gh,claude,opencode"
TOOLS="$TOOLS_DEFAULT"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-tools) TOOLS=""; shift ;;
    --tools)    TOOLS="${2:?--tools needs a comma-separated list}"; shift 2 ;;
    -h|--help)  sed -n '3,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)          echo "install.sh: unknown option $1" >&2; exit 1 ;;
  esac
done

say()  { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m warn\033[0m %s\n' "$*"; }

have() { command -v "$1" >/dev/null 2>&1; }
want() { [[ ",$TOOLS," == *",$1,"* ]]; }

# ------------------------------------------------------------------ preflight
have bwrap || {
  echo "bubblewrap (bwrap) is not installed. It is the one thing this needs" >&2
  echo "that you may not already have:" >&2
  echo "  Debian/Ubuntu: sudo apt install bubblewrap" >&2
  echo "  Fedora/RHEL:   sudo dnf install bubblewrap" >&2
  echo "  Arch:          sudo pacman -S bubblewrap" >&2
  echo "It is often present already -- check before asking an admin." >&2
  exit 1
}

unshare -Ur true 2>/dev/null || {
  echo "Unprivileged user namespaces are disabled on this host." >&2
  echo "agent-sandbox cannot work without them. Run bin/agent-sandbox-doctor" >&2
  echo "for the specific settings an admin would need to change." >&2
  exit 1
}

# -------------------------------------------------------------------- layout
say "Creating $SANDBOX_ROOT"
mkdir -p "$SANDBOX_ROOT"/{tools/bin,home}
chmod 700 "$SANDBOX_ROOT"

[[ -f "$SANDBOX_ROOT/mounts.conf" ]] || cp "$REPO/examples/mounts.conf" "$SANDBOX_ROOT/mounts.conf"
[[ -f "$SANDBOX_ROOT/config" ]]      || cp "$REPO/examples/config"      "$SANDBOX_ROOT/config"

# Give the sandbox your git identity without exposing the rest of your home.
if [[ -f "$HOME/.gitconfig" && ! -f "$SANDBOX_ROOT/home/.gitconfig" ]]; then
  cp "$HOME/.gitconfig" "$SANDBOX_ROOT/home/.gitconfig"
  say "Copied your git identity into the sandbox home"
fi

if [[ ! -f "$SANDBOX_ROOT/home/.bashrc" ]]; then
  cat > "$SANDBOX_ROOT/home/.bashrc" <<'EOF'
# Sandbox shell init. Keep the prompt marker so you always know where you are.
[ -f ~/.env ] && set -a && . ~/.env && set +a
export PS1='[sandbox] \w\$ '

# Guarded so this is a no-op unless you chose micromamba at install time, and
# so it still fires if you add it later. Needed for `micromamba activate`.
command -v micromamba >/dev/null 2>&1 && eval "$(micromamba shell hook -s bash)"
EOF
fi
touch "$SANDBOX_ROOT/home/.env"; chmod 600 "$SANDBOX_ROOT/home/.env"

say "Installing launcher to $BINDIR"
mkdir -p "$BINDIR"
install -m 755 "$REPO/bin/agent-sandbox"        "$BINDIR/agent-sandbox"
install -m 755 "$REPO/bin/agent-sandbox-doctor" "$BINDIR/agent-sandbox-doctor"

# --------------------------------------------------------------------- tools
TB="$SANDBOX_ROOT/tools/bin"
SBHOME="$SANDBOX_ROOT/home"

case "$(uname -m)" in
  x86_64)  GH_ARCH=amd64; MM_ARCH=linux-64      ;;
  aarch64) GH_ARCH=arm64; MM_ARCH=linux-aarch64 ;;
  ppc64le) GH_ARCH="";    MM_ARCH=linux-ppc64le ;;
  *)       GH_ARCH="";    MM_ARCH=""            ;;
esac

if want uv; then
  say "Installing uv"
  curl -LsSf https://astral.sh/uv/install.sh \
    | env UV_INSTALL_DIR="$TB" INSTALLER_NO_MODIFY_PATH=1 sh >/dev/null
fi

if want micromamba; then
  if [[ -z "$MM_ARCH" ]]; then
    warn "micromamba: no prebuilt binary for $(uname -m), skipping"
  else
    say "Installing micromamba"
    TMP="$(mktemp -d)"
    # Single static binary, no root, no base environment. Its root prefix
    # defaults to ~/micromamba, which lands in the writable sandbox HOME --
    # so unlike a mounted host conda, `micromamba create` works inside.
    curl -sSL "https://micro.mamba.pm/api/micromamba/${MM_ARCH}/latest" \
      | tar -xj -C "$TMP" bin/micromamba
    install -m 755 "$TMP/bin/micromamba" "$TB/micromamba"
    rm -rf "$TMP"
  fi
fi

if want gh; then
  if [[ -z "$GH_ARCH" ]]; then
    warn "gh: no prebuilt binary for $(uname -m), skipping"
  else
    say "Installing gh"
    GH_VER="$(curl -sSL https://api.github.com/repos/cli/cli/releases/latest \
              | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1)"
    TMP="$(mktemp -d)"
    curl -sSL -o "$TMP/gh.tgz" \
      "https://github.com/cli/cli/releases/download/v${GH_VER}/gh_${GH_VER}_linux_${GH_ARCH}.tar.gz"
    tar xzf "$TMP/gh.tgz" -C "$TMP"
    install -m 755 "$TMP/gh_${GH_VER}_linux_${GH_ARCH}/bin/gh" "$TB/gh"
    rm -rf "$TMP"
  fi
fi

# claude and opencode self-update, so they go in the sandbox HOME (writable)
# rather than tools/ (mounted read-only).
if want claude; then
  say "Installing claude into the sandbox home"
  curl -fsSL https://claude.ai/install.sh -o "$SANDBOX_ROOT/.claude-install.sh"
  env HOME="$SBHOME" bash "$SANDBOX_ROOT/.claude-install.sh" stable >/dev/null
  rm -f "$SANDBOX_ROOT/.claude-install.sh"
fi

if want opencode; then
  say "Installing opencode into the sandbox home"
  curl -fsSL https://opencode.ai/install -o "$SANDBOX_ROOT/.opencode-install.sh"
  env HOME="$SBHOME" bash "$SANDBOX_ROOT/.opencode-install.sh" --no-modify-path >/dev/null
  rm -f "$SANDBOX_ROOT/.opencode-install.sh"
fi

# ---------------------------------------------------------------------- done
echo
say "Done."
case ":$PATH:" in
  *":$BINDIR:"*) ;;
  *) echo "    $BINDIR is not on your PATH. Add it:"
     echo "      echo 'export PATH=\"$BINDIR:\$PATH\"' >> ~/.bashrc && . ~/.bashrc" ;;
esac
cat <<EOF

    Verify:   agent-sandbox-doctor
    Use:      agent-sandbox ~/code/some-project
    Mounts:   $SANDBOX_ROOT/mounts.conf
    Secrets:  $SANDBOX_ROOT/home/.env   (mode 600)
EOF
