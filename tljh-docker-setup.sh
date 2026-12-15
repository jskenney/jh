#!/bin/bash
# tljh-docker-setup users
#   Runs at every boot, before JupyterHub. Recreates the TLJH user accounts.
#   Users' homes live on the /home volume, but their accounts live in
#   /etc/passwd inside the container, which is lost whenever the container is
#   recreated (for example by "docker compose up" after a new build). Each
#   /home/jupyter-* directory gets its account back with the same uid and gid,
#   so file ownership holds.
#
# tljh-docker-setup install
#   Runs the TLJH installer, the first time a container boots. On an existing
#   /opt/tljh volume the installer upgrades in place and puts back what lives
#   outside the volumes: systemd units, sudoers rules, groups.
set -euo pipefail

marker=/etc/tljh-docker/installed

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

case "${1:-}" in
    users) restore_users ;;
    install) install_tljh ;;
    *) echo "usage: $0 users|install" >&2; exit 2 ;;
esac
