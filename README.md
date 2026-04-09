# local-backup

A single-command bash tool that snapshots every database on your local PostgreSQL **and** MySQL/MariaDB servers — one file per database — into timestamped folders, with automatic retention cleanup.

Configuration lives in a `.env` file next to the script. Defaults match [Laravel Herd](https://herd.laravel.com/), so on a Herd machine you can skip the config step entirely and things just work.

Built for developers who run multiple local databases and want a single command to snapshot all of them before a risky migration, a dependency bump, or just on a nightly cron.

## Table of contents

- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Configuration (`.env`)](#configuration-env)
- [Usage](#usage)
- [Where do backups go?](#where-do-backups-go)
- [Output layout](#output-layout)
- [About compression](#about-compression)
- [Retention](#retention)
- [Scheduling with cron](#scheduling-with-cron)
- [Restoring a backup](#restoring-a-backup)
- [Caveats](#caveats)
- [License](#license)

## Features

- **One command, both engines** — `local-backup` dumps Postgres and MySQL in a single run
- **Zero-config on Laravel Herd** — baked-in defaults (`127.0.0.1`, `root`, empty password) match Herd's bundled databases
- **Single `.env` file** for overriding host, port, user, password, backup root, and retention
- **One file per database** — restore a single DB without unpacking a monolithic dump
- **Timestamped folders** — every run creates `YYYY-MM-DD_HHMMSS/` with `postgres/` and `mysql/` subfolders
- **Automatic retention** — old snapshots older than N days are pruned after each successful run (default 14)
- **Sensible flags** — `--pg-only`, `--mysql-only`, `--list` (dry run), `--plain` (plain SQL + gzip for Postgres)
- **Selective runs are safe** — retention only kicks in for engines that actually succeeded
- **System schemas skipped** — `information_schema`, `performance_schema`, `mysql`, `sys`, `template*`, `postgres`
- **PostgreSQL globals captured** — roles and tablespaces dumped via `pg_dumpall --globals-only` (not included in per-DB dumps)
- **Consistent snapshots** — `mysqldump --single-transaction` for InnoDB, `pg_dump -Fc` custom format for Postgres
- **No password on the command line** — MySQL uses a mode-600 temp `--defaults-extra-file`, Postgres uses `PGPASSWORD` scoped to the script's own environment

## Requirements

- `bash` 4+
- PostgreSQL client tools: `psql`, `pg_dump`, `pg_dumpall`
- MySQL client tools: `mysql`, `mysqldump`
- `gzip`

On macOS with Laravel Herd, `psql`, `mysql`, and `mysqldump` are already on your PATH. `pg_dump` and `pg_dumpall` are not shipped by Herd — the script auto-discovers them from Homebrew's `libpq` keg if present. Install it with:

```bash
brew install libpq
```

Otherwise:

```bash
brew install postgresql mysql-client
```

## Installation

```bash
git clone https://github.com/clizaola/local-backup.git ~/Code/local-backup
ln -sf ~/Code/local-backup/local-backup.sh ~/.local/bin/local-backup
```

Make sure `~/.local/bin` is in your `PATH`:

```bash
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
source ~/.zshrc
```

Verify:

```bash
which local-backup
local-backup --help
```

The script resolves its `.env` file by following `BASH_SOURCE[0]` through symlinks, so invoking via the symlink in `~/.local/bin` always picks up the correct `.env` from `~/Code/local-backup/`.

## Configuration (`.env`)

Copy the example and tweak anything you need:

```bash
cd ~/Code/local-backup
cp .env.example .env
```

On a fresh Herd install you can leave it untouched — the defaults already match Herd:

```bash
# Shared
# BACKUP_ROOT="$HOME/backups"     # optional override (default: <repo>/backups)
BACKUP_RETENTION_DAYS=14

# PostgreSQL
PG_HOST=127.0.0.1
PG_PORT=5432
PG_USER=root
PG_PASSWORD=
PG_SKIP_DATABASES=              # optional, see "Skipping databases" below

# MySQL / MariaDB
MYSQL_HOST=127.0.0.1
MYSQL_PORT=3306
MYSQL_USER=root
MYSQL_PASSWORD=
MYSQL_SKIP_DATABASES=           # optional, see "Skipping databases" below
```

`.env` is gitignored, so your credentials never leave the machine.

**Precedence** (highest wins):

1. Inline environment variables, e.g. `PG_PORT=5433 local-backup`
2. `.env` file next to the script
3. Built-in Herd defaults

## Usage

```bash
local-backup                    # dump both Postgres and MySQL
local-backup --pg-only          # dump only Postgres
local-backup --mysql-only       # dump only MySQL
local-backup --list             # show what would be dumped, don't actually dump
local-backup --plain            # use plain SQL + gzip for Postgres (instead of pg_dump -Fc)
local-backup --help             # show help
local-backup /custom/path       # override BACKUP_ROOT for this run
```

One-off overrides via inline env vars:

```bash
PG_PORT=5433 local-backup
MYSQL_PORT=3307 local-backup
BACKUP_RETENTION_DAYS=0 local-backup   # disable retention for this run
```

## Skipping databases

Some databases are too big, too ephemeral, or too test-y to be worth backing up every night. Set `PG_SKIP_DATABASES` and `MYSQL_SKIP_DATABASES` in `.env` (or inline) with a **comma- or space-separated list of bash glob patterns**:

```bash
# Skip one DB
PG_SKIP_DATABASES="greenmedinfo"

# Skip several individual DBs
PG_SKIP_DATABASES="greenmedinfo, findingsatoshi, laravel"

# Skip whole families with glob patterns (*, ?, [...])
PG_SKIP_DATABASES="greenmedinfo, homer_test_*, tlano_*, *_testing"

# Same format for MySQL
MYSQL_SKIP_DATABASES="greenmed_old, greenmed_wc_old, tenant_*"
```

Patterns are bash globs, not regexes:

| Pattern | Matches |
|---|---|
| `homer_test_*` | `homer_test_1`, `homer_test_foo`, `homer_test_019c4a...` |
| `tlano_*` | every `tlano_<anything>` |
| `*_test` | any DB ending in `_test` |
| `tenant_[0-9]*` | `tenant_` followed by a digit and anything |
| `kozmetik` | exactly `kozmetik` (no wildcard = exact match) |

**Verify your patterns** with `--list` before running a real backup — skipped DBs are shown with a `(skipped)` marker:

```bash
local-backup --list
```

Inline overrides work too, which is handy for one-off runs:

```bash
PG_SKIP_DATABASES="homer_test_*, tlano_*" local-backup
```

## Where do backups go?

**Inside the repo, in a gitignored `backups/` folder.** By default, `local-backup` writes to:

```
~/Code/local-backup/backups/YYYY-MM-DD_HHMMSS/
```

Why inside the repo? Because `~/backups/` might already exist on your machine for something else (Time Machine, another tool, an old project), and we don't want to silently mix our dumps in with it. Keeping the `backups/` folder next to the script means it's self-contained, easy to locate, and trivially deletable if you want to start fresh.

The `backups/` folder and common dump extensions (`*.dump`, `*.sql`, `*.sql.gz`) are all in `.gitignore`, so nothing ever gets committed.

To store backups somewhere else:

```bash
# One-off for a single run
local-backup /mnt/nas/snapshots

# Permanent — uncomment BACKUP_ROOT in .env
```

## Output layout

Each run creates a single timestamped folder containing both engines:

```
~/Code/local-backup/backups/
└── 2026-04-09_143022/
    ├── postgres/
    │   ├── _globals.sql        # roles, tablespaces
    │   ├── app_dev.dump        # pg_dump -Fc (compressed)
    │   ├── app_test.dump
    │   └── analytics.dump
    └── mysql/
        ├── app_dev.sql.gz
        ├── app_test.sql.gz
        └── wordpress.sql.gz
```

## About compression

Yes, everything is compressed — but the two engines use different mechanisms, and that's intentional:

### MySQL → `.sql.gz`

`mysqldump` output is piped through `gzip` immediately. Standard, portable, inspectable with `zcat` / `gunzip`.

### PostgreSQL → `.dump` (custom format)

The default is `pg_dump -Fc`, which produces a **custom-format** file (`.dump`). It is already zlib-compressed internally (roughly gzip-equivalent ratio), but it's **not** a `.sql.gz` file — it's a Postgres-specific binary format that you restore with `pg_restore`, not `psql`.

Why prefer it over plain SQL + gzip?

| Feature | `-Fc` (default) | `-Fp \| gzip` (`--plain`) |
|---|---|---|
| Compression | ✅ Built-in zlib | ✅ gzip |
| Parallel restore (`pg_restore -j N`) | ✅ | ❌ |
| Selective restore (one table, skip indexes, etc.) | ✅ | ❌ |
| Restore with `psql` | ❌ | ✅ |
| Human-readable | ❌ | ✅ (after `gunzip`) |

For local dev backups where you might need to restore a huge DB quickly, `-Fc` wins. If you'd rather have uniform `.sql.gz` files for everything, pass `--plain`:

```bash
local-backup --plain            # Postgres dumps become plain .sql.gz too
```

## Retention

By default, snapshot folders older than **14 days** are pruned after each successful run. Change in `.env`:

```bash
BACKUP_RETENTION_DAYS=30
```

Set to `0` to disable pruning entirely. You can also override per-invocation:

```bash
BACKUP_RETENTION_DAYS=60 local-backup
```

**Retention is only applied if at least one engine succeeded.** A failed run leaves old backups intact — you never lose yesterday's good backup because today's run couldn't connect.

## Scheduling with cron

```bash
crontab -e
```

Add:

```
0 2 * * * /Users/clizaola/.local/bin/local-backup >> /tmp/local-backup.log 2>&1
```

On macOS, make sure `cron` has Full Disk Access in **System Settings → Privacy & Security**, or use `launchd` instead.

## Restoring a backup

### PostgreSQL (from `-Fc` dumps — the default)

```bash
# Restore globals first (roles, tablespaces) — as superuser
psql -f ~/Code/local-backup/backups/2026-04-09_020000/postgres/_globals.sql

# Then a single database
createdb mydb
pg_restore -d mydb ~/Code/local-backup/backups/2026-04-09_020000/postgres/mydb.dump

# Parallel restore (much faster on large DBs)
pg_restore -d mydb -j 4 ~/Code/local-backup/backups/2026-04-09_020000/postgres/mydb.dump
```

### PostgreSQL (from `--plain` dumps)

```bash
createdb mydb
gunzip < ~/Code/local-backup/backups/2026-04-09_020000/postgres/mydb.sql.gz | psql mydb
```

### MySQL

```bash
mysql -e "CREATE DATABASE mydb;"
gunzip < ~/Code/local-backup/backups/2026-04-09_020000/mysql/mydb.sql.gz | mysql mydb
```

## Caveats

1. **Local-only by default.** Defaults target `127.0.0.1`. For remote hosts, set `PG_HOST` / `MYSQL_HOST` in `.env`.
2. **No encryption.** Dumps are written compressed but unencrypted. For sensitive data, pipe through `gpg` or store on an encrypted volume.
3. **No incremental backups.** Every run is a full dump. For very large databases, consider WAL archiving (Postgres) or `xtrabackup` (MySQL) instead.
4. **Retention uses folder mtime.** If you `touch` an old snapshot folder, it won't be pruned.
5. **MySQL system schemas skipped** (`information_schema`, `performance_schema`, `mysql`, `sys`). If you need the `mysql` grants table, dump it separately.
6. **First-run failures usually mean credentials.** If you see `No databases found`, check `.env` or verify the DB is actually running (`herd status`, `brew services list`).

## License

MIT — see [LICENSE](LICENSE).
