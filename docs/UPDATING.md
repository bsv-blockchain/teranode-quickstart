# Updating

```bash
./update.sh --check          # dry-run: show current vs latest
./update.sh                  # interactive
./update.sh --yes            # non-interactive
./update.sh --to v0.15.9     # pin / rollback
```

## Flow

1. Reads `TERANODE_VERSION` from `.env`.
2. Queries `api.github.com/repos/bsv-blockchain/teranode/releases/latest`.
3. If different, prints current tag, target tag, and release URL.
4. On confirm, `lib/env_writer.sh` rewrites only the `TERANODE_VERSION=` line in `.env`.
5. Prints next-step hint: run `./start.sh` to pull the new image and recreate the changed Teranode services. Data volumes persist; A node stopped in `IDLE` is moved to `CATCHINGBLOCKS` (`RUNNING` on v0.15.x) and promotes itself to `RUNNING` once caught up; a persisted `CATCHINGBLOCKS` or `RUNNING` state is resumed as-is.

`update.sh` never changes the UTXO store. On a `.env` from before the store selector it records `UTXO_STORE=aerospike` and adds the `aerospike` compose profile (`./start.sh` does the same), and on a utxoset install it fills in any missing Postgres settings. It refuses to run, leaving `.env` unchanged, when `.env`'s store settings disagree with each other or with the data on disk (see [Switching UTXO store](#switching-utxo-store)).

`update.sh` itself never touches Docker — it only bumps `.env`. This keeps the version pin and the rollout as separate steps; you can `--check` or pin a tag without touching the running stack.

## Admin API key

Newer Teranode releases refuse to start Blockchain without
`grpc_admin_api_key`, and every other service needs the same value to call it.
`./start.sh` generates one into `.env` when it is missing or blank, so an older
`.env` needs no manual step: run `./update.sh` then `./start.sh` as usual. It
never replaces a value you already set. If you rotate the key, run `./start.sh`
so every service restarts with the new value; a service left on the old key
fails its readiness check.

## Upgrading from v0.16.0

Read [Before you upgrade](https://github.com/bsv-blockchain/teranode/releases/tag/v0.16.1#before-you-upgrade)
in the v0.16.1 release notes first. The step quickstart does not do for you is
the conflict WAL check: a conflict intent v0.16.0 left in the WAL keeps block
assembly from starting on v0.16.1. Stop block assembly on its own, check the WAL
is empty, then upgrade:

```bash
docker stop blockassembly
docker exec aerospike asinfo -v "sets/utxo-store/utxo_conflictwal"   # empty or objects=0: clear
./update.sh
./start.sh                                       # starts blockassembly again
```

Don't use `./stop.sh` for this; it takes Aerospike down with everything else.
If the WAL is not empty, leave block assembly stopped and follow
[Upgrade and repair](https://github.com/bsv-blockchain/teranode/blob/v0.16.1/docs/topics/conflict-recovery.md#upgrade-and-repair)
before upgrading.

## Upgrading from below v0.15.7 (testnet / teratestnet)

Releases before v0.15.7 dropped bare `OP_RETURN` outputs from the UTXO set at
store time, applying pre-Genesis rules to post-Genesis outputs. Any later block
spending such an output could not resolve the outpoint, and the node stopped
advancing. v0.15.7 fixes the store-time rule, but it does **not** heal a chain
that is already wedged — the bad block is still in the local store.

A node that kept advancing needs none of this. Upgrade and carry on.

If your node stalled before you upgraded, rewind past the bad block on v0.15.9 or later
and let it re-sync with the fix in effect:

```bash
./start.sh                                       # on v0.15.9+, stack up
./rpc.sh getblockcount                           # note the stalled height
./cli.sh setfsmstate --fsmstate IDLE             # rewind refuses unless IDLE
./cli.sh rewindblockchain --target-height <h> --dry-run
./cli.sh rewindblockchain --target-height <h> --verify
./cli.sh setfsmstate --fsmstate CATCHINGBLOCKS   # RUNNING on v0.15.x
```

`<h>` is a few blocks below where the node stalled. `--dry-run` logs every
delete without touching a store — run it first and read the output. The tool
prompts before doing anything destructive; `--assume-yes` skips the prompt.
Rewinding more than 100 blocks needs `--force-deep` (coinbase-maturity risk),
and `--force-not-idle` exists but is a foot-gun: the node must be IDLE so
nothing writes underneath the rewind.

The subcommand ships in v0.15.8 and later, so run it on the upgraded image, not
the old one.

## Switching UTXO store

Quickstart runs either Aerospike or the PostgreSQL UTXO store (utxoset); see
README "UTXO store: Aerospike or PostgreSQL". Switching between them is a
**reseed, not a migration**: neither store can read the other's data, and
nothing converts it. `./setup.sh`, `./start.sh`, `./update.sh` and `./seed.sh`
refuse to run one store against the other's data rather than switch silently,
and leave `.env` as it was.

To switch:

```bash
./stop.sh
./clean.sh                       # deletes this node's data: both UTXO stores and the blockchain DB
./setup.sh --utxo-store utxoset  # or aerospike
./seed.sh                        # fetch and import a snapshot (mainnet, testnet, teratestnet)
./start.sh
```

`./start.sh` alone instead of `./seed.sh && ./start.sh` syncs from scratch,
which takes far longer than a reseed on testnet and mainnet.

What it costs:

- **Mainnet:** about 600 GB of snapshot download (hours, depending on
  bandwidth), then about 3 h of import into Postgres for utxoset. The seeder's
  batching was tuned on Aerospike, so treat the Postgres import time as one
  measured point, not a guarantee.
- **Testnet and teratestnet:** the same steps with much smaller snapshots.
- **Downtime** for the whole reseed: the node is off the network from
  `./stop.sh` until it has caught up again after `./start.sh`.
- **No rollback in place.** `./clean.sh` deletes the old store's data. Going
  back is another reseed. If you need a fallback, back up the Docker volumes
  first (they need room for both stores: about 2 TB on mainnet).

## Why `.env`?

It's git-ignored. Your version pin is a local install decision — it shouldn't create diffs in tracked files on every update or conflict on `git pull`.

## What it doesn't do

- No scheduled auto-updates.
- No cross-version data migration. If a release changes on-disk format, wipe and resync (upstream release notes will say so).
- Doesn't update this repo itself — `git pull` for that.
