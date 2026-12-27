#!/usr/bin/env bash
# =============================================================================
# backup.sh — Generic encrypted backup for any Docker Compose stack
#
# Auto-discovers: named volumes, bind mounts, databases (by image).
# Pre-hooks: pg_dumpall, mysqldump, valkey/redis BGSAVE, mongodump.
# Encryption + dedup via restic.
#
# Usage:
#   backup.sh backup [--stack-dir /path]   Full backup
#   backup.sh init                         Initialize restic repository
#   backup.sh list                         List snapshots
#   backup.sh snapshots                    Alias for list
#   backup.sh restore [snapshot-id]        Restore (delegates to restore.sh)
#   backup.sh check                        Verify repository integrity
#   backup.sh prune                        Remove old snapshots per retention
#   backup.sh discover                     Dry-run: show what would be backed up
#
# Environment:
#   STACK_DIR             Docker Compose stack directory (default: pwd)
#   RESTIC_REPOSITORY     restic repo path (local, sftp:, s3:, rest:)
#   RESTIC_PASSWORD       restic encryption password
#   RESTIC_PASSWORD_FILE  Alternative: file containing the password
#   BACKUP_STOP_STACK     Stop stack during backup (default: true)
#   BACKUP_KEEP_DAILY     Retention: daily snapshots to keep (default: 7)
#   BACKUP_KEEP_WEEKLY    Retention: weekly snapshots to keep (default: 4)
#   BACKUP_KEEP_MONTHLY   Retention: monthly snapshots to keep (default: 3)
#   BACKUP_EXCLUDE_VOLUMES  Space-separated volume names to skip
#   BACKUP_EXCLUDE_MOUNTS  Space-separated bind-mount paths to skip (e.g. "/ /proc /sys")
#   SYSTEM_PATHS          Space-separated absolute paths backed up in addition to the
#                         stack (e.g. "/etc /root" — for host-level state outside Docker)
#   SYSTEM_PATHS_EXCLUDE  Space-separated restic --exclude patterns applied to SYSTEM_PATHS
#   BACKUP_PRE_HOOK       Command to run before backup starts (optional)
#   BACKUP_POST_HOOK      Command to run after successful backup (optional)
#   BACKUP_FAIL_HOOK      Command to run after failed backup (optional)
#   BACKUP_HEALTHCHECK_URL  URL to ping after backup (Healthchecks.io, Uptime Kuma, etc.)
#
# Hook variables (expanded in BACKUP_POST_HOOK / BACKUP_FAIL_HOOK):
#   $BACKUP_DURATION      Backup duration in seconds
#   $BACKUP_SIZE          Restic repo size (human-readable)
#   $BACKUP_SNAPSHOT      Snapshot ID
#   $BACKUP_HOSTNAME      Server hostname
#   $BACKUP_STACK         Stack directory basename
#   $BACKUP_TIMESTAMP     ISO 8601 UTC timestamp
#   $BACKUP_ERROR         Error message (BACKUP_FAIL_HOOK only)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
readonly SCRIPT_DIR

# Tool version — derived from git tag at runtime. Drives only the help banner.
# Falls back to "dev" for non-git checkouts (e.g. extracted tarball).
KEDGE_VERSION="$(git -C "$SCRIPT_DIR" describe --tags --always --dirty 2>/dev/null || echo dev)"
readonly KEDGE_VERSION

# Backup format version — schema of meta.json and snapshot layout.
# Bump only when the on-disk format changes in a way that an older restore.sh
# could not handle (new mandatory fields, renamed keys, etc.). Tool fixes that
# don't touch the meta.json schema must NOT bump this.
readonly BACKUP_FORMAT_VERSION="1.0.0"

# ---------------------------------------------------------------------------
# Config (overridable via env)
# ---------------------------------------------------------------------------

STACK_DIR="${STACK_DIR:-$(pwd)}"
RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-}"
RESTIC_PASSWORD="${RESTIC_PASSWORD:-}"
BACKUP_STOP_STACK="${BACKUP_STOP_STACK:-true}"
BACKUP_KEEP_DAILY="${BACKUP_KEEP_DAILY:-7}"
BACKUP_KEEP_WEEKLY="${BACKUP_KEEP_WEEKLY:-4}"
BACKUP_KEEP_MONTHLY="${BACKUP_KEEP_MONTHLY:-3}"
BACKUP_EXCLUDE_VOLUMES="${BACKUP_EXCLUDE_VOLUMES:-}"
BACKUP_EXCLUDE_MOUNTS="${BACKUP_EXCLUDE_MOUNTS:-}"
SYSTEM_PATHS="${SYSTEM_PATHS:-}"
SYSTEM_PATHS_EXCLUDE="${SYSTEM_PATHS_EXCLUDE:-}"
BACKUP_PRE_HOOK="${BACKUP_PRE_HOOK:-}"
BACKUP_POST_HOOK="${BACKUP_POST_HOOK:-}"
BACKUP_FAIL_HOOK="${BACKUP_FAIL_HOOK:-}"
BACKUP_HEALTHCHECK_URL="${BACKUP_HEALTHCHECK_URL:-}"

# Internal
STAGING_DIR=""
STACK_WAS_RUNNING=false
STACK_RUNNING_SERVICES=""  # services running before stop_stack (space-separated)
COMPOSE_CMD=""
# Hook context (populated during backup, exported for hooks)
BACKUP_DURATION=""
BACKUP_SIZE=""
BACKUP_SNAPSHOT=""
BACKUP_HOSTNAME=""
BACKUP_STACK=""
BACKUP_TIMESTAMP=""
BACKUP_ERROR=""

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

_log()  { echo "[$(date '+%H:%M:%S')] $1  $2"; }
info()  { _log "==>" "$*"; }
ok()    { _log " ok" "$*"; }
warn()  { _log "wrn" "$*"; }
err()   { _log "ERR" "$*" >&2; }
die()   { err "$1"; exit 1; }

# ---------------------------------------------------------------------------
# Hooks
# ---------------------------------------------------------------------------

run_hook() {
    local hook_cmd="$1"
    local hook_name="$2"

    if [[ -z "$hook_cmd" ]]; then
        return 0
    fi

    info "Running $hook_name..."
    # Export context variables so the hook command can use them
    export BACKUP_DURATION BACKUP_SIZE BACKUP_SNAPSHOT BACKUP_HOSTNAME
    export BACKUP_STACK BACKUP_TIMESTAMP BACKUP_ERROR

    # Run hook via eval so variables in the command string get expanded
    if eval "$hook_cmd"; then
        ok "$hook_name completed"
    else
        warn "$hook_name failed (exit $?) — continuing"
    fi
}

# Ping a healthcheck URL with status + context in the body
ping_healthcheck() {
    local status="$1"  # "ok" or "fail"

    if [[ -z "$BACKUP_HEALTHCHECK_URL" ]]; then
        return 0
    fi

    local url="$BACKUP_HEALTHCHECK_URL"
    if [[ "$status" == "fail" ]]; then
        url="${url%/}/fail"
    fi

    local body
    body="host=$BACKUP_HOSTNAME stack=$BACKUP_STACK snapshot=$BACKUP_SNAPSHOT duration=${BACKUP_DURATION}s size=$BACKUP_SIZE"
    if [[ "$status" == "fail" && -n "$BACKUP_ERROR" ]]; then
        body="error: $BACKUP_ERROR | $body"
    fi

    # Silent, non-blocking, 10s timeout
    curl -sf --max-time 10 -X POST --data-raw "$body" "$url" >/dev/null 2>&1 || true
    ok "Healthcheck ping: $status"
}

# ---------------------------------------------------------------------------
# Prerequisites
# ---------------------------------------------------------------------------

check_prereqs() {
    local missing=()
    for cmd in docker jq restic; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        die "Missing required tools: ${missing[*]}"
    fi

    # Detect compose command
    if docker compose version >/dev/null 2>&1; then
        COMPOSE_CMD="docker compose"
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE_CMD="docker-compose"
    else
        die "Neither 'docker compose' nor 'docker-compose' found"
    fi

    # Find compose file
    local found=false
    for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml; do
        if [[ -f "$STACK_DIR/$f" ]]; then
            found=true
            break
        fi
    done
    $found || die "No docker-compose file found in $STACK_DIR"

    # Pass .env explicitly — auto-detection is unreliable via cron (#5, #6)
    if [[ -f "$STACK_DIR/.env" ]]; then
        COMPOSE_CMD="$COMPOSE_CMD --env-file $STACK_DIR/.env"
    fi

    # Restic config
    if [[ -z "$RESTIC_REPOSITORY" ]]; then
        die "RESTIC_REPOSITORY not set"
    fi
    if [[ -z "$RESTIC_PASSWORD" && -z "${RESTIC_PASSWORD_FILE:-}" ]]; then
        die "RESTIC_PASSWORD or RESTIC_PASSWORD_FILE not set"
    fi

    export RESTIC_REPOSITORY RESTIC_PASSWORD
    if [[ -n "${RESTIC_PASSWORD_FILE:-}" ]]; then
        export RESTIC_PASSWORD_FILE
    fi
}

# ---------------------------------------------------------------------------
# Auto-discovery
# ---------------------------------------------------------------------------

# Get full compose config as JSON
compose_config() {
    cd "$STACK_DIR"
    $COMPOSE_CMD config --format json 2>/dev/null
}

# Discover named volumes from compose config
discover_volumes() {
    local config="$1"
    echo "$config" | jq -r '
        .volumes // {} | keys[]
    ' 2>/dev/null || true
}

# Discover bind mounts from compose config (absolute paths only)
discover_bind_mounts() {
    local config="$1"
    echo "$config" | jq -r '
        [.services[].volumes[]? |
         select(type == "object") |
         select(.type == "bind") |
         .source] | unique | .[]
    ' 2>/dev/null || true
}

# Discover services with their images
discover_services() {
    local config="$1"
    echo "$config" | jq -r '
        .services | to_entries[] | "\(.key)\t\(.value.image // "build")"
    ' 2>/dev/null || true
}

# Map image name to DB type for pre-hooks
# Only match if the DB name is in the image name (before the tag), not in a tag suffix.
# e.g. "mariadb:11.5" → mysql, but "xwiki:16.9.0-mariadb-tomcat" → ""
detect_db_type() {
    local image="$1"
    # Strip tag (everything after last colon) to get the image name only
    local image_name="${image%%:*}"
    case "$image_name" in
        *postgres*|*postgis*)   echo "postgres" ;;
        *mariadb*|*mysql*)      echo "mysql" ;;
        *valkey*|*redis*)       echo "valkey" ;;
        *mongo*)                echo "mongo" ;;
        *)                      echo "" ;;
    esac
}

# Check if a service image is known to be crash-consistent (safe for hot backup
# without a pre-hook). These services either use append-only storage, have
# built-in WAL/journal recovery, or are stateless/read-only by nature.
is_hot_safe_image() {
    local image="$1"
    case "$image" in
        # Monitoring / metrics (append-only, crash-tolerant WAL)
        *prometheus*|*grafana*|*loki*|*alertmanager*|*victoriametrics*)
            return 0 ;;
        # Reverse proxies / routers (config-driven, no persistent state)
        *traefik*|*nginx*|*caddy*|*haproxy*)
            return 0 ;;
        # Auth / SSO (config-driven or embedded DB with WAL)
        *authelia*|*lldap*|*keycloak*|*dex*)
            return 0 ;;
        # Security (stateless agents or crash-tolerant)
        *crowdsec*)
            return 0 ;;
        # Read-later / bookmarks (SQLite with WAL)
        *readeck*|*wallabag*|*linkding*)
            return 0 ;;
        # MQTT brokers (QoS state rebuilt on restart)
        *mosquitto*|*emqx*|*vernemq*)
            return 0 ;;
        # Message queues with persistence (fsync/journal)
        *rabbitmq*|*nats*)
            return 0 ;;
        # Wikis / CMS (file-based or embedded DB with recovery)
        *xwiki*|*bookstack*|*wiki.js*)
            return 0 ;;
        # Mail (journal-based storage)
        *mailcow*|*dovecot*|*mailserver*|*stalwart*)
            return 0 ;;
        # Password managers (SQLite with WAL)
        *vaultwarden*|*bitwarden*)
            return 0 ;;
        # Misc tools (embedded DBs, crash-tolerant)
        *listmonk*|*n8n*|*gitea*|*forgejo*|*miniflux*|*freshrss*)
            return 0 ;;
        *)
            return 1 ;;
    esac
}

# Check all services for hot-backup safety. Returns count of unsafe services.
# Output: one warning line per unsafe service to stderr.
check_hot_safety() {
    local config="$1"
    local unsafe=0

    while IFS=$'\t' read -r svc image; do
        if [[ -z "$svc" ]]; then continue; fi
        local db_type
        db_type="$(detect_db_type "$image")"
        # Has a pre-hook → safe (dump runs while stack is up)
        if [[ -n "$db_type" ]]; then continue; fi
        # Known crash-consistent → safe
        if is_hot_safe_image "$image"; then continue; fi
        # Build images → can't classify
        if [[ "$image" == "build" ]]; then
            warn "Service '$svc' uses a build image — verify hot-backup safety manually"
            unsafe=$((unsafe + 1))
            continue
        fi
        warn "Service '$svc' ($image) has no pre-hook and is not known to be crash-consistent"
        unsafe=$((unsafe + 1))
    done < <(discover_services "$config")

    [[ $unsafe -eq 0 ]]
}

# Docker volume name Compose uses for a volume key — covers the project prefix,
# a custom `name:` and `external`. Empty if the config has none.
compose_volume_name() {
    local config="$1" vol="$2"
    echo "$config" | jq -r --arg v "$vol" '.volumes[$v].name // empty' 2>/dev/null || true
}

# Print the name if exactly that Docker volume exists, else nothing. No suffix
# matching: another stack's volume may end in the same key.
resolve_volume_name() {
    local name="$1" existing
    existing="$(docker volume ls --format '{{.Name}}')" || return 1
    if [[ -n "$name" ]] && grep -qxF -- "$name" <<< "$existing"; then
        echo "$name"
    fi
}

# Get the host mountpoint for a Docker volume
resolve_volume_path() {
    local vol_name="$1"
    docker volume inspect --format '{{.Mountpoint}}' "$vol_name" 2>/dev/null
}

# Check if a volume should be excluded
is_excluded_volume() {
    local vol="$1"
    local excl
    for excl in $BACKUP_EXCLUDE_VOLUMES; do
        if [[ "$vol" == "$excl" ]]; then
            return 0
        fi
    done
    return 1
}

# Check if a bind-mount path should be excluded
is_excluded_mount() {
    local mount="$1"
    local excl
    for excl in $BACKUP_EXCLUDE_MOUNTS; do
        # Exact match or mount is under excluded path
        if [[ "$mount" == "$excl" || "$mount" == "$excl"/* ]]; then
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# Pre-backup hooks (database dumps)
# ---------------------------------------------------------------------------

run_pre_hooks() {
    local config="$1"
    local dump_dir="$2"
    mkdir -p "$dump_dir"

    local hooks_run=0

    while IFS=$'\t' read -r svc image; do
        if [[ -z "$svc" ]]; then continue; fi
        local db_type
        db_type="$(detect_db_type "$image")"
        if [[ -z "$db_type" ]]; then continue; fi

        # Find running container for this service
        local container
        container="$(cd "$STACK_DIR" && $COMPOSE_CMD ps -q "$svc" 2>/dev/null | head -1)"
        if [[ -z "$container" ]]; then
            warn "Service '$svc' ($db_type) not running — skipping dump"
            continue
        fi

        local container_name
        container_name="$(docker inspect --format '{{.Name}}' "$container" | sed 's|^/||')"

        case "$db_type" in
            postgres)
                info "Dumping PostgreSQL ($container_name)..."
                local pg_user
                pg_user="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container" \
                    | grep '^POSTGRES_USER=' | cut -d= -f2 || true)"
                pg_user="${pg_user:-postgres}"
                docker exec "$container" pg_dumpall -U "$pg_user" \
                    | gzip > "$dump_dir/${svc}_postgres.sql.gz"
                ok "PostgreSQL dump: ${svc}_postgres.sql.gz ($(du -h "$dump_dir/${svc}_postgres.sql.gz" | cut -f1))"
                hooks_run=$((hooks_run + 1))
                ;;

            mysql)
                info "Dumping MySQL/MariaDB ($container_name)..."
                # Extract password from container env — pass via MYSQL_PWD env var (not CLI arg)
                # DBROOT added (Mailcow convention, deviates from the
                # MYSQL_ROOT_PASSWORD/MARIADB_ROOT_PASSWORD standard). A
                # stack with yet another unusual variable used to lead to a
                # SILENT, unauthenticated dump attempt instead of a clear
                # error -- no password found now means a hard failure
                # (see below), not "just try without one".
                local mysql_pass=""
                mysql_pass="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container" \
                    | grep -E '^(MYSQL_ROOT_PASSWORD|MARIADB_ROOT_PASSWORD|DBROOT)=' | head -1 | cut -d= -f2 || true)"
                if [[ -z "$mysql_pass" ]]; then
                    die "MySQL/MariaDB dump for '$svc' ($container_name): no root password found via known env vars (MYSQL_ROOT_PASSWORD/MARIADB_ROOT_PASSWORD/DBROOT) — refusing an unauthenticated dump attempt that could silently produce an empty/partial backup."
                fi
                local mysql_exec_args=(-e "MYSQL_PWD=$mysql_pass")
                # MariaDB 11+ dropped mysqldump symlink — try mariadb-dump first
                local dump_cmd="mysqldump"
                if docker exec "$container" which mariadb-dump &>/dev/null; then
                    dump_cmd="mariadb-dump"
                fi
                # --single-transaction: MVCC-consistent dump on InnoDB without holding
                # a global read lock (borgmatic used the same flag on a production host).
                # No-op/ignored for MyISAM tables, same as upstream mysqldump behavior.
                docker exec "${mysql_exec_args[@]}" "$container" "$dump_cmd" --all-databases --single-transaction -uroot 2>/dev/null \
                    | gzip > "$dump_dir/${svc}_mysql.sql.gz"
                # Explicit exit-code check instead of relying on `set -e`
                # + pipefail through the docker-exec|gzip pipe -- a failed
                # dump (wrong password, container problem) used to be logged
                # as "ok" unconditionally.
                if [[ "${PIPESTATUS[0]}" -ne 0 ]]; then
                    die "MySQL/MariaDB dump for '$svc' ($container_name) failed (${dump_cmd} exit ${PIPESTATUS[0]}) — not marking as ok."
                fi
                ok "MySQL dump: ${svc}_mysql.sql.gz ($(du -h "$dump_dir/${svc}_mysql.sql.gz" | cut -f1))"
                hooks_run=$((hooks_run + 1))
                ;;

            valkey)
                info "Triggering BGSAVE on $container_name..."
                # Extract password from container env or command args — never pass via CLI
                local vk_pass=""
                vk_pass="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container" \
                    | grep -E '^(VALKEY_PASSWORD|REDIS_PASSWORD)=' | head -1 | cut -d= -f2 || true)"
                if [[ -z "$vk_pass" ]]; then
                    # mounted password file (preferred pattern — not in .Config.Cmd)
                    vk_pass="$(docker exec "$container" cat /run/secrets/valkey_password 2>/dev/null || true)"
                fi
                if [[ -z "$vk_pass" ]]; then
                    # Legacy fallback: --requirepass in command args (pre-W-047)
                    vk_pass="$(docker inspect --format '{{json .Config.Cmd}}' "$container" \
                        | jq -r '.[]?' 2>/dev/null | grep -A1 '^--requirepass$' | tail -1 || true)"
                fi
                if [[ -z "$vk_pass" ]]; then
                    vk_pass="$(docker inspect --format '{{json .Config.Cmd}}' "$container" \
                        | jq -r '.[]?' 2>/dev/null | grep '^--requirepass=' | cut -d= -f2 || true)"
                fi

                # Use REDISCLI_AUTH env var via docker exec -e (not visible in ps)
                local vk_exec_args=()
                if [[ -n "$vk_pass" ]]; then
                    vk_exec_args=(-e "REDISCLI_AUTH=$vk_pass")
                fi

                # BGSAVE + wait for completion
                docker exec "${vk_exec_args[@]}" "$container" sh -c '
                    if command -v valkey-cli >/dev/null 2>&1; then CLI=valkey-cli; else CLI=redis-cli; fi
                    BEFORE=$($CLI LASTSAVE 2>/dev/null | tr -dc "0-9")
                    $CLI BGSAVE >/dev/null 2>&1
                    for i in $(seq 1 30); do
                        AFTER=$($CLI LASTSAVE 2>/dev/null | tr -dc "0-9")
                        if [ "$AFTER" != "$BEFORE" ] 2>/dev/null; then exit 0; fi
                        sleep 1
                    done
                ' 2>/dev/null || true
                ok "BGSAVE completed on $container_name"
                hooks_run=$((hooks_run + 1))
                ;;

            mongo)
                info "Dumping MongoDB ($container_name)..."
                docker exec "$container" mongodump --archive --gzip 2>/dev/null \
                    > "$dump_dir/${svc}_mongo.archive.gz"
                ok "MongoDB dump: ${svc}_mongo.archive.gz ($(du -h "$dump_dir/${svc}_mongo.archive.gz" | cut -f1))"
                hooks_run=$((hooks_run + 1))
                ;;
        esac
    done < <(discover_services "$config")

    if [[ $hooks_run -eq 0 ]]; then
        info "No database containers detected — skipping pre-hooks"
    else
        ok "$hooks_run database hook(s) completed"
    fi
}

# ---------------------------------------------------------------------------
# Volume collection
# ---------------------------------------------------------------------------

# Collected volume paths for restic (populated by collect_volumes)
VOLUME_BACKUP_PATHS=()

# Collected external bind-mount paths for restic (populated by collect_stack_files)
BIND_MOUNT_BACKUP_PATHS=()

collect_volumes() {
    local config="$1"
    local vol_map_dir="$2"
    mkdir -p "$vol_map_dir"

    VOLUME_BACKUP_PATHS=()
    local count=0

    while IFS= read -r vol_name; do
        if [[ -z "$vol_name" ]]; then continue; fi
        if is_excluded_volume "$vol_name"; then
            info "Skipping excluded volume: $vol_name"
            continue
        fi

        # Resolve actual Docker volume name
        local expected real_vol
        expected="$(compose_volume_name "$config" "$vol_name")"
        real_vol="$(resolve_volume_name "$expected")"
        if [[ -z "$real_vol" ]]; then
            warn "Volume '$vol_name' (expected Docker volume '$expected') not found in Docker — skipping"
            continue
        fi

        # Get host mountpoint
        local vol_path
        vol_path="$(resolve_volume_path "$real_vol")"
        if [[ -z "$vol_path" || ! -d "$vol_path" ]]; then
            warn "Volume '$real_vol' mountpoint not accessible — falling back to tar export"
            # Fallback: tar.gz export (e.g., non-local volume drivers)
            docker run --rm \
                -v "$real_vol":/data:ro \
                -v "$vol_map_dir":/backup \
                alpine tar czf "/backup/${vol_name}.tar.gz" -C /data . 2>/dev/null
            local size
            size="$(du -h "$vol_map_dir/${vol_name}.tar.gz" | cut -f1)"
            ok "  $real_vol -> ${vol_name}.tar.gz ($size) [tar fallback]"
        else
            # Direct path: restic will back up with block-level dedup
            VOLUME_BACKUP_PATHS+=("$vol_path")
            local size
            size="$(du -sh "$vol_path" 2>/dev/null | cut -f1)"
            ok "  $real_vol -> $vol_path ($size) [direct]"
        fi

        count=$((count + 1))
    done < <(discover_volumes "$config")

    ok "$count volume(s) collected"
}

# ---------------------------------------------------------------------------
# Stack file collection
# ---------------------------------------------------------------------------

collect_stack_files() {
    local config="$1"
    local target_dir="$2"
    mkdir -p "$target_dir"
    BIND_MOUNT_BACKUP_PATHS=()

    # Compose file(s)
    for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml \
             docker-compose.override.yml docker-compose.override.yaml; do
        if [[ -f "$STACK_DIR/$f" ]]; then
            cp "$STACK_DIR/$f" "$target_dir/"
        fi
    done

    # .env files
    for f in .env .env.local .env.production; do
        if [[ -f "$STACK_DIR/$f" ]]; then
            cp "$STACK_DIR/$f" "$target_dir/"
        fi
    done

    # Bind mounts within stack dir: copy entire stack dir (excluding volumes data)
    # Bind mounts outside stack dir: collected below as direct restic paths
    local external_mounts=()
    while IFS= read -r mount_src; do
        if [[ -z "$mount_src" ]]; then continue; fi
        # Resolve relative to stack dir
        local abs_mount
        if [[ "$mount_src" == /* ]]; then
            abs_mount="$mount_src"
        else
            abs_mount="$(cd "$STACK_DIR" && realpath -m "$mount_src" 2>/dev/null || echo "$STACK_DIR/$mount_src")"
        fi

        # Skip excluded mounts
        if is_excluded_mount "$abs_mount"; then
            info "Skipping excluded mount: $abs_mount"
            continue
        fi

        # Check if inside or outside stack dir
        case "$abs_mount" in
            "$STACK_DIR"/*)
                # Inside stack dir — will be captured with stack copy
                ;;
            *)
                external_mounts+=("$abs_mount")
                ;;
        esac
    done < <(discover_bind_mounts "$config")

    # Copy stack directory (configs, bind-mount data inside stack dir)
    # Exclude: .git, backups, __pycache__, node_modules, large build artifacts
    rsync -a --relative \
        --exclude='.git' \
        --exclude='__pycache__' \
        --exclude='node_modules' \
        --exclude='.venv' \
        --exclude='*.pyc' \
        "$STACK_DIR/./" "$target_dir/stack-dir/"

    # External bind mounts: direct restic path (block-level dedup), same
    # treatment as collect_volumes' direct-path branch. Bind mounts are, by
    # Compose definition, always host-local paths (unlike named volumes,
    # which can sit behind a non-local driver) -- there is no dedup-safe
    # fallback case here that would justify tar.gz. Tar-then-gzip defeated
    # restic's content-defined chunking: any change anywhere in the source
    # shifts every downstream compressed byte, so the whole archive re-stored
    # as "new" on every single backup regardless of how little actually
    # changed (a mail mirror at /var/app/mirror, 18.6G, produced ~6.1GiB of
    # "Added to the repository" on every daily run for weeks).
    for mount in "${external_mounts[@]}"; do
        if [[ -S "$mount" ]]; then
            warn "Skipping socket: $mount"
        elif [[ -e "$mount" ]]; then
            info "  $mount [direct]"
            BIND_MOUNT_BACKUP_PATHS+=("$mount")
        else
            warn "External bind mount not found: $mount"
        fi
    done

    ok "Stack files collected"
}

# ---------------------------------------------------------------------------
# Metadata
# ---------------------------------------------------------------------------

write_metadata() {
    local config="$1"
    local target="$2"

    local hostname_str
    hostname_str="$(hostname -f 2>/dev/null || hostname)"

    # Collect container list
    local containers
    containers="$(cd "$STACK_DIR" && $COMPOSE_CMD ps --format json 2>/dev/null \
        | jq -s '[.[] | {name: .Name, image: .Image, state: .State}]' 2>/dev/null || echo '[]')"

    # Collect volume mapping + path mapping
    local vol_map="{}"
    local vol_paths="{}"
    while IFS= read -r vol_name; do
        if [[ -z "$vol_name" ]]; then continue; fi
        local real_vol
        real_vol="$(resolve_volume_name "$(compose_volume_name "$config" "$vol_name")")"
        if [[ -n "$real_vol" ]]; then
            vol_map="$(echo "$vol_map" | jq --arg k "$vol_name" --arg v "$real_vol" '. + {($k): $v}')"
            local vol_path
            vol_path="$(resolve_volume_path "$real_vol")"
            if [[ -n "$vol_path" ]]; then
                vol_paths="$(echo "$vol_paths" | jq --arg k "$vol_name" --arg v "$vol_path" '. + {($k): $v}')"
            fi
        fi
    done < <(discover_volumes "$config")

    local bind_mount_paths="[]"
    for bp in "${BIND_MOUNT_BACKUP_PATHS[@]}"; do
        bind_mount_paths="$(echo "$bind_mount_paths" | jq --arg p "$bp" '. + [$p]')"
    done

    cat > "$target/meta.json" <<METAEOF
{
    "format_version": "$BACKUP_FORMAT_VERSION",
    "kedge_version": "$KEDGE_VERSION",
    "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
    "hostname": "$hostname_str",
    "stack_dir": "$STACK_DIR",
    "compose_cmd": "$COMPOSE_CMD",
    "containers": $containers,
    "volume_mapping": $vol_map,
    "volume_paths": $vol_paths,
    "bind_mount_paths": $bind_mount_paths,
    "docker_version": "$(docker --version 2>/dev/null | head -1)"
}
METAEOF

    ok "Metadata written"
}

# ---------------------------------------------------------------------------
# Stack start/stop
# ---------------------------------------------------------------------------

stop_stack() {
    if [[ "$BACKUP_STOP_STACK" != "true" ]]; then
        info "BACKUP_STOP_STACK=false — stack stays running (backup may be inconsistent)"
        return 0
    fi

    cd "$STACK_DIR"
    # Fail-closed: if the query fails, abort before stopping anything.
    local running
    running="$($COMPOSE_CMD ps --services --status running)" \
        || die "Could not list running services — aborting before stop"
    if [[ -n "$running" ]]; then
        STACK_WAS_RUNNING=true
        STACK_RUNNING_SERVICES="$(echo "$running" | tr '\n' ' ')"
        info "Stopping stack for consistent backup..."
        $COMPOSE_CMD stop
        ok "Stack stopped"
    fi
}

start_stack() {
    if [[ "$STACK_WAS_RUNNING" == "true" ]]; then
        cd "$STACK_DIR"
        info "Restarting stack..."
        # Only services that ran before the stop — hand-stopped ones stay stopped.
        # shellcheck disable=SC2086
        $COMPOSE_CMD start $STACK_RUNNING_SERVICES
        ok "Stack restarted"
    fi
}

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------

cleanup() {
    local exit_code=$?
    start_stack
    if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
        rm -rf "$STAGING_DIR"
    fi
    if [[ $exit_code -ne 0 ]]; then
        err "Backup failed (exit code $exit_code)"
        BACKUP_ERROR="Backup failed with exit code $exit_code"
        BACKUP_HOSTNAME="$(hostname -f 2>/dev/null || hostname)"
        BACKUP_STACK="$(basename "$STACK_DIR")"
        BACKUP_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        run_hook "$BACKUP_FAIL_HOOK" "fail-hook" || true
        ping_healthcheck "fail" || true
    fi
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

cmd_init() {
    check_prereqs
    info "Initializing restic repository: $RESTIC_REPOSITORY"
    restic init
    ok "Repository initialized"
}

cmd_discover() {
    check_prereqs
    local config
    config="$(compose_config)"

    echo ""
    echo "=== Stack: $STACK_DIR ==="
    echo ""

    echo "--- Services ---"
    while IFS=$'\t' read -r svc image; do
        local db_type
        db_type="$(detect_db_type "$image")"
        local status_info=""
        if [[ -n "$db_type" ]]; then
            status_info=" [pre-hook: $db_type]"
        elif is_hot_safe_image "$image"; then
            status_info=" [hot-safe]"
        elif [[ "$image" == "build" ]]; then
            status_info=" [build — verify manually]"
        fi
        echo "  $svc  ($image)$status_info"
    done < <(discover_services "$config")

    echo ""
    echo "--- Hot Backup Safety ---"
    if check_hot_safety "$config"; then
        echo "  All services have pre-hooks or are known crash-consistent"
        echo "  BACKUP_STOP_STACK=false is safe for this stack"
    else
        echo "  Some services may not be safe for hot backup (see warnings above)"
        echo "  Review before setting BACKUP_STOP_STACK=false"
    fi

    echo ""
    echo "--- Named Volumes ---"
    while IFS= read -r vol; do
        local expected real
        expected="$(compose_volume_name "$config" "$vol")"
        real="$(resolve_volume_name "$expected")"
        local excl=""
        if is_excluded_volume "$vol"; then excl=" [EXCLUDED]"; fi
        local vol_info="NOT FOUND${expected:+ (expected $expected)}"
        if [[ -n "$real" ]]; then
            local vpath
            vpath="$(resolve_volume_path "$real")"
            if [[ -n "$vpath" && -d "$vpath" ]]; then
                local vsize
                vsize="$(du -sh "$vpath" 2>/dev/null | cut -f1)"
                vol_info="$real ($vpath, $vsize) [direct]"
            else
                vol_info="$real [tar fallback]"
            fi
        fi
        echo "  $vol  -> $vol_info$excl"
    done < <(discover_volumes "$config")

    echo ""
    echo "--- Bind Mounts ---"
    while IFS= read -r mount; do
        if [[ -z "$mount" ]]; then continue; fi
        local exists="exists"
        local excl=""
        if [[ ! -e "$mount" ]]; then exists="NOT FOUND"; fi
        if is_excluded_mount "$mount"; then excl=" [EXCLUDED]"; fi
        echo "  $mount  [$exists]$excl"
    done < <(discover_bind_mounts "$config")

    echo ""
    echo "--- System Paths ---"
    if [[ -z "$SYSTEM_PATHS" ]]; then
        echo "  (none configured)"
    else
        for sp in $SYSTEM_PATHS; do
            local exists="exists"
            if [[ ! -e "$sp" ]]; then exists="NOT FOUND"; fi
            echo "  $sp  [$exists]"
        done
        if [[ -n "$SYSTEM_PATHS_EXCLUDE" ]]; then
            echo "  excludes: $SYSTEM_PATHS_EXCLUDE"
        fi
    fi

    echo ""
    echo "--- Compose Files ---"
    for f in docker-compose.yml docker-compose.yaml compose.yml compose.yaml \
             docker-compose.override.yml docker-compose.override.yaml; do
        if [[ -f "$STACK_DIR/$f" ]]; then echo "  $f"; fi
    done

    echo ""
    echo "--- Env Files ---"
    for f in .env .env.local .env.production; do
        if [[ -f "$STACK_DIR/$f" ]]; then echo "  $f"; fi
    done
    echo ""
}

cmd_backup() {
    check_prereqs

    # Check repo exists
    if ! restic snapshots --latest 1 >/dev/null 2>&1; then
        die "Restic repo not initialized. Run: $0 init"
    fi

    info "=== Backup started ==="
    info "Stack: $STACK_DIR"
    info "Target: $RESTIC_REPOSITORY"
    if [[ "$BACKUP_STOP_STACK" != "true" ]]; then
        info "Mode: HOT BACKUP (stack stays running)"
    fi

    local start_time
    start_time="$(date +%s)"

    # Stable staging path so restic finds the parent snapshot for incremental scans (#18).
    # Random mktemp paths cause restic to re-walk every file each run because parent
    # detection is keyed on host+paths.
    local staging_base="${KEDGE_STAGING_BASE:-/var/lib/kedge/staging}"
    STAGING_DIR="$staging_base/$(basename "$STACK_DIR")"
    mkdir -p "$staging_base"
    rm -rf "$STAGING_DIR"
    mkdir -p "$STAGING_DIR"
    trap cleanup EXIT

    local config
    config="$(compose_config)"

    # Hot backup safety check
    if [[ "$BACKUP_STOP_STACK" != "true" ]]; then
        if ! check_hot_safety "$config"; then
            warn "Proceeding with hot backup despite unsafe services — data may be inconsistent"
        fi
    fi

    # Pre-hook (e.g. set maintenance mode)
    run_hook "$BACKUP_PRE_HOOK" "pre-hook"

    # Phase 1: Pre-hooks (DB dumps while stack is running)
    info "--- Phase 1: Database dumps ---"
    run_pre_hooks "$config" "$STAGING_DIR/dumps"

    # Phase 2: Stop stack + collect volumes
    info "--- Phase 2: Volume collection ---"
    stop_stack
    collect_volumes "$config" "$STAGING_DIR/volumes"

    # Phase 3: Collect stack files
    info "--- Phase 3: Stack files ---"
    collect_stack_files "$config" "$STAGING_DIR"

    # Phase 4: Metadata
    write_metadata "$config" "$STAGING_DIR"

    # Phase 5: restic backup (staging dir + direct volume paths)
    # Stack stays stopped during restic for consistency — restic is fast
    # because it deduplicates at block level (no tar overhead)
    info "--- Phase 5: Restic backup ---"
    local hostname_str
    hostname_str="$(hostname -f 2>/dev/null || hostname)"

    # Build backup path list: staging dir + direct volume paths + direct
    # bind-mount paths + system paths
    local backup_paths=("$STAGING_DIR")
    for vp in "${VOLUME_BACKUP_PATHS[@]}"; do
        backup_paths+=("$vp")
    done
    for bp in "${BIND_MOUNT_BACKUP_PATHS[@]}"; do
        backup_paths+=("$bp")
    done
    for sp in $SYSTEM_PATHS; do
        if [[ -e "$sp" ]]; then
            backup_paths+=("$sp")
        else
            warn "SYSTEM_PATHS entry not found, skipping: $sp"
        fi
    done

    # SYSTEM_PATHS_EXCLUDE is meant to keep the broad SYSTEM_PATHS scan (e.g. /var)
    # from redundantly re-descending into paths handled elsewhere (docker internals).
    # restic applies --exclude globally to the whole invocation though, not scoped
    # to SYSTEM_PATHS — an exclude entry that is a prefix of (or equal to) an
    # explicit backup_paths entry (staging dir, direct volume paths) would silently
    # nuke that deliberate backup target too. Drop those before passing to restic
    # (this exact collision emptied every Docker volume backup on
    # a production host since the SYSTEM_PATHS_EXCLUDE entry "/var/lib/docker/volumes"
    # shadowed every VOLUME_BACKUP_PATHS entry).
    local restic_excludes=()
    for excl in $SYSTEM_PATHS_EXCLUDE; do
        local shadows_backup_target=false
        for bp in "${backup_paths[@]}"; do
            case "$bp" in
                "$excl"|"$excl"/*)
                    shadows_backup_target=true
                    break
                    ;;
            esac
        done
        if $shadows_backup_target; then
            warn "SYSTEM_PATHS_EXCLUDE entry '$excl' overlaps an explicit backup path — skipping this exclude so real data isn't dropped"
            continue
        fi
        restic_excludes+=(--exclude "$excl")
    done

    local backup_log
    backup_log="$(mktemp)"
    restic backup "${backup_paths[@]}" \
        "${restic_excludes[@]}" \
        --tag "kedge" \
        --tag "stack:$(basename "$STACK_DIR")" \
        --host "$hostname_str" \
        | tee "$backup_log"

    BACKUP_SNAPSHOT="$(restic snapshots --latest 1 --json 2>/dev/null \
        | jq -r '.[0].short_id // empty' 2>/dev/null || echo "unknown")"

    # Phase 6: Restart stack
    start_stack
    STACK_WAS_RUNNING=false  # prevent double-start in cleanup

    # Cleanup staging
    rm -rf "$STAGING_DIR"
    STAGING_DIR=""

    local end_time duration
    end_time="$(date +%s)"
    duration="$((end_time - start_time))"

    # Populate hook context
    BACKUP_DURATION="$duration"
    BACKUP_HOSTNAME="$hostname_str"
    BACKUP_STACK="$(basename "$STACK_DIR")"
    BACKUP_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    # `restic stats` re-walks the whole repo just for this
    # log line — slow and lock-holding on big/SFTP repos. `restic backup` already prints
    # "Added to the repository: X (Y stored)" as part of its own summary, so reuse that
    # instead of a second full-repo scan.
    BACKUP_SIZE="$(grep -oE 'Added to the repository: [^(]+' "$backup_log" \
        | sed -E 's/Added to the repository: //; s/[[:space:]]+$//')"
    [[ -z "$BACKUP_SIZE" ]] && BACKUP_SIZE="unknown"
    rm -f "$backup_log"

    ok "=== Backup complete (${duration}s) ==="
    echo ""
    restic snapshots --latest 1

    # Post-hook
    run_hook "$BACKUP_POST_HOOK" "post-hook"
    ping_healthcheck "ok"
}

cmd_list() {
    check_prereqs
    restic snapshots --tag "kedge"
}

cmd_check() {
    check_prereqs
    info "Checking repository integrity..."
    restic check
    ok "Repository OK"
}

cmd_prune() {
    check_prereqs
    info "Pruning old snapshots (keep: ${BACKUP_KEEP_DAILY}d ${BACKUP_KEEP_WEEKLY}w ${BACKUP_KEEP_MONTHLY}m)..."
    # --group-by tags: restic's default group-by is host,paths. Before #18
    # (stable staging path), every run's paths list contained a unique per-run mktemp
    # staging dir, so each snapshot was its own group of one and keep-daily/weekly/monthly
    # never dropped anything. Tags are stable across runs (always "kedge" + "stack:<name>"),
    # so grouping by tags keeps forget effective even if paths ever become unstable again.
    restic forget \
        --keep-daily "$BACKUP_KEEP_DAILY" \
        --keep-weekly "$BACKUP_KEEP_WEEKLY" \
        --keep-monthly "$BACKUP_KEEP_MONTHLY" \
        --tag "kedge" \
        --group-by tags \
        --prune
    ok "Prune complete"
}

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------

usage() {
    cat <<EOF
kedge ${KEDGE_VERSION} — Generic encrypted Docker Compose backup

Usage: $(basename "$0") <command> [options]

Commands:
  backup      Full backup (auto-discover + dump + export + restic)
  init        Initialize restic repository
  list        List snapshots
  check       Verify repository integrity
  prune       Remove old snapshots per retention policy
  discover    Dry-run: show what would be backed up
  restore     Restore from snapshot (use restore.sh directly)

Environment:
  STACK_DIR              Stack directory (default: pwd)
  RESTIC_REPOSITORY      Restic target (required)
                         Examples: /backup/mystack
                                   sftp:user@host:/backups/mystack
                                   s3:s3.amazonaws.com/bucket/mystack
  RESTIC_PASSWORD        Encryption password (required)
  RESTIC_PASSWORD_FILE   Alternative: path to password file
  BACKUP_STOP_STACK      Stop stack during backup (default: true, false=hot backup)
  BACKUP_KEEP_DAILY      Daily snapshots to keep (default: 7)
  BACKUP_KEEP_WEEKLY     Weekly snapshots to keep (default: 4)
  BACKUP_KEEP_MONTHLY    Monthly snapshots to keep (default: 3)
  BACKUP_EXCLUDE_VOLUMES Space-separated volume names to skip
  BACKUP_EXCLUDE_MOUNTS  Space-separated bind-mount paths to skip
  SYSTEM_PATHS           Space-separated absolute paths backed up alongside the stack
  SYSTEM_PATHS_EXCLUDE   Space-separated restic --exclude patterns for SYSTEM_PATHS
  BACKUP_PRE_HOOK        Command before backup starts (optional)
  BACKUP_POST_HOOK       Command after successful backup (optional)
  BACKUP_FAIL_HOOK       Command after failed backup (optional)
  BACKUP_HEALTHCHECK_URL Ping URL on success, URL/fail on error

Hook variables (available in hook commands):
  \$BACKUP_DURATION \$BACKUP_SIZE \$BACKUP_SNAPSHOT \$BACKUP_HOSTNAME
  \$BACKUP_STACK \$BACKUP_TIMESTAMP \$BACKUP_ERROR (fail only)

Example:
  export RESTIC_REPOSITORY=/backup/mystack
  export RESTIC_PASSWORD=\$(cat /etc/backup-password)
  export STACK_DIR=/opt/myapp

  $(basename "$0") init        # First time only
  $(basename "$0") discover    # Preview what gets backed up
  $(basename "$0") backup      # Run backup
  $(basename "$0") list        # Show snapshots
  $(basename "$0") prune       # Cleanup old snapshots
EOF
}

# ---------------------------------------------------------------------------
# Version/status file: $KEDGE_STATE_DIR/<stack>.version (default /var/lib/kedge)
# Same format as src/kedge/state.py. kedge= is `git describe --tags` of the
# installation (leading "v" stripped); without git metadata the version from
# pyproject.toml next to the script; else "unknown". Never fails the run.
# ---------------------------------------------------------------------------

kedge_file_version() {
    local v
    v="$(git -C "$SCRIPT_DIR" describe --tags --dirty 2>/dev/null || true)"
    if [[ -z "$v" && -r "$SCRIPT_DIR/pyproject.toml" ]]; then
        v="$(sed -n 's/^version = "\(.*\)"$/\1/p' "$SCRIPT_DIR/pyproject.toml" | head -n 1)"
    fi
    v="${v#v}"
    echo "${v:-unknown}"
}

write_version_file() {
    local run="$1" started="$2" rc="$3"
    local dir="${KEDGE_STATE_DIR:-/var/lib/kedge}"
    local stack target tmp=""
    stack="$(basename "$STACK_DIR")"
    target="$dir/$stack.version"
    {
        mkdir -p "$dir" \
            && tmp="$(mktemp "$dir/.$stack.version.XXXXXX")" \
            && {
                echo "kedge=$(kedge_file_version)"
                echo "stack=$stack"
                echo "run=$run"
                echo "started=$started"
                echo "finished=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
                if [[ "$rc" -eq 0 ]]; then
                    echo "result=ok"
                else
                    echo "result=failed"
                    echo "exit=$rc"
                fi
            } > "$tmp" \
            && chmod 644 "$tmp" \
            && mv -f "$tmp" "$target"
    } 2>/dev/null || {
        warn "could not write version file $target"
        if [[ -n "$tmp" ]]; then rm -f "$tmp" 2>/dev/null || true; fi
    }
    return 0
}

# Run cmd_$1 in a subshell (errexit kept, EXIT traps stay local), record the
# outcome in the version file and return the command's exit code unchanged.
run_recorded() {
    local run="$1" started rc=0
    started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    set +e
    ( set -e; "cmd_$run" )
    rc=$?
    set -e
    write_version_file "$run" "$started" "$rc"
    return "$rc"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    local cmd="${1:-help}"

    case "$cmd" in
        backup)     run_recorded backup ;;
        init)       cmd_init ;;
        list|snapshots) cmd_list ;;
        check)      cmd_check ;;
        prune)      run_recorded prune ;;
        discover)   cmd_discover ;;
        restore)    exec "$SCRIPT_DIR/restore.sh" "${@:2}" ;;
        help|--help|-h) usage ;;
        *)
            err "Unknown command: $cmd"
            usage
            exit 1
            ;;
    esac
}

# Only run when invoked directly -- stay silent when sourced (bats tests).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
