#!/usr/bin/env bash
#
# AWS Client VPN connect (SAML), kept up until you stop it.
#   Phase 1: run patched openvpn to obtain the SAML redirect URL (no root).
#   You:     sign in at that URL (local browser, or laptop browser via
#            `ssh -L 35001:localhost:35001`).
#   Phase 2: openvpn connects with the captured SAML assertion (needs sudo).
# When the tunnel drops, both phases run again. A SAML assertion is single-use,
# so every reconnect needs a fresh sign-in; with a live IdP session in the
# browser that is one automatic redirect. Ctrl-C disconnects and stops.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

# Endpoint settings are kept out of version control. Copy vpn.env.example to
# vpn.env and set your endpoint there.
ENV_FILE="$HERE/vpn.env"
[ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE not found (copy vpn.env.example -> vpn.env)" >&2; exit 1; }
# shellcheck disable=SC1090
source "$ENV_FILE"
: "${VPN_HOST:?set VPN_HOST in vpn.env}"
PORT="${PORT:-443}"
PROTO="${PROTO:-udp}"
OVPN_BIN="$HERE/openvpn"
OVPN_CONF="$HERE/vpn.conf"
SAML_FILE="$HERE/saml-response.txt"
LISTENER="$HERE/saml_server.py"
SAML_WAIT_SECS=180
# An attempt that ends sooner than this counts as failed and is retried after a
# growing pause, so a dead network is not hammered with openvpn handshakes.
STABLE_SECS=60
MAX_BACKOFF_SECS=60

STOP=0
trap 'STOP=1' INT TERM

wait_file() {
  local f="$1" secs="${2:-60}"
  until [ "$secs" -eq 0 ] || [ -f "$f" ] || [ "$STOP" -eq 1 ]; do sleep 1; secs=$((secs-1)); done
  [ -f "$f" ]
}

# Best-effort copy to the LAPTOP clipboard. Inside tmux, load-buffer -w has
# tmux forward it to the outer terminal (tmux >= 3.2); otherwise emit OSC 52
# straight to the tty. Either way the terminal on the laptop end must support
# OSC 52 — if it doesn't, this is a silent no-op.
copy_to_clipboard() {
  if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
    printf '%s' "$1" | tmux load-buffer -w - 2>/dev/null || true
  elif [ -t 1 ] || [ -w /dev/tty ]; then
    printf '\033]52;c;%s\007' "$(printf '%s' "$1" | base64 -w0)" > /dev/tty 2>/dev/null || true
  fi
}

# On a desktop session the sign-in opens by itself, which is what makes an
# unattended reconnect possible. Over plain SSH there is no display, and the
# user opens http://localhost:35001 through the forward instead.
open_in_local_browser() {
  [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || return 1
  command -v xdg-open >/dev/null 2>&1 || return 1
  xdg-open "$1" >/dev/null 2>&1 &
}

# Resolve an A record without requiring dig: bind9-dnsutils isn't installed on
# Ubuntu Server/cloud images, and getent is part of libc so it's always there.
resolve_a() {
  local name="$1" ip=""
  if command -v dig >/dev/null 2>&1; then
    ip="$(dig +short A "$name" | grep -E '^[0-9.]+$' | head -n1)"
  fi
  [ -n "$ip" ] || ip="$(getent ahostsv4 "$name" | awk '{print $1; exit}')"
  printf '%s' "$ip"
}

listener_alive() {
  # kill -0 can succeed on a child that exited but hasn't been reaped, so ask
  # /proc for the real state.
  case "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" in
    ""|Z) return 1 ;;
    *)    return 0 ;;
  esac
}

end_attempt() {
  [ -n "${LPID:-}" ] && kill "$LPID" 2>/dev/null || true
  [ -n "${AUTH_FILE:-}" ] && rm -f "$AUTH_FILE" || true
  rm -f "$SAML_FILE"
  LPID="" AUTH_FILE=""
}
trap end_attempt EXIT

# The EXIT trap covers Ctrl-C and a closing SSH session, but not SIGKILL or a
# reboot while the tunnel is up -- and a missed cleanup leaves the captured SAML
# assertion in .auth.* on disk. Sweep what earlier runs orphaned, skipping any
# file a running process still names: openvpn keeps the path in its argv for the
# life of the connection, which can be days, so file age is not a safe proxy for
# "nobody is using this".
sweep_orphaned_auth_files() {
  local referenced f n=0
  referenced="$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n' | grep -F "$HERE/.auth." || true)"
  for f in "$HERE"/.auth.*; do
    [ -e "$f" ] || continue
    if ! printf '%s\n' "$referenced" | grep -qxF "$f"; then
      rm -f "$f" && n=$((n+1))
    fi
  done
  [ "$n" -eq 0 ] || echo ">> swept $n orphaned SAML assertion file(s)"
}

# Runs both phases once and returns when the tunnel is gone (or never came up).
connect_once() {
  rm -f "$SAML_FILE"

  # AWS keeps a session pinned to one gateway IP, so resolve a random-prefixed
  # hostname once and reuse that exact IP for both phases.
  local srv
  srv="$(resolve_a "$(openssl rand -hex 12).${VPN_HOST}")"
  [ -n "$srv" ] || { echo "ERROR: could not resolve ${VPN_HOST}" >&2; return 1; }
  echo ">> endpoint ${VPN_HOST} -> ${srv}:${PORT}/${PROTO}"

  echo ">> Phase 1: requesting SAML redirect URL ..."
  local ovpn_out
  ovpn_out="$(
    "$OVPN_BIN" --config "$OVPN_CONF" --verb 3 \
      --proto "$PROTO" --remote "$srv" "$PORT" \
      --auth-user-pass <(printf '%s\n%s\n' 'N/A' 'ACS::35001') \
      2>&1 | grep 'AUTH_FAILED,CRV1' || true
  )"
  [ -n "$ovpn_out" ] || {
    [ "$STOP" -eq 1 ] || echo "ERROR: no SAML challenge received" >&2
    return 1
  }

  # AUTH_FAILED,CRV1:R:<sid>:<state>:<url>  -- parse from the marker, not the
  # log timestamp, so this doesn't break if openvpn's log prefix changes.
  local crv vpn_sid url
  crv="${ovpn_out#*AUTH_FAILED,CRV1:}"      # -> R:<sid>:<state>:https://...
  vpn_sid="$(printf '%s' "$crv" | cut -d: -f2)"
  url="$(printf '%s' "$ovpn_out" | grep -Eo 'https://[^[:space:]]+')"
  [ -n "$url" ] || { echo "ERROR: could not parse SAML URL" >&2; return 1; }
  [ -n "$vpn_sid" ] || { echo "ERROR: could not parse VPN session id" >&2; return 1; }

  # Start the callback listener BEFORE handing the user the URL. It also gets
  # the URL so a GET on / redirects the browser to the IdP.
  python3 "$LISTENER" "$url" &
  LPID=$!
  sleep 1
  listener_alive "$LPID" || {
    echo "ERROR: SAML listener failed to start (see its message above)" >&2
    return 1
  }

  # Always show the URL: DISPLAY can be set without a usable browser (ssh -X,
  # a tmux started from a desktop), and xdg-open failing in the background
  # would then leave nothing to sign in with.
  copy_to_clipboard "$url"
  cat <<EOF

============================================================================
  Authenticate in your LAPTOP browser (SSH tunnel must be up:
    ssh -L 35001:localhost:35001 ${USER}@$(hostname -I | awk '{print $1}') )

  Easiest: open  http://localhost:35001  — it redirects to the IdP login.

  The full URL (also copied to your clipboard if your terminal supports
  OSC 52):

$url

  After signing in, the browser redirects back to 127.0.0.1:35001 and this
  script continues automatically.
============================================================================

EOF
  open_in_local_browser "$url" || true

  echo ">> waiting for SAML response (up to ${SAML_WAIT_SECS}s) ..."
  wait_file "$SAML_FILE" "$SAML_WAIT_SECS" || {
    [ "$STOP" -eq 1 ] || echo "ERROR: timed out waiting for SAML response" >&2
    return 1
  }
  echo ">> SAML response captured."

  echo ">> Phase 2: connecting ..."
  # Credentials go in a private temp file, NOT bash process substitution:
  # sudo closes inherited file descriptors, so a <(...) /dev/fd path is gone
  # before openvpn reads it. A file also keeps the SAML assertion out of argv.
  AUTH_FILE="$(mktemp "$HERE/.auth.XXXXXX")"
  chmod 600 "$AUTH_FILE"
  printf '%s\n%s\n' 'N/A' "CRV1::${vpn_sid}::$(cat "$SAML_FILE")" > "$AUTH_FILE"
  rm -f "$SAML_FILE"   # single-use assertion; already copied into AUTH_FILE

  # Prefer the root-owned helper installed by install-nopasswd.sh: its sudoers
  # rule is passwordless, so no prompt. Otherwise fall back to plain sudo.
  # Keep the tunnel options below in sync with vpn-phase2.sh.
  local phase2="/usr/local/lib/aws-vpn/vpn-phase2.sh"
  if [ -x "$phase2" ] && sudo -n -l "$phase2" >/dev/null 2>&1; then
    sudo -n "$phase2" "$srv" "$PORT" "$PROTO" "$AUTH_FILE" || true
  else
    sudo "$OVPN_BIN" --config "$OVPN_CONF" --verb 3 \
      --auth-nocache \
      --pull-filter ignore ping-restart --ping-exit 60 \
      --mssfix 1360 mtu \
      --proto "$PROTO" --remote "$srv" "$PORT" \
      --script-security 2 \
      --up "$HERE/vpn-updown.sh" --down "$HERE/vpn-updown.sh" --down-pre \
      --auth-user-pass "$AUTH_FILE" || true
  fi
}

sweep_orphaned_auth_files

backoff=0
while [ "$STOP" -eq 0 ]; do
  started=$SECONDS
  connect_once || true
  end_attempt
  [ "$STOP" -eq 0 ] || break

  if [ $((SECONDS - started)) -ge "$STABLE_SECS" ]; then
    backoff=0
  else
    backoff=$(( backoff == 0 ? 5 : backoff * 2 ))
    [ "$backoff" -le "$MAX_BACKOFF_SECS" ] || backoff=$MAX_BACKOFF_SECS
  fi
  echo ">> tunnel down; reconnecting in ${backoff}s (Ctrl-C to stop)"
  sleep "$backoff" || true
done
echo ">> stopped."
