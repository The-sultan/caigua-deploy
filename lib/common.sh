# Shared helpers for deploy.sh (sourced). Requires: APP_DIR, DRY_RUN.
# shellcheck shell=bash

if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; N=$'\e[0m'; else B= G= Y= R= N=; fi
step() { printf '%s==> %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '%s  ok%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s  !! %s%s\n' "$Y" "$*" "$N" >&2; }
die()  { printf '%serror:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o ControlMaster=auto -o ControlPersist=60
          -o "ControlPath=$HOME/.ssh/cm-caigua-%r@%h:%p")

load_manifest() {
    local dir="$1" conf="$1/deploy/app.conf"
    [[ -f $conf ]] || die "$conf not found"
    # shellcheck source=../defaults.conf
    . "$HERE/defaults.conf"
    # shellcheck disable=SC1090
    . "$conf"
    local v
    for v in APP CTID NODE HOSTNAME CORES MEMORY SWAP DISK MAC RUNTIME REPO SERVICE_USER; do
        [[ -n ${!v:-} ]] || die "$conf: $v is required"
    done
    [[ $CTID =~ ^2[0-9]{2}$ ]] || die "CTID must be 200-299 (CT convention), got $CTID"
    [[ $MAC =~ ^BC:24:11(:[0-9A-F]{2}){3}$ ]] || die "MAC must be BC:24:11:XX:XX:XX (uppercase hex), got $MAC"
    [[ $RUNTIME == python || $RUNTIME == node ]] || die "RUNTIME must be python or node"
    [[ $APP =~ ^[a-z][a-z0-9-]+$ && $SERVICE_USER =~ ^[a-z][a-z0-9-]+$ ]] || die "APP / SERVICE_USER: lowercase names only"
}

# How to reach the node: CAIGUA_SSH_TARGET_<node> (your own alias) if set, otherwise
# NODE_USER@NODE_HOST_<node> with ADMIN_KEY and IdentitiesOnly, so no ~/.ssh/config is needed.
# Sets NODE_SSH (array) and NODE_TARGET (for messages). Called once after load_manifest.
resolve_node() {
    local override="CAIGUA_SSH_TARGET_$NODE" host="NODE_HOST_$NODE"
    if [[ -n ${!override:-} ]]; then
        NODE_TARGET="${!override}"
        NODE_SSH=(ssh "${SSH_OPTS[@]}" "$NODE_TARGET")
        return 0
    fi
    [[ -n ${!host:-} ]] || die "no address for node '$NODE': set NODE_HOST_$NODE in defaults.conf (or CAIGUA_SSH_TARGET_$NODE)"
    if [[ ! -f $ADMIN_KEY ]]; then
        local msg="admin SSH key $ADMIN_KEY not found. Put the key for the Proxmox nodes there, set CAIGUA_ADMIN_KEY=/path/to/key, or set CAIGUA_SSH_TARGET_$NODE to an ssh alias"
        [[ $DRY_RUN -eq 1 ]] && warn "$msg" || die "$msg"
    fi
    NODE_TARGET="$NODE_USER@${!host}"
    NODE_SSH=(ssh "${SSH_OPTS[@]}" -i "$ADMIN_KEY" -o IdentitiesOnly=yes -l "$NODE_USER" "${!host}")
}

# Run a command on the Proxmox node (or print it with --dry-run).
node() {
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '  [dry-run] ssh %s %s\n' "$NODE_TARGET" "$*"
        return 0
    fi
    "${NODE_SSH[@]}" "$@"
}

# Run a shell snippet inside the CT.
ct() {
    # fixed locale: the admin machine's LC_*/LANG travel over SSH and don't exist in the CT
    node "pct exec $CTID -- env LANG=C.UTF-8 LC_ALL=C.UTF-8 bash -c $(printf %q "$1")"
}

node_tmp() {
    if [[ $DRY_RUN -eq 1 ]]; then echo "/tmp/caigua.XXXX"; else node "mktemp /tmp/caigua.XXXXXXXX"; fi
}

# stdin -> file on the node (mode 0600)
node_write() {
    if [[ $DRY_RUN -eq 1 ]]; then printf '  [dry-run] write stdin to %s:%s\n' "$NODE_TARGET" "$1"; cat >/dev/null; return 0; fi
    "${NODE_SSH[@]}" "umask 077; cat > $(printf %q "$1")"
}

# Copy a local file into the CT with owner and mode. Never prints the contents.
push_file() {
    local src="$1" dest="$2" owner="$3" mode="$4"
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '  [dry-run] pct push %s %s -> %s (%s %s)\n' "$CTID" "$(basename "$src")" "$dest" "$owner" "$mode"
        return 0
    fi
    local tmp; tmp="$(node_tmp)"
    node_write "$tmp" <"$src"
    # parent dir: created (root, 0755) only if missing, never re-owned
    node "pct exec $CTID -- sh -c $(printf %q "[ -d '$(dirname "$dest")' ] || install -d -m 0755 '$(dirname "$dest")'"); \
          pct push $CTID $tmp $(printf %q "$dest") --user ${owner%%:*} --group ${owner##*:} --perms $mode; \
          rc=\$?; rm -f $tmp; exit \$rc"
}

# Push a local script into the CT and run it with the named variables exported (arrays joined by spaces).
ct_script() {
    local script="$1"; shift
    local env="" v
    for v in "$@"; do
        local decl; decl="$(declare -p "$v" 2>/dev/null || true)"
        if [[ $decl == "declare -a"* ]]; then
            # bash 3.2 (macOS) has no namerefs
            local joined; eval "joined=\"\${$v[*]:-}\""
            env+="export $v=$(printf %q "$joined"); "
        else
            env+="export $v=$(printf %q "${!v:-}"); "
        fi
    done
    local name; name="/root/.caigua/$(basename "$script")"
    push_file "$script" "$name" root:root 0700
    ct "$env bash $name"
}

# authorized_keys lines for root: every ADMIN_PUBKEYS file that exists, each key once.
admin_keys_blob() {
    local f k out="" seen=" " n=0
    for f in "${ADMIN_PUBKEYS[@]}"; do
        [[ -f $f ]] || { warn "admin key $f not found; skipped"; continue; }
        k="$(read_pubkey "$f")"
        [[ $seen == *" ${k#* } "* ]] && continue        # same key listed twice
        seen+="${k#* } "
        out+="$k admin:$(basename "$f" .pub)"$'\n'
        n=$((n + 1))
    done
    [[ $n -gt 0 ]] || die "none of ADMIN_PUBKEYS exist; the CT would have no admin key"
    printf '%s' "$out"
}

# Validate and print "<type> <base64>" from a public key file (refuses private keys).
read_pubkey() {
    local f="$1"
    [[ -f $f ]] || die "public key file $f not found"
    grep -q 'PRIVATE KEY' "$f" && die "$f is a PRIVATE key; pass the .pub file"
    local n; n="$(grep -c . "$f")"
    [[ $n -eq 1 ]] || die "$f must contain exactly one key line"
    awk '{ if ($1 ~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com)$/ && $2 ~ /^AAAA/) { print $1, $2; ok=1 } }
         END { exit ok ? 0 : 1 }' "$f" || die "$f does not look like an SSH public key"
}

valid_label() { [[ $1 =~ ^[A-Za-z0-9._:-]+$ ]] || die "label must match [A-Za-z0-9._:-]+, got '$1'"; }

wait_for_network() {
    step "Waiting for the CT's DHCP lease"
    [[ $DRY_RUN -eq 1 ]] && { printf '  [dry-run] poll ip addr in CT %s\n' "$CTID"; return 0; }
    local i ip=""
    for i in $(seq 1 30); do
        ip="$(ct "ip -4 -o addr show dev eth0 scope global | awk '{print \$4}' | cut -d/ -f1" 2>/dev/null || true)"
        [[ -n $ip ]] && { ok "eth0 $ip"; return 0; }
        sleep 2
    done
    die "no IPv4 address on eth0 after 60 s"
}

# GitHub's published SSH host keys as known_hosts lines, from the unauthenticated
# https://api.github.com/meta (curl + jq, or python3 without jq); `gh api meta` only as a fallback.
github_known_hosts() {
    local meta="" out=""
    if command -v curl >/dev/null; then
        meta="$(curl -fsS -m 20 -H 'Accept: application/vnd.github+json' https://api.github.com/meta 2>/dev/null || true)"
    fi
    if [[ -n $meta ]]; then
        if command -v jq >/dev/null; then
            out="$(jq -r '.ssh_keys[] | "github.com " + .' <<<"$meta" 2>/dev/null || true)"
        elif command -v python3 >/dev/null; then
            out="$(python3 -c 'import json,sys; [print("github.com " + k) for k in json.load(sys.stdin)["ssh_keys"]]' <<<"$meta" 2>/dev/null || true)"
        fi
    fi
    if [[ -z $out ]] && command -v gh >/dev/null; then
        out="$(gh api meta --jq '.ssh_keys[] | "github.com " + .' 2>/dev/null || true)"
    fi
    grep -qE '^github\.com (ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa) AAAA' <<<"$out" \
        || die "could not get GitHub's SSH host keys (needs curl + jq or python3, or gh)"
    printf '%s\n' "$out"
}

repo_slug() { sed -E 's#^(git@github.com:|https://github.com/)##; s#\.git$##' <<<"$REPO"; }

# Per-CT read-only deploy key: generated inside the CT, public half registered with gh.
ensure_deploy_key() {
    step "Deploy key for $REPO"
    local keyfile="/root/.ssh/deploy_$APP"
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '  [dry-run] ssh-keygen %s in CT; gh repo deploy-key add (read-only)\n' "$keyfile"
        return 0
    fi
    local pub
    pub="$(ct "install -d -m 0700 /root/.ssh; [ -f $keyfile ] || ssh-keygen -q -t ed25519 -N '' -C '$HOSTNAME-ct$CTID-deploy' -f $keyfile; cat $keyfile.pub")"
    local slug; slug="$(repo_slug)"
    local body; body="$(awk '{print $2}' <<<"$pub")"
    if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
        if gh repo deploy-key list -R "$slug" 2>/dev/null | grep -q -- "${body:0:30}" \
           || gh api "repos/$slug/keys" --jq '.[].key' 2>/dev/null | grep -q -- "$body"; then
            ok "deploy key already registered on $slug"
        else
            local tmp; tmp="$(mktemp)"; printf '%s\n' "$pub" >"$tmp"
            gh repo deploy-key add "$tmp" -R "$slug" --title "$HOSTNAME (CT $CTID) read-only"
            rm -f "$tmp"
            ok "deploy key added to $slug (read-only)"
        fi
    else
        warn "gh is not authenticated. Add this READ-ONLY deploy key by hand:"
        printf '\n  GitHub -> %s -> Settings -> Deploy keys -> Add deploy key\n  Title: %s (CT %s) read-only\n  Key:   %s\n  Leave "Allow write access" unchecked, then re-run deploy.\n\n' \
            "$slug" "$HOSTNAME" "$CTID" "$pub"
        exit 3
    fi
    ct "cat > /root/.ssh/config.d-github <<'EOF'
Host github.com
    IdentityFile $keyfile
    IdentitiesOnly yes
    UserKnownHostsFile /root/.ssh/known_hosts_github
    StrictHostKeyChecking yes
EOF
grep -q 'config.d-github' /root/.ssh/config 2>/dev/null || printf 'Include /root/.ssh/config.d-github\n' >> /root/.ssh/config
chmod 0600 /root/.ssh/config /root/.ssh/config.d-github"
}
