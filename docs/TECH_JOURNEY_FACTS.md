# Tech Journey facts: caigua-deploy and health-data on CT 201

Raw facts for the Tech Journey docs. Verified on 2026-12-12; admin-portability changes on 2026-12-13. No secrets.

## The pattern: caigua-deploy

- **What it is:** one unprivileged Debian 13 CT per app on the caigua-lab cluster (3 nodes, Proxmox VE 9.2.32).
- **Tools:** bash plus the Proxmox CLI (`pct`, `pvesr`, `pveam`, `pvesh`). No Ansible, Terraform or community scripts, and no `curl | bash`.
- **Admin machines:** the Mac (bash 3.2) and the Surface (WSL Ubuntu, bash 5). Either can run every command.
- **How it reaches the cluster:** `deploy.sh` connects by IP from a node table in `defaults.conf` (pve1 192.168.0.251, pve2 .252, pve3 .253), as `root`, with an explicit key (`ADMIN_KEY`, default `~/.ssh/id_ed25519_pve`) and `IdentitiesOnly`. No `~/.ssh/config` alias is needed.
  - `CAIGUA_SSH_TARGET_<node>` lets someone use their own alias instead.
  - `CAIGUA_ADMIN_KEY` points to a key stored elsewhere.
  - It reaches the CT through `pct exec` / `pct push`, and never scans the network.
- **Admin keys in new CTs:** `ADMIN_PUBKEYS` = this machine's `$ADMIN_KEY.pub` plus `keys/surface-admin.pub` (the Surface's key, `farid@surface-pve`, committed). Missing files are skipped, and duplicate keys are installed once.
- **Tools needed on an admin machine:** bash, ssh, curl, and jq or python3. `gh` is optional.
- **Repo:** https://github.com/The-sultan/caigua-deploy (public; published 2026-12-13, commit author is the GitHub noreply address).

### Repo layout

```
deploy.sh                    entry point
defaults.conf                cluster-wide defaults (overridable per app)
lib/common.sh                helpers: manifest validation, node/ct exec, push_file, keys, deploy key
lib/ct-bootstrap.sh          runs inside the CT: packages, user, sshd, journald, ntfy, runtime
lib/ct-deploy.sh             runs inside the CT: checkout, build, install deploy/*, timers
keys/                        public keys of the other admin machines (surface-admin.pub)
templates/                   ntfy-notify, ntfy-notify-unit, ntfy-notify@.service,
                             ntfy-notify-clear@.service, sshd-caigua.conf, journald-caigua.conf,
                             sudoers.template, app.conf.{python,node}.example
README.md                    commands, how to add an app, conventions, Orbi flow, troubleshooting
docs/TECH_JOURNEY_FACTS.md   this file
```

### Commands

`deploy.sh [--dry-run] <app-dir> <command>`:

- `create`: checks that the CTID and MAC are unused in the cluster. Downloads the template if missing. Runs `pct create` with the admin keys, creates the replication job, starts the CT, waits for the DHCP lease, then runs `bootstrap`.
- `bootstrap` (idempotent):
  - packages: ca-certificates, curl, git, sudo, openssh, unattended-upgrades, sqlite3, less, procps;
  - unattended security upgrades, timezone, journald cap;
  - service user;
  - sshd: root by key only, no passwords, no MOTD;
  - ntfy notifier and a random per-CT topic;
  - runtime: uv pinned by SHA-256, or Debian nodejs.
- `deploy [ref] [--no-timers]`:
  - the per-CT read-only GitHub deploy key, generated in the CT. It is registered with `gh repo deploy-key add` when `gh` is authenticated; otherwise `deploy` prints the manual steps and stops;
  - GitHub host keys pinned from the public `https://api.github.com/meta` (curl + jq, or python3); `gh api meta` only as a fallback;
  - fetch, then a detached checkout of the ref;
  - build: `uv sync --frozen --no-dev` or `npm ci --omit=dev`;
  - installs the app's `deploy/` directory **from the checked-out ref**;
  - enables timers and services, and writes `/opt/<app>/DEPLOYED`;
  - restarts only the timers whose unit file changed in this deploy (checksum before/after install), so a new schedule takes effect; unchanged timers are left alone.
- `timers on|off`, `status`, `logs [unit] [-n N]`.
- Keys:
  - `add-key admin|mcp <pub> <label>`: an mcp key gets the app's forced-command template;
  - `remove-key <label>`.
- `push-secrets <file> <dest> [owner:group] [mode]`: contents are never printed. It goes admin machine → node temp file (0600) → `pct push` → deletes the temp file.

### Manifest: `deploy/app.conf` in the app repo

- **Fields:**
  - required: `APP CTID NODE HOSTNAME CORES MEMORY SWAP DISK MAC RUNTIME REPO SERVICE_USER`;
  - optional: `REF REPLICATE_TO REPLICATE_SCHEDULE PYTHON TIMERS=() SERVICES=()`.
- **Validation:**
  - `CTID` 200–299;
  - `MAC` matches `BC:24:11:XX:XX:XX` (Proxmox OUI, uppercase);
  - `RUNTIME` is python or node;
  - lowercase names.
- **What `deploy` installs from the app's `deploy/` directory:**

| path in the app repo | installed to | mode |
|---|---|---|
| `systemd/*` | `/etc/systemd/system/` | 0644; units removed from the repo are disabled and deleted |
| `bin/*` | `/opt/<app>/bin/` | 0755 |
| `sbin/*` | `/usr/local/sbin/` | 0755 (root wrappers) |
| `sudoers.d/*` | `/etc/sudoers.d/` | 0440, after `visudo -cf` |
| `authorized_keys.mcp` | template for `add-key mcp` | |
| `hooks/post-deploy` | run as root after install | |

### Conventions

- **IDs:** VMs 100+, CTs 200+, never reused. Existing guests: VM 100 haos (pve1), CT 200 roon (pve3), CT 201 health-data (pve2).
- **CT settings:** unprivileged, `nesting=1`, `onboot=1`, template `debian-13-standard_13.6-1_amd64.tar.zst`, `vmbr0`, DHCP, timezone America/Montevideo, tags `caigua-deploy;<app>`. No High Availability. ZFS replication to another node.
- **Paths:**

| what | path | owner / mode |
|---|---|---|
| code | `/opt/<app>/app` | git checkout, root, detached |
| venv | `/opt/<app>/venv` | |
| app commands | `/opt/<app>/bin` | |
| deployed commit | `/opt/<app>/DEPLOYED` | |
| state | `/var/lib/<app>` | service user, 0700 |
| secrets | `/etc/<app>/<app>.env` | root, 0600; units read it with `EnvironmentFile=` |
| ntfy topic | `/etc/ntfy/topic` | root, 0600 |

- **Users:**
  - root: SSH by key only;
  - one system user per app: password locked, shell `/bin/sh`, `~/.ssh` only for forced-command keys.
- **Python:** Debian's `python3` (security updates via unattended-upgrades). uv 0.13.7 is pinned by SHA-256, `UV_PYTHON_DOWNLOADS=never`.
- **Journald:** capped at 200M.

### Alerts (ntfy.sh)

- **Notifier:** `/usr/local/bin/ntfy-notify <title> <message> [priority] [tags]`. The topic goes in through `curl -K -`, never in argv.
- **Topic:** `caigua-<app>-<24 random chars>`, one per CT/app, generated at bootstrap. Never printed or committed: it was shown to the user once to subscribe.
- **Unit failures:** every app unit has `OnFailure=ntfy-notify@%n.service`, which goes through `ntfy-notify-unit`. At most one alert per unit every 6 h; state in `/var/lib/ntfy-notify`.
- **Reset on recovery (opt-in):** a unit adds `OnSuccess=ntfy-notify-clear@%n.service` (systemd 257 in Debian 13). A success removes the unit's stamp, so the next failure alerts at once.
- **Recovery message:** with `NTFY_NOTIFY_RECOVERY=1` in `/etc/ntfy/notify.conf`, a success after a failure also sends one "recovered" notification. Off by default.
- **Alerts sent from app code:** the topic arrives as a systemd credential (`LoadCredential=ntfy-topic:/etc/ntfy/topic`), so the service user can't read the file.

### Backups

- App-level, inside `/var/lib/<app>/backups`, so they travel with ZFS replication.
- No vzdump/PBS target exists yet (TODO, waiting for the storage project).

### Orbi DHCP, as executed

- The MAC was generated before first boot and checked against every guest config in the cluster.
- The user chose plain DHCP without a reservation. The CT got **192.168.0.38**.
- The Orbi serves the DHCP hostname as a short DNS name: `health-data` resolves from the Mac. `*.lan.caigua.com.uy` names do not resolve.
- **To reserve later:**
  1. Pick an address inside the pool (≤ .239; .240–.254 are the nodes).
  2. The MAC must be one the Orbi hasn't seen in the last 24 h. It remembers MAC→IP for 24 h.
  3. Apply twice, then reboot the Orbi; reservations load only after a reboot.
- Never run DHCP test tools: a single DISCOVER pollutes the Orbi's lease table.

## CT 201: health-data

### Resources and placement

| item | value |
|---|---|
| node | pve2 |
| resources | 1 vCPU, 1024 MB RAM, 512 MB swap, 8 GB rootfs on `local-zfs` |
| CT settings | unprivileged, nesting=1, onboot |
| tags | `caigua-deploy;health-data;mdi-heart-pulse` (the icon tag was added by the user) |
| MAC | `BC:24:11:67:DA:1E` |
| IP | 192.168.0.38 (DHCP, no reservation) |
| DNS name | `health-data` |
| replication | job `201-0` → pve1, every 15 min (`*/15`) |
| service user | `health` |
| deployed | `main` at 5eeafcd |

### Timers and schedules

- **`health-data-scheduled.timer`:** `*:00,30`, Persistent. Runs `health-data sync --all --quiet`.
  - The per-source windows stay in the app (`config/sync.toml`): Oura, Concept2 and Withings every 4 h off-peak; Garmin's 19:00 fallback only on days without a Garmin sync.
  - It replaces the Mac's single launchd job.
- **`health-data-freshness.timer`:** 21:00.
  - Oura and Garmin need a successful sync in the last 26 h.
  - Concept2 and Withings: only error, `auth_required` and `rate_limited` statuses are reported.
- **`health-data-backup.timer`:** 03:30. SQLite online backup, `PRAGMA integrity_check` on the copy, journal mode DELETE, 14 days kept.
- **On demand:** `health-data-sync@<oura|concept2|garmin|withings|all>.service`, started by `/usr/local/sbin/health-data-ondemand`.
  - Allowlisted sources only; `sudo` grants the `health` user only this wrapper.
  - Each instance: `TimeoutStartSec=180`. Exit 75 means busy.
  - A sync survives an SSH disconnect (verified).
- **Unit hardening:** `NoNewPrivileges`, `ProtectSystem=strict`, `ReadWritePaths=/var/lib/health-data`, `ProtectHome`, `PrivateTmp`, `UMask=0077`, `Nice=10`. Every directive works in the unprivileged CT; nothing was dropped.
- **Logs:** journald only (`HEALTH_DATA_LOG=stderr` / `JOURNAL_STREAM`), secrets redacted, httpx/httpcore at WARNING.

### How Claude Desktop reaches the MCP

- **Transport:** stdio over SSH: `ssh -T -o BatchMode=yes -o ServerAliveInterval=30 -o IdentitiesOnly=yes -i <key> health@192.168.0.38`.
- **Key restrictions:** each client has its own key, installed with `command="/opt/health-data/bin/mcp-stdio",restrict,from="192.168.0.0/24"`. No shell, no PTY, no port forwarding (verified).
- **Keys:**

| label | client | key | config file |
|---|---|---|---|
| `mac-transition` | Mac | `~/.ssh/id_ed25519_health_mcp` | `~/Library/Application Support/Claude/claude_desktop_config.json` |
| `surface` | Surface (Windows, Claude Desktop Store build 19.9903) | `%USERPROFILE%\.ssh\id_ed25519_health_mcp`, used with Windows' own `C:\Windows\System32\OpenSSH\ssh.exe` | `%LOCALAPPDATA%\Claude-Data\claude_pzs8sxrjxfjjc\claude_desktop_config.json` |

- **Surface notes:**
  - WSL's keys aren't visible to Claude Desktop, hence the separate key on the Windows side.
  - The config location was found through `%LOCALAPPDATA%\Claude\logs\main.log`. The usual `%APPDATA%\Claude` and the `Packages\...\LocalCache` paths are not read by this build.
- **Host key:** pinned from inside the CT, not trust-on-first-use. `SHA256:Juvh8g2mUv4ZODbTOPxKbR7rxBD3G7gsbIVVNBffKDs`.
- **Moving a chat between machines:** a chat uses the local MCP servers of one device. To continue a chat on the other machine, use "Link this session to this device".
- **`request_sync`:** same contract as on the Mac (tested). A subset of sources runs as sequential per-source units and the results are merged.

### Auth flows (run from the admin machine)

- Oura: `ssh -t -L 8765:127.0.0.1:8765 root@health-data health-data-auth oura`
- Withings: `ssh -t -L 8765:127.0.0.1:8765 root@health-data health-data-auth withings`
- Garmin: `ssh -t root@health-data health-data-auth garmin`. Password via getpass, never stored or logged; tokens go to `/var/lib/health-data/garmin-tokens`.
- An `auth_required` status triggers an ntfy alert that includes the exact command.

### Cutover (2026-12-12, 15:00–15:05)

1. Stopped the Mac's syncs: launchd job `local.health-data.sync` booted out, and `sync.lock` checked free.
2. Took a DB snapshot (`.backup`) and moved it with the token files, the Garmin token store, the Garmin fit/raw cache and `.env`, as one tar through `push-secrets`, extracted as `health` with umask 077.
3. Verified the copy:
   - 109 files identical by SHA-256;
   - 31/31 tables with identical row counts;
   - `integrity_check` ok on both sides.
4. Renamed on the Mac: `tokens` and `~/.garminconnect` → `*.migrated-2026-12-12`. The DB was left untouched for the 2-week rollback window.
5. First syncs from the CT, one per source: all ok.
   - Withings refresh token rotated and persisted in the CT.
   - Oura and Garmin access tokens were still valid, so no refresh was due.
6. Timers enabled.

### Rollback

- Procedure: `health-data/docs/ROLLBACK.md`, under 10 minutes. Steps:
  1. Timers off; wait until no sync is running.
  2. Snapshot the CT's DB, tokens and Garmin cache, and pull them to the Mac.
  3. Shut down the CT and set `onboot=0`.
  4. Restore the data on the Mac and `launchctl bootstrap` the job.
  5. Restore the Claude Desktop config backup.
- Tokens come from the CT, not from the renamed Mac copies, because the refresh tokens are single-use and the Mac copies are stale.
- Fallback if the CT is lost: restore the renamed copies and run a new Withings auth.
- First option if pve2 is down: start the replica on pve1 (move `201.conf`).

## Deviations from the prompt, and why

- **Python 3.13 (Debian's) instead of 3.14:** no 3.14-only features are used, the suite passes on 3.13, and Debian's interpreter gets security updates.
- **One scheduled timer instead of one per source:** the Mac had one launchd job, and the per-source windows already live in the app.
- **`request_sync` with several sources:** sequential per-source units plus a merge. Instance `all` only when every source is requested.
- **New `sync_state.last_ok_at` column** (migration core/006): the freshness check needs the last successful sync time.
- **Alert dedupe (6 h per unit):** a broken source behind a 30-min timer would otherwise page every 30 min.
- **No Orbi reservation:** the user's call. Plain DHCP; can be reserved later.
- **Debian 13 template quirk:** `ssh.socket` and `ssh.service` are both enabled, and a reload fails with "Cannot bind any address". Bootstrap disables the socket.
- **Locale:** the Mac's `LC_*` variables travel over SSH, so commands inside the CT run with `LANG=LC_ALL=C.UTF-8`.
- **Backup bug found on the CT and fixed:** the copy inherited WAL mode and left `-wal/-shm` orphans. Fixed with journal mode DELETE plus cleanup.
- **Claude Desktop config edited by Claude:** at the user's request, overriding "don't edit the config yourself". Backups were made on both machines.
- **Preflight wasn't strictly read-only:** `pveam update` was run on pve2 to refresh the template list. Disclosed to the user.

## Verified versions

| component | version |
|---|---|
| Proxmox VE | pve-manager 9.2.32 (kernel 7.0.14-30-pve) |
| Debian template | `debian-13-standard_13.6-1_amd64.tar.zst` (Debian 13.6) |
| systemd in the CT | 257.13-1~deb13u1 |
| Python | 3.13.5 (`/usr/bin/python3.13`) |
| uv | 0.13.7, SHA-256 `c5221ff41b7892bfc223543883600125f6a47fe845093e0f5bdff4f359196d83` |
| SQLite | 3.46.1 |
| health-data tests | 280 passed, 4 skipped at the backup fix (opt-in live tests; a clock-dependent test also skips near midnight) |
