#!/usr/bin/env bats
# restore.sh: snapshots taken before the exact-name fix can record another
# stack's volume in meta.json. A restore must not write into it silently, and
# the snapshot must stay readable. Real local restic repo; docker is a shell
# stub whose volumes are plain directories.

setup() {
  export RESTIC_REPOSITORY="${BATS_TEST_TMPDIR}/repo"
  export RESTIC_PASSWORD="bats-test-password"
  export RESTORE_TARGET="${BATS_TEST_TMPDIR}/zammad"
  VOL_ROOT="${BATS_TEST_TMPDIR}/docker-volumes"
  mkdir -p "$VOL_ROOT"
  source "${BATS_TEST_DIRNAME}/../restore.sh"

  check_prereqs() { :; }
  sleep() { :; }
  COMPOSE_CMD="mock_compose"
  CONFIG='{"services":{},"volumes":{"pg_data":{"name":"zammad_pg_data"}}}'
  mock_compose() { [[ "$1" == config ]] && echo "$CONFIG" || true; }
  docker() {
    local vol="$VOL_ROOT/${*: -1}"
    case "$1 ${2:-}" in
      "volume inspect") [[ -d "$vol" ]] && echo "$vol" ;;
      "volume create")  mkdir -p "$vol" ;;
    esac
  }
  restic init >/dev/null
}

existing_volume() { mkdir -p "$VOL_ROOT/$1"; echo "$1" > "$VOL_ROOT/$1/owner.txt"; }

# usage: snapshot <recorded docker volume>
snapshot() {
  local src="${BATS_TEST_TMPDIR}/backup-src/staging/zammad"
  mkdir -p "$src/fixture-vol"
  echo "from-snapshot" > "$src/fixture-vol/owner.txt"
  cat > "$src/meta.json" <<META
{"stack_dir": "/opt/zammad",
 "volume_mapping": {"pg_data": "$1"},
 "volume_paths": {"pg_data": "/staging/zammad/fixture-vol"}}
META
  restic backup "${BATS_TEST_TMPDIR}/backup-src" --tag kedge >/dev/null
}

@test "existing foreign volume: refused, also with --force-live, content untouched" {
  existing_volume drayve_authentik_pg_data
  snapshot drayve_authentik_pg_data
  local flag
  for flag in "" --force-live; do
    run cmd_restore $flag
    [ "$status" -ne 0 ]
    [[ "$output" == *"drayve_authentik_pg_data"*"zammad_pg_data"*"--verify"* ]]
    [ "$(cat "$VOL_ROOT/drayve_authentik_pg_data/owner.txt")" = drayve_authentik_pg_data ]
  done
}

@test "--verify still reads such a snapshot into an isolated volume" {
  existing_volume drayve_authentik_pg_data
  snapshot drayve_authentik_pg_data
  run cmd_restore --verify
  [ "$status" -eq 0 ]
  [ "$(cat "$VOL_ROOT/drayve_authentik_pg_data/owner.txt")" = drayve_authentik_pg_data ]
  [ "$(cat "$VOL_ROOT/drayve_authentik_pg_data_restoretest/owner.txt")" = from-snapshot ]
}

@test "recorded volume does not exist yet and is not used by the stack: restored with a warning" {
  snapshot drayve_authentik_pg_data
  run cmd_restore
  [ "$status" -eq 0 ]
  [[ "$output" == *"wrn"*"'drayve_authentik_pg_data'"*"'zammad_pg_data'"* ]]
  [ "$(cat "$VOL_ROOT/drayve_authentik_pg_data/owner.txt")" = from-snapshot ]
}

@test "own existing volume is overwritten as before" {
  existing_volume zammad_pg_data
  snapshot zammad_pg_data
  run cmd_restore
  [ "$status" -eq 0 ]
  [ "$(cat "$VOL_ROOT/zammad_pg_data/owner.txt")" = from-snapshot ]
}

@test "compose name unknown: existing volume only with --force-live" {
  existing_volume zammad_pg_data
  snapshot zammad_pg_data
  CONFIG=''
  run cmd_restore
  [ "$status" -ne 0 ]
  [[ "$output" == *"--force-live"* ]]
  [ "$(cat "$VOL_ROOT/zammad_pg_data/owner.txt")" = zammad_pg_data ]
  run cmd_restore --force-live
  [ "$status" -eq 0 ]
  [ "$(cat "$VOL_ROOT/zammad_pg_data/owner.txt")" = from-snapshot ]
}
