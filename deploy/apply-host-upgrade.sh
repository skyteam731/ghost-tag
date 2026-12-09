#!/bin/bash
# Upgrade an existing GhostTag systemd + Nginx deployment using the files
# shipped with this release. Run as root on the server that hosts GhostTag.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
app=/opt/ghost-tag
vhost=/www/server/panel/vhost/nginx/ghost.insetext.com.conf
service=ghost-tag.service

[ "$(id -u)" = 0 ] || { echo 'Run as root.' >&2; exit 1; }
[ -x "$here/ghost-tag" ] && [ -f "$here/ghost.insetext.com.conf" ] &&
    [ -L "$app/current" ] && [ -f "$vhost" ] || { echo 'Missing release files or existing GhostTag deployment.' >&2; exit 1; }

exec 9>"$app/deploy.lock"
flock -n 9 || { echo 'Another GhostTag deployment is running.' >&2; exit 1; }
previous="$(readlink -f "$app/current")"
[ -x "$previous/ghost-tag" ] || { echo 'Previous release is unavailable.' >&2; exit 1; }
backup="$(mktemp -d "$app/rollback.XXXXXX")"
chmod 700 "$backup"
cp -a "$vhost" "$backup/nginx.conf"
printf '%s\n' "$previous" > "$backup/release"
release="$(sha256sum "$here/ghost-tag" | cut -c1-20)"
destination="$app/releases/$release"
install -d -m 0755 "$destination"
install -m 0755 "$here/ghost-tag" "$destination/ghost-tag"

rollback() {
    local status=$?
    trap - EXIT
    if [ "$status" -ne 0 ]; then
        install -m 0644 "$backup/nginx.conf" "$vhost"
        ln -sfn "$previous" "$app/current"
        systemctl restart "$service" || true
        if nginx -t; then systemctl reload nginx || true; fi
        echo "Upgrade failed. Rollback files: $backup" >&2
    fi
    exit "$status"
}
trap rollback EXIT

install -m 0644 "$here/ghost.insetext.com.conf" "$vhost"
nginx -t
ln -sfn "$destination" "$app/current"
systemctl restart "$service"
curl --fail --silent --show-error --retry 5 --retry-all-errors --max-time 5     http://127.0.0.1:8791/healthz >/dev/null
systemctl reload nginx
curl --fail --silent --show-error --max-time 12     --resolve ghost.insetext.com:443:127.0.0.1 https://ghost.insetext.com/healthz >/dev/null
trap - EXIT
printf 'GhostTag release %s is active. Previous release and Nginx configuration: %s\n' "$release" "$backup"
