#!/bin/bash
# tljh-docker-setup users
#   Runs at every boot, before JupyterHub. Recreates the TLJH user accounts.
#   Users' homes live in a host folder mounted on /home, but their accounts live in
#   /etc/passwd inside the container, which is lost whenever the container is
#   recreated (for example by "docker compose up" after a new build). Each
#   /home/jupyter-* directory gets its account back with the same uid and gid,
#   so file ownership holds. Every user also gets a ~/share link to /share,
#   the read-only folder of files for everyone (new users get it from
#   /etc/skel; this covers users who existed before).
#
# tljh-docker-setup install
#   Runs the TLJH installer, the first time a container boots. On an existing
#   /opt/tljh the installer upgrades in place and puts back what lives
#   outside the volumes: systemd units, sudoers rules, groups.
#
# tljh-docker-setup packages
#   Runs at every boot, after the install. pip installs the requirements.txt
#   baked into the image into the users' environment, but only when it differs
#   from the one last installed there, so a plain restart costs nothing.
#
# tljh-docker-setup auth
#   Runs at every boot, after the install. With TLJH_SSH_AUTH_HOST set, makes
#   the hub check passwords against that SSH server (ssh_authenticator.py):
#   installs asyncssh into the hub, pins the server's host key, and writes a
#   jupyterhub_config.d file. With it unset, removes that file again. Restarts
#   the hub only when the file changed.
set -euo pipefail

marker=/etc/tljh-docker/installed
requirements=/etc/tljh-docker/requirements.txt
user_pip=/opt/tljh/user/bin/pip
# Kept in /opt/tljh, so it survives the container being recreated.
installed_requirements=/opt/tljh/state/tljh-docker-requirements.txt

restore_users() {
    for home in /home/jupyter-*; do
        [ -d "$home" ] || continue
        user=$(basename "$home")
        getent passwd "$user" >/dev/null && continue
        uid=$(stat -c %u "$home")
        gid=$(stat -c %g "$home")
        getent group "$gid" >/dev/null || groupadd --gid "$gid" "$user"
        useradd --uid "$uid" --gid "$gid" --home-dir "$home" --no-create-home "$user"
        echo "tljh-docker: restored user $user (uid $uid)"
    done

    for home in /home/jupyter-*; do
        [ -d "$home" ] || continue
        # Leave alone anything the user already has at ~/share.
        if [ -e "$home/share" ] || [ -L "$home/share" ]; then
            continue
        fi
        ln -s /share "$home/share"
        chown -h "$(stat -c %u:%g "$home")" "$home/share"
        echo "tljh-docker: linked ~/share for $(basename "$home")"
    done
}

install_tljh() {
    if [ -z "${TLJH_ADMIN:-}" ]; then
        echo "tljh-docker: set TLJH_ADMIN (admin user names, or name:password) and recreate the container" >&2
        exit 1
    fi

    # TLJH_ADMIN holds one or more names, split by commas or spaces. The
    # installer makes exactly these the hub's admins (users.admin), replacing
    # the list, every time a new container installs.
    local admins
    read -r -a admins <<< "${TLJH_ADMIN//,/ }"
    args=()
    for a in "${admins[@]}"; do
        args+=(--admin "$a")
    done
    [ -n "${TLJH_VERSION:-}" ] && args+=(--version "$TLJH_VERSION")
    # shellcheck disable=SC2206 # TLJH_EXTRA_ARGS is meant to be split into words
    [ -n "${TLJH_EXTRA_ARGS:-}" ] && args+=(${TLJH_EXTRA_ARGS})

    echo "tljh-docker: running the TLJH installer, this takes a few minutes"
    python3 /usr/local/share/tljh-bootstrap.py "${args[@]}"

    # Users from an earlier container get their TLJH group back now; admins
    # get jupyterhub-admins (and so sudo) again when their server next starts.
    for home in /home/jupyter-*; do
        [ -d "$home" ] || continue
        gpasswd --add "$(basename "$home")" jupyterhub-users >/dev/null
    done

    touch "$marker"
    echo "tljh-docker: TLJH is installed and running"
}

install_packages() {
    if ! grep -qvE '^[[:space:]]*(#|$)' "$requirements" 2>/dev/null; then
        echo "tljh-docker: requirements.txt lists no packages"
        return
    fi
    if cmp -s "$requirements" "$installed_requirements"; then
        echo "tljh-docker: requirements.txt unchanged, nothing to install"
        return
    fi
    if [ ! -x "$user_pip" ]; then
        echo "tljh-docker: $user_pip not found; is TLJH installed?" >&2
        exit 1
    fi

    echo "tljh-docker: installing requirements.txt into the user environment"
    "$user_pip" install --requirement "$requirements"
    cp "$requirements" "$installed_requirements"
    echo "tljh-docker: requirements.txt installed"
}

configure_auth() {
    local conf=/opt/tljh/config/jupyterhub_config.d/50-tljh-docker-ssh-auth.py
    local known=/opt/tljh/state/ssh-auth-known-hosts
    local hub_python=/opt/tljh/hub/bin/python
    local host=${TLJH_SSH_AUTH_HOST:-}
    local port=${TLJH_SSH_AUTH_PORT:-22}

    if [ -z "$host" ]; then
        if [ -e "$conf" ]; then
            rm -f "$conf"
            echo "tljh-docker: SSH login turned off, back to TLJH's own login"
            systemctl try-restart jupyterhub
        fi
        return
    fi

    # Both end up in a Python file and on command lines: allow only what a
    # host name, an IP address or a port can contain.
    if ! [[ "$host" =~ ^[A-Za-z0-9._:-]+$ ]]; then
        echo "tljh-docker: TLJH_SSH_AUTH_HOST is not a valid host name: $host" >&2
        exit 1
    fi
    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        echo "tljh-docker: TLJH_SSH_AUTH_PORT is not a number: $port" >&2
        exit 1
    fi
    if [ ! -x "$hub_python" ]; then
        echo "tljh-docker: $hub_python not found; is TLJH installed?" >&2
        exit 1
    fi

    if ! "$hub_python" -c 'import asyncssh' 2>/dev/null; then
        echo "tljh-docker: installing asyncssh into the hub environment"
        "$hub_python" -m pip install --quiet 'asyncssh>=2.14,<3'
    fi

    # The name OpenSSH files the key under: "host", or "[host]:port".
    local name=$host
    [ "$port" = 22 ] || name="[$host]:$port"

    # Write the hub config first, even if the host key step below fails, so
    # that a problem leaves logins failing rather than open to the old login.
    mkdir -p "$(dirname "$conf")"
    local new
    new=$(mktemp)
    cat > "$new" <<CONF
# Written by tljh-docker-setup at every boot, from TLJH_SSH_AUTH_* in .env.
# Edits here are overwritten; change .env and recreate the container instead.
import sys

sys.path.insert(0, "/usr/local/lib/tljh-docker")
from ssh_authenticator import SSHAuthenticator

c.JupyterHub.authenticator_class = SSHAuthenticator
c.SSHAuthenticator.server_address = "$host"
c.SSHAuthenticator.server_port = $port
c.SSHAuthenticator.known_hosts = "$known"
CONF
    if cmp -s "$new" "$conf"; then
        rm -f "$new"
    else
        chmod 644 "$new"
        mv "$new" "$conf"
        echo "tljh-docker: SSH login turned on, checked by $host port $port"
        systemctl try-restart jupyterhub
    fi

    if [ -n "${TLJH_SSH_AUTH_HOST_KEY:-}" ]; then
        # A key given in .env always wins, and replaces any earlier one.
        printf '%s %s\n' "$name" "$TLJH_SSH_AUTH_HOST_KEY" > "$known"
    elif ! ssh-keygen -F "$name" -f "$known" >/dev/null 2>&1; then
        # Trust on first use: fetch the key now, then keep it. From here on,
        # a server with a different key is refused.
        local scanned
        scanned=$(ssh-keyscan -T 10 -p "$port" "$host" 2>/dev/null | grep -v '^#' || true)
        if [ -z "$scanned" ]; then
            echo "tljh-docker: could not fetch the SSH host key of $host port $port;" \
                 "logins fail until it can be fetched (next boot) or is set in TLJH_SSH_AUTH_HOST_KEY" >&2
            exit 1
        fi
        printf '%s\n' "$scanned" >> "$known"
        echo "tljh-docker: pinned the SSH host key of $host port $port"
    fi
    chmod 644 "$known"
    echo "tljh-docker: SSH host key fingerprints for login checks (compare on the server with" \
         "ssh-keygen -lf /etc/ssh/ssh_host_rsa_key.pub, or the .pub file of the type shown):"
    ssh-keygen -lf "$known" | sed 's/^/tljh-docker:   /'
}

case "${1:-}" in
    users) restore_users ;;
    install) install_tljh ;;
    packages) install_packages ;;
    auth) configure_auth ;;
    *) echo "usage: $0 users|install|packages|auth" >&2; exit 2 ;;
esac
