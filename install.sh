#!/usr/bin/env bash
# ============================================================================
# claudebox - Claude Code VM deployer for Proxmox
# Creates an Ubuntu 26.04 VM from Ubuntu's signed cloud image, ready for Claude
# Code, then hands it over to an idempotent converge that also self-updates
# nightly. Reached by Remote Control (Claude app) and key-only SSH.
#
# Run on your Proxmox host:
#   bash <(curl -fsSL https://raw.githubusercontent.com/peterkh/claudebox/stable/install.sh)
#
# Env overrides (advanced):
#   CLAUDEBOX_REPO   git URL to clone into the box   (default: this repo)
#   CLAUDEBOX_BRANCH branch the box tracks + pulls   (default: stable)
#   CLAUDEBOX_TUI=0  plain questions instead of the full-screen form
#                    (same as running with --plain)
#
# GitHub: https://github.com/peterkh/claudebox
# ============================================================================

set -Eeuo pipefail

REPO="${CLAUDEBOX_REPO:-https://github.com/peterkh/claudebox.git}"
BRANCH="${CLAUDEBOX_BRANCH:-stable}"
CHECKOUT="/opt/claudebox"

# Ubuntu's cloud image, checked against SHA256SUMS, which must carry a valid
# signature by Ubuntu's cloud image signing key ("UEC Image Automatic Signing
# Key <cdimage@ubuntu.com>"). The fingerprint is pinned here; the key itself
# is fetched from Ubuntu's keyserver and only trusted if it matches.
IMG_BASE="https://cloud-images.ubuntu.com/releases/26.04/release"
UBUNTU_CLOUD_FPR="D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81"
IMG_DIR="/var/lib/claudebox/images"

# ── Colors & Helpers ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'
BOLD='\033[1m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; cleanup_hint; exit 1; }

# Once the VM exists, a failure leaves it half-built: say how to remove it.
VM_CREATED=0
cleanup_hint() {
  [[ "$VM_CREATED" == 1 ]] || return 0
  echo -e "        The half-built VM $VM_ID is still there. Remove it with:\n          qm stop $VM_ID; qm destroy $VM_ID --purge" >&2
}

# Never die silently: any command that trips `set -e` says so, with a line number.
trap 'rc=$?; echo -e "\n${RED}[ERROR]${NC} install.sh aborted at line ${LINENO} (exit ${rc})." >&2; cleanup_hint' ERR

header() {
  echo ""
  echo -e "${BOLD}╔══════════════════════════════════════════════════╗${NC}"
  echo -e "${BOLD}║        Claude Code VM Deployer (Proxmox)         ║${NC}"
  echo -e "${BOLD}╚══════════════════════════════════════════════════╝${NC}"
  echo ""
}

# ── Pre-flight checks ──────────────────────────────────────────────────────
preflight() {
  local c
  [[ $(id -u) -eq 0 ]] || error "This script must be run as root on the Proxmox host."
  for c in qm pvesm pvesh; do
    command -v "$c" &>/dev/null || error "$c not found. Are you running this on a Proxmox host?"
  done
  for c in python3 curl gpgv sha256sum; do
    command -v "$c" &>/dev/null || error "$c not found on this host (apt install $c)."
  done
  [[ -t 0 ]] || error "This installer is interactive but stdin is not a terminal.
        Use process substitution rather than a pipe:
          bash <(curl -fsSL https://raw.githubusercontent.com/peterkh/claudebox/stable/install.sh)"
}

# ── Host discovery helpers ──────────────────────────────────────────────────
# Every one of these is guarded: a failing pvesh/pvesm/ip call must degrade to a
# sane default, never abort the installer (`set -e` + `pipefail`).

# storage_rows — the active storages that can hold VM disks, most free space
# first: name<TAB>type<TAB>free KiB<TAB>total KiB.
storage_rows() {
  { pvesm status --content images 2>/dev/null || true; } \
    | awk 'NR > 1 && $3 == "active" { printf "%s\t%s\t%s\t%s\n", $1, $2, $6, $4 }' \
    | sort -t$'\t' -k3,3nr
}

# The storage with the most free space; nothing is assumed about its name.
default_disk_storage() {
  local best
  best=$(storage_rows | head -n1 | cut -f1) || best=""
  echo "${best:-local-lvm}"
}

storage_exists() {
  local stores
  stores=$(pvesm status --content images 2>/dev/null | awk 'NR>1 {print $1}') || return 0
  [[ -z "$stores" ]] && return 0          # can't tell — let qm decide
  grep -qx "$1" <<<"$stores"
}

# storage_free <name> — its free space in KiB ("" if unknown).
storage_free() {
  awk -F'\t' -v n="$1" '$1 == n { print $3 }' <<<"$STORAGES"
}

# gib <KiB> — "412 GiB".
gib() { awk -v k="$1" 'BEGIN { printf "%.0f GiB", k / 1048576 }'; }

# snippet_stores — active storages that can hold snippets (cloud-init configs).
snippet_stores() {
  { pvesm status --content snippets 2>/dev/null || true; } | awk 'NR > 1 && $3 == "active" { print $1 }'
}

# enable_snippets_on_local — add "snippets" to the content types of 'local'.
enable_snippets_on_local() {
  local content
  content=$(pvesh get /storage/local --output-format json 2>/dev/null \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("content",""))') || content=""
  [[ -n "$content" ]] || { warn "Could not read the content types of storage 'local'."; return 1; }
  pvesm set local --content "$content,snippets" >/dev/null && SNIP_STORES=$(snippet_stores) && VM_SNIP=local
}

bridge_rows() {
  { ip -o link show type bridge 2>/dev/null || true; } | awk -F': ' '{ sub(/@.*/, "", $2); print $2 }' | sort -V
}

default_bridge() {
  local bridges
  bridges=$(bridge_rows) || bridges=""
  grep -qx vmbr0 <<<"$bridges" && { echo vmbr0; return 0; }
  head -n1 <<<"$bridges" | grep . || echo vmbr0
}

host_gateway() {
  { ip route show default 2>/dev/null || true; } | awk '{ print $3; exit }'
}

# id_in_use <id> — a container or VM on any node of the cluster has it.
id_in_use() {
  qm status "$1" &>/dev/null && return 0
  compgen -G "/etc/pve/nodes/*/lxc/$1.conf" >/dev/null && return 0
  compgen -G "/etc/pve/nodes/*/qemu-server/$1.conf" >/dev/null && return 0
  return 1
}

# ssh_key_files — public keys on this host that can be given to the VM.
ssh_key_files() {
  local f
  for f in /root/.ssh/*.pub /root/.ssh/authorized_keys; do
    [[ -s "$f" ]] && echo "$f"
  done
  return 0
}

# ssh_keys_in <file> — the public key lines in a file (options/comments kept).
ssh_keys_in() {
  grep -E '(^|[[:space:]])(ssh-(ed25519|rsa|dss)|ecdsa-sha2-[a-z0-9-]+|sk-(ssh-ed25519|ecdsa-sha2-[a-z0-9-]+)@openssh\.com) ' "$1" 2>/dev/null || true
}

# problem <field> — what is wrong with that setting, or nothing.
problem() {
  local free
  case $1 in
    id)
      if ! [[ "$VM_ID" =~ ^[1-9][0-9]*$ ]] || (( VM_ID < 100 )); then echo "VM ID must be a number, 100 or higher."
      elif id_in_use "$VM_ID"; then echo "ID $VM_ID is already used by a container or VM."; fi ;;
    hostname)
      [[ "$VM_HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] \
        || echo "Hostname: letters, digits and - only (not first or last)." ;;
    password)
      if [[ -z "$VM_PASSWORD" ]]; then echo "Set a root password (used only on the Proxmox console)."
      elif (( ${#VM_PASSWORD} < 8 )); then echo "The root password needs at least 8 characters."; fi ;;
    cores)
      if ! [[ "$VM_CORES" =~ ^[1-9][0-9]*$ ]]; then echo "CPU cores must be a whole number, 1 or more."
      elif (( VM_CORES > HOST_CORES )); then echo "This host only has $HOST_CORES CPU cores."; fi ;;
    ram)
      [[ "$VM_RAM" =~ ^[1-9][0-9]*$ ]] && (( VM_RAM >= 2048 )) || echo "RAM must be a whole number of MB, 2048 or more." ;;
    disk)
      [[ "$VM_DISK" =~ ^[1-9][0-9]*$ ]] && (( VM_DISK >= 16 )) || echo "Disk must be at least 16 GB (the toolchain alone needs several)." ;;
    storage)
      if ! storage_exists "$VM_STORAGE"; then echo "Storage '$VM_STORAGE' does not exist or cannot hold VM disks."
      else
        free=$(storage_free "$VM_STORAGE")
        if [[ "$free" =~ ^[0-9]+$ && "$VM_DISK" =~ ^[0-9]+$ ]] && (( free < VM_DISK * 1048576 )); then
          echo "$VM_STORAGE has only $(gib "$free") free; the disk needs $VM_DISK GB."
        fi
      fi ;;
    snippets)
      if [[ -z "$SNIP_STORES" ]]; then echo "No storage can hold snippets (the VM's cloud-init config). Select it to enable snippets on 'local'."
      elif ! grep -qx "$VM_SNIP" <<<"$SNIP_STORES"; then echo "Storage '$VM_SNIP' cannot hold snippets."; fi ;;
    bridge)
      ip -o link show "$VM_BRIDGE" &>/dev/null || echo "There is no bridge '$VM_BRIDGE' on this host." ;;
    ip)
      [[ "$VM_IP" == dhcp || "$VM_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] \
        || echo "Static IP must be in CIDR form, e.g. 192.168.1.50/24." ;;
    gw)
      [[ "$VM_IP" == dhcp || "$VM_GW" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || echo "A static IP needs a gateway (an IPv4 address)." ;;
    dns)
      [[ "$VM_DNS" =~ ^[0-9A-Fa-f:.]+$ ]] || echo "DNS server must be an IP address." ;;
    sshkey)
      if [[ -z "$VM_SSH_KEY" ]]; then echo "An SSH public key is required: SSH is key-only."
      elif [[ ! -f "$VM_SSH_KEY" ]]; then echo "SSH public key file not found: $VM_SSH_KEY"
      elif [[ -z "$(ssh_keys_in "$VM_SSH_KEY")" ]]; then echo "No SSH public key found in $VM_SSH_KEY"; fi ;;
    tskey)
      [[ -z "$VM_TSKEY" || "$VM_TSKEY" =~ ^tskey-[A-Za-z0-9_-]+$ ]] || echo "A Tailscale auth key starts with tskey- (or leave it empty)." ;;
  esac
  return 0
}

FIELDS="id hostname password cores ram disk storage snippets bridge ip gw dns sshkey tskey rc"

# problems — every setting's problem, one per line.
problems() {
  local f
  for f in $FIELDS; do problem "$f"; done
}

# ── Full-screen form ────────────────────────────────────────────────────────
# On a terminal that can show it, the settings are one full-screen form
# (Python's curses, part of python3's standard library): arrow keys, Enter to
# change a setting, Esc = back. Without python3, on a terminal that is too
# small or can't do it, or with --plain / CLAUDEBOX_TUI=0, the questions are
# asked one by one. TUI_PY is the program; tui runs one screen of it.
TUI=0
TUI_TITLE="claudebox: Claude Code VM Deployer (Proxmox)"
read -r -d '' TUI_PY <<'PY' || true
import curses, locale, os, sys, textwrap

locale.setlocale(locale.LC_ALL, "")
os.environ.setdefault("ESCDELAY", "25")
UTF8 = "utf" in locale.getpreferredencoding(False).lower()
G = dict(up="↑↓", dot="●", bullet="•", line="─", more="…") if UTF8 else \
    dict(up="Up/Down", dot="*", bullet="*", line="-", more="...")
ENTER = ("\n", "\r", curses.KEY_ENTER)
BACKSPACE = (curses.KEY_BACKSPACE, "\x7f", "\x08")


class UI:
    def __init__(self, scr, title, text):
        self.scr, self.title, self.text = scr, title, text
        scr.keypad(True)
        self.cursor(0)
        rev, bold = curses.A_REVERSE, curses.A_BOLD
        self.bar = self.sel = rev
        self.bar |= bold
        self.dim, self.warn, self.good, self.accent = curses.A_DIM, bold, bold, bold
        if curses.has_colors():
            curses.start_color()
            bg = -1
            try:
                curses.use_default_colors()
            except curses.error:
                bg = curses.COLOR_BLACK
            curses.init_pair(1, curses.COLOR_WHITE, curses.COLOR_BLUE)
            curses.init_pair(2, curses.COLOR_BLACK, curses.COLOR_CYAN)
            curses.init_pair(3, curses.COLOR_YELLOW, bg)
            curses.init_pair(4, curses.COLOR_GREEN, bg)
            curses.init_pair(5, curses.COLOR_CYAN, bg)
            self.bar = curses.color_pair(1) | bold
            self.sel = curses.color_pair(2)
            self.warn = curses.color_pair(3) | bold
            self.good = curses.color_pair(4)
            self.accent = curses.color_pair(5) | bold

    @staticmethod
    def cursor(on):
        try:
            curses.curs_set(on)
        except curses.error:
            pass

    def put(self, y, x, s, attr=0):
        h, w = self.scr.getmaxyx()
        if not 0 <= y < h or x >= w - 1:
            return
        try:
            self.scr.addstr(y, x, s.replace("\t", " ")[: w - 1 - x], attr)
        except Exception:   # off-screen, or a character the terminal can't show
            pass

    # key — the next key. Arrow and page keys the terminal sends in a form its
    # terminfo entry doesn't list (e.g. ESC [ B instead of ESC O B) are
    # decoded here, so they don't read as Esc.
    SEQ = {"A": curses.KEY_UP, "B": curses.KEY_DOWN, "C": curses.KEY_RIGHT, "D": curses.KEY_LEFT,
           "H": curses.KEY_HOME, "F": curses.KEY_END, "1~": curses.KEY_HOME, "7~": curses.KEY_HOME,
           "4~": curses.KEY_END, "8~": curses.KEY_END, "3~": curses.KEY_DC,
           "5~": curses.KEY_PPAGE, "6~": curses.KEY_NPAGE}

    def key(self):
        try:
            k = self.scr.get_wch()
        except curses.error:
            return None
        if k != "\x1b":
            return k
        self.scr.nodelay(True)
        try:
            seq = ""
            try:
                c = self.scr.get_wch()
            except curses.error:
                return k
            if c not in ("[", "O"):
                return k
            while len(seq) < 6:
                try:
                    c = self.scr.get_wch()
                except curses.error:
                    break
                seq += c if isinstance(c, str) else ""
                if seq[-1:].isalpha() or seq[-1:] == "~":
                    break
            return self.SEQ.get(seq, None)
        finally:
            self.scr.nodelay(False)

    # frame <footer> — clear, title bar, footer bar. Returns (h, w).
    def frame(self, footer):
        self.scr.erase()
        h, w = self.scr.getmaxyx()
        self.put(0, 0, (" " + self.title).ljust(w), self.bar)
        self.put(h - 1, 0, (" " + footer).ljust(w), self.bar)
        return h, w

    # text <y> <max rows> — the screen's explanation, wrapped. Lines starting
    # with ⚠/! are warnings. Returns the rows used (plus a blank one).
    def text_block(self, y, maxrows):
        w = self.scr.getmaxyx()[1]
        lines = []
        for para in self.text.split("\n"):
            lines += textwrap.wrap(para, max(10, w - 5), break_on_hyphens=False) or [""]
        while lines and not lines[-1]:
            lines.pop()
        if not lines or maxrows <= 0:
            return 0
        if len(lines) > maxrows:
            lines = lines[: maxrows - 1] + [G["more"]]
        warn = False
        for i, l in enumerate(lines):
            if l[:1] in ("⚠", "!"):
                warn = True
            elif not l:
                warn = False
            self.put(y + i, 2, l, self.warn if warn else 0)
        return len(lines) + 1

    @staticmethod
    def scroll(top, cur, rows, n):
        if cur < top:
            top = cur
        elif cur >= top + rows:
            top = cur - rows + 1
        return max(0, min(top, n - rows))

    # nav <key> <cur> <n> <page> [selectable] — the new cursor for a movement
    # key, or None for any other key.
    @staticmethod
    def nav(k, cur, n, page, ok=lambda i: True):
        step = {curses.KEY_UP: -1, curses.KEY_DOWN: 1, curses.KEY_PPAGE: -page,
                curses.KEY_NPAGE: page, curses.KEY_HOME: -n, curses.KEY_END: n}.get(k)
        if step is None or n == 0:
            return None
        i = max(0, min(n - 1, cur + step))
        d = 1 if step > 0 else -1
        while not ok(i) and 0 <= i + d < n:
            i += d
        while not ok(i) and 0 <= i - d < n:
            i -= d
        return i if ok(i) else cur

    # menu — items "key<TAB>label[<TAB>hotkey]"; key "-" is a heading line.
    # Returns the key picked, None for Esc.
    def menu(self, default, items):
        ok = lambda i: items[i][0] != "-"
        idx = [i for i in range(len(items)) if ok(i)]
        if not idx:
            return None
        cur = next((i for i in idx if items[i][0] == default), idx[0])
        hot = {it[2].lower(): it[0] for it in items if len(it) > 2 and it[2]}
        top = 0
        while True:
            h, w = self.frame("%s move   Enter select   Esc back" % G["up"])
            y = 2 + self.text_block(2, h - 4 - min(len(items), 5))
            rows = max(1, h - 2 - y)
            top = self.scroll(top, cur, rows, len(items))
            for r in range(min(rows, len(items) - top)):
                i = top + r
                label = items[i][1] if len(items[i]) > 1 else items[i][0]
                if not ok(i):
                    self.put(y + r, 2, label, self.accent)
                else:
                    self.put(y + r, 2, (" " + label).ljust(w - 5), self.sel if i == cur else 0)
            if len(items) > rows:
                self.put(h - 2, 2, "%d of %d" % (idx.index(cur) + 1, len(idx)), self.dim)
            k = self.key()
            if k in ENTER:
                return items[cur][0]
            if isinstance(k, str) and k.lower() in hot:
                return hot[k.lower()]
            if k in ("\x1b", "q", curses.KEY_LEFT) + BACKSPACE:
                return None
            n = self.nav(k, cur, len(items), rows, ok)
            if n is not None:
                cur = n

    # input — one line of text, prefilled with the default. Returns it, None for Esc.
    def input(self, default, secret):
        buf, pos, off = list(default), len(default), 0
        while True:
            h, w = self.frame("Enter OK   Esc back   Ctrl-U clear")
            y = 2 + self.text_block(2, h - 6)
            fw = max(10, w - 8)
            if pos < off:
                off = pos
            elif pos > off + fw - 1:
                off = pos - fw + 1
            shown = "".join(G["bullet"] * len(buf) if secret else buf)
            self.put(y, 2, "> ", self.accent)
            self.put(y, 4, shown[off:off + fw].ljust(fw), self.sel)
            self.cursor(1)
            try:
                self.scr.move(y, 4 + pos - off)
            except curses.error:
                pass
            k = self.key()
            self.cursor(0)
            if k in ENTER:
                return "".join(buf)
            if k == "\x1b":
                return None
            if k in BACKSPACE:
                if pos:
                    del buf[pos - 1]
                    pos -= 1
            elif k == curses.KEY_DC:
                if pos < len(buf):
                    del buf[pos]
            elif k == curses.KEY_LEFT:
                pos = max(0, pos - 1)
            elif k == curses.KEY_RIGHT:
                pos = min(len(buf), pos + 1)
            elif k in (curses.KEY_HOME, "\x01"):
                pos = 0
            elif k in (curses.KEY_END, "\x05"):
                pos = len(buf)
            elif k == "\x15":
                buf, pos = [], 0
            elif isinstance(k, str) and k.isprintable():
                buf.insert(pos, k)
                pos += 1


def main():
    a = sys.argv[1:] + [""] * 5
    widget, title, text, default, out = a[:5]
    flags = sys.argv[6:]
    if widget == "probe":
        try:
            curses.setupterm()
            cols, lines = os.get_terminal_size(1)
        except Exception:
            return 3
        return 0 if cols >= 60 and lines >= 16 else 3
    items = [l.split("\t") for l in os.environ.get("TUI_ITEMS", "").split("\n") if l.strip()]

    def run(scr):
        ui = UI(scr, title, text)
        if widget == "menu":
            return ui.menu(default, items)
        if widget == "input":
            return ui.input(default, "secret" in flags)
        raise ValueError("unknown widget " + widget)
    try:
        res = curses.wrapper(run)
    except KeyboardInterrupt:
        return 130
    except Exception:
        import traceback
        traceback.print_exc()
        return 3
    if res is None:
        return 1
    with open(out, "w") as f:
        f.write(res)
    return 0


sys.exit(main())
PY

# tui_init — use the full-screen form if this terminal can show it (60x16 at least).
tui_init() {
  [[ "${CLAUDEBOX_TUI:-1}" != 0 ]] || return 0
  command -v python3 &>/dev/null || return 0
  { : </dev/tty; } 2>/dev/null || return 0
  [[ "${TERM:-dumb}" != dumb ]] || return 0
  if python3 -c "$TUI_PY" probe </dev/tty >/dev/tty 2>/dev/null; then TUI=1; fi
  return 0
}

# tui <screen> <text> <default> [items] [flags...] — one full-screen step on the
# terminal, titled $TUI_TITLE; prints the answer. Returns 1 for Esc (back).
# Screens: menu (items "key<TAB>label[<TAB>hotkey]", key "-" = a heading) and
# input (flag "secret" hides what is typed).
tui() {
  local out rc=0
  out=$(mktemp)
  TUI_ITEMS=${4-} python3 -c "$TUI_PY" "$1" "$TUI_TITLE" "$2" "$3" "$out" "${@:5}" </dev/tty >/dev/tty 2>/dev/tty || rc=$?
  cat "$out"; rm -f "$out"
  case $rc in
    0|1) return $rc ;;
    130) echo "Aborted." >&2; kill -s TERM $$; exit 1 ;;   # Ctrl-C
    *) echo "The full-screen form failed. Run again with --plain for plain questions." >&2
       kill -s TERM $$; exit 1 ;;
  esac
}

# tui_msg <text> — show a message until Enter or Esc.
tui_msg() { tui menu "$1" ok $'ok\tOK' >/dev/null || true; }

# tui_yesno <text> <y|n> — Esc = no.
tui_yesno() {
  local a
  a=$(tui menu "$1" "$2" $'y\tYes\ty\nn\tNo\tn') || return 1
  [[ "$a" == y ]]
}


# ── Ubuntu cloud image: download once, verify every time ────────────────────
# SHA256SUMS must be signed by the pinned Ubuntu key, and the image must match
# its line in SHA256SUMS. A cached image is re-checked against today's sums, so
# a stale or tampered cache is replaced rather than used.
get_image() {
  local arch tmp want have
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  IMG_FILE="ubuntu-26.04-server-cloudimg-${arch}.img"
  IMG_PATH="$IMG_DIR/$IMG_FILE"
  tmp=$(mktemp -d)
  info "Checking Ubuntu's signature on the 26.04 cloud image checksums..."
  curl -fsSL "$IMG_BASE/SHA256SUMS" -o "$tmp/SHA256SUMS" \
    && curl -fsSL "$IMG_BASE/SHA256SUMS.gpg" -o "$tmp/SHA256SUMS.gpg" \
    || { rm -rf "$tmp"; error "Could not download SHA256SUMS from $IMG_BASE"; }
  curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x${UBUNTU_CLOUD_FPR}" -o "$tmp/key.asc" \
    || { rm -rf "$tmp"; error "Could not fetch Ubuntu's cloud image signing key from keyserver.ubuntu.com"; }
  dearmor "$tmp/key.asc" "$tmp/key.gpg" || { rm -rf "$tmp"; error "Could not read Ubuntu's cloud image signing key."; }
  # gpgv reports VALIDSIG <fingerprint of the signing key>: only the pinned one counts.
  if ! grep -q "^\[GNUPG:\] VALIDSIG $UBUNTU_CLOUD_FPR " \
       <<<"$(gpgv --status-fd 1 --keyring "$tmp/key.gpg" "$tmp/SHA256SUMS.gpg" "$tmp/SHA256SUMS" 2>/dev/null)"; then
    rm -rf "$tmp"
    error "SHA256SUMS is not validly signed by Ubuntu's cloud image key ($UBUNTU_CLOUD_FPR). Not using the image."
  fi
  want=$(awk -v f="*$IMG_FILE" '$2 == f { print $1 }' "$tmp/SHA256SUMS")
  rm -rf "$tmp"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || error "No checksum for $IMG_FILE in Ubuntu's SHA256SUMS."
  success "Signature OK (Ubuntu cloud image key)."

  mkdir -p "$IMG_DIR"
  have=$( { sha256sum "$IMG_PATH" 2>/dev/null || true; } | awk '{ print $1 }')
  if [[ "$have" == "$want" ]]; then
    success "Cached image matches: $IMG_PATH"
    return 0
  fi
  info "Downloading $IMG_FILE (about 800 MB)..."
  curl -fL --progress-bar "$IMG_BASE/$IMG_FILE" -o "$IMG_PATH.part" || error "Image download failed."
  have=$(sha256sum "$IMG_PATH.part" | awk '{ print $1 }')
  if [[ "$have" != "$want" ]]; then
    rm -f "$IMG_PATH.part"
    error "The downloaded image does not match Ubuntu's signed checksum. Not using it."
  fi
  mv -f "$IMG_PATH.part" "$IMG_PATH"
  success "Image verified: $IMG_PATH"
}

# dearmor <in.asc> <out.gpg> — ASCII-armored key to the binary form gpgv reads.
dearmor() {
  if command -v gpg &>/dev/null; then
    gpg --batch --yes --dearmor -o "$2" "$1" 2>/dev/null && return 0
  fi
  python3 - "$1" "$2" <<'PY'
import base64, sys
lines = open(sys.argv[1]).read().splitlines()
start = lines.index("-----BEGIN PGP PUBLIC KEY BLOCK-----") + 1
while lines[start].strip():          # armor headers end at the first blank line
    start += 1
body = []
for line in lines[start + 1:]:
    if line.startswith("-----END"):
        break
    if line.startswith("="):         # CRC24 checksum line
        continue
    body.append(line.strip())
open(sys.argv[2], "wb").write(base64.b64decode("".join(body)))
PY
}

# ── Configuration ───────────────────────────────────────────────────────────
get_config() {
  NEXT_ID=$(pvesh get /cluster/nextid 2>/dev/null || echo "100")
  HOST_CORES=$(nproc 2>/dev/null || echo 1)
  HOST_RAM_MB=$(awk '/^MemTotal:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null || echo 0)
  STORAGES=$(storage_rows) || STORAGES=""
  BRIDGES=$(bridge_rows) || BRIDGES=""
  SNIP_STORES=$(snippet_stores) || SNIP_STORES=""

  VM_ID=$NEXT_ID; VM_HOSTNAME=claudebox; VM_PASSWORD=""
  VM_CORES=$(( HOST_CORES < 4 ? HOST_CORES : 4 )); VM_RAM=8192; VM_DISK=40
  VM_STORAGE=$(default_disk_storage); VM_BRIDGE=$(default_bridge)
  VM_SNIP=$(grep -x local <<<"$SNIP_STORES" || head -n1 <<<"$SNIP_STORES" || true)
  VM_IP=dhcp; VM_GW=""; VM_DNS=1.1.1.1
  VM_SSH_KEY=""; VM_TSKEY=""; VM_RC=n

  tui_init
  if [[ "$TUI" == 1 ]]; then form; print_config; else ask_config; fi
}

print_config() {
  echo ""
  echo -e "${BOLD}Summary${NC}"
  echo "─────────────────────────────────────────────────"
  echo "  VM ID:     $VM_ID"
  echo "  Hostname:  $VM_HOSTNAME"
  echo "  Image:     Ubuntu 26.04 cloud image (signature-checked)"
  echo "  CPU:       $VM_CORES cores"
  echo "  RAM:       $VM_RAM MB ($(( VM_RAM / 1024 )) GB)"
  echo "  Disk:      ${VM_DISK}G on $VM_STORAGE"
  echo "  Network:   $VM_IP on $VM_BRIDGE${VM_GW:+ (gateway $VM_GW)}"
  echo "  DNS:       $VM_DNS"
  echo "  SSH key:   $VM_SSH_KEY"
  echo "  Tailscale: $([[ -n "$VM_TSKEY" ]] && echo "joins with the auth key you gave" || echo "run 'tailscale up' in the box yourself")"
  echo "  Remote Control: $([[ "$VM_RC" == y ]] && echo "on (starts once you run 'claude auth login')" || echo "off")"
  echo "  Tracks:    $REPO ($BRANCH) — nightly self-update"
  echo "─────────────────────────────────────────────────"
  echo ""
}

# form — every setting on one full-screen form; Enter on one changes it, and
# "Create" is only taken once nothing is marked ⚠.
form() {
  local choice=id text bad
  while :; do
    bad=$(problems)
    text="This host: $HOST_CORES CPU cores, $(( HOST_RAM_MB / 1024 )) GB RAM. Pick a setting and press Enter to change it, then Create."
    [[ -n "$bad" ]] && text+=$'\n'"$(sed 's/^/⚠ /' <<<"$bad")"
    if ! choice=$(tui menu "$text" "$choice" "$(form_items)"); then
      tui_yesno "Quit without creating a VM?" n && { echo "Aborted."; exit 0; }
      choice=id; continue
    fi
    if [[ "$choice" == @create ]]; then
      [[ -z "$bad" ]] && return 0
      tui_msg "Fix the settings marked ⚠ first."
      # Read all of form_items: stopping early (grep -m1) fails it under pipefail.
      choice=$(form_items | awk -F'\t' '/⚠/ && !f { print $1; f = 1 }')
      continue
    fi
    edit_field "$choice"
  done
}

# form_items — the form's rows: key<TAB>label and value (⚠ when wrong).
form_items() {
  local f label value free
  for f in $FIELDS; do
    case $f in
      id)       label="VM ID";         value=$VM_ID ;;
      hostname) label="Hostname";      value=$VM_HOSTNAME ;;
      password) label="Root password"; value=$([[ -n "$VM_PASSWORD" ]] && echo "set (console only)" || echo "not set") ;;
      cores)    label="CPU cores";     value=$VM_CORES ;;
      ram)      label="RAM";           value="$VM_RAM MB" ;;
      disk)     label="Disk size";     value="$VM_DISK GB" ;;
      storage)  label="Disk storage";  free=$(storage_free "$VM_STORAGE")
                value="$VM_STORAGE${free:+ ($(gib "$free") free)}" ;;
      snippets) label="Snippets store"; value=${VM_SNIP:-none} ;;
      bridge)   label="Network bridge"; value=$VM_BRIDGE ;;
      ip)       label="IP address";    value=$([[ "$VM_IP" == dhcp ]] && echo "DHCP" || echo "$VM_IP") ;;
      gw)       [[ "$VM_IP" == dhcp ]] && continue
                label="Gateway";       value=${VM_GW:-not set} ;;
      dns)      label="DNS server";    value=$VM_DNS ;;
      sshkey)   label="SSH public key"; value=${VM_SSH_KEY:-none} ;;
      tskey)    label="Tailscale key"; value=$([[ -n "$VM_TSKEY" ]] && echo "set (hidden)" || echo "none (tailscale up later)") ;;
      rc)       label="Remote Control"; value=$([[ "$VM_RC" == y ]] && echo "on" || echo "off") ;;
    esac
    printf '%s\t%-16s %s%s\n' "$f" "$label" "$value" "$([[ -n "$(problem "$f")" ]] && echo "   ⚠")"
  done
  printf -- '-\t\n@create\t▶ Create the VM\n'
}

# edit_field <field> — change one setting. Esc keeps it as it was.
edit_field() {
  local v v2 items name type free total note
  case $1 in
    id)
      v=$(tui input "VM ID: 100 or higher, not used by another container or VM ($NEXT_ID is the next free one)." "$VM_ID") && VM_ID=$v ;;
    hostname)
      v=$(tui input "Hostname for the VM (also its Tailscale and Remote Control name):" "$VM_HOSTNAME") && VM_HOSTNAME=$v ;;
    password)
      if v=$(tui input "Root password, for the Proxmox console only (SSH never accepts passwords). 8 characters or more:" "" secret) \
          && v2=$(tui input "Type the root password again:" "" secret); then
        if [[ "$v" == "$v2" ]]; then VM_PASSWORD=$v; else tui_msg "⚠ The passwords don't match; the password was not changed."; fi
      fi ;;
    cores)
      v=$(tui input "CPU cores (this host has $HOST_CORES):" "$VM_CORES") && VM_CORES=$v ;;
    ram)
      v=$(tui input "RAM in MB (8192 = 8 GB; this host has $HOST_RAM_MB MB):" "$VM_RAM") && VM_RAM=$v ;;
    disk)
      v=$(tui input "Disk size in GB (16 or more):" "$VM_DISK") && VM_DISK=$v ;;
    storage)
      if [[ -z "$STORAGES" ]]; then
        v=$(tui input "Proxmox didn't list any storage for VM disks. Storage name:" "$VM_STORAGE") && VM_STORAGE=$v
      else
        items=""
        while IFS=$'\t' read -r name type free total; do
          note=""
          [[ "$VM_DISK" =~ ^[0-9]+$ ]] && (( free < VM_DISK * 1048576 )) && note="   too small for $VM_DISK GB"
          items+=$(printf '%s\t%-20s %-10s %9s free of %s%s' "$name" "$name" "$type" "$(gib "$free")" "$(gib "$total")" "$note")$'\n'
        done <<<"$STORAGES"
        v=$(tui menu "Storage for the VM's disk: the storages on this host that can hold VM disks, most free space first." "$VM_STORAGE" "$items") && VM_STORAGE=$v
      fi ;;
    snippets)
      if [[ -z "$SNIP_STORES" ]]; then
        if tui_yesno "No storage on this host can hold snippets, which is where the VM's cloud-init config (hostname and your SSH public key, nothing secret) is kept. Add 'snippets' to the content types of storage 'local'?" y; then
          enable_snippets_on_local || tui_msg "⚠ Could not enable snippets on 'local'. Add it under Datacenter > Storage > local > Content."
        fi
      else
        v=$(tui menu "Storage for the VM's cloud-init config (a snippet):" "$VM_SNIP" "$(awk '{ print $1 "\t" $1 }' <<<"$SNIP_STORES")") && VM_SNIP=$v
      fi ;;
    bridge)
      if [[ -z "$BRIDGES" ]]; then
        v=$(tui input "No bridges found on this host. Network bridge:" "$VM_BRIDGE") && VM_BRIDGE=$v
      else
        v=$(tui menu "Network bridge the VM connects to:" "$VM_BRIDGE" "$(awk '{ print $1 "\t" $1 }' <<<"$BRIDGES")") && VM_BRIDGE=$v
      fi ;;
    ip)
      if v=$(tui menu "How does the VM get its IP address?" "$([[ "$VM_IP" == dhcp ]] && echo dhcp || echo static)" \
          $'dhcp\tDHCP (your router hands one out)\nstatic\tStatic address...'); then
        if [[ "$v" == dhcp ]]; then
          VM_IP=dhcp
        elif v=$(tui input "Static IP address with its prefix length, e.g. 192.168.1.50/24:" "$([[ "$VM_IP" != dhcp ]] && echo "$VM_IP")"); then
          VM_IP=$v
          [[ -n "$VM_GW" ]] || VM_GW=$(host_gateway) || VM_GW=""
        fi
      fi ;;
    gw)
      v=$(tui input "Gateway for the static address:" "${VM_GW:-$(host_gateway)}") && VM_GW=$v ;;
    dns)
      v=$(tui input "DNS server:" "$VM_DNS") && VM_DNS=$v ;;
    sshkey)
      items=$( { ssh_key_files | awk '{ print $0 "\t" $0 }'; printf '@other\tAnother file...\n'; } )
      if v=$(tui menu "SSH public key(s) to let in as root. Required: SSH never accepts passwords." "${VM_SSH_KEY:-@other}" "$items"); then
        case $v in
          @other) v=$(tui input "Path to a file with your SSH public key(s):" "$VM_SSH_KEY") && VM_SSH_KEY=$v ;;
          *) VM_SSH_KEY=$v ;;
        esac
      fi ;;
    tskey)
      v=$(tui input "Tailscale auth key (optional). Make a one-off, non-reusable key in the Tailscale admin console; it is used once and destroyed. Leave empty to run 'tailscale up' in the box yourself." "" secret) && VM_TSKEY=$v ;;
    rc)
      if tui_yesno "Turn on Remote Control? Anyone signed in to your Claude account can then drive this box (as its unprivileged claude user) from the Claude app. It starts once you run 'claude auth login' in the box." "$VM_RC"; then VM_RC=y; else VM_RC=n; fi ;;
  esac
  return 0
}

# ask_config — the same settings as plain questions, one at a time.
ask_config() {
  local i def pick name type free total bad confirm
  echo -e "${BOLD}VM Configuration${NC}"
  echo "─────────────────────────────────────────────────"
  read -rp "VM ID [$NEXT_ID]: " VM_ID; VM_ID="${VM_ID:-$NEXT_ID}"
  read -rp "Hostname [claudebox]: " VM_HOSTNAME; VM_HOSTNAME="${VM_HOSTNAME:-claudebox}"

  read -rsp "Root password (Proxmox console only; SSH is key-only): " VM_PASSWORD; echo ""
  read -rsp "Confirm root password: " pick; echo ""
  [[ "$VM_PASSWORD" == "$pick" ]] || error "Passwords do not match."

  read -rp "CPU cores [$VM_CORES]: " pick; VM_CORES="${pick:-$VM_CORES}"
  read -rp "RAM in MB [$VM_RAM]: " pick; VM_RAM="${pick:-$VM_RAM}"
  read -rp "Disk size in GB [$VM_DISK]: " pick; VM_DISK="${pick:-$VM_DISK}"

  # Storage: picked from what this host has, most free space first.
  if [[ -n "$STORAGES" ]]; then
    echo "Storage for the VM's disk:"
    i=0; def=1
    while IFS=$'\t' read -r name type free total; do
      i=$(( i + 1 ))
      printf '  %d) %-20s %-10s %9s free of %s\n' "$i" "$name" "$type" "$(gib "$free")" "$(gib "$total")"
      [[ "$name" == "$VM_STORAGE" ]] && def=$i
    done <<<"$STORAGES"
    read -rp "Storage [$def]: " pick; pick="${pick:-$def}"
    if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= i )); then
      VM_STORAGE=$(sed -n "${pick}p" <<<"$STORAGES" | cut -f1)
    else
      VM_STORAGE=$pick
    fi
  else
    read -rp "Storage [$VM_STORAGE]: " pick; VM_STORAGE="${pick:-$VM_STORAGE}"
  fi

  if [[ -z "$SNIP_STORES" ]]; then
    echo "No storage can hold snippets, where the VM's cloud-init config (hostname, SSH public key) is kept."
    read -rp "Add 'snippets' to the content types of storage 'local'? (Y/n): " pick
    [[ "$pick" =~ ^[Nn]$ ]] && error "A snippets storage is needed. Enable it under Datacenter > Storage, then run again."
    enable_snippets_on_local || error "Could not enable snippets on 'local'."
  else
    read -rp "Snippets storage [$VM_SNIP] ($(xargs <<<"$SNIP_STORES")): " pick; VM_SNIP="${pick:-$VM_SNIP}"
  fi

  read -rp "Network bridge [$VM_BRIDGE]${BRIDGES:+ ($(xargs <<<"$BRIDGES"))}: " pick; VM_BRIDGE="${pick:-$VM_BRIDGE}"
  read -rp "IP address (DHCP or x.x.x.x/xx) [dhcp]: " VM_IP; VM_IP="${VM_IP:-dhcp}"
  if [[ "$VM_IP" != "dhcp" ]]; then
    def=$(host_gateway) || def=""
    read -rp "Gateway${def:+ [$def]}: " VM_GW; VM_GW="${VM_GW:-$def}"
  fi
  read -rp "DNS server [$VM_DNS]: " pick; VM_DNS="${pick:-$VM_DNS}"
  read -rp "SSH public key file (required)${VM_SSH_KEY:+ [$VM_SSH_KEY]}: " pick; VM_SSH_KEY="${pick:-$VM_SSH_KEY}"
  read -rsp "Tailscale auth key (optional, one-off; Enter to skip): " VM_TSKEY; echo ""
  read -rp "Turn on Remote Control (Claude app; anyone on your Claude account can drive the box)? (y/N): " pick
  [[ "$pick" =~ ^[Yy]$ ]] && VM_RC=y || VM_RC=n

  # The same checks the full-screen form runs.
  bad=$(problems)
  [[ -z "$bad" ]] || error "${bad//$'\n'/$'\n'        }"

  print_config
  read -rp "Proceed? (y/N): " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }
}

# ── cloud-init user-data (no secrets) ───────────────────────────────────────
# Only what first boot needs: hostname, your SSH public key for root, and the
# QEMU guest agent the rest of the install runs through. The root password and
# the Tailscale key never go here: the snippet stays on the host and is served
# to the VM on its cloud-init drive for as long as the VM exists.
write_userdata() {
  local path key
  SNIPPET="claudebox-${VM_ID}-user.yaml"
  path=$(pvesm path "$VM_SNIP:snippets/$SNIPPET") || error "Could not resolve a path on storage '$VM_SNIP' for the snippet."
  mkdir -p "$(dirname "$path")"
  {
    echo "#cloud-config"
    echo "# Managed by claudebox for VM $VM_ID. Public data only."
    echo "hostname: $VM_HOSTNAME"
    echo "manage_etc_hosts: true"
    echo "users: []"                 # no default 'ubuntu' user: root, by key only
    echo "disable_root: false"
    echo "ssh_pwauth: false"
    echo "ssh_authorized_keys:"
    while IFS= read -r key; do
      key=${key//\\/\\\\}; key=${key//\"/\\\"}
      echo "  - \"$key\""
    done <<<"$(ssh_keys_in "$VM_SSH_KEY")"
    echo "package_update: true"
    echo "packages: [qemu-guest-agent, git, ca-certificates]"
    echo "runcmd:"
    echo "  - [systemctl, enable, --now, qemu-guest-agent]"
  } > "$path"
  chmod 0644 "$path"
}

# ── Create the VM ───────────────────────────────────────────────────────────
create_vm() {
  local ipcfg="ip=dhcp"
  [[ "$VM_IP" == dhcp ]] || ipcfg="ip=$VM_IP,gw=$VM_GW"
  info "Creating VM $VM_ID..."
  # CPU type: Proxmox's own default for new VMs. qm create's built-in default
  # (kvm64) lacks SSE4.2, which Claude Code's runtime (Bun) requires.
  qm create "$VM_ID" --name "$VM_HOSTNAME" --tags claudebox \
    --ostype l26 --machine q35 --cpu x86-64-v2-AES --cores "$VM_CORES" --memory "$VM_RAM" \
    --scsihw virtio-scsi-single --net0 "virtio,bridge=$VM_BRIDGE,firewall=1" \
    --serial0 socket --vga serial0 --agent enabled=1 --onboot 1
  VM_CREATED=1
  info "Importing the verified image as the VM's disk..."
  qm set "$VM_ID" --scsi0 "$VM_STORAGE:0,import-from=$IMG_PATH,discard=on,ssd=1,iothread=1" >/dev/null
  qm resize "$VM_ID" scsi0 "${VM_DISK}G" >/dev/null
  qm set "$VM_ID" --ide2 "$VM_STORAGE:cloudinit" --boot order=scsi0 \
    --ipconfig0 "$ipcfg" --nameserver "$VM_DNS" \
    --cicustom "user=$VM_SNIP:snippets/$SNIPPET" >/dev/null
  success "VM $VM_ID created."
}

# Proxmox firewall for the VM: inbound SSH, ping and Tailscale's direct-path
# UDP port only; everything the VM starts itself is allowed back in. It takes
# effect only while the datacenter firewall is enabled.
write_firewall() {
  cat > "/etc/pve/firewall/${VM_ID}.fw" <<'FW'
# Managed by claudebox.
[OPTIONS]
enable: 1
policy_in: DROP
policy_out: ACCEPT
dhcp: 1
ndp: 1

[RULES]
IN SSH(ACCEPT)
IN Ping(ACCEPT)
IN ACCEPT -p udp -dport 41641 # Tailscale direct connections
FW
  if pvesh get /cluster/firewall/options --output-format json 2>/dev/null \
       | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("enable") else 1)' 2>/dev/null; then
    success "VM firewall on: inbound SSH, ping and Tailscale only."
  else
    warn "VM firewall rules written, but the datacenter firewall is off, so they do nothing yet."
    warn "  Turn it on under Datacenter > Firewall > Options (check your host's own rules first)."
  fi
}

# ── Guest agent helpers ─────────────────────────────────────────────────────
# gexec [-i] [-t secs] -- cmd args... — run a command in the VM through the
# QEMU guest agent; prints its output, returns its exit code. -i forwards this
# script's stdin to it (how secrets get in: never as arguments or files on the host).
gexec() {
  local stdin=0 t=60 json
  while [[ "${1:-}" != -- ]]; do
    case $1 in -i) stdin=1 ;; -t) t=$2; shift ;; esac
    shift
  done
  shift
  json=$(qm guest exec "$VM_ID" --timeout "$t" --pass-stdin "$stdin" -- "$@") || return 1
  python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
sys.stdout.write(d.get("out-data", ""))
sys.stderr.write(d.get("err-data", ""))
sys.exit(d.get("exitcode", 1) if d.get("exited") else 124)' <<<"$json"
}

wait_for_agent() {
  local tries=0
  info "Waiting for first boot (cloud-init installs the guest agent; a few minutes)..."
  until qm guest cmd "$VM_ID" ping &>/dev/null; do
    tries=$(( tries + 1 ))
    (( tries < 120 )) || error "The VM's guest agent did not come up within 10 minutes.
        Look at the boot on the VM's console: qm terminal $VM_ID (Ctrl-O to leave)"
    sleep 5
  done
  gexec -t 900 -- cloud-init status --wait >/dev/null || warn "cloud-init reported a problem; continuing."
  success "VM is up."
}

# guest_ip — the VM's first LAN IPv4 address, from the guest agent.
guest_ip() {
  qm guest cmd "$VM_ID" network-get-interfaces 2>/dev/null | python3 -c '
import json, sys
for i in json.load(sys.stdin):
    if i.get("name", "").startswith(("lo", "docker", "br-", "veth", "tailscale")):
        continue
    for a in i.get("ip-addresses", []):
        if a.get("ip-address-type") == "ipv4" and not a["ip-address"].startswith("169.254."):
            print(a["ip-address"]); sys.exit()' 2>/dev/null || true
}

# ── Bootstrap: secrets in over stdin, clone claudebox, run converge ─────────
bootstrap_vm() {
  info "Setting the root password (console only)..."
  printf 'root:%s\n' "$VM_PASSWORD" | gexec -i -- chpasswd >/dev/null \
    || warn "Could not set the root password. Set it on the console: qm terminal $VM_ID"
  gexec -- install -d -m 0700 /etc/claudebox >/dev/null
  if [[ -n "$VM_TSKEY" ]]; then
    printf '%s' "$VM_TSKEY" | gexec -i -- sh -c 'umask 077; cat > /etc/claudebox/tailscale-authkey' >/dev/null \
      || warn "Could not hand over the Tailscale key; run 'tailscale up' in the box."
  fi

  info "Cloning claudebox @ $BRANCH into the VM..."
  gexec -t 300 -- rm -rf "$CHECKOUT" >/dev/null
  gexec -t 300 -- git clone --depth 1 --branch "$BRANCH" "$REPO" "$CHECKOUT" >/dev/null \
    || error "Failed to clone $REPO ($BRANCH) into the VM."
  gexec -- sh -c 'printf "REPO=%s\nBRANCH=%s\nCHECKOUT=%s\n" "$1" "$2" "$3" > /etc/claudebox/install.conf' _ \
    "$REPO" "$BRANCH" "$CHECKOUT" >/dev/null

  # converge takes several minutes, longer than a guest-agent call should wait:
  # run it as a transient unit and follow its log.
  info "Running converge (this takes a while; its log follows)..."
  gexec -- systemd-run --unit=claudebox-bootstrap --setenv=HOME=/root --setenv=LANG=C.UTF-8 --property=StandardOutput=append:/var/log/claudebox-bootstrap.log \
    --property=StandardError=append:/var/log/claudebox-bootstrap.log "$CHECKOUT/guest/converge.sh" >/dev/null \
    || error "Could not start converge in the VM."
  local seen=0 state out n
  while :; do
    sleep 10
    out=$(gexec -- sh -c 'tail -n +"$1" /var/log/claudebox-bootstrap.log' _ "$(( seen + 1 ))" 2>/dev/null) || out=""
    if [[ -n "$out" ]]; then
      n=$(printf '%s' "$out" | grep -c '' || true)
      seen=$(( seen + n ))
      printf '%s\n' "$out" | sed 's/^/    /'
    fi
    state=$(gexec -- systemctl is-active claudebox-bootstrap 2>/dev/null || true)
    case $state in
      active*|activating*) ;;
      failed*) warn "Converge reported errors; see /var/log/claudebox-bootstrap.log in the box and run 'claudebox-doctor'."; break ;;
      *) success "Converge finished."; break ;;
    esac
  done

  if [[ "$VM_RC" == y ]]; then
    gexec -- systemctl enable claude-remote-control >/dev/null 2>&1 \
      && success "Remote Control enabled; it starts once you run 'claude auth login' in the box." \
      || warn "Could not enable Remote Control; run 'systemctl enable --now claude-remote-control' in the box."
  fi
}

# ── Write Proxmox Notes ─────────────────────────────────────────────────────
write_notes() {
  local notes
  notes=$(cat <<'EOF'
# 🤖 claudebox (Claude Code VM)

**SSH (key only, as claude):** `ssh claude@__IP__`, or over Tailscale: `ssh claude@__HOST__`
**Root:** Proxmox console or `qm terminal __ID__` only (root password); no root SSH

## Phone (Remote Control)
As claude: `claude auth login`, then `systemctl start claude-remote-control`
(if it was not enabled at install: as root on the console, `systemctl enable --now claude-remote-control`).
Open the Claude app: the session is named `__HOST__`. Renew the login monthly.

## Update & health
- Self-updates nightly at 4 AM from the claudebox repo (stable branch), and
  applies Ubuntu security updates daily.
- `claudebox-update` — full update now. Log: `/var/log/claudebox-update.log`
- `claudebox-doctor` — health check

---
_IP above is the address at deploy time; on DHCP it may change._
EOF
)
  notes=${notes//__IP__/${VM_ADDR:-<vm-ip>}}
  notes=${notes//__HOST__/$VM_HOSTNAME}
  notes=${notes//__ID__/$VM_ID}
  if qm set "$VM_ID" --description "$notes" >/dev/null 2>&1; then
    success "Wrote VM notes to the Proxmox UI."
  else
    warn "Could not set VM notes (non-fatal)."
  fi
}

# ── Print Summary ───────────────────────────────────────────────────────────
print_summary() {
  echo ""
  echo -e "${GREEN}${BOLD}╔══════════════════════════════════════════════════╗${NC}"
  echo -e "${GREEN}${BOLD}║                claudebox is ready                ║${NC}"
  echo -e "${GREEN}${BOLD}╚══════════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "  ${BOLD}VM:${NC}        $VM_ID ($VM_HOSTNAME)"
  echo -e "  ${BOLD}IP:${NC}        ${VM_ADDR:-unknown, see the Summary page of the VM}"
  echo -e "  ${BOLD}Resources:${NC} ${VM_CORES} CPU / $(( VM_RAM / 1024 )) GB RAM / ${VM_DISK} GB disk"
  echo ""
  echo -e "  ${BOLD}Next:${NC}"
  echo -e "    1. SSH in:            ${CYAN}ssh claude@${VM_ADDR:-<vm-ip>}${NC}  (root has no SSH; it has the console)"
  echo -e "    2. Log in to Claude:  ${CYAN}claude auth login${NC}"
  if [[ "$VM_RC" == y ]]; then
    echo -e "    3. Start Remote Control: ${CYAN}systemctl start claude-remote-control${NC}, then open the Claude app"
  else
    echo -e "    3. For your phone:    ${CYAN}systemctl enable --now claude-remote-control${NC} (as root, on the console)"
  fi
  [[ -n "$VM_TSKEY" ]] || echo -e "    4. Remote SSH:        ${CYAN}tailscale up${NC} (once, as root, on the console)"
  echo ""
  echo -e "  ${BOLD}Updates:${NC} nightly from ${BRANCH}. Now: ${CYAN}claudebox-update${NC}   Health: ${CYAN}claudebox-doctor${NC}"
  echo ""
}

# ── Main ────────────────────────────────────────────────────────────────────
main() {
  [[ "${1:-}" == --plain ]] && CLAUDEBOX_TUI=0
  header
  preflight
  get_config
  get_image
  write_userdata
  create_vm
  write_firewall
  info "Starting VM $VM_ID..."
  qm start "$VM_ID"
  wait_for_agent
  bootstrap_vm
  VM_ADDR=$(guest_ip)
  write_notes
  print_summary
}

main "$@"
