#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/generate.sh"

require_scale_prereqs() {
  require_cmd yq
  require_cmd docker
}

deployment_dir_for() {
  local purpose_name="$1"
  printf "%s/deployments/%s" "$REPO_ROOT" "$purpose_name"
}

project_name_for() {
  local purpose_name="$1"
  printf "openclaw-%s" "$purpose_name"
}

compose_file_for() {
  local purpose_name="$1"
  printf "%s/docker-compose.yml" "$(deployment_dir_for "$purpose_name")"
}

compose_for() {
  local purpose_name="$1"
  shift
  docker compose \
    --project-name "$(project_name_for "$purpose_name")" \
    --file "$(compose_file_for "$purpose_name")" \
    "$@"
}

scale_add_worker() {
  local purpose_name="$1"
  local worker_name="$2"
  local model="$3"
  local soul="$4"
  local deployment_dir purpose_file

  require_scale_prereqs
  deployment_dir="$(deployment_dir_for "$purpose_name")"
  purpose_file="$deployment_dir/purpose.yaml"

  [ -f "$purpose_file" ] || {
    printf "deployment not found: %s\n" "$purpose_name" >&2
    return 1
  }

  if yq -e ".workers.\"$worker_name\"" "$purpose_file" >/dev/null 2>&1; then
    printf "worker already exists: %s\n" "$worker_name" >&2
    return 1
  fi

  WORKER_NAME="$worker_name" WORKER_MODEL="$model" WORKER_SOUL="$soul" \
    yq -i '
      .workers[strenv(WORKER_NAME)] = {
        "model": strenv(WORKER_MODEL),
        "soul": strenv(WORKER_SOUL),
        "routing_keywords": [strenv(WORKER_NAME)],
        "resources": {
          "cpus": "1.0",
          "memory": "2G"
        }
      }
    ' "$purpose_file"

  generate_deployment "$purpose_file" "$deployment_dir"
  compose_for "$purpose_name" up -d
}

scale_remove_worker() {
  local purpose_name="$1"
  local worker_name="$2"
  local keep_data_flag="${3:-}"
  local deployment_dir purpose_file purpose_value

  require_scale_prereqs
  deployment_dir="$(deployment_dir_for "$purpose_name")"
  purpose_file="$deployment_dir/purpose.yaml"

  [ -f "$purpose_file" ] || {
    printf "deployment not found: %s\n" "$purpose_name" >&2
    return 1
  }

  if ! yq -e ".workers.\"$worker_name\"" "$purpose_file" >/dev/null 2>&1; then
    printf "worker not found: %s\n" "$worker_name" >&2
    return 1
  fi

  compose_for "$purpose_name" stop "$worker_name" || true
  compose_for "$purpose_name" rm -f "$worker_name" || true

  WORKER_NAME="$worker_name" yq -i 'del(.workers[strenv(WORKER_NAME)])' "$purpose_file"

  generate_deployment "$purpose_file" "$deployment_dir"
  compose_for "$purpose_name" up -d --remove-orphans

  if [ "$keep_data_flag" != "--keep-data" ]; then
    purpose_value="$(yq -r '.name' "$purpose_file")"
    docker volume rm \
      "${purpose_value}-${worker_name}-config" \
      "${purpose_value}-${worker_name}-workspace" >/dev/null 2>&1 || true
  fi
}
