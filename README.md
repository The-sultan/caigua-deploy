# caigua-deploy

One unprivileged Debian CT per app on the **caigua-lab** Proxmox cluster. Bash and the Proxmox
CLI only: three nodes don't justify Ansible or Terraform. No community scripts, no `curl | bash`:
everything a CT gets comes from the files in this repo and in the app's own `deploy/` directory.

```
deploy.sh [--dry-run] <app-dir> <command> [args]

  create                       template (if missing), pct create, replication job, start, bootstrap
  bootstrap                    base packages, unattended upgrades, tz, journald cap, service user,
                               sshd (root by key only), ntfy notifier, runtime (uv | nodejs)
  deploy [ref] [--no-timers]   deploy key, fetch + checkout ref, build, install deploy/*, enable timers
  timers on|off                enable --now / disable --now the manifest's TIMERS
  status                       CT state, IP, deployed commit, units, timers, failures, replication
  logs [unit] [-n N]           journal of the app's units (or one unit)
  add-key admin|mcp <pub> <label>   root key, or the app's forced-command key line
  remove-key <label>           remove a key (any role) by label
  push-secrets <file> <dest> [owner:group] [mode]   copy a file in; contents never echoed
```

`--dry-run` prints every node command instead of running it. `bootstrap` and `deploy` are
idempotent: re-running them is the normal way to converge a CT. Works with macOS's bash 3.2.

## Adding an app (about 10 lines)

1. Put a manifest in the app repo at `deploy/app.conf` (examples in `templates/`):

   ```bash
   APP="my-api"; CTID=202; NODE="pve2"; HOSTNAME="my-api"
   CORES=1; MEMORY=512; SWAP=256; DISK=4
   MAC="BC:24:11:XX:XX:XX"
   RUNTIME="python"                       # or node
   REPO="git@github.com:The-sultan/my-api.git"; REF="main"
   REPLICATE_TO="pve1"; REPLICATE_SCHEDULE="*/15"
   SERVICE_USER="myapi"
   TIMERS=(my-api-job.timer); SERVICES=(my-api.service)
   ```

2. Ship the app's machine pieces in `deploy/`; `deploy` installs them from the **checked-out
   ref**, not from your laptop:

   | path in the app repo | installed to | mode |
   |---|---|---|
   | `deploy/systemd/*` | `/etc/systemd/system/` | 0644; units removed from the repo are disabled and deleted on the next deploy |
   | `deploy/bin/*` | `/opt/<app>/bin/` | 0755 root |
   | `deploy/sbin/*` | `/usr/local/sbin/` | 0755 root (root wrappers) |
   | `deploy/sudoers.d/*` | `/etc/sudoers.d/` | 0440, validated with `visudo -cf` first |
   | `deploy/authorized_keys.mcp` | template for `add-key mcp` (`{{PUBKEY}}`, `{{LABEL}}`) | |
   | `deploy/hooks/post-deploy` | run as root after install, before timers | |

3. `./deploy.sh ../my-api create`, then `push-secrets` the env file, then `deploy`.

## Conventions

- **IDs:** VMs 100+, CTs 200+ (`CTID` must be 200–299). Never reuse an ID.
- **CT:** unprivileged, `nesting=1`, `onboot=1`, Debian 13 official template, timezone
  America/Montevideo, `vmbr0`, DHCP, tags `caigua-deploy;<app>`. No HA. ZFS replication to
  another node (`REPLICATE_TO`) is created with the CT.
- **MAC:** Proxmox OUI `BC:24:11` plus three random bytes, chosen **before first boot** and
  checked against every guest config in the cluster (`create` refuses a MAC already in use).
- **IP and DNS:** DHCP. The Orbi serves the DHCP hostname as a short DNS name (`my-api`);
  `*.lan.caigua.com.uy` names do not resolve. An address is stable while the CT keeps its
  lease. For a fixed one, reserve it on the Orbi:
  1. pick an address **inside** the DHCP pool (≤ .239; .240–.254 are the nodes);
  2. the MAC must be one the Orbi has never seen (it remembers MAC→IP for 24 h), which is
     why the MAC is chosen before first boot;
  3. Apply twice, then **reboot the Orbi**; reservations load only after a reboot.
- **Paths:** code `/opt/<app>/app` (git checkout, root-owned, detached at the deployed commit),
  Python venv `/opt/<app>/venv`, app commands `/opt/<app>/bin`, deployed commit in
  `/opt/<app>/DEPLOYED`; state `/var/lib/<app>/` (service user, 0700); secrets
  `/etc/<app>/<app>.env` (0600, loaded by units with `EnvironmentFile=`).
- **Users:** one system user per app (no password, shell `/bin/sh`, `~/.ssh` for forced-command
  keys only). Root accepts keys only; admin keys are added at `create` (`ADMIN_PUBKEYS`).
- **Code delivery:** each CT has its own read-only GitHub deploy key, generated inside the CT.
  `deploy` registers it with `gh repo deploy-key add` when `gh` is authenticated, otherwise
  it prints the exact steps and stops. GitHub's host keys are pinned from `gh api meta`.
- **Python:** Debian's `python3` (security updates via unattended-upgrades), `uv` pinned by
  version and SHA-256 in `defaults.conf`; `uv sync --frozen --no-dev`, never downloads Pythons.
- **Node:** Debian's `nodejs` + `npm ci --omit=dev`. (Not exercised by an app yet.)
- **Alerts:** `/usr/local/bin/ntfy-notify <title> <message> [priority] [tags]`, topic in
  `/etc/ntfy/topic` (0600, random, one per CT/app, never printed or committed; read with
  `ssh root@<ct> cat /etc/ntfy/topic` when you need to subscribe). Every app unit should set
  `OnFailure=ntfy-notify@%n.service`; it sends at most one alert per failed unit every 6 h
  (`NTFY_DEDUPE_MINUTES`), so a source that stays broken behind a 30-min timer doesn't page
  every 30 min (the journal still has every failure). Apps that notify from code can get the topic as a systemd
  credential (`LoadCredential=ntfy-topic:/etc/ntfy/topic`) without making the file readable.
- **Backups:** app-level (e.g. a daily SQLite `.backup` into `/var/lib/<app>/backups`), so the
  copies travel with ZFS replication. **TODO:** vzdump to a backup target once the storage
  project exists; there is no vzdump / PBS target today.
- **Journald:** capped at `JOURNAL_MAX` (default 200M).
- **Network hygiene:** the tool connects only to the node alias and, through it, to the CT. It
  never scans or probes the network.

## Troubleshooting

- **`create` refuses:** the CTID or the MAC already exists somewhere in the cluster
  (`pvesh get /cluster/resources --type vm`, `grep -ri <mac> /etc/pve/nodes`).
- **No IPv4 after start:** check the Orbi's DHCP pool isn't full; `pct exec <id> -- ip a`.
  Never run DHCP test tools; they pollute the Orbi's lease table.
- **`deploy` stops at the deploy key:** add the printed key on GitHub (read-only), re-run.
- **Host key mismatch for github.com:** GitHub rotated keys; re-run `deploy` (repins from
  `gh api meta`).
- **A unit fails under the CT but not on a VM:** unprivileged CTs can't apply some sandboxing
  (e.g. kernel tunables, device policies). Check `journalctl -u <unit>` for
  `status=226/NAMESPACE` and drop the offending directive; the app documents what it dropped.
- **Alerts don't arrive:** `ssh root@<ct> ntfy-notify test "hello"`; then check the unit has
  `OnFailure=` and `systemctl status ntfy-notify@<unit>.service`.
- **Replication errors:** `pvesr status` on the source node; a CT must keep every volume on
  ZFS for replication to work.
