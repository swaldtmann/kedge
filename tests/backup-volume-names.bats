#!/usr/bin/env bats
# backup.sh: a Compose volume key must resolve to exactly the Docker volume
# Compose means (.volumes.<key>.name), not to the first volume of any stack
# that ends in the same key. docker is a shell stub, no daemon needed.

setup() {
  export STACK_DIR="${BATS_TEST_TMPDIR}/stack"
  VOL_ROOT="${BATS_TEST_TMPDIR}/docker-volumes"
  mkdir -p "$STACK_DIR" "$VOL_ROOT"
  source "${BATS_TEST_DIRNAME}/../backup.sh"

  check_prereqs() { :; }
  COMPOSE_CMD="mock_compose"
  CONFIG='{"services":{},"volumes":{"pg_data":{"name":"zammad_pg_data"}}}'
  mock_compose() { [[ "$1" == config ]] && echo "$CONFIG" || true; }

  DOCKER_VOLUMES=()
  docker() {
    case "$1 ${2:-}" in
      "volume ls")      [[ ${#DOCKER_VOLUMES[@]} -eq 0 ]] || printf '%s\n' "${DOCKER_VOLUMES[@]}" ;;
      "volume inspect") echo "$VOL_ROOT/${*: -1}" ;;
      *)                echo "Docker version 0-stub" ;;
    esac
  }
}

have_volumes() {
  DOCKER_VOLUMES=("$@")
  local v
  for v in "$@"; do mkdir -p "$VOL_ROOT/$v"; done
}

# Prints the Docker volume recorded in meta.json for pg_data.
recorded() {
  write_metadata "$CONFIG" "$BATS_TEST_TMPDIR" >/dev/null 2>&1
  jq -r '.volume_mapping.pg_data // "none"' "$BATS_TEST_TMPDIR/meta.json"
}

assert_eq() {
  [[ "$1" == "$2" ]] || { echo "got '$1', expected '$2'"; return 1; }
}

@test "metadata: own volume wins although a foreign one is listed first" {
  have_volumes drayve_authentik_pg_data zammad_pg_data
  assert_eq "$(recorded)" zammad_pg_data
}

@test "collect_volumes: own volume wins although a foreign one is listed first" {
  have_volumes drayve_authentik_pg_data zammad_pg_data
  collect_volumes "$CONFIG" "$BATS_TEST_TMPDIR/volmap"
  assert_eq "${VOLUME_BACKUP_PATHS[*]}" "$VOL_ROOT/zammad_pg_data"
}

@test "discover: own volume wins although a foreign one is listed first" {
  have_volumes drayve_authentik_pg_data zammad_pg_data
  run cmd_discover
  assert_eq "$status" 0
  [[ "$output" == *"pg_data  -> zammad_pg_data ("* ]]
}

@test "only a foreign volume exists: no match, warning names key and expected volume" {
  have_volumes drayve_authentik_pg_data
  run collect_volumes "$CONFIG" "$BATS_TEST_TMPDIR/volmap"
  assert_eq "$status" 0
  [[ "$output" == *"'pg_data'"*"'zammad_pg_data'"*"not found"* ]]
  [[ "$output" == *"0 volume(s) collected"* ]]
  assert_eq "$(recorded)" none
  run cmd_discover
  assert_eq "$status" 0
  [[ "$output" == *"pg_data  -> NOT FOUND (expected zammad_pg_data)"* ]]
}

@test "missing volume does not abort the script (set -e) in any caller" {
  have_volumes unrelated
  local caller
  for caller in 'collect_volumes "$CONFIG" "$BATS_TEST_TMPDIR/volmap"' \
                'write_metadata "$CONFIG" "$BATS_TEST_TMPDIR"' cmd_discover; do
    # Plain subshell instead of `run`, which would switch errexit off.
    set +e
    ( set -e; eval "$caller" >/dev/null 2>&1; echo reached > "$BATS_TEST_TMPDIR/reached" )
    set -e
    [[ -f "$BATS_TEST_TMPDIR/reached" ]] || { echo "aborted: $caller"; return 1; }
    rm "$BATS_TEST_TMPDIR/reached"
  done
}

@test "volume with its own name:" {
  have_volumes drayve_authentik_pg_data my-own-db
  CONFIG='{"volumes":{"pg_data":{"name":"my-own-db"}}}'
  assert_eq "$(recorded)" my-own-db
}

@test "external volumes, with and without name:" {
  have_volumes drayve_authentik_pg_data shared_pg pg_data
  CONFIG='{"volumes":{"pg_data":{"name":"shared_pg","external":true}}}'
  assert_eq "$(recorded)" shared_pg
  CONFIG='{"volumes":{"pg_data":{"name":"pg_data","external":true}}}'
  assert_eq "$(recorded)" pg_data
}

@test "regex characters in a volume name are taken literally" {
  have_volumes zammadXpg_data
  CONFIG='{"volumes":{"pg_data":{"name":"zammad.pg_data"}}}'
  assert_eq "$(recorded)" none
}
