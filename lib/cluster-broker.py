#!/usr/bin/env python3
"""cluster-broker.py — the one-shot join broker of an OkYouIn HA cluster (B-092, stage HA-07).

Port of taranac deploy/dist/cluster-broker.py (develop 522f14470). It runs on the HOST of a
database node that holds the cluster's etcd CA (the seed after ha-convert.sh; every node that
joined since, because the join hands each one the CA), listens for exactly ONE joining machine,
hands it what that machine needs, and exits. It is not a daemon: nothing of it survives the join.

    ./lib/cluster-broker.py --node-name okyouin-node-2 --node-address 192.0.2.42            # a database node
    ./lib/cluster-broker.py --role witness --node-name witness --node-address 192.0.2.41     # the witness

It prints the command to run on the other machine (address, token, certificate pin) and waits
until that machine reports its outcome (/join/complete), the timeout runs out, or Ctrl-C.

WHY ON THE HOST AND NOT IN THE api CONTAINER (taranac's reasons, all true here)
  1. The values come out of the host's .env, which no container owns.
  2. A joining node's etcd certificate is signed with the CA PRIVATE key in config/etcd-ca/.
  3. The master key (secrets/master_key) is deliberately absent from the api's join-config
     (modules/cluster/membership.py): the api can never serve it.
  No compose file mounts the Docker socket, so a container could not restart a stack either.

THE TOKEN DOES DOUBLE DUTY, WITH DOMAIN SEPARATION
  The operator carries ONE secret to the joining machine: the join token printed below. Both
  sides derive two independent keys from it with HKDF-SHA256:
      HKDF(token, "okyouin-ha-join-auth-v1")   what the joiner presents (X-OkYouIn-Join-Auth)
      HKDF(token, "okyouin-ha-join-wrap-v1")   what wraps the master key and the etcd CA key
  The raw token never travels; one proxy log or traffic capture yields no decryption key.
  The AES-256-GCM wrap sits UNDER the TLS, not instead of it.

  For a database node the token is a real cluster join token, issued here through the api
  (`python -m app.scripts.cluster join-token`): the joiner's api consumes it when it first starts
  (NodeIdentityService.ensure_self), which is how the node lands in the roster. A witness runs no
  api and gets no roster row, so its token is a local one-shot secret (taranac: the same).

WHY THE MASTER KEY MAY TRAVEL HERE
  The invariant that keeps it out of the api is "a stolen database or backup cannot be
  decrypted"; it still holds (the key never lands in the database, in replicated data or in a
  backup archive). The same token already opens POSTGRES_PASSWORD and SECRET_KEY and grants a
  full clone of the database; the channel is ephemeral, single-token, pinned by a fingerprint the
  operator reads off this console, with a person at both ends within the same minute.

THE ROUTES (all POST, all authenticated)
  /join/config    the cluster-wide .env values the node adopts, and who it is meant to be. A
                  witness gets the etcd topology only, never a credential (DEVIATION: taranac
                  serves a witness the same set and lets it ignore the secrets).
  /join/sign-csr  this cluster's CA signs the joiner's CSR; the SANs are OURS (the address named
                  here), never the request's.
  /join/secrets   (database node) the master key and the etcd CA (key + certificate), wrapped.
  /join/etcd-ca   (witness) the etcd CA key alone, wrapped: every member renews its own leaf.
  /join/complete  the joiner's outcome — the only truthful ending. A refusal the joiner made
                  BEFORE it changed anything (`changed: false`, nothing but the configuration
                  served) does not end the broker: it keeps waiting, so the operator fixes the
                  cause there and runs the SAME command again (DEVIATION: taranac keeps waiting
                  only after its own version refusal).

DEVIATIONS from taranac, the rest: OkYouIn names and HKDF labels; the token for a database node
is issued here (the wizard, HA-15a, relies on that); the node must be one ha-convert.sh --prepare declared
(name AND address), and its address must be inside PG_ALLOW_CIDR — an undeclared node could not
replicate from the primary (adding one is HA-15a's `okyouin cluster add-node`); the configuration
carries the seed's host time zone (the join refuses a node in another zone); no mfa.enckey
(OkYouIn has no separate MFA service key); a token this broker issued and nobody consumed is
revoked when it gives up, so a second run can issue a fresh one for the same node.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

LIB = Path(__file__).resolve().parent   # this code's own directory (lib/)
HERE = LIB.parent                       # the install root: .env, config/, secrets/

#: HKDF info labels. Versioned: a future scheme change derives distinct keys and an old client fails closed.
INFO_AUTH = b"okyouin-ha-join-auth-v1"
INFO_WRAP = b"okyouin-ha-join-wrap-v1"
AUTH_HEADER = "X-OkYouIn-Join-Auth"

#: The cluster-wide .env keys a joining DATABASE node adopts — the api's join-config set
#: (modules/cluster/membership.py), served from the host's .env. The master key is NOT here: it
#: travels wrapped, through /join/secrets, so it can never be served by accident.
CONFIG_KEYS = (
    "OKYOUIN_CLUSTER_NAME",
    # The ring's identity (etcd's token): a node without it bootstraps a ring of its own.
    "OKYOUIN_CLUSTER_ID",
    "OKYOUIN_CLUSTER_FORMED_AT",
    "DB_HOSTS",
    "ETCD_HOSTS",
    "ETCD_INITIAL_CLUSTER",
    "ETCD_CLIENT_SCHEME",
    "PG_ALLOW_CIDR",
    "DB_CONNECT_TIMEOUT",
    "OKYOUIN_VERSION",
    "POSTGRES_PASSWORD",
    "POSTGRES_REPLICATION_PASSWORD",
    "SECRET_KEY",
    "RADIUS_INTERNAL_TOKEN",
    "PATRONI_REST_PASSWORD",
)
#: What a WITNESS is given: the etcd topology and the ring's identity, no credential at all.
WITNESS_KEYS = (
    "OKYOUIN_CLUSTER_NAME",
    "OKYOUIN_CLUSTER_ID",
    "ETCD_HOSTS",
    "ETCD_INITIAL_CLUSTER",
    "ETCD_CLIENT_SCHEME",
    "OKYOUIN_VERSION",
)
NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,62}")
FERNET_RE = re.compile(r"[A-Za-z0-9_-]{43}=")


def fail(msg: str) -> None:
    """Abort with a message that carries its own remedy. Never a traceback."""
    print(f"cluster-broker: ✗ {msg}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def say(msg: str) -> None:
    print(f"cluster-broker: {msg}", flush=True)


def ok(msg: str) -> None:
    print(f"cluster-broker:   ✓ {msg}", flush=True)


try:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
except ImportError:  # pragma: no cover - environment guard
    fail(
        "python3-cryptography is not installed on this host, and the join channel cannot wrap the\n"
        "  master key without it. Nothing was changed. Install it, then run the same command again:\n"
        "    sudo apt-get install -y python3-cryptography     # Debian / Ubuntu\n"
        "    sudo dnf install -y python3-cryptography         # RHEL / Fedora / Rocky"
    )


# ── Key derivation ────────────────────────────────────────────────────────────


def hkdf(token: str, info: bytes, length: int = 32) -> bytes:
    """RFC 5869 HKDF-SHA256 with an empty salt, on hmac/hashlib (the joiners re-implement it in a few lines)."""
    prk = hmac.new(b"\x00" * hashlib.sha256().digest_size, token.encode(), hashlib.sha256).digest()
    out, block, counter = b"", b"", 1
    while len(out) < length:
        block = hmac.new(prk, block + info + bytes([counter]), hashlib.sha256).digest()
        out += block
        counter += 1
    return out[:length]


def wrap_secret(token: str, plaintext: bytes) -> str:
    """AES-256-GCM under the wrap key: base64(nonce || ciphertext || tag)."""
    key = hkdf(token, INFO_WRAP)
    nonce = secrets.token_bytes(12)
    return base64.b64encode(nonce + AESGCM(key).encrypt(nonce, plaintext, None)).decode()


# ── The host's .env ───────────────────────────────────────────────────────────


def read_env(env_file: Path) -> dict[str, str]:
    """The bundle's .env as the shell scripts read it: last assignment wins, `export ` and quotes tolerated."""
    if not env_file.is_file():
        fail(
            f"no .env at {env_file}. The broker runs from the bundle directory of an installed database\n"
            "  node of the cluster (the seed, or a node that joined). cd there and run it again."
        )
    values: dict[str, str] = {}
    for raw in env_file.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        line = re.sub(r"^export\s+", "", line)
        key, sep, val = line.partition("=")
        if not sep:
            continue
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'":
            val = val[1:-1]
        values[key.strip()] = val.replace("\r", "")
    return values


def declared_members(initial_cluster: str) -> dict[str, str]:
    """``name=https://addr:2380,…`` → {name: addr}."""
    out: dict[str, str] = {}
    for item in initial_cluster.split(","):
        name, sep, url = item.strip().partition("=")
        if not sep or not name:
            continue
        addr = url.split("://", 1)[-1].rsplit(":", 1)[0]
        out[name] = addr
    return out


def host_timezone() -> str:
    """The host zone's IANA name as the api names it (host-checks.sh hc_timezone), or ''."""
    root = os.environ.get("OKYOUIN_HOST_ROOT", "")
    link = Path(f"{root}/etc/localtime")
    for target in (_readlink(link), _realpath(link)):
        if "/zoneinfo/" in target:
            name = target.split("/zoneinfo/", 1)[1]
            if name and re.fullmatch(r"[A-Za-z0-9/_+.-]+", name):
                return name
    try:
        name = Path(f"{root}/etc/timezone").read_text(encoding="utf-8").split()[0]
    except (OSError, IndexError):
        return ""
    return name if re.fullmatch(r"[A-Za-z0-9/_+.-]+", name) else ""


def _readlink(path: Path) -> str:
    try:
        return os.readlink(path)
    except OSError:
        return ""


def _realpath(path: Path) -> str:
    return os.path.realpath(path) if path.exists() else ""


# ── The broker's own TLS identity ─────────────────────────────────────────────


def _is_ipv4(value: str) -> bool:
    return bool(re.fullmatch(r"\d{1,3}(\.\d{1,3}){3}", value))


def make_tls_identity(workdir: Path, address: str) -> tuple[Path, str]:
    """A throwaway self-signed certificate for this one join → (pem, sha256 of its DER).

    Not the node's real TLS material: this listener lives for minutes and its trust comes from
    the operator reading the fingerprint off THIS console and pasting it on the other machine.
    """
    pem = workdir / "broker.pem"
    san = f"IP:{address},IP:127.0.0.1,DNS:localhost" if _is_ipv4(address) else f"DNS:{address},IP:127.0.0.1"
    proc = subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(pem), "-out", str(pem), "-days", "1",
            "-subj", "/CN=okyouin-join-broker", "-addext", f"subjectAltName={san}",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        fail(f"could not generate the broker's TLS certificate (openssl's words below). Nothing was changed.\n  {proc.stderr.strip()}")
    pem.chmod(0o600)
    der = subprocess.run(["openssl", "x509", "-in", str(pem), "-outform", "DER"], capture_output=True, check=False).stdout
    return pem, hashlib.sha256(der).hexdigest()


def _version_key(version: str) -> tuple[tuple[int, ...], int, tuple[tuple[int, int | str], ...]]:
    """1.3.1 < 1.3.2-rc1 < 1.3.2-rc2 < 1.3.2 (a final release after its pre-releases)."""
    base, _, pre = version.lstrip("v").partition("-")
    nums = tuple(int(p) if p.isdigit() else 0 for p in base.split("."))
    parts = tuple((0, int(p)) if p.isdigit() else (1, p) for p in re.split(r"[.]|(?<=\D)(?=\d)", pre) if p)
    return nums, 0 if pre else 1, parts


def version_newer(a: str, b: str) -> bool:
    return _version_key(a) > _version_key(b)


# ── Preconditions: everything wrong is said before a port is opened ───────────


def check_preconditions(env: dict[str, str], role: str, node_name: str, node_address: str) -> None:
    ca_dir = HERE / "config" / "etcd-ca"
    if not ((ca_dir / "ca.key").is_file() and (ca_dir / "ca.crt").is_file()):
        fail(
            f"this node holds no etcd CA in {ca_dir} (ca.key + ca.crt). Nothing was changed.\n"
            "  The broker runs on a database node of the cluster that holds the CA: the seed after\n"
            "    ./lib/ha-convert.sh --prepare …\n"
            "  or a node that joined since. Run it there."
        )
    if env.get("OKYOUIN_ROLE", "") == "witness":
        fail("this host is the cluster's witness (OKYOUIN_ROLE=witness). The broker runs on a database node. Nothing was changed.")
    if not NAME_RE.fullmatch(node_name):
        fail(f"--node-name '{node_name}' is not a valid member name: letters, digits, '.', '_', '-', starting with a letter or digit. Nothing was changed.")
    members = declared_members(env.get("ETCD_INITIAL_CLUSTER", ""))
    if not members:
        fail(
            ".env declares no cluster (ETCD_INITIAL_CLUSTER is empty). Nothing was changed. On the future first node run\n"
            "    ./lib/ha-convert.sh --prepare --node-address <this host> --witness <name>=<address> --peer <name>=<address>"
        )
    me = env.get("NODE_ADDRESS", "")
    if node_address == me:
        fail(f"--node-address {node_address} is THIS host's own NODE_ADDRESS. Name the machine that joins. Nothing was changed.")
    listed = ", ".join(f"{n}={a}" for n, a in members.items())
    if members.get(node_name) != node_address:
        by_addr = [n for n, a in members.items() if a == node_address]
        if by_addr:
            fail(
                f"{node_address} is declared as '{by_addr[0]}', not '{node_name}'. Nothing was changed. The declared\n"
                f"  members are: {listed}. Run it again with  --node-name {by_addr[0]} --node-address {node_address}"
            )
        if node_name in members:
            fail(
                f"'{node_name}' is declared at {members[node_name]}, not at {node_address}. Nothing was changed. The declared\n"
                f"  members are: {listed}. Run it again with  --node-name {node_name} --node-address {members[node_name]}"
            )
        fail(
            f"{node_name} ({node_address}) is not a declared member of this cluster. Nothing was changed.\n"
            f"  The declared members are: {listed}.\n"
            "  Only a node that ./lib/ha-convert.sh --prepare declared (--peer / --witness) can join with this broker: its\n"
            "  address is in every node's PostgreSQL allow-list and its etcd certificate's name is known. Adding an\n"
            "  undeclared node is the wizard's job (it declares it first, then runs this broker):\n"
            f"      ./okyouin cluster add-node --address {node_address}"
        )
    if role == "witness":
        return
    if env.get("OKYOUIN_HA", "") != "1":
        fail(
            "this node is not converted yet (no OKYOUIN_HA=1 in .env): a database node clones from the cluster's\n"
            "  primary, and there is none yet. Nothing was changed. Finish the conversion first:\n"
            "    ./lib/ha-convert.sh --continue\n"
            "  (a witness may join before that: --role witness)."
        )
    db_hosts = [h.strip() for h in env.get("DB_HOSTS", "").split(",") if h.strip()]
    if f"{node_address}:5432" not in db_hosts:
        fail(
            f"{node_address}:5432 is not in DB_HOSTS ({', '.join(db_hosts) or 'empty'}). Nothing was changed. Under HA every\n"
            "  database node's PostgreSQL is on 5432; the declared list comes from ./lib/ha-convert.sh --prepare."
        )
    if _is_ipv4(node_address):
        cidrs = [c.strip() for c in env.get("PG_ALLOW_CIDR", "").split(",") if c.strip()]
        addr = ipaddress.ip_address(node_address)
        covered = False
        for cidr in cidrs:
            try:
                covered = covered or addr in ipaddress.ip_network(cidr, strict=False)
            except ValueError:
                continue
        if not covered:
            fail(
                f"{node_address} is not inside PG_ALLOW_CIDR ({', '.join(cidrs) or 'empty'}): the primary's PostgreSQL would\n"
                "  refuse its clone and its api. Nothing was changed. The allow-list is written by\n"
                "  ./lib/ha-convert.sh --prepare (--pg-allow-cidr). On a running cluster the wizard widens it and admits the node:\n"
                f"      ./okyouin cluster add-node --address {node_address}"
            )
    key = HERE / "secrets" / "master_key"
    try:
        value = key.read_text(encoding="utf-8").strip()
    except OSError:
        fail(f"{key} cannot be read by {os.getuid()}: a database node gets the master key from here. Nothing was changed. Run this as the user that installed OkYouIn (or root).")
    if not FERNET_RE.fullmatch(value):
        fail(f"{key} does not hold a Fernet key (44 characters of urlsafe base64). Nothing was changed. Restore it from your copy of the master key.")


# ── Tokens: a cluster join token through the api, or a local secret for a witness ──


def api_cli(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["docker", "exec", "okyouin-api", "python", "-m", "app.scripts.cluster", *args],
        capture_output=True,
        text=True,
        check=False,
    )


def issue_token(node_name: str, node_address: str, ttl_minutes: int) -> tuple[str, str]:
    """A cluster join token for a database node, issued by this node's api → (token, token id)."""
    if shutil.which("docker") is None:
        fail("docker is not installed on this host; the broker issues the join token through the api container. Nothing was changed.")
    proc = api_cli("join-token", "--name", node_name, "--address", node_address, "--ttl-minutes", str(ttl_minutes))
    if proc.returncode != 0:
        reason = (proc.stderr or proc.stdout).strip().splitlines()
        fail(
            "the api refused to issue a join token (its words below). Nothing was changed.\n"
            f"    {reason[-1] if reason else 'no answer from okyouin-api — is it running?  ./okyouin ps'}\n"
            "  A token still pending for this node from an earlier attempt blocks a new one: list and revoke it with\n"
            "    ./okyouin cluster status   ·   … revoke --id <token id>"
        )
    token = token_id = ""
    for line in proc.stdout.splitlines():
        text = line.strip()
        if text.startswith("token:"):
            token = text.split(None, 1)[1].strip()
        elif text.startswith("id:"):
            token_id = text.split(None, 1)[1].strip()
    if not re.fullmatch(r"[0-9a-f]{64}", token):
        fail("the api answered without a join token in the expected form. Nothing was changed. Check:  ./okyouin logs --tail 50 api")
    return token, token_id


def revoke_token(token_id: str) -> None:
    """Best effort: a token nobody consumed would block the next attempt for the same node until it expires."""
    if not token_id:
        return
    proc = api_cli("revoke", "--id", token_id)
    if proc.returncode == 0:
        say("  the join token issued for this attempt was revoked (a new run issues a fresh one).")


# ── The request handler ───────────────────────────────────────────────────────


class BrokerState:
    """What the broker serves, and what it has observed. One join, one instance."""

    def __init__(self, token: str, env: dict[str, str], node_name: str, node_address: str, role: str) -> None:
        self.token = token
        self.env = env
        self.node_name = node_name
        self.node_address = node_address
        self.role = role
        self.expected_auth = base64.b64encode(hkdf(token, INFO_AUTH)).decode()
        self.served: set[str] = set()
        self.done = threading.Event()
        self.failure: str | None = None
        self.joiner_version = ""


class Handler(BaseHTTPRequestHandler):
    state: BrokerState

    def log_message(self, format: str, *args: object) -> None:  # noqa: A002 - stdlib signature
        """No per-request stderr lines: the broker narrates its own steps."""

    def _send(self, code: int, payload: dict[str, object]) -> None:
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authed(self) -> bool:
        presented = self.headers.get(AUTH_HEADER, "")
        if not presented or not hmac.compare_digest(presented, self.state.expected_auth):
            self._send(401, {"error": "join authentication failed"})
            say(f"  ! {self.client_address[0]} presented invalid join credentials — ignored (is the token there the one printed above?)")
            return False
        return True

    def _body(self) -> dict[str, object]:
        if hasattr(self, "_parsed_body"):
            return self._parsed_body
        length = int(self.headers.get("Content-Length") or 0)
        parsed: object = {}
        if 0 < length <= 1_000_000:
            try:
                parsed = json.loads(self.rfile.read(length))
            except (ValueError, UnicodeDecodeError):
                parsed = {}
        self._parsed_body: dict[str, object] = parsed if isinstance(parsed, dict) else {}
        return self._parsed_body

    def do_POST(self) -> None:  # noqa: N802 - stdlib naming
        routes = {
            "/join/config": self._route_config,
            "/join/sign-csr": self._route_sign_csr,
            "/join/secrets": self._route_secrets,
            "/join/etcd-ca": self._route_etcd_ca,
            "/join/complete": self._route_complete,
        }
        handler = routes.get(self.path)
        if handler is None:
            self._send(404, {"error": "no such endpoint"})
            return
        if not self._authed():
            return
        handler()

    def _route_config(self) -> None:
        if self._refuse_other_bundle():
            return
        keys = CONFIG_KEYS if self.state.role == "replica" else WITNESS_KEYS
        cfg = {key: self.state.env.get(key, "") for key in keys}
        cfg.update(
            NODE_NAME=self.state.node_name,
            NODE_ADDRESS=self.state.node_address,
            NODE_ROLE=self.state.role,
            HOST_TIMEZONE=host_timezone(),
            SEED_NODE_NAME=self.state.env.get("OKYOUIN_NODE_NAME", ""),
            SEED_NODE_ADDRESS=self.state.env.get("NODE_ADDRESS", ""),
            # "1" when the wizard runs this broker: it goes on by itself once the joiner is done,
            # so the joiner names no command for the seed (S8-06).
            SEED_CONTINUES="1" if os.environ.get("OKYOUIN_WIZARD") else "",
        )
        self.state.served.add("config")
        ok(f"served the cluster configuration to {self.client_address[0]}")
        self._send(200, {"config": cfg})

    def _refuse_other_bundle(self) -> bool:
        """Every member runs the cluster's release — the witness too (taranac's field cases)."""
        want = self.state.env.get("OKYOUIN_VERSION", "")
        have = str(self._body().get("bundle_version") or "")
        if not want or have == want:
            return False
        witness = self.state.role == "witness"
        script = "witness-join.sh" if witness else "ha-join.sh"
        said = have or "unknown (it sent no bundle version)"
        if have and version_newer(have, want):
            cure = (
                f"unpack the cluster's own bundle (okyouin-bundle-{want}.tar.gz) on that host in a fresh directory and run the same ./{script} command from there"
                if witness
                else f"install that machine from the cluster's own bundle (okyouin-bundle-{want}.tar.gz), or update the cluster to {have} first"
            )
        elif witness:
            cure = f"unpack okyouin-bundle-{want}.tar.gz on that host in a fresh directory and run the same ./{script} command from there"
        else:
            cure = f"bring that node to the cluster's release first:  ./okyouin update --from okyouin-bundle-{want}.tar.gz  then the same ./{script} command"
        say(f"  ! {self.client_address[0]} runs OkYouIn bundle {said}; the cluster runs {want}. Still waiting — on that machine: {cure}.")
        self._send(
            409,
            {
                "error": (
                    f"this host's OkYouIn bundle is {said}, but the cluster runs {want}: a cluster is never formed from "
                    f"different releases. Nothing on this host was changed, and the broker keeps waiting. To fix it: {cure}."
                )
            },
        )
        return True

    def _route_sign_csr(self) -> None:
        """Sign the joiner's CSR with the cluster CA. The SANs are the address named on THIS console, never the CSR's."""
        csr_pem = str(self._body().get("csr") or "")
        if "BEGIN CERTIFICATE REQUEST" not in csr_pem:
            self._send(400, {"error": "no PEM certificate request in the body"})
            return
        ca_dir = HERE / "config" / "etcd-ca"
        with tempfile.TemporaryDirectory() as tmp:
            csr_file = Path(tmp) / "node.csr"
            crt_file = Path(tmp) / "node.crt"
            csr_file.write_text(csr_pem, encoding="utf-8")
            sans = f"{self.state.node_address},127.0.0.1,localhost"
            proc = subprocess.run(
                ["bash", str(LIB / "ha-etcd-ca.sh"), "sign-csr", str(ca_dir), str(csr_file), str(crt_file), sans],
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode != 0 or not crt_file.is_file():
                detail = (proc.stderr or proc.stdout).strip().splitlines()
                reason = detail[-1] if detail else "the CSR was refused"
                say(f"  ! refused a CSR: {reason}")
                self._send(400, {"error": reason})
                return
            self.state.served.add("csr")
            ok(f"signed the etcd certificate of {self.state.node_name} (SAN {sans})")
            self._send(200, {"certificate": crt_file.read_text(encoding="utf-8"), "ca": (ca_dir / "ca.crt").read_text(encoding="utf-8")})

    def _route_secrets(self) -> None:
        """The master key and the etcd CA, wrapped under HKDF(token, "wrap") — a database node only."""
        if self.state.role != "replica":
            self._send(403, {"error": "a witness is not given the cluster's secrets — only its etcd CA key (/join/etcd-ca)"})
            return
        try:
            master_key = (HERE / "secrets" / "master_key").read_text(encoding="utf-8").strip()
        except OSError:
            master_key = ""
        if not FERNET_RE.fullmatch(master_key):
            self._send(503, {"error": "this node's secrets/master_key is not readable or not a Fernet key"})
            return
        ca_dir = HERE / "config" / "etcd-ca"
        payload: dict[str, object] = {
            "master_key": wrap_secret(self.state.token, master_key.encode()),
            # Every database node carries the CA, so any of them can admit the next node (taranac 1.3.3).
            "etcd_ca_key": wrap_secret(self.state.token, (ca_dir / "ca.key").read_bytes()),
            "etcd_ca_crt": wrap_secret(self.state.token, (ca_dir / "ca.crt").read_bytes()),
        }
        self.state.served.add("secrets")
        ok("served the wrapped master key and etcd CA (never in plaintext)")
        self._send(200, payload)

    def _route_etcd_ca(self) -> None:
        """The etcd CA key alone, wrapped — for a WITNESS (it renews its own leaf; HA-18)."""
        ca_key = HERE / "config" / "etcd-ca" / "ca.key"
        self.state.served.add("etcd-ca")
        ok("served the wrapped etcd CA key (never in plaintext)")
        self._send(200, {"etcd_ca_key": wrap_secret(self.state.token, ca_key.read_bytes())})

    def _route_complete(self) -> None:
        """The joiner reports its outcome. This is what ends the broker — unless nothing was changed there."""
        body = self._body()
        succeeded = bool(body.get("ok"))
        detail = str(body.get("detail") or "")[:2000]
        self._send(200, {"acknowledged": True})
        if not succeeded and body.get("changed") is False and self.state.served <= {"config"}:
            say(f"  ! the joining machine stopped before changing anything: {detail or 'no reason given'}")
            say("    Still waiting — once that is fixed there, run the SAME command on it again.")
            return
        self.state.failure = None if succeeded else (detail or "the joining machine reported a failure")
        self.state.joiner_version = str(body.get("version") or "").strip()[:64]
        self.state.done.set()


# ── Entry point ───────────────────────────────────────────────────────────────


def main() -> int:
    ap = argparse.ArgumentParser(
        prog="cluster-broker.py",
        description="One-shot join broker of an OkYouIn HA cluster (runs on a database node's host).",
    )
    ap.add_argument("--node-name", required=True, help="the joining machine's member name, as ha-convert.sh --prepare declared it")
    ap.add_argument("--node-address", required=True, help="the joining machine's address, as declared")
    ap.add_argument("--role", default="replica", choices=("replica", "witness"), help="replica = a database node (default)")
    ap.add_argument("--listen", default="0.0.0.0", help="bind address (default: all interfaces)")
    ap.add_argument("--port", type=int, default=9443, help="TCP port (default 9443; open it from the joining machine)")
    ap.add_argument("--advertise", default="", help="the address printed in the command (default: NODE_ADDRESS of .env)")
    ap.add_argument("--timeout", type=int, default=1800, help="seconds to wait for the join (default 1800)")
    ap.add_argument("--env-file", default=str(HERE / ".env"))
    ap.add_argument("--token", default="", help="use this secret instead of issuing one (tests, or a token issued by hand)")
    ap.add_argument("--print-only", action="store_true", help="print the command and exit (no listener)")
    args = ap.parse_args()

    if shutil.which("openssl") is None:
        fail("openssl is not installed on this host; the broker's certificate is made with it. Nothing was changed. Install it (apt-get / dnf install openssl).")
    env = read_env(Path(args.env_file))
    check_preconditions(env, args.role, args.node_name, args.node_address)
    advertise = args.advertise or env.get("NODE_ADDRESS") or args.listen
    if not 1 <= args.port <= 65535 or args.timeout < 10:
        fail("--port must be 1-65535 and --timeout at least 10 seconds. Nothing was changed.")

    token, token_id, issued = args.token, "", False
    if not token:
        if args.role == "witness":
            token = secrets.token_hex(32)
        elif not args.print_only:
            token, token_id = issue_token(args.node_name, args.node_address, args.timeout // 60 + 10)
            issued = True
        else:
            token = "<issued when the broker listens>"

    with tempfile.TemporaryDirectory(prefix="okyouin-broker-") as tmp:
        pem, fingerprint = make_tls_identity(Path(tmp), advertise)
        state = BrokerState(token, env, args.node_name, args.node_address, args.role)
        Handler.state = state
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(str(pem))
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        if not args.print_only:
            try:
                httpd = ThreadingHTTPServer((args.listen, args.port), Handler)
            except OSError as exc:
                if issued:
                    revoke_token(token_id)
                fail(
                    f"cannot listen on {args.listen}:{args.port} ({exc.strerror}). Nothing was changed. Another process holds the\n"
                    f"  port (sudo ss -ltnp 'sport = :{args.port}'), or pick another one:  --port <n>  (the printed command carries it)."
                )
            httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)

        script = "ha-join.sh" if args.role == "replica" else "witness-join.sh"
        # No --public-url / --confirm TRUSTED-LINK (owner decision 2026-11-27): the joining node finds
        # its own address, and nothing is asked to be confirmed.
        extra = ""
        # flush=True is load-bearing: this block must be readable WHILE the broker waits.
        print(
            "\n"
            "  Run this in the OkYouIn bundle directory of the machine you are adding. The address is\n"
            "  editable (NAT, another name or port); the pin and the token are not:\n"
            "\n"
            f"      ./{script} \\\n"
            f"          --broker {advertise}:{args.port} \\\n"
            f"          --token {token} \\\n"
            f"          --pin sha256:{fingerprint}{extra}\n"
            "\n"
            f"  Waiting for {args.node_name} ({args.node_address}) to connect, at most {args.timeout}s. Ctrl-C aborts.\n",
            flush=True,
        )
        if args.print_only:
            return 0

        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        deadline = time.monotonic() + args.timeout
        try:
            while not state.done.is_set():
                if time.monotonic() > deadline:
                    httpd.shutdown()
                    if issued:
                        revoke_token(token_id)
                    fail(
                        f"no machine completed the join within {args.timeout}s. The broker served: {', '.join(sorted(state.served)) or 'nothing'}.\n"
                        "  Nothing was changed on this node. Check that the joining machine reaches "
                        f"{advertise}:{args.port} (firewall?), then run this broker again."
                    )
                time.sleep(0.5)
        except KeyboardInterrupt:
            httpd.shutdown()
            if issued:
                revoke_token(token_id)
            fail("aborted by the operator. Nothing was changed on this node.")
        httpd.shutdown()

        if state.failure:
            if issued:
                revoke_token(token_id)
            fail(
                f"the joining machine reported a failure: {state.failure}\n"
                "  Its own console says what to do. Then run this broker again — it issues a fresh token and pin."
            )
        stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")  # noqa: UP017 - python 3.10 hosts
        say(f"✅ {state.node_name} ({state.node_address}) completed its join at {stamp}.")
        return 0


if __name__ == "__main__":
    sys.exit(main())
