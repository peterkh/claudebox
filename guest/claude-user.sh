# shellcheck shell=bash
# claudebox: the unprivileged user Claude Code runs as, and how root runs
# things as it. Sourced by converge, claudebox-update and claudebox-doctor
# (installed to /usr/local/lib/claudebox/claude-user.sh).
#
# Claude Code never runs as root: it gets its own user, with no sudo and no
# docker group (both are root-equivalent). Its Docker is rootless, in its own
# user session.

CB_USER=claude
CB_HOME=/home/claude
CB_PATH="$CB_HOME/.local/bin:$CB_HOME/.cargo/bin:$CB_HOME/go/bin:/usr/local/go/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

cb_uid() { id -u "$CB_USER" 2>/dev/null; }

# as_claude <cmd> [args...] — run a command as the claude user, in its home,
# with a clean environment (nothing of root's leaks in), its user systemd
# session and its rootless Docker.
as_claude() {
  local uid
  uid=$(cb_uid) || return 1
  ( cd "$CB_HOME" && runuser -u "$CB_USER" -- env -i \
      HOME="$CB_HOME" USER="$CB_USER" LOGNAME="$CB_USER" SHELL=/bin/bash \
      PATH="$CB_PATH" LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 TERM="${TERM:-dumb}" \
      XDG_RUNTIME_DIR="/run/user/$uid" \
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
      DOCKER_HOST="unix:///run/user/$uid/docker.sock" \
      "$@" )
}
