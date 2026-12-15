#!/bin/bash
# Hand the container's TLJH_* and proxy settings to systemd services, which do not
# inherit PID 1's environment, then boot systemd.
set -e
mkdir -p /etc/tljh-docker
env | grep -E '^(TLJH_|https?_proxy=|HTTPS?_PROXY=|no_proxy=|NO_PROXY=)' > /etc/tljh-docker/env || true
chmod 600 /etc/tljh-docker/env
exec /lib/systemd/systemd --log-target=console "$@"
