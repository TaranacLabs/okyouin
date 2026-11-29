# Testing & Quality

What was tested, how, and on what. Every statement below is backed by a recorded run;
anything without one says **not verified**.

## Automated suites

A release is built only after every suite is green. **Counts of the 1.0.1 build
(2026-11-29)**, all from runs on the code the release was built from:

| Suite | What it proves | Passing |
|------|----------------|--------:|
| Backend (unit + service + integration) | pure logic, the database layer (SAVEPOINT-isolated), every HTTP contract and permission, the Oky-Gate agent | 7375 |
| Web console | components, pages, forms and their API calls (vitest) | 2322 |
| Installer, updater, cluster and appliance tools | `install.sh`, `okyouin update`, `okyouin` wrapper, the HA cluster wizard, convert / join / remove, diagnose, the release builder, the Oky-Gate installer and the appliance wizard, against stubbed Docker | 2358 |
| **Total** | | **12055 passing, 0 failing** |

_52 backend cases skipped on that run, each for something the build host did not have
(the `xmlsec1` tool for SAML signature cross-checks, a lab directory, `pg_dump`) or that
runs only on the separate test stand (the proof that the 1.0.0 migration baseline equals
the chain of development migrations it replaced, the backup round trips — both passed there). End-to-end
cases that talk to a real FreeRADIUS run on a separate test stand and are not in this
count. One shell file that needs a live etcd / Postgres ring (`test_ha_live_ring`) has 3
known failures on the build host; the cluster's real behaviour is covered by the lab runs
below, not by that file._

## Appliance images (OVA, ISO)

On VMware ESXi 6.7 (VM hardware version 13), one VM at a time, only the documented wizard
answers typed, in five test rounds on development builds of the 1.0.0 line before its
release. 1.0.1 ships no appliance images; they will come with a later release.

| Image | Round | Firmware | Result |
|---|---|---|---|
| OVA | 1 | BIOS (the image is BIOS) | two defects found (wizard network with empty DNS; installer summary without a default route), fixed for round 2 |
| OVA | 2 | BIOS | **pass**, two imports: offline install (static address, no gateway, no DNS), console login, `diagnose`, unique machine identity per import |
| OVA | 3 | BIOS | **pass**, two imports: install in about a minute with no manual step, every container healthy, first automatic backup, gateway checks, unique SSH host keys / master key / installation id |
| ISO (offline installer) | 2 | BIOS and UEFI + Secure Boot | **pass** |
| ISO (offline installer) | 3 | BIOS and UEFI + Secure Boot | **pass**; the rebuilt ISO again on BIOS |
| OVA as an Oky-Gate | 4 | BIOS | **pass**: gate installed from the disk's images with one command, user invite, MFA setup, sign-in and password reset through the gate, gate certificate replaced; cosmetic findings fixed for round 5 |
| ISO (offline installer) | 4 | BIOS | **pass**; a system message over a wizard field (cosmetic, value kept) fixed for round 5 |
| ISO (offline installer) | 5 | BIOS, offline; UEFI boot only | **pass**: offline install with a static address, no gateway and no DNS, no system message over any wizard field, every container healthy, first administrator signed in; on UEFI the installer menu booted (no install); cosmetic findings fixed in 1.0.0 |
| OVA as an Oky-Gate | 5 | BIOS | **pass**: gate installed from the disk's images, user invite, MFA setup, sign-in through the gate, an API application answered through the gate and refused on the core's address; cosmetic findings fixed in 1.0.0 |
| OVA, ISO | 1.0.0 final build | — | **not yet booted** |

The OVA was also smoke-booted on VMware Workstation. **Not verified:** the qcow2 image (it is
built, but has never been booted on KVM / Proxmox / libvirt), other ESXi versions, Hyper-V.

## Bundle install and update

- Offline install from the image archive, update with rollback, and uninstall, on Ubuntu 24.04
  (Docker 29.6, Compose 5.2), using only the documented flags and prompt answers: **pass**.
- Docker 24.0 – 28.x: the documented floor is 24.0, but **not verified** below 29.x.

## High availability (two database nodes + a witness)

Three acceptance runs of a development build of the 1.0.0 line on three real hosts (2026-11-24), using only the bundle's
commands and the shipped `INSTALL.md` / `HA.md`, faults injected by rebooting a node and by
cutting its links with a firewall:

| Run | Steps | Result |
|---|---|---|
| 1 | `okyouin update` of two servers from the previous build; `cluster init`, `add-witness`, `add-node`; writes through the replica, switchover, reboot of the primary (failover and return), `diagnose --ha`, `cluster reinit`; back to standalone (`remove-node`, `detach`, `ha-deconvert.sh`, witness leave) | every step **passed**, no critical defect, no manual fix on a host; 17 non-critical findings (texts, hints) |
| 2 | the same after the fixes | every step **passed**; all but one of the 17 findings confirmed fixed |
| 3 | the same after the next fixes, plus partition cases | every step **passed**; 8 new non-critical findings |

Earlier milestone runs on Ubuntu 26.04 hosts (Docker 29.9, Compose 5.6) covered convert and
join, failover, switchover, partition and degraded sign-in, node removal and replacement,
certificate and CA renewal, and the rolling update. HA is tested on the lab, not in the automated count above.

## Devices and applications (lab-tested versions)

Each built-in application template states the version it was tested with in its
*How to connect* text; a template with no lab run says *not verified* there. Lab runs were
made in November 2026 against development builds of this code.

| Application | Tested with | Sign-in modes tested |
|---|---|---|
| OpenVPN (RADIUS) | OpenVPN 2.7.0 + radiusplugin 2.1 (Ubuntu 26.04); clients OpenVPN Connect 3.8.2 and OpenVPN 2.6.20 CLI | password, MFA only, password + MFA |
| FortiGate (RADIUS) | FortiGate VM, FortiOS 7.6.7 | password, password + MFA |
| Cisco IOS / IOS-XE (RADIUS) | Cisco IOS XE 17.12.1 (IOL) | password, password + MFA; accounting Start/Stop |
| Arista EOS (RADIUS) | Arista vEOS 4.36.0.1F | password, MFA only, password + MFA |
| MikroTik (RADIUS) | MikroTik CHR, RouterOS 7.5 | password, password + MFA |
| Linux SSH (RADIUS, PAM) | Ubuntu 26.04, OpenSSH, pam_radius 3.0.0 | password, MFA only, password + MFA |
| Windows RD Gateway / NPS (RADIUS) | Windows Server 2022 (10.0.20348) NPS proxy and RD Gateway + NPS | MFA only |
| Windows logon agent | Windows Server 2022 Standard, domain member, agent 0.5.5: console, unlock, RDP with / without NLA | MFA only |
| Generic OIDC | OpenID Foundation conformance suite 5.3.4: Basic OP 0 failed, Config OP passed (not a certification) | password |
| Grafana (OIDC) | Grafana OSS 13.3.0 | password + MFA |
| GitLab (OIDC and SAML) | GitLab CE 19.5.3 | password + MFA |
| Nextcloud (SAML) | Nextcloud 34.0.5, user_saml 8.5.0 | password + MFA |
| FortiGate admin (SAML) | FortiGate-VM64, FortiOS 7.6.7 | password + MFA |
| Generic web (forward auth) | nginx 1.28.3, Traefik 3.6.25, Caddy 2.11.9 | password + MFA |

Active Directory users (over LDAP) signed in during the OIDC, SAML and NPS runs.

**Not verified in a lab:** Cisco ASA, Check Point, Citrix NetScaler, Palo Alto GlobalProtect
(RADIUS and SAML), Microsoft 365, Google Workspace, the LDAP proxy applications, the API
application, generic RADIUS / SAML / web templates beyond the devices above, Kerberos
single sign-on, Microsoft Entra ID directories, sign-in of *Protected Users* members over
Kerberos, the Windows agent's setup wizard (0.5.6) and agent 0.5.7 (the typed-number wording), Web Push
approval combined with the Windows agent on a real phone, an Oky-Gate behind a real DMZ
firewall or NAT (the gate was tested on a separate host in the same network), and the OVA / ISO
of the final 1.0.0 build (not yet booted).

The Windows agent 0.5.7 shipped since 1.0.0 is signed with OkYouIn's own self-signed certificate
(no public code-signing certificate yet): Windows shows an unknown publisher; check the MSI by its
SHA-256 on the application's Connect tab.
