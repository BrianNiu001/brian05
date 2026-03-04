# AGENTS.md — Claw Fleet Manager

## What This Repo Is

A **general-purpose fleet management framework** for deploying isolated groups of OpenClaw multi-agent containers. One YAML file defines a "purpose" (a team of agents with roles, routing, and infrastructure), and the `claw` CLI generates all Docker Compose configs, SOUL files, and routing — then deploys it.

The framework is purpose-agnostic. The sample purposes in `purposes/` validate the framework and serve as templates.

---

## Architecture: Two Layers

### Layer 1: General Framework (the reusable core)

Everything a purpose needs to become a running fleet. **Never contains purpose-specific logic.**

```
claw                          # CLI — deploy/stop/start/destroy/scale/backup/restore
lib/
  generate.sh                 # Reads purpose YAML → generates docker-compose.yml + configs
  scale.sh                    # Dynamic worker add/remove on a running deployment
  test.sh                     # Layer 2 smoke test — dependency checks, deploy, healthcheck, teardown
templates/
  docker-compose.tpl.yml      # Reference compose structure
  openclaw.tpl.json           # OpenClaw config template (channels, routing)
  soul-master.tpl.md          # Master SOUL template (fleet mgmt, memory broker, worker directory)
  soul-worker.tpl.md          # Worker SOUL template (role context, memory participation)
.gitignore                    # Excludes deployments/ and backups/
```

**What the framework handles:**
- Purpose YAML → Docker Compose generation (networks, volumes, services, health checks)
- Per-worker SOUL.md rendering from templates
- Master routing config (openclaw.json with multi-agent routes + keywords)
- Feishu channel wiring
- Resource limits (CPU, memory per service)
- Named volumes for stateless containers with persistent storage
- Custom images via `build:` field (for workers needing extra tooling)
- Extra volumes, networks, env vars per worker
- Dynamic scaling (add/remove workers at runtime)
- Backup/restore of all volumes
- Multi-group isolation (each purpose gets its own network namespace + volume prefix)
- **Master fleet management** — Docker socket access for worker health monitoring, restart, and volume backup/restore
- **Cross-worker memory brokering** — shared volume memory bus with master as curator

**What the framework does NOT handle (left to the purpose):**
- What agents do (SOUL content beyond the framework templates)
- Which models to use
- What external services to connect to
- Custom Docker images (defined in purpose, built by framework)

### Layer 2: Purposes (the use-case configs)

Each file in `purposes/` is a standalone team definition. Purposes are the **validation layer** for the framework — every framework feature should be exercisable through a purpose file.

```
purposes/
  example-code-review.yaml    # Simple: 1 master + 2 workers, no custom images, no extra volumes
  example-research.yaml       # Simple: 1 master + 2 workers, minimal config
  dev-ops-loop.yaml           # Complex: custom Docker image (build:), extra volumes,
                              #   per-worker env vars, Docker socket mount, git integration,
                              #   external API credentials (Railway/Vercel/Logfire),
                              #   fleet management, memory brokering
```

**Custom images live alongside purposes:**

```
images/
  coder-worker/               # Custom image for dev-ops-loop's coder worker
    Dockerfile                 # Extends OpenClaw base + installs opencode + git
    entrypoint.sh              # Starts opencode serve, then launches openclaw
```

---

## Purpose YAML Schema

```yaml
name: string                    # Unique identifier, used as Docker project prefix
description: string             # Human-readable description

feishu:                         # Feishu channel config (master only)
  app_id: string
  app_secret: string
  encrypt_key: string
  verification_token: string

extra_networks:                 # Optional additional Docker networks
  <name>:
    internal: bool              # If true, no external access

master:
  model: string                # LLM model identifier
  soul: |                      # Multi-line SOUL content
    ...
  resources:
    cpus: string
    memory: string

workers:
  <worker-name>:
    model: string
    soul: |
      ...
    routing_keywords: [string]  # Keywords for multi-agent routing
    resources:
      cpus: string
      memory: string
    # --- Optional per-worker overrides ---
    build: string               # Path to Dockerfile dir (generates build: + image: in compose)
    image: string               # Custom image (if no build)
    extra_volumes: [string]     # Additional volume mounts
    networks: [string]          # Override default network (default: agents)
    env:                        # Per-worker environment variables
      KEY: value

env:                            # Global env vars (applied to all services)
  KEY: value
```

---

## Framework Capabilities (built into every deployment)

### 1. Worker Fleet Management

The master container automatically receives Docker socket access (`/var/run/docker.sock`) and its project name (`PURPOSE_NAME` env var). The master SOUL template includes instructions for:

- **Health monitoring**: List and inspect worker containers by `com.docker.compose.project` label
- **Worker restart**: Graceful restart with configurable timeout
- **Log collection**: Tail worker logs for diagnosis before/after restarts
- **Volume backup**: Spawn temporary alpine containers to tar worker volumes into the shared volume
- **Volume restore**: Restore worker volumes from backups stored in shared volume

**Security constraint**: The master SOUL explicitly prohibits mounting host paths (`/`, `/etc`, `/home`) in spawned containers — only named Docker volumes are allowed.

**How purposes use this**: The purpose's `master.soul` can add purpose-specific fleet management policies (e.g., "backup coder workspace before every restart", "restart prod-monitor if it hasn't reported in 10 minutes").

### 2. Cross-Worker Memory Brokering

The shared volume (`{purpose-name}-shared`, mounted at `/home/openclaw/shared/`) serves as a structured memory bus:

```
shared/
  memory/
    digest.md              # Curated knowledge base — maintained by master
    worker-reports/        # Raw reports from each worker
      <worker-name>.md     # Append-only log of learnings per worker
    archive/               # Rotated historical digests
```

**Flow**:
1. **Workers report**: After completing significant tasks, workers append learnings to their report file in `worker-reports/`
2. **Master collects**: Master periodically reads all worker reports
3. **Master curates**: Master analyzes reports for patterns, cross-worker insights, stale knowledge → updates `digest.md`
4. **Workers consume**: Workers read `digest.md` at the start of each task for fleet-wide context

**What master curates**: Recurring error patterns, cross-worker correlations (e.g., "tester sees flaky tests" + "coder reports fragile module"), environment quirks, deployment gotchas. Stale entries are archived.

**How purposes use this**: The purpose's `master.soul` can specify what kinds of knowledge to prioritize (e.g., "track deployment timing patterns" for dev-ops-loop, "track source reliability" for research teams).

---

## Framework Features & Which Samples Exercise Them

| Feature | code-review | research | dev-ops-loop |
|---|---|---|---|
| Basic master + workers | ✓ | ✓ | ✓ |
| Feishu channel | ✓ | ✓ | ✓ |
| Routing keywords | ✓ | ✓ | ✓ |
| Resource limits | ✓ | ✓ | ✓ |
| Master fleet management | ✓ | ✓ | ✓ |
| Cross-worker memory broker | ✓ | ✓ | ✓ |
| Custom Docker image (`build:`) | | | ✓ |
| Extra volumes | | | ✓ |
| Docker socket mount (worker) | | | ✓ |
| Per-worker env vars | | | ✓ |
| Global env vars | ✓ | ✓ | ✓ |
| Dynamic scaling | ✓ | ✓ | ✓ |
| Backup/restore | ✓ | ✓ | ✓ |

**Note**: Master fleet management and memory brokering are framework-level — they're injected via SOUL templates into every purpose automatically. The coverage matrix marks them as ✓ for all samples because no purpose-level config is needed.

**Coverage gaps** (framework features not yet exercised by any sample):
- `extra_networks` with `internal: true` — no current sample uses this
- `image:` (custom image without build) — no sample uses a pre-built custom image
- Worker `networks:` override — no sample puts a worker on a non-default network
- Sub-workers (workers spawning sub-workers) — supported by OpenClaw but no sample demonstrates

---

## Generated Output Structure

When `./claw deploy purposes/dev-ops-loop.yaml` runs:

```
deployments/dev-ops-loop/           # gitignored, fully generated
  docker-compose.yml                # Complete compose with all services
  purpose.yaml                      # Copy of source purpose (for scale/backup ops)
  configs/
    master/
      openclaw.json                 # Feishu channel + routing config
      SOUL.md                       # Master soul + fleet mgmt + memory broker + worker directory
    coder/
      SOUL.md                       # Coder soul + operating rules + memory participation
    tester/
      SOUL.md
    prod-monitor/
      SOUL.md
```

---

## CLI Reference

```bash
./claw deploy <purpose-file>                              # Generate + start
./claw stop <purpose-name>                                # Stop (preserve volumes)
./claw start <purpose-name>                               # Resume
./claw destroy <purpose-name>                             # Stop + delete volumes
./claw status [purpose-name]                              # Show running services
./claw logs <purpose-name> [service]                      # Tail logs
./claw scale <purpose-name> add <worker> <model> "<soul>" # Add worker at runtime
./claw scale <purpose-name> remove <worker> [--keep-data] # Remove worker
./claw list                                               # List deployed purposes
./claw backup <purpose-name>                              # Tar all volumes
./claw restore <purpose-name> <backup-dir>                # Restore from backup
./claw test                                               # Run Layer 2 smoke test
```

Dependencies: `bash`, `yq`, `docker` (with compose plugin)

---

## How to Create a New Purpose

1. Copy an example: `cp purposes/example-code-review.yaml purposes/my-purpose.yaml`
2. Edit: set `name`, define `master.soul`, add `workers` with souls and keywords
3. If a worker needs custom tooling: create `images/<worker-name>/Dockerfile`, set `build:` in the purpose
4. Deploy: `./claw deploy purposes/my-purpose.yaml`
5. Check: `./claw status my-purpose`

The framework handles everything else — networking, isolation, config generation, volume management, fleet management, and memory brokering.

---

## Design Principles

- **Stateless containers**: All state lives in named Docker volumes. Containers can be stopped/started/replaced freely.
- **No exposed ports**: Inter-agent communication uses Docker internal networks. Only Feishu webhook (master) needs external access.
- **Purpose isolation**: Each purpose gets its own network namespace and volume prefix. Multiple purposes coexist on the same host without conflict.
- **Plug-and-play storage**: Backup/restore any purpose's volumes. Move between hosts by restoring a backup.
- **Single config, full stack**: One YAML → complete multi-agent deployment. No manual Docker/networking setup.
- **Master as fleet operator**: Master has Docker socket access to monitor, restart, and backup workers autonomously — no human intervention needed for routine fleet health.
- **Collective intelligence**: Workers report learnings, master curates and redistributes — the fleet gets smarter with every cycle.

---

## Sample: dev-ops-loop

The `dev-ops-loop` purpose is the primary validation sample. It exercises the most framework features and implements an autonomous dev-ops cycle:

```
Human (Feishu) → Master → Coder (writes code via OpenCode)
                              ↓
                         Tester (runs tests via Docker)
                              ↓ (green)
                         Coder (commits + pushes to remote)
                              ↓
                         Prod-Monitor (watches Railway / Vercel / Logfire)
                              ↓ (error detected)
                         Coder (fixes) → loop
```

**Workers:**
- **coder**: Custom Docker image with opencode installed. Writes code, commits, pushes on green. Env: `ANTHROPIC_API_KEY`, `GIT_REMOTE_URL`, `GIT_AUTH_TOKEN`
- **tester**: Docker socket access for spinning up test containers. Runs full test suites, reports failures with context.
- **prod-monitor**: Polls Railway (GraphQL), Vercel (REST), Logfire (SQL) for production errors. Env: `RAILWAY_TOKEN`, `VERCEL_TOKEN`, `LOGFIRE_API_KEY`, etc.

**Fleet management in this sample**: Master monitors worker health every 5 minutes, backs up coder workspace before restarts, and reports fleet issues to human via Feishu.

**Memory brokering in this sample**: Master curates deployment timing patterns, recurring error patterns, test flakiness data, and environment quirks (e.g., "Railway deploys take ~90s to propagate", "Logfire errors lag Vercel by ~2 min") into the shared digest.
