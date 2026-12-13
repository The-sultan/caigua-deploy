#!/usr/bin/env bash
# Runs INSIDE the CT as root (pushed and started by `deploy.sh deploy`). Idempotent.
# Env: APP SERVICE_USER RUNTIME REPO DEPLOY_REF PYTHON ENABLE_TIMERS TIMERS SERVICES
#
# Layout: /opt/$APP/app (git checkout, detached at the deployed commit), /opt/$APP/venv (Python)
# or node_modules in the checkout (Node), /opt/$APP/bin (the app's deploy/bin), /opt/$APP/DEPLOYED.
set -euo pipefail
say() { printf '  -- %s\n' "$*"; }
ROOT="/opt/$APP"; SRC="$ROOT/app"

say "fetch $REPO"
if [ ! -d "$SRC/.git" ]; then
    git clone --quiet --no-checkout "$REPO" "$SRC"
fi
git -C "$SRC" remote set-url origin "$REPO"
git -C "$SRC" fetch --quiet --prune --tags origin
sha="$(git -C "$SRC" rev-parse --verify --quiet "origin/$DEPLOY_REF^{commit}" \
       || git -C "$SRC" rev-parse --verify --quiet "$DEPLOY_REF^{commit}")" \
    || { echo "ref '$DEPLOY_REF' not found in $REPO" >&2; exit 1; }
git -C "$SRC" -c advice.detachedHead=false checkout --quiet --force --detach "$sha"
git -C "$SRC" clean -qfdx
say "checked out $DEPLOY_REF = $sha"

case "$RUNTIME" in
python)
    say "uv sync --frozen (python: $PYTHON)"
    ( cd "$SRC" && UV_PYTHON="$PYTHON" UV_PYTHON_DOWNLOADS=never UV_PROJECT_ENVIRONMENT="$ROOT/venv" \
        UV_CACHE_DIR=/var/cache/uv UV_LINK_MODE=copy /usr/local/bin/uv sync --frozen --no-dev --quiet )
    "$ROOT/venv/bin/python" --version
    ;;
node)
    say "npm ci --omit=dev"
    ( cd "$SRC" && npm ci --omit=dev --no-audit --no-fund --silent )
    ;;
esac

D="$SRC/deploy"
installed_list="$ROOT/.installed-units"
new_list="$(mktemp)"
changed_units=" "     # unit files whose content changed in this deploy (new ones included)

sum() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

if [ -d "$D/systemd" ]; then
    say "systemd units"
    for f in "$D"/systemd/*; do
        [ -f "$f" ] || continue
        u="$(basename "$f")"; dest="/etc/systemd/system/$u"
        before="$(sum "$dest")"
        install -m 0644 "$f" "$dest"
        [ "$before" = "$(sum "$dest")" ] || changed_units="$changed_units$u "
        echo "$u" >> "$new_list"
    done
    [ "$changed_units" = " " ] && say "unit files unchanged" || say "changed unit files:${changed_units% }"
fi
# units removed from the app since the last deploy
if [ -f "$installed_list" ]; then
    while read -r u; do
        if ! grep -qx "$u" "$new_list"; then
            say "removing unit $u (no longer in deploy/systemd)"
            systemctl disable --now "$u" >/dev/null 2>&1 || true
            rm -f "/etc/systemd/system/$u"
        fi
    done < "$installed_list"
fi
mv "$new_list" "$installed_list"

if [ -d "$D/sbin" ]; then
    say "root wrappers -> /usr/local/sbin"
    for f in "$D"/sbin/*; do [ -f "$f" ] && install -m 0755 -o root -g root "$f" "/usr/local/sbin/$(basename "$f")"; done
fi
if [ -d "$D/bin" ]; then
    say "app commands -> $ROOT/bin"
    install -d -m 0755 "$ROOT/bin"
    for f in "$D"/bin/*; do [ -f "$f" ] && install -m 0755 -o root -g root "$f" "$ROOT/bin/$(basename "$f")"; done
fi
if [ -d "$D/sudoers.d" ]; then
    say "sudoers drop-ins (validated with visudo)"
    for f in "$D"/sudoers.d/*; do
        [ -f "$f" ] || continue
        visudo -cqf "$f" || { echo "sudoers file $f is invalid; not installed" >&2; exit 1; }
        install -m 0440 -o root -g root "$f" "/etc/sudoers.d/$(basename "$f")"
    done
fi

systemctl daemon-reload

if [ -x "$D/hooks/post-deploy" ]; then
    say "post-deploy hook"
    APP="$APP" SERVICE_USER="$SERVICE_USER" ROOT="$ROOT" "$D/hooks/post-deploy"
fi

for s in $SERVICES; do
    say "restart $s"
    systemctl enable "$s" >/dev/null
    systemctl restart "$s"
done
if [ "$ENABLE_TIMERS" = 1 ] && [ -n "$TIMERS" ]; then
    say "enable timers: $TIMERS"
    # shellcheck disable=SC2086
    systemctl enable --now $TIMERS >/dev/null
    # daemon-reload alone keeps an active timer on its old schedule; restart only the changed ones
    for t in $TIMERS; do
        case "$changed_units" in
            *" $t "*) say "restart $t (unit file changed)"; systemctl restart "$t" ;;
        esac
    done
else
    say "timers left as they are (--no-timers): $TIMERS"
fi

printf '%s %s %s\n' "$sha" "$DEPLOY_REF" "$(date -Is)" > "$ROOT/DEPLOYED"
say "deployed $sha"
