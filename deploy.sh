#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
Usage:
  ./deploy.sh <image>
  ./deploy.sh --local <image>
  ./deploy.sh --help

Deploy an image with Docker Compose and roll back if it does not become healthy.
Use --local when the image already exists on this host and must not be pulled.

Environment:
  SERVICE_NAME    Compose service to deploy (default: app)
  DEPLOY_TIMEOUT  Seconds to wait for a healthy container (default: 60)
  POLL_INTERVAL   Seconds between health checks (default: 2)
  HOST_PORT       Host port mapped to container port 8080 (default: 8080)
USAGE
}

error() {
  printf 'Error: %s\n' "$1" >&2
  exit 2
}

positive_integer() {
  [[ "$1" =~ ^[0-9]{1,9}$ ]] && (( 10#$1 > 0 ))
}

MODE="registry"
NEW_IMAGE=""

if (( $# == 1 )) && [[ "$1" == "--help" ]]; then
  usage
  exit 0
elif (( $# == 1 )); then
  NEW_IMAGE="$1"
elif (( $# == 2 )) && [[ "$1" == "--local" ]]; then
  MODE="local"
  NEW_IMAGE="$2"
else
  usage >&2
  exit 2
fi

if [[ -z "$NEW_IMAGE" || "$NEW_IMAGE" == -* || "$NEW_IMAGE" =~ [[:space:]] ]]; then
  error "provide a valid image reference without whitespace"
fi

SERVICE_NAME="${SERVICE_NAME:-app}"
DEPLOY_TIMEOUT="${DEPLOY_TIMEOUT:-60}"
POLL_INTERVAL="${POLL_INTERVAL:-2}"
HOST_PORT="${HOST_PORT:-8080}"

if [[ ! "$SERVICE_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
  error "SERVICE_NAME must start with a letter or digit and contain only letters, digits, dot, underscore, or hyphen"
fi

if ! positive_integer "$DEPLOY_TIMEOUT"; then
  error "DEPLOY_TIMEOUT must be a positive integer"
fi
if ! positive_integer "$POLL_INTERVAL"; then
  error "POLL_INTERVAL must be a positive integer"
fi
DEPLOY_TIMEOUT=$((10#$DEPLOY_TIMEOUT))
POLL_INTERVAL=$((10#$POLL_INTERVAL))

if [[ ! "$HOST_PORT" =~ ^[0-9]{1,5}$ ]] || (( 10#$HOST_PORT < 1 || 10#$HOST_PORT > 65535 )); then
  error "HOST_PORT must be an integer from 1 through 65535"
fi
HOST_PORT=$((10#$HOST_PORT))

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$SCRIPT_DIR"
COMPOSE_FILE="$PROJECT_DIR/compose.yaml"
STATE_FILE="$PROJECT_DIR/.deploy-state"

if [[ ! -f "$COMPOSE_FILE" ]]; then
  error "Compose file not found: $COMPOSE_FILE"
fi
if ! command -v docker >/dev/null 2>&1; then
  error "Docker CLI is not installed or is not on PATH"
fi
if ! docker info >/dev/null 2>&1; then
  error "Docker daemon is unavailable; start Docker and try again"
fi
if ! docker compose version >/dev/null 2>&1; then
  error "Docker Compose v2 is unavailable; install the Docker Compose plugin"
fi

compose_with_image() {
  local image="$1"
  shift
  APP_IMAGE="$image" HOST_PORT="$HOST_PORT" docker compose \
    --project-directory "$PROJECT_DIR" \
    --file "$COMPOSE_FILE" \
    "$@"
}

write_state() {
  local image="$1"
  local temporary_file

  if ! temporary_file="$(mktemp "$PROJECT_DIR/.deploy-state.tmp.XXXXXX")"; then
    printf 'Error: could not create a temporary deployment state file\n' >&2
    return 1
  fi
  if ! printf '%s\n' "$image" > "$temporary_file"; then
    rm -f -- "$temporary_file"
    printf 'Error: could not write deployment state\n' >&2
    return 1
  fi
  if ! mv -f -- "$temporary_file" "$STATE_FILE"; then
    rm -f -- "$temporary_file"
    printf 'Error: could not replace deployment state\n' >&2
    return 1
  fi
}

HEALTH_FAILURE_REASON=""
wait_for_healthy() {
  local image="$1"
  local started_at="$SECONDS"
  local container_id=""
  local health_status=""
  local elapsed=0
  local remaining=0
  local sleep_for=0

  while true; do
    container_id="$(compose_with_image "$image" ps -q "$SERVICE_NAME" 2>/dev/null || true)"
    container_id="${container_id%%$'\n'*}"
    if [[ -z "$container_id" ]]; then
      HEALTH_FAILURE_REASON="the service container was not found"
      return 1
    fi

    health_status="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}missing{{end}}' "$container_id" 2>/dev/null || true)"
    case "$health_status" in
      healthy)
        return 0
        ;;
      unhealthy)
        HEALTH_FAILURE_REASON="Docker reported an unhealthy container"
        return 1
        ;;
      missing|"")
        HEALTH_FAILURE_REASON="the container has no readable Docker health status"
        return 1
        ;;
      starting)
        ;;
      *)
        HEALTH_FAILURE_REASON="Docker returned an unexpected health status: $health_status"
        return 1
        ;;
    esac

    elapsed=$((SECONDS - started_at))
    if (( elapsed >= DEPLOY_TIMEOUT )); then
      HEALTH_FAILURE_REASON="health check timed out after $DEPLOY_TIMEOUT seconds"
      return 1
    fi
    remaining=$((DEPLOY_TIMEOUT - elapsed))
    sleep_for="$POLL_INTERVAL"
    if (( sleep_for > remaining )); then
      sleep_for="$remaining"
    fi
    sleep "$sleep_for"
  done
}

PREVIOUS_STATE_IMAGE=""
PREVIOUS_IMAGE=""
if [[ -f "$STATE_FILE" ]]; then
  PREVIOUS_STATE_IMAGE="$(<"$STATE_FILE")"
  PREVIOUS_IMAGE="$PREVIOUS_STATE_IMAGE"
fi

if [[ -z "$PREVIOUS_IMAGE" ]]; then
  running_container="$(compose_with_image "$NEW_IMAGE" ps -q "$SERVICE_NAME" 2>/dev/null || true)"
  running_container="${running_container%%$'\n'*}"
  if [[ -n "$running_container" ]]; then
    PREVIOUS_IMAGE="$(docker inspect --format '{{.Config.Image}}' "$running_container" 2>/dev/null || true)"
  fi
fi

deployment_failure() {
  local reason="$1"

  printf 'Deployment failed: %s\n' "$reason" >&2
  if [[ -z "$PREVIOUS_IMAGE" ]]; then
    printf 'No previous image is known; stopping and removing the failed service container.\n' >&2
    if compose_with_image "$NEW_IMAGE" rm -sf "$SERVICE_NAME"; then
      printf 'Failed service container removed.\n' >&2
    else
      printf 'Cleanup failed: could not remove the failed service container.\n' >&2
    fi
    return 1
  fi

  printf 'Attempting rollback to %s...\n' "$PREVIOUS_IMAGE" >&2
  if [[ "$MODE" == "local" ]]; then
    if ! docker image inspect "$PREVIOUS_IMAGE" >/dev/null 2>&1; then
      printf 'Rollback failed: previous image is not available locally; --local mode does not pull images.\n' >&2
      return 1
    fi
  elif ! docker image inspect "$PREVIOUS_IMAGE" >/dev/null 2>&1; then
    printf 'Previous image is not available locally; pulling it for rollback...\n' >&2
    if ! compose_with_image "$PREVIOUS_IMAGE" pull "$SERVICE_NAME"; then
      printf 'Rollback failed: could not pull previous image %s.\n' "$PREVIOUS_IMAGE" >&2
      return 1
    fi
  fi

  if ! compose_with_image "$PREVIOUS_IMAGE" up -d --no-deps --force-recreate --pull never "$SERVICE_NAME"; then
    printf 'Rollback failed: Compose could not start %s.\n' "$PREVIOUS_IMAGE" >&2
    return 1
  fi
  if ! wait_for_healthy "$PREVIOUS_IMAGE"; then
    printf 'Rollback failed: previous image did not become healthy (%s).\n' "$HEALTH_FAILURE_REASON" >&2
    return 1
  fi

  if [[ "$PREVIOUS_STATE_IMAGE" != "$PREVIOUS_IMAGE" ]]; then
    if ! write_state "$PREVIOUS_IMAGE"; then
      printf 'Rollback failure: the previous image is healthy, but its state could not be recorded.\n' >&2
      return 1
    fi
  fi
  printf 'Rollback succeeded: %s is healthy.\n' "$PREVIOUS_IMAGE" >&2
  return 1
}

if [[ "$MODE" == "local" ]]; then
  if ! docker image inspect "$NEW_IMAGE" >/dev/null 2>&1; then
    deployment_failure "local image $NEW_IMAGE was not found"
    exit 1
  fi
else
  printf 'Pulling image %s...\n' "$NEW_IMAGE"
  if ! compose_with_image "$NEW_IMAGE" pull "$SERVICE_NAME"; then
    deployment_failure "could not pull image $NEW_IMAGE"
    exit 1
  fi
fi

printf 'Starting %s with image %s...\n' "$SERVICE_NAME" "$NEW_IMAGE"
if ! compose_with_image "$NEW_IMAGE" up -d --no-deps --force-recreate --pull never "$SERVICE_NAME"; then
  deployment_failure "Compose could not start image $NEW_IMAGE"
  exit 1
fi

printf 'Waiting up to %s seconds for a healthy container...\n' "$DEPLOY_TIMEOUT"
if ! wait_for_healthy "$NEW_IMAGE"; then
  deployment_failure "$HEALTH_FAILURE_REASON"
  exit 1
fi

if ! write_state "$NEW_IMAGE"; then
  deployment_failure "the container is healthy, but the new deployment state could not be recorded"
  exit 1
fi

printf 'Deployment succeeded: %s is healthy on host port %s.\n' "$NEW_IMAGE" "$HOST_PORT"

