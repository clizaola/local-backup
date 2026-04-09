# local-backup

## Project Overview
A single bash script that dumps every database from local PostgreSQL AND MySQL/MariaDB into one timestamped snapshot folder, with flags to select engine and format. One command, `local-backup`, replaces the earlier two-script design.

## Repository
- **GitHub:** https://github.com/clizaola/local-backup (placeholder — not yet pushed)
- **Author:** Carlos Lizaola

## File Structure
```
local-backup.sh        # The unified CLI — symlinked to ~/.local/bin/local-backup
.env.example           # Template — committed
.env                   # Real config — GITIGNORED, contains credentials
.gitignore             # Ignores .env, backups/, *.dump, *.sql, *.sql.gz
README.md              # Full documentation
CLAUDE.md              # This file
LICENSE                # MIT
```

## Installation
- Script lives at `~/Code/local-backup/local-backup.sh`
- Symlinked to `~/.local/bin/local-backup` for PATH access
- `~/.local/bin` is already in `$PATH` on this machine
- `.env` resolution follows `BASH_SOURCE[0]` through symlinks, so it always loads from `~/Code/local-backup/.env` regardless of how the command is invoked

## Commands
| Invocation | Behavior |
|---|---|
| `local-backup` | Dump both Postgres and MySQL into `<BACKUP_ROOT>/<stamp>/{postgres,mysql}/` |
| `local-backup --pg-only` / `-p` | Dump only Postgres |
| `local-backup --mysql-only` / `-m` | Dump only MySQL |
| `local-backup --list` / `-l` | Dry run — print DB list per engine, exit without dumping |
| `local-backup --plain` | Use `pg_dump -Fp \| gzip` for Postgres (plain `.sql.gz`) instead of default `-Fc` |
| `local-backup --help` / `-h` | Show help (parsed from header comments via sed) |
| `local-backup /custom/path` | Override `BACKUP_ROOT` for this run only |

`--pg-only` and `--mysql-only` are mutually exclusive and the script rejects the combo with exit 2.

## Configuration (`.env`)
Precedence (highest wins):
1. Inline env vars set by caller
2. `~/Code/local-backup/.env` (if present)
3. Built-in Laravel Herd defaults

Implementation: the script snapshots preset vars into `_preserved`, sources `.env` with `set -a`, then restores preserved vars on top. This makes `.env` override defaults while still allowing inline overrides like `PG_PORT=5433 local-backup`.

### Baked-in Herd defaults
- **Shared:** `BACKUP_ROOT=$SCRIPT_DIR/backups`, `BACKUP_RETENTION_DAYS=14`
- **Postgres:** `127.0.0.1:5432`, user `root`, password empty
- **MySQL:** `127.0.0.1:3306`, user `root`, password empty

These match Laravel Herd's bundled Postgres and MySQL out of the box.

### Config variables
| Variable | Purpose |
|---|---|
| `BACKUP_ROOT` | Where timestamped snapshot folders go |
| `BACKUP_RETENTION_DAYS` | Prune snapshots older than N days after each successful run (0 = disable) |
| `PG_HOST` / `PG_PORT` / `PG_USER` / `PG_PASSWORD` | PostgreSQL connection |
| `PG_SKIP_DATABASES` | Comma/space list of bash glob patterns — matching DBs are skipped |
| `MYSQL_HOST` / `MYSQL_PORT` / `MYSQL_USER` / `MYSQL_PASSWORD` | MySQL connection |
| `MYSQL_SKIP_DATABASES` | Comma/space list of bash glob patterns — matching DBs are skipped |

### Skip pattern implementation
`is_skipped()` normalizes the pattern list by translating commas to spaces, then iterates the words and tests each with `[[ "$db" == $pattern ]]` (unquoted RHS = bash glob matching, supports `*`, `?`, `[...]`). Empty list → never skips. Used in both the `--list` display (marks skipped DBs with `(skipped)`) and the actual dump loops (increments a `skipped` counter shown in the per-engine summary).

## Output layout
Single top-level timestamp per run, engines nested underneath:
```
<BACKUP_ROOT>/
└── 2026-04-09_143022/
    ├── postgres/
    │   ├── _globals.sql     (pg_dumpall --globals-only)
    │   └── <db>.dump        (pg_dump -Fc, or <db>.sql.gz with --plain)
    └── mysql/
        └── <db>.sql.gz      (mysqldump | gzip)
```

## Compression rationale
- **MySQL** → `.sql.gz`. `mysqldump` piped through `gzip`. Standard, inspectable with `zcat`.
- **PostgreSQL** → `.dump` (`pg_dump -Fc`). The custom format is **already zlib-compressed internally** at roughly gzip-equivalent ratio. It's NOT a `.sql.gz` file — it's a Postgres-specific binary format that only `pg_restore` reads. The benefit over plain SQL + gzip: parallel restore (`pg_restore -j N`), selective restore (one table, skip indexes, etc.). For local dev backups this wins. Users who want uniformity can pass `--plain` to get `.sql.gz` for Postgres too.

## Backup location rationale
Backups default to `<repo>/backups`, NOT `~/backups/`, because `~/backups/` might already exist on the user's machine for something unrelated. Keeping backups inside the repo:
- Avoids collisions with pre-existing `~/backups/` folders
- Makes the backups easy to locate (always next to the script)
- Makes cleanup trivial (`rm -rf ~/Code/local-backup/backups`)
- Is safe because `.gitignore` excludes `backups/`, `*.dump`, `*.sql`, `*.sql.gz`

`$SCRIPT_DIR` is resolved by following `BASH_SOURCE[0]` through symlinks, so even when invoked via `~/.local/bin/local-backup`, it correctly points to `~/Code/local-backup/`.

## Credential handling
- **Postgres:** exports `PGHOST`/`PGPORT`/`PGUSER`/`PGPASSWORD` in the script's own process only. `PGPASSWORD` is acceptable for local dev.
- **MySQL:** writes a mode-600 temp file via `mktemp -t local-backup-mysql.XXXXXX` with a `[client]` section, passed as `--defaults-extra-file=<tmpfile>` to both `mysql` and `mysqldump`. `trap '... EXIT'` cleans it up. This avoids the `[Warning] Using a password on the command line...` message and any `ps` leak.

## pg_dump auto-discovery
Laravel Herd ships `psql` but NOT `pg_dump` / `pg_dumpall`. Homebrew's `libpq` provides them but is keg-only, so they're not on the PATH by default. The script probes a list of known libpq / postgresql@NN keg locations and prepends the first one that contains `pg_dump` to PATH. If none work, exits with a `brew install libpq` hint.

## Retention semantics
- Runs `find <BACKUP_ROOT> -mindepth 1 -maxdepth 1 -type d -mtime +N -exec rm -rf {} +`
- **Only runs if at least one engine succeeded** — a fully failed run leaves old backups intact
- Skipped if `BACKUP_RETENTION_DAYS <= 0`
- Skipped if `BACKUP_ROOT` doesn't exist yet (first run)

## Exit codes
- `0` — all requested engines dumped successfully
- `1` — one or more requested engines failed
- `2` — invalid flags / mutually exclusive flags / unexpected extra argument

## Postgres listing-DB gotcha
With `PG_USER=root`, `psql` tries to connect to a default database named after the user (`root`), which doesn't exist. The script explicitly passes `-d postgres` on the listing query (`psql -d postgres -At -c "SELECT datname ..."`) to use the `postgres` maintenance DB for the metadata lookup. `pg_dump <dbname>` then connects directly to each target DB.

## Development Notes
- Keep it as a single bash script — no shared lib, no build step
- The `show_help` function parses header comments via `sed -n '2,29p' ... | sed 's/^# \{0,1\}//'`. If the header comment block grows or shrinks, update the line range.
- `section()` is used for `== Name ==` headers instead of `head()` (which would shadow the `head` command)
- Test on macOS after any changes — primary target platform
