# OkYouIn HA cluster — operator guide

This guide explains how an OkYouIn cluster behaves and how to run it: what it gives you, what the
network must provide, what happens when a machine or a link fails, and what to do then. The exact
commands for each build and repair step are in [INSTALL.md §13](INSTALL.md#13-ha-cluster-two-database-nodes-and-a-witness);
this guide links there instead of repeating them.

Contents: [1 What the cluster is](#1-what-the-cluster-is-and-is-not) ·
[2 Before you start](#2-before-you-start) · [3 Building it](#3-building-the-cluster) ·
[4 Day to day](#4-day-to-day) · [5 Removing and replacing machines](#5-removing-and-replacing-machines) ·
[6 Rolling update](#6-rolling-update) · [7 Security and certificates](#7-security-and-certificates) ·
[8 Backup and restore](#8-backup-and-restore) · [9 Diagnose and troubleshooting](#9-diagnose-and-troubleshooting) ·
[10 Alerts](#10-alerts) · [11 Not available yet](#11-not-available-yet) ·
[12 Verified on real hosts](#12-verified-on-real-hosts)

---

## 1. What the cluster is (and is not)

- **Two database nodes and a witness.** Each database node is a complete OkYouIn server: console,
  API, RADIUS, SSO (OIDC, SAML, Kerberos), Web Push, STUN and the Windows agent API. The witness is a
  third, small machine that runs only etcd (and its certificate agent): no database, no OkYouIn
  service. It is the third vote that lets the cluster tell "the other node is dead" from "the link
  is cut".
- **One shared database, one writable copy at a time.** PostgreSQL on the database nodes is managed
  by Patroni: one node is the **primary** (the leader), the others are **streaming replicas**. etcd,
  on all three machines, decides who the leader is. Every node sends its writes to the current
  primary over the network, wherever it is.
- **Active/Active for sign-ins.** Every database node answers RADIUS, SSO and console requests at
  the same time. Point your NAS / VPN gateways at both nodes as RADIUS servers.
- **Every node under its own public address.** A node is reached by people and clients under its
  own URL, found by the build, not asked: the seed's is its `system.base_url` (the install sets it
  to `https://<IP>`), a joining node's is its own `system.base_url`, else `https://<its IP>` — never
  another node's. Change it with `./okyouin cluster public-url --node <n> --url <u>` or the Cluster
  page. That URL is the node's OIDC issuer, its SAML entity IDs, its Web Push origin and
  the address in its e-mail links. Which OIDC/SAML client or Windows agent talks to which node is
  your choice: register it against that node. Signing keys and every setting are shared through the
  database, so both nodes sign with the same key — but an OIDC client checks the issuer, so a client
  registered against node-1 must keep talking to node-1.
- **One name for all nodes** is possible only with **your own load balancer** in front: give every
  node that same address as its public URL. OkYouIn does not balance or move an address by itself.
- **Automatic failover.** When the primary is lost, Patroni promotes a replica (times in
  [§4](#failover-loss-of-the-primary)). A planned handover is a **switchover**, without data loss.
- **Asynchronous replication.** A commit does not wait for the replica. The price: the last moments
  of writes on a failed or cut-off primary can be lost ([§4](#data-a-cut-off-primary-loses--the-accepted-loss)).

What it is **not**:

- not two independent servers: one database, one master key, one configuration for all nodes;
- not a multi-writer database: a node that cannot reach the primary cannot change anything durable
  ([§4](#what-a-cut-off-node-does-and-does-not-do));
- not a load balancer or a floating IP;
- not a backup: a deletion replicates at once. Keep backups ([§8](#8-backup-and-restore)).

**Size.** Two database nodes and a witness is the configuration run on real hosts. The tooling
accepts more database nodes; the Cluster page warns above four. **Domain MS-CHAPv2** (PEAP-MSCHAPv2
against Active Directory) works **only on the node that joined the domain**: the AD machine account
is per node, and the join warns when a domain is configured.

---

## 2. Before you start

### Hosts

- Two hosts that each meet the single-server requirements ([INSTALL.md §1](INSTALL.md#1-prepare-a-host)),
  installed normally first (`./okyouin install`), plus a witness host with Docker (with compose), curl, openssl and python3-cryptography (no OkYouIn
  install; the witness join loads the release's witness image archive,
  `okyouin-witness-images-<ver>.tar.zst`: etcd and its agent only (50 MB; about 200 MB on disk once loaded),
  plus 256 MiB the join and the update keep free — they refuse to load with less).
- **The same release** on all three (bundle and image archive; the witness gets the witness archive).
- **Disk: the write-ahead log takes about 3 GB on every database node, and up to about 5–6 GB while
  a member is away**, on top of the database itself. Each node keeps `wal_keep_size = 2GB` plus up
  to `max_wal_size = 1GB` between checkpoints (what a former primary needs to come back by itself,
  [§4](#keep-enough-wal-for-a-rewind)); a member that is down or far behind has its replication
  slot hold WAL on every database node up to `max_slot_wal_keep_size = 4GB`, until Patroni drops
  the slot (30 minutes after the member is gone).
- **The same time zone** on every host, and **NTP-synchronised** clocks. Daily jobs run at `HH:MM`
  in the host's zone and journals show times in it; the join refuses another zone and an
  unsynchronised clock (`--accept-unsynced-clock` only when the clock is kept by other means).
- The node you start from (the **seed**) keeps its data. A node that joins later **loses its own
  database** — it is replaced by a copy of the cluster's. The join lists what that node holds,
  refuses without `--confirm DISCARD-LOCAL-DATA`, and keeps a full dump and its old master key in
  `pre-join-backup/` first.

### Network

| Port | Between | Encrypted |
|---|---|---|
| 2379/tcp, 2380/tcp | all three machines (etcd client and peer) | yes (TLS) |
| 5432/tcp | the database nodes (replication, and every node's writes to the primary) | **no** |
| 8008/tcp | the database nodes (Patroni's REST API) | **no** (control calls need a password) |
| 9443/tcp | the joining machine → the node running `add-node` / `add-witness`, only during a join | yes (pinned TLS, one-shot) |

- **A trusted interconnect is required.** The PostgreSQL link carries the database in clear text,
  and etcd checks no client or peer certificate ([§7](#7-security-and-certificates)). The machines must reach each other over a private network or a VPN that you
  control, never over the open internet.
- Admit those ports **only from the cluster's own addresses.** Users and devices need nothing new:
  the same ports as a single server, on every node ([INSTALL.md §5](INSTALL.md#5-network-ports-and-firewall)).
- **The hairpin rule.** On each database node, Patroni and the API reach the node's **own** address
  on 2379 and 8008 from the stack's Docker network (`10.254.90.48/28` by default). A host firewall
  that admits only the LAN drops that traffic and the node cannot reach its own etcd. One rule per
  database node, with ufw:
  `sudo ufw allow proto tcp from 10.254.90.48/28 to <this node's address> port 2379,8008`.
  `lib/ha-convert.sh --prepare` and `ha-join.sh` test this first and print the rule with the address
  filled in.
- **Latency.** etcd runs with its default timings (100 ms heartbeat, 1 s election), which assume a
  LAN-like link. A cluster across a slow or jittery WAN link has not been run on real hosts; expect
  needless leader changes there.

### Where to put the witness

The witness must be a **separate failure domain**: another host, ideally another room or site.

- **Two sites:** put the witness at a **third** location. With the witness at site A, losing site A
  takes two of three votes; site B is then cut off and can no longer write, although its node is
  healthy.
- **The three-site trap.** `cluster init` requires a witness whatever the number of database nodes.
  Three database nodes plus a witness is a ring of four votes that needs three. If that witness sits
  at one of the three sites, losing that site takes two votes and **writes stop on every node** —
  worse than three nodes alone. Either put the witness at a fourth location, or remove it after the
  build (`./okyouin cluster remove-witness`, allowed with three or more database nodes) so that three
  votes remain and any one site can be lost.
- The witness holds the etcd CA key ([§7](#7-security-and-certificates)); protect it as you protect a
  database node.

---

## 3. Building the cluster

Three wizard commands, all run on the seed; each prints the one command to run on the other machine:

```sh
./okyouin cluster init --cluster <name> --address <seed> --witness <witness> --node <node-2>
./okyouin cluster add-witness --address <witness> --images ../okyouin-images-<ver>.tar.zst
./okyouin cluster add-node --address <node-2>
```

- `--cluster` names the cluster (default `okyouin`; letters, digits, `.`, `_`, `-`, at most 63, the
  same on every node). Every value is checked where it is given: on a terminal a value that would
  be refused is said at once and asked again; off a terminal or with `--yes` it is refused before
  anything is written, with the command to run again.
- `init` writes the cluster's manifest (`config/cluster.yml`: every member, `PG_ALLOW_CIDR`) and
  prepares the seed's keys and certificates. Nothing is restarted.
- `add-witness` opens the join channel, waits for the witness to join, converts the seed (its
  database is now Patroni's; a short restart of the stack) and checks that the seed is the primary
  and the witness votes.
- `add-node` first asks every member whether the cluster agrees with itself (preflight), then admits
  the new node, waits until it votes and streams, and checks its roster row. A node `init` did not
  declare is declared by `add-node`; `./okyouin cluster sync` brings another node's lists up to date
  when the preflight asks for it. `cluster sync` reads the ring only after a quorum read, keeps
  `ETCD_HOSTS` in order (a removed witness is dropped, a member the manifest still declares is kept
  and named), and writes the same list into the running Patroni's `/tmp/patroni.yml` and
  `/etc/okyouin-etcd-hosts` in `okyouin-db` (what every later start of that container reads) —
  nothing is restarted. After `remove-witness`, run it on each other database node it names.

Each step refuses before changing anything when a check fails and says what, why and how to fix it;
a re-run of the same command continues. The step-by-step with every flag, the low-level fallback
(`lib/ha-convert.sh`, `lib/cluster-broker.py`, `witness-join.sh`, `ha-join.sh`), the overrides and the exit
codes: [INSTALL.md §13](INSTALL.md#13-ha-cluster-two-database-nodes-and-a-witness).
`./okyouin cluster --help` lists every cluster command.

---

## 4. Day to day

### Status

```sh
./okyouin cluster status        # the verdict first, then every machine (witness too): role, sync, lag, etcd
./okyouin ps                    # this node's containers
```

The first line of `cluster status` is the verdict, and it is the same sentence the console shows: **Healthy**
only when any one machine can be lost and nothing is wrong now. A machine that is down (a database Patroni
has stopped / crashed / `start failed`, or a ring member that does not answer), a replica that runs and
replicates nothing (SYNC `stuck`: not streaming, or on another timeline than the leader — BEHIND `forked`;
or `starting` for over 15 minutes), or a replica more than `maximum_lag_on_failover` behind for over a minute
of replay time reads **Degraded**, names the machine and gives the command that cures it. A write burst
(past the byte bar for under a minute) and a member on its way (starting, creating replica) are named but do
not degrade. `cluster:node_down` uses the same words.

The console shows the same and more under **Settings ▸ System ▸ Cluster**: the verdict ("can lose any
one machine" or what it cannot survive), every node with role, lag, services and public address,
the etcd ring and its CA, replication logins between nodes, and the join tokens. The journals
(RADIUS log, Audit, Alerts, SSO log, Access log) carry a **Node** column and filter. On the witness
only `./okyouin ps`, `logs`, `stop`, `start`, `update`, `cluster renew-cert | rotate-ca` and
`diagnose --ha` apply.

### Switchover (planned)

```sh
./okyouin cluster switchover --to <node>    # its name as ./okyouin cluster status shows it, e.g. okyouin-node-2
```

Use it before maintenance on the primary. No data is lost; writes pause for a few seconds (1.5–3 s
measured; the command itself takes about 10 s). RADIUS keeps answering on the node that takes over;
the node being demoted may drop 1–2 requests (measured with a 2 s client timeout) — the NAS retries
or uses its other server. A forced promotion when the
leader is gone or the target is behind is `--force --confirm FAILOVER`: it discards what the target
has not replayed.

### Failover (loss of the primary)

Automatic, as long as two of the three votes remain. Measured on the lab (LAN):

| What happened to the primary | New primary after | Writes again after |
|---|---|---|
| its database process killed | none needed: restarted in place | ≈ 8 s |
| its database stopped cleanly (`docker stop`) | ≈ 2 s | ≈ 3 s |
| crashed hard (`docker kill`) | ≈ 31 s (the leader key's 30 s lease) | ≈ 33 s |
| cut off by the network (partition) | ≈ 28 s | ≈ 30 s (about 2 s after the promotion) |

To test a partition yourself: the cluster's ports are published by Docker, and Docker's traffic
passes the `FORWARD` chain, so an `iptables` rule in `INPUT`/`OUTPUT` alone does not cut them — put
the same rule into the `DOCKER-USER` chain too.

During the gap RADIUS keeps answering on every node (from each node's replica, see below);
console changes are refused with "no writable primary" (HTTP 503) and work again by themselves.
The old primary comes back **as a replica by itself** when it returns (Patroni rewinds it). You see
the change in `cluster status`, on the Cluster page, in the Audit journal (`cluster.db_promoted`,
`cluster.db_demoted`, …) and as the alert `cluster:failover` when nobody asked for it. A
`cluster switchover` covers only its own promotion (of the node it named): a failover right after
it still raises the alert.

Two database nodes **without** a working witness have no automatic failover: with the witness down
the cluster still works but survives no further loss. Start it again soon (`./okyouin start` on the
witness host).

### What a cut-off node does and does not do

A node that cannot reach a writable primary (its link is cut, or the cluster has no majority)
switches to read-only answering until the link is back. It notices within a few seconds; the
console shows a red banner without a reload; `./okyouin cluster status` on it says that no writable
primary is reachable, what the node sees itself and the next step (a cut link and machines that are
down look the same from one side, so both are named). When the node still reaches the witness and
the rest of the ring names the primary leader, the link to the primary is cut, not the primary down:
it says so, with the ports to open again (5432, 8008, 2379/2380), and `diagnose --ha` on it gives the
same verdict and step. It **does**:

- answer RADIUS **password** and **password + TOTP** sign-ins from its own replica (data as of the
  last replicated moment). A second round (the TOTP prompt after a challenge) must reach the same
  node — your NAS usually retries the same server;
- queue what it owes the primary and deliver it **exactly once, with the original times**, when
  the link is back; the alert `cluster:degraded@<node>` is raised then with the period and how many
  items were queued, and when the queue is empty it is updated to "N queued and N delivered … none
  lost" (details `queued`, `delivered`) and resolved — or kept open as an error with the losses (see
  "What a cut-off node buffers, and where" below);
- show the console's pages to an administrator who is already signed in, read-only, until that
  session's access token expires;
- answer OIDC discovery, JWKS and SAML metadata.

It **does not**:

- send push, e-mail or Telegram challenges (those methods are refused there);
- sign anyone in to the console, OIDC or SAML, or through an API application: the browser is sent to
  an error page, the OIDC token endpoint answers `temporarily_unavailable`, the verify API
  (`/api/v1/verify/*`, `ping` included) answers 503 `CLUSTER_NO_PRIMARY`; the Windows agent gets
  "unavailable" and applies its offline rule. The console's sign-in page still checks the password (on the replica, writing
  nothing; failed attempts lock the account on this node as usual): a wrong one is refused as
  anywhere, a right one is told where the primary is — its public address, else its address in the
  cluster, or the other nodes when this one cannot tell — and only then;
- accept any change (users, settings, enrolment, password change), take a backup or a restore;
- learn of changes made on the other side: a user disabled there is still accepted here until the
  link is back.

Accepted costs while cut off: failed-login lockout and IP blocking count per node;
a TOTP code used on one side can be used once more on the other side. Refused sign-ins (console,
OIDC, SAML, API applications) and refused console actions are **not journaled** anywhere: nothing
can be written there, and they are not queued. They are visible only on that node: counted in its
degraded-mode status file (`web.refused`) and, for some, a WARNING line in its api log.

#### What a cut-off node buffers, and where

The reply never waits for the primary: what the node would have written goes to its **journal
queue** and is written when a primary answers again, oldest first:

| Buffered | Delivered as |
|---|---|
| RADIUS sign-in log rows, accounting batches | the rows, with the time they were received |
| claimed TOTP steps (replay ledger) | inserted, a duplicate is ignored |
| alerts raised or resolved on the node | the same alert, dated when it was raised |
| the database's role-change records (`cluster.db_*`) | audit rows (also re-read from their own spool) |

**Where:** on the node's disk, in the api's `degraded_queue` volume (`/var/lib/okyouin/degraded-queue`
in the api container; one file per item in `new/`). It survives an api restart or crash and is
delivered after it; a host crash can lose the last seconds. **How much:** up to
`OKYOUIN_DEGRADED_QUEUE_MAX_BYTES` (`.env`, default `1GiB` — about 250 000 items, each file takes
a 4 KiB block). Past it the **newest** item is refused, never an old one; every refused or lost
item is counted (also across a restart, in `lost.json`) and the `cluster:degraded@<node>` alert
stays open as an error with the counts. An item the primary refuses for its data (too long, a
deleted application) is moved to `bad/` beside it, kept for you to inspect and counted as lost;
remove those files when done. While the primary's schema is behind (a rolling update), the items
wait — they are not dropped. `./okyouin cluster queue` on that node shows its queue: whether it is
degraded and since when, the items waiting and the oldest, bytes used of the limit, what was
delivered, dropped or refused, and the losses not yet reported. It needs no database, so it works
on the cut-off node itself; while it delivers, the waiting and delivered counts move.
**How long delivery takes:** in the lab (10 min cut, 2.6 requests/s, 763 items) the queue was
delivered at about 5 items/s (2.5 min) with a fresh connection per item; the drain now keeps one
connection for the whole delivery, which should be much faster but is not yet measured on the lab.
The node answers more slowly while it delivers.

Not buffered by the api: dropped-packet reports and health posts of the RADIUS container (it keeps
them itself), console changes (refused), sign-ins to the console, OIDC, SAML or an API application
(refused).

### Data a cut-off primary loses — the accepted loss

When the **primary** itself is cut off, it does not know it at once: it keeps acknowledging writes
until Patroni demotes it (it can no longer renew its leader key — about 12–20 s measured). Meanwhile
the other side promotes its replica. When the link is back, the old primary is rewound to the new
primary's history, and **the writes it acknowledged in that window are discarded** (in the lab: 27
and 39 console writes, plus the RADIUS journal rows of those seconds). Two writable primaries never
exist at the same time.

This loss is accepted by design and **journaled**, so you know what was lost:

- Audit journal, filtered by that node: `cluster.db_stopping` (with the cause, e.g. it lost etcd),
  `cluster.db_demoted`, `cluster.db_data_discarded` (time window, number of committed transactions,
  bytes, the tables touched), `cluster.db_rewind_finished`; the new primary records `cluster.db_promoted`.
- Alert `cluster:data_discarded:<id>` ("Data written on <node> between … was discarded"). It stays
  open until an administrator resolves it.
- A raw copy of the discarded WAL is kept inside that node's database container (the alert names
  the path). It contains database rows, password hashes included: handle it like the database.
- Known gap: the table list of the summary can miss a table (seen: `users`).

### Lag and the recovery point (RPO)

Replication is asynchronous. On a healthy LAN the replica is 0 bytes behind. Patroni promotes a
replica **automatically only if it is at most 1 MiB of WAL behind** (`maximum_lag_on_failover`); a
replica further behind is not promoted, and the cluster waits for the old primary instead. So the
loss at a crash is bounded by about 1 MiB of WAL, plus the cut-off window above. The alert
`cluster:replica_lag` fires when a replica is more than 60 s or more than 1 MiB behind — fix its
network, disk or load before you depend on a failover. A forced promotion of a lagging replica
(`switchover --force --confirm FAILOVER`) loses what it has not replayed.

### Keep enough WAL for a rewind

After a failover the old primary comes back as a replica by itself: Patroni rewinds it
(`pg_rewind`), and it then replays from the last checkpoint both histories still share — up to one
checkpoint distance *before* the failover — asking the new primary for that write-ahead log. Under
heavy writes (a mass import, an accounting storm, a restore) checkpoints are up to `max_wal_size`
apart, so the new primary must keep more than that. If it does not, the old primary asks for a
segment that is gone (`requested WAL segment … has already been removed`) and stays `starting`.
A cluster built with this release keeps `wal_keep_size = 2GB` and `max_slot_wal_keep_size = 4GB`;
one built earlier kept 512MB / 2GB, which a burst exceeds. Only `wal_keep_size` holds the WAL from
before the failover, counted back from where the *new* primary is now: the old primary comes back
by itself if the new one has written less than about **1 GB** by then (a restart, a short network
cut), not after a long absence under heavy writes.

**An existing cluster: raise it once, on any database node.** `bootstrap` settings apply only when
a cluster is first made; these take effect on every node within seconds, without a restart:

```sh
./okyouin cluster wal-retention            # show the live values against the rule (changes nothing)
./okyouin cluster wal-retention --apply    # raise what is short, then read it back
```

`--apply` writes only the settings that are short, with the values your cluster needs, into Patroni's
dynamic configuration (the REST `PATCH /config`, the same as `patronictl edit-config`); it never lowers
anything. `./okyouin cluster status` prints that command whenever the live settings are below the rule: `wal_keep_size` at least 2 × `max_wal_size`, `max_slot_wal_keep_size` at
least 2 × `wal_keep_size` (or unlimited). The cost is disk ([§2](#hosts)).

**A member already stuck this way** (its `diagnose --ha` shows `[WAL-REMOVED]`, the leader's shows
`[WAL-REMOVED-PEER]` naming it) is rebuilt from the leader — its database directory only; the ring,
the roster and the machine stay as they are. On any database node:

```sh
./okyouin cluster reinit <member> --confirm WIPE-REPLICA
```

It refuses the leader (switch over first), a cluster without a leader, and a member that already
streams on the leader's timeline (`--even-if-streaming` to rebuild it anyway). It drops the member's
replication slot on the leader (it held WAL only for the copy being deleted), asks Patroni to
re-clone it, and waits until the member streams on the leader's timeline (`--wait-seconds`, 1800).
Without `--confirm WIPE-REPLICA` it prints what it would do and the exact command, and changes nothing.
If the member streams again but its slot on the leader is still invalidated (`lost`), it drops that
slot itself (ending its WAL sender first; the member reconnects and Patroni makes the slot again). A
member that already streams through an invalidated slot (`cluster:slot_invalid`) is cured by
`./okyouin cluster reinit <member>` alone: only the slot is dropped, nothing is rebuilt, no confirmation.

### Restarting and stopping

`./okyouin restart` / `stop` / `start` work on a cluster node as on a single server; on the leader a
restart is a failover, so switch over first. `./okyouin down -v` and `./okyouin uninstall` are refused
on a cluster member: take it out first ([§5](#5-removing-and-replacing-machines)).

---

## 5. Removing and replacing machines

All run on a database node that **stays**; every step says what it changes before it does.
Details and flags: [INSTALL.md §13 "Removing a node"](INSTALL.md#13-ha-cluster-two-database-nodes-and-a-witness).

| Goal | Command |
|---|---|
| Take a database node out | `./okyouin cluster remove-node --node <name>` (never the leader: switch over first) |
| …then, right away, on the removed machine (until then it keeps serving RADIUS and logins, and its console still writes into the cluster) | `./okyouin uninstall --confirm=DELETE-ALL-DATA`, or keep it as a separate server: `./okyouin cluster detach` (asks you to type `FORK-MY-DATA`) |
| A dead machine | `./ha-deconvert.sh --decommission-dead --node-name <n> --node-address <a>` |
| Rebuild a node at the same address | `./okyouin cluster add-node --address <a> --reinstall`, then a fresh install and the printed join there |
| Rebuild only a replica's database copy (it cannot catch up: `[WAL-REMOVED]`) | `./okyouin cluster reinit <member> --confirm WIPE-REPLICA` ([§4](#keep-enough-wal-for-a-rewind)) |
| Remove the witness (3+ database nodes) | `./okyouin cluster remove-witness`, then on the witness `./witness-join.sh --leave` |
| A witness that is gone for good | `./okyouin cluster remove-witness --forget <address>` |
| Rebuild the witness | `./okyouin cluster add-witness --address <w> --reinstall` |
| Back to one server | `remove-node` every other node, then `./ha-deconvert.sh` on the last one |

### Emergency: a cut-off replica becomes a standalone server

If the machine is cut off and no other member can be reached, run `./okyouin cluster detach` on it.
It cannot check that the cluster took the node out first, so it warns and asks you to type
`NOT-A-MEMBER`; then it shows the fork warning (a full copy of the data and the master key stays
here) and asks you to type `FORK-MY-DATA`. Anything else cancels with "Nothing was changed."
`--confirm NOT-A-MEMBER` / `--confirm FORK-MY-DATA` give the same answers for scripts (without a
terminal and without the flags it refuses). At the end it prints what to do next: once the old
cluster's primary is reachable, run `./okyouin cluster remove-node --node <this node>` there.
Until then, and afterwards, the two are **independent servers** (point clients at only one of
them). To bring the machine back: wipe it (`./okyouin uninstall`) and add it again with
`./okyouin cluster add-node`; whatever was changed here after the detach is lost.

A removed machine that was **not wiped** still holds the data, the master key and the etcd CA key;
afterwards run `./okyouin cluster rotate-ca` ([§7](#7-security-and-certificates)). With fewer than three
votes left (one database node + witness, or two database nodes without a witness) the commands say
what the cluster can no longer survive and ask first.

---

## 6. Rolling update

The same `./okyouin update --from <bundle> [--images <archive>]` as on a single server, one machine at
a time: **every replica, then the leader, then the witness**. Copy the new bundle (and image archive)
to every machine first; to the witness, `okyouin-witness-images-<new>.tar.zst` with `SHA256SUMS`. Start anywhere: on the wrong machine the update refuses before it writes
anything and names where to start. Schema migrations run once, on the leader; the leader's run also
takes the database dump that is the cluster's rollback point. Each database node is out for about a
minute while it updates (measured: RADIUS ≈ 60 s, console ≈ 55 s); the other node keeps serving, and
the leader's run hands the primary over first (writes pause a few seconds). The witness updates
without an outage. A replica whose new release needs the leader's schema finishes by itself once the
leader is updated. Removing a node took 9 s on the lab, adding one back (fresh install + `add-node` +
join) about 4.5 min. One update or membership change runs at
a time cluster-wide. What each step does, re-runs and the out-of-order override:
[INSTALL.md §13 "Updating a cluster"](INSTALL.md#13-ha-cluster-two-database-nodes-and-a-witness).

---

## 7. Security and certificates

- **Firewall first.** 2379, 2380, 5432, 8008 only between the cluster's machines, 9443 only during a
  join; nothing of it towards users ([§2](#network)).
- **Patroni's REST API** requires `PATRONI_REST_PASSWORD` for its control calls (switchover,
  failover, restart, reload); a database node does not start without it. Reads stay open (the
  health checks use them). The value is the same on every node; the join copies it.
- **PostgreSQL** admits only `PG_ALLOW_CIDR` (by default each declared database node's `/32`) and
  the node's own Docker network. `add-node` and `cluster sync` widen it when a node is added; it is
  never narrowed on removal.
- **Cluster-wide secrets** (database and replication passwords, `SECRET_KEY`, the Patroni password,
  the master key) travel over the one-shot, pinned join channel, never through the database. The
  witness receives none of them.
- **etcd encrypts both channels, but authenticates no client and no peer**. The
  client channel (2379: Patroni, the api, `etcdctl`) is one-way TLS: each member presents its own
  certificate (825 days) from the cluster's own CA (10 years) and clients verify it, but present
  none (`ETCD_CLIENT_CERT_AUTH=false`). The peer channel (2380, the members' Raft traffic) uses
  etcd's auto-TLS: a self-signed certificate per member, encryption only, no CA. So any machine that
  can reach 2379/2380 can read and change the cluster's state — that is why these ports must be
  open only between the cluster's machines, over a trusted interconnect or a VPN. The **etcd agent** container on every member renews its client certificate 45 days
  before the end, with nothing restarted. `./okyouin cluster renew-cert [--all]` does it now.
- **Replacing the etcd CA**: `./okyouin cluster rotate-ca` on any member, with every member answering
  and on the same release; nothing restarts. Run it after a machine left without being wiped, when
  the CA key may have leaked, and before the CA ends. Afterwards `./okyouin seal-etcd-ca` and
  `./okyouin backup` on every database node. Interrupted rotations, a member "out of sync" and an
  already expired CA: [INSTALL.md §13](INSTALL.md#13-ha-cluster-two-database-nodes-and-a-witness).

---

## 8. Backup and restore

- `./okyouin backup` (and the scheduled backup, which runs on the leader) works on any node that
  reaches the primary; the archive lands in **that node's** backup volume. A cut-off node refuses.
- Each archive also carries the cluster's **etcd CA, sealed under the master key**. When it is
  missing the alert `backup:incomplete@<node>` says so; on that node: `./okyouin seal-etcd-ca`, then
  `./okyouin backup`.
- **Restore runs on the leader only**, and only while every database node streams from it. Copy the
  archive to the leader first (`./okyouin backup export` on the node that holds it). Before anything
  stops, the restore asks the cluster and refuses with the reason: not the leader (it names the
  leader), no writable primary, or a node not streaming (`--allow-degraded` to go on knowingly).
  The other nodes take the data by replication; console sessions end everywhere.
- The archive's etcd CA is installed when the cluster trusts it, and set aside as
  `config/etcd-ca.restored-<UTC>` when the cluster has rotated to another CA since.

Full text: [INSTALL.md §13 "Backups on a cluster"](INSTALL.md#13-ha-cluster-two-database-nodes-and-a-witness)
and [§7](INSTALL.md#7-backup-and-restore).

---

## 9. Diagnose and troubleshooting

**Diagnose.** When the cluster misbehaves, run on **every** machine (each database node and the
witness) and send all archives together:

```sh
./okyouin diagnose --ha          # verdict, one next step, findings with their cure
```

It reads and changes nothing, works on a node whose database does not start, and puts secrets in the
archive only as fingerprints (the same `cluster-fingerprint` on every database node means they agree).
What it reads: [INSTALL.md §13 "Cluster diagnostics"](INSTALL.md#13-ha-cluster-two-database-nodes-and-a-witness).

| Symptom | Cause and fix |
|---|---|
| `--prepare`, `add-witness` or `ha-join.sh` stops: this node cannot reach its own 2379 / 8008 | The hairpin rule is missing. Add the printed `ufw allow … from 10.254.90.48/28 …` rule, run the same command again. Nothing was changed. |
| The join refuses: the node's database holds data | By design: the join replaces it. Add `--confirm DISCARD-LOCAL-DATA` (a dump is kept in `pre-join-backup/`). |
| `add-node` stops in the preflight naming another node's `PG_ALLOW_CIDR` | Run `./okyouin cluster sync` on the node it names, then `add-node` again. |
| A node is in the ring but does not stream | Usually `PG_ALLOW_CIDR` on the primary does not admit it. `./okyouin diagnose --ha` on both; `./okyouin cluster sync` on the primary. |
| A replica stays `starting`; `diagnose --ha` shows `[WAL-REMOVED]` (or the leader's `[WAL-REMOVED-PEER]` names it) | It needs WAL the leader already recycled and can never catch up by streaming. `./okyouin cluster reinit <member> --confirm WIPE-REPLICA` ([§4](#keep-enough-wal-for-a-rewind)). |
| A former primary `running` on an older timeline (`[FORKED]`; `cluster status`: SYNC `stuck`, BEHIND `forked`) | It wrote while cut off. On it: `./okyouin restart postgres` (Patroni rewinds it); if it stays so, on the leader `./okyouin cluster add-node --address <a> --reinstall`. |
| `diagnose --ha` verdict **Isolated** | This node reaches no other member and the etcd ring does not answer a read from here: the others are down, or the path is cut. What it shows is its own last view. Start a machine that is down (`./okyouin up -d` there) or restore the path; then `cluster status` on a member in the ring. |
| Console changes answer "no writable primary" (503) on one node | That node is cut off ([§4](#what-a-cut-off-node-does-and-does-not-do)). Check its link to the others on 2379/5432/8008; it recovers by itself when the link is back. |
| Writes stop on every node | No majority: two of the three machines are unreachable from each other. Bring a machine or the link back. |
| Alert "Data written on … was discarded" | A cut-off primary's last seconds were lost ([§4](#data-a-cut-off-primary-loses--the-accepted-loss)). Read the Audit entries of that node, redo what is missing, resolve the alert. |
| `diagnose --ha` or a join names the replicator role (missing, no `REPLICATION LOGIN`, wrong password) | On the leader: `./okyouin cluster replicator-role` — it creates the role or sets its flags and the password of that node's `.env` (`POSTGRES_REPLICATION_PASSWORD`, the same on every database node). |
| `cluster switchover` refused: no candidate / target behind | The target is not streaming or lags. `cluster status`; wait for it to catch up. Forced: `--force --confirm FAILOVER` (loses unreplayed data). |
| Decommission in the console refused: still a member | The roster row is a live machine. Use `./okyouin cluster remove-node --node <name>`. |
| `./okyouin update` refused: "NOT updating … Start here: …" | Run it on the machine named. "being updated right now" / "another command is changing this cluster": wait for that run, then repeat. |
| An update stopped half way | Run the same command again on that machine; it continues. |
| `./okyouin restore` exit 6 / 5 / 7 | Not the leader (go to the named leader) / cut off / a node not streaming (`--allow-degraded`). Nothing was changed. |
| `backup:incomplete@<node>` | `./okyouin seal-etcd-ca`, then `./okyouin backup` on that node. |
| `add-node` / `add-witness` refused during a CA rotation | Finish it: `./okyouin cluster rotate-ca` again. A stopped rotation is always cured by the same command. |
| `cluster:etcd_cert_expiring` | The agent did not renew: `./okyouin logs etcd-agent` on that member, then `./okyouin cluster renew-cert`. |
| `./okyouin down -v` / `uninstall` refused on a node | It is still a member. `remove-node` (or `remove-witness` + `--leave`) first ([§5](#5-removing-and-replacing-machines)). |

---

## 10. Alerts

Raised in the console (and to syslog / e-mail as configured); they resolve by themselves when the
condition clears, except the two data alerts.

| Alert | Meaning | What to do |
|---|---|---|
| `cluster:node_down` | A roster node's database is not running | Bring it back, or remove it if it is gone |
| `cluster:etcd_member_down` | An etcd member (often the witness) does not answer; the message says whether one more loss stops writes | Bring it back, or `remove-node` / `remove-witness` |
| `cluster:degraded@<node>` | That node answered without a writable primary for a while; how many journal rows were delivered (or lost) | Find why its link failed |
| `cluster:failover` | A replica took over without anyone asking | Find why the old primary failed |
| `cluster:data_discarded:<id>` | A cut-off primary's writes were discarded at its rejoin | Read the Audit entries, redo what is missing, resolve it by hand |
| `cluster:rewind_failed:<id>` | A node could not be rewound to rejoin | `./okyouin diagnose --ha` on it; resolve by hand |
| `cluster:replica_lag` | A replica is > 60 s or > 1 MiB behind: it would not be promoted | Network, disk or load of that node |
| `cluster:readiness` | A replica out of sync keeps its last good RADIUS configuration | Restore its streaming |
| `cluster:pg_allow_cidr` | A node's `PG_ALLOW_CIDR` refuses another node | `./okyouin cluster sync` on the node named |
| `cluster:connection_ceiling` | `max_connections` too low for the cluster | `./okyouin cluster max-connections --apply` on any database node; it prints the restarts that follow (every replica, then `cluster switchover` and the former leader) |
| `cluster:slot_invalid`, `cluster:orphan_slots` | A replication slot lost its WAL / matches no node | `./okyouin cluster reinit <node>` (only the slot when it streams) / confirm the node is gone |
| `cluster:phantom_node` | A node streams under a name not in the roster (a removed machine still running) | Wipe or detach that machine |
| `cluster:departed_witness_running` | A removed witness still runs its etcd | `./witness-join.sh --leave` there, or `remove-witness --forget` |
| `cluster:etcd_unreachable` | The leader cannot read the etcd ring | `./okyouin diagnose --ha` |
| `cluster:etcd_cert_expiring`, `cluster:etcd_ca_expiring` | A member certificate / the CA ends soon | `renew-cert` / `rotate-ca` ([§7](#7-security-and-certificates)) |
| `backup:incomplete@<node>` | That node's archives lack the sealed etcd CA | `./okyouin seal-etcd-ca`, then `./okyouin backup` |

### The cluster signal (every node mails its own view)

The alerts above need a writable primary and a leader that sees the fault; a node cut off from the
primary can record none. So **every database node** also looks at the cluster itself every 30 s —
Patroni, the etcd ring and its own database, read only — and e-mails what it sees wrong: cut off,
no primary, the ring below a majority, a member down / missing / stuck (running but replicating
nothing, or on a forked timeline) / still on its way.

- **Who gets it:** the alert recipients (Settings ▸ Alerts) **and every active administrator with an
  e-mail address**, in one message (Bcc), past the alert filters. Only SMTP must be set up.
- **When:** after a problem has been seen for 2 minutes (15 minutes for a member that is starting or
  cloning — an update or `add-node` does that), at once when a new problem joins, a reminder every
  30 minutes, and "restored" after 2 minutes with nothing wrong. Each node mails its own view, so a
  breakdown seen from three nodes gives three messages; the subject says "broken down" (writes
  stopped, or the sender is cut off) or "degraded" (the cluster still writes).
- **Nothing is written** on the way (no alert row, no audit row, no delivery record); the episode
  (what was mailed, when) is kept in `cluster-signal.json` on the node's `degraded_queue` volume, so
  an api restart neither repeats the first message nor loses the "restored" one.
- **At sign-in**, a user with *cluster view* (or an administrator) on a node that sees a breakdown
  gets a notices screen before the console: what this node sees, with the next step for each, and
  the firing `cluster:node_down` / `cluster:etcd_member_down` / `cluster:etcd_unreachable` and any
  critical `cluster:*` alert. "Continue" always goes on; with nothing broken the screen is skipped.

---

## 11. Not available yet

- Sign-in with push, e-mail, OIDC, SAML or the Windows agent on a **cut-off** node: today it
  answers only what [§4](#what-a-cut-off-node-does-and-does-not-do) lists.
- **Per-node web TLS certificates**: the certificate set in the console is served by every node, so
  it must name every node's address (or the shared balancer name).
- `cluster verify --rehearse` (a rehearsed failover and hand-back): not ported.
- **Online updates**: an update always comes from a bundle you copy to each machine.

## 12. Verified on real hosts

On a three-host lab (two database nodes and a witness, one LAN). With the low-level scripts: install,
conversion of a populated server, witness and node join, both nodes serving RADIUS, the console and
OIDC under their own address, crash / stop / kill failover, switchover under load, loss of the
witness, network partitions with either node as the primary (including the discarded writes),
configuration and TLS changes reaching the other node, the Cluster page, backup on both nodes and
a real restore. With the wizard commands (release 0.0.3/0.0.4): building the cluster (`init`,
`add-witness`, `add-node`), `cluster status`, Active/Active writes and RADIUS on both nodes,
failover on a partition, switchover, removing a node and adding it back, rebuilding the witness
(`add-witness --reinstall`), certificate renewal (`renew-cert`, `--all`), CA replacement
(`rotate-ca`), the rolling update of both nodes and the witness, and `diagnose --ha`.

Not yet on real hosts (test suites only): removing the witness (`remove-witness`, `--forget`,
`witness-join.sh --leave`, which need three database nodes), `cluster detach`, the update finisher
(a release with a schema change), an interrupted update or CA rotation, and the browser console's
Cluster page on the wizard-built cluster.
