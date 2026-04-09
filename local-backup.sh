#!/usr/bin/env bash
#
# local-backup — Dump every database from local PostgreSQL and/or MySQL into
#                timestamped snapshots, one file per database.
#
# Usage:
#   local-backup                    Dump both Postgres and MySQL
#   local-backup --pg-only          Dump only Postgres
#   local-backup --mysql-only       Dump only MySQL
#   local-backup --list             Show what would be dumped, don't actually dump
#   local-backup --plain            Use plain SQL + gzip for Postgres (instead of pg_dump -Fc)
#   local-backup --help             Show help
#   local-backup /custom/path       Override BACKUP_ROOT for this run
#
# Configuration (precedence, highest first):
#   1. Inline env vars (e.g. PG_PORT=5433 local-backup)
#   2. ~/Code/local-backup/.env
#   3. Baked-in Laravel Herd defaults
#
# Output layout:
#   <BACKUP_ROOT>/YYYY-MM-DD_HHMMSS/
#     postgres/
#       _globals.sql                Roles and tablespaces (pg_dumpall --globals-only)
#       <dbname>.dump               pg_dump -Fc (default — already compressed, supports pg_restore -j)
#       <dbname>.sql.gz             pg_dump -Fp | gzip (only with --plain)
#     mysql/
#       <dbname>.sql.gz             mysqldump | gzip

set -euo pipefail

# ============================================================
# Resolve script dir (follow symlinks so .env loads from the real repo)
# ============================================================
SCRIPT_SRC="${BASH_SOURCE[0]}"
while [[ -L "$SCRIPT_SRC" ]]; do
  SCRIPT_DIR="$(cd -P "$(dirname "$SCRIPT_SRC")" && pwd)"
  SCRIPT_SRC="$(readlink "$SCRIPT_SRC")"
  [[ "$SCRIPT_SRC" != /* ]] && SCRIPT_SRC="$SCRIPT_DIR/$SCRIPT_SRC"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SCRIPT_SRC")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"

# ============================================================
# Flag parsing
# ============================================================
PG_ONLY=0
MYSQL_ONLY=0
LIST_ONLY=0
PG_PLAIN=0
CLI_BACKUP_ROOT=""

show_help() {
  sed -n '2,29p' "$SCRIPT_SRC" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--pg-only)    PG_ONLY=1; shift ;;
    -m|--mysql-only) MYSQL_ONLY=1; shift ;;
    -l|--list)       LIST_ONLY=1; shift ;;
    --plain)         PG_PLAIN=1; shift ;;
    -h|--help)       show_help; exit 0 ;;
    --) shift; break ;;
    -*) echo "Unknown flag: $1" >&2; echo "Run 'local-backup --help' for usage." >&2; exit 2 ;;
    *)
      if [[ -n "$CLI_BACKUP_ROOT" ]]; then
        echo "Unexpected extra argument: $1" >&2
        exit 2
      fi
      CLI_BACKUP_ROOT="$1"; shift
      ;;
  esac
done

if [[ $PG_ONLY -eq 1 && $MYSQL_ONLY -eq 1 ]]; then
  echo "!! --pg-only and --mysql-only are mutually exclusive." >&2
  exit 2
fi

# ============================================================
# Config loading: caller env wins → .env wins → Herd defaults
# ============================================================
_CONFIG_VARS=(
  BACKUP_ROOT BACKUP_RETENTION_DAYS
  PG_HOST PG_PORT PG_USER PG_PASSWORD PG_SKIP_DATABASES
  MYSQL_HOST MYSQL_PORT MYSQL_USER MYSQL_PASSWORD MYSQL_SKIP_DATABASES
)
_preserved=()
for _v in "${_CONFIG_VARS[@]}"; do
  if [[ -n "${!_v+x}" ]]; then
    _preserved+=("$_v=${!_v}")
  fi
done

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

if [[ ${#_preserved[@]} -gt 0 ]]; then
  for _kv in "${_preserved[@]}"; do
    export "$_kv"
  done
fi

# Baked-in Herd defaults
: "${BACKUP_ROOT:=$SCRIPT_DIR/backups}"
: "${BACKUP_RETENTION_DAYS:=14}"
: "${PG_HOST:=127.0.0.1}"
: "${PG_PORT:=5432}"
: "${PG_USER:=root}"
: "${PG_PASSWORD:=}"
: "${MYSQL_HOST:=127.0.0.1}"
: "${MYSQL_PORT:=3306}"
: "${MYSQL_USER:=root}"
: "${MYSQL_PASSWORD:=}"
: "${PG_SKIP_DATABASES:=}"
: "${MYSQL_SKIP_DATABASES:=}"

# CLI positional arg overrides BACKUP_ROOT
if [[ -n "$CLI_BACKUP_ROOT" ]]; then
  BACKUP_ROOT="$CLI_BACKUP_ROOT"
fi

# ============================================================
# Helpers
# ============================================================
log()  { printf '%s\n' "$*"; }
step() { printf '   - %s\n' "$*"; }
section() { printf '\n== %s ==\n' "$*"; }

# is_skipped <db_name> <pattern_list>
# Returns 0 (match — skip) if db_name matches any glob pattern in the list.
# Pattern list can be comma- or whitespace-separated. Each entry is a bash
# glob (supports *, ?, [...]). Empty list → never skips.
is_skipped() {
  local db="$1"
  local patterns="${2:-}"
  [[ -z "$patterns" ]] && return 1
  local normalized
  normalized="$(printf '%s' "$patterns" | tr ',' ' ')"
  local pattern
  # shellcheck disable=SC2086
  for pattern in $normalized; do
    [[ -z "$pattern" ]] && continue
    # shellcheck disable=SC2053
    if [[ "$db" == $pattern ]]; then
      return 0
    fi
  done
  return 1
}

# Locate pg_dump / pg_dumpall.
# Herd ships `psql` but not `pg_dump`; libpq from Homebrew provides them but is keg-only.
ensure_pg_binaries() {
  if command -v pg_dump >/dev/null 2>&1; then
    return
  fi
  for _candidate in \
    /opt/homebrew/opt/libpq/bin \
    /usr/local/opt/libpq/bin \
    /opt/homebrew/opt/postgresql@17/bin \
    /opt/homebrew/opt/postgresql@16/bin \
    /opt/homebrew/opt/postgresql@15/bin \
    /opt/homebrew/opt/postgresql@14/bin \
    /opt/homebrew/bin \
    /usr/local/bin
  do
    if [[ -x "$_candidate/pg_dump" ]]; then
      export PATH="$_candidate:$PATH"
      return
    fi
  done
  echo "!! pg_dump not found. Install libpq:  brew install libpq" >&2
  echo "   Or add your PostgreSQL client tools directory to PATH." >&2
  exit 1
}

# ============================================================
# PostgreSQL
# ============================================================
pg_list_databases() {
  psql -d postgres -At -c \
    "SELECT datname FROM pg_database
     WHERE datistemplate = false AND datname <> 'postgres'
     ORDER BY datname;"
}

pg_dump_all() {
  ensure_pg_binaries

  export PGHOST="$PG_HOST"
  export PGPORT="$PG_PORT"
  export PGUSER="$PG_USER"
  [[ -n "$PG_PASSWORD" ]] && export PGPASSWORD="$PG_PASSWORD"

  section "PostgreSQL"
  log "   host:   $PG_HOST:$PG_PORT (user: $PG_USER)"

  local dbs
  dbs="$(pg_list_databases)"
  if [[ -z "$dbs" ]]; then
    echo "!! No Postgres databases found. Check credentials in $ENV_FILE." >&2
    return 1
  fi

  if [[ -n "$PG_SKIP_DATABASES" ]]; then
    log "   skip:   $PG_SKIP_DATABASES"
  fi

  if [[ $LIST_ONLY -eq 1 ]]; then
    log "   would dump:"
    while IFS= read -r db; do
      [[ -z "$db" ]] && continue
      if is_skipped "$db" "$PG_SKIP_DATABASES"; then
        log "     • $db  (skipped)"
      else
        log "     • $db"
      fi
    done <<< "$dbs"
    log "     • _globals.sql (roles + tablespaces)"
    return 0
  fi

  local pg_out="$SNAPSHOT_DIR/postgres"
  mkdir -p "$pg_out"
  log "   output: $pg_out"

  local count=0 skipped=0
  while IFS= read -r db; do
    [[ -z "$db" ]] && continue
    if is_skipped "$db" "$PG_SKIP_DATABASES"; then
      step "skipping $db"
      skipped=$((skipped + 1))
      continue
    fi
    if [[ $PG_PLAIN -eq 1 ]]; then
      step "dumping $db (plain + gzip)"
      pg_dump -Fp "$db" | gzip > "$pg_out/${db}.sql.gz"
    else
      step "dumping $db"
      pg_dump -Fc -f "$pg_out/${db}.dump" "$db"
    fi
    count=$((count + 1))
  done <<< "$dbs"

  step "dumping globals (roles/tablespaces)"
  pg_dumpall --globals-only -f "$pg_out/_globals.sql"

  if [[ $skipped -gt 0 ]]; then
    log "   done: $count database(s) dumped, $skipped skipped, + globals"
  else
    log "   done: $count database(s) + globals"
  fi
}

# ============================================================
# MySQL / MariaDB
# ============================================================
mysql_prepare_cnf() {
  # Write a mode-600 temp defaults-extra-file so no password ever touches the CLI.
  MYSQL_CNF="$(mktemp -t local-backup-mysql.XXXXXX)"
  chmod 600 "$MYSQL_CNF"
  # shellcheck disable=SC2064
  trap "rm -f '$MYSQL_CNF'" EXIT
  {
    echo "[client]"
    echo "host=$MYSQL_HOST"
    echo "port=$MYSQL_PORT"
    echo "user=$MYSQL_USER"
    if [[ -n "$MYSQL_PASSWORD" ]]; then
      echo "password=$MYSQL_PASSWORD"
    fi
  } > "$MYSQL_CNF"
}

mysql_list_databases() {
  local skip_re='^(information_schema|performance_schema|mysql|sys)$'
  mysql --defaults-extra-file="$MYSQL_CNF" -N -B -e 'SHOW DATABASES;' \
    | grep -Ev "$skip_re" || true
}

mysql_dump_all() {
  mysql_prepare_cnf

  section "MySQL / MariaDB"
  log "   host:   $MYSQL_HOST:$MYSQL_PORT (user: $MYSQL_USER)"

  local dbs
  dbs="$(mysql_list_databases)"
  if [[ -z "$dbs" ]]; then
    echo "!! No MySQL databases found. Check credentials in $ENV_FILE." >&2
    return 1
  fi

  if [[ -n "$MYSQL_SKIP_DATABASES" ]]; then
    log "   skip:   $MYSQL_SKIP_DATABASES"
  fi

  if [[ $LIST_ONLY -eq 1 ]]; then
    log "   would dump:"
    while IFS= read -r db; do
      [[ -z "$db" ]] && continue
      if is_skipped "$db" "$MYSQL_SKIP_DATABASES"; then
        log "     • $db  (skipped)"
      else
        log "     • $db"
      fi
    done <<< "$dbs"
    return 0
  fi

  local my_out="$SNAPSHOT_DIR/mysql"
  mkdir -p "$my_out"
  log "   output: $my_out"

  local count=0 skipped=0
  while IFS= read -r db; do
    [[ -z "$db" ]] && continue
    if is_skipped "$db" "$MYSQL_SKIP_DATABASES"; then
      step "skipping $db"
      skipped=$((skipped + 1))
      continue
    fi
    step "dumping $db"
    mysqldump --defaults-extra-file="$MYSQL_CNF" \
      --single-transaction \
      --quick \
      --routines \
      --triggers \
      --events \
      --set-gtid-purged=OFF \
      "$db" | gzip > "$my_out/${db}.sql.gz"
    count=$((count + 1))
  done <<< "$dbs"

  if [[ $skipped -gt 0 ]]; then
    log "   done: $count database(s) dumped, $skipped skipped"
  else
    log "   done: $count database(s)"
  fi
}

# ============================================================
# Retention
# ============================================================
prune_old_snapshots() {
  if [[ "$BACKUP_RETENTION_DAYS" -le 0 ]]; then
    return
  fi
  if [[ ! -d "$BACKUP_ROOT" ]]; then
    return
  fi
  find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -mtime "+$BACKUP_RETENTION_DAYS" \
    -exec rm -rf {} + 2>/dev/null || true
}

# ============================================================
# Main
# ============================================================
STAMP="$(date +%Y-%m-%d_%H%M%S)"
SNAPSHOT_DIR="$BACKUP_ROOT/$STAMP"

if [[ $LIST_ONLY -eq 0 ]]; then
  mkdir -p "$SNAPSHOT_DIR"
  log ">> local-backup — snapshot: $SNAPSHOT_DIR"
else
  log ">> local-backup — DRY RUN (--list)"
fi

DO_PG=1
DO_MYSQL=1
[[ $PG_ONLY -eq 1 ]]    && DO_MYSQL=0
[[ $MYSQL_ONLY -eq 1 ]] && DO_PG=0

PG_STATUS=skipped
MY_STATUS=skipped

if [[ $DO_PG -eq 1 ]]; then
  if pg_dump_all; then
    PG_STATUS=ok
  else
    PG_STATUS=failed
  fi
fi

if [[ $DO_MYSQL -eq 1 ]]; then
  if mysql_dump_all; then
    MY_STATUS=ok
  else
    MY_STATUS=failed
  fi
fi

if [[ $LIST_ONLY -eq 1 ]]; then
  exit 0
fi

# If the snapshot folder is empty (both engines failed or skipped), clean it up.
if [[ -z "$(ls -A "$SNAPSHOT_DIR" 2>/dev/null)" ]]; then
  rmdir "$SNAPSHOT_DIR" 2>/dev/null || true
fi

# Retention runs only if at least one engine succeeded — avoid pruning old
# backups when the current run didn't actually produce anything.
if [[ "$PG_STATUS" == ok || "$MY_STATUS" == ok ]]; then
  prune_old_snapshots
fi

section "Summary"
log "   postgres: $PG_STATUS"
log "   mysql:    $MY_STATUS"
log "   snapshot: $SNAPSHOT_DIR"

# Exit non-zero if anything we were asked to do failed
if [[ "$PG_STATUS" == failed || "$MY_STATUS" == failed ]]; then
  exit 1
fi
