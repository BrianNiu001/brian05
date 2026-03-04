#!/usr/bin/env bash
set -euo pipefail

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    printf "missing required command: %s\n" "$1" >&2
    return 1
  }
}

trim() {
  local v="$1"
  v="${v#${v%%[![:space:]]*}}"
  v="${v%${v##*[![:space:]]}}"
  printf "%s" "$v"
}

render_master_soul() {
  local purpose_file="$1"
  local out_file="$2"
  local template_file="$3"
  local master_soul workers_list rendered

  master_soul="$(yq -r '.master.soul // ""' "$purpose_file")"
  workers_list=""

  while IFS=$'\t' read -r worker keywords; do
    [ -n "$worker" ] || continue
    if [ -n "$keywords" ] && [ "$keywords" != "null" ]; then
      workers_list+="- ${worker}: ${keywords}"$'\n'
    else
      workers_list+="- ${worker}"$'\n'
    fi
  done < <(yq -r '.workers | to_entries[] | [.key, ((.value.routing_keywords // []) | join(", "))] | @tsv' "$purpose_file")

  rendered="$(<"$template_file")"
  rendered="${rendered//\{\{SOUL_CONTENT\}\}/$master_soul}"
  rendered="${rendered//\{\{WORKERS_LIST\}\}/$(trim "$workers_list") }"
  printf "%s\n" "${rendered% }" >"$out_file"
}

render_worker_soul() {
  local purpose_file="$1"
  local worker_name="$2"
  local out_file="$3"
  local template_file="$4"
  local soul rendered

  soul="$(yq -r ".workers.\"$worker_name\".soul // \"\"" "$purpose_file")"
  rendered="$(<"$template_file")"
  rendered="${rendered//\{\{WORKER_NAME\}\}/$worker_name}"
  rendered="${rendered//\{\{SOUL_CONTENT\}\}/$soul}"
  printf "%s\n" "$rendered" >"$out_file"
}

render_openclaw_config() {
  local purpose_file="$1"
  local out_file="$2"

  yq -o=json '
    {
      "LLM_MODEL": .master.model,
      "AGENT_MEMORY_ENABLED": "true",
      "DEFAULT_AGENT": "MasterOrchestrator",
      "SECURITY_ANALYZER": "true",
      "channels": {
        "feishu": {
          "plugin": "@openclaw/feishu",
          "appId": .feishu.app_id,
          "appSecret": .feishu.app_secret,
          "encryptKey": .feishu.encrypt_key,
          "verificationToken": .feishu.verification_token
        }
      },
      "multi_agent_routing": {
        "enabled": true,
        "routes": (
          .workers
          | to_entries
          | map({
              "name": (.key + "-tasks"),
              "description": ("Routes tasks to " + .key),
              "target_agent": .key,
              "keywords": (.value.routing_keywords // [])
            })
        )
      }
    }
  ' "$purpose_file" >"$out_file"
}

write_compose_header() {
  local file="$1"
  local purpose_name="$2"
  local purpose_file="$3"
  local network_suffix internal

  cat >"$file" <<EOF
version: "3.8"

name: ${purpose_name}

networks:
  ${purpose_name}-feishu:
    driver: bridge
  ${purpose_name}-agents:
    driver: bridge
    internal: true
EOF

  while IFS=$'\t' read -r network_suffix internal; do
    [ -n "$network_suffix" ] || continue
    cat >>"$file" <<EOF
  ${purpose_name}-${network_suffix}:
    driver: bridge
EOF
    if [ "$internal" = "true" ]; then
      cat >>"$file" <<EOF
    internal: true
EOF
    fi
  done < <(yq -r '.extra_networks // {} | to_entries[] | [.key, ((.value.internal // false)|tostring)] | @tsv' "$purpose_file")

  cat >>"$file" <<EOF

volumes:
  ${purpose_name}-master-config:
  ${purpose_name}-master-workspace:
  ${purpose_name}-shared:
EOF
}

append_compose_worker_volumes() {
  local file="$1"
  local purpose_name="$2"
  local worker_name="$3"

  cat >>"$file" <<EOF
  ${purpose_name}-${worker_name}-config:
  ${purpose_name}-${worker_name}-workspace:
EOF
}

append_compose_master_service() {
  local file="$1"
  local purpose_file="$2"
  local purpose_name="$3"
  local deployment_dir="$4"
  local cpus memory

  cpus="$(yq -r '.master.resources.cpus // "1.0"' "$purpose_file")"
  memory="$(yq -r '.master.resources.memory // "2G"' "$purpose_file")"

  cat >>"$file" <<EOF

services:
  master:
    image: ghcr.io/openclaw/openclaw:latest
    container_name: openclaw-${purpose_name}-master
    networks:
      - ${purpose_name}-feishu
      - ${purpose_name}-agents
    expose:
      - "18789"
    volumes:
      - ${purpose_name}-master-config:/home/openclaw/.openclaw
      - ${purpose_name}-master-workspace:/home/openclaw/workspace
      - ${purpose_name}-shared:/home/openclaw/shared
      - ./configs/master/openclaw.json:/home/openclaw/.openclaw/openclaw.json:ro
      - ./configs/master/SOUL.md:/home/openclaw/.openclaw/SOUL.md:ro
      - /var/run/docker.sock:/var/run/docker.sock
    environment:
      - LLM_MODEL=$(yq -r '.master.model // "anthropic/claude-sonnet-4-20250514"' "$purpose_file")
      - LLM_API_KEY=
      - DOCKER_HOST=unix:///var/run/docker.sock
      - PURPOSE_NAME=${purpose_name}
EOF

  while IFS=$'\t' read -r key value; do
    [ -n "$key" ] || continue
    cat >>"$file" <<EOF
      - ${key}=${value}
EOF
  done < <(yq -r '.env // {} | to_entries[] | [.key, (.value|tostring)] | @tsv' "$purpose_file")

  cat >>"$file" <<EOF
    restart: unless-stopped
    deploy:
      resources:
        limits:
          cpus: "${cpus}"
          memory: ${memory}
    healthcheck:
      test: ["CMD", "curl", "-f", "http://localhost:18789/api/health"]
      interval: 30s
      timeout: 10s
      retries: 3
EOF
}

append_compose_worker_service() {
  local file="$1"
  local purpose_file="$2"
  local purpose_name="$3"
  local deployment_dir="$4"
  local worker_name="$5"
  local model cpus memory network_name extra_volume key value worker_image worker_build

  model="$(yq -r ".workers.\"$worker_name\".model // \"anthropic/claude-haiku-4-20250514\"" "$purpose_file")"
  cpus="$(yq -r ".workers.\"$worker_name\".resources.cpus // \"1.0\"" "$purpose_file")"
  memory="$(yq -r ".workers.\"$worker_name\".resources.memory // \"2G\"" "$purpose_file")"

  worker_image="$(yq -r ".workers.\"$worker_name\".image // \"\"" "$purpose_file")"
  worker_build="$(yq -r ".workers.\"$worker_name\".build // \"\"" "$purpose_file")"

  cat >>"$file" <<EOF

  ${worker_name}:
EOF

  if [ -n "$worker_build" ] && [ "$worker_build" != "null" ]; then
    cat >>"$file" <<EOF
    build: ${worker_build}
    image: openclaw-${purpose_name}-${worker_name}:latest
EOF
  elif [ -n "$worker_image" ] && [ "$worker_image" != "null" ]; then
    cat >>"$file" <<EOF
    image: ${worker_image}
EOF
  else
    cat >>"$file" <<EOF
    image: ghcr.io/openclaw/openclaw:latest
EOF
  fi

  cat >>"$file" <<EOF
    container_name: openclaw-${purpose_name}-${worker_name}
    networks:
EOF

  if [ "$(yq -r ".workers.\"$worker_name\".networks // [] | length" "$purpose_file")" -gt 0 ]; then
    while IFS= read -r network_name; do
      [ -n "$network_name" ] || continue
      cat >>"$file" <<EOF
      - ${purpose_name}-${network_name}
EOF
    done < <(yq -r ".workers.\"$worker_name\".networks // [] | .[]" "$purpose_file")
  else
    cat >>"$file" <<EOF
      - ${purpose_name}-agents
EOF
  fi

  cat >>"$file" <<EOF
    expose:
      - "18789"
    volumes:
      - ${purpose_name}-${worker_name}-config:/home/openclaw/.openclaw
      - ${purpose_name}-${worker_name}-workspace:/home/openclaw/workspace
      - ${purpose_name}-shared:/home/openclaw/shared
      - ./configs/${worker_name}/SOUL.md:/home/openclaw/.openclaw/SOUL.md:ro
EOF

  while IFS= read -r extra_volume; do
    [ -n "$extra_volume" ] || continue
    cat >>"$file" <<EOF
      - ${extra_volume}
EOF
  done < <(yq -r ".workers.\"$worker_name\".extra_volumes // [] | .[]" "$purpose_file")

  cat >>"$file" <<EOF
    environment:
      - LLM_MODEL=${model}
      - LLM_API_KEY=
EOF

  while IFS=$'\t' read -r key value; do
    [ -n "$key" ] || continue
    cat >>"$file" <<EOF
      - ${key}=${value}
EOF
  done < <(yq -r '.env // {} | to_entries[] | [.key, (.value|tostring)] | @tsv' "$purpose_file")

  while IFS=$'\t' read -r key value; do
    [ -n "$key" ] || continue
    cat >>"$file" <<EOF
      - ${key}=${value}
EOF
  done < <(yq -r ".workers.\"$worker_name\".env // {} | to_entries[] | [.key, (.value|tostring)] | @tsv" "$purpose_file")

  cat >>"$file" <<EOF
    restart: unless-stopped
    depends_on:
      master:
        condition: service_healthy
    deploy:
      resources:
        limits:
          cpus: "${cpus}"
          memory: ${memory}
EOF
}

generate_deployment() {
  local purpose_file="$1"
  local output_dir="$2"
  local repo_root templates_dir purpose_name compose_file worker

  require_cmd yq

  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  templates_dir="${repo_root}/templates"

  [ -f "$purpose_file" ] || {
    printf "purpose file not found: %s\n" "$purpose_file" >&2
    return 1
  }

  purpose_name="$(yq -r '.name' "$purpose_file")"
  [ -n "$purpose_name" ] && [ "$purpose_name" != "null" ] || {
    printf "purpose file is missing .name\n" >&2
    return 1
  }

  mkdir -p "$output_dir" "$output_dir/configs/master"
  cp "$purpose_file" "$output_dir/purpose.yaml"

  compose_file="$output_dir/docker-compose.yml"
  write_compose_header "$compose_file" "$purpose_name" "$purpose_file"

  while IFS= read -r worker; do
    [ -n "$worker" ] || continue
    mkdir -p "$output_dir/configs/$worker"
    append_compose_worker_volumes "$compose_file" "$purpose_name" "$worker"
  done < <(yq -r '.workers | keys | .[]' "$purpose_file")

  append_compose_master_service "$compose_file" "$purpose_file" "$purpose_name" "$output_dir"

  while IFS= read -r worker; do
    [ -n "$worker" ] || continue
    append_compose_worker_service "$compose_file" "$purpose_file" "$purpose_name" "$output_dir" "$worker"
  done < <(yq -r '.workers | keys | .[]' "$purpose_file")

  render_openclaw_config "$purpose_file" "$output_dir/configs/master/openclaw.json"
  render_master_soul "$purpose_file" "$output_dir/configs/master/SOUL.md" "$templates_dir/soul-master.tpl.md"

  while IFS= read -r worker; do
    [ -n "$worker" ] || continue
    render_worker_soul "$purpose_file" "$worker" "$output_dir/configs/$worker/SOUL.md" "$templates_dir/soul-worker.tpl.md"
  done < <(yq -r '.workers | keys | .[]' "$purpose_file")
}
