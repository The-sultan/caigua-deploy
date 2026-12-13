#!/usr/bin/env bash
# Runs INSIDE the CT as root (pushed and started by `deploy.sh bootstrap`). Idempotent.
# Env: APP SERVICE_USER RUNTIME TZ JOURNAL_MAX PYTHON UV_VERSION UV_SHA256
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
say() { printf '  -- %s\n' "$*"; }

say "base packages"
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    ca-certificates curl git sudo openssh-server openssh-client unattended-upgrades sqlite3 less procps >/dev/null

say "unattended security upgrades"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
systemctl enable --now unattended-upgrades.service >/dev/null 2>&1 || true

say "timezone $TZ"
ln -sf "/usr/share/zoneinfo/$TZ" /etc/localtime
echo "$TZ" > /etc/timezone

say "journald cap $JOURNAL_MAX"
sed -i "s/^SystemMaxUse=.*/SystemMaxUse=$JOURNAL_MAX/" /etc/systemd/journald.conf.d/10-caigua.conf
systemctl restart systemd-journald

say "service user $SERVICE_USER"
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
    useradd --system --create-home --home-dir "/home/$SERVICE_USER" --shell /bin/sh \
            --comment "$APP service" "$SERVICE_USER"
fi
passwd -l "$SERVICE_USER" >/dev/null 2>&1 || true   # no password, ever
install -d -m 0700 -o "$SERVICE_USER" -g "$SERVICE_USER" "/home/$SERVICE_USER/.ssh"
touch "/home/$SERVICE_USER/.hushlogin"; chown "$SERVICE_USER:$SERVICE_USER" "/home/$SERVICE_USER/.hushlogin"

say "app paths: /opt/$APP (code, root), /var/lib/$APP (state, $SERVICE_USER 0700), /etc/$APP (secrets, root)"
[ -d "/opt/$APP" ] || install -d -m 0755 "/opt/$APP"
[ -d "/var/lib/$APP" ] || install -d -m 0700 -o "$SERVICE_USER" -g "$SERVICE_USER" "/var/lib/$APP"
[ -d "/etc/$APP" ] || install -d -m 0750 "/etc/$APP"

say "sshd: root by key only, no passwords, no MOTD"
passwd -l root >/dev/null 2>&1 || true
: > /etc/motd
# Debian 13's template enables both ssh.socket and ssh.service; a reload then fails with
# "Cannot bind any address" (the socket holds :22). Keep the plain service.
systemctl disable --now ssh.socket >/dev/null 2>&1 || true
install -d -m 0755 /run/sshd
sshd -t
systemctl enable ssh.service >/dev/null 2>&1
systemctl reload-or-restart ssh.service     # reload when running: open sessions are never touched
systemctl is-active --quiet ssh.service

say "ntfy notifier (topic in /etc/ntfy/topic, 0600; never printed)"
install -d -m 0700 /etc/ntfy
if [ ! -s /etc/ntfy/topic ]; then
    umask 077
    printf 'caigua-%s-%s\n' "$APP" "$(head -c 24 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 24)" > /etc/ntfy/topic
fi
chmod 0600 /etc/ntfy/topic
systemctl daemon-reload

case "$RUNTIME" in
python)
    say "python runtime: $("$PYTHON" --version 2>&1), uv $UV_VERSION (pinned sha256)"
    if ! /usr/local/bin/uv --version 2>/dev/null | grep -q " $UV_VERSION"; then
        tmp="$(mktemp -d)"
        curl -fsSL -o "$tmp/uv.tar.gz" \
            "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz"
        echo "$UV_SHA256  $tmp/uv.tar.gz" | sha256sum -c --quiet
        tar -xzf "$tmp/uv.tar.gz" -C "$tmp"
        install -m 0755 "$tmp"/uv-x86_64-unknown-linux-gnu/uv "$tmp"/uv-x86_64-unknown-linux-gnu/uvx /usr/local/bin/
        rm -rf "$tmp"
    fi
    /usr/local/bin/uv --version
    ;;
node)
    say "node runtime (Debian packages)"
    apt-get install -y -qq --no-install-recommends nodejs npm >/dev/null
    node --version
    ;;
esac
