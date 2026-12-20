#!/usr/bin/env bash
# ============================================================================
# claudebox converge - idempotent in-box setup.
#
# Runs INSIDE the box (a VM; older boxes are LXCs) as root. Invoked once at deploy time by install.sh, and
# again on every nightly claudebox-update. Re-running is safe: it refreshes
# MANAGED config (settings, systemd unit, skills, update tooling) and installs
# anything missing, while never touching USER STATE:
#   - /root/.claude/.credentials.json      (Claude login)
#   - files under /project                 (your work, incl. an edited CLAUDE.md)
#
# Deliberately NOT 'set -e': one step failing must not abort the rest (a browser
# download or a plugin install must never take down Docker/SSH/cron).
# ============================================================================
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
# Run via sudo, or on an older LXC box via the host's `pct exec`, the SUDO_*
# variables leak in. Tools here (notably Claude Code's installer) then think they
# were run via sudo by a non-root user. We are root on purpose, so drop them.
# HOME too: a systemd-run unit (the installer's bootstrap) has none set.
export HOME="${HOME:-/root}"
unset SUDO_USER SUDO_UID SUDO_GID SUDO_COMMAND
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPLATES="$REPO_DIR/templates"
BINDIR="$REPO_DIR/bin"
NPM_QUIET=(--no-fund --no-audit --loglevel=error)

log()  { echo ">>> $*"; }
# Every apt call goes through here. Unattended runs must never stop at a
# question: wait up to 5 minutes for another apt/dpkg to finish instead of
# failing on its lock, and on a package upgrade keep any config file that was
# changed on this box (dpkg would otherwise ask, and fail with no terminal).
apt_get() {
  apt-get -o DPkg::Lock::Timeout=300 \
          -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}
warn() { echo "    [WARN] $*"; }

log "claudebox converge starting (repo: $REPO_DIR)"

# ── One-time migration from claudelxc (the project this was forked from) ────
# A box adopted from serversathome/claudelxc still has that project's cron job,
# which would keep pulling and running ITS code as root every night. Carry the
# user state over (Claude token, timezone choice), then remove every trace.
mkdir -p /etc/claudebox
if [ -d /etc/claudelxc ] || [ -e /etc/cron.d/claudelxc ] || [ -d /opt/claudelxc ]; then
  log "Migrating from claudelxc"
  rm -f /etc/cron.d/claudelxc /etc/logrotate.d/claudelxc \
        /usr/local/bin/claudelxc-update /usr/local/bin/claudelxc-doctor \
        /etc/ssh/sshd_config.d/00-claudelxc.conf
  for f in claude-token.env timezone-set; do
    [ -e "/etc/claudelxc/$f" ] && [ ! -e "/etc/claudebox/$f" ] && mv "/etc/claudelxc/$f" "/etc/claudebox/$f"
  done
  rm -rf /etc/claudelxc
  [ "$REPO_DIR" != /opt/claudelxc ] && rm -rf /opt/claudelxc
  sed -i '/# >>> claudelxc managed >>>/,/# <<< claudelxc managed <<</d' /root/.bashrc 2>/dev/null || true
fi

# ── Timezone ────────────────────────────────────────────────────────────────
# Set once, at the first converge, then left alone: a box whose owner changes
# the timezone (timedatectl set-timezone ...) keeps it across nightly runs.
mkdir -p /etc/claudebox
if [ ! -f /etc/claudebox/timezone-set ]; then
  log "Timezone -> America/New_York (first run only)"
  ln -sf /usr/share/zoneinfo/America/New_York /etc/localtime
  echo "America/New_York" > /etc/timezone
  dpkg-reconfigure -f noninteractive tzdata >/dev/null 2>&1 || true
  touch /etc/claudebox/timezone-set
fi

# ── Locale ──────────────────────────────────────────────────────────────────
if ! grep -qi 'en_US.utf8' <<<"$(locale -a 2>/dev/null)"; then
  log "Generating en_US.UTF-8 locale"
  apt_get update -qq
  apt_get install -y -qq locales
  sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen
  locale-gen en_US.UTF-8 >/dev/null 2>&1
  update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
fi

# ── OS packages: upgrade everything, then ensure the desired set is present ──
# apt upgrade runs on every converge (install AND nightly), so a box is fully
# patched from first boot. apt-get install is a no-op for packages already there.
log "Upgrading OS packages (apt update + upgrade)"
apt_get update -qq
apt_get upgrade -y -qq || warn "apt upgrade reported errors"
log "Ensuring base packages"
apt_get install -y -qq \
  git curl wget unzip zip \
  ca-certificates gnupg lsb-release software-properties-common \
  bash-completion locales \
  htop nano vim tmux screen \
  jq yq tree \
  net-tools iproute2 iputils-ping bind9-dnsutils \
  openssh-server \
  cron logrotate \
  build-essential make cmake pkg-config autoconf automake libtool \
  python3 python3-pip python3-venv python3-dev \
  libssl-dev libffi-dev libsqlite3-dev zlib1g-dev \
  libreadline-dev libbz2-dev libncurses-dev liblzma-dev libxml2-dev libxslt1-dev \
  ripgrep fd-find fzf bat \
  rsync sqlite3 \
  postgresql-client redis-tools \
  || warn "some base packages failed to install"

# ── QEMU guest agent (VMs): how the installer and Proxmox talk to the box ───
if systemd-detect-virt --vm --quiet 2>/dev/null; then
  dpkg -s qemu-guest-agent >/dev/null 2>&1 || apt_get install -y -qq qemu-guest-agent || warn "qemu-guest-agent install failed"
  systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true
fi

# ── Daily security patches, independent of claudebox-update ─────────────────
# The nightly update also upgrades everything, but if it breaks (or is turned
# off), Ubuntu's own security updates must still land.
apt_get install -y -qq unattended-upgrades || warn "unattended-upgrades install failed"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'APT'
// Managed by claudebox.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT

# ── Node.js (latest LTS) ────────────────────────────────────────────────────
# Node 22+ (current LTS); an older node already on the box (pulled in as a
# dependency, or from a previous release's apt repo) has to be replaced, not
# just left alone — `command -v node` alone would silently accept Node 18.
NODE_MAJOR=0
command -v node >/dev/null 2>&1 && \
  NODE_MAJOR=$(node --version 2>/dev/null | sed -n 's/^v\([0-9]\+\).*/\1/p')
NODE_MAJOR=${NODE_MAJOR:-0}
if [ "$NODE_MAJOR" -lt 22 ]; then
  log "Installing Node.js (latest LTS via NodeSource; found major '${NODE_MAJOR}')"
  curl -fsSL https://deb.nodesource.com/setup_lts.x | bash - \
    && apt_get install -y -qq nodejs \
    || warn "Node.js install failed"
  npm install -g "${NPM_QUIET[@]}" npm@latest || warn "npm self-update failed"
fi
if command -v node >/dev/null 2>&1; then
  echo "    Node.js $(node --version 2>/dev/null) / npm $(npm --version 2>/dev/null)"
  # npm 12+ blocks dependencies' install scripts by default. Keep it that way:
  # drop the switch older releases set to allow every package's scripts, and
  # the CloudCLI allowlist that replaced it (no native modules are needed now).
  npm config delete dangerously-allow-all-scripts 2>/dev/null || true
  npm config delete allow-scripts --location=user 2>/dev/null || true
  # Global dev tools — install only if absent (claudebox-update keeps them current).
  command -v prettier >/dev/null 2>&1 || \
    npm install -g "${NPM_QUIET[@]}" typescript ts-node eslint prettier || warn "global npm tools failed"
fi

# ── Go (latest) ─────────────────────────────────────────────────────────────
# Installed when missing and replaced when go.dev has a newer release, so the
# nightly run keeps it current. The tarball is only unpacked once its SHA-256
# matches the one go.dev publishes; on any failure the existing Go stays.
GO_HAVE=$(/usr/local/go/bin/go version 2>/dev/null | awk '{print $3}')
GO_VERSION=$(curl -fsSL "https://go.dev/VERSION?m=text" 2>/dev/null | head -n1)
if [ -z "${GO_VERSION:-}" ]; then
  [ -n "$GO_HAVE" ] || warn "Go install failed (could not reach go.dev)"
elif [ "$GO_HAVE" != "$GO_VERSION" ]; then
  log "Installing Go $GO_VERSION (found: ${GO_HAVE:-none})"
  # Go's tarballs are per-architecture; the host arch decides (amd64 or arm64).
  GO_FILE="${GO_VERSION}.linux-$(dpkg --print-architecture 2>/dev/null || echo amd64).tar.gz"
  GO_TMP="$(mktemp -d)"
  GO_SHA=$(curl -fsSL "https://go.dev/dl/?mode=json" 2>/dev/null | python3 -c '
import json, sys
print(next((f["sha256"] for r in json.load(sys.stdin) for f in r["files"] if f["filename"] == sys.argv[1]), ""))
' "$GO_FILE" 2>/dev/null)
  if [ -n "$GO_SHA" ] \
     && curl -fsSL "https://go.dev/dl/$GO_FILE" -o "$GO_TMP/go.tar.gz" \
     && echo "$GO_SHA  $GO_TMP/go.tar.gz" | sha256sum -c --status -; then
    rm -rf /usr/local/go && tar -C /usr/local -xzf "$GO_TMP/go.tar.gz"
    echo 'export PATH=$PATH:/usr/local/go/bin' > /etc/profile.d/go.sh
    echo "    Go $(/usr/local/go/bin/go version 2>/dev/null | awk '{print $3}')"
  else
    warn "Go $GO_VERSION download or checksum failed; keeping ${GO_HAVE:-no Go}"
  fi
  rm -rf "$GO_TMP"
fi

# ── Rust (via rustup) ───────────────────────────────────────────────────────
if ! command -v rustc >/dev/null 2>&1 && [ ! -x "$HOME/.cargo/bin/rustc" ]; then
  log "Installing Rust (rustup)"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y \
    || warn "Rust install failed"
fi

# ── Docker + Compose ────────────────────────────────────────────────────────
if ! command -v docker >/dev/null 2>&1; then
  log "Installing Docker"
  curl -fsSL https://get.docker.com | sh || warn "Docker install failed"
fi
if command -v docker >/dev/null 2>&1; then
  systemctl enable docker >/dev/null 2>&1 || true
  systemctl is-active --quiet docker || systemctl start docker || true
  dpkg -s docker-compose-plugin >/dev/null 2>&1 || apt_get install -y -qq docker-compose-plugin 2>/dev/null || true
fi

# ── Claude Code (native installer) ──────────────────────────────────────────
if ! command -v claude >/dev/null 2>&1 && [ ! -x "$HOME/.local/bin/claude" ]; then
  log "Installing Claude Code"
  # This box runs Claude as root by design (/root/.claude). The installer stops
  # when it looks like it was run via sudo; the SUDO_* unset above prevents that,
  # and this opt-in is a belt-and-braces guard (issue #8).
  curl -fsSL https://claude.ai/install.sh | CLAUDE_INSTALL_ALLOW_SUDO=1 bash || warn "Claude Code install failed"
fi
# Keep /usr/local/bin/claude pointing at the installed binary (idempotent).
if [ -x "$HOME/.local/bin/claude" ]; then
  ln -sf "$HOME/.local/bin/claude" /usr/local/bin/claude 2>/dev/null || true
elif [ -x "$HOME/.claude/bin/claude" ]; then
  ln -sf "$HOME/.claude/bin/claude" /usr/local/bin/claude 2>/dev/null || true
fi
CLAUDE_BIN="$(command -v claude || echo /usr/local/bin/claude)"
echo "    Claude Code: $("$CLAUDE_BIN" --version 2>/dev/null || echo 'version unknown')"

# ── Claude settings (managed keys enforced; user additions preserved) ───────
# Merge, don't clobber. The repo enforces the keys it owns (auto mode, the deny
# floor, required env, the curated plugins, thinking) while preserving anything
# the user added via the UI — their own enabled plugins, custom permission rules,
# a statusLine, hooks, etc. A wholesale overwrite would silently disable a user's
# own plugins on every nightly run (settings.json is where plugin-enabled state
# lives). merge-settings.py tolerates a missing/empty/corrupt file by falling
# back to the template, so a fresh box still gets the full managed config.
# settings.retired.json lists managed keys/rules earlier releases wrote that are
# now wrong or obsolete; they are stripped first, so a removal in the template
# actually reaches deployed boxes (a pure additive merge never would).
log "Merging managed Claude settings (preserving user additions)"
mkdir -p /root/.claude
if ! python3 "$REPO_DIR/guest/merge-settings.py" "$TEMPLATES/settings.json" /root/.claude/settings.json "$TEMPLATES/settings.retired.json"; then
  warn "settings merge failed; falling back to the managed template"
  install -m 0644 "$TEMPLATES/settings.json" /root/.claude/settings.json
fi
chmod 0644 /root/.claude/settings.json

# ── Plugin marketplaces + plugins (idempotent; non-fatal) ───────────────────
# All curated plugins come from Anthropic's first-party marketplace
# (claude-plugins-official); superpowers from its own. We deliberately do NOT add
# the anthropics/claude-code "demo" marketplace anymore — its example plugins
# shadow the official ones with the same names, and everything we want lives in
# the official one. Older boxes that installed the demo copies get cleaned below.
log "Ensuring plugin marketplaces + plugins"
"$CLAUDE_BIN" plugin marketplace add anthropics/claude-plugins-official >/dev/null 2>&1 || true
"$CLAUDE_BIN" plugin marketplace add obra/superpowers-marketplace       >/dev/null 2>&1 || true
# Refresh the official index BEFORE installing: a freshly-added marketplace can
# have a stale/empty plugin list, which silently makes name@official installs
# fall through (how older boxes ended up with the demo-marketplace copies).
"$CLAUDE_BIN" plugin marketplace update claude-plugins-official >/dev/null 2>&1 || true

# `plugin list --json` gives one object per install with a stable `id`
# ("name@marketplace"); fall back to the human-readable listing on a Claude Code
# too old for --json. Either way, a bare grep of a name would also match e.g.
# "code-review-extras", so match the full "name@marketplace" id.
installed_plugins="$("$CLAUDE_BIN" plugin list --json 2>/dev/null \
  | python3 -c 'import json,sys; print("\n".join(p.get("id","") for p in json.load(sys.stdin)))' 2>/dev/null \
  || "$CLAUDE_BIN" plugin list 2>/dev/null || true)"
install_plugin() {  # install_plugin <name> <marketplace>
  local ref="$1@$2"
  grep -qxF "$ref" <<<"$installed_plugins" || grep -qF " $ref" <<<"$installed_plugins" \
    && { echo "    $ref already installed"; return 0; }
  # --yes: a plugin with a marketplace-declared install command would otherwise
  # wait on a y/n prompt that a cron run can never answer. No-op for
  # the plugins below, which all install from git.
  if "$CLAUDE_BIN" plugin install "$ref" --yes 2>/dev/null; then
    echo "    installed $ref"
  else
    warn "could not install plugin: $ref"
  fi
}
# Curated plugins + LSP language-server plugins (real-time diagnostics/nav for
# the toolchains this box already ships). All from the official marketplace.
# One *-lsp plugin per toolchain in the base image (Node/TS, Python, Go, Rust,
# and C/C++ via build-essential). The other official LSP plugins (jdtls, ruby,
# php, csharp, swift, kotlin, lua) are deliberately skipped: no toolchain here.
# modern-web-guidance fetches its guides via `npx modern-web-guidance@latest` at
# query time, so it needs outbound npm; it degrades to nothing useful offline.
for p in code-review commit-commands frontend-design security-guidance context7 \
         claude-security modern-web-guidance \
         typescript-lsp pyright-lsp gopls-lsp rust-analyzer-lsp clangd-lsp; do
  install_plugin "$p" claude-plugins-official
done
# superpowers now also ships in the official marketplace, but pinned to a SHA that
# lags upstream — keep installing from Jesse Vincent's own marketplace so the box
# tracks current releases. (Both refs coexist fine; we only ever install this one.)
# elements-of-style lives only here; it is pure markdown, no hooks or MCP server.
for p in superpowers elements-of-style; do
  install_plugin "$p" superpowers-marketplace
done

# One-time cleanup: shed the old anthropics/claude-code "demo" marketplace and any
# duplicate plugin copies installed from it (older boxes), so the skills menu
# doesn't show two of each. Uninstalling also drops their enabledPlugins entries.
# Idempotent no-op once a box is clean.
for p in code-review commit-commands frontend-design security-guidance; do
  if grep -qF "${p}@claude-code-plugins" <<<"$installed_plugins"; then
    "$CLAUDE_BIN" plugin uninstall "${p}@claude-code-plugins" >/dev/null 2>&1 \
      && echo "    removed legacy ${p}@claude-code-plugins" || true
  fi
done
"$CLAUDE_BIN" plugin marketplace remove claude-code-plugins >/dev/null 2>&1 || true

# ── Language servers for the *-lsp plugins ──────────────────────────────────
# The LSP plugins are thin: they shell out to these binaries via PATH and do NOT
# install them. Put each on the npm global bin, /usr/local/bin, or /usr/bin (apt)
# — all on the claude-remote-control.service PATH — so Remote Control sessions find them too.
# Guarded so nightly runs don't reinstall.
log "Ensuring language servers for the LSP plugins"
command -v typescript-language-server >/dev/null 2>&1 || \
  npm install -g "${NPM_QUIET[@]}" typescript-language-server typescript || warn "typescript-language-server install failed"
command -v pyright-langserver >/dev/null 2>&1 || \
  npm install -g "${NPM_QUIET[@]}" pyright || warn "pyright install failed"
command -v clangd >/dev/null 2>&1 || \
  apt_get install -y -qq clangd || warn "clangd install failed"
if [ ! -x /usr/local/bin/gopls ] && [ -x /usr/local/go/bin/go ]; then
  GOBIN=/usr/local/bin /usr/local/go/bin/go install golang.org/x/tools/gopls@latest || warn "gopls install failed"
fi
if ! command -v rust-analyzer >/dev/null 2>&1 && [ -x "$HOME/.cargo/bin/rustup" ]; then
  "$HOME/.cargo/bin/rustup" component add rust-analyzer >/dev/null 2>&1 \
    && ln -sf "$("$HOME/.cargo/bin/rustup" which rust-analyzer 2>/dev/null)" /usr/local/bin/rust-analyzer \
    || warn "rust-analyzer install failed"
fi

# ── webapp-testing skill (MANAGED — refreshed every converge) ───────────────
log "Installing/refreshing webapp-testing skill"
# A fresh temp dir each run (a leftover from an interrupted run must not block
# the clone), and the installed copy is only replaced once the new one is
# really there — a failed fetch never deletes a working skill.
SKILLS_TMP="$(mktemp -d)"
if git clone --depth 1 --filter=blob:none --sparse https://github.com/anthropics/skills.git "$SKILLS_TMP/skills" 2>/dev/null \
   && git -C "$SKILLS_TMP/skills" sparse-checkout set skills/webapp-testing >/dev/null 2>&1 \
   && [ -f "$SKILLS_TMP/skills/skills/webapp-testing/SKILL.md" ]; then
  mkdir -p /root/.claude/skills
  rm -rf /root/.claude/skills/webapp-testing
  cp -R "$SKILLS_TMP/skills/skills/webapp-testing" /root/.claude/skills/webapp-testing
else
  warn "could not fetch webapp-testing skill (offline?); leaving existing copy"
fi
rm -rf "$SKILLS_TMP"

# ── Playwright (Python, for the webapp-testing skill) ────────────────────────
# Playwright supports Ubuntu 26.04 natively since 1.61 (microsoft/playwright#40117
# is closed), so the old PLAYWRIGHT_HOST_PLATFORM_OVERRIDE=ubuntu24.04-x64 hack
# is gone. Scrub it from /etc/environment on boxes that got it from an earlier
# release, so new installs pull the real 26.04 browser builds. Guard the Chromium
# download so we don't re-pull ~600MB every nightly run — install it only when
# the cache has no chromium build.
unset PLAYWRIGHT_HOST_PLATFORM_OVERRIDE
[ -f /etc/environment ] && sed -i '/^PLAYWRIGHT_HOST_PLATFORM_OVERRIDE=/d' /etc/environment

if ! python3 -m pip show playwright >/dev/null 2>&1; then
  log "Installing Python Playwright (webapp-testing skill)"
  python3 -m pip install --break-system-packages -q playwright \
    || warn "pip install playwright failed"
fi
if ! ls -d /root/.cache/ms-playwright/chromium-* >/dev/null 2>&1; then
  log "Downloading Chromium"
  python3 -m playwright install --with-deps chromium \
    || python3 -m playwright install chromium \
    || warn "Chromium download failed (retry later)"
fi

# ── /project + seed CLAUDE.md (USER-EDITABLE — written only if absent) ───────
mkdir -p /project
if [ ! -f /project/CLAUDE.md ]; then
  log "Seeding /project/CLAUDE.md"
  install -m 0644 "$TEMPLATES/project-CLAUDE.md" /project/CLAUDE.md
else
  echo "    /project/CLAUDE.md exists — left as-is"
fi

# ── SSH (idempotent) ────────────────────────────────────────────────────────
# Ubuntu's sshd_config Includes /etc/ssh/sshd_config.d/*.conf from the TOP of the
# file and the FIRST value of a keyword wins, so a drop-in (cloud-init ships one
# with PasswordAuthentication no) silently outranks any edit to the main file.
# Own a drop-in that sorts first instead, and keep the main-file edit for images
# that predate the Include.
# Key-only: passwords are never accepted over SSH, for root or anyone else. The
# root password still works on the Proxmox console, which is the way back in if
# no key is installed.
log "Configuring sshd (key-only, no passwords)"
sed -i "s/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/" /etc/ssh/sshd_config
sed -i "s/^#*PasswordAuthentication.*/PasswordAuthentication no/" /etc/ssh/sshd_config
sed -i "s/^#*KbdInteractiveAuthentication.*/KbdInteractiveAuthentication no/" /etc/ssh/sshd_config
if grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config; then
  mkdir -p /etc/ssh/sshd_config.d
  cat > /etc/ssh/sshd_config.d/00-claudebox.conf <<'SSHD'
# Managed by claudebox. Sorts before any other drop-in, and sshd keeps the first
# value it sees, so these win over cloud-init's defaults.
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
MaxAuthTries 3
SSHD
  chmod 0644 /etc/ssh/sshd_config.d/00-claudebox.conf
fi
# Never restart into a config sshd rejects — that locks the box out of SSH.
if sshd -t 2>/dev/null || /usr/sbin/sshd -t 2>/dev/null; then
  systemctl enable ssh >/dev/null 2>&1 || true
  systemctl restart ssh || warn "ssh restart failed (check 'journalctl -u ssh')"
else
  warn "sshd config test failed; leaving the running sshd untouched"
fi
if [ ! -s /root/.ssh/authorized_keys ]; then
  warn "no SSH key in /root/.ssh/authorized_keys: SSH logins are impossible until you add one (use the Proxmox console)"
fi

# ── Shell environment (MANAGED BLOCK — replaced, never duplicated) ──────────
log "Applying managed .bashrc block"
BEGIN="# >>> claudebox managed >>>"
END="# <<< claudebox managed <<<"
touch /root/.bashrc
# Strip any prior managed block (and the legacy un-marked block from agentic.sh).
sed -i "/$BEGIN/,/$END/d" /root/.bashrc
sed -i '/# ── Claude Code Container ──/,/^cd \/project 2>\/dev\/null/d' /root/.bashrc
{
echo "$BEGIN"
cat <<'BASHRC'
export EDITOR=nano
export LANG=en_US.UTF-8
export PATH="$HOME/.local/bin:$HOME/.claude/bin:$HOME/.cargo/bin:/usr/local/go/bin:$PATH"
alias ll="ls -lah --color=auto"
alias cls="clear"
alias ..="cd .."
alias ...="cd ../.."
alias gs="git status"
alias gl="git log --oneline -20"
alias dc="docker compose"
alias dps="docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'"
# Serial console (the VM's console in Proxmox): getty says TERM=vt220 and the
# kernel can't know the window size, so lines wrap at 80 columns and colour is
# off. The Proxmox console is xterm.js: ask the terminal its size instead.
# Run `fixsize` after resizing the console window.
fixsize() {
  local IFS='[;' esc rows cols
  printf '\0337\033[999;999H\033[6n\0338' > /dev/tty
  read -rs -d R -t 1 esc rows cols < /dev/tty || return 0
  [[ "$rows" =~ ^[0-9]+$ && "$cols" =~ ^[0-9]+$ ]] && stty rows "$rows" cols "$cols"
}
# systemd (/etc/profile.d/80-systemd-osc-context.sh) tags every prompt and
# command with OSC 3008 escape sequences. Terminals that don't know them, like
# the Proxmox console, print them as text (";type=shell;machineid=...;cwd=...").
# Drop its two hooks on console logins; SSH sessions keep them.
nosystemdosc() {
  local c keep=()
  if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
    for c in "${PROMPT_COMMAND[@]}"; do
      [[ "$c" == __systemd_osc_context_precmdline ]] || keep+=("$c")
    done
    PROMPT_COMMAND=("${keep[@]}")
  fi
  PS0=${PS0//'$(__systemd_osc_context_ps0)'/}
  unset systemd_osc_context_cmd_id
}
case "$(tty 2>/dev/null)" in
  /dev/ttyS*) export TERM=xterm-256color; nosystemdosc; fixsize ;;
  /dev/tty[0-9]*) nosystemdosc ;;
esac
# A clear prompt: red user@host for root, blue working directory.
PS1='\[\033[1;31m\]\u@\h\[\033[0m\]:\[\033[1;34m\]\w\[\033[0m\]\$ '
cd /project 2>/dev/null || true
BASHRC
echo "$END"
} >> /root/.bashrc

# Keep kernel messages off the console (where they land on top of the
# prompt): errors and worse only. Everything still goes to the journal.
cat > /etc/sysctl.d/90-claudebox-console.conf <<'SYSCTL'
# Managed by claudebox.
kernel.printk = 3 4 1 3
SYSCTL
sysctl -q -p /etc/sysctl.d/90-claudebox-console.conf 2>/dev/null || true

# ── Git defaults (idempotent) ───────────────────────────────────────────────
git config --global init.defaultBranch main
git config --global core.editor nano
git config --global pull.rebase false

# ── No web UI: remove CloudCLI from boxes that had it ───────────────────────
# Access is Remote Control (Claude app) plus key-only SSH. CloudCLI was a web
# app with a root terminal, reinstalled from npm @latest every night with
# install scripts allowed; boxes from earlier releases have it, so take it off.
# Its login database (/root/.cloudcli) is user state and is left in place.
if [ -e /etc/systemd/system/cloudcli.service ] || command -v cloudcli >/dev/null 2>&1; then
  log "Removing the CloudCLI web UI (replaced by Remote Control + SSH)"
  systemctl disable --now cloudcli >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/cloudcli.service
  systemctl daemon-reload
  npm uninstall -g "${NPM_QUIET[@]}" @cloudcli-ai/cloudcli >/dev/null 2>&1 || warn "could not uninstall CloudCLI"
fi

# ── Tailscale: remote SSH without opening a port ────────────────────────────
# Joins the box to your tailnet so `ssh root@<hostname>` works from anywhere,
# with the same key-only sshd as on the LAN. Deliberately NOT Tailscale SSH
# (`--ssh`): that would let a tailnet identity stand in for the SSH key.
# Nothing is published with `tailscale serve`/`funnel`. Installed from
# Tailscale's signed apt repo (no curl | sh).
if ! command -v tailscale >/dev/null 2>&1; then
  log "Installing Tailscale (signed apt repo)"
  TS_CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
  if [ -n "$TS_CODENAME" ] \
     && curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${TS_CODENAME}.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg \
     && curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${TS_CODENAME}.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list; then
    apt_get update -qq && apt_get install -y -qq tailscale || warn "Tailscale install failed"
  else
    rm -f /etc/apt/sources.list.d/tailscale.list
    warn "Tailscale has no apt repo for '${TS_CODENAME:-unknown}' (yet); SSH works on the LAN only"
  fi
fi
if command -v tailscale >/dev/null 2>&1; then
  systemctl enable --now tailscaled >/dev/null 2>&1 || true
  ts_running() { tailscale status --json 2>/dev/null | python3 -c 'import json,sys; sys.exit(json.load(sys.stdin).get("BackendState") != "Running")' 2>/dev/null; }
  # A one-time auth key dropped by the installer joins the tailnet unattended,
  # then is destroyed. Without one: run `tailscale up` once yourself.
  TS_KEY=/etc/claudebox/tailscale-authkey
  if ! ts_running && [ -s "$TS_KEY" ]; then
    log "Joining the tailnet with the provided auth key"
    tailscale up --auth-key="file:$TS_KEY" --hostname="$(hostname)" || warn "tailscale up failed"
  fi
  [ -e "$TS_KEY" ] && { shred -u "$TS_KEY" 2>/dev/null || rm -f "$TS_KEY"; }
  ts_running || warn "Tailscale is not logged in: run 'tailscale up' once for remote SSH"
fi

# ── Remote Control (MANAGED, opt-in) ────────────────────────────────────────
# Keeps a Remote Control session, named after the host, open in the Claude app
# across reboots: anyone signed in to your Claude account can then drive this
# box as root from anywhere. So it is installed but OFF; turn it on yourself:
#   systemctl enable --now claude-remote-control
# Restarted only when the unit changes, because a restart ends open sessions.
log "Applying claude-remote-control.service unit (opt-in, not enabled here)"
RC_CHANGED=0
if ! cmp -s "$TEMPLATES/claude-remote-control.service" /etc/systemd/system/claude-remote-control.service 2>/dev/null; then
  install -m 0644 "$TEMPLATES/claude-remote-control.service" /etc/systemd/system/claude-remote-control.service
  systemctl daemon-reload
  RC_CHANGED=1
fi
if systemctl is-enabled --quiet claude-remote-control 2>/dev/null; then
  if [ "$RC_CHANGED" = 1 ] && systemctl is-active --quiet claude-remote-control; then
    systemctl restart claude-remote-control || warn "claude-remote-control restart failed (check 'journalctl -u claude-remote-control')"
  else
    # Skipped by the unit's own check until a full claude.ai login exists.
    systemctl is-active --quiet claude-remote-control || systemctl start claude-remote-control >/dev/null 2>&1 || true
  fi
fi
# /etc/claudebox can hold a year-long Claude token (and, briefly, a Tailscale auth key):
# root-only, whatever mode a hand-made file was created with.
mkdir -p /etc/claudebox
chmod 0700 /etc/claudebox
[ -e /etc/claudebox/claude-token.env ] && chmod 0600 /etc/claudebox/claude-token.env

# ── Update tooling (MANAGED — copied from the repo each converge) ───────────
log "Installing update tooling (claudebox-update / claudebox-doctor)"
install -m 0755 "$BINDIR/claudebox-update" /usr/local/bin/claudebox-update
install -m 0755 "$BINDIR/claudebox-doctor" /usr/local/bin/claudebox-doctor
# Back-compat aliases for the old agentic-* names.
ln -sf /usr/local/bin/claudebox-update /usr/local/bin/agentic-update
ln -sf /usr/local/bin/claudebox-doctor /usr/local/bin/agentic-doctor

install -m 0644 "$TEMPLATES/cron.claudebox" /etc/cron.d/claudebox
rm -f /etc/cron.d/agentic-update   # remove the legacy weekly cron if present
cat > /etc/logrotate.d/claudebox <<'LOGROTATE'
/var/log/claudebox-update.log {
    monthly
    rotate 3
    compress
    missingok
    notifempty
}
LOGROTATE

# ── Tidy up apt ─────────────────────────────────────────────────────────────
apt_get -y -qq autoremove || true
apt_get -qq clean || true

log "claudebox converge complete"
