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
        echo "tljh-docker: set TLJH_ADMIN (an admin user name, or name:password) and recreate the container" >&2
        exit 1
    fi

    args=(--admin "$TLJH_ADMIN")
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

case "${1:-}" in
    users) restore_users ;;
    install) install_tljh ;;
    packages) install_packages ;;
    *) echo "usage: $0 users|install|packages" >&2; exit 2 ;;
esac
