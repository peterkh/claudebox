# claudebox

**Turn a Proxmox host into a fully provisioned, self-updating Claude Code box — with one command.**

`claudebox` builds an Ubuntu 26.04 **VM** running [Claude Code](https://claude.ai/code) in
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

Check the settings on one screen (VM ID, CPU/RAM/disk, storage, bridge, network, your SSH key,
an optional Tailscale key, Remote Control on or off): pick one with the arrow keys and Enter to
change it, then **Create**. Storage and bridge are picked from what your host actually has, and
anything that won't work (an ID in use, a disk too big for the storage, no SSH key) is flagged
before anything is created. Then the installer:

1. downloads Ubuntu's 26.04 cloud image, and uses it only if its checksum matches a `SHA256SUMS`
   signed by Ubuntu's cloud image key (fingerprint pinned in `install.sh`);
2. creates the VM, with a cloud-init config holding only the hostname and your SSH public key;
3. writes a Proxmox firewall for the VM (inbound SSH, ping and Tailscale only; it applies when
   the datacenter firewall is on);
4. boots it, and finishes the setup through the QEMU guest agent: the root password and the
   Tailscale key go in over the agent's stdin, never into a config file on the host.

A few minutes later the box is up. SSH in with your key as `claude` (`ssh claude@<box-ip>`), then
[log in and turn on Remote Control](#remote-control-from-your-phone) to drive it from the Claude app.

You need a storage with the **snippets** content type for the cloud-init config; if none has it,
the installer offers to add it to `local`.

Prefer plain one-by-one questions? Add `--plain`:
`bash <(curl -fsSL https://raw.githubusercontent.com/peterkh/claudebox/stable/install.sh) --plain`

## What you get

- **Claude Code** (native install), run by an unprivileged `claude` user that has no sudo and no
  root-equivalent groups, in auto mode — actions are auto-approved through a safety
  classifier, with a deny floor that always blocks reading secrets (`.env`, SSH keys, stored
  logins) and catastrophic commands.
- **Remote Control** — a Claude Code session you pick up from the Claude app on your phone or
  claude.ai/code. Off unless you turn it on at install or later.
- **Key-only SSH as `claude`** — no password logins and no root login; from anywhere over
  Tailscale. Root is for the Proxmox console.
- **Dev toolchain** — Node.js (LTS), Python 3, Go, Rust, rootless Docker + Compose, plus git, ripgrep,
  fzf, fd, database clients, and build essentials.
- **Curated plugins & skills** — code-review, security-guidance, claude-security,
  commit-commands, frontend-design, modern-web-guidance, context7, elements-of-style,
  superpowers, language-server (LSP) plugins for TypeScript/Python/Go/Rust/C++
  (with their servers installed), and a Playwright-based webapp-testing skill.
- **Agent teams** enabled out of the box; thinking and effort are left at the model's adaptive
  defaults (`/effort` to change per session).

## It keeps itself updated

Every box updates itself **nightly** — no action needed. It pulls the latest `claudebox`,
re-applies the setup, then refreshes the OS, Claude Code and the language toolchains,
and finishes with a health check. Security patches for the OS are also applied daily by
`unattended-upgrades`, independent of this. Your logins and everything under `/project` are
preserved across updates.

Force it any time from inside the box, as root:

```bash
claudebox-update      # full update pass right now
claudebox-doctor      # just the health check
```

Update log: `/var/log/claudebox-update.log`. To turn nightly updates off, delete
`/etc/cron.d/claudebox`. Updates run at 4 AM in the box's timezone, which starts as
America/New_York; change it with `timedatectl set-timezone <zone>` and it stays changed.

## Who runs what

| | Runs as | Can |
|---|---|---|
| Claude Code (shell, Remote Control) | `claude` | read and write `/project` and its own home; run rootless Docker; start, stop or restart Remote Control |
| You, over SSH | `claude` | the same |
| You, on the Proxmox console | `root` | everything: packages, services, Tailscale, enabling Remote Control |
| Nightly update | `root` | updates the OS; updates Claude Code and the toolchains *as* `claude` |

There is no `sudo` for `claude`, and it is not in the `docker` group (both would be
root-equivalent). Its Docker is **rootless**: containers can't bind ports below 1024 on the box,
and `privileged` or host-network containers get no real host access. Typing `claude` as root
starts it as the `claude` user. `claudebox-doctor` checks all of this every night.

## Moving from an LXC box

An LXC box from upstream `claudelxc` is a privileged container: root inside it is close to root
on your Proxmox host. Don't convert it; build a new VM and move your work across:

1. Run the installer above to build the VM.
2. Copy your work, as `claude` in the new VM: `rsync -a root@<old-box>:/project/ /project/`
   (or via your Mac), plus anything else you keep outside `/project`.
3. Log in to Claude in the new VM (`claude auth login`, as `claude`). Don't copy credentials across.
4. Stop the old container, keep it a little while, then remove it: `pct destroy <id> --purge`.

### Adopting a box in place

`adopt.sh` still brings an existing box (LXC or VM) up to this repo's spec without rebuilding it,
and removes upstream `claudelxc`'s cron job, commands and checkout so the box stops running
upstream's code every night. It cannot make a privileged LXC safe, so use it only as a stopgap
on the way to a VM. Inside the box, as root:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/peterkh/claudebox/stable/adopt.sh)
```

- **Moved to the `claude` user:** your Claude login, settings, plugins and skills (from
  `/root/.claude`), and ownership of `/project`. Root's own Claude Code install is removed.
- **Kept:** your Claude token, everything under `/project`, the box's timezone and current OS.
  Root-owned Docker containers keep running on the root daemon (with a doctor warning) until
  you move them to `claude`'s rootless Docker.
- **Removed:** the CloudCLI web UI, and upstream `claudelxc`'s updater.
- **Merged:** managed keys in `/home/claude/.claude/settings.json` (auto mode, the deny floor, required
  env, the curated plugins) are enforced, while anything you added (your own plugins,
  permissions, statusLine, hooks) is kept. A pre-adopt copy is saved as
  `settings.json.pre-claudebox`.

## SSH

SSH is **key-only and for `claude` only**: passwords are refused, and root cannot log in over SSH
at all. Give the installer your public key; it goes to `claude`. The root password you set works
only on the Proxmox console, which is where root work happens. (Root login is switched off only
once `claude` has a key, so a box can't be locked out of SSH by this.)

**From outside your network**, use Tailscale. Converge installs it from Tailscale's signed apt
repo. Join the box to your tailnet once, as root on the console (or pass a one-time auth key at install):

```bash
tailscale up
```

Then `ssh claude@<hostname>` from any device on your tailnet: the same key-only sshd, with no port
opened on your router. Tailscale's own SSH feature (`--ssh`) is deliberately not used, so your
SSH key is still required on top of tailnet access, and nothing is published with
`tailscale serve` or `funnel` (the doctor fails if anything is). Use Tailscale ACLs to limit
which of your devices can reach the box, and turn off key expiry for it in the admin console
if you don't want to re-authenticate it every few months.

## Remote Control from your phone

Remote Control keeps a Claude Code session open, named after the box's hostname, that you pick
up from the Claude app on your phone or from [claude.ai/code](https://claude.ai/code). The box
makes an outbound connection; no port is opened for it. It is **off by default**: turning it on
means anyone signed in to your Claude account can drive this box, as the unprivileged `claude`
user, from anywhere, so protect that account (SSO or two-factor, no shared devices) before you do.

Turn it on at install, or later as root on the console:
`systemctl enable claude-remote-control`. It needs a **full claude.ai login**. Once, as `claude`:

```bash
claude auth login     # opens a link: sign in on any device, paste the code back
systemctl start claude-remote-control   # claude may start/stop/restart this one service
```

Once enabled, it starts at boot, restarts itself if it stops, and moves to the new Claude Code
when the nightly update installs one. That restart ends the open session; start a new one from
the app.

A full login lasts about a month and then has to be done again; it cannot be renewed
automatically. `claudebox-doctor` (and the nightly update log) warns a week before it runs
out, and `claude auth status` shows the exact date.

- **Watch the session's terminal:** `tmux -L claude-rc attach`, as `claude` (detach with Ctrl-b d)
- **Status and logs:** `systemctl status claude-remote-control`, `journalctl -u claude-remote-control`
- **Turn it off:** `systemctl disable --now claude-remote-control`, as root (stays off across updates)

### A token for your own `claude -p` apps

Tokens from `claude setup-token` last a year but are inference-only, so Remote Control refuses
them. If your own apps on the box call `claude -p`, keep one in its own file:

```bash
claude setup-token    # as claude; copy the token it prints
# then as root, on the console:
install -m 600 /dev/null /etc/claudebox/claude-token.env
nano /etc/claudebox/claude-token.env   # one line: CLAUDE_CODE_OAUTH_TOKEN=<the token>
```

Apps read it into their environment: `EnvironmentFile=-/etc/claudebox/claude-token.env` in a
systemd unit with `User=claude` (systemd reads the file as root, then drops to `claude`). Only
root can read the file itself, so a compose project run by `claude` needs its own copy:
`install -o claude -g claude -m 600 /etc/claudebox/claude-token.env /home/claude/.claude-token.env`,
then `env_file: /home/claude/.claude-token.env` (with `/home/claude/.local` mounted for the binary).
Claude Code's settings stop it reading either file. Do **not** put the token in `settings.json` `env` or your shell
profile: there it overrides the full login for every Claude process, Remote Control included
(the doctor flags it).

## Managing the box

- **Start Claude in a shell:** `claude` (drops you in `/project`; as root it runs as `claude`)
- **Config:** `/home/claude/.claude/settings.json` (permissions + env)
- **SSH:** `ssh claude@<box-ip>`, or `ssh claude@<hostname>` over Tailscale
- **Root:** the VM's console in the Proxmox UI, or `qm terminal <id>` (Ctrl-O to leave); log in
  as root with the password you set
- **Updates and health:** `claudebox-update` and `claudebox-doctor`, as root

Deploy details (IP, update commands) are also written into the VM's **Notes** panel in
the Proxmox UI.

## Good to know

- The box clones this **public** repo anonymously — **no credentials are stored on it**.
- It self-updates nightly from **this fork's** `stable` branch and runs what it finds there as
  root. Anything merged to `stable` reaches every box by the next morning, so review every
  change before it lands there (including anything merged in from upstream).
- Container images are never auto-updated; pin tags and update them deliberately.
- It is a **VM**, so a compromise of the box (by a prompt injection steering Claude, say) stays
  inside the VM rather than reaching your Proxmox host. Inside the VM, Claude runs as the
  unprivileged `claude` user, so it can't change the system, its services or its update source.
  It is still in auto mode, so treat everything `claude` can read, including its own Claude
  login and `/project`, as readable by Claude.
- Ubuntu security updates install daily by themselves (`unattended-upgrades`).
