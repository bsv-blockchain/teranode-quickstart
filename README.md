# Teranode Quickstart

A Docker-based one-command setup for running a [Teranode](https://github.com/bsv-blockchain/teranode) full node on mainnet, testnet, regtest, or teratestnet.

---

## Quick start

```bash
git clone https://github.com/bsv-blockchain/teranode-quickstart.git
cd teranode-quickstart
./setup.sh       # interactive: pick network + mode, generate .env
./start.sh       # docker compose up with the right profiles
./status.sh      # verify everything healthy
./rpc.sh getblockcount    # chain queries via JSON-RPC
./cli.sh getfsmstate      # teranode-cli for FSM / seeder / etc.
```

To stop: `./stop.sh`. To tail logs: `./logs.sh blockchain`. To upgrade Teranode: `./update.sh`.

Read [docs/NETWORKS.md](docs/NETWORKS.md) before deciding which network to run.

---

## What you get

Running `./setup.sh && ./start.sh` stands up:

| Service                | Purpose                                   | Port (host)           |
|------------------------|-------------------------------------------|-----------------------|
| Teranode microservices | blockchain, asset, propagation, rpc, etc. | various (see below)   |
| PostgreSQL 17          | Blockchain state & indexes                | 127.0.0.1:5432        |
| Redpanda (Kafka)       | Inter-service event streaming             | 127.0.0.1:9092        |
| Aerospike 8.1.2        | UTXO store                                | 127.0.0.1:3000        |
| Prometheus             | Metrics                                   | 127.0.0.1:9090        |
| Grafana                | Dashboards (Teranode + Aerospike)         | http://localhost:3005 |
| Kafka Console          | Topic viewer with protobuf decoding       | http://localhost:8080 |
| Nginx asset cache      | Caching reverse proxy for asset API       | 127.0.0.1:8000        |
| Alert System           | BSV network alerts (mainnet + testnet)    | none (outbound only)  |

All services are internal by default. `HOST_IP` in `.env` controls binding for **only these 3 ports**:

| Port  | Service          | Why you might expose it                         |
|-------|------------------|-------------------------------------------------|
| 8090  | asset viewer UI  | browse the chain from another host              |
| 8000  | asset-cache      | full-mode: reverse proxy points here for API    |
| 9905  | P2P              | full-mode: inbound peer connections             |

Everything else — RPC (9292), Grafana (3005), Prometheus (9090), Kafka (9092/8080), Postgres (5432), Aerospike (3000), internal gRPC (8084) — is hardcoded to `127.0.0.1`. Changing `HOST_IP=0.0.0.0` does **not** expose those; edit the compose files if you really need to.

---

## Prerequisites

- Docker + Docker Compose v2 (Docker Desktop or a recent Linux install)
- A host with enough RAM, disk, and CPU for the chosen network:

| Network      | RAM (recommended) | RAM (minimum) | Disk    | CPU cores |
|--------------|-------------------|---------------|---------|-----------|
| mainnet      | **256 GB**        | 128 GB        | 2 TB+   | 16+       |
| testnet      | 32 GB             | 16 GB         | 300 GB  | 8+        |
| teratestnet  | 32 GB             | 16 GB         | 100 GB  | 8+        |
| regtest      | 8 GB              | 4 GB          | 20 GB   | 4+        |

Mainnet is memory-hungry: Aerospike holds the full UTXO set in memory and the Teranode microservices run in parallel, so 128 GB is the floor for sustained mainnet operation and 256 GB is what you actually want. Running below the recommended tier works but you'll trade sync speed, propagation latency, and headroom during block spikes.

SSD storage is strongly recommended everywhere — HDDs will bottleneck Aerospike and Postgres.

`./lib/check_requirements.sh` verifies these before setup.

### Aerospike

Quickstart ships **Community Edition only** with a single 640 GB UTXO file. Mainnet UTXO is currently around 500 GB, so there's ~140 GB of headroom — enough for now but not unlimited. If you need more capacity:

- Add a second Aerospike instance (Aerospike supports horizontal partitioning via additional namespaces / nodes), or
- Switch to Aerospike Enterprise Edition (paid license + multi-TB UTXO).

Either path requires editing `compose/docker-services.yml` and the Aerospike config; this quickstart isn't opinionated about which to choose. Most operators won't need to touch this for some time.

## Seeding

Initial sync is faster if you seed the UTXO set from an existing snapshot instead of replaying the whole chain.

BSVA hosts snapshots for **mainnet**, **testnet**, and **teratestnet** at
<https://bsva-teranode-seeds.s3.gra.io.cloud.ovh.net/>, an OVHcloud S3-compatible
object storage bucket with public read access: no account or credentials needed.
Opening that URL returns an XML listing of every file with its size and date; append a
file's `<Key>` to the URL to download it. Snapshots are laid out as
`<network>-teranode/<height>/`, and `<network>-teranode/latest.json` describes the newest
one (height, hash, files, sizes, sha256).

`seed-fetch.sh` auto-discovers the latest completed height (via the `snapshot_date.txt`
marker) and downloads the UTXO files into `seed-cache/` with 8 parallel range streams
(`SEED_STREAMS=<n>` to change):

```bash
./seed-fetch.sh           # downloads latest for the network in .env
./seed.sh <hash> <dir>    # next-step command is printed by seed-fetch.sh
```

Or just run `./seed.sh` with no args — it'll prompt to fetch.

Prefer to build your own seed? Skip `seed-fetch.sh` and pass a local directory
directly:

```bash
./seed.sh <block-hash> /path/to/seed-dir
```

Snapshots are typically pruned — spent UTXOs are not included. For full historical TX data, skip seeding and let the node sync from scratch.

## Pruning and archival

By default, Teranode prunes spent outputs from the UTXO store **after 288 blocks** (~48 hours). This is the recommended setting and keeps Aerospike's memory + disk footprint bounded. **Do not raise the pruning depth** unless you have a specific reason — every extra block you retain grows Aerospike proportionally, and mainnet's UTXO churn is high.

If you need the full historical block data (indexers, explorers, chain analysis), enable the optional **blockpersister** service by adding `blockpersister` to `COMPOSE_PROFILES` in `.env` (e.g. `COMPOSE_PROFILES=legacy,p2p,blockpersister`). It writes raw block data to disk and runs in parallel with the pruner — pruning behaviour is unchanged, you just gain a durable archive.

Archival mode costs significant disk space (grows with chain size — budget multiple TB on mainnet). Most operators should leave `blockpersister` out of `COMPOSE_PROFILES` and rely on the default 288-block pruning window.

> **Upgrading from an earlier quickstart:** `pruner_block_trigger` is a new key in `.env`. If your `.env` predates this version, either re-run `./setup.sh` (it picks the right value from your archival choice) or add `pruner_block_trigger=OnBlockMined` to `.env` directly (assuming `COMPOSE_PROFILES` does not include `blockpersister`). `./start.sh` warns on mismatch.

---

## How it's wired

**`.env` is the single source of truth for your install.** It is git-ignored, so `git pull` never creates merge conflicts on your customisations. `.env.example` (committed) shows the defaults.

Two zones live in `.env`:

**Quickstart-orchestration vars** (UPPERCASE) — only the quickstart scripts read these:
- `TERANODE_VERSION` — image tag, bumped by `./update.sh`
- `HOST_IP` — bind address for externally-exposed ports
- `SETTINGS_CONTEXT`
- `MEM_LIMIT_<SERVICE>` — per-service container memory caps, written by `./setup.sh` scaled to host RAM (see `lib/mem_limits.sh`). Teranode derives its Go GC memory limit (GOMEMLIMIT) from each cap, so a capped service garbage-collects instead of ballooning past host RAM
- `COMPOSE_PROFILES` — comma-separated list of optional services to run (`legacy`, `p2p`, `alert`, `blockpersister`, `monitoring`, `seeding`). Read directly by `docker compose`, so bare `docker compose up -d` honours it
- `POSTGRES_PASSWORD`

**Teranode settings** (lowercase / camelCase, matching upstream `settings.conf`) — passed straight into the Teranode containers via `env_file: .env`:
- `network` — `mainnet`, `testnet`, `regtest`, or `teratestnet`
- `clientName` — identity shown in explorer
- `listen_mode` — `listen_only` or `full`
- `rpc_user`, `rpc_pass` — generated by `setup.sh`
- `grpc_admin_api_key` — shared secret every Teranode service uses to call Blockchain, which refuses to start without it. Generated by `setup.sh`; `./start.sh` fills it in when it is missing
- `asset_httpPublicAddress`, `p2p_advertise_addresses` — only needed for full mode
- `minminingtxfee`, `blockmaxsize`, `excessiveblocksize` — per-network consensus knobs
- `logLevel`, `p2p_dht_mode`, `p2p_health_check_enabled`

Per-network Alert System settings (genesis keys, protocol ID) are not in `.env`: they are network facts, so they ship in `config/alert/<network>.env`, which only the `alert` service reads, ahead of `.env`. Set the same key in `.env` to override.

`setup.sh` writes sensible defaults; edit any of these directly if you need to. There is no rename or translation layer — the key in `.env` is the same key Teranode reads. `SETTINGS_CONTEXT=docker.m` picks up upstream defaults from the image's built-in `settings.conf`; env vars override the keys you care about.

---

## DHT mode

`p2p_dht_mode` defaults to **`off`** for all networks in this quickstart. Three modes exist:

- **`off`** — no DHT. Only connects to bootstrap + topic peers. Lightweight, no network scanning. Safe on abuse-sensitive hosts (Hetzner, OVH).
- **`client`** — queries the DHT but doesn't advertise. Still opens 100+ peer connections. Fine for dev boxes.
- **`server`** — full DHT participation: advertises, stores records, routes queries. Needed only if you're operating as a bootstrap/relay node and have configured `p2p_advertise_addresses` with a public reachable address.

Only switch to `server` if you know what you're doing. Most operators should leave this alone.

> **Warning:** `server` mode probes 100+ peers to build its routing table. Some providers (Hetzner, OVH, and similar abuse-sensitive hosts) flag this as port scanning and may issue abuse reports or suspend your server. Use `off` or `client` on those networks unless you've cleared it with the provider.

`p2p_dht_mode` covers the Teranode P2P service only. The Alert System uses the public IPFS DHT in client mode and has no `off` setting; see [Alert System](#alert-system).

## Alert System

The `alert` service runs Teranode's Alert System (`teranode.run -alert=1`). It joins the BSV alert network over libp2p, syncs the alert history from peers, and applies validly signed alerts to this node: informational messages, UTXO freeze / unfreeze, confiscation-transaction whitelisting, block invalidation, peer ban / unban, and alert-key rotation. An alert counts only with signatures from 3 of the 5 alert key holders.

**On by default for mainnet and testnet** (`alert` in `COMPOSE_PROFILES`). teratestnet and regtest have no alert network, so `setup.sh` leaves it off there. `./start.sh` warns when it is off on mainnet or testnet.

Why it is on: the BSV Association's [SV Node v1.1.0 release notes](https://github.com/bitcoin-sv/bitcoin-sv/releases/tag/v1.1.0) state that node operators are required to run the Alert System, and that operators who don't risk being banned and/or having their blocks rejected by those who do. Under the [Network Access Rules](https://nar.bsvblockchain.org/frequently-asked-questions/faq-for-miners), mining nodes enforce the rules by implementing directives received through the Alert System. Those statements were written for SV Node; the alert network and its directives are the same for Teranode.

| Network | Topic                          | Protocol ID                           | Genesis keys                |
|---------|--------------------------------|---------------------------------------|-----------------------------|
| mainnet | `bitcoin_alert_system`         | `/bitcoin/alert-system/1.0.0`         | Teranode built-in           |
| testnet | `bitcoin_alert_system_testnet` | `/bitcoin-testnet/alert-system/0.0.1` | `config/alert/testnet.env`  |

Teranode ships the mainnet protocol ID and genesis keys for every network, so on testnet `config/alert/testnet.env` supplies the testnet values (from go-alert-system [`app/config/envs/testnet.json`](https://github.com/bsv-blockchain/go-alert-system/blob/v0.1.17/app/config/envs/testnet.json), the library Teranode embeds). Without them a testnet node cannot sync alert history from testnet peers or verify testnet alerts.

**Network.** Alert peers are found through the public IPFS DHT in client mode: the service dials the IPFS bootstrap nodes, then looks up peers on the alert topic. Dialing private address ranges is blocked. This is the traffic `p2p_dht_mode=off` avoids for the P2P service, and the Alert System has no equivalent switch. On abuse-sensitive hosts (Hetzner, OVH) clear it with your provider, or drop `alert` from `COMPOSE_PROFILES`.

The node is outbound-only. Port 9908 is not published, and no address is advertised. Outbound connections are enough to sync history and receive alerts. With no public address on its interfaces, go-alert-system would otherwise ask `https://ifconfig.me/ip` on every libp2p address lookup and leak a TLS connection per request: about 1,500 open sockets and 2-3 requests/s at steady state. Advertising that address only gives other alert nodes an unreachable entry to dial. `compose/docker-teranode.yml` therefore points `ifconfig.me` at `127.0.0.1` for the alert container (`extra_hosts`). To accept inbound alert peers instead, add `ports: ["9908:9908"]` to the `alert` service, open 9908/tcp, and remove the `extra_hosts` entry so the node can advertise its public IP. Keep the host port at 9908, and expect the connection leak back. `HOST_IP` does not cover this port.

Discovery needs at least one reachable alert peer on the topic. Most nodes on the topic are outbound-only like this one, so a node may sit at `Running peer discovery` until a reachable peer accepts it. The container stays healthy meanwhile, and the rest of the node is unaffected.

**State.** Alert history lives in `alert.db` on the `teranode-data` volume (`/app/data/alert.db`); `./clean.sh --data-only` wipes it and the node resyncs from peers. The libp2p peer ID changes on every start: go-alert-system regenerates its key file each time. Because the node advertises no address, old IDs don't linger as dead entries in peer discovery. For a stable ID anyway, set `alert_p2p_private_key` in `.env` to 128 hex characters: the 64-byte Ed25519 private key (32-byte seed followed by the 32-byte public key). OpenSSL 1.1.1 or newer can make one; macOS's LibreSSL can't, so run it in the Teranode image there:

```bash
docker run --rm --entrypoint sh "ghcr.io/bsv-blockchain/teranode:$(grep -m1 '^TERANODE_VERSION=' .env | cut -d= -f2)" -c \
  'k=$(openssl genpkey -algorithm ed25519); printf "%s\n" "$k" | openssl pkey -outform DER | tail -c 32 | xxd -p -c 64 | tr -d "\n"; printf "%s\n" "$k" | openssl pkey -pubout -outform DER | tail -c 32 | xxd -p -c 64'
```

**Check it.** `./status.sh` reports whether the alert service has joined the topic in its current run. `./logs.sh alert` shows the detail: `successfully synced up to sequence N` and `subscribed to bitcoin_alert_system[_testnet] topic`. The service subscribes to the topic only after it has synced with peers, typically 1-3 minutes after start. Alerts that act on UTXOs or blocks the node hasn't synced yet are stored unprocessed and retried every 5 minutes.

**Turn it off.** Remove `alert` from `COMPOSE_PROFILES` in `.env`, then `./stop.sh && ./start.sh`.

## Listen-only vs full mode

**Listen-only** is the default. Your node receives blocks and transactions from peers but doesn't serve the asset API or accept inbound P2P. No public exposure needed — works behind NAT, no firewall tweaks, no reverse proxy. Good for operators who just want an up-to-date local view of the chain.

**Full mode** is required if you want your node to participate in propagation or be discoverable by other nodes. You must:

1. Own a public endpoint (domain + TLS) that proxies to this host's port 8000 (asset cache) and can accept inbound TCP on port 9905 (P2P).
2. Configure the reverse proxy / firewall yourself. This repo is opinion-free on how — use Caddy, Cloudflare Tunnel, nginx + Let's Encrypt, a VPS with a domain, whatever fits your infrastructure.
3. Provide the resulting `asset_httpPublicAddress` (full URL incl. `/api/v1`) and `p2p_advertise_addresses` (libp2p multiaddr, e.g. `/dns4/host/tcp/9905`) to `setup.sh`.

After `start.sh` brings the stack up, `lib/reachability.sh` probes the declared endpoints from a throwaway container and reports pass/fail. It's a diagnostic, not a gate — you can ignore it if you know better.

> **No tunnel helpers shipped.** This quickstart does not bundle ngrok or similar. Bring your own reverse proxy / public endpoint.

## Security: CVE-2026-98432 (Multipath TCP)

[CVE-2026-98432](https://ubuntu.com/security/CVE-2026-98432) is a use-after-free in the Linux kernel's IPv4 TCP handshake. Remote code execution was demonstrated against servers with a Multipath TCP (MPTCP) listener. Since Go 1.24, Go programs, Teranode included, open their Linux listen sockets as MPTCP by default.

Every Teranode container therefore runs with `GODEBUG=multipathtcp=0` (set in `compose/docker-teranode.yml`), which makes Teranode listen on plain TCP. This is an interim mitigation, not a fix: the kernel bug is not limited to MPTCP, and the [Go security team](https://groups.google.com/g/golang-announce/c/PCoQcdxoScw) calls this setting a fragile mitigation. Containers share the host kernel, so the real fix is a patched host kernel; install it and reboot when your distribution ships one.

Exposure is highest when `HOST_IP` publishes the asset (8090) and P2P (9905) ports beyond the host. The default `127.0.0.1` keeps them loopback-only.

Existing installs pick the setting up with `git pull && ./start.sh`, which recreates the Teranode containers; `.env` needs no change. The compose value overrides any `GODEBUG` in `.env`; add other Go debug settings next to it in `compose/docker-teranode.yml`.

---

## Commands

| Script           | Purpose                                                     |
|------------------|-------------------------------------------------------------|
| `./setup.sh`     | Interactive first-time config. Writes `.env`.               |
| `./start.sh`     | Bring the stack up for the configured network.              |
| `./stop.sh`      | Graceful shutdown (FSM → IDLE unless catching up, then `docker compose down`). |
| `./update.sh`    | Check GitHub for a newer Teranode release; bump `.env`; pull; restart. See below. |
| `./cli.sh …`     | Run `teranode-cli` inside the blockchain container (FSM state, seeder, admin). Ex: `./cli.sh getfsmstate` |
| `./rpc.sh …`     | Call JSON-RPC at localhost:9292 (chain queries, TX submission). Ex: `./rpc.sh getblockcount` |
| `./seed-fetch.sh`| Download the latest BSVA-hosted snapshot (auto-discovers the newest completed height, downloads the UTXO files and their `.sha256` sidecars into `seed-cache/`). Works for mainnet, testnet, and teratestnet. |
| `./seed.sh`      | Seed UTXO state. Args: `<block-hash> <local-seed-dir>`. With no args, prompts to fetch a BSVA-hosted snapshot. |
| `./status.sh`    | `docker compose ps` + FSM state + block count.              |
| `./logs.sh [svc]`| Tail logs for a service or all services.                    |
| `./clean.sh`     | Remove volumes / config. See flags with `./clean.sh --help`.|

### Aerospike IBD tuning

If Aerospike hits `stop_writes` during a large initial sync (mainnet IBD), use the
companion `aerospike-tune.sh` to temporarily relax defrag throttling without restarting:

````bash
./aerospike-tune.sh status            # show namespace stats + defrag drain estimate
./aerospike-tune.sh catchup           # raise lwm + drop defrag-sleep so defrag catches up
# ... wait for defrag_q to drain, data_avail_pct to recover ...
./aerospike-tune.sh restore-default   # revert to config/aerospike.conf defaults
````

Operates on the local `aerospike` container only. Run `./aerospike-tune.sh --help`
for full usage; inline comments in `config/aerospike.conf` document the steady-state
values and the catch-up tradeoffs.

---

## Updating

```bash
./update.sh --check          # dry-run: show current vs latest
./update.sh                  # interactive update
./update.sh --yes            # non-interactive (same as above + auto-confirm)
./update.sh --to v0.15.9     # pin to a specific tag (rollback)
```

The update flow:

1. Reads `TERANODE_VERSION` from `.env`.
2. Calls `https://api.github.com/repos/bsv-blockchain/teranode/releases/latest`.
3. Prints current tag, target tag, and release URL.
4. On confirm, writes the new tag back to `.env` (git-ignored → no tracked-file diff).
5. Prints the next step: run `./start.sh` to pull the new image if needed and recreate containers whose image tag changed.
6. `update.sh` itself never touches Docker; rollout stays separate from changing the local version pin.

Upgrading from v0.16.0: check the conflict WAL is empty before you run `./start.sh` on the new tag. See [docs/UPDATING.md](docs/UPDATING.md#upgrading-from-v0160).

Upgrading from below v0.15.7 on testnet or teratestnet: if your node stopped advancing, see [docs/UPDATING.md](docs/UPDATING.md) for the `rewindblockchain` recovery path.

Pulling a quickstart change that moves a support-service image (the asset cache moved to `nginx:1.30.8-alpine` for CVE-2026-123633, CVE-2026-123007 and CVE-2026-132779): `git pull`, then `./start.sh`. Compose pulls the new tag and recreates `asset-cache` on it; the cache volume carries over.

Because the version pin lives only in `.env` (and `.env` is git-ignored), `git pull` on this repo will never conflict with your local version choice. The committed `.env.example` tracks the maintainer-recommended default for new installs.

---

## Switching networks

Different networks can't share UTXO state. To switch:

```bash
./stop.sh
./clean.sh --data-only
./setup.sh   # pick the new network
./start.sh
```

---

## File layout

```
teranode-quickstart/
├── setup.sh, start.sh, stop.sh, cli.sh, rpc.sh, logs.sh, status.sh, clean.sh, update.sh, seed.sh
├── .env.example                   # committed template; copy to .env
├── docker-compose.yml             # root compose, uses ${TERANODE_VERSION} from .env
├── compose/
│   ├── docker-teranode.yml        # Teranode microservice definitions
│   └── docker-services.yml        # postgres, kafka, aerospike, monitoring, asset-cache
├── config/
│   ├── aerospike.conf
│   ├── alert/<network>.env        # per-network Alert System settings
│   ├── prometheus.yml / grafana_datasource.yaml / grafana_dashboards/
│   ├── kafka-console-config.yml / protos/
│   ├── asset-cache-nginx.conf
│   └── entrypoint.sh / wait.sh
├── lib/
│   ├── colors.sh                  # shell UI helpers
│   ├── check_requirements.sh      # Docker/Compose/RAM/disk/ports preflight
│   ├── github_release.sh          # GitHub Releases API helpers
│   ├── env_writer.sh              # idempotent KEY=VALUE upsert
│   ├── fsm.sh                     # FSM state management
│   └── reachability.sh            # post-start public-URL + P2P probe
└── docs/
    ├── NETWORKS.md                # per-network notes & caveats
    └── UPDATING.md                # detailed update flow
```

---

## RPC access

The RPC service binds to `127.0.0.1:9292` (never exposed externally by this repo). Credentials come from `.env`:

```bash
curl -u "$rpc_user:$rpc_pass" -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"1.0","id":"x","method":"getblockchaininfo","params":[]}' \
    http://127.0.0.1:9292/
```

For remote RPC access: put an authenticated reverse proxy in front of 9292 on another host and point it at this host's RPC port. RPC is **not** controlled by `HOST_IP` — it stays on `127.0.0.1:9292` no matter what. To change that, edit `compose/docker-teranode.yml` directly, and do so only with a trusted auth layer in front.

---

## Troubleshooting

- **`docker compose` fails with "services.blockchain refers to undefined volume teranode-data"** — you ran `docker compose` without this repo's root `docker-compose.yml`. Make sure you're in the repo root when invoking `start.sh`.
- **FSM stuck in `IDLE`** — `./cli.sh setfsmstate --fsmstate CATCHINGBLOCKS` manually (`RUNNING` on v0.15.x, which has no `IDLE` → `CATCHINGBLOCKS` transition). `start.sh` does this once the blockchain container is healthy; rerun it if that step timed out. From `CATCHINGBLOCKS` the node moves to `RUNNING` on its own once catchup completes.
- **Aerospike fails with "device full" / "out of space"** — UTXO has outgrown the 640 GB CE cap. See the Aerospike subsection in Prerequisites for capacity-expansion options.
- **Grafana shows "No data"** — Prometheus needs ~1 minute to scrape the first datapoints. If still empty, check `http://localhost:9090/targets`.
- **Port X already in use** — another process holds the port. `lsof -i :X` to find it. Edit `HOST_IP` or remap in `docker-compose.yml`.
- **Mainnet sync stuck** — check the [upstream release notes](https://github.com/bsv-blockchain/teranode/releases) for known issues; if nothing fits, open an issue at the upstream repo.

For anything that smells like a Teranode bug (not a quickstart bug): open an issue at [bsv-blockchain/teranode](https://github.com/bsv-blockchain/teranode/issues).

---

## Disclaimer

Teranode is under active development. Per-network caveats and recommended budgets live in [docs/NETWORKS.md](docs/NETWORKS.md) — read it before deciding to run on a particular network.

This quickstart is provided as-is without warranty. Always verify configurations and test thoroughly before using in production environments. Ensure you understand the implications of running a Teranode instance, including disk space, bandwidth, and security considerations.

### Snapshot trust and security considerations

The UTXO snapshots available at <https://bsva-teranode-seeds.s3.gra.io.cloud.ovh.net/> are provided as-is by the BSV Association. While these snapshots can significantly speed up initial node setup, it's critical to understand the security implications before using them in different environments.

#### Usage guidelines and best practices

**Snapshots are suitable for:**
- **Quick deployment** for businesses to get operational faster
- **Development and testing environments**
- **Non-mining passive nodes**
- **Applications processing confirmed transactions**

**Important considerations for production use:**
- **0-confirmation transactions**: Do not rely on 0-confirmation transactions from snapshot-initialized nodes
- **Dual-node strategy**: Use snapshots for immediate deployment while simultaneously running a full genesis sync on a separate node
- **Network consensus**: Trust the network consensus mechanism — if invalid data exists in snapshots, the network will reject it

#### How snapshots work with network consensus

**Network protection**: The Bitcoin SV network's consensus mechanism ensures that any invalid transactions or outputs in snapshots will be rejected by the network. If your snapshot-initialized node encounters invalid data, it will either:
- Reject the invalid data and continue following the valid chain
- Temporarily halt until the issue is resolved through network consensus

**Recommended deployment strategy:**
- **Immediate operations**: Use snapshot sync for quick deployment to start operations
- **Parallel validation**: Run a separate node with full genesis sync for maximum validation
- **Migration path**: Once your genesis-synced node is ready, you can migrate operations or use it for additional validation

#### Security considerations

**Trust model**: Using snapshots requires trusting the snapshot provider has not included manipulated data, though the network's consensus mechanism provides protection against invalid data propagation.

**0-confirmation risk**: Applications relying on 0-confirmation transactions should use genesis-synced nodes, as snapshot initialization bypasses the historical validation that helps detect certain attack vectors.

**For enhanced security:**
- Create and maintain your own snapshots from genesis-validated nodes
- Monitor synchronization status and network consensus alignment
- Since Teranode v0.16 the seeder verifies every snapshot file against its `.sha256` sidecar before importing. A mismatch aborts the seed; a missing sidecar only logs a warning and the file is imported unverified. `./seed-fetch.sh` refuses a download that lacks the sidecars; in a custom seed directory, keep the `.sha256` files next to the snapshot files

**Validation**: Teranode automatically validates loaded snapshot data on startup, verifying block headers, chain integrity, and the UTXO set. The network consensus mechanism provides ongoing protection against invalid data.

---

## License

Apache 2.0 — see [LICENSE](LICENSE).
