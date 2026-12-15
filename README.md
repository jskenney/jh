# The Littlest JupyterHub in Docker Compose

This folder runs [The Littlest JupyterHub](https://tljh.jupyter.org) (TLJH)
in one Docker container, managed with Docker Compose.

TLJH is built for a whole Ubuntu machine run by systemd. It installs
JupyterHub and Traefik as systemd services and runs each user's server as a
systemd unit, with a Unix account per user. So this container boots systemd
as PID 1. On first start, a one-shot service runs the official TLJH installer.
Nothing in TLJH is changed, and the TLJH documentation applies as written.

## Files

| File | Purpose |
| --- | --- |
| `Dockerfile` | Ubuntu 24.04 with systemd, and the TLJH bootstrap script fetched at build time |
| `compose.yaml` | The service, its ports, settings and bind mounts |
| `docker-entrypoint.sh` | Passes `TLJH_*` and proxy settings to systemd, then boots it |
| `tljh-docker-setup.sh` | The two jobs below |
| `tljh-docker-users.service` | At every boot, before JupyterHub: restores user accounts from `/home` |
| `tljh-docker-install.service` | The first time a container boots: runs the TLJH installer |
| `tljh-docker-packages.service` | At every boot, after the install: pip installs `requirements.txt` if it changed |
| `tljh-docker-auth.service` | At every boot: sets up SSH logins if `TLJH_SSH_AUTH_HOST` is set |
| `ssh_authenticator.py` | The SSH login check, for `TLJH_SSH_AUTH_HOST` |
| `requirements.txt` | Python packages for every user (pandas, numpy, scikit-learn, ...) |
| `share/` | Files for all users, mounted read-only at `/share` |
| `.env.example` | Settings to copy into `.env` |

## Quick start

```bash
cp .env.example .env
```

Edit `.env` and set `TLJH_ADMIN` to the admin user name (or several,
separated by commas). Then build and
start the container:

```bash
docker compose up -d --build
```

Watch the install, which takes a few minutes the first time:

```bash
docker compose logs -f
```

Open `http://<your-host>/` and log in as the admin. With the default
authenticator, the admin's password is whatever they type at their first
login. To set it in advance, use `TLJH_ADMIN=name:password`.

**Manage admins in `.env`, not with `tljh-config`.** Every new container
runs the TLJH installer again, and it sets the admin list to exactly
`TLJH_ADMIN`, dropping admins added any other way. To change admins, edit
`TLJH_ADMIN` and run `docker compose up -d`.

Removing a name from `TLJH_ADMIN` is not enough to take admin rights away:
JupyterHub keeps the user's admin flag in its database. Also open **Admin**
in the hub, choose **Edit User** for that user and untick **Admin** (or
delete the user there).

Other users can log in once the admin adds them under **Admin** in the hub's
control panel, as described in the TLJH docs.

## Settings (`.env`)

| Variable | Default | Meaning |
| --- | --- | --- |
| `TLJH_ADMIN` | `admin` | The hub's admins, comma-separated, each `name` or `name:password`. Replaces the admin list whenever the container is created |
| `TLJH_VERSION` | `latest` | TLJH version: `latest`, `1`, `1.0`, a tag, a branch or a commit |
| `TLJH_HTTP_PORT` | `80` | Host port for HTTP |
| `TLJH_HTTPS_PORT` | `443` | Host port for HTTPS |
| `TLJH_DATA_DIR` | `./data` | Host folder that holds all state (see below) |
| `TLJH_SHARE_DIR` | `./share` | Host folder of files for all users, mounted read-only at `/share` |
| `TLJH_SSH_AUTH_HOST` | empty | SSH server whose accounts users log in with (see below). Empty: TLJH's own login |
| `TLJH_SSH_AUTH_PORT` | `22` | Port of that SSH server |
| `TLJH_SSH_AUTH_HOST_KEY` | empty | That server's host key. Empty: fetched at first start and pinned |
| `TLJH_EXTRA_ARGS` | empty | More installer flags, such as `--plugin <pip spec>` or `--user-requirements-txt-url <url>` |

`http_proxy`, `https_proxy` and `no_proxy` set on the service are passed to
the installer, for hosts behind a proxy.

## Python packages

`requirements.txt` lists the packages every user gets: numpy, pandas,
scipy, matplotlib, seaborn, scikit-learn and more. Edit it, then rebuild:

```bash
docker compose up -d --build
```

The build copies the file into the image. It can't install the packages
then, because `/opt/tljh` is mounted from the host when the container
starts. Instead, at every boot `tljh-docker-packages.service` compares the
file with the one last installed. If it changed, the service pip installs it
into the users' environment (`/opt/tljh/user`). Otherwise it does nothing,
so restarts stay quick. Users then restart their kernels to get new packages.

- The first install of the default list takes a minute or two, after TLJH
  itself installs.
- Removing a line does not uninstall the package. To remove one:
  `docker compose exec tljh /opt/tljh/user/bin/pip uninstall <name>`
- Unpinned packages take the newest release when the file changes. Pin
  versions (`pandas==2.3.*`) for a stable set.
- If a package fails to install, the hub keeps running, and the error is in
  `docker compose logs` or
  `docker compose exec tljh journalctl -u tljh-docker-packages`. Fix the file
  and rebuild; the install is tried again at every boot until it succeeds.

## Shared files

Anything in the `share/` folder next to `compose.yaml` (or `TLJH_SHARE_DIR`)
appears inside the container at `/share`, and in every user's home folder as
`share`, so it shows up in the JupyterLab file browser. Copy files in on the
host at any time; users see them at once, with no restart.

- The mount is read-only: users can open and copy the files, but not change
  or delete them, and nor can admins with sudo. Manage the folder from the
  host. To let admins write to it from inside, remove `read_only: true` in
  `compose.yaml`.
- Make files readable by everyone on the host, or users get "permission
  denied": `chmod -R a+rX share`
- Users can open a notebook straight from `share`, but saving it fails. They
  should copy it into their home folder first (right-click, **Copy**, then
  paste).
- New users get the `share` link when their account is created. Existing
  users get it at the next container start. A user who has their own file
  or folder named `share` keeps it, and has no link.
- Git ignores the contents of `share/`, so they stay on the host and out of
  this repository. Back them up with the `data/` folder.

## Logging in with SSH accounts

Users can log in with the user name and password of their account on another
Linux server that runs SSH. The hub opens an SSH connection to that server
with what they typed, and lets them in if the server accepts it. No command
runs there. Passwords stay on that server: changing or locking an account
there takes effect at the user's next hub login.

Set the server in `.env`:

```bash
TLJH_SSH_AUTH_HOST=ssh.example.com
TLJH_SSH_AUTH_PORT=22
```

Then recreate the container:

```bash
docker compose up -d --build
```

Before you turn it on:

- **Admins need an account on that server.** Hub user names must match the
  server's account names, so set `TLJH_ADMIN` to admin accounts the server
  has, for example `TLJH_ADMIN=ladmin`. Nothing needs creating inside the
  container: TLJH makes the matching account (`jupyter-ladmin`) itself, the
  first time that user starts a server.
- **Users must still be allowed** in the hub, with `users.allowed` or the
  Admin page, exactly as before. The hub checks this before it contacts the
  SSH server, so passwords of other users are never sent anywhere, and stray
  login attempts cannot get the hub blocked there (by fail2ban, say).
- **The server must accept password logins** for these users
  (`PasswordAuthentication` or `KbdInteractiveAuthentication` in its
  `sshd_config`), from the Docker host's address. Its `AllowUsers` /
  `AllowGroups` rules apply too.
- **User names change** if the hub names differ from the SSH names: a new
  name gets a new, empty home folder.

### The server's host key

At the first start, the hub fetches the SSH server's host key and keeps it
in `data/opt-tljh/state/ssh-auth-known-hosts`. From then on it refuses to
send passwords to a server with a different key, so a machine posing as the
server cannot collect them. The log shows the pinned fingerprints:

```bash
docker compose logs | grep fingerprints -A3
```

Check them on the SSH server itself. On servers with only an RSA host key,
as FIPS setups often have, that is:

```bash
ssh-keygen -lf /etc/ssh/ssh_host_rsa_key.pub
```

(`ls /etc/ssh/ssh_host_*_key.pub` lists the server's keys of other types.)

To skip trusting the first fetch, put the key in `.env` instead: the first
two fields of the `.pub` file on the server, on one line.

```bash
cut -d' ' -f1,2 /etc/ssh/ssh_host_rsa_key.pub
```

```bash
TLJH_SSH_AUTH_HOST_KEY=ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQ...
```

The `ssh-rsa` at the start names the key type only. The login check signs
with SHA-2 (`rsa-sha2-256` / `rsa-sha2-512`), never the SHA-1 `ssh-rsa`
signature that FIPS forbids.

### FIPS servers

Tested against an OpenSSH server limited to FIPS algorithms: an RSA host
key only, `rsa-sha2-512,rsa-sha2-256` host key algorithms, NIST ECDH and
SHA-2 Diffie-Hellman key exchange, AES-GCM and AES-CTR ciphers, and SHA-2
MACs. Logins worked with the key fetched at the first start and with the key
given in `TLJH_SSH_AUTH_HOST_KEY`. Note that this is about what the SSH
server accepts: the hub's own SSH client (Python's asyncssh) is not a
FIPS-validated module.

If the server's key changes for a good reason, such as a reinstall, logins
fail and the hub log says the key does not match. Update
`TLJH_SSH_AUTH_HOST_KEY`, or delete `data/opt-tljh/state/ssh-auth-known-hosts`
to fetch the new key, then run `docker compose up -d --force-recreate`.

### Login problems

Failed logins are in the hub log, with the reason: wrong password, not on the
allowed list, host key mismatch, or server unreachable. A server that does
not answer fails the login after 15 seconds; other users are not held up.

```bash
docker compose exec tljh journalctl -u jupyterhub | grep -i login
```

To go back to TLJH's own login, empty `TLJH_SSH_AUTH_HOST` and run
`docker compose up -d`. Users who set a TLJH password before keep it. Users
who never did set one at their next login, as on a new hub.

## Day-to-day use

Run TLJH's own commands inside the container:

```bash
docker compose exec tljh tljh-config show
```

```bash
docker compose exec tljh tljh-config set auth.type nativeauthenticator.NativeAuthenticator
```

```bash
docker compose exec tljh tljh-config reload
```

Follow the hub's log:

```bash
docker compose exec tljh journalctl -u jupyterhub -f
```

Open a root shell:

```bash
docker compose exec tljh bash
```

For a quick one-off install, without a rebuild, admins can also use the
terminal in JupyterLab (`sudo -E pip install ...` /
`sudo -E conda install ...`), as in the TLJH docs, or run
`docker compose exec tljh /opt/tljh/user/bin/pip install <name>` on the
host. These go into `/opt/tljh/user`, which is kept on the host. Add them to
`requirements.txt` too, to keep a record of them.

### HTTPS

Point a DNS name at the host. Keep host ports 80 and 443 mapped to the
container. Then:

```bash
docker compose exec tljh tljh-config set https.enabled true
```

```bash
docker compose exec tljh tljh-config set https.letsencrypt.email you@example.com
```

```bash
docker compose exec tljh tljh-config add-item https.letsencrypt.domains hub.example.com
```

```bash
docker compose exec tljh tljh-config reload proxy
```

If another reverse proxy already handles TLS in front of this container,
leave HTTPS off and forward plain HTTP to the container's port 80.

## What is kept

All state is in two ordinary folders on the host, bind-mounted into the
container. Docker uses no volumes:

- `$TLJH_DATA_DIR/opt-tljh` → `/opt/tljh`: the hub environment, the users'
  conda environment, `config.yaml`, the hub database and the user passwords.
- `$TLJH_DATA_DIR/home` → `/home`: every user's home directory.

`TLJH_DATA_DIR` defaults to `./data`, next to `compose.yaml`; it can be any
absolute path. Docker creates the folders, owned by root, on first start.
Files in `home/` belong to the users' uids inside the container (1001 and
up), which on the host may show as other users' names or as bare numbers.

User accounts (`/etc/passwd`) live in the container itself. When the
container is recreated, for example after `docker compose up --build`, the
setup service gives each `/home/jupyter-*` directory its account back, with
the same uid and gid. It also runs the TLJH installer again, which upgrades
the existing install in place and puts back its systemd units, groups and
sudo rules. A plain `docker compose restart` does none of this, because
nothing was lost.

To back up the hub, stop it and copy the data folder, keeping owners and
permissions:

```bash
docker compose stop
```

```bash
sudo tar -czpf tljh-backup.tar.gz -C data .
```

```bash
docker compose start
```

## Requirements and limits

- The image adds `python3-dev`, which TLJH's installer leaves out. Without
  it, the install fails on Ubuntu 24.04 when pip has to build `pycurl` from
  source.
- A Linux Docker host with Docker Compose v2. Tested with cgroup v1. Should
  also work with cgroup v2, which recent distributions use by default.
- The container runs with `privileged: true`, because systemd and TLJH's
  per-user resource limits need to manage cgroups. Run it only on a host
  where you are comfortable with that. Users with admin rights in TLJH get
  `sudo` inside the container, and a privileged container gives little
  protection from root inside it.
- Docker Desktop on macOS and Windows may not run systemd containers well.
  A Linux VM or server is the supported target.
- TLJH's own limits apply: it is meant for up to about 100 users on one
  machine.

## Updating TLJH

Pick a version in `.env`, then recreate the container:

```bash
docker compose up -d --build --force-recreate
```

The installer runs again in the new container and upgrades `/opt/tljh` in
place.

## Removing everything

Remove the container:

```bash
docker compose down
```

Then delete the data folder. This deletes all users, their files and the
hub's state:

```bash
sudo rm -rf data
```
