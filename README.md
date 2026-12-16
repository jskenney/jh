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
| `tljh-docker-tls.service` | At every boot: sets up HTTPS if `TLJH_TLS` is set |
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

Other users can log in once they are added: see [Adding users](#adding-users).

## Adding users

Who needs adding depends on the kind of site (see
[Logging in with SSH accounts](#logging-in-with-ssh-accounts)):

- **Admins**: no. They come from `TLJH_ADMIN` in `.env`.
- **Local-only users on a mixed site**: no. They come from
  `config/local-users.txt` (or `TLJH_LOCAL_USERS` in `.env`).
- **Everyone else**: yes, on every kind of site. On SSH and mixed sites,
  having an SSH account is not enough, and the hub user name must match the
  SSH account name. On local sites, users set their own password at their
  first login.

Users added either way below are kept through restarts and rebuilds.

**From the command line**, in this folder on the Docker host:

```bash
docker compose exec tljh tljh-config add-item users.allowed jsmith
```

```bash
docker compose exec tljh tljh-config reload
```

Several at once, with a single reload at the end:

```bash
for u in jsmith adoe bwong; do docker compose exec -T tljh tljh-config add-item users.allowed "$u"; done
```

```bash
docker compose exec tljh tljh-config reload
```

**In the browser**: as an admin, open **File → Hub Control Panel → Admin →
Add Users**, enter the names one per line and click **Add Users**. This
takes effect at once, with no reload. Users added this way are kept in the
hub's database, so `tljh-config show` does not list them.

Other user commands, each followed by
`docker compose exec tljh tljh-config reload`:

| To | Run |
| --- | --- |
| See the allowed and blocked lists | `docker compose exec tljh tljh-config show` |
| Remove someone from the allowed list | `docker compose exec tljh tljh-config remove-item users.allowed jsmith` |
| Block someone | `docker compose exec tljh tljh-config add-item users.banned jsmith` |
| Unblock someone | `docker compose exec tljh tljh-config remove-item users.banned jsmith` |

Removing someone from the allowed list stops new logins, but not a session
they already have open, and does not remove a user added in the Admin page:
delete them there (their files stay in `data/home`). Blocking stops new
logins in both cases.

A user's Linux account and home folder (`data/home/jupyter-<name>`) are
made the first time they start a server, not when they are added.

## Settings (`.env`)

| Variable | Default | Meaning |
| --- | --- | --- |
| `TLJH_ADMIN` | `admin` | The hub's admins, comma-separated, each `name` or `name:password`. Replaces the admin list whenever the container is created |
| `TLJH_VERSION` | `latest` | TLJH version: `latest`, `1`, `1.0`, a tag, a branch or a commit |
| `TLJH_HTTP_PORT` | `80` | Host port for HTTP |
| `TLJH_HTTPS_PORT` | `443` | Host port for HTTPS |
| `TLJH_DATA_DIR` | `./data` | Host folder that holds all state (see below) |
| `TLJH_SHARE_DIR` | `./share` | Host folder of files for all users, mounted read-only at `/share` |
| `TLJH_CONFIG_DIR` | `./config` | Host folder of settings files such as `local-users.txt`, mounted read-only |
| `TLJH_SSH_AUTH_HOST` | empty | SSH server whose accounts users log in with (see below). Empty: TLJH's own login |
| `TLJH_SSH_AUTH_PORT` | `22` | Port of that SSH server |
| `TLJH_SSH_AUTH_HOST_KEY` | empty | That server's host key. Empty: fetched at first start and pinned |
| `TLJH_TLS` | empty | HTTPS on port 443 for a proxy on another machine: `self-signed` or `custom` (see below). Empty: plain HTTP |
| `TLJH_TLS_NAMES` | `tljh` | Names and IP addresses for the self-signed certificate, comma-separated |
| `TLJH_TLS_DIR` | `./tls` | Host folder for `cert.pem` and `key.pem` |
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
- `share/lib` is on every user's Python path: put `demotest.py` (or a
  package folder `mypkg/` with an `__init__.py`) there, and `import
  demotest` works in any notebook, and with `python` in a JupyterLab
  terminal. New files can be imported at once. After you change a module,
  users restart their kernel (or run `importlib.reload(demotest)`) to see
  the change. A module in `share/lib` hides an installed package of the
  same name, so avoid names like `pandas.py`. This is done by a file
  `tljh-docker-share.pth` in the users' environment, rewritten at every
  start.
- Git ignores the contents of `share/`, so they stay on the host and out of
  this repository. Back them up with the `data/` folder.

## Logging in with SSH accounts

One copy of this repository can run three kinds of site, chosen in `.env`
(`.env.example` explains each, and how to switch):

| Site | `TLJH_SSH_AUTH_HOST` | Local users | Who checks passwords |
| --- | --- | --- | --- |
| Local | empty | empty | The hub, for everyone (TLJH's own login) |
| SSH | set | empty | The SSH server, for everyone |
| Mixed | set | in `config/local-users.txt` | The hub for the listed users, the SSH server for everyone else |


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
  Admin page, exactly as before (see [Adding users](#adding-users)). The hub checks this before it contacts the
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

### Local-only users on an SSH site

Local users log in with a password kept by the hub, as on a local site,
while everyone else uses the SSH server. Typical uses: a break-glass admin
who can still log in when the SSH server is down, and guests who have no SSH
account. List them in `config/local-users.txt`, one per line:

```bash
cp config/local-users.txt.example config/local-users.txt
```

```bash
chmod 600 config/local-users.txt
```

```text
# name, or name:first password (may hold spaces, commas and colons)
breakglass:a long first password
guest1
```

Make a local user an admin in `.env` as usual
(`TLJH_ADMIN=ladmin, breakglass`), then apply the file:

```bash
docker compose restart
```

Run `docker compose restart` after every change to the file: it is read at
each start, and `docker compose up -d` alone does not notice a changed file.
A user removed from it becomes an SSH user again. A bad line (an invalid
name, or a first password under 7 characters) stops the login setup with
an error in `docker compose logs`, and the hub keeps its previous login
settings until the file is fixed. The container warns at start if the file
can be read by other users on the host.

The file sits in `config/` (or `TLJH_CONFIG_DIR`), which is mounted
read-only into the container and ignored by git. `TLJH_LOCAL_USERS` in
`.env` still works too, comma-separated, and the two lists are combined.

- Each name is checked one way only. A local user's password never goes to
  the SSH server, and an SSH user can never log in with a hub password, even
  when the same name exists on both.
- Listed users may log in without being on the allowed list.
- `name:password` gives a first password, set only while the user has
  none: after they change it, restarts and rebuilds leave it alone. Without
  one, the first person to log in with that name chooses the password, so
  either give one or log in as that user straight away. The first password
  sits in `.env` in plain text; have the user change it.
- Local users change their password at `/hub/auth/change-password`. SSH
  users who try get told to change it on the SSH server.
- Put a break-glass admin's password in `local-users.txt`, not in
  `TLJH_ADMIN` (`name:password` there resets it at every rebuild).
- To reset a local user's forgotten password, delete the user under
  **Admin** (their files stay), add them back, and they set a new one at
  their next login.

### Login problems

Failed logins are in the hub log, with the reason: wrong password, not on the
allowed list, host key mismatch, or server unreachable. A server that does
not answer fails the login after 15 seconds; other users are not held up.

```bash
docker compose exec tljh journalctl -u jupyterhub | grep -i login
```

To go back to a local site, empty `TLJH_SSH_AUTH_HOST` and run
`docker compose up -d`. Local users keep their hub passwords. Former SSH
users set a hub password at their next login (the first person to log in
with that name sets it, so tell them to log in soon).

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

### HTTPS behind a proxy on another machine (`TLJH_TLS`)

When nginx (or another reverse proxy) on a different machine serves the
site, the hop from it to this container crosses the network, with users'
passwords in it. `TLJH_TLS` makes that hop HTTPS: TLJH's Traefik serves port
443 with a certificate from the `tls/` folder, and port 80 only redirects to
it. nginx checks that certificate, so no other machine can pose as the hub.

**Self-signed** (simplest: nginx trusts exactly this one certificate). In
`.env`, list the names and IP addresses nginx uses to reach this machine:

```bash
TLJH_TLS=self-signed
TLJH_TLS_NAMES=jupyter-backend.example.org, 10.0.0.5
```

Then run `docker compose up -d --build`. At the first start, the container
makes `tls/cert.pem` and `tls/key.pem` (RSA 3072 with SHA-256, valid ten
years, accepted in FIPS mode) and logs the certificate's names and SHA-256
fingerprint. Copy `tls/cert.pem` to the nginx machine; it is not secret.
`tls/key.pem` is, and stays here. Changing `TLJH_TLS_NAMES` makes a new
certificate at the next start, which nginx must then be given.

**Custom** (a certificate from your own CA). Put the certificate, followed
by any intermediate CA certificates, in `tls/cert.pem`, and its key in
`tls/key.pem`, then set `TLJH_TLS=custom` and run `docker compose up -d`.
nginx then trusts your CA rather than one certificate. To renew, replace the
two files and run `docker compose restart`.

**nginx**, on the other machine. `proxy_ssl_name` must be one of the
certificate's names, and `/etc/nginx/tljh-cert.pem` is `tls/cert.pem`
(self-signed) or your CA's certificate (custom):

```nginx
map $http_upgrade $connection_upgrade { default upgrade; '' close; }

server {
    listen 443 ssl;
    server_name hub.example.org;
    # ... your public certificate, as now ...

    location / {
        proxy_pass https://jupyter-backend.example.org:443;
        proxy_ssl_verify on;
        proxy_ssl_trusted_certificate /etc/nginx/tljh-cert.pem;
        proxy_ssl_name jupyter-backend.example.org;
        proxy_ssl_server_name on;
        proxy_ssl_protocols TLSv1.2 TLSv1.3;
        proxy_ssl_session_reuse on;

        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;
        proxy_buffering off;
        client_max_body_size 0;
    }
}
```

Use `Host $http_host`, not `$host`: `$host` drops a non-standard port, and
JupyterLab then refuses its WebSocket connections as cross-site, so
notebooks never connect to their kernels. The site must be HTTPS towards
browsers too, since the hub then marks its login cookie secure.

With `proxy_ssl_verify on`, nginx answers 502 rather than connect if the
certificate does not check out; its error log says why (`self-signed
certificate`, `does not match "name"`).

Then:

- Allow port 443 on this machine only from the nginx machine, in your
  firewall. Remember that ports Docker publishes bypass `ufw`.
- Port 80 still answers, but only with redirects to HTTPS, so no password
  can be sent over it. To publish only 443, delete the port 80 line under
  `ports:` in `compose.yaml`.
- To turn HTTPS off, empty `TLJH_TLS` and run `docker compose up -d`.

Logins over SSH (`TLJH_SSH_AUTH_HOST`) are encrypted by SSH itself, so the
whole path from browser to password check is encrypted.

### HTTPS straight to browsers (Let's Encrypt)

Without a proxy in front, TLJH can get a public certificate itself. Point a
DNS name at the host, keep host ports 80 and 443 mapped to the container,
leave `TLJH_TLS` empty, and run:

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
