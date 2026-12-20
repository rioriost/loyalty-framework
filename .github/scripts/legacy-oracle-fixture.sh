#!/usr/bin/env bash
set +x
set -euo pipefail

if [[ ${RUNNER_ENVIRONMENT:-} != github-hosted || ${RUNNER_OS:-} != Linux || ${RUNNER_ARCH:-} != X64 ]]; then
  echo 'The Oracle conformance fixture is only for GitHub-hosted Linux x64 runners.' >&2
  exit 1
fi

# Oracle Container Registry database/free:23.26.4.0-lite-amd64 (also in latest-lite).
# Anonymous linux/amd64 image manifest; Oracle AI Database 26ai has DB major 23.
readonly image='container-registry.oracle.com/database/free@sha256:51836f712638fff7fd6d9cf8fe2d8cc91b3bd910aaad30292eb9c58935cbce5f'
readonly fixture='loyalty-legacy-oracle-ci'
readonly fixture_dir="${RUNNER_TEMP:?}/$fixture"
readonly dsn='//127.0.0.1:1521/FREEPDB1'

start_fixture() {
  umask 077
  mkdir -- "$fixture_dir"

  local admin_password legacy_password deadline status probe
  admin_password="Aa1$(openssl rand -hex 12)"
  legacy_password="Aa1$(openssl rand -hex 12)"
  printf '::add-mask::%s\n' "$admin_password" "$legacy_password"

  docker pull --platform linux/amd64 "$image"
  # Oracle needs a private IP at startup. Keep the listener in the container's network namespace.
  docker network create --internal --driver bridge "$fixture" >/dev/null
  ORACLE_PWD="$admin_password" docker run --detach --pull=never --platform linux/amd64 --name "$fixture" \
    --network "$fixture" --shm-size=1g --log-driver=none --env ORACLE_PWD "$image" >/dev/null

  deadline=$((SECONDS + 300))
  while ((SECONDS < deadline)); do
    status=$(docker container inspect --format '{{if .State.Running}}{{.State.Health.Status}}{{else}}stopped{{end}}' "$fixture")
    case "$status" in
      healthy) break ;;
      starting | unhealthy) sleep 5 ;;
      *) echo 'Oracle Free Lite stopped or has no image health check.' >&2; return 1 ;;
    esac
  done
  if [[ ${status:-} != healthy ]]; then
    echo 'Oracle Free Lite did not become healthy within 300 seconds.' >&2
    return 1
  fi

  if ! timeout 30s docker exec -i "$fixture" sqlplus -L -S / as sysdba >/dev/null 2>&1 <<SQL
set echo off
set define off
set verify off
whenever oserror exit failure rollback
whenever sqlerror exit failure rollback
alter session set container = FREEPDB1;
create user LEGACY_LOYALTY identified by "$legacy_password";
grant create session, create procedure to LEGACY_LOYALTY;
exit success rollback
SQL
  then
    echo 'Could not provision the empty LEGACY_LOYALTY schema in FREEPDB1.' >&2
    return 1
  fi

  {
    printf '#!/usr/bin/env bash\n'
    printf 'exec docker exec -i %q sqlplus "$@"\n' "$fixture"
  } > "$fixture_dir/sqlplus"
  chmod 700 "$fixture_dir/sqlplus"

  deadline=$((SECONDS + 60))
  while ((SECONDS < deadline)); do
    if probe=$(timeout 10s "$fixture_dir/sqlplus" -L -S /nolog 2>&1 <<SQL
set echo off
set define off
set verify off
whenever oserror exit failure rollback
whenever sqlerror exit failure rollback
connect LEGACY_LOYALTY/"$legacy_password"@$dsn
set serveroutput on
begin
  if sys_context('USERENV', 'CON_NAME') = 'FREEPDB1' and dbms_db_version.version = 23 then
    dbms_output.put_line('LOYALTY_LEGACY_ORACLE_READY');
  end if;
end;
/
exit success rollback
SQL
    ) && grep -Fxq 'LOYALTY_LEGACY_ORACLE_READY' <<< "$probe"; then
      printf '%s\n' "$legacy_password" > "$fixture_dir/password"
      return 0
    fi
    sleep 3
  done
  echo 'SQL*Plus could not verify Oracle major 23 and the LEGACY_LOYALTY login on FREEPDB1.' >&2
  return 1
}

run_gate() {
  export LOYALTY_LEGACY_ORACLE_SQLPLUS="$fixture_dir/sqlplus"
  export LOYALTY_LEGACY_ORACLE_DSN="$dsn"
  IFS= read -r LOYALTY_LEGACY_ORACLE_PASSWORD < "$fixture_dir/password"
  export LOYALTY_LEGACY_ORACLE_PASSWORD
  exec "$@"
}

cleanup_fixture() {
  local result=0
  if [[ -d "$fixture_dir" ]]; then
    rm -f -- "$fixture_dir/sqlplus" "$fixture_dir/password" || result=1
    rmdir -- "$fixture_dir" || result=1
  fi
  if docker container inspect "$fixture" >/dev/null 2>&1; then
    docker rm --force --volumes "$fixture" >/dev/null || result=1
  fi
  if docker network inspect "$fixture" >/dev/null 2>&1; then
    docker network rm "$fixture" >/dev/null || result=1
  fi
  return "$result"
}

case "${1:-}" in
  start) start_fixture ;;
  run) shift; run_gate "$@" ;;
  cleanup) cleanup_fixture ;;
  *) echo 'Usage: legacy-oracle-fixture.sh {start|run <gate-command>|cleanup}' >&2; exit 2 ;;
esac
