# Installing and operating OkYouIn

The operator runbook for the production bundle in `deploy/dist/`: install, first login, network,
backup and restore, update, recovery — for a single node (sections 1–12) and for an HA cluster of
two database nodes and a witness (section 13), and for an Oky-Gate, the MFA portal in the DMZ
(section 14). Every command here is a command of that bundle
(`install.sh`, the `okyouin` wrapper, `okyouin-update.sh`) or of Docker itself; run them from the
bundle directory.

> **Where releases come from.** Each release is published at
> <https://github.com/TaranacLabs/okyouin/releases> (the bundle, `SHA256SUMS` and the image
> archives), its images at `ghcr.io/taranaclabs/okyouin-<service>:<version>`. A host without
> registry access installs from the release's **image archive** instead (`--images`, section 2).
> The virtual appliance (OVA) and the offline installer ISO, which install this same bundle
> through a first-boot wizard (README.md), will be published with a later release.

---

## 1. Prepare a host

| Requirement | Minimum |
|---|---|
| OS | a 64-bit Linux with systemd (written against Ubuntu 24.04) |
| Docker | Docker Engine **24.0** or newer with the **compose plugin 2.20** or newer. Podman answering the `docker` command is refused |
| Disk | **3 GiB** free under Docker's data root (refused below), 10 GiB recommended (warned below) |
| RAM | 2 GiB (warned below) |
| Clock | NTP-synchronised: TOTP codes, Kerberos (5 min skew) and certificates depend on it (a hint is printed when `timedatectl` says it is not) |
| Time zone | set **by name** (`timedatectl set-timezone Europe/Berlin`): OkYouIn shows and evaluates every time in the host's zone. The summary names it; when `/etc/localtime` is not a link into `/usr/share/zoneinfo` and there is no `/etc/timezone`, a hint is printed (OkYouIn would use UTC while the containers' clocks run in the real zone) |
| Tools | `openssl`, `ss` (iproute2), `tar` for updates from a tarball, `flock` (util-linux), `zstd` for the `.tar.zst` image archive |
| Access | root, or a user in the `docker` group (`install.sh` asks for `sudo` once, only to create the host group `okyouin` and give `.env` and the master key file to it; without it the key is mode 644 inside the mode-700 `secrets/`, said in a warning) |

On a fresh host, `sudo bash bootstrap.sh` from the bundle installs Docker Engine with its compose
plugin (`get.docker.com`; skipped when Docker is there), refuses a Docker older than the floor above
with the line that updates it, and adds the user who ran `sudo` to the `docker` group.

`install.sh` checks all of this before it writes anything and stops with what to do. A user just
added to the `docker` group must start a **new login session** first (log out and in, or
`newgrp docker`) — `install.sh` says so when that is the problem.

## 2. Get the release

With registry access the bundle alone is enough — download it from the release page, or the
newest stable release with:

```sh
curl -fsSLO https://github.com/TaranacLabs/okyouin/releases/latest/download/okyouin-bundle.tar.gz
tar xf okyouin-bundle.tar.gz && cd okyouin
```

(`okyouin-bundle.tar.gz` is a byte-identical copy of `okyouin-bundle-<ver>.tar.gz`; a
pre-release is never "latest": take it by its version, `…/releases/download/v<ver>/okyouin-bundle-<ver>.tar.gz`.)

For a host that cannot pull, a release is four files; copy them to the host together (e.g. into `/opt`):

| File | What |
|---|---|
| `okyouin-bundle-<ver>.tar.gz` | the bundle. Its root holds what you type and the compose files: `okyouin`, `install.sh`, `okyouin-update.sh`, `ha-join.sh`, `witness-join.sh`, `ha-deconvert.sh`, `docker-compose*.yml`, `.env.example`, `VERSION`, `postgres-initdb/`, `bootstrap.sh` (installs Docker, section 1), `README.md`, `INSTALL.md` (this guide), `HA.md`, `TESTING.md`, `SECURITY.md`, `LICENSE`; the code they run is in `lib/` (`./lib/<tool>` where a message names one). It unpacks into `./okyouin/` |
| `okyouin-images-<ver>.tar.zst` | every image a single node, an HA database node and a witness run, for a host that cannot pull them: `${OKYOUIN_IMAGE_PREFIX}-api\|web\|radius\|winbind\|postgres-ha:<ver>`, and the upstream `postgres:16-alpine` and `quay.io/coreos/etcd:v3.5.17` **under OkYouIn's own names** (`${OKYOUIN_IMAGE_PREFIX}-postgres:16-alpine`, `…-etcd:v3.5.17`). Loading it therefore adds OkYouIn's tags only: it never moves a tag the host already has, such as its own `postgres:16-alpine` |
| `okyouin-witness-images-<ver>.tar.zst` | only what an HA witness runs (`…-etcd:v3.5.17` and `${OKYOUIN_IMAGE_PREFIX}-etcd-agent:<ver>`): the witness gets this one instead of the full one ([§13](#13-ha-cluster-two-database-nodes-and-a-witness)) |
| `okyouin-gate-images-<ver>.tar.zst` | only what an Oky-Gate runs (`${OKYOUIN_IMAGE_PREFIX}-gate:<ver>` and `…-web:<ver>`): the gate host gets this one ([§14](#14-oky-gate-the-mfa-portal-in-the-dmz)) |
| `SHA256SUMS` | the checksums of all of them; `install.sh` and `okyouin update` check the image archive against it before loading it, and refuse when Docker's disk lacks room for the images (plus 1 GiB to spare on a server, 256 MiB on a witness) |

```sh
cd /opt && tar xf okyouin-bundle-<ver>.tar.gz && cd okyouin
```

`VERSION` is the image tag the install uses. Images come from **one** of, in this order (the
install says which in one line): the archive given (`./okyouin install --images
../okyouin-images-<ver>.tar.zst`, nothing is pulled); every image of the release already on the
host (an appliance: nothing is pulled or loaded); `okyouin-images-<ver>.tar.zst` beside the bundle
directory (`../`, loaded without `--images`); a registry (`docker compose pull`);
`OKYOUIN_IMAGE_PREFIX=<your mirror>/okyouin` for a mirror; `SKIP_PULL=1` refuses rather than pull
a missing one. Whichever way, every image is
checked present **before** anything is written or started, and the stack starts with
`--pull never`: a missing image is a refusal that names it and says how to get it. A registry
or mirror must hold OkYouIn's copies of postgres and etcd under the same prefix as well (they
are pulled by those names); `POSTGRES_IMAGE` / `OKYOUIN_ETCD_IMAGE` in `.env` name any other
reference instead, e.g. the upstream image pinned by digest.

## 3. Install

```sh
./okyouin install --dry-run --images ../okyouin-images-<ver>.tar.zst   # optional: every check, nothing changed
./okyouin install --images ../okyouin-images-<ver>.tar.zst             # checks, loads the images, writes .env + secrets/, starts
```

(`./okyouin install` runs the bundle's `install.sh` with the same arguments; `./install.sh` works
too. With the archive in `../` or registry access, `--images` may be dropped.)

It asks one question (the first administrator's name, default `admin`) and generates every secret.
Options: `--images <file>` (relative to where you stand); `--no-start` writes the configuration
without pulling, loading or starting (not together with `--images`); `--dry-run` changes nothing
outside `./dry-run/` — it reads the archive without loading it, and says what a real run would
do with the master key's group — exit 2 when a real run would have stopped at a check; `--help`.
Unattended installs pre-seed it from the environment, read on the first run only:

| Variable | Effect |
|---|---|
| `INITIAL_ADMIN_USERNAME` | the first administrator (no question asked) |
| `OKYOUIN_MASTER_KEY_FILE=<file>` | install with an **existing** master key — a new host that will restore an archive made with it (section 7) |
| `OKYOUIN_HTTPS_PORT` `OKYOUIN_HTTP_PORT` `OKYOUIN_HTTP_BIND` `RADIUS_AUTH_PORT` `RADIUS_ACCT_PORT` `STUN_PORT` | published ports (section 5) |
| `EDGE_NET_PREFIX` | the nginx ↔ api `/28` (default `10.254.90`), when it clashes with a network on the host |
| `HTTPS_PROXY` `HTTP_PROXY` `NO_PROXY` | outbound proxy of the api (section 5) |
| `OUTGOING_CA_CERTFILE=<pem>` | the CA of a TLS-inspecting proxy, for the api's outbound HTTPS (section 5) |
| `OKYOUIN_IMAGE_PREFIX` `OKYOUIN_VERSION` | registry / tag (defaults: the bundle's) |
| `SKIP_PULL=1` | use the images already on the host (every one must be there; a missing one is refused, by name) |
| `OKYOUIN_BASE_URL=https://<name>` | the server's address for `system.base_url` instead of `https://<IP>` (read on any run that finds it empty) |
| `DOCS_ENABLED=true` | serve the API documentation (`/docs`, `/redoc`, `/openapi.json`; section 6 "API documentation"); default `false` |

**The server's address.** Once the stack runs, the install sets `system.base_url` (the address
OIDC, SAML, Web Push and e-mail links are built on) to `https://<this host's IP>` — the source
address of the default route (offline: the first global IPv4), `:<OKYOUIN_HTTPS_PORT>` added when
it is not 443 — and says so in one line. Only an **empty** value is filled: one already set is
kept. Change it in **Settings ▸ General** (`base_url`).

At the end it prints the console URL, the administrator's name and password. **Copy the password
now** (it is also in `.env` as `INITIAL_ADMIN_PASSWORD`; delete that line after the first login),
and **copy `secrets/master_key` off this host** (section 8).

Re-running `./okyouin install` is safe: it never regenerates a secret, adds only a missing
generated one, repairs file modes (also the master key's group and mode, section 8) and starts
what is not running (a running, unchanged stack is not restarted). It ends with its verdict —
`OkYouIn <ver> is already installed here and running — nothing changed`, or the list of what it
added or repaired (names only, never a value; an empty `system.base_url` it filled is listed
with its new value). On an HA cluster member or a witness it refuses:
there the cluster and update commands apply (section 13). The variables above are read on the first run only: on a re-run `.env` decides, and
one set differently in the environment is named and ignored. It refuses — with nothing
changed — a `.env` without its master key, a master key without its `.env`, and a host that
already holds an OkYouIn database (`okyouin_pg_data`) while this directory has no `.env` (it
names the directory that installation runs from and every volume it would reuse).

**A first install that stops** before anything is written (a busy port, images it cannot get)
leaves nothing behind. One that stops later (the start failed) says *This install is NOT
finished* and leaves `.okyouin-install-incomplete`: `./install.sh` again continues it with the
same configuration (it refuses a different `OKYOUIN_VERSION`/`OKYOUIN_IMAGE_PREFIX` and says
how to start over), `./okyouin uninstall` removes it (section 12), and `./okyouin diagnose`
reports it.

## 4. First login

1. Open `https://<host>/` (or `https://<host>:<OKYOUIN_HTTPS_PORT>/`). Until a certificate is
   installed the console serves a temporary self-signed one: the browser warning is expected.
2. Sign in with the printed credentials; you must set a new password at once.
3. **Settings ▸ General**: check the public address (`system.base_url`, the `https://` origin users
   open — e-mail links, Web Push and the SSO protocols are built on it; the install set it to
   `https://<IP>`: put the DNS name here when users open one), then install the HTTPS
   certificate (upload a certificate + key, or create a CSR there and upload what your CA
   returns). nginx picks it up by itself.
4. **Settings ▸ Backup**: scheduled backups are on (every 24 h, 5 kept); adjust if needed.
5. RADIUS clients (NAS devices) send to UDP 1812/1813 of this host; Access ▸ Settings ▸ RADIUS
   shows the ports.

## 5. Network: ports and firewall

**Inbound** (published by Docker on every host address unless noted):

| Port | From | What |
|---|---|---|
| **443/tcp** (`OKYOUIN_HTTPS_PORT`) | admins, users, Windows agents, SSO clients | the console, the SSO portal (OIDC provider, SAML IdP), the Windows agent API, Web Push approvals |
| 80/tcp (`OKYOUIN_HTTP_REDIRECT_PORT`, optional) | anyone typing `http://` | only a 301 redirect to `https://<same host>[:OKYOUIN_HTTPS_PORT]`; nothing is served. An empty `OKYOUIN_HTTP_REDIRECT_PORT=` switches it off (host :80 stays free) |
| **1812/udp** (`RADIUS_AUTH_PORT`) | your NAS devices (VPN gateways, …) | RADIUS authentication |
| **1813/udp** (`RADIUS_ACCT_PORT`) | your NAS devices | RADIUS accounting |
| **3478/udp** (`STUN_PORT`) | users' phones — **from the Internet** when the Web Push UDP check is used | STUN responder of the Web Push UDP check; forward it on your NAT and set the public port in the Web Push settings |
| 8080/tcp (`OKYOUIN_HTTP_PORT`) | loopback only (`OKYOUIN_HTTP_BIND=127.0.0.1`) | plain HTTP **without** a redirect to HTTPS. Bind it to `0.0.0.0` only behind a TLS-terminating load balancer, listed in `WEB_TRUSTED_PROXIES` |

PostgreSQL and the api are never published. Docker's published ports bypass host firewalls that
filter the `INPUT` chain only (e.g. plain `ufw`): restrict 1812/1813 to your NAS addresses on the
network firewall, or with rules in Docker's `DOCKER-USER` chain.

**Outbound** from the host:

| To | Port | When |
|---|---|---|
| your domain controllers / LDAP servers | 389/tcp (LDAP, StartTLS) or 636/tcp (LDAPS) | LDAP configurations: sign-in, sync, MS-CHAPv2 NT-hash reads (FreeIPA) |
| every Active Directory DC | **88/tcp** (Kerberos, TCP only) | AD accounts in *Protected Users* (or under Restrict NTLM): their password is checked by Kerberos after AD's `52f` refusal |
| the AD domain | 53 (DNS, SRV records), 88, 135 + dynamic RPC, 389, 445/tcp | joining the domain for MS-CHAPv2 of domain users (winbind) |
| your SMTP relay | 587, 465 or 25/tcp | e-mail (enrolment links, alerts) |
| your syslog / SIEM | 514/udp or tcp (as configured) | syslog forwarding |
| the image registry | 443/tcp | install and update pulls |
| GeoIP and anonymiser-list sources, Web Push services (FCM, Mozilla, Apple), the Telegram API | 443/tcp | the features you enable |
| `login.microsoftonline.com`, `graph.microsoft.com` | 443/tcp | Microsoft Entra ID directories (token, Graph sync and browse) |
| NTP servers | 123/udp | time sync (the host's own) |

**Proxy.** Set `HTTPS_PROXY` (and `HTTP_PROXY`) in `.env` for the api's outbound HTTP(S): GeoIP and
anonymiser-list downloads, Web Push, Telegram, Microsoft Entra. Empty means direct. The stack's own
service names are always excluded; add your internal hosts to `NO_PROXY` (comma-separated). LDAP,
Kerberos, SMTP and syslog never use it. Apply a change with `./okyouin up -d`.

**TLS-inspecting proxy.** When the proxy re-signs HTTPS with its own CA, set `OUTGOING_CA_CERTFILE`
in `.env` to a PEM file on this host holding that CA certificate (absolute, or `./relative` to the
bundle directory; `./install.sh` checks it and writes a bare name as `./name`). It is mounted
read-only into the api, and outbound HTTPS of the Microsoft Entra client is checked against it
instead of the system store. Verification cannot be switched off. Without it, "Test connection"
of an Entra directory names the certificate problem and its issuer. Apply with `./okyouin up -d`.

## 6. Day to day

```sh
./okyouin help                 # every command
./okyouin status               # status and health of each service (on a cluster node: and the cluster's verdict)
./okyouin logs -f api          # follow a log (also: --tail 100, --since 1h; services: api web radius winbind stun postgres)
./okyouin restart radius       # restart one service
./okyouin stop                 # stop everything (data stays in the volumes); ./okyouin start to resume
./okyouin up -d                # create/start everything (after editing .env)
./okyouin version              # installed version, and whether every container runs it
```

Docker Compose's own commands (`ps`, `logs`, `exec`, `up`, …) are passed to it with this bundle's
project, `.env` and compose file; any other unknown command is refused with a pointer to `./okyouin help`.
`./okyouin down -v` (which deletes the database and the backups) is refused unless you add
`--confirm=DELETE-ALL-DATA`. Container logs are capped at 10 × 100 MB per service
(`OKYOUIN_LOG_MAX_SIZE`, `OKYOUIN_LOG_MAX_FILE`).

**Access recovery** — from the server console, when nobody can sign in (the api must be running):

```sh
./okyouin unlock                          # list locked console accounts
./okyouin unlock alice                    # unlock one (--all: all of them)
./okyouin reset-password alice            # new generated password, printed once, changed at next login
./okyouin reset-password alice --ask-password   # type the new one instead (asked twice)
./okyouin create-admin                    # create or repair an administrator (default name: INITIAL_ADMIN_USERNAME)
./okyouin create-admin ops --email ops@example.com --ask-password
./okyouin reset-mfa alice                 # remove the account's MFA enrolments (--send-setup-link: e-mail a new one)
```

**API documentation** — Swagger UI (`/docs`), Redoc (`/redoc`) and the OpenAPI schema (`/openapi.json`)
are **off** on an install (`DOCS_ENABLED=false` in `.env`; off, all three answer 404). To turn them on, set
`DOCS_ENABLED=true` in `.env` (or install with `DOCS_ENABLED=true ./install.sh`) and recreate the api:
`./okyouin up -d api` (a plain `restart` does not re-read `.env`). They are then at
`https://<server>/docs` and `/redoc`. Swagger UI and Redoc load their scripts from a public CDN
(cdn.jsdelivr.net), so the *browser* needs Internet access to render them; `/openapi.json` itself does not.
Security: the schema shows every endpoint, parameter and model of the installed version to anyone who can reach
the console address — keep it off in production, or turn it on only while you need it. It opens no endpoint:
each one still needs its own sign-in (console token, application key, host credential). An Oky-Gate never
serves them.

**License** — `./okyouin installation-id` prints this installation's id, the value a license is issued for
(the console's Settings ▸ License page shows it too).
`./okyouin license-clock-reset` sets the license clock back to the current system time (prints old → new,
journalled) — only after the system clock was once set far ahead; check `date -u` first.

A password you choose is typed at the prompt (`--ask-password`) or read from one line of stdin
(`--password-stdin`, for scripts); either way it reaches the api on stdin, not on a command line.
`--password <value>` still works but leaves the password in your shell history (a warning says so).
Each action is in the audit log (actor `cli-…`).

## 7. Backup and restore

An archive is a **configuration** backup: users, groups, MFA enrolments, applications, policies,
settings, certificates and keys — not the journals, GeoIP databases or IP blocks. It is encrypted with the master key and does
not contain it.

```sh
./okyouin backup                          # one archive now
./okyouin backup list                     # archives, newest first; "current key" = this key opens it
./okyouin backup export okyouin-backup-<UTC>.tar /some/dir   # copy one out of the volume (mode 600)
```

Archives live in the `okyouin_backups` volume; the console downloads them too (Settings ▸ Backup).
Copy them off the host regularly, **and keep the master key somewhere else than the archives**.

**Restore on the same host** (e.g. undo a bad change):

```sh
./okyouin restore okyouin-backup-<UTC>.tar        # a name from 'backup list', or a file on this host
```

It copies a host file into the volume and — **while the api keeps running** — checks that this
installation's key opens the archive, shows the archive's and this system's version and schema
side by side, and how many users, applications and policy rules the archive holds. Then it asks
you to type `yes`. Only after that does it stop the api, write a safety backup of the current
state, load the archive, start the api and restart RADIUS and winbind, print the counts now in the
database next to the archive's and the stack's status. A refused or unanswered restore causes no
downtime. Afterwards **sign in with an account and password from the archive** — the passwords
this system had before no longer apply; every console session ends.

Versions: an archive of this release, or of an **older** release, restores without options — also
the safety archive an `update` takes. When its schema is older, it is migrated forward on the way
in (on a scratch database, with the same migrations an update runs) and the output says so. An
archive of a **newer** release is refused: update this system to that release first. An archive
older than the oldest schema this release can migrate from is refused too: install the archive's
release with this master key on a spare host or VM, restore it there, then `./okyouin update` that
host.

Options: `--yes` (no question; needed without a terminal), `--no-backup` (no safety backup),
`--force` (load an archive the version check refuses — dangerous), `--allow-degraded` (cluster
only, section 13). Exit 2 = another key, 3 = a newer version or an unknown schema, 4 = not
confirmed (also: no terminal and no `--yes`), 5 / 6 / 7 = refused by the cluster (section 13): in
all of them nothing was changed, and RADIUS and winbind are not restarted. On a cluster node, see
**Restore on a cluster** in section 13.

**Restore on a new host** (the old one is gone):

1. Copy the bundle of the archive's release **or a newer one**, its images archive
   (`okyouin-images-<version>.tar.zst`, offline), the saved master key and the backup archive to
   the new host.
2. Install with that key: `OKYOUIN_MASTER_KEY_FILE=/path/to/master_key ./install.sh --images okyouin-images-<version>.tar.zst`
   (online: without `--images`). **Appliance (OVA / ISO)**: the setup wizard installs with a new
   key, so choose **Shell** in it instead, copy the key there, then in the bundle directory the
   shell hand-off screen names:
   `OKYOUIN_MASTER_KEY_FILE=/path/to/master_key SKIP_PULL=1 ./install.sh` (the appliance has the
   images loaded already; it may ask for sudo to give `.env` and the key the api's group).
   *This appliance path is documented but not yet lab-tested.*
3. `./okyouin restore /path/to/okyouin-backup-<UTC>.tar --no-backup` (there is nothing to keep).
   If the archive carries a `.env` whose settings differ from the new one's, it is kept beside it
   as `.env.from-backup-<UTC>` and the differing setting names are listed; generated secrets differ
   on every install and are not listed.
4. Sign in with an account from the archive. Then: join the AD domain again if MS-CHAPv2 is used
   (the machine account is not in the archive); Web Push keeps working only if `system.base_url`
   is the same origin as before; GeoIP databases and anonymiser lists come back with their daily
   jobs (or "Update now"), uploaded `.mmdb` files must be uploaded again, and IP blocks start empty.

## 8. Where the secrets live — what to keep off this host

| File | Holds | If it is lost |
|---|---|---|
| **`secrets/master_key`** | the Fernet master key: every secret in the database (LDAP bind passwords, RADIUS secrets, TOTP seeds, TLS / OIDC / SAML keys) and **every backup archive** are encrypted with it | **no archive can ever be restored and no stored secret read** — by anyone. Keep a copy off the host, apart from the archives |
| `.env` (mode 600) | `POSTGRES_PASSWORD`, `SECRET_KEY` (console tokens), `RADIUS_INTERNAL_TOKEN`, ports and options | recoverable: a new host generates new ones (users sign in again). Keep a copy to rebuild this host as it was |
| the `okyouin_backups` volume | the archives | copy them off with `./okyouin backup export` or the console |
| the `okyouin_pg_data` volume | the database | restore an archive (configuration only) |

**Its mode.** The api container reads the key (and `.env`, for the backups) through a bind mount,
so the files need a group the api has. That is a **dedicated host group, `okyouin`**: the installer
creates it when it is missing (`groupadd -r`, the system picks a free gid), reuses it when present,
writes its gid to `.env` as `OKYOUIN_FILES_GID`, and the api container gets it as a supplementary
group (`group_add` in `docker-compose.yml`; inside, the api stays uid/gid 999). The key and `.env`
get that group, mode 640. Where `okyouin` is a login user's own group (the appliance's `okyouin`
user has one), the group is called **`okyouin-files`** instead. Creating the group and changing the
files' group need root, password-less `sudo`, or the sudo password once on a terminal (the
appliance's first-boot wizard creates it as root). Without any of them the files keep the legacy
gid 999 — the api's own gid, which on Ubuntu is the unrelated `systemd-journal` group — and the
installer says so with the command to fix it. When the group cannot be changed at all, the key is
mode 644 inside the 700 `secrets/` directory. Every run of `./install.sh` (also `--no-start`, and
`--dry-run` reports the same verdict) tries again and says which it did.

An installation from before the dedicated group (`.env` and the key on gid
999) is moved by `./okyouin update` (it creates the group, records `OKYOUIN_FILES_GID`, changes the
files' group, and the restart gives the api the new group) or by re-running `./install.sh
--no-start` then `./okyouin up -d`. `getent group okyouin okyouin-files` shows the group and its
gid; it should have no members.

Never edit or replace `secrets/master_key` on a running installation: a new key cannot open the
secrets the database holds (key rotation is not available yet).

## 9. Update

A release is a new bundle plus its images. From the **installed** bundle directory:

```sh
./okyouin version                       # what runs now, and the latest release on GitHub
./okyouin update --check                # the same report; changes nothing
./okyouin update                        # online: the latest stable release
./okyouin update --version <version>    # online: that release (pre-releases only this way)
./okyouin update --from /opt/okyouin-bundle-<new>.tar.gz --images /opt/okyouin-images-<new>.tar.zst   # offline
```

**Online** (`update` without `--from`): the releases of
[TaranacLabs/okyouin](https://github.com/TaranacLabs/okyouin/releases) are asked for the latest
**stable** release (GitHub's `latest` never names a pre-release; with only pre-releases published,
`update` says so and asks for `--version`). A bundle here that is already at or past it stays — a
plain `update` never goes back. `okyouin-bundle-<new>.tar.gz` and `SHA256SUMS` are downloaded from
`releases/download/v<new>/`; a bundle that does not match, or a release without `SHA256SUMS`, is
refused with nothing changed. Then it runs exactly as `--from <that bundle>` (below), the images
pulled from `OKYOUIN_IMAGE_PREFIX` in `.env` (`ghcr.io/taranaclabs/okyouin` by default), or loaded
from `--images <archive>` when given. `--version X` naming the bundle already here downloads
nothing (finishing an interrupted update works offline). The host needs HTTPS to `api.github.com`,
`github.com` (with its download redirects) and the registry; behind a proxy, export `https_proxy`
(under `sudo`: `sudo -E`) and set Docker's daemon proxy for the pulls. Without internet `version`
only notes it could not check; `update` stops, says why, and prints the offline commands.

**Offline** (`--from`): on a machine with internet, download `okyouin-bundle-<new>.tar.gz`,
`okyouin-images-<new>.tar.zst` and `SHA256SUMS` from the release page, copy them to the host.
`--from` takes the tarball or an unpacked bundle directory; `--images` the new release's image
archive (checked against the `SHA256SUMS` beside it). Without `--images` the images are pulled.

It shows `<old> → <new>` and asks before it starts (`--yes` confirms up front). In order:

1. **Refuses**, with nothing changed: a downgrade (database migrations only go forward), a version
   it cannot compare, or a full image reference in `.env` (a digest pin, `OKYOUIN_API_IMAGE` …)
   that would keep a service on the old release — set it to the new reference first.
2. **Gets the images** while the old ones keep running: loads `--images`, or pulls (`SKIP_PULL=1`:
   only checks). Every image of the new release must then be present, else it stops naming them.
3. **Safety backup** into `.okyouin-update-<UTC>/` (mode 700, its files 600): a configuration archive, a full dump
   of the database (the rollback point), the previous `.env` and, after step 4, the previous
   bundle files; and `ROLLBACK.txt`. `--no-backup` skips the archive and the dump (no rollback point).
4. **Replaces the bundle files** — never `.env`, `secrets/` or the update directories — and pins
   `OKYOUIN_VERSION=<new>` in `.env` (owner and mode kept). New optional settings are listed.
5. **Restarts** (`up -d --wait --pull never`): the api applies the database migrations before it starts.
6. Reports `Updated OkYouIn <old> → <new>` only when every container runs the new images.

A failure in steps 1–3 changes nothing but downloaded images. An update that stopped later is
finished by running `./okyouin update --version <new>` again (it sees what the containers run;
the bundle files here are already `<new>`, so nothing is downloaded). To go back, follow
`.okyouin-update-<UTC>/ROLLBACK.txt`: it restores the database dump, the previous files and `.env`,
and starts the old version — everything written after the update is lost. Delete an update
directory once you no longer need it (it holds a database dump).

On the version it already runs, `update` does nothing ("Already on <version>"). To install the
**same version again** — a rebuilt release, or files or images you suspect damaged — add
`--reinstall-same` (single server): every step above runs as for a new version, the backup and
the dump included, with the stack running (no `down` first).

**Which updater runs.** `./okyouin update --from <bundle>` hands the whole command line to the
*incoming* bundle's updater before it reads any option, so an option that release introduces works
on the first update to it ("Using the updater of the incoming bundle …"). Older updaters without
this hand-over read the options themselves: if one answers `unknown option` for an option of the
new release, run the update without that option first (or, for `--reinstall-same`: `./okyouin down`,
then the update with `--no-backup`) — from then on the hand-over applies.

On an HA cluster the same command runs node by node in a fixed order — see §13, *Updating a
cluster (rolling update)*.

## 10. Troubleshooting

- **A service is `unhealthy` in `./okyouin ps`**: `./okyouin logs --tail 100 <service>`. The api's
  first start migrates an empty database and may take a minute.
- **The api restarts in a loop after an update**: `./okyouin logs --tail 200 api` (a failed
  migration is there); then `./okyouin update --version <new>` again, or the rollback in `ROLLBACK.txt`.
- **`install.sh` stops at a busy port**: the message names the process; change the port variable
  (section 3) or stop that service.
- **`docker` needs sudo**: start a new login session after joining the `docker` group.
- **"These images are not on this host" / "could not be downloaded"**: the message names the
  images and the registry; install from the release's archive (`--images`), section 2.
- **`secrets/master_key` is mode 644, not 640**, or **"stays on the legacy gid 999"** (a warning at
  install or update): the installer could not create the `okyouin` group or give the files to it
  (no root, no password-less sudo, no terminal for sudo). Run `./install.sh --no-start` again from
  a terminal — it asks for sudo once — or as root, then `./okyouin up -d`.
- **RADIUS rejects everything right after the start**: the radius container serves a bootstrap
  configuration until the api has rendered the real one; check `./okyouin logs radius`.
- **Domain users fail over MS-CHAPv2**: the domain is not joined or a port in section 5 is closed;
  the LDAP configuration's Domain tab shows the join state and the reason.
- **Anything else, or you want support to look**: collect a diagnostic archive (section 11).

## 11. Diagnostic archive for support

```sh
./okyouin diagnose                       # everything; container logs of the last 24 h
./okyouin diagnose --since 2h            # a shorter window (90m, 24h, 7d)
./okyouin diagnose --only logs,containers   # some sections only (--skip: all but some)
./okyouin diagnose --user alice          # + one account: state, MFA, its sign-in timeline
./okyouin diagnose --app vpn --device 192.0.2.41   # the database facts narrowed to them
./okyouin diagnose --list                # the sections
./okyouin diagnose --ha                  # HA cluster: this node's view (section 13, "Cluster diagnostics")
```

Run it on the node where the problem is, as soon after it as you can. It only **reads**: it
starts, stops and changes nothing, pulls nothing and needs no `.env` (it works on a broken
install). It prints what it noticed (*Findings*) and writes one archive,
`diagnostics/okyouin-diag-<UTC>.tar.gz` (mode 600; `--out DIR` elsewhere). Send that file to
support — by your support channel, not a public one: it holds usernames, IP addresses and host
names.

**What it collects**: the host (OS, disk, memory, clock and time zone, Docker), every container
(state, health and its last answers, restarts, image and build labels, software version, clock),
`.env` and the effective compose file with every secret masked, the bundle's file modes and
checksums, each container's log of the window (at most `--max-size` MB each, default 20, the
newest part) and winbind's log files, the published ports and who holds them, Docker networks,
routes, the firewall rules (only when run as root), the console's TLS certificate as served,
and RADIUS: its rendered configuration (secrets masked), the status of the last render, its
listeners. **Database facts** (`facts/<protocol>.txt`, read by the api, read only): per protocol
— RADIUS, LDAP, Kerberos, OIDC, SAML, MFA, Windows agents — the configuration, which
application serves a device, the journals of the window and what the api finds wrong (these
findings are in the summary too). `--user NAME` adds `facts/user.txt` (the account's state,
MFA, sessions and one timeline of its sign-ins); `--app NAME|ID` and `--device IP` narrow the
facts. Without a running api there are no facts (a finding says so).

**What it never collects**: `secrets/master_key`, private keys, the containers' environment
variables, database tables as such (the facts are a fixed list of columns; a stored secret
appears only as set / length / a keyed fingerprint). Every log first passes the api's filter of
the secrets stored in the database (LDAP bind passwords, OIDC/SAML keys, TOTP seeds, …), then
the host's own: passwords, shared secrets, tokens, cookies, TOTP seeds and password hashes that
appear in a log or a configuration file read `<MASKED>` or `<redacted:…>`. When the api's filter
cannot run (the api is not running, or it fails), the logs are **left out**, and the summary
says so — start the stack and run it again. When the api itself is what does not start, its
own log explains why: `--host-filter-logs` ships the logs through this host's filter alone
instead, and the summary and the console say which logs did. Secrets only the database knows
(LDAP bind passwords, OIDC/SAML client secrets, TOTP seeds) may then remain in them — read
`logs/` before you send that archive. A file in which a known secret still survives is left out
of the archive, and the summary says which.

### Capture while you reproduce (`--protocol`)

```sh
./okyouin diagnose --protocol radius --device 192.0.2.41      # start it, reproduce, press Enter
./okyouin diagnose --protocol saml --device 192.0.2.10 --duration 60   # stops by itself after 60 s
```

It first shows what the database says about the device, reads the ports the containers
**really** listen on, then captures (tcpdump on this host, all interfaces) the traffic of
`--device` on those ports until you press Enter (or `--duration SEC`). That window then drives
the rest: the logs of the protocol's containers of exactly that window, the database facts of
the protocol for that window, the other sections as usual. The archive is
`okyouin-diag-<protocol>-<device>-<UTC>.tar.gz`; `capture/capture.pcap` opens in Wireshark.
`--max-size MB` caps the capture here (default 100; at the cap the earliest packets are lost,
and the summary says so).

| Complaint | Command (`--device` =) |
|---|---|
| VPN / switch / firewall login via RADIUS fails or times out | `--protocol radius --device <NAS address>` |
| Directory: logins, sync or "Test connection" fail | `--protocol ldap --device <domain controller>` |
| Kerberos SSO falls back to the password page | `--protocol kerberos --device <user's computer>` |
| OIDC / SAML sign-in to an application fails | `--protocol oidc` or `saml --device <browser, or the app's server>` |
| Windows logon agent cannot reach OkYouIn | `--protocol agent --device <Windows computer>` |
| Push / Web Push not arriving, the phone check fails | `--protocol push [--device <phone's public address>]` |
| Anything else, or "it was broken last night" | `./okyouin diagnose --since 24h` (no capture) |

- **Needs root for tcpdump**: run it as root, or from an account that can `sudo` without a
  password. Without tcpdump (`apt-get install tcpdump`) or root it says so and still collects
  the window's logs and facts.
- **"[EMPTY] NOT WORTH SENDING"**: nothing from that address arrived during the window. Do
  not send it: check that you reproduced the problem while it ran, that `--device` is the
  address the other side sends **from** (often a loopback or management interface, or a NAT /
  proxy in front), and that no firewall drops it; then collect again.
- **HTTPS is encrypted**: for kerberos, oidc, saml and agent the capture proves that the
  client reached this server, on which port and when — what was said is in the logs and facts.
- **The raw capture is in the archive.** RADIUS protects User-Password and the MS-CHAP fields
  only with the shared secret, which is never in the archive; still, send it by your support
  channel only.
- **`capture/decoded.txt` (RADIUS)**: the capture is decoded inside the api, which holds the
  shared secrets, and only the text leaves it. Every packet with its time (UTC), addresses,
  code and attributes (passwords and MS-CHAP fields as `<present, N bytes>`), grouped into
  attempts (an MFA challenge and its answer read as one), each answer paired with its request,
  retransmissions and unanswered requests marked. Each request is checked against the
  `clients.conf` entry FreeRADIUS uses for it — by Message-Authenticator, the accounting
  authenticator, or a PAP password's padding — so **`[KEY] … did not verify against any
  secret OkYouIn holds`** at the top of the findings means the device's shared secret differs
  from the application's: enter the same secret on both. The other verdicts (unknown client,
  Message-Authenticator missing where BlastRADIUS requires it, unanswered, retransmitted,
  NAT on the way) follow it. When the api is not running, the decode fails and says so; the raw
  capture is still in the archive.
- **`[STALE] the daemon serves an outdated configuration`** comes before `[KEY]`: the files the
  radius container reads differ from what the api renders from the database now (the sections
  that differ are named, never a secret), or the daemon has not loaded the last render. A
  `[KEY]` line next to it may then be the old file's secret, not the device's: re-render first
  (RADIUS ▸ Settings ▸ *Apply & reload*). `facts/radius.txt` says the same in every archive.
- **Behind NAT** the journal holds the address the daemon sees, not the device's: when there is
  no row for `--device`, the collector asks the database again for the addresses the decode
  saw the device's packets reach the daemon as, and says which one matched
  (`facts/radius-as-<address>.txt`).

### Support guide: the complaint → the command → the file to send

Run the command on the host named, as soon after the problem as you can (logs roll over), and
send the file it names by your support channel. Every command only reads.

| The complaint | Where | Command | Send |
|---|---|---|---|
| "Something is wrong", "it broke last night", the console is slow or down | the core (each node in HA) | `./okyouin diagnose --since 24h` | `diagnostics/okyouin-diag-<UTC>.tar.gz` |
| The console or the api does not start at all | the core | `./okyouin diagnose --host-filter-logs` (read `logs/` first, see above) | the same |
| One user cannot sign in / enroll MFA / gets no push | the core | `./okyouin diagnose --user <name> --since 2h` | the same (`facts/user.txt` is the user's timeline) |
| A RADIUS application (VPN, switch, firewall, RD Gateway) rejects or times out | the core | `./okyouin diagnose --protocol radius --device <NAS address>`, reproduce, Enter | `okyouin-diag-radius-<device>-<UTC>.tar.gz` |
| An OIDC or SAML application's sign-in fails | the core | `--protocol oidc` or `--protocol saml --device <browser or app server>`; add `--app <name>` for the facts of that app only | `okyouin-diag-<protocol>-…tar.gz` |
| Directory: logins, sync or "Test connection" fail | the core | `./okyouin diagnose --protocol ldap --device <domain controller>` | the same |
| Kerberos SSO falls back to the password page | the core | `./okyouin diagnose --protocol kerberos --device <user's computer>` | the same |
| Push / Web Push does not arrive | the core | `./okyouin diagnose --protocol push [--device <phone's public address>]` | the same |
| An application of another type (API, LDAP proxy, forward auth) | the core | `./okyouin diagnose --since 2h --user <who tried>` (no per-type facts: `--app` says so) | `okyouin-diag-<UTC>.tar.gz` |
| Windows logon: the agent cannot reach OkYouIn, logon / RDP / unlock asks nothing or refuses | the Windows computer, then the core | setup wizard: **Save diagnostics...**; installed: `okyouin-agent.exe --diagnose --out C:\Temp\okyouin-diagnostics.txt` (as administrator); on the core `./okyouin diagnose --protocol agent --device <computer>` | the `.txt` file and the core's archive |
| The MFA portal in the DMZ (Oky-Gate) does not open, shows an error, or the console shows the gate offline | the gate host, in `gate/` | `sudo ./oky-gate-install.sh diagnose --since 2h`; `--capture 60` adds 60 s of traffic on its public port while you reproduce | `gate/diagnostics/oky-gate-diag-<UTC>.tar.gz` (and the core's archive) |
| HA: failover, replication, a node or the witness out of the cluster | **every** node and the witness | `./okyouin diagnose --ha` | each node's archive (section 13, "Cluster diagnostics") |

**Inside an archive**: `summary.txt` first — the findings in plain words (the most telling
first: `[EMPTY]`, `[STALE]`, `[KEY]`), then the list of files with a line each — then one
directory per subject: host, containers, configuration, logs, network, TLS, the database facts,
the capture. **Secrets never ship**: passwords, shared secrets, keys, tokens, cookies and TOTP
seeds read `<MASKED>`; the master key and private keys are never read; a file in which a known
secret survived is left out and named. The exceptions, both said in `summary.txt` and on the
console: a **raw capture** (`capture/capture.pcap`, from `--protocol` or the gate's `--capture`)
is the traffic as captured, and **`--host-filter-logs`** ships logs that only this host's filter
saw. **An Oky-Gate** has no api and no database: its archive passes this host's filter alone —
the values of the gate's `.env`, of its containers' environments and the join token, plus the
patterns — and its `summary.txt` says so; the gate holds no database secret, its identity key and
the browser certificate's key are never read. It holds: host and clock, both containers (state,
health, versions, clock), the agent's state and trust (the pinned core certificate's facts), the
settings with secrets masked, the browser certificate (on disk and as served), listening ports,
and whether the core answers **from the host and from the agent container**: DNS, TCP connect,
TLS handshake, the core's certificate against the pin.

**Tools on the appliance** (OVA and ISO, for a support session over ssh): `ping`, `dig` /
`nslookup`, `telnet`, `nc` (UDP too), `traceroute`, `mtr`, `tcpdump`, `jq` (the JSON status
files), `lsof`, `strace`, `htop`, `tmux` (start it first: the session survives a dropped link
during a long update or capture — `tmux attach` to get back), `ethtool`, `iostat` (sysstat),
`nano`, `vim`, and Tab completion.

## 12. Uninstall

```sh
./okyouin uninstall                          # shows what goes and what stays, asks you to type DELETE-ALL-DATA
./okyouin uninstall --confirm=DELETE-ALL-DATA   # the same, unattended
./okyouin uninstall --keep-data [--yes]      # containers, networks, images only; volumes, .env, secrets/ stay
```

It removes what the installer and the stack made: the containers, networks and volumes of the
compose project `okyouin` (database, backups, TLS certificate), OkYouIn's own images (every name
and version under this install's `OKYOUIN_IMAGE_PREFIX-*`: the stack's, and the etcd agent, gate and docker CLI images an appliance preloads), `.env`, `secrets/` — **the master key** —,
the update directories, `dry-run/` and the install mark. It works without a `.env` (a first
install that did not finish). OkYouIn's copies of the upstream images
(`${OKYOUIN_IMAGE_PREFIX}-postgres:…`, `…-etcd:…`) go with its own; an image under any other
name — the host's own `postgres:16-alpine`, for one — is never touched. It leaves this bundle
directory (`rm -rf` it yourself), `diagnostics/` and Docker itself. On a cluster host (a database
node or the witness) it first asks the cluster's OTHER members whether they still count this host,
and refuses while they do (take it out first, section 13 "Removing a node"); when none of them
answers it needs `--confirm=NOT-A-MEMBER` as well (the cluster is gone for good). Run from another directory than the one the stack was installed from, it refuses and
names that directory. **Copy the archives and the master key off first** if you may want them
(`./okyouin backup export`, section 7). With `--keep-data`, `./install.sh` (offline:
`--images <archive>`) brings the installation back as it was.

## 13. HA cluster (two database nodes and a witness)

A cluster is two OkYouIn servers that share one database — PostgreSQL replicated by Patroni, one
primary and one streaming replica — plus a **witness**: a third host that runs only etcd, the third
vote that lets the cluster keep a majority when one node is lost. Every database node is a full
server under **its own public address** (console, RADIUS, SSO, Web Push). All of it is done by the
bundle's scripts with the parameters below; each script stops before changing anything when a
check fails, and says what, why and how to fix it. How the cluster behaves — failover, a cut-off
node, the accepted loss, network and witness placement, alerts — is in the operator guide
[HA.md](HA.md); this section has the commands.

> **Status (2026-11-16).** Three-host lab runs:
> the wizard build, failover, switchover, partitions, backup, restore, removing a node and adding it
> back, rebuilding the witness, `renew-cert`, `rotate-ca`, the rolling update and `diagnose --ha`.
> Not yet lab-tested: `remove-witness` / `witness-join.sh --leave`, `detach`, the update finisher and
> an interrupted update ([HA.md §12](HA.md#12-verified-on-real-hosts)).

**Prerequisites**

- Three hosts that meet section 1: two database nodes (a full install each), one witness (Docker
  only; it needs no install). Every host in the **same time zone** (`timedatectl set-timezone …`;
  the join refuses another zone) and **NTP-synchronised** (`timedatectl show -p NTPSynchronized`
  must say `yes`; the scripts refuse otherwise).
- **A trusted link between them.** etcd (2379, 2380) is encrypted, but PostgreSQL replication and
  the api's writes to the primary (**5432/tcp**) and Patroni's REST API (**8008/tcp**) are **not**.
  The hosts must reach each other over a private network or a VPN under your control.
- **Ports between the hosts**, admitted only from the cluster's hosts:

  | Port | Between | What |
  |---|---|---|
  | 2379/tcp, 2380/tcp | all three | etcd client and peer traffic |
  | 5432/tcp, 8008/tcp | the database nodes | PostgreSQL replication and writes; Patroni |
  | 9443/tcp | joining host → the node that admits it | the one-shot join channel (`lib/cluster-broker.py`), only while a join runs |

- **One host-firewall rule on every database node.** Patroni and the api dial the node's **own**
  address on 2379 and 8008 from the stack's Docker network (`EDGE_NET_PREFIX.48/28`, default
  `10.254.90.48/28`). A firewall that admits only the LAN drops that. With ufw, on each database
  node (its own address):

  ```sh
  sudo ufw allow proto tcp from 10.254.90.48/28 to <this node's address> port 2379,8008
  ```

  `lib/ha-convert.sh --prepare` and `ha-join.sh` test exactly this first and print the rule with the
  node's address when it is missing.
- The same release on all three: the bundle and the image archive (with `SHA256SUMS`).

**Steps with the wizard** (example: seed 192.0.2.40, witness 192.0.2.41, second node 192.0.2.42).
One command per step on the seed; the other hosts run the one command the seed prints for them.

1. On **.40 and .42**: install standalone (section 3), `./okyouin install --images ../okyouin-images-<ver>.tar.zst`.
   On **.41**: unpack the bundle only (`tar -xzf okyouin-bundle-<ver>.tar.gz && cd okyouin`).
   Add the firewall rule above on .40 and .42.
2. On **.40** — declare the cluster, prepare (nothing is restarted):
   `./okyouin cluster init --cluster okyouin --address 192.0.2.40 --witness 192.0.2.41 --node 192.0.2.42 --yes`
   It writes `config/cluster.yml` (the cluster's manifest: every member, `pg_allow_cidr`) and runs `lib/ha-convert.sh --prepare` with those values. Names are
   derived from the cluster's name — `<cluster>-node-1` for this node, `<cluster>-node-2`, … for the
   others (here `okyouin-node-1`, `okyouin-node-2`), and `witness` — unless you give `--name <name>`
   or `--node <address>=<name>`; a name cannot be changed later. `./okyouin cluster status` shows them. `--cluster` is the cluster's name (default `okyouin`; letters, digits, `.`, `_`, `-`,
   ASCII, at most 63). Without `--yes`, on a terminal, it asks for what is missing and checks each answer as it is given (a refused one is asked again); with `--yes` a
   value that would be refused stops step 2 before anything is written.
3. On **.40** — the witness and the conversion:
   `./okyouin cluster add-witness --address 192.0.2.41 --images ../okyouin-images-<ver>.tar.zst`
   It opens the join channel and prints the command for **.41** (run it there, in the bundle
   directory, adding `--images ../okyouin-witness-images-<ver>.tar.zst`: the witness needs only that
   archive and its `SHA256SUMS`, not the full one); once the witness has joined it runs
   `lib/ha-convert.sh --continue`, checks that .40 is the primary and the witness votes, and publishes
   the manifest into the cluster (etcd).
4. On **.40** — each further database node, one run per node:
   `./okyouin cluster add-node --address 192.0.2.42`
   A preflight asks every member first (fresh heartbeat, same topology, the new address inside its
   `PG_ALLOW_CIDR`, ≥ 3 etcd voters) and refuses with the cure on the node it names. Then it prints
   the command for **.42** — `./ha-join.sh --broker … --token … --pin …`
   (add `--images …`, and `--confirm DISCARD-LOCAL-DATA` when it asks, as below) — waits for the
   join, and checks that .42 votes, streams and has its roster row.
   **A node `init` did not declare** is declared by `add-node` itself: the manifest, this node's
   `.env`, and this node's `PG_ALLOW_CIDR` (its `/32` added and applied to the running PostgreSQL
   without a restart; the api is recreated so the cluster sees it). Every other database node whose
   `PG_ALLOW_CIDR` misses it is named by the preflight: run `./okyouin cluster sync` there, then
   `add-node` again.
5. `./okyouin cluster sync` on a node brings it up to date with the cluster (the cluster's
   `config/cluster.yml`, `DB_HOSTS` / `ETCD_*` from the roster and the live ring, `PG_ALLOW_CIDR`
   widened to every declared database node); `--yes` off a terminal. Exit codes of the wizard:
   0 done or nothing to do · 1 refused or failed (what, why, how; whether anything changed) ·
   2 wrong arguments · 3 (`add-witness`) converted and primary, the conversion's last step left.
   A cluster built with the steps below gets a manifest built from its roster and ring on its
   first `add-node` or `sync`. The manifest helper: `./lib/cluster-manifest.py --help`;
   `./okyouin cluster manifest-publish | manifest-fetch`.

**Steps without the wizard** (the low-level tools the wizard drives; the fallback):

1. On **.40 and .42**: install standalone (section 3), `./okyouin install --images ../okyouin-images-<ver>.tar.zst`.
   On **.41**: unpack the bundle only (`tar -xzf okyouin-bundle-<ver>.tar.gz && cd okyouin`).
   Add the firewall rule above on .40 and .42.
2. On **.40** (it becomes the seed and keeps its data):
   `./lib/ha-convert.sh --prepare --node-address 192.0.2.40 --witness witness=192.0.2.41 --peer okyouin-node-2=192.0.2.42`
   — writes the cluster's keys and certificates; nothing is restarted.
3. On **.40**: `./lib/cluster-broker.py --role witness --node-name witness --node-address 192.0.2.41` —
   it prints the command for the witness and waits.
4. On **.41**: run that command, with the image archive:
   `./witness-join.sh --broker 192.0.2.40:9443 --token <t> --pin sha256:<f> --images ../okyouin-witness-images-<ver>.tar.zst`.
5. On **.40**: `./lib/ha-convert.sh --continue --images ../okyouin-images-<ver>.tar.zst` — ends with
   "okyouin-node-1 is the primary" and sets its public address in the cluster.
6. On **.40**: `./lib/cluster-broker.py --node-name okyouin-node-2 --node-address 192.0.2.42` — prints the command.
7. On **.42**: run that command:
   `./ha-join.sh --broker 192.0.2.40:9443 --token <t> --pin sha256:<f> --images ../okyouin-images-<ver>.tar.zst`.
   When .42's own database holds more than a fresh install, the join refuses and lists it; add
   `--confirm DISCARD-LOCAL-DATA` to go on. The local database is replaced by the cluster's; a
   full dump of it and its old master key are kept in `pre-join-backup/` first (`--no-backup`
   skips the dump). The suggested command shows `<the same token>` in place of the token: paste
   the token from step 6 again.

**Each node's public address** — what people and clients open that node by (its OIDC issuer, SAML
entity IDs, Web Push origin, e-mail links) — is not asked: the seed takes its `system.base_url`
(the install sets it to `https://<IP>`), a joining node its own `system.base_url` (read before its
database is replaced), else `https://<its IP>`. Give both nodes the same URL only when your own
load balancer serves it. To change one: `./okyouin cluster public-url --node <name> --url <url>`
on any node, or Settings ▸ System ▸ Cluster. An older command's `--public-url` or
`--confirm TRUSTED-LINK` is ignored with a one-line notice.

**Checks** (on both database nodes)

```sh
./okyouin status                # every container healthy, then the cluster's verdict "Healthy": the leader
                                # and the replica in sync, each node's public URL, the etcd ring (3 voters)
```

`./okyouin cluster --help` lists the cluster commands (the wizard's and the api's). On the witness,
`./okyouin ps` shows its etcd only.

**Overrides** — only when they are true:
`--accept-unsynced-clock` (the clock is kept by other means than NTP), `ADDRESS_NOT_LOCAL_OK=1`
(the cluster reaches the host through NAT at an address it does not have), `--no-backup` (you took
a dump of the joining node another way), `EDGE_NET_PREFIX=<a.b.c>` in a node's `.env` when
`10.254.90.32/27` is taken on that host (the firewall rule then names that prefix),
`--node-name`, `--cluster-name`, `--pg-allow-cidr` on `--prepare`, `SKIP_PULL=1` (pull nothing; a
missing image is a refusal). Every script has `--help`.

**Exit codes** of `lib/ha-convert.sh` and `ha-join.sh`: 0 done; 1 refused or failed (the message says
what was and was not changed); 2 wrong arguments; 3 the node is converted or joined but one thing
is left — the message gives the single command that finishes it.

**Switchover** (planned handover of the primary, no data loss; run on any database node):

```sh
./okyouin cluster switchover --to <node>     # its name as ./okyouin cluster status shows it, e.g. okyouin-node-2
```

Writes pause for a few seconds while the leader moves. `./okyouin cluster --help` has the forced
variant for a leader that is gone (`--force --confirm FAILOVER`).

**The witness** is stopped and started on its own host with the same wrapper (it drives
`docker-compose.witness.yml` there, the witness's etcd only): `./okyouin stop`, `./okyouin start`,
`./okyouin ps`. While it is down the two database nodes keep working, but the cluster survives no
further loss (alert `cluster:etcd_member_down`); start it again soon.

**Removing a node** (run on a database node that STAYS; every step says what it changes first):

```sh
./okyouin cluster remove-node --node <node> [--yes]    # its name (cluster status), or --address 192.0.2.42
```

It reads the live ring and Patroni, refuses the current **leader** (`cluster switchover --to …`
first) and this node itself, says what is left when fewer than 3 etcd voters remain (one database
node + witness: losing the witness then makes it read-only — `./ha-deconvert.sh` is usually the
wanted end; two database nodes and no witness: no failover on a partition) and asks; then
publishes `config/cluster.yml` without the node, removes its etcd member, decommissions its roster
row and prunes this node's `.env` lists. The removed machine keeps a full copy of the data, and
`remove-node` stops nothing there: it **keeps serving** — RADIUS and logins answer, and its console
still writes into the cluster's database (its Patroni keeps streaming from the primary) — until one
of these two runs on it. Run it right away:

```sh
./okyouin uninstall --confirm=DELETE-ALL-DATA          # wipe it (refused while the ring still lists it)
./okyouin cluster detach --confirm FORK-MY-DATA        # or keep it as a SEPARATE standalone server
```

`detach` makes a second, independent OkYouIn with all the data and the master key (a fork): backup,
HA stack down, cluster keys out of `.env`, the data directory promoted in place, the inherited roster
reduced to itself. When no member of the old cluster answers, add `--confirm NOT-A-MEMBER`. A detach
stopped half way is finished by the same command. Run `./okyouin cluster sync` on the other database
nodes to drop the removed node from their `.env` lists (nothing reads them until their next
recreation). A ring member with no roster row is handed to `remove-witness` when the manifest
declares it the witness, and evicted as an unfinished join when it declares it a database node.

**A dead node** (the machine is gone), on a surviving node — the same steps, refused when the address
still answers on 2379:
`./ha-deconvert.sh --decommission-dead --node-name okyouin-node-2 --node-address 192.0.2.42 [--yes]`.

**Replacing a node** (same address, rebuilt or new machine): `./okyouin cluster add-node --address
192.0.2.42 --reinstall` on a database node — it evicts the member (as remove-node, never the
leader) and adds it again under its name. On the replacement machine, before the printed `ha-join.sh`
command: a fresh standalone install (`./okyouin uninstall --confirm=DELETE-ALL-DATA` if it still
holds the old one, then `./install.sh`). A new address is a remove-node plus an add-node.

**The witness leaves** once there are 3+ database nodes (refused with fewer, or when the voters left
would not keep a majority): `./okyouin cluster remove-witness [--yes]` on a database node, then on the
witness host `./witness-join.sh --leave` (its etcd down with its state, its key material and
OkYouIn's witness image deleted, `.env` kept as `.env.left-<UTC>`; refused while the ring lists it,
`--confirm NOT-A-MEMBER` when no database node answers). Until `--leave` runs the leader raises
`cluster:departed_witness_running`; a witness host that is gone for good:
`./okyouin cluster remove-witness --forget <address>`. A rebuilt witness at the same address:
`./okyouin cluster add-witness --address <w> --reinstall`.

**Tearing a whole cluster down**: on the node that stays to the end, `remove-node` every other
database node (and `./okyouin uninstall --confirm=DELETE-ALL-DATA` on each); `./ha-deconvert.sh` on
that last node (it becomes a standalone server, keeping the data); on the witness
`./witness-join.sh --leave --confirm NOT-A-MEMBER`; then, if the server is not to stay either,
`./okyouin uninstall` there. `ha-deconvert.sh` lists every machine the manifest declared (a join
that never finished included) — each needs `./okyouin uninstall --confirm=NOT-A-MEMBER --confirm=DELETE-ALL-DATA`.

Exit codes of `cluster-remove.sh`, `remove-witness`, `--leave`: 0 done (or nothing to do) · 1
refused or failed (what, why, how; whether anything changed) · 2 wrong arguments.

**PG_ALLOW_CIDR after a restart.** The value `add-node` / `sync` widen and apply live is also kept in
`config/pg-allow-cidr/PG_ALLOW_CIDR` (written from `.env` by the tooling and by every
`./okyouin up | start | restart`), which `okyouin-db` reads at each start in preference to its
environment — so a restart or a reboot keeps it. A node converted with an older bundle gets the
mount at its next recreation (`./okyouin up -d`; on the leader switch over first).

**Backups on a cluster.** `./okyouin backup` runs on any node that reaches the primary and lands in
**that node's** backups volume (the scheduled one runs on the leader). Each archive also carries the
cluster's etcd CA, **sealed** under the master key: the tooling seals `config/etcd-ca` into
`config/etcd-ca-sealed/etcd-ca.sealed` (0640, the node's files group `OKYOUIN_FILES_GID`, section 8) at `--prepare`, at
the join, after a restore, and on every `./okyouin up | start | restart` of a node whose sealed copy
is missing or older than the CA or the master key. The api reads only that sealed copy, never
`config/etcd-ca`. When a node's archives lack it, the alert **Backup without the etcd CA**
(`backup:incomplete@<node>`) says so; on that node:

```sh
./okyouin seal-etcd-ca        # seal it now (it says when the api needs ./okyouin up -d first)
./okyouin backup              # the next archive carries it; the alert resolves
```

A cluster converted with an older bundle gets there the same way once this bundle's files are in
place: `./okyouin up -d` on each database node (seals, recreates the api with the sealed mount),
then `./okyouin backup`.

**Restore on a cluster** runs on the **leader** only, and only while every database node streams
from it. Find the leader with `./okyouin cluster status`; copy the archive there if it is in another
node's volume (`./okyouin backup export <name> <dir>` on that node). Then, on the leader:

```sh
./okyouin restore okyouin-backup-<UTC>.tar [--yes] [--allow-degraded]
```

Before anything is copied or stopped it asks the cluster (`restore preflight`); a refusal changes
nothing and costs no downtime: exit 1 with what / why / how — not the leader (it names the leader
when Patroni answers, and how to carry the archive there), no writable primary (this node is cut
off or a failover is under way), or a database node not streaming (wait, or go on knowingly with
`--allow-degraded`: that node takes the restore only once it streams again). Then as on a single
server: key and version check and the typed `yes` (the api still runs), then stop the api, load,
start the api, restart RADIUS and winbind **on this node**.
The other nodes take the data by replication (nothing to run there; each re-renders RADIUS within
about 30 s; console sessions end everywhere) — check with `./okyouin cluster status`. Last, the
archive's etcd CA: installed as `config/etcd-ca` (and sealed again) when the cluster trusts it, left
as it is when it is the same one, **set aside** as `config/etcd-ca.restored-<UTC>` (0700, with the
`rm -rf` to delete it) when this node trusts another CA (rotated since, or another cluster's); an
archive without one is said and changes nothing.

**etcd certificates — the etcd agent.** Every member (each database node and the witness) runs a
small container, `okyouin-etcd-agent`, beside its etcd. On its own it:

- renews **this member's** etcd certificate (`config/etcd-tls/etcd-server.crt`, valid 825 days)
  **45 days** before it ends, with the cluster CA key on this machine's disk. The new certificate
  keeps the member's key and exactly the addresses the old one named, and replaces the file in one
  atomic step. **Nothing restarts**: etcd presents it on its next connection (the agent has no
  access to Docker at all). An already expired certificate (a machine off for months) renews the
  same way;
- sends the CA key to a member that has none (encrypted to that member's own certificate, and
  accepted there only if it belongs to the CA that member already trusts);
- carries out the steps of `./okyouin cluster rotate-ca` (below).

It gets no port, no Docker socket and none of `.env`'s secrets: only `config/etcd-ca` and
`config/etcd-tls`, a read-only root filesystem and three capabilities that keep file owners. The
CA key stays the operator's (0600) on every member — the witness holds it too, so protect the
witness as you protect a database node. What the agent did is in its log, on that host:

```sh
./okyouin logs etcd-agent                 # "etcd certificate: … left, renewed automatically at 45 days"
./okyouin cluster renew-cert              # renew THIS member's certificate now (works on the witness)
./okyouin cluster renew-cert --all        # every member renews its own; run it on any member
openssl x509 -in config/etcd-tls/etcd-server.crt -noout -enddate      # this member's end date
openssl x509 -in config/etcd-ca/ca.crt -noout -subject -enddate       # the cluster CA (10 years)
```

`--all` shows one line per member (old and new end date) until all have answered or two minutes
have passed (`--timeout <s>`), then checks which certificate each member actually serves; it exits
non-zero unless every member renewed and names what to fix where ("is its agent running?").

**Replacing the etcd CA** (`./okyouin cluster rotate-ca [--yes] [--timeout <s>]`). The cluster CA
lives ten years and is never renewed — it is **replaced**, with the cluster running: a new CA is
made, and every member is moved onto it, re-issuing each member's certificate on the key it already
has. Nothing restarts. Run it:

- after `remove-node`, `remove-witness` or `detach` of a machine that was **not wiped** — it took a
  copy of the CA key along, and so did its backups (each of those commands ends by saying so);
- when the key may have leaked (a lost disk, an archive in the wrong hands);
- before the CA ends (once it has ended this command cannot help — see *expired etcd CA* below).

Step by step:

1. Every member up and answering, every member on **the same release** (finish a rolling update
   first). A member that is gone for good is taken out first (`remove-node` / `remove-witness`): a
   rotation never skips a member.
2. On any member — a database node is the better choice — run `./okyouin cluster rotate-ca`. It
   asks every member's agent before it changes anything (a member that does not answer or runs
   another release is named, nothing changes), shows the plan and asks once (`--yes` without a
   terminal).
3. A table (MEMBER / KIND / STEP / STATUS), one member at a time, **the witness first**: **trust**
   (the member receives the new CA and trusts both), **serve** (its certificate re-issued from the
   new CA, checked by a TLS handshake), **settle** (the new CA becomes its only one; the first
   settle is the point of no return), **verify**. It ends `✓ etcd CA rotated: <old> → <new>`.
   Exit 0 done, 1 refused (nothing changed), 3 stopped part way.
4. On **every database node**: `./okyouin seal-etcd-ca` (or `./okyouin up -d`, which does it by
   itself), then `./okyouin backup` — until then that node's backups carry the old CA.

While it runs it holds the cluster lock: `./okyouin update`, `add-node`, `add-witness`,
`remove-node`, `remove-witness` and `renew-cert --all` refuse with `its 'rotate-ca' started at …`
(a run that died frees it within two minutes). **If it stops part way** it says what stopped it and
what to do — usually a member to bring back (on that host `./okyouin up -d --no-deps etcd-agent`;
`./okyouin logs etcd-agent` says why it stopped) or to take out of the cluster; then run **the same
command again**. A re-run first puts every member back on one CA, reading the direction from the
members' own files: stopped before the point of no return → the attempt is undone and a fresh
rotation follows; stopped after it → the attempt is finished (`The rotation is complete.`). There
is no resume / abort / skip — running it again is all three. Until a re-run has completed it,
`add-node` and `add-witness` refuse (a joining node would get one CA of two), `remove-node` /
`remove-witness` work (a dead member must be removable), and `./okyouin update` only warns.

**A node that was down during the rotation.** The rotation does not start without it (step 1), and
a member that stops answering half-way stops the run. Bring it back (`./okyouin up -d` there), or
take it out of the cluster, and run `rotate-ca` again — it finishes or undoes the attempt. A member
whose files hold a CA the cluster no longer uses is *out of sync* (next paragraph).

What it protects against: the old key becomes worthless to whoever holds it **offline** (an
unwiped machine, a stolen disk, an old archive). It does not protect against someone who holds the
old key **and reaches 2379 while it runs** — take such a machine out and firewall it first. The CA
guards etcd only; the master key and the database passwords are not changed by it. An archive taken
before a rotation carries the old CA: a restore sets it aside (`config/etcd-ca.restored-<UTC>`).

**etcd CA out of sync.** Each member signs with `config/etcd-ca/ca.crt`, and that CA must be among
those its `config/etcd-tls/ca.crt` trusts — the same CA on every member. An interrupted rotation
never leaves this state; a `config/etcd-ca` copied back from an older archive, from another cluster
or edited by hand does. `rotate-ca` or the agent's log names the member. There:

- its `config/etcd-ca` is older than the cluster: delete `config/etcd-ca/ca.key`, `ca.crt` (and
  `next.crt`, `next.key` if present). Its agent asks the ring and another member sends the current
  CA within five minutes (`./okyouin logs etcd-agent` shows it arrive); then `rotate-ca` again if
  that is what sent you here;
- it holds only an old CA, or that did not help: re-join it — `./okyouin cluster remove-node --node
  <name>` (or `remove-witness` and `./witness-join.sh --leave` there), then `add-node` /
  `add-witness` again;
- `rotate-ca` says the member it runs on holds no key for the cluster's CA: run it on another
  member, then put this one right as above.

**expired etcd CA.** Once the CA has ended, nothing on 2379 verifies any member and `rotate-ca`
cannot help. Put a new CA in place by hand with `ha-etcd-ca.sh`, made on one database node (node-1):
(1) on every member, `./lib/ha-etcd-ca.sh make-csr config/etcd-tls <member name>` and note the addresses
of `openssl x509 -in config/etcd-tls/etcd-server.crt -noout -ext subjectAltName`; copy the `.csr`
to node-1; (2) on node-1, `mv config/etcd-ca config/etcd-ca.expired` and `./lib/ha-etcd-ca.sh init-ca
config/etcd-ca`; (3) on node-1, `./lib/ha-etcd-ca.sh sign-csr config/etcd-ca <name>.csr <name>.crt
<the same addresses>` for each member; (4) on every member, `<name>.crt` over
`config/etcd-tls/etcd-server.crt`, node-1's new `ca.crt` over `config/etcd-tls/ca.crt` and — on every
member but node-1 — node-1's `config/etcd-ca/ca.crt` and `ca.key` into `config/etcd-ca/` (0600; copy
the key over SSH and delete every copy made on the way); (5) nothing restarts; `./okyouin cluster
status` shows a leader again within minutes; `./okyouin seal-etcd-ca` on every database node; then
delete `config/etcd-ca.expired`.

**OpenSSL 1.1 hosts (RHEL 8, Ubuntu 20.04, Debian 11).** `ha-etcd-ca.sh` never reads the host's
`openssl.cnf`: the CA and every certificate are made from its own settings, so they come out the
same on OpenSSL 1.1 and 3.x, and each is checked with `openssl verify` before it is left on disk
(leaves strictly, `-x509_strict`, as the api's Python 3.13 checks them; every leaf names its CA's
key). An earlier `init-ca` on an OpenSSL 1.1 host made a CA with every extension twice, which no
client accepts; run again over such a CA, `init-ca` moves it to `config/etcd-ca.unusable-<time>`
(kept, not deleted) and makes a new one, saying so. Only OpenSSL's own verdict moves a CA: if
`openssl verify` cannot run on the host, `init-ca` stops and leaves the CA as it is. An expired CA
is whole and left as it is (above). `issue` and `sign-csr` refuse to leave a certificate a strict
verifier rejects, and a key and certificate already in the output stay as they were.

**Updating a cluster (rolling update).** The same `./okyouin update --from <bundle> [--images
<archive>]` (or, with internet, `./okyouin update --version <new>`: the bundle is downloaded and
verified, then the same path runs) as on a single server, one machine at a time, in this order: **every replica, then the
leader, then the witness**. Copy the new bundle (and image archive) to every machine first; the
witness takes `okyouin-witness-images-<new>.tar.zst` (etcd and its agent only). Given the full
archive, a witness loads the witness archive instead when it lies beside it, else the full one. You do
not have to work the order out: run it on any member — on the wrong one it refuses **before it
writes anything** and names where to start (`Start here: node-2 (192.0.2.42) → ./okyouin update
--from okyouin-bundle-<new>.tar.gz`). Every run ends with a table of the cluster (each member's
role, the version it recorded, its state, which one is next). Schema migrations run once, on the
leader.

- **On a replica** the containers are recreated on the new images and the api waits for the
  leader's new schema; RADIUS and the console on that node stay down until then (about a minute on
  the lab when the release has no schema change; the other node keeps serving). The run returns
  within about two minutes (`awaiting-schema`) and says to update the leader next. A small helper
  container, `okyouin-update-finisher`, stays behind and starts the rest as soon as the api is
  healthy, then removes itself (its trail: `.okyouin-update.log`). No second run is needed; it
  survives a logout and a reboot and gives up after 24 h with the reason in the table.
- **On the leader** the update also takes the database dump — the cluster's rollback point — and
  writes the only `ROLLBACK.txt` with a database step (restore on the current leader only; the
  replicas follow by replication). A replica's `ROLLBACK.txt` has no database step: never run
  `dropdb` on a replica. Recreating the leader's database container is a failover, which is why it
  goes after the replicas.
- **On the witness** (last) only its files and the version line in its `.env` change; its etcd agent
  is recreated on the new version (it alone); its etcd is
  recreated only when the release changes its definition, and then only on a healthy ring. It waits
  (up to 15 min) for the database nodes' finishers and refuses, naming the node, if one failed.

**One update at a time.** A run takes the cluster's update lock in etcd before it changes anything;
`add-node`, `add-witness`, `remove-node`, `remove-witness`, `ha-deconvert.sh` and `rotate-ca` take the same lock.
`NOT updating: node-2 is being updated right now …` (or `another command is changing this cluster
right now — node-1 … its 'add-node' started at …`) means wait for that run to end there, then run
the printed command again. A run that died frees the lock by itself within two minutes. When etcd
has no quorum the update refuses and changes nothing (`./okyouin diagnose`).

**If an update stops half-way:** read the last lines (they say what was done) and run the same
command again on that node — it finishes from where it stopped; on a node already on the version it
only starts what is not running, or restarts a missing finisher. `./okyouin down` removes a pending
finisher (the next `update` starts it again). To skip the order on a cluster you are repairing:
`--allow-out-of-order --confirm OUT-OF-ORDER` (logged in `.okyouin-update.log`, marked `!` in the
table); it never skips the lock. A cluster still on a bundle older than this feature refuses
`update` on its members: there, run the NEW bundle's updater from the installed directory once —
`OKYOUIN_BUNDLE_DIR=$PWD bash /path/to/new/okyouin-update.sh update --from /path/to/new`.

**Cluster diagnostics** (`./okyouin diagnose --ha [--out <dir>] [--log-lines <n>]`). When the
cluster misbehaves — a node will not start or join, a failover did not happen, `cluster status`
cannot be run, an update or a CA rotation stopped — run the **same command on every machine: each
database node and the witness**, and send all the archives together. Most cluster faults are
disagreements between machines (a secret, a timeline, the member list, a version), and one machine
cannot see a disagreement on its own. It is safe at any time, on a node whose database will not
start, on a standalone server and on the witness. It reads and changes nothing; it starts short-lived
probe containers from images already on the host (the database image, etcd's) and never pulls one.
- **What it reads:** this node's containers and the compose files they were created from, volumes,
  clock sync and disk; the declared topology from `.env` and `config/cluster.yml`; Patroni's view
  (members, roles, timelines, lag, history — from this node, else from any database node) and the
  clock difference to each peer; the etcd member list, each member's own health, the update records
  `/okyouin/update/members/*` (each member's version), departed-witness records, a CA rotation mark
  (and, when there is one, whether the update lock is the rotation's — a rotation running now); this node's PostgreSQL (timeline from the data volume even when the database
  is down, replication, slots, WAL size); each node's write routing from the roster's heartbeats;
  reachability of every declared member on 2379/2380/5432/8008 and the console port, from the host
  and from the Docker network (this node's own 2379/8008 too: the firewall "hairpin"); a replicator
  login to every database node when the api is down (otherwise the api's own connectivity matrix);
  the etcd CA(s) this member trusts and signs with, its etcd certificate's expiry and addresses; the
  last lines of the database, etcd, api, etcd-agent and update-finisher logs and `.okyouin-update.log`.
- **What it prints:** a verdict ("Healthy — any one machine can be lost", "Degraded — …", "FROZEN —
  …"), **one next step**, and findings with their cure (known log lines such as two etcd rings or a
  wrong replicator password, a node that cannot be reached, a lagging or diverged replica, an
  unfinished CA rotation, a certificate near expiry, an even number of voters, …).
- **What it never includes:** a password, key or token. Values that must be identical on every
  node (the database and replication passwords, `SECRET_KEY`, `RADIUS_INTERNAL_TOKEN`, the Patroni
  password, the master key, the cluster id) appear only as 12-hex fingerprints, plus one
  `cluster-fingerprint` line — the same string on every database node means they all agree. Log
  lines are masked (passwords, tokens, `Authorization`, DSN passwords). CA keys are named, never
  read. Addresses, node names and member lists are included: they are the point of the archive.
- **Where it goes:** `diagnostics/okyouin-diag-ha-<node>-<UTC>.tar.gz` in the bundle directory (or
  `--out <dir>`); the summary is also printed on the screen. `./okyouin diagnose` without `--ha` is
  the single-node archive and is unchanged.

**On a cluster node** the wrapper merges the HA files by itself. `./okyouin down -v` and
`./okyouin uninstall` are **refused** there: they would take a voting member and a copy of the
data away without the cluster knowing. A node leaves a running cluster with `./okyouin cluster
remove-node` or `detach` (above); on the cluster's last database node `./ha-deconvert.sh` makes it a
standalone server again (`./ha-deconvert.sh --help` says when which variant applies).

## 14. Oky-Gate (the MFA portal in the DMZ)

An **Oky-Gate** puts the users' self-service pages (sign-in, MFA setup, Web Push pairing, password
links) on a host in the DMZ, while the OkYouIn server stays inside. The gate holds no database and no
keys: it relays a fixed list of API calls to the core, signed with its own identity, and serves
everything else as 404. It is installed like a witness: on its own host, from the unpacked bundle,
with **one** command. Which methods and features a gate offers is set per gate in the console.

**Prerequisites**

- A host (VM) with Docker Engine 24+ and the compose plugin, `openssl` and `curl`; on the OkYouIn
  appliance choose **Shell** in the first-boot menu (the images are already on its disk).
- **NTP-synchronised** clock (every request is signed with a timestamp; the core accepts ±300 s).
- Inbound **TCP 443** (or `--https-port`) from the users; outbound HTTPS from the gate to the core only.
- A gate in the console: **Settings ▸ Oky-Gate ▸ Add** (name, public address). The dialog shows,
  once, the install command with a **join code** in it (single-use, valid 60 minutes; **Connect →
  Issue new token** gives a fresh command).

**Install** — in the bundle's root directory (appliance: `/opt/okyouin`), paste the command the
console shows:

```sh
cd /opt/okyouin && ./okyouin gate install okyg1.eyJjb3JlIjoi…
```

The join code (`okyg1.…`) carries the three things the gate needs: the core's address (the one you
reached the console with; the dialog lets you change it when the gate reaches the core under another
name), the gate's public name, and the one-time join token. The wrapper runs itself under `sudo`
when you are not root, decodes the code and runs `gate/oky-gate-install.sh` with the address and the
name, handing it the token on stdin. Run `./okyouin gate install` without the code to paste it at a
prompt instead (input hidden; it then never sits in the shell history). Every installer option below
goes after the code, e.g. `./okyouin gate install okyg1.… --tls-cert gate.crt --tls-key gate.key`.
A gate host has no core install: `./okyouin gate …` needs no `.env`.

The long form, for scripts (the same installer, without the wrapper):

```sh
cd /opt/okyouin/gate
sudo ./oky-gate-install.sh --join-code okyg1.…        # or the bare code as the argument
sudo ./oky-gate-install.sh --core https://core.example.lan --token-file - --public-host mfa.example.com
# (paste the join token at the prompt, input hidden; the token alone is never an argument)
```

Without `--tls-cert`/`--tls-key` the installer generates a self-signed certificate for
`--public-host`; browsers warn and **phones refuse Web Push pairing** until a trusted one is
installed (below). Other parameters: `--https-port <port>`, `--core-trust pin|ca|any` (default
`pin`: the core's certificate is pinned at first contact; `ca` with `--core-ca <pem>`),
`--images ../../okyouin-gate-images-<ver>.tar.zst` (a host that cannot pull; not needed on the
appliance), `--accept-unsynced-clock`, `--dry-run` (every check, nothing started; exit 2 on a
refusal), `--no-start`. In the long form the token is never an argument: `--token-file <path>`, `-`
(stdin or the prompt), or `OKY_GATE_JOIN_TOKEN`; `--core`/`--public-host` given beside a join code
win over the code's.

The installer checks the host and the clock, asks the core whether the token is good, checks that
the gate's image speaks the core's gate contract (an outdated bundle is refused and the release to
use is named), writes `.env`, `join/join.token` and `tls/` beside it, starts the two containers
(`gate-agent`, `gate-web`; compose project `okyouin-gate`) and waits until the gate is **RUNNING**
(exit 0). Otherwise it prints the state, the reason and the fix (exit 1). The console then shows
the gate **Online**. `tls/`, `join/` and `trust/` are mode 750, owner root, group **`okyouin`**
(`okyouin-files` where `okyouin` is a login user's own group, as on the appliance): a dedicated host
group the installer creates when missing; both containers get its gid as a supplementary group
(`OKY_GATE_FILES_GID` in `.env`). A gate installed by an earlier build used gid 999 (Ubuntu:
`systemd-journal`): re-running the install command (no token needed) moves the files to the group. Re-running it is safe: without a token it keeps the enrollment, with a **fresh**
token it re-enrolls (a new key pair).

**Day to day** — from the bundle root the wrapper runs the same commands (under `sudo` by itself):
`./okyouin gate status`, `./okyouin gate tls …`, `./okyouin gate diagnose …`, `./okyouin gate --reset-trust`.

| Command (in `gate/`) | What |
|---|---|
| `./oky-gate-install.sh status` | state, gate and core versions, contract, core pin, identity, last heartbeat, the browser certificate; no network call; exit 0 = RUNNING. Without `sudo` the certificate is not readable (`tls/` is root's and the files group's) and it says so: `sudo ./oky-gate-install.sh status` shows it |
| `sudo ./oky-gate-install.sh tls --cert gate.crt --key gate.key [--chain ca-chain.pem]` | replace the browser certificate: key and certificate must match, be valid now and name the public host in their SAN; it shows the new certificate (subject, SAN, issuer, validity, SHA-256) next to the one served now, warns when this host's CA store does not trust it (usually the intermediate is missing: add `--chain`), and asks `Apply this certificate on the gate? [y/N]` at a terminal (`--yes` skips the question; scripts are not asked); installed atomically, nginx reloaded, the previous pair kept as `tls/*.prev` (the pair already installed and served: nothing changed, `.prev` untouched); it asks the agent to heartbeat at once and waits for the core to show the new SHA-256 (the gate's **Certificate** tab), stopping at once when the gate cannot talk to the core (`TRUST_MISMATCH`, `REENROLL_REQUIRED`, …) |
| `sudo ./oky-gate-install.sh tls --rollback` | put the previous pair back |
| `sudo ./oky-gate-install.sh --reset-trust` | the core's certificate was replaced by one with another key on purpose (state `TRUST_MISMATCH`): pin the new key (a certificate re-issued over the same key needs nothing) |
| `sudo ./oky-gate-install.sh diagnose [--since 2h] [--capture SEC]` | one archive for support (`gate/diagnostics/oky-gate-diag-<UTC>.tar.gz`): host, containers, state and trust, settings (secrets masked), certificate, ports, whether the core answers from the host and from the agent; read-only (section 11, "Support guide") |
| new join token + the install command again | the core refuses the gate (`REENROLL_REQUIRED`: revoked, deleted) or the gate moves to another core (`--core <new>`, and `--reset-trust`) |

**Windows logon through the gate** (remote offices that see only the gate; since 1.0.0, gate contract 4): set the
Windows-logon application's **Address** to the gate (Settings tab, Agents card); the Connect tab then shows the
gate's URL as `OKYOUIN_URL`. Agents already installed are re-pointed and their old host entries deleted on the
Hosts tab (docs/spec/windows-logon.md §5.6). An installed agent keeps its old TLS pin (a self-signed core's key), and
`msiexec` cannot clear it: an empty property (`OKY_PIN_SET=1 TLS_PIN=""`) counts as not given, and `TLS_PIN=none`
would be taken as a literal pin. For a gate with a trusted certificate (Let's Encrypt) run once on each host,
elevated, the token on stdin:
```powershell
Get-Content \\fs01\OkYouIn$\enrollment-token.txt | & "$env:ProgramFiles\OkYouIn\Agent\okyouin-agent.exe" --set-server https://<gate> --set-pin none --set-enrollment-token -
```
(`--set-pin "<gate pin>"` instead of `none` for a self-signed gate). The setup wizard's Change connection with an
emptied pin field does the same by hand. Delete the host's old entry on the Hosts tab first if the registration is
refused with 409 `HOST_ALREADY_REGISTERED`.

Updating a gate in place (`--update`) is not available in this release: the installer refuses it
and says so. To move a gate to a new release (the console's **Update required** badge, the alert
"Oky-Gate <name> needs an update"), unpack that release's bundle over the installed one on the gate
host (`cd /opt && tar xf okyouin-bundle-<ver>.tar.gz`; the gate's `.env`, `tls/`, `join/` and `trust/`
in `gate/` are not in the bundle and are kept), issue a new token (**Connect ▸ Issue new token**) and
run the command it shows: `cd /opt/okyouin && ./okyouin gate install okyg1.…` (add
`--images ../okyouin-gate-images-<ver>.tar.zst` on a host that cannot pull). The installer re-enrolls
the gate, keeps its certificate and refuses a bundle whose gate does not speak the core's contract.

