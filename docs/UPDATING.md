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

`update.sh` itself never touches Docker — it only bumps `.env`. This keeps the version pin and the rollout as separate steps; you can `--check` or pin a tag without touching the running stack.

## Admin API key

Newer Teranode releases refuse to start Blockchain without
`grpc_admin_api_key`, and every other service needs the same value to call it.
`./start.sh` generates one into `.env` when it is missing or blank, so an older
`.env` needs no manual step: run `./update.sh` then `./start.sh` as usual. It
never replaces a value you already set. If you rotate the key, run `./start.sh`
so every service restarts with the new value; a service left on the old key
fails its readiness check.

## Upgrading Aerospike to 8.1.2.0-5

Quickstart now runs `ghcr.io/bsv-blockchain/aerospike-server:8.1.2.0-5`. What
changes:

- **Clean stop.** `./stop.sh` (or `docker compose stop -t 300 aerospike`) saves
  Aerospike's index. The next start loads it instead of reading the whole data
  file, so it is faster.
- **Crash.** A start after an unclean stop (OOM kill, power loss, a host
  reboot without `./stop.sh`, a stop that runs past the 300 s grace period)
  has to read the data file, and needs a digest list to do it. Aerospike keeps
  its own list, `live-digest-refresh-file` in `config/aerospike.conf`,
  rewritten every 10 minutes and at every clean stop, on the `aerospike-data`
  volume. Without it, that start refuses. Keep the line set.
- **The first start on data an older image wrote** refuses unless it has a
  digest list exported on the old image. That is the one-time step below.
  `./start.sh` and `./seed.sh` check for it and refuse to start Aerospike
  until it is done.
- **No rollback.** There is no supported way back to 8.1.2.0-1 on the same
  data. Going back means `./clean.sh --data-only` and a reseed or a full sync.

A new install, or one you are about to wipe anyway, needs none of this:
`./clean.sh --data-only`, then `./seed.sh` or a full sync.

### The upgrade

The export tool is not in the Aerospike image. <!-- TODO(export tool): where operators get it, and its exact command line. -->

1. **Leave Aerospike running on the old image.** Don't run `./stop.sh`: it
   stops Aerospike too. If Aerospike isn't running (after `./stop.sh` or a
   reboot), start it on the old image first. If you have already pulled this
   change, undo two lines for now, by hand so your own edits stay: set the
   aerospike `image:` in `compose/docker-services.yml` back to
   `ghcr.io/bsv-blockchain/aerospike-server:8.1.2.0-1`, and comment out
   `live-digest-refresh-file` in `config/aerospike.conf` (the old image doesn't
   know it). Then:

   ```bash
   docker compose up -d aerospike
   ```

2. **Stop every Teranode service**, leaving Aerospike up. Keep them stopped
   until step 6.

   ```bash
   COMPOSE_PROFILES=seeding,p2p,legacy,blockpersister docker compose stop -t 300 \
       blockchain asset rpc subtreevalidation blockvalidation blockassembly \
       propagation pruner peer legacy blockpersister seeder
   ```

3. **Wait at least 7 minutes**: 300 s for Teranode's short-lived lock records
   to expire, then one Aerospike expiry pass (`nsup-period 120`).

4. **Export the digest list on the old image** and copy it onto the
   `aerospike-data` volume with mode 600 (Aerospike refuses a list that group
   or others can write). The export refuses if anything writes to the
   namespace while it runs.

   ```bash
   # TODO(export tool): the packaged tool's command. It reads namespace
   # utxo-store from Aerospike at 127.0.0.1:3000 and writes utxo-store.digests.
   chmod 600 utxo-store.digests
   docker cp utxo-store.digests aerospike:/opt/aerospike/data/utxo-store.digests
   ```

5. **Stop Aerospike cleanly**, and check that it finished:

   ```bash
   docker compose stop -t 300 aerospike
   docker logs aerospike 2>&1 | grep 'finished clean shutdown'
   ```

6. **Move to 8.1.2.0-5 and start.** `git pull` if you haven't, or undo the
   two edits from step 1 (image back to `8.1.2.0-5`, `live-digest-refresh-file`
   uncommented). Uncomment this line in the `storage-engine device` block of
   `config/aerospike.conf`:

   ```
   live-digest-file /opt/aerospike/data/utxo-store.digests
   ```

   Then `./start.sh`, and check Aerospike's log:

   ```bash
   docker logs aerospike 2>&1 | grep 'live digest list'
   ```

   Expect `every listed digest found` and a `scan skipped ... copies` line.

Keep `live-digest-file` set after the upgrade. `./clean.sh` comments it out
again when it wipes the data, since the export goes with the volume.

### After the upgrade

- Run `./stop.sh` before rebooting the host, as before. A reboot that cuts
  Aerospike's shutdown short makes the next start a crash start.
- If Aerospike exits with `must scan the devices but has no live digest list`,
  `restart: unless-stopped` restarts it in a loop. The start had no usable
  list: check that `live-digest-refresh-file` is still set and that
  `/opt/aerospike/data` is still the `aerospike-data` volume. Don't remove
  `utxo-store.own-digests` or its `.bound` file by hand.
- Raw devices (`device` lines in `config/aerospike.conf`): `./start.sh` can't
  see whether they hold data, so it refuses until Aerospike's own list is on
  the `aerospike-data` volume. On fresh devices, start Aerospike once with
  `docker compose up -d aerospike`; it writes the list right after it starts.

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

## Why `.env`?

It's git-ignored. Your version pin is a local install decision — it shouldn't create diffs in tracked files on every update or conflict on `git pull`.

## What it doesn't do

- No scheduled auto-updates.
- No cross-version data migration. If a release changes on-disk format, wipe and resync (upstream release notes will say so).
- Doesn't update this repo itself — `git pull` for that.
