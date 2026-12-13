#!/usr/bin/env bash
# caigua-deploy: one unprivileged Debian CT per app on the caigua-lab Proxmox cluster.
#
#   deploy.sh [--dry-run] <app-dir> <command> [args]
#
# Commands: create | bootstrap | deploy [ref] [--no-timers] | timers on|off | status | logs [unit] [-n N]
#           add-key admin|mcp <pubkey-file> <label> | remove-key <label>
#           push-secrets <local-file> <dest> [owner:group] [mode]
#
# It talks to the Proxmox node over SSH (NODE_HOST_<node> + ADMIN_KEY from defaults.conf; no
# ~/.ssh/config alias needed) and to the CT only through `pct exec` / `pct push`. See README.md.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"

usage() { sed -n '2,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-2}"; }

DRY_RUN=0
while [[ $# -gt 0 && $1 == --* ]]; do
    case $1 in
        --dry-run) DRY_RUN=1; shift ;;
        --help) usage 0 ;;
        *) die "unknown option $1" ;;
    esac
done
[[ $# -ge 2 ]] || usage
APP_DIR="$(cd "$1" && pwd)"; CMD="$2"; shift 2
load_manifest "$APP_DIR"
resolve_node

cmd_create() {
    step "Preflight on $NODE"
    if [[ $DRY_RUN -eq 0 ]]; then
        node "pvesh get /cluster/resources --type vm --output-format json" | grep -Eq "\"vmid\":$CTID[,}]" \
            && die "CTID $CTID already exists in the cluster; refusing to create"
        node "grep -rlis '$MAC' /etc/pve/nodes/*/lxc/ /etc/pve/nodes/*/qemu-server/ || true" | grep -q . \
            && die "MAC $MAC is already used by a guest config"
        ok "CTID $CTID and MAC $MAC are free"
    fi

    step "Template $TEMPLATE"
    node "pveam list local | grep -q ' *local:vztmpl/$TEMPLATE ' || pveam download local '$TEMPLATE'"

    step "pct create $CTID ($HOSTNAME on $NODE)"
    local keys; keys="$(admin_keys_blob)"
    local tmpkeys; tmpkeys="$(node_tmp)"
    node_write "$tmpkeys" <<<"$keys"
    node "pct create $CTID 'local:vztmpl/$TEMPLATE' \
        --hostname '$HOSTNAME' --cores $CORES --memory $MEMORY --swap $SWAP \
        --rootfs '$STORAGE:$DISK' \
        --net0 'name=eth0,bridge=$BRIDGE,hwaddr=$MAC,ip=dhcp' \
        --unprivileged $UNPRIVILEGED --features '$FEATURES' --onboot $ONBOOT \
        --timezone '$TZ' --ostype debian \
        --ssh-public-keys '$tmpkeys' \
        --tags 'caigua-deploy;$APP' \
        --description 'caigua-deploy app $APP ($REPO). Managed by deploy.sh; do not edit by hand.'; \
        rm -f '$tmpkeys'"

    if [[ -n ${REPLICATE_TO:-} ]]; then
        step "Replication job $CTID-0 -> $REPLICATE_TO ($REPLICATE_SCHEDULE)"
        node "pvesr list | grep -q '^$CTID-0 ' || pvesr create-local-job $CTID-0 '$REPLICATE_TO' --schedule '$REPLICATE_SCHEDULE'"
    fi

    step "Start CT $CTID"
    node "pct start $CTID"
    wait_for_network
    cmd_bootstrap
}

cmd_bootstrap() {
    step "Bootstrap CT $CTID (base packages, user, sshd, journald, ntfy, $RUNTIME runtime)"
    push_file "$HERE/templates/ntfy-notify" /usr/local/bin/ntfy-notify root:root 0755
    push_file "$HERE/templates/ntfy-notify-unit" /usr/local/bin/ntfy-notify-unit root:root 0755
    push_file "$HERE/templates/ntfy-notify@.service" /etc/systemd/system/ntfy-notify@.service root:root 0644
    push_file "$HERE/templates/ntfy-notify-clear@.service" /etc/systemd/system/ntfy-notify-clear@.service root:root 0644
    push_file "$HERE/templates/sshd-caigua.conf" /etc/ssh/sshd_config.d/10-caigua.conf root:root 0644
    push_file "$HERE/templates/journald-caigua.conf" /etc/systemd/journald.conf.d/10-caigua.conf root:root 0644
    ct_script "$HERE/lib/ct-bootstrap.sh" \
        APP SERVICE_USER RUNTIME TZ JOURNAL_MAX PYTHON UV_VERSION UV_SHA256
    ok "bootstrap done"
}

cmd_deploy() {
    local ref="$REF" timers=1
    while [[ $# -gt 0 ]]; do
        case $1 in
            --no-timers) timers=0 ;;
            -*) die "unknown deploy option $1" ;;
            *) ref="$1" ;;
        esac
        shift
    done
    ensure_deploy_key
    step "Deploy $REPO@$ref to /opt/$APP"
    local known; known="$(github_known_hosts)"
    local tmp; tmp="$(mktemp)"; printf '%s\n' "$known" >"$tmp"
    push_file "$tmp" /root/.ssh/known_hosts_github root:root 0644
    rm -f "$tmp"
    # The app's deploy/ directory is installed from the checked-out ref inside the CT, not from
    # this machine, so what runs is exactly what is in git at that ref.
    DEPLOY_REF="$ref" ENABLE_TIMERS="$timers" ct_script "$HERE/lib/ct-deploy.sh" \
        APP SERVICE_USER RUNTIME REPO DEPLOY_REF PYTHON ENABLE_TIMERS TIMERS SERVICES
    ok "deployed"
}

cmd_timers() {
    local mode="${1:-}"
    [[ $mode == on || $mode == off ]] || die "usage: timers on|off"
    [[ ${#TIMERS[@]} -gt 0 ]] || { warn "no TIMERS in the manifest"; return; }
    if [[ $mode == on ]]; then
        ct "systemctl enable --now ${TIMERS[*]}"
    else
        ct "systemctl disable --now ${TIMERS[*]}"
    fi
    ct "systemctl list-timers --all --no-pager '$APP*'"
}

cmd_status() {
    step "CT $CTID on $NODE"
    node "pct status $CTID --verbose | grep -E '^(status|name|cpus|maxmem|maxswap|uptime):' ; pct config $CTID | grep -E '^(hostname|net0|rootfs|onboot|features|unprivileged|tags):'"
    step "Network"
    ct "hostname; ip -4 -brief addr show eth0; date '+%F %T %Z'; cat /opt/$APP/DEPLOYED 2>/dev/null || echo 'not deployed'"
    step "Units"
    ct "systemctl list-units --all --no-pager --plain '$APP*' 'ntfy-notify@*' || true"
    step "Timers"
    ct "systemctl list-timers --all --no-pager '$APP*' || true"
    step "Failed units"
    ct "systemctl --failed --no-pager --plain || true"
    step "Replication"
    node "pvesr status --guest $CTID 2>/dev/null || pvesr status | sed -n '1p;/^$CTID-/p'"
}

cmd_logs() {
    local unit="" n=100
    while [[ $# -gt 0 ]]; do
        case $1 in
            -n) n="$2"; shift ;;
            *) unit="$1" ;;
        esac
        shift
    done
    if [[ -n $unit ]]; then
        ct "journalctl --no-pager -n $n -u '$unit'"
    else
        ct "journalctl --no-pager -n $n -u '$APP*' -u 'ntfy-notify@*'"
    fi
}

cmd_add_key() {
    [[ $# -eq 3 ]] || die "usage: add-key admin|mcp <pubkey-file> <label>"
    local role="$1" file="$2" label="$3" key
    key="$(read_pubkey "$file")"
    valid_label "$label"
    local line target owner
    case $role in
        admin)
            line="$key $label"; target=/root/.ssh/authorized_keys; owner=root:root ;;
        mcp)
            local tpl="$APP_DIR/deploy/authorized_keys.mcp"
            [[ -f $tpl ]] || die "$tpl not found: this app has no MCP key template"
            line="$(sed -e "s|{{PUBKEY}}|$key|" -e "s|{{LABEL}}|$label|" "$tpl" | grep -v '^#' | grep .)"
            target="/home/$SERVICE_USER/.ssh/authorized_keys"; owner="$SERVICE_USER:$SERVICE_USER" ;;
        *) die "role must be admin or mcp" ;;
    esac
    step "Add $role key '$label'"
    local tmp; tmp="$(mktemp)"; printf '%s\n' "$line" >"$tmp"
    push_file "$tmp" "/root/.caigua/newkey" root:root 0600
    rm -f "$tmp"
    ct "set -e; d=\$(dirname '$target'); install -d -m 0700 -o '${owner%%:*}' -g '${owner##*:}' \"\$d\"; \
        touch '$target'; k=\$(awk '{for(i=1;i<=NF;i++) if (\$i ~ /^ssh-|^ecdsa-/) {print \$(i+1); exit}}' /root/.caigua/newkey); \
        grep -v -F -- \"\$k\" '$target' | grep -v -E ' $label\$' > '$target.new' || true; \
        cat /root/.caigua/newkey >> '$target.new'; rm -f /root/.caigua/newkey; \
        chown '$owner' '$target.new'; chmod 0600 '$target.new'; mv '$target.new' '$target'"
    ok "key '$label' installed in $target (replaces any key with the same label or the same key)"
}

cmd_remove_key() {
    [[ $# -eq 1 ]] || die "usage: remove-key <label>"
    valid_label "$1"
    step "Remove key '$1'"
    ct "for f in /root/.ssh/authorized_keys /home/$SERVICE_USER/.ssh/authorized_keys; do \
          [ -f \"\$f\" ] || continue; n=\$(grep -c -E ' $1\$' \"\$f\" || true); \
          if [ \"\$n\" -gt 0 ]; then grep -v -E ' $1\$' \"\$f\" > \"\$f.new\" || true; \
            chown --reference=\"\$f\" \"\$f.new\"; chmod 0600 \"\$f.new\"; mv \"\$f.new\" \"\$f\"; echo \"removed \$n from \$f\"; fi; done"
}

cmd_push_secrets() {
    [[ $# -ge 2 ]] || die "usage: push-secrets <local-file> <dest> [owner:group] [mode]"
    local src="$1" dest="$2" owner="${3:-root:root}" mode="${4:-0600}"
    [[ -f $src ]] || die "$src is not a file"
    [[ $dest == /* ]] || die "dest must be an absolute path in the CT"
    step "Push $(basename "$src") -> $dest ($owner $mode; contents not shown)"
    # create the parent only if missing (never re-own an existing state dir)
    ct "d=\$(dirname '$dest'); [ -d \"\$d\" ] || install -d -m 0750 -o root -g root \"\$d\""
    push_file "$src" "$dest" "$owner" "$mode"
    ok "pushed"
}

case $CMD in
    create) cmd_create "$@" ;;
    bootstrap) cmd_bootstrap "$@" ;;
    deploy) cmd_deploy "$@" ;;
    timers) cmd_timers "$@" ;;
    status) cmd_status "$@" ;;
    logs) cmd_logs "$@" ;;
    add-key) cmd_add_key "$@" ;;
    remove-key) cmd_remove_key "$@" ;;
    push-secrets) cmd_push_secrets "$@" ;;
    *) usage ;;
esac
