# ntsm — install & test notes

Files here mirror their intended final locations. I haven't touched your
system — copy these into place yourself:

```
ntsm/lib/ntsm-common.sh      -> /usr/local/lib/ntsm/ntsm-common.sh
ntsm/bin/ntsm-launch         -> /usr/local/bin/ntsm-launch
ntsm/bin/ntsm-ctl            -> /usr/local/bin/ntsm-ctl
ntsm/libexec/ntsm-watchdog   -> /usr/local/libexec/ntsm-watchdog
ntsm/systemd/ntsm-watchdog.service -> /etc/systemd/system/ntsm-watchdog.service
```

## Install

```bash
sudo install -d /usr/local/lib/ntsm /usr/local/libexec
sudo install -m 755 ntsm/lib/ntsm-common.sh /usr/local/lib/ntsm/ntsm-common.sh
sudo install -m 755 ntsm/bin/ntsm-launch /usr/local/bin/ntsm-launch
sudo install -m 755 ntsm/bin/ntsm-ctl /usr/local/bin/ntsm-ctl
sudo install -m 755 ntsm/libexec/ntsm-watchdog /usr/local/libexec/ntsm-watchdog
sudo install -m 644 ntsm/systemd/ntsm-watchdog.service /etc/systemd/system/ntsm-watchdog.service
sudo systemctl daemon-reload
sudo systemctl enable ntsm-watchdog.service   # optional: start it at boot too
```

The three scripts look for the shared lib at `../lib/ntsm-common.sh`
relative to their own directory first (matching the layout above), falling
back to a flat `./ntsm-common.sh` next to them if you'd rather keep
everything in one directory instead.

### Sudo access

You mentioned giving yourself passwordless sudo for this specific command.
A sudoers snippet for that (adjust the username):

```
# /etc/sudoers.d/ntsm — edit with visudo -f
martin ALL=(root) NOPASSWD: /usr/local/bin/ntsm-launch, /usr/local/bin/ntsm-ctl
```

### Config file permissions

Each `/etc/wireguard/<profile>.conf` should be `chmod 600` and owned by
root — the scripts will warn (not block) if that's not the case, since it
holds `PrivateKey`/`PresharedKey` in plaintext:

```bash
sudo chown root:root /etc/wireguard/*.conf
sudo chmod 600 /etc/wireguard/*.conf
```

## What I verified already (no root/netns available in this sandbox)

- All four scripts pass `bash -n` (syntax).
- Config parsing (`parse_wg_config`) tested directly against your real
  `dadnet` config shape — correctly extracts `Address`, `DNS`, `Endpoint`,
  and picks `10.0.0.1` (the private `/32` in `AllowedIPs`) as the health
  check landmark rather than the dynamic public `Endpoint` IP.
- Found and fixed a real bug during this testing: `parse_wg_config`'s last
  line was a bare `cond && cmd` that evaluates false in the normal case,
  which under `set -e` caused the *entire calling script* to silently abort
  right after config parsing — before ever launching the app. Fixed by
  converting to an explicit `if/fi` + `return 0`. (Applied the same
  defensive `return 0` to two other functions invoked as bare statements —
  `ensure_namespace_and_ref` in `ntsm-launch` and `stop_profile_locked` in
  `ntsm-ctl` — since they're the same "called bare under `set -e`" shape.)
- `write_stripped_conf` verified to correctly strip `Address`/`DNS`
  (`PostUp`/`PostDown` too) while preserving `PrivateKey`/peer section, and
  to write the result `mode 600`.

## What you should test on the real system (can't be done from here)

Straight from the plan's testing section — do these once installed:

1. **Golden path**: `sudo ntsm-launch dadnet rustdesk` — namespace comes up,
   RustDesk connects, `sudo ntsm-ctl status dadnet` shows `namespace_up=yes`
   and a recent `last_handshake`.
2. **RustDesk regression test** (the original bug report): let a `dadnet`
   RustDesk session run for an extended period and confirm no false
   "VPN down" notification appears while it's healthy.
3. **Connection failure**: `sudo ip netns exec dadnet wg set wg-dadnet peer
   <pubkey> endpoint 127.0.0.1:1` to break the tunnel, confirm exactly one
   "down" notification within ~30-45s (not instantly), and a "recovered"
   notification after restoring the real endpoint via `sudo ntsm-ctl
   restart dadnet`.
4. **Concurrency**: launch two apps under the same profile back-to-back and
   confirm no duplicate namespace/interface errors.
5. **Stop/restart**: `sudo ntsm-ctl stop dadnet` while an app is still
   running, confirm it force-tears-down; `sudo ntsm-ctl restart dadnet`
   after editing `Endpoint` in the config for dad's new dynamic IP, confirm
   the running app keeps working uninterrupted (this is the `wg syncconf`
   path, specifically for your "IP changes, I edit the config" workflow).
6. `shellcheck` all four files if you have it installed locally — it
   wasn't available in this sandbox to run for you.

See the full plan (assessment, all identified bugs, and rationale) at:
`~/.claude/plans/home-martin-projects-ntsm-ntsm-launch-h-sprightly-star.md`
