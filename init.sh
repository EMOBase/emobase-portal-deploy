#!/usr/bin/env bash
# Generate a .env file for the EMOBase portal deployment.
#
# Usage:
#   ./init.sh
#   ./init.sh --public-server https://emobase.example.org
#   ./init.sh --public-server https://emobase.example.org --yes
#   ./init.sh --print > .env
#
# The script only writes .env. Starting the stack is documented in README.md
# and the emobase-docs deployment guide.

set -eo pipefail

PASSWORD_LENGTH=24
FORCE=false
YES=false
PRINT=false
LOCAL=false
PUBLIC_SERVER=
HTTP_PORT=
INFRA_DIR=
KEYCLOAK_REALM=
KEYCLOAK_CLIENT_ID=
KEYCLOAK_CLIENT_SECRET=
KEYCLOAK_PUBLIC_URL=
KEYCLOAK_INTERNAL_URL=
KEYCLOAK_ADMIN=
KEYCLOAK_ADMIN_PASSWORD=
COCO_USERNAME=
COCO_PASSWORD=

DEFAULT_HTTP_PORT=9080
DEFAULT_INFRA_DIR="../infra"
DEFAULT_INFRA_NETWORK="emobase-infra"
DEFAULT_KEYCLOAK_REALM="emobase-portal"
DEFAULT_KEYCLOAK_CLIENT_ID="emobase-portal-client"
DEFAULT_KEYCLOAK_INTERNAL_URL="http://keycloak:8080/keycloak"

fatal() {
  >&2 echo "❌ $1"
  exit 1
}

# ask VAR "label" "default" [VALIDATOR] [ERROR]
# Keeps an explicit flag or discovered value; otherwise asks with a default.
# --yes uses the default without prompting. An invalid explicit or default
# value is fatal; an invalid interactive answer is rejected and asked again.
# A non-terminal without --yes aborts.
ask() {
  local var="$1" label="$2" default="$3" validator="${4:-}" error="${5:-Invalid value}" value
  if [[ -n "${!var:-}" ]]; then
    if [[ -n "$validator" ]] && ! "$validator" "${!var}"; then
      fatal "$error"
    fi
    return 0
  fi
  if [[ "$YES" == true ]]; then
    printf -v "$var" '%s' "$default"
    if [[ -n "$validator" ]] && ! "$validator" "$default"; then
      fatal "$error"
    fi
    return 0
  fi
  if [[ ! -t 0 ]]; then
    fatal "Cannot ask for ${label}: stdin is not a terminal. Pass --yes or the matching option."
  fi
  while true; do
    if [[ -n "$default" ]]; then
      read -rp "${label} [${default}]: " value
    else
      read -rp "${label}: " value
    fi
    value="${value:-$default}"
    if [[ -z "$validator" ]] || "$validator" "$value"; then
      printf -v "$var" '%s' "$value"
      return 0
    fi
    >&2 echo "❌ $error"
  done
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

valid_url() {
  local value="$1"
  while [[ "$value" == */ ]]; do
    value="${value%/}"
  done
  [[ "$value" =~ ^https?://[^/]+ ]]
}

valid_keycloak_name() {
  [[ "$1" =~ ^[a-zA-Z0-9_.-]+$ ]]
}

valid_keycloak_url() {
  local value="$1"
  while [[ "$value" == */ ]]; do
    value="${value%/}"
  done
  [[ "$value" =~ ^https?://[^/]+ ]] && [[ "$value" == */keycloak ]]
}

valid_infra_dir() {
  [[ -f "$1/.env" ]]
}

# detect_host_ip prints the address used for the default route. It is the
# server's reachable interface address, not necessarily its internet-facing
# address when the host is behind NAT.
detect_host_ip() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{
    for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }
  }')
  if [[ -z "$ip" ]]; then
    ip=$(hostname -I 2>/dev/null | awk '{
      for (i = 1; i <= NF; i++) if ($i !~ /^127\./) { print $i; exit }
    }')
  fi
  if [[ -z "$ip" ]] && command -v ipconfig >/dev/null 2>&1; then
    ip=$(ipconfig getifaddr en0 2>/dev/null || true)
  fi
  printf '%s\n' "$ip"
}

is_private_ip() {
  [[ "$1" =~ ^10\. ]] || [[ "$1" =~ ^192\.168\. ]] || \
    [[ "$1" =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]]
}

generate_secret_key() {
  length="${1:-32}"
  local key # Needed to avoid pipefail
  key=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$length" || true)
  echo "$key"
}

generate_password() {
  length="${1:-$PASSWORD_LENGTH}"

  upper=$(LC_ALL=C tr -dc 'A-Z' </dev/urandom | head -c1 || true)
  lower=$(LC_ALL=C tr -dc 'a-z' </dev/urandom | head -c1 || true)
  digit=$(LC_ALL=C tr -dc '0-9' </dev/urandom | head -c1 || true)
  # "+" is deliberately excluded: emobase-genomics builds the db:migrate DSN
  # in MySQLMigrateDSN, and golang-migrate's MySQL driver url.QueryUnescape()s
  # that password, turning "+" into a space. The API/workers use a different
  # DSN builder and connect fine, but db:migrate fails with "Access denied".
  symbol=$(LC_ALL=C tr -dc '_=-' </dev/urandom | head -c1 || true)

  rest_length=$((length - 4))
  rest=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$rest_length" || true)

  # Shuffle safely using awk (portable)
  printf "%s\n" "$upper$lower$digit$symbol$rest" | \
    awk 'BEGIN{srand()} {for(i=1;i<=length;i++) a[i]=substr($0,i,1)}
         END{for(i=1;i<=length;i++){j=int(rand()*length)+1; tmp=a[i]; a[i]=a[j]; a[j]=tmp}
             for(i=1;i<=length;i++) printf a[i]; printf "\n"}'
}

# Read a value from a dotenv file without sourcing it.
read_env_value() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 1
  local value
  value=$(grep -E "^${key}=" "$file" | tail -n1 | cut -d= -f2- | tr -d '\r') || return 1
  [[ -n "$value" ]] || return 1
  echo "$value"
}

usage() {
  echo "Usage: $0 [-f|--force] [-p|--print] [-y|--yes] [--local] [--public-server URL] [--http-port PORT] [--infra-dir DIR] [--keycloak-public-url URL] [--keycloak-internal-url URL] [--keycloak-admin USER] [--keycloak-admin-password PASSWORD] [--keycloak-realm NAME] [--keycloak-client-id ID] [--keycloak-client-secret SECRET] [--coco-username USER] [--coco-password PASSWORD]"
  echo "Without options, asks each value in order and shows its default."
  echo "  --public-server    Public URL of the portal (default: http://localhost:<http-port>)"
  echo "  --http-port        Host port for nginx (default: ${DEFAULT_HTTP_PORT})"
  echo "  --infra-dir        infra checkout whose .env holds the shared MySQL"
  echo "                     password and network (default: ${DEFAULT_INFRA_DIR} when present)"
  echo "  --keycloak-public-url"
  echo "                     Browser-facing Keycloak base URL"
  echo "                     (default: \$PUBLIC_SERVER/keycloak)"
  echo "  --keycloak-internal-url"
  echo "                     Container-facing Keycloak base URL"
  echo "                     (default: ${DEFAULT_KEYCLOAK_INTERNAL_URL})"
  echo "  --keycloak-admin   Keycloak admin user (default: admin)"
  echo "  --keycloak-admin-password"
  echo "                     Keycloak admin password (generated when omitted)"
  echo "  --keycloak-realm   Portal realm (default: ${DEFAULT_KEYCLOAK_REALM})"
  echo "  --keycloak-client-id"
  echo "                     Client in the portal realm (default: ${DEFAULT_KEYCLOAK_CLIENT_ID})"
  echo "  --keycloak-client-secret"
  echo "                     Client secret (generated when omitted)"
  echo "  --coco-username    Seed user (default: coco)"
  echo "  --coco-password    Seed user password (generated when omitted)"
  echo "  --local            Use localhost in PUBLIC_SERVER for a local trial"
  echo "  -f, --force        Overwrite an existing .env file"
  echo "  -y, --yes          Use defaults without prompting (secrets are still generated)"
  echo "  -p, --print        Print the generated .env to stdout instead of writing it"
  echo "  -h, --help         Show this help"
}

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --public-server)
      PUBLIC_SERVER="$2"
      shift 2
      ;;
    --http-port)
      HTTP_PORT="$2"
      shift 2
      ;;
    --infra-dir)
      INFRA_DIR="$2"
      shift 2
      ;;
    --keycloak-public-url)
      KEYCLOAK_PUBLIC_URL="$2"
      shift 2
      ;;
    --keycloak-internal-url)
      KEYCLOAK_INTERNAL_URL="$2"
      shift 2
      ;;
    --keycloak-admin)
      KEYCLOAK_ADMIN="$2"
      shift 2
      ;;
    --keycloak-admin-password)
      KEYCLOAK_ADMIN_PASSWORD="$2"
      shift 2
      ;;
    --keycloak-realm)
      KEYCLOAK_REALM="$2"
      shift 2
      ;;
    --keycloak-client-id)
      KEYCLOAK_CLIENT_ID="$2"
      shift 2
      ;;
    --keycloak-client-secret)
      KEYCLOAK_CLIENT_SECRET="$2"
      shift 2
      ;;
    --coco-username)
      COCO_USERNAME="$2"
      shift 2
      ;;
    --coco-password)
      COCO_PASSWORD="$2"
      shift 2
      ;;
    -f|--force)
      FORCE=true
      shift
      ;;
    -y|--yes)
      YES=true
      shift
      ;;
    --local)
      LOCAL=true
      shift
      ;;
    -p|--print)
      PRINT=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      exit 1
      ;;
  esac
done

if [[ "$PRINT" != true ]]; then
  if [[ -f .env ]] && [[ "$FORCE" != true ]]; then
    echo "⚠️  .env file already exists. Use -f to overwrite."
    exit 1
  fi
fi

# Ask for inputs
ask HTTP_PORT "🔌 Host port for nginx" "$DEFAULT_HTTP_PORT" \
  valid_port "HTTP_PORT must be a number between 1 and 65535"

default_public="http://localhost:${HTTP_PORT}"
if [[ "$LOCAL" != true ]]; then
  host_ip=$(detect_host_ip)
  if [[ -n "$host_ip" ]]; then
    default_public="http://${host_ip}:${HTTP_PORT}"
    if [[ -z "$PUBLIC_SERVER" ]] && is_private_ip "$host_ip"; then
      >&2 echo "⚠️  Detected host address ${host_ip}; use the public IP or domain if this server is behind NAT."
    fi
  fi
fi
if [[ "$LOCAL" == true ]] && [[ -z "$PUBLIC_SERVER" ]]; then
  PUBLIC_SERVER="http://localhost:${HTTP_PORT}"
  >&2 echo "🏠 Local mode: using ${PUBLIC_SERVER}"
fi
ask PUBLIC_SERVER "🌐 Public URL of the portal" "$default_public" \
  valid_url "PUBLIC_SERVER must be a full URL starting with http:// or https://"
while [[ "$PUBLIC_SERVER" == */ ]]; do
  PUBLIC_SERVER="${PUBLIC_SERVER%/}"
done
if [[ "$LOCAL" != true ]] && { [[ "$PUBLIC_SERVER" == *localhost* ]] || [[ "$PUBLIC_SERVER" == *127.0.0.1* ]]; }; then
  >&2 echo "⚠️  PUBLIC_SERVER points at localhost; use a LAN IP or DNS name if another"
  >&2 echo "   machine or container must reach this portal."
fi

# MySQL and the Docker network come from emobase-infra. Keycloak runs in this
# stack; its database is the shared `keycloak` database in infra MySQL.
if [[ -z "$INFRA_DIR" ]] && [[ -f "${DEFAULT_INFRA_DIR}/.env" ]]; then
  INFRA_DIR="$DEFAULT_INFRA_DIR"
fi
ask INFRA_DIR "📁 infra checkout" "$DEFAULT_INFRA_DIR" \
  valid_infra_dir "INFRA_DIR must point at an infra checkout with a .env file; run the infra checkout's init.sh first."

MYSQL_ROOT_PASSWORD=$(read_env_value "$INFRA_DIR/.env" MYSQL_ROOT_PASSWORD || true)
[[ -n "$MYSQL_ROOT_PASSWORD" ]] \
  || fatal "${INFRA_DIR}/.env has no MYSQL_ROOT_PASSWORD; re-run the infra checkout's init.sh."

ask KEYCLOAK_REALM "🔐 Portal Keycloak realm" "$DEFAULT_KEYCLOAK_REALM" \
  valid_keycloak_name "KEYCLOAK_REALM contains invalid characters"
ask KEYCLOAK_CLIENT_ID "🔑 Portal Keycloak client ID" "$DEFAULT_KEYCLOAK_CLIENT_ID" \
  valid_keycloak_name "KEYCLOAK_CLIENT_ID contains invalid characters"
ask COCO_USERNAME "👤 Seed user" "coco"
KEYCLOAK_CLIENT_SECRET="${KEYCLOAK_CLIENT_SECRET:-$(generate_secret_key 32)}"
COCO_PASSWORD="${COCO_PASSWORD:-$(generate_password)}"

# Keycloak is served by the portal nginx at /keycloak, so its public URL is
# derived. Override it only for the external-Keycloak workaround.
KEYCLOAK_PUBLIC_URL="${KEYCLOAK_PUBLIC_URL:-${PUBLIC_SERVER%/}/keycloak}"
valid_keycloak_url "$KEYCLOAK_PUBLIC_URL" \
  || fatal "KEYCLOAK_PUBLIC_URL must be a full URL ending with /keycloak"
KEYCLOAK_PUBLIC_URL="${KEYCLOAK_PUBLIC_URL%/}"
KEYCLOAK_INTERNAL_URL="${KEYCLOAK_INTERNAL_URL:-$DEFAULT_KEYCLOAK_INTERNAL_URL}"
KEYCLOAK_INTERNAL_URL="${KEYCLOAK_INTERNAL_URL%/}"
[[ "$KEYCLOAK_INTERNAL_URL" =~ ^https?://[^/]+ ]] \
  || fatal "KEYCLOAK_INTERNAL_URL must start with http:// or https://"
[[ "$KEYCLOAK_INTERNAL_URL" == */keycloak ]] \
  || fatal "KEYCLOAK_INTERNAL_URL must end with /keycloak"

KEYCLOAK_ADMIN="${KEYCLOAK_ADMIN:-admin}"
KEYCLOAK_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD:-$(generate_password)}"

INFRA_NETWORK=$(read_env_value "$INFRA_DIR/.env" EMOBASE_INFRA_NETWORK || true)
INFRA_NETWORK="${INFRA_NETWORK:-$DEFAULT_INFRA_NETWORK}"

>&2 echo "🔗 Using the shared MySQL password and network from ${INFRA_DIR}/.env"

ENV_CONTENT="# ── Deployment ──────────────────────────────────────────────────────────────
# Public URL of the portal, including protocol and (if non-standard) port.
# For production, put this behind TLS and set PUBLIC_SERVER to the https URL.
PUBLIC_SERVER=${PUBLIC_SERVER}

# Host port for the nginx entrypoint.
HTTP_PORT=${HTTP_PORT}

# Host directory whose contents are published at \$PUBLIC_SERVER/download/.
# emobase-genomics writes uploads to \$PUBLIC_DATA_DIR/emobase-genomics.
PUBLIC_DATA_DIR=./data/public

# JBrowse2 web bundle installed by \`setup-jbrowse2-web\`. It is pinned so setup
# does not depend on the rate-limited GitHub API; override to upgrade or use a
# mirror.
JBROWSE_DOWNLOAD_URL=https://github.com/GMOD/jbrowse-components/releases/download/v4.3.0/jbrowse-web-v4.3.0.zip

# ── Shared infrastructure ───────────────────────────────────────────────────
# MySQL and Elasticsearch run in the shared infra stack. Start it first. This
# stack joins its Docker network; the service names below resolve there.
EMOBASE_INFRA_NETWORK=${INFRA_NETWORK}
EMOBASE_GENOMICS_MYSQL__HOST=mysql
EMOBASE_GENOMICS_MYSQL__PORT=3306
EMOBASE_GENOMICS_MYSQL__USER=root
EMOBASE_GENOMICS_MYSQL__DATABASE=emobase_genomics

# Keycloak runs in this stack. The database is the shared keycloak
# database in infra MySQL. Leave KEYCLOAK_INTERNAL_URL empty to use the public
# URL (for an external Keycloak).
KEYCLOAK_PUBLIC_URL=${KEYCLOAK_PUBLIC_URL}
KEYCLOAK_INTERNAL_URL=${KEYCLOAK_INTERNAL_URL}
KEYCLOAK_ADMIN=${KEYCLOAK_ADMIN}
KEYCLOAK_ADMIN_PASSWORD=${KEYCLOAK_ADMIN_PASSWORD}

# ── EMOBase Genomics ────────────────────────────────────────────────────────
# The portal writes only genomics-* indices in the shared Elasticsearch.
EMOBASE_GENOMICS_ELASTICSEARCH__INDEX_PREFIX=genomics
EMOBASE_GENOMICS_BLAST__DISPLAY_NAME=EMOBase

# Must match the blast service container_name in compose.yml. Workers use it to
# restart SequenceServer after rebuilding BLAST databases.
BLAST_CONTAINER_NAME=emobase-portal-blast

# ── Images ──────────────────────────────────────────────────────────────────
# Published to GitHub Container Registry by GitHub Actions.
#
# \`main\` follows the latest build of the default branch. For a reproducible
# deployment pin an immutable tag instead:
#   * sha-<short>  exact commit build
#   * vX.Y.Z       tagged release
#   * <branch>     latest build of that branch (useful while a feature is
#                  not merged yet)
#
# The multi-species genomics work is merged into the \`dev\` branch. Every push
# to dev publishes :dev automatically. Switch to :main (or a release tag) once
# it is merged into the release branch.
EMOBASE_GENOMICS_IMAGE=ghcr.io/emobase/emobase-genomics:dev
EMOBASE_PORTAL_WEB_IMAGE=ghcr.io/emobase/emobase-portal-web:main

# Local image build instead of pulling from GHCR:
#   docker compose -f compose.yml -f compose.local.yml up -d --build
# Point these at the source checkouts; the defaults assume they sit next to
# this checkout.
# EMOBASE_PORTAL_WEB_DIR=../emobase-portal-web
# EMOBASE_GENOMICS_DIR=../emobase-genomics

# ── Keycloak realm ──────────────────────────────────────────────────────────
# This portal owns its realm and client. Species can join this realm.
KEYCLOAK_REALM=${KEYCLOAK_REALM}
KEYCLOAK_CLIENT_ID=${KEYCLOAK_CLIENT_ID}
KEYCLOAK_CLIENT_SECRET=${KEYCLOAK_CLIENT_SECRET}
COCO_USERNAME=${COCO_USERNAME}
COCO_PASSWORD=${COCO_PASSWORD}

# ── Secrets ─────────────────────────────────────────────────────────────────
# MYSQL_ROOT_PASSWORD is copied from ${INFRA_DIR}/.env. Keycloak uses it for
# the shared keycloak database.
MYSQL_ROOT_PASSWORD=${MYSQL_ROOT_PASSWORD}

# Generated by init.sh. Keep this file private.
AUTH_SECRET=$(generate_secret_key 48)"

if [[ "$PRINT" == true ]]; then
  echo "$ENV_CONTENT"
  exit 0
fi

printf '%s\n' "$ENV_CONTENT" > .env
chmod 600 .env
mkdir -p data/public/emobase-genomics

>&2 echo "✅ .env file generated successfully"
>&2 echo "   Portal URL: ${PUBLIC_SERVER}"
>&2 echo "   nginx port: ${HTTP_PORT}"
>&2 echo "   Realm:      ${KEYCLOAK_REALM} (${KEYCLOAK_CLIENT_ID})"
# When init.sh runs through the CLI, the CLI prints the next step
# (emobase bootstrap). Keep the manual steps for standalone runs so the two
# do not both say "Next:".
if [[ "${EMOBASE_CLI:-}" != "1" ]]; then
  >&2 echo
  >&2 echo "Next:"
  >&2 echo "  1. Make sure emobase-infra is running (docker compose up -d --wait there)."
  >&2 echo "  2. Start Keycloak, then create the portal realm with its origin:"
  >&2 echo "       ../infra/scripts/create-database.sh keycloak"
  >&2 echo "       docker compose up -d --wait keycloak"
  >&2 echo "       ./scripts/create-realm.sh \\"
  >&2 echo "         --realm ${KEYCLOAK_REALM} --origin ${PUBLIC_SERVER} \\"
  >&2 echo "         --client-id ${KEYCLOAK_CLIENT_ID} \\"
  >&2 echo "         --client-secret '${KEYCLOAK_CLIENT_SECRET}' \\"
  >&2 echo "         --coco-username ${COCO_USERNAME} --coco-password '${COCO_PASSWORD}'"
  >&2 echo "  3. Review .env (image tags, secrets)."
  >&2 echo "  4. docker compose --profile '*' pull"
  >&2 echo "  5. docker compose --profile setup run --rm setup-jbrowse2-web"
  >&2 echo "  6. docker compose --profile update run --rm migrate-genomics-db"
  >&2 echo "  7. docker compose --profile update run --rm migrate-genomics-es"
  >&2 echo "  8. docker compose up -d --wait"
  >&2 echo "  9. ./scripts/smoke-test.sh"
  >&2 echo
  >&2 echo "Then deploy the species site with emobase-deploy (see the emobase-docs deployment guide)."
fi
