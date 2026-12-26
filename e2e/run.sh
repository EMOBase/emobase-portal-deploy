#!/usr/bin/env bash
# Hermetic end-to-end test for the portal stack.
#
# Starts a fresh MySQL, Elasticsearch, Keycloak, portal web/API/workers,
# JBrowse2 and the BLAST container, then exercises uploads, release, BLAST,
# JBrowse2 and deletion through the public nginx entrypoint.
#
# Usage:
#   ./e2e/run.sh
#   BLAST_IMAGE=wurmlab/sequenceserver:v3.3.0 ./e2e/run.sh
#   E2E_LOCAL_IMAGES=0 EMOBASE_GENOMICS_IMAGE=ghcr.io/...:tag ./e2e/run.sh
#
# By default the genomics and portal-web images are built from the sibling
# checkouts ../emobase-genomics and ../emobase-portal-web. This stack uses its
# own network/project/volumes, so it can run next to a real deployment.
set -euo pipefail

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORTAL_DIR="$(cd "$E2E_DIR/.." && pwd)"
ROOT_DIR="$(cd "$PORTAL_DIR/.." && pwd)"

LOCAL_IMAGES="${E2E_LOCAL_IMAGES:-1}"
GENOMICS_DIR="${EMOBASE_GENOMICS_DIR:-$ROOT_DIR/emobase-genomics}"
WEB_DIR="${EMOBASE_PORTAL_WEB_DIR:-$ROOT_DIR/emobase-portal-web}"

fatal() {
  echo "E2E: $*" >&2
  exit 1
}

command -v docker >/dev/null || fatal "docker is required"
command -v python3 >/dev/null || fatal "python3 is required"
docker info >/dev/null 2>&1 || fatal "Docker daemon is not reachable"

if [[ "$LOCAL_IMAGES" == "1" ]]; then
  [[ -d "$GENOMICS_DIR" ]] || fatal "genomics checkout not found at $GENOMICS_DIR (set EMOBASE_GENOMICS_DIR or E2E_LOCAL_IMAGES=0)"
  [[ -d "$WEB_DIR" ]] || fatal "portal-web checkout not found at $WEB_DIR (set EMOBASE_PORTAL_WEB_DIR or E2E_LOCAL_IMAGES=0)"
fi

PROJECT="${E2E_PROJECT:-emobase-e2e-$$}"
NETWORK="${E2E_NETWORK:-${PROJECT}-infra}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/emobase-e2e.XXXXXX")"
ENV_FILE="$WORK_DIR/e2e.env"
PUBLIC_DATA_DIR="$WORK_DIR/public"
mkdir -p "$PUBLIC_DATA_DIR"
chmod 700 "$WORK_DIR"

if [[ -n "${E2E_HTTP_PORT:-}" ]]; then
  HTTP_PORT="$E2E_HTTP_PORT"
else
  HTTP_PORT="$(python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)"
fi
BASE_URL="http://localhost:$HTTP_PORT"

cat >"$ENV_FILE" <<EOF
PUBLIC_SERVER=$BASE_URL
HTTP_PORT=$HTTP_PORT
PUBLIC_DATA_DIR=$PUBLIC_DATA_DIR
EMOBASE_INFRA_NETWORK=$NETWORK
EMOBASE_GENOMICS_MYSQL__HOST=mysql
EMOBASE_GENOMICS_MYSQL__PORT=3306
EMOBASE_GENOMICS_MYSQL__USER=root
EMOBASE_GENOMICS_MYSQL__DATABASE=emobase_genomics
EMOBASE_GENOMICS_ELASTICSEARCH__INDEX_PREFIX=genomics
EMOBASE_GENOMICS_KEYCLOAK__DEV_BYPASS_AUTH=true
KEYCLOAK_PUBLIC_URL=$BASE_URL/keycloak
KEYCLOAK_INTERNAL_URL=http://keycloak:8080/keycloak
KEYCLOAK_REALM=emobase-portal
KEYCLOAK_CLIENT_ID=emobase-portal-client
KEYCLOAK_CLIENT_SECRET=e2e-keycloak-client-secret
KEYCLOAK_ADMIN=admin
KEYCLOAK_ADMIN_PASSWORD=e2e-keycloak-admin-password
COCO_USERNAME=coco
COCO_PASSWORD=e2e-coco-password
AUTH_SECRET=e2e-auth-secret-that-is-long-enough-for-the-portal-web-app
MYSQL_ROOT_PASSWORD=e2e-mysql-root-password
EMOBASE_GENOMICS_DIR=$GENOMICS_DIR
EMOBASE_PORTAL_WEB_DIR=$WEB_DIR
EOF
# Optional overrides: when unset, compose.yml/.env defaults remain the source
# of truth (e.g. the pinned BLAST image).
{
  [[ -n "${JBROWSE_DOWNLOAD_URL:-}" ]] && echo "JBROWSE_DOWNLOAD_URL=$JBROWSE_DOWNLOAD_URL"
  [[ -n "${BLAST_IMAGE:-}" ]] && echo "BLAST_IMAGE=$BLAST_IMAGE"
  [[ -n "${EMOBASE_GENOMICS_IMAGE:-}" ]] && echo "EMOBASE_GENOMICS_IMAGE=$EMOBASE_GENOMICS_IMAGE"
  [[ -n "${EMOBASE_PORTAL_WEB_IMAGE:-}" ]] && echo "EMOBASE_PORTAL_WEB_IMAGE=$EMOBASE_PORTAL_WEB_IMAGE"
  true
} >>"$ENV_FILE"
chmod 600 "$ENV_FILE"

# Compose interpolation gives shell environment precedence over --env-file.
# Drop any exported values that could override the throwaway stack settings.
COMPOSE_ENV_UNSET=(
  COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PROFILES
  PUBLIC_SERVER HTTP_PORT PUBLIC_DATA_DIR
  EMOBASE_INFRA_NETWORK EMOBASE_GENOMICS_MYSQL__HOST EMOBASE_GENOMICS_MYSQL__PORT
  EMOBASE_GENOMICS_MYSQL__USER EMOBASE_GENOMICS_MYSQL__DATABASE
  EMOBASE_GENOMICS_ELASTICSEARCH__INDEX_PREFIX EMOBASE_GENOMICS_KEYCLOAK__DEV_BYPASS_AUTH
  KEYCLOAK_PUBLIC_URL KEYCLOAK_INTERNAL_URL KEYCLOAK_REALM KEYCLOAK_CLIENT_ID
  KEYCLOAK_CLIENT_SECRET KEYCLOAK_ADMIN KEYCLOAK_ADMIN_PASSWORD
  COCO_USERNAME COCO_PASSWORD AUTH_SECRET MYSQL_ROOT_PASSWORD
  EMOBASE_GENOMICS_IMAGE EMOBASE_PORTAL_WEB_IMAGE
  EMOBASE_GENOMICS_DIR EMOBASE_PORTAL_WEB_DIR
)

COMPOSE_FILES=(-f "$PORTAL_DIR/compose.yml")
if [[ "$LOCAL_IMAGES" == "1" ]]; then
  COMPOSE_FILES+=(-f "$PORTAL_DIR/compose.local.yml")
fi
COMPOSE_FILES+=(-f "$E2E_DIR/compose.e2e.yml")

WITH_KEYCLOAK="${E2E_WITH_KEYCLOAK:-0}"

compose() {
  local env_args=() name
  for name in "${COMPOSE_ENV_UNSET[@]}"; do
    env_args+=(-u "$name")
  done
  if [[ "$WITH_KEYCLOAK" == "1" ]]; then
    env "${env_args[@]}" COMPOSE_ANSI=never docker compose \
      --profile keycloak \
      -p "$PROJECT" \
      --env-file "$ENV_FILE" \
      "${COMPOSE_FILES[@]}" "$@"
  else
    env "${env_args[@]}" COMPOSE_ANSI=never docker compose \
      -p "$PROJECT" \
      --env-file "$ENV_FILE" \
      "${COMPOSE_FILES[@]}" "$@"
  fi
}

remove_work_dir() {
  [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]] || return 0
  rm -rf "$WORK_DIR" 2>/dev/null && return 0
  # Containers run as root and create root-owned files in the bind-mounted
  # uploads dir; remove them from inside a throwaway container.
  docker run --rm -v "$WORK_DIR:/work" --entrypoint sh mysql:8.0 \
    -c 'find /work -mindepth 1 -delete' >/dev/null 2>&1 || true
  rm -rf "$WORK_DIR" 2>/dev/null || true
  if [[ -d "$WORK_DIR" ]]; then
    echo "E2E: could not fully remove $WORK_DIR" >&2
  fi
}

cleanup() {
  local code=$?
  set +e
  if [[ $code -ne 0 && -n "${ENV_FILE:-}" && -f "$ENV_FILE" ]]; then
    local log_dir="${TMPDIR:-/tmp}/emobase-e2e-logs-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$log_dir"
    compose ps >"$log_dir/ps.txt" 2>&1
    compose logs --no-color >"$log_dir/compose.log" 2>&1
    if [[ -d "${PUBLIC_DATA_DIR:-}/emobase-genomics" ]]; then
      cp -R "$PUBLIC_DATA_DIR/emobase-genomics" "$log_dir/public-emobase-genomics" 2>/dev/null
    fi
    echo "E2E: failed; logs saved in $log_dir" >&2
  fi
  if [[ -n "${NETWORK:-}" ]]; then
    compose down -v --remove-orphans --timeout 10 >/dev/null 2>&1
    docker network rm "$NETWORK" >/dev/null 2>&1
  fi
  remove_work_dir
  return "$code"
}
trap cleanup EXIT

echo "E2E: project=$PROJECT base=$BASE_URL blast_image=${BLAST_IMAGE:-<compose.yml default>} local_images=$LOCAL_IMAGES"
docker network create "$NETWORK" >/dev/null

if [[ "$LOCAL_IMAGES" == "1" ]]; then
  echo "E2E: building local genomics and portal-web images..."
  compose build genomicsservice fe
fi

echo "E2E: starting mysql and elasticsearch..."
compose up -d --wait --wait-timeout 180 mysql elasticsearch

echo "E2E: running migrations and JBrowse2 setup..."
compose --profile update run --rm migrate-genomics-db
compose --profile update run --rm migrate-genomics-es
compose --profile setup run --rm setup-jbrowse2-web

echo "E2E: starting portal stack..."
compose up -d --wait --wait-timeout 240

for _ in $(seq 1 60); do
  if curl -fsS -m 3 "$BASE_URL/api/genomicsservice/v1/health" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
curl -fsS -m 5 "$BASE_URL/api/genomicsservice/v1/health" >/dev/null || fatal "genomics API did not become healthy"

echo "E2E: running tests..."
E2E_BASE_URL="$BASE_URL" \
E2E_COMPOSE_PROJECT="$PROJECT" \
E2E_PORTAL_DIR="$PORTAL_DIR" \
E2E_E2E_DIR="$E2E_DIR" \
E2E_ENV_FILE="$ENV_FILE" \
E2E_LOCAL_IMAGES="$LOCAL_IMAGES" \
python3 "$E2E_DIR/tests/e2e.py"
