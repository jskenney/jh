# The Littlest JupyterHub (TLJH) inside one Docker container.
#
# TLJH expects a whole machine run by systemd: it installs JupyterHub and
# Traefik as systemd services and starts each user's server in its own
# systemd unit. So this image boots systemd as PID 1, and a one-shot service
# runs the official TLJH installer the first time the container starts.
FROM ubuntu:24.04

ENV container=docker \
    DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8

# systemd, plus what the TLJH installer would otherwise install with apt in
# every new container. python3-dev is not in TLJH's list, but the hub needs it
# whenever pip must build pycurl from source (no wheel for this Python).
RUN apt-get update \
 && apt-get install --yes --no-install-recommends \
        systemd systemd-sysv dbus \
        ca-certificates curl git sudo bzip2 less nano openssh-client \
        python3 python3-venv python3-pip python3-dev \
        build-essential libssl-dev libcurl4-openssl-dev \
        software-properties-common \
 && rm -rf /var/lib/apt/lists/*

# Leave out the systemd units that make no sense in a container. PackageKit
# is masked so it cannot take the apt lock while TLJH installs.
RUN find /etc/systemd/system /lib/systemd/system \
        -path '*.wants/*' \
        -not -name '*journald*' \
        -not -name '*systemd-tmpfiles*' \
        -not -name '*systemd-user-sessions*' \
        -not -name '*dbus*' \
        -delete \
 && rm -f /lib/systemd/system/getty.target.wants/* \
          /etc/systemd/system/getty.target.wants/* \
 && systemctl mask systemd-firstboot.service systemd-udevd.service \
        systemd-modules-load.service packagekit.service sys-kernel-config.mount \
        sys-kernel-debug.mount sys-kernel-tracing.mount \
 && systemctl set-default multi-user.target

# New users get ~/share, a link to the read-only /share folder that
# compose.yaml mounts from the host.
RUN ln -s /share /etc/skel/share

# The TLJH bootstrap script, fetched at build time. The TLJH release it
# installs is chosen at run time with TLJH_VERSION (see compose.yaml).
ARG TLJH_BOOTSTRAP_URL=https://raw.githubusercontent.com/jupyterhub/the-littlest-jupyterhub/HEAD/bootstrap/bootstrap.py
RUN curl -fsSL "$TLJH_BOOTSTRAP_URL" -o /usr/local/share/tljh-bootstrap.py

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
COPY tljh-docker-setup.sh /usr/local/sbin/tljh-docker-setup
COPY tljh-docker-users.service tljh-docker-install.service \
     tljh-docker-packages.service tljh-docker-auth.service \
     tljh-docker-tls.service /etc/systemd/system/
RUN chmod 755 /usr/local/bin/docker-entrypoint.sh /usr/local/sbin/tljh-docker-setup \
 && systemctl enable tljh-docker-users.service tljh-docker-install.service \
        tljh-docker-packages.service tljh-docker-auth.service \
        tljh-docker-tls.service

# Optional login against an SSH server's accounts (TLJH_SSH_AUTH_HOST).
COPY ssh_authenticator.py /usr/local/lib/tljh-docker/ssh_authenticator.py

# Python packages for the users' environment. /opt/tljh is bind-mounted from
# the host at run time, which would hide anything installed into it here, so
# the file is only copied in now; tljh-docker-packages.service pip installs
# it at boot whenever it has changed. Last, so editing it rebuilds quickly.
COPY requirements.txt /etc/tljh-docker/requirements.txt

# State lives in /opt/tljh (hub, users' conda environment, config, hub
# database) and /home (users' homes). compose.yaml bind-mounts both from the
# host; there is deliberately no VOLUME here, so no anonymous volumes appear.

EXPOSE 80 443

STOPSIGNAL SIGRTMIN+3
ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
