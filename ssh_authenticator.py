"""
Log in to JupyterHub with a user name and password that an SSH server
accepts. Built into the image by tljh-docker; turned on with
TLJH_SSH_AUTH_HOST in .env (see README.md, "Logging in with SSH accounts").

Users named in local_users (TLJH_LOCAL_USERS) are the exception: they log in
with a password kept by the hub, exactly as with TLJH's own login
(FirstUseAuthenticator, which this class extends). Each name is checked one
way only: a local user's password is never sent to the SSH server, and an
SSH user can never log in with a hub password.

The hub opens an SSH connection to the server as the user, with the
password they typed, and closes it straight after authentication: no
command or shell runs on the server. Compared with the old
jupyterhub-sshauthenticator, this one:

- checks the server's host key against a pinned known_hosts file, so a
  machine posing as the server cannot collect passwords;
- uses asyncssh, so a login never blocks the hub for other users;
- gives up after a timeout, so a slow or dead server cannot hang logins;
- treats network and protocol errors as a failed login, with a log line,
  rather than an error page;
- only asks the server about users the hub would let in anyway (the allowed
  and admin lists), so stray login attempts never reach the server and cannot
  get the hub's address blocked there, by fail2ban for example.
"""

import asyncio

import asyncssh
from firstuseauthenticator import FirstUseAuthenticator
from jupyterhub.utils import maybe_future
from traitlets import Bool, Float, Integer, Set, Unicode, default


class SSHAuthenticator(FirstUseAuthenticator):
    server_address = Unicode(
        config=True,
        help="Host name or IP address of the SSH server that checks passwords.",
    )
    server_port = Integer(22, config=True, help="Port of the SSH server.")
    known_hosts = Unicode(
        config=True,
        help="known_hosts file holding the SSH server's pinned host key.",
    )
    timeout = Float(
        15,
        config=True,
        help="Seconds to wait for the SSH server before failing the login.",
    )
    local_users = Set(
        Unicode(),
        config=True,
        help="Users who log in with a hub password instead of the SSH server.",
    )

    # FirstUseAuthenticator lets everyone in when the allowed list is empty,
    # and TLJH turns that on for it. Here only allowed users, admins and
    # local users may log in, so having an SSH account is never enough.
    allow_all = Bool(False, config=True)

    @default("allow_all")
    def _allow_all_default(self):
        return False

    def check_allowed(self, username, authentication=None):
        # Admins may always log in. JupyterHub only adds admin_users to the
        # allowed users when that list is not empty, so without this an
        # empty users.allowed would lock the admins out too.
        if username in self.admin_users or username in self.local_users:
            return True
        return super().check_allowed(username, authentication)

    def reset_password(self, username, new_password):
        # The hub's change-password page: only for local users. Without this,
        # SSH users could store a hub password that is never used.
        if username not in self.local_users:
            return (
                "Your password is the one on the SSH server, "
                f"{self.server_address}: change it there."
            )
        return super().reset_password(username, new_password)

    async def authenticate(self, handler, data):
        # Linux user names are lowercase, and JupyterHub lowercases the name
        # it keeps, so check the same name the hub will use.
        username = (data.get("username") or "").strip().lower()
        password = data.get("password") or ""
        if not username or not password:
            return None

        # JupyterHub would refuse these after the password check: refuse them
        # before it, without sending their password anywhere.
        if not await maybe_future(self.check_blocked_users(username, None)):
            self.log.warning("Login refused for %s: blocked", username)
            return None
        if not await maybe_future(self.check_allowed(username, None)):
            self.log.warning("Login refused for %s: not on the allowed list", username)
            return None

        if username in self.local_users:
            # TLJH's own first-use password check; never the SSH server.
            result = await super().authenticate(handler, dict(data, username=username))
            if result:
                self.log.info("Local login accepted for %s", username)
            else:
                self.log.warning("Local login refused for %s", username)
            return result

        try:
            conn = await asyncio.wait_for(
                asyncssh.connect(
                    self.server_address,
                    port=self.server_port,
                    username=username,
                    password=password,
                    known_hosts=self.known_hosts,
                    # Only the typed password: no keys, agent or ssh config
                    # of the hub's own root account.
                    client_keys=None,
                    agent_path=None,
                    config=[],
                    preferred_auth="keyboard-interactive,password",
                ),
                timeout=self.timeout,
            )
        except asyncssh.PermissionDenied:
            self.log.warning("SSH login refused for %s", username)
            return None
        except asyncssh.HostKeyNotVerifiable:
            self.log.error(
                "SSH login for %s failed: the host key of %s:%s does not match "
                "%s. If the server's key really changed, see README.md.",
                username,
                self.server_address,
                self.server_port,
                self.known_hosts,
            )
            return None
        except asyncio.TimeoutError:
            self.log.error(
                "SSH login for %s failed: no answer from %s:%s within %ss",
                username,
                self.server_address,
                self.server_port,
                self.timeout,
            )
            return None
        except (OSError, asyncssh.Error) as e:
            self.log.error(
                "SSH login for %s failed: cannot reach %s:%s: %s",
                username,
                self.server_address,
                self.server_port,
                e,
            )
            return None

        conn.close()
        await conn.wait_closed()
        self.log.info("SSH login accepted for %s", username)
        return username
