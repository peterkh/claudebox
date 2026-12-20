# claudebox

**Turn a Proxmox host into a fully provisioned, self-updating Claude Code box — with one command.**

`claudebox` builds an Ubuntu 26.04 LXC running [Claude Code](https://claude.ai/code) in
permission **auto mode** on top of a full dev toolchain, that you drive from the Claude app on
your phone (Remote Control) or over key-only SSH — and then keeps the whole thing up to date on
its own. There is deliberately no web UI.

A security-hardened fork of [serversathome/claudelxc](https://github.com/serversathome/claudelxc).
Changes from upstream are reviewed before they are merged here, because every box runs this
repo's `stable` branch as root each night.

## Quick start

Run on your **Proxmox host**, as root:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/peterkh/claudebox/stable/install.sh)
```

Check the settings on one screen (container ID, CPU/RAM/disk, storage, bridge, network): pick one
with the arrow keys and Enter to change it, then **Create**. Storage and bridge are picked from what
your host actually has, with each storage's free space, and anything that won't work (an ID in use,
a disk too big for the storage) is flagged before anything is created. A few minutes later the
box is up. SSH in with your key, then [log in and turn on Remote Control](#remote-control-from-your-phone)
to drive it from the Claude app.

Prefer plain one-by-one questions? Add `--plain`:
`bash <(curl -fsSL https://raw.githubusercontent.com/peterkh/claudebox/stable/install.sh) --plain`

## What you get

- **Claude Code** (native install) in auto mode — actions are auto-approved through a safety
  classifier, with a deny floor that always blocks reading secrets (`.env`, SSH keys, stored
  logins) and catastrophic commands.
- **Remote Control** — a Claude Code session you pick up from the Claude app on your phone or
  claude.ai/code. Off until you turn it on.
- **Key-only SSH** — no password logins; from anywhere over Tailscale.
- **Dev toolchain** — Node.js (LTS), Python 3, Go, Rust, Docker + Compose, plus git, ripgrep,
  fzf, fd, database clients, and build essentials.
- **Curated plugins & skills** — code-review, security-guidance, claude-security,
  commit-commands, frontend-design, modern-web-guidance, context7, elements-of-style,
  superpowers, language-server (LSP) plugins for TypeScript/Python/Go/Rust/C++
  (with their servers installed), and a Playwright-based webapp-testing skill.
- **Agent teams** enabled out of the box; thinking and effort are left at the model's adaptive
  defaults (`/effort` to change per session). Remote Control is available but **off** until you turn it on (see below).

## It keeps itself updated

Every box updates itself **nightly** — no action needed. It pulls the latest `claudebox`,
re-applies the setup, then refreshes the OS, Claude Code and the language toolchains,
and finishes with a health check. Security patches for the OS are also applied daily by
`unattended-upgrades`, independent of this. Your logins and everything under `/project` are
preserved across updates.

Force it any time from inside the box:

```bash
claudebox-update      # full update pass right now
claudebox-doctor      # just the health check
```

Update log: `/var/log/claudebox-update.log`. To turn nightly updates off, delete
`/etc/cron.d/claudebox`. Updates run at 4 AM in the box's timezone, which starts as
America/New_York; change it with `timedatectl set-timezone <zone>` and it stays changed.

## Already have an older box?

If you have a Claude Code box built with upstream `claudelxc`, an earlier version of this
script or the old `agentic.sh`, adopt it instead of rebuilding. A `claudelxc` box would
otherwise keep pulling upstream's code every night; adopting removes its cron job, commands
and checkout, and keeps your Claude token and timezone. Run this **inside that container**, as root:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/peterkh/claudebox/stable/adopt.sh)
```

It brings the box fully up to spec (installs the nightly updater and anything missing, and
removes the CloudCLI web UI if the box has it), then it self-updates every night like a fresh
deploy. What's preserved vs. changed:

- **Kept:** your Claude login, everything under `/project`, Docker/Rust, and
  the box's current OS (no release-upgrade — it just tracks the latest config).
- **Merged:** managed keys in `/root/.claude/settings.json` (auto mode, the deny floor, required
  env, the curated plugins) are enforced, while anything you added — your own enabled plugins,
  custom permissions, statusLine, hooks — is preserved. Managed entries that a newer release
  retires (see `templates/settings.retired.json`) are removed. A pre-adopt copy is still saved
  as `settings.json.pre-claudebox`.

Re-running is safe. Afterward, `claudebox-doctor` should come back all-green.

## SSH

SSH is **key-only**: passwords are refused for every user, and root can log in only with a key.
Give the installer your public key. The root password you set works only on the Proxmox console,
which is also the way back in if no key is installed.

**From outside your network**, use Tailscale. Converge installs it from Tailscale's signed apt
repo. Join the box to your tailnet once, inside the box (or pass a one-time auth key at install):

```bash
tailscale up
```

Then `ssh root@<hostname>` from any device on your tailnet: the same key-only sshd, with no port
opened on your router. Tailscale's own SSH feature (`--ssh`) is deliberately not used, so your
SSH key is still required on top of tailnet access, and nothing is published with
`tailscale serve` or `funnel` (the doctor fails if anything is). Use Tailscale ACLs to limit
which of your devices can reach the box, and turn off key expiry for it in the admin console
if you don't want to re-authenticate it every few months.

## Remote Control from your phone

Remote Control keeps a Claude Code session open, named after the box's hostname, that you pick
up from the Claude app on your phone or from [claude.ai/code](https://claude.ai/code). The box
makes an outbound connection; no port is opened for it. It is **off by default**: turning it on
means anyone signed in to your Claude account can drive this box as root from anywhere, so
protect that account (SSO or two-factor, no shared devices) before you do.

It needs a **full claude.ai login**. Once, inside the box:

```bash
claude auth login     # opens a link: sign in on any device, paste the code back
systemctl enable --now claude-remote-control
```

Once enabled, it starts at boot, restarts itself if it stops, and moves to the new Claude Code
when the nightly update installs one. That restart ends the open session; start a new one from
the app.

A full login lasts about a month and then has to be done again; it cannot be renewed
automatically. `claudebox-doctor` (and the nightly update log) warns a week before it runs
out, and `claude auth status` shows the exact date.

- **Watch the session's terminal:** `tmux -L claude-rc attach` (detach with Ctrl-b d)
- **Status and logs:** `systemctl status claude-remote-control`, `journalctl -u claude-remote-control`
- **Turn it off:** `systemctl disable --now claude-remote-control` (stays off across updates)

### A token for your own `claude -p` apps

Tokens from `claude setup-token` last a year but are inference-only, so Remote Control refuses
them. If your own apps on the box call `claude -p`, keep one in its own file:

```bash
claude setup-token    # copy the token it prints
install -m 600 /dev/null /etc/claudebox/claude-token.env
nano /etc/claudebox/claude-token.env   # one line: CLAUDE_CODE_OAUTH_TOKEN=<the token>
```

Apps read it into their environment: `EnvironmentFile=-/etc/claudebox/claude-token.env` in a
systemd unit, `env_file: /etc/claudebox/claude-token.env` in a compose file (with `/root/.local`
mounted for the binary). Do **not** put the token in `settings.json` `env` or your shell
profile: there it overrides the full login for every Claude process, Remote Control included
(the doctor flags it).

## Managing the box

- **Start Claude in a shell:** `claude` (drops you in `/project`)
- **Config:** `/root/.claude/settings.json` (permissions + env)
- **Console / SSH:** `pct enter <id>` from the host, or `ssh root@<box-ip>`

Deploy details (IP, update commands) are also written into the container's **Notes** panel in
the Proxmox UI.

## Good to know

- The box clones this **public** repo anonymously — **no credentials are stored on it**.
- It self-updates nightly from **this fork's** `stable` branch and runs what it finds there as
  root. Anything merged to `stable` reaches every box by the next morning, so review every
  change before it lands there (including anything merged in from upstream).
- Container images are never auto-updated; pin tags and update them deliberately.
- Runs as root inside a **privileged** LXC (`--unprivileged 0`) with nesting, `keyctl`, and an
  unconfined AppArmor profile — what Docker-in-LXC needs. Treat the box as trusted-network
  equipment, not as an isolation boundary.
