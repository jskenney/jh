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
#   Also puts /share/lib on the users' Python path, so modules there import.
#
# tljh-docker-setup auth
#   Runs at every boot, after the install. With TLJH_SSH_AUTH_HOST set, makes
#   the hub check passwords against that SSH server (ssh_authenticator.py):
#   installs asyncssh into the hub, pins the server's host key, and writes a
#   jupyterhub_config.d file. With it unset, removes that file again. Restarts
#   the hub only when the file changed. Local users, who log in with a hub
#   password instead, come from config/local-users.txt (one per line) and
#   TLJH_LOCAL_USERS (by commas); "name:password" sets a first password for a
#   local user who has none yet.
#
# tljh-docker-setup tls
#   Runs at every boot, after the install. With TLJH_TLS set, turns on TLJH's
#   HTTPS (Traefik on port 443) with the certificate in /etc/tljh-docker/tls,
#   which is the host's ./tls folder: one it makes itself (self-signed) or
#   one you put there (custom). With TLJH_TLS unset, turns HTTPS off again if
#   this step turned it on. Restarts the proxy only when something changed.
set -euo pipefail

# tljh-config checks the hub over https://127.0.0.1 once HTTPS is on: never
# send that through an outbound proxy set with https_proxy.
export no_proxy="${no_proxy:+$no_proxy,}127.0.0.1,localhost,::1"
export NO_PROXY="${NO_PROXY:+$NO_PROXY,}127.0.0.1,localhost,::1"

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

share_python_path() {
    # A .pth file in the users' environment: Python adds each folder it lists
    # to sys.path at startup, so "import demotest" finds /share/lib/demotest.py
    # in every kernel, terminal and script. Rewritten at every boot, as the
    # environment's site-packages folder moves with its Python version.
    local user_python=/opt/tljh/user/bin/python site
    [ -x "$user_python" ] || return 0
    site=$("$user_python" -c 'import sysconfig; print(sysconfig.get_path("purelib"))')
    printf '/share/lib\n' > "$site/tljh-docker-share.pth"
}

install_packages() {
    share_python_path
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

local_users_file=/etc/tljh-docker/config/local-users.txt

# Prints the local user entries, "name" or "name:password", one per line:
# those in TLJH_LOCAL_USERS (separated by commas), then the lines of
# config/local-users.txt, where passwords may hold commas and spaces.
local_user_entries() {
    local entry
    local -a entries
    IFS=, read -r -a entries <<< "${TLJH_LOCAL_USERS:-}"
    for entry in "${entries[@]}"; do
        printf '%s\n' "$entry"
    done
    if [ -f "$local_users_file" ]; then
        # Without a final newline, read would drop the last line.
        cat "$local_users_file"
        echo
    fi
}

configure_auth() {
    local conf=/opt/tljh/config/jupyterhub_config.d/50-tljh-docker-ssh-auth.py
    local known=/opt/tljh/state/ssh-auth-known-hosts
    local hub_python=/opt/tljh/hub/bin/python
    local host=${TLJH_SSH_AUTH_HOST:-}
    local port=${TLJH_SSH_AUTH_PORT:-22}

    if [ -z "$host" ]; then
        if local_user_entries | grep -qvE '^[[:space:]]*(#|$)'; then
            echo "tljh-docker: local users (local-users.txt, TLJH_LOCAL_USERS) have no effect" \
                 "without TLJH_SSH_AUTH_HOST: every user logs in with a hub password already"
        fi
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

    if [ -f "$local_users_file" ] && [ -n "$(find "$local_users_file" -perm /044)" ]; then
        echo "tljh-docker: warning: local-users.txt can be read by other users on the host;" \
             "run: chmod 600 config/local-users.txt"
    fi

    # Local users: "name" or "name:password", from local_user_entries.
    local entry name password local_names="" initial=""
    while IFS= read -r entry; do
        entry=$(printf '%s' "$entry" | sed 's/\r$//; s/^[[:space:]]*//; s/[[:space:]]*$//')
        [ -n "$entry" ] || continue
        [[ "$entry" == \#* ]] && continue
        name=${entry%%:*}
        name=$(printf '%s' "$name" | sed 's/[[:space:]]*$//')
        name=${name,,}
        if ! [[ "$name" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; then
            echo "tljh-docker: local users: not a valid user name: $name" >&2
            exit 1
        fi
        local_names+="${local_names:+, }\"$name\""
        if [[ "$entry" == *:* ]]; then
            password=${entry#*:}
            password=$(printf '%s' "$password" | sed 's/^[[:space:]]*//')
            if [ "${#password}" -lt 7 ]; then
                echo "tljh-docker: local users: the password for $name needs 7 or more characters" >&2
                exit 1
            fi
            initial+="$name:$password"$'\n'
        fi
    done < <(local_user_entries)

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
c.SSHAuthenticator.local_users = set([$local_names])
# TLJH sets these differently for its own login, and those settings would
# carry over to this subclass of it: only allowed users, admins and local
# users may log in, and a local user needs no account made in advance.
c.SSHAuthenticator.allow_all = False
c.SSHAuthenticator.create_users = True
c.SSHAuthenticator.dbm_path = "/opt/tljh/state/passwords.dbm"
CONF
    if cmp -s "$new" "$conf"; then
        rm -f "$new"
    else
        chmod 644 "$new"
        mv "$new" "$conf"
        echo "tljh-docker: SSH login turned on, checked by $host port $port"
        if [ -n "$local_names" ]; then
            echo "tljh-docker: local users, with hub passwords: ${local_names//\"/}"
        fi
        systemctl try-restart jupyterhub
    fi

    if [ -n "$initial" ]; then
        # First passwords, only for local users who have none yet: a password
        # a user changed later is never put back. Passed in the environment,
        # not on a command line that other processes could read.
        TLJH_DOCKER_INITIAL=$initial "$hub_python" - <<'PY'
import dbm
import os

import bcrypt

with dbm.open("/opt/tljh/state/passwords.dbm", "c", 0o600) as db:
    for line in os.environ["TLJH_DOCKER_INITIAL"].splitlines():
        name, password = line.split(":", 1)
        if name.encode() not in db:
            db[name] = bcrypt.hashpw(password.encode(), bcrypt.gensalt())
            print(f"tljh-docker: set the first password of local user {name}")
PY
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

tls_san() {
    # "a.example.org, 10.0.0.5" -> "DNS:a.example.org,IP:10.0.0.5"
    local out="" n
    for n in ${1//,/ }; do
        if [[ "$n" =~ ^[0-9.]+$ || "$n" == *:* ]]; then
            out+="${out:+,}IP:$n"
        else
            out+="${out:+,}DNS:$n"
        fi
    done
    printf '%s' "$out"
}

configure_tls() {
    local dir=/etc/tljh-docker/tls
    local cert=$dir/cert.pem key=$dir/key.pem made_here=$dir/self-signed-names
    # What this step last applied: the mode and a checksum of cert and key.
    local applied=/opt/tljh/state/tljh-docker-tls
    local mode=${TLJH_TLS:-}

    case "$mode" in
        "")
            if [ -e "$applied" ]; then
                tljh-config set https.enabled false >/dev/null
                tljh-config reload proxy >/dev/null
                tljh-config reload hub >/dev/null
                rm -f "$applied"
                echo "tljh-docker: HTTPS turned off, plain HTTP on port 80 again"
            fi
            return
            ;;
        self-signed)
            local names=${TLJH_TLS_NAMES:-tljh}
            if ! [[ "$names" =~ ^[A-Za-z0-9.:,\ _-]+$ ]]; then
                echo "tljh-docker: TLJH_TLS_NAMES may hold only host names and IP addresses: $names" >&2
                exit 1
            fi
            if [ -e "$cert" ] && [ ! -e "$made_here" ]; then
                echo "tljh-docker: $cert is not one this setup made; remove it, or use TLJH_TLS=custom" >&2
                exit 1
            fi
            if [ ! -e "$cert" ] || [ ! -e "$key" ] || [ "$(cat "$made_here")" != "$names" ]; then
                local first=${names%%,*}
                first=${first// /}
                # RSA 3072 with SHA-256: accepted in FIPS mode. Ten years, as
                # nginx trusts exactly this certificate rather than a CA.
                (umask 077 && openssl req -x509 -newkey rsa:3072 -sha256 -days 3650 -nodes \
                    -keyout "$key" -out "$cert" -subj "/CN=$first" \
                    -addext "subjectAltName=$(tls_san "$names")" 2>/dev/null)
                printf '%s' "$names" > "$made_here"
                echo "tljh-docker: made a self-signed certificate for: $names"
            fi
            ;;
        custom)
            if [ ! -s "$cert" ] || [ ! -s "$key" ]; then
                echo "tljh-docker: TLJH_TLS=custom needs cert.pem and key.pem in the tls folder" >&2
                exit 1
            fi
            rm -f "$made_here"
            ;;
        *)
            echo "tljh-docker: TLJH_TLS must be empty, self-signed or custom, not: $mode" >&2
            exit 1
            ;;
    esac

    if ! openssl x509 -noout -in "$cert" 2>/dev/null; then
        echo "tljh-docker: $cert is not a PEM certificate" >&2
        exit 1
    fi
    if [ "$(openssl x509 -noout -pubkey -in "$cert" | sha256sum)" != \
         "$(openssl pkey -pubout -in "$key" 2>/dev/null | sha256sum)" ]; then
        echo "tljh-docker: key.pem does not belong to cert.pem" >&2
        exit 1
    fi
    chmod 644 "$cert"
    chmod 600 "$key"

    local state
    state="$mode $(cat "$cert" "$key" | sha256sum | cut -d' ' -f1)"
    if [ "$(cat "$applied" 2>/dev/null)" != "$state" ]; then
        tljh-config set https.enabled true >/dev/null
        tljh-config set https.tls.cert "$cert" >/dev/null
        tljh-config set https.tls.key "$key" >/dev/null
        tljh-config reload proxy >/dev/null
        # The hub must restart too, to route through the https entry point.
        # Users' servers keep running.
        tljh-config reload hub >/dev/null
        echo "$state" > "$applied"
        echo "tljh-docker: HTTPS on port 443 with $mode certificate; port 80 now only redirects"
    fi

    echo "tljh-docker: TLS certificate (nginx's proxy_ssl_trusted_certificate is tls/cert.pem):"
    openssl x509 -noout -subject -ext subjectAltName -enddate -fingerprint -sha256 -in "$cert" \
        | grep -v '^X509v3' | sed 's/^ *//; s/^/tljh-docker:   /'
}

case "${1:-}" in
    users) restore_users ;;
    install) install_tljh ;;
    packages) install_packages ;;
    auth) configure_auth ;;
    tls) configure_tls ;;
    *) echo "usage: $0 users|install|packages|auth|tls" >&2; exit 2 ;;
esac
