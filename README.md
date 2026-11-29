# OkYouIn — deployment

![tests](https://img.shields.io/badge/tests-12152%20passing-brightgreen) &nbsp;·&nbsp; [Testing &amp; quality →](TESTING.md)

OkYouIn is a self-hosted authentication and multi-factor (MFA) server: one sign-in policy
for everything your users log in to.

- **RADIUS** for VPNs and network devices (OpenVPN, FortiGate, Cisco, Arista, MikroTik,
  Windows NPS / RD Gateway, Linux PAM, …), with accounting and BlastRADIUS protection
- **OpenID Connect provider** and **SAML identity provider** for web applications, and
  **forward authentication** for any web site behind nginx, Traefik or Caddy
- **Windows logon agent** — MFA at the console, on unlock and over RDP
- Second factors: **authenticator app (TOTP)**, **Web Push** to the user's phone or browser
  (no app store app), **Telegram** approve / deny, **e-mail** code or link
- Users from **LDAP / Active Directory** (Kerberos single sign-on included) and
  **Microsoft Entra ID**, or local accounts
- Policies by user, group, application, network, country and time; audit, access and
  RADIUS logs; alerts; syslog forwarding; encrypted scheduled backups
- **High availability**: two database nodes and a witness, automatic failover
- **Oky-Gate**: the users' sign-in and MFA pages, and the web applications' sign-in, on a
  host in the DMZ

This directory is everything you need to run OkYouIn from published Docker images — no
source. **Full step-by-step runbook: [INSTALL.md](INSTALL.md)** (cluster: [HA.md](HA.md)).
What was tested and on what: [TESTING.md](TESTING.md).

## Requirements

- A 64-bit Linux host with systemd (Ubuntu 24.04 / 26.04 LTS tested), 2 GiB RAM, 10 GiB
  free disk (3 GiB is the hard floor)
- A non-root user with `sudo`
- Docker Engine **24.0 or newer** with the compose plugin **2.20 or newer** (`bootstrap.sh`
  installs it); `openssl`, `ss`, `tar`, `flock`
- Open inbound ports: **443** (console, SSO portal, Windows agents, Web Push), RADIUS
  **1812/1813 udp** if you use it, **3478 udp** for the optional Web Push UDP check
- An NTP-synchronised clock (TOTP codes, Kerberos and certificates depend on it)

`install.sh` checks all of this first and says what to fix.

## Install

Each way ends at the console address and the first administrator's login. Today a release
is installed from GitHub (1); the appliance images (2, 3) will be published with a later
release.

### 1. From GitHub (any Linux host)

Copy-paste on a fresh host — download, unpack, install Docker, start OkYouIn:

```bash
# 1 — download and unpack the latest release, check it against the release's checksums
curl -fsSLO https://github.com/TaranacLabs/okyouin/releases/latest/download/okyouin-bundle.tar.gz
curl -fsSLO https://github.com/TaranacLabs/okyouin/releases/latest/download/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
tar xf okyouin-bundle.tar.gz
cd okyouin

# 2 — install Docker + compose plugin (skips if already present), then log out and
#     back in so the docker group applies (or run: newgrp docker)
sudo bash bootstrap.sh

# 3 — configure + start OkYouIn (asks for the first administrator's name, generates every secret)
./okyouin install
```

This repository holds the same files as the bundle, so `git clone
https://github.com/TaranacLabs/okyouin.git && cd okyouin` instead of step 1 works too.

A **pre-release** is never "latest"; take it by its version:
`curl -fsSLO https://github.com/TaranacLabs/okyouin/releases/download/v<version>/okyouin-bundle-<version>.tar.gz`.

`./okyouin install` (it runs `install.sh`) **generates every secret**, writes `.env`, pulls the images and starts the
stack, then sets the server's address (`system.base_url`) to `https://<this host's IP>` when it
is empty — change it in **Settings ▸ General**. Later releases are installed with `./okyouin update` (below) — not by unpacking a new
bundle over this one. Services run with `restart: unless-stopped`, so the stack comes back
after a reboot.

**No registry access (offline)?** Install from the release's image archive, attached to
every GitHub release next to the bundle: `./okyouin install --images ../okyouin-images-<ver>.tar.zst` — see
[INSTALL.md](INSTALL.md), section 2.

### 2. Virtual appliance (OVA) — with a later release

A VMware **OVA** with Ubuntu, Docker, this bundle and the container images already inside.
Import it, power it on, and a wizard on the console asks for hostname, network, timezone,
time servers and a new login password, then installs OkYouIn **offline** — no Docker
install, no registry access, none of the steps above. Lab-tested on VMware ESXi 6.7 (BIOS
firmware).

### 3. Offline installer (ISO) — with a later release

A bootable ISO for a machine (physical or virtual) with **no internet at all**: it installs
Ubuntu Server, prepares the same system the OVA ships, and runs the same wizard. Lab-tested
on VMware ESXi 6.7 with BIOS and with UEFI + Secure Boot.

The OVA and the ISO are not published yet: they will come with a later release, each with
its `SHA256SUMS`. Until then, install from GitHub (1), online or offline from the image
archive.

> Back up `secrets/master_key` and `.env` off this host. Losing the master key makes every
> stored secret undecryptable, and every backup archive unreadable (INSTALL.md, section 8).

## Update to a new version

One command updates **both** the container images and the bundle files (this wrapper,
compose, installer, docs):

```bash
./okyouin version    # show the installed version, what the containers run, and the latest release
./okyouin update     # update to the latest STABLE release from GitHub (no version to type)
```

`update` pulls the new images while your stack keeps running, takes a safety backup (a
configuration archive and a full database dump, the rollback point), swaps the bundle files,
**leaves your `.env` and `secrets/` alone** apart from pinning the new version (it lists any new
settings you may want to add), and restarts. Database migrations run automatically when the
api starts. It refuses a downgrade. An update that stops half-way is finished by running
`./okyouin update --version <new>` again (no new download); to go back, follow the
`ROLLBACK.txt` it wrote. A pre-release,
which a plain `update` never picks, is taken by its version (`./okyouin update --version <version>`).

**Air-gapped / no internet?** Copy the new release's bundle (and its image archive) onto the
host and:

```bash
./okyouin update --from ../okyouin-bundle-<new>.tar.gz --images ../okyouin-images-<new>.tar.zst
```

On an HA cluster the same command runs node by node in a fixed order — see [HA.md](HA.md).
Details: [INSTALL.md](INSTALL.md), section 9.

## Day to day

Use the `okyouin` wrapper (short for the full compose invocation):

```bash
./okyouin status          # status and health of every service
./okyouin logs -f api     # logs
./okyouin down            # stop (data preserved in volumes)
./okyouin up -d           # start
./okyouin diagnose        # a diagnostic archive for support, secrets masked
```

**Locked out of the console?** From the server:

```bash
./okyouin unlock alice            # unlock one account (--all: every locked account)
./okyouin reset-password alice    # new one-time password, changed at next login
./okyouin create-admin            # create or repair an administrator
```

## Backup & recovery

Scheduled backups are **on by default**. Archives hold the configuration database and this
host's `.env`, encrypted with the master key. `./okyouin backup` takes one now,
`./okyouin restore <archive>` brings one back (INSTALL.md, section 7). **Keep a copy of
`secrets/master_key` off this host**: the archives cannot be opened without it.

## Licensing

A new installation runs with every feature for a **60-day trial** (no license file, no
sign-up). After the trial it keeps working as a free installation of up to **10 active
users**. More users are unlocked by an **offline, signed license file** — no phone-home:

1. `./okyouin installation-id` (or **Settings → License** in the console) shows this
   installation's id.
2. Send it to **support@taranac.pro**; you receive a license file bound to it.
3. Upload it on **Settings → License**.

Sign-ins are never blocked by licensing: the only limit is the number of active users.

## High Availability

Two database nodes (one read-write primary, one replica) plus a witness host, automatic
failover, and sign-in that keeps answering on a replica while no primary is reachable. It is
built on an existing single-node install with `./okyouin cluster init`, `add-witness` and
`add-node`. **Full deploy + operate runbook: [HA.md](HA.md).**

## Oky-Gate (DMZ portal)

The users' self-service pages (sign-in, MFA setup, Web Push pairing, password links) and the
sign-in of OIDC, SAML, API and forward-auth applications published on the gate's address, on a
host in the DMZ, while the OkYouIn server stays inside. The gate holds no database and no keys. It is
installed with the one command the console shows (`./okyouin gate install <join code>`, in this
bundle's directory): [INSTALL.md](INSTALL.md), section 14.

## What runs

| Service    | Role |
|------------|------|
| `web`      | nginx: TLS, the React console and the SSO portal, proxy to the api |
| `api`      | FastAPI control plane: policies, MFA, OIDC / SAML, Windows agents, background jobs |
| `radius`   | FreeRADIUS, asking the api for every decision |
| `winbind`  | Active Directory machine account (MS-CHAPv2 for domain accounts) |
| `stun`     | STUN responder of the Web Push UDP check |
| `postgres` | the database, the only state store |
| `etcd`, `etcd-agent` | HA and witness only: the cluster's consensus store and its certificates |

## Reporting a security issue

Please report vulnerabilities privately to **security@taranac.pro**, not in public issues.
What to include and how we handle reports: [SECURITY.md](SECURITY.md).

## License

OkYouIn is licensed under the **Elastic License 2.0** — see [LICENSE](LICENSE). You may run it
for free, including for commercial and internal production use. You may **not** offer it to
others as a hosted / managed service, circumvent its license-key functionality, or remove its
notices. "OkYouIn" is a trademark of TaranacLabs.
