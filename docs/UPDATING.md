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

## Postgres role privileges

Teranode's `teranode` Postgres role owns its database and needs no superuser
rights. New installs create it `NOSUPERUSER`; installs set up before that keep
a superuser role, because the `postgres` image runs `init.sql` only on an empty
data volume. `./update.sh`, `./start.sh` and `git pull` do not change it.
Remediate once, as the `postgres` superuser (Teranode can stay running):

```bash
docker exec -i postgres psql -U postgres -c 'ALTER ROLE teranode NOSUPERUSER;'
docker exec -i postgres psql -U postgres -tAc \
  "SELECT rolname, rolsuper FROM pg_roles WHERE rolname = 'teranode';"   # expect teranode|f
```

## Alert rules (maintainers)

`config/blockassembly.rules.yml` and `config/blockassembly.rules_test.yml` are
byte-identical copies of `deploy/docker/base/` in bsv-blockchain/teranode. When
bumping the default `TERANODE_VERSION` in `.env.example`, check them against the
new tag:

```bash
tag=v0.16.0
for f in blockassembly.rules.yml blockassembly.rules_test.yml; do
  curl -fsSL "https://raw.githubusercontent.com/bsv-blockchain/teranode/$tag/deploy/docker/base/$f" \
    | cmp - "config/$f" && echo "$f: in sync"
done
```

On a difference, copy teranode's files over ours unchanged, then run the rule
unit tests (the test file's own header gives teranode's paths):

```bash
docker run --rm --entrypoint promtool -v "$PWD/config:/w:ro" -w /w \
  prom/prometheus:v2.44.0 test rules blockassembly.rules_test.yml
```

## Why `.env`?

It's git-ignored. Your version pin is a local install decision — it shouldn't create diffs in tracked files on every update or conflict on `git pull`.

## What it doesn't do

- No scheduled auto-updates.
- No cross-version data migration. If a release changes on-disk format, wipe and resync (upstream release notes will say so).
- Doesn't update this repo itself — `git pull` for that.
