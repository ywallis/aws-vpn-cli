# aws-vpn-cli (headless)

Connect a headless box to an AWS Client VPN endpoint that uses **SAML**
authentication. The official AWS VPN Client is GUI-only and needs a local
browser; this uses open-source OpenVPN plus a small patch instead, and completes
the SAML step through an SSH-forwarded callback so no browser is needed *on the
box*.

Derived from [samm-git/aws-vpn-client](https://github.com/samm-git/aws-vpn-client)
(MIT — see `LICENSE`). The Go callback server is replaced by a Python one, and
the connect script is adapted for headless use.

## Contents

| File | Purpose |
|------|---------|
| `setup.sh` | Everything: dependency check → import `.ovpn` → build patched OpenVPN → optional passwordless rule |
| `openvpn-v2.6.12-aws.patch` | Buffer-size patch so the multi-KB SAMLResponse isn't truncated |
| `saml_server.py` | Listens on `127.0.0.1:35001`: `GET /` redirects to the IdP, then captures the POSTed `SAMLResponse` |
| `aws-connect.sh` | Connect wrapper: fetch SAML URL → wait for auth → bring up tunnel |
| `vpn-updown.sh` | openvpn up/down hook: apply pushed DNS to systemd-resolved, revert on disconnect |
| `vpn-phase2.sh` | Root-side connect step, argument-validated; target of the optional NOPASSWD rule |
| `install-nopasswd.sh` | One-time sudo installer for passwordless activation (see below) |
| `vpn.conf.example` | Template for `vpn.conf` (endpoint CA chain + `verify-x509-name`) |
| `vpn.env.example` | Template for `vpn.env` (endpoint host / port / proto) |

Endpoint-specific files (`vpn.conf`, `vpn.env`) and the machine-specific
`openvpn` binary are **not** committed — `./setup.sh` generates all three.

## Setup

Download your AWS Client VPN profile (the `.ovpn` file) from the AWS console,
then, on a fresh Ubuntu/Debian box:

```sh
git clone <this-repo> && cd aws-vpn-cli
./setup.sh ~/Downloads/downloaded-client-config.ovpn
```

That checks dependencies (offering to `apt-get` what's missing), derives
`vpn.conf` and `vpn.env` from the profile, builds the patched openvpn, and
offers to set up [passwordless activation](#passwordless-activation-optional).

It is idempotent, so re-running is safe and cheap — the build is skipped unless
the openvpn version or the patch actually changed:

```sh
./setup.sh                 # re-check deps / rebuild if stale, keep current config
./setup.sh new-profile.ovpn  # switch endpoints (the old vpn.conf/env are kept as .bak)
./setup.sh --rebuild       # force a rebuild
./setup.sh -y profile.ovpn # non-interactive: apt + sudo install without prompting
```

### What it needs, if you'd rather check by hand

```sh
sudo apt-get install -y build-essential pkg-config \
  libssl-dev liblzo2-dev libcap-ng-dev
```

`libcap-ng-dev` is not optional — openvpn's `configure` hard-errors without it
on Linux, and nothing in `build-essential` pulls it in.

`dig` is used to resolve the endpoint when present, but is **not** required: it
lives in `bind9-dnsutils`, which isn't installed on Ubuntu Server and cloud
images, so `aws-connect.sh` falls back to `getent`.

Notes for Ubuntu 26.04 / OpenSSL 3.5: the build passes `--disable-dco` (in-kernel
`ovpn` headers collide with the vendored ones). The OpenSSL self-signed-cert
patch shipped upstream is **not** needed here; the AWS cert chain verifies fine
against OpenSSL 3.5.

Bumping to a newer openvpn means dropping in a matching
`openvpn-v<version>-aws.patch` and changing the `VER=` line at the top of
`setup.sh`.

## Connect

1. From your laptop, forward the SAML callback port:
   ```sh
   ssh -L 35001:localhost:35001 <user>@<this-box>
   ```
2. On the box:
   ```sh
   ./aws-connect.sh
   ```
3. In your **laptop** browser, open <http://localhost:35001> — the listener
   302-redirects to your IdP's sign-in page, so this address is bookmarkable
   and never changes. (The one-time SAML URL is also printed, and copied to
   your laptop clipboard when your terminal supports OSC 52 — see below.)
   After you authenticate, the IdP redirect returns to `127.0.0.1:35001`
   (tunneled to the box) and the script finishes bringing up the tunnel. It
   holds the foreground; `Ctrl-C` disconnects.

On a desktop (a laptop running the script itself) skip the SSH forward: the
script opens the sign-in in your browser on its own.

### Staying connected

When the tunnel drops (network change, suspend, a gap longer than 60 s), the
script runs both phases again instead of exiting. The SAML assertion is
single-use, so each reconnect needs a fresh sign-in:

- **Desktop:** the browser opens by itself. While your IdP session is alive
  (for Google, while you are signed in), the sign-in completes without a
  click, so a reconnect takes a few seconds.
- **Headless:** open <http://localhost:35001> again through the forward; it
  always redirects to the current sign-in.

Failed attempts are retried after 5 s, doubling up to 60 s. `Ctrl-C` stops.

An unattended reconnect needs [passwordless activation](#passwordless-activation-optional):
without it every reconnect runs `sudo` again, and once the sudo timestamp has
expired (15 minutes by default) it stops at a password prompt.

Two openvpn options make the tunnel itself sturdier than the profile's
defaults (see `vpn-phase2.sh` for the details):

- the pushed `ping-restart 20` is ignored in favour of `--ping-exit 60`, so a
  short gap no longer costs a sign-in, and a long one exits cleanly for the
  reconnect;
- `--mssfix 1360 mtu` keeps TCP working on links with a smaller MTU (hotspots,
  tethering), where full-size packets otherwise vanish and TLS/SSH stall.

### Clipboard over SSH (OSC 52)

The script emits the SAML URL as an OSC 52 escape sequence, which most modern
terminals (iTerm2, kitty, WezTerm, Alacritty, Ghostty, Windows Terminal, foot)
translate into a write to the **local** clipboard — it works across SSH because
it is just terminal output. Unsupported terminals ignore it silently.

Inside tmux the script uses `tmux load-buffer -w` (tmux ≥ 3.2) instead, which
both fills tmux's paste buffer and asks the outer terminal to set the
clipboard. If the clipboard doesn't update, check the outer terminal supports
OSC 52 (some, like older GNOME Terminal, don't) — the tmux paste buffer
(`prefix ]`) still has the URL either way.

`aws-connect.sh` runs the final `openvpn` with `sudo` (needed to create the tun
device and routes). By default that prompts for your password; see the next
section to make it passwordless.

## Passwordless activation (optional)

To connect without typing a sudo password — without loosening anything
machine-wide — install a root-owned copy of the privileged pieces plus a
sudoers rule scoped to exactly one script. `setup.sh` offers this at the end;
to do it separately:

```sh
sudo ./install-nopasswd.sh
```

This creates two things, and nothing else:

- `/usr/local/lib/aws-vpn/` — root-owned copies of `openvpn`, `vpn.conf`,
  `vpn-updown.sh` and `vpn-phase2.sh`. Because your user can't modify these,
  the passwordless rule can't be leveraged to run arbitrary code as root.
- `/etc/sudoers.d/aws-vpn` — allows *your user only* to run
  `/usr/local/lib/aws-vpn/vpn-phase2.sh` (and nothing else) via sudo without a
  password. `vpn-phase2.sh` validates its few runtime arguments (server IP,
  port, proto, auth file) before exec'ing the installed openvpn.

`aws-connect.sh` automatically uses the installed helper when the rule is
present, and falls back to plain `sudo` (with password prompt) when it isn't.

Because the *installed* copies are what run, re-run `sudo ./install-nopasswd.sh`
after rebuilding `openvpn` or editing `vpn.conf` — `./setup.sh` does this for
you whenever it rebuilt or regenerated either one. To undo everything:

```sh
sudo ./install-nopasswd.sh --uninstall
```

## Keeping it running (tmux)

`openvpn` runs in the foreground, so it dies when its SSH session closes. The
`-L` forward is only needed for the login moment, but the `openvpn` *process*
must outlive your SSH session. Run it inside a tmux session **on the box** (a
tmux on your laptop would not help — the remote process is still tied to the
SSH session):

```sh
# from your laptop, SSH in WITH the callback forward:
ssh -L 35001:localhost:35001 <user>@<this-box>

# on the box:
tmux new -s vpn
./aws-connect.sh
# authenticate in your laptop browser; wait for "Initialization Sequence Completed"
# then detach:  Ctrl-b  d
```

The tmux server on the box is a daemon with no controlling terminal, so
`openvpn` survives once detached. You can now drop the `-L` forward and close
SSH — the VPN stays up. To manage it later:

```sh
tmux attach -t vpn        # view status; Ctrl-C inside disconnects the VPN
tmux kill-session -t vpn  # disconnect and tear down
```

Note: SAML requires a sign-in on every connect (the assertion is single-use).
On a headless box a reconnect therefore waits for you to open
<http://localhost:35001> again; see [Staying connected](#staying-connected).
