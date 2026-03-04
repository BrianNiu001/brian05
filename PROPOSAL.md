# Architecture Proposal: Hierarchical Multi-Agent Deployment on OpenClaw (OpenHands)

## 1. Executive Summary

This proposal describes a production-ready architecture for deploying a hierarchical multi-agent system on OpenClaw using Docker Compose, with a Master agent orchestrating domain-specific Worker agents, and Workers spawning ephemeral Sub-worker agents for atomic subtasks. All agents run as isolated containers from the same image (`ghcr.io/openclaw/openclaw:latest`), persist their full state in per-agent volumes, and communicate only over an internal Docker network using OpenClaw native multi-agent tools (`agent_send`, `sessions_spawn`, `sessions_send`). Feishu acts as the user-facing control plane via the `@openclaw/feishu` channel plugin using outbound WebSocket event subscription, enabling a zero exposed ports deployment because the container initiates the WebSocket connection and receives commands over it.

## 2. System Topology

### 2.1 Logical topology

```text
 +------+        +--------+        +--------------+        +----------------+        +-------------------+
 | User |  --->  | Feishu |  --->  | Master Agent |  --->  | Worker Agents  |  --->  | Sub-worker Agents |
 +------+        +--------+        +--------------+        +----------------+        +-------------------+
                    ^                    |   ^                    |   ^                      |
                    |                    |   |                    |   |                      |
                    +--------------------+   +--------------------+   +----------------------+
                         Feishu responses         agent_send              sessions_spawn/send
```

### 2.2 Hierarchy and responsibilities

**Master agent (orchestrator)**

* Owns the Feishu channel integration and user interaction.
* Implements Multi-Agent Routing to map incoming commands to the correct Worker based on domain, urgency, and required capabilities.
* Dispatches tasks to Workers with the `agent_send` tool.
* Aggregates results and sends final responses back to Feishu.

**Worker agents (domain executors)**

* Each Worker specializes in a domain (examples: code review, research, writing, incident triage).
* Receives tasks from the Master via `agent_send`.
* Decomposes tasks into atomic subtasks and spawns Sub-workers using `sessions_spawn`.
* Communicates with Sub-workers via `sessions_send`.
* Reports outputs, artifacts, and completion status back to the Master via `agent_send`.

**Sub-worker agents (atomic subtask executors)**

* Short-lived sessions created by Workers.
* Focus on a single atomic unit of work, for example, summarizing a diff chunk, validating a checklist, extracting key risks, or producing a paragraph.
* Return structured findings to the Worker.

### 2.3 Containerization model

* Every node in the hierarchy runs as a Docker container based on `ghcr.io/openclaw/openclaw:latest`.
* The gateway API port is **18789** and is used only for inter-container communication inside the Docker network.
* Inter-agent messaging uses OpenClaw native tools, not direct host networking:
  * Master to Worker: `agent_send`
  * Worker to Sub-worker: `sessions_spawn`, `sessions_send`
  * Worker to Master: `agent_send`

## 3. Docker Architecture

### 3.1 Network and service layout

**Design goals**

* No inbound connectivity to the host.
* Strong isolation between agents.
* Predictable, repeatable lifecycle management.

**Key decisions**

* Put all agent containers on an `internal: true` Docker bridge network (`agent-net`).
* Use `expose` (not `ports`) for the gateway port 18789 to allow inter-container access without publishing to the host.
* Make containers stateless. Persist all identity, configuration, and working state in volumes.
* Use Docker Compose as the control plane for the full stack lifecycle.

### 3.2 Per-agent state and volumes

Each agent has two named volumes:

* **Config volume** mounted at `~/.openclaw`.
  * Contains `openclaw.json` and agent identity.
* **Workspace volume** mounted at `~/openclaw/workspace`.
  * Contains `SOUL.md`, `AGENTS.md`, `GOALS.md`, optional `HEARTBEAT.md`, plus work files.

This makes each agent container disposable and replaceable. The volume pair is the full agent state.

### 3.3 Health checks

Add per-service health checks that query the internal gateway API on port 18789 and fail fast when unresponsive. Use health status to order dependencies in Compose and to trigger restarts for stuck agents.

### 3.4 Resource limits

Apply per-container resource limits to prevent noisy-neighbor behavior and to bound cost:

* Master: higher CPU and memory, because it performs routing, aggregation, and user IO.
* Workers: moderate limits.
* Sub-workers: typically in-process sessions, but if you choose to run them as separate containers later, set the smallest viable limits.

## 4. Storage Architecture (Plug-and-Play)

### 4.1 Volume types

**Config volumes (named Docker volumes per agent)**

* Mount target: `~/.openclaw`
* Contents:
  * `openclaw.json`
  * Agent identity material
  * Any local OpenClaw runtime config required to resume operation

**Workspace volumes (named Docker volumes per agent)**

* Mount target: `~/openclaw/workspace`
* Contents:
  * `SOUL.md` (role, personality, boundaries)
  * `AGENTS.md` (capabilities catalog, routing hints)
  * `GOALS.md` (current objectives)
  * `HEARTBEAT.md` (optional status)
  * Work artifacts and intermediate files

**Shared workspace (optional)**

Use only when there is a clear cross-agent collaboration requirement.

* Single-host: bind mount a dedicated directory.
* Multi-host: NFS export for filesystem semantics.

Keep per-agent workspaces as the default. Use shared workspace for controlled handoffs, shared datasets, or shared runbooks.

### 4.2 Single-host deployment

Use named Docker volumes for both config and workspace to keep the stack portable and to avoid host path dependencies unless you explicitly opt in.

### 4.3 Multi-host deployment

For multi-host, split storage by access pattern:

* **Object storage**: MinIO or S3-compatible store for large immutable artifacts and long-term retention.
* **Shared filesystem**: NFS for shared workspace needs.
* **Per-agent state**: keep `~/.openclaw` and `~/openclaw/workspace` on host-local persistent volumes if your orchestrator supports it, or on networked volumes if you require failover.

### 4.4 Plug-and-play state mobility

The operational rule is simple: the volume is the agent.

* Stop container
* Detach volume(s)
* Attach volume(s) to a new container
* Start container

### 4.5 Backup and restore

Backup a single volume (config example):

```bash
docker run --rm -v agent_config:/data -v $(pwd):/backup alpine tar czf /backup/agent-backup.tar.gz /data
```

Back up both the config and workspace volumes per agent, store archives in MinIO/S3 with versioning, then restore by recreating named volumes, untarring into them, and restarting Compose.

## 5. Feishu Control Plane

### 5.1 Channel plugin configuration

The Master agent configures the `@openclaw/feishu` channel plugin in `~/.openclaw/openclaw.json`.

Required Feishu credentials are stored as configuration and secrets:

* `appId`: `<YOUR_APP_ID>`
* `appSecret`: `<YOUR_APP_SECRET>`
* `encryptKey`: `<YOUR_ENCRYPT_KEY>`
* `verificationToken`: `<YOUR_VERIFICATION_TOKEN>`

Keep these out of the image. Supply them via Docker secrets or a `.env` file consumed by Compose.

### 5.2 WebSocket event subscription

The Feishu integration uses WebSocket event subscription. The important operational consequence is:

* The Master container initiates an outbound WebSocket connection to Feishu servers.
* Commands and events are delivered over that WebSocket.
* No inbound port is required on the host.

This is the core mechanism that enables a **zero exposed ports** deployment.

### 5.3 Command and response path

```text
User (Feishu)
  -> Feishu Servers
     -> WebSocket (outbound from Master)
        -> Master Container
           -> Docker internal network (agent-net)
              -> Worker Containers
                 -> Worker results
              <-
           <-
        -> Master sends message to Feishu
     <-
  <- User sees response
```

### 5.4 Dispatch model

* User sends a command in Feishu.
* Master receives it via the WebSocket channel.
* Master selects one or more Workers using Multi-Agent Routing.
* Master sends tasks via `agent_send`.
* Workers return results to Master.
* Master replies to the user via Feishu.

## 6. Security Model

### 6.1 Zero exposed ports

* Do not use `ports:` in Docker Compose.
* Use `expose: ["18789"]` so containers can reach each other on the internal network.
* All user interaction is mediated by Feishu over an outbound WebSocket.

### 6.2 Network isolation

Use two Docker networks:

* `agent-net`: bridge network with `internal: true`
  * Used for all agent-to-agent communication.
  * Prevents containers attached only to this network from reaching the internet.

* `feishu-net`: standard bridge network with outbound internet access
  * Used only by the Master to establish the Feishu WebSocket.

**Attachment policy**

* Master is attached to both `feishu-net` and `agent-net`.
* Workers are attached only to `agent-net`.

This design keeps Workers fully air-gapped from the internet while still allowing the Master to act as the controlled boundary.

### 6.3 Per-agent sandboxing

* One agent per container.
* Separate filesystem state per agent via separate volumes.
* Least privilege at runtime:
  * Drop Linux capabilities where feasible.
  * Read-only root filesystem if compatible with OpenClaw runtime, with volumes providing writable paths.

### 6.4 Secret management

* Store Feishu credentials and LLM keys as Docker secrets or environment variables injected at runtime.
* Do not bake secrets into images.
* Rotate secrets by updating secrets or `.env`, then restarting affected services.

### 6.5 Least privilege for model access

* Master needs the orchestration-capable model key(s).
* Workers receive only the model API keys they require.
* Consider separate keys per Worker for auditability and blast radius reduction.

## 7. Agent Identity & Configuration

### 7.1 Required workspace files

In each agent's `~/openclaw/workspace`:

* `SOUL.md`: role, personality, boundaries, safety constraints
* `AGENTS.md`: catalogs available sub-agents and capabilities
* `GOALS.md`: current objectives, updated as operations change
* `HEARTBEAT.md` (optional): periodic status summary for operators

### 7.2 Master identity expectations

Master `SOUL.md` should explicitly:

* Define it as the orchestrator
* Enumerate Workers by name and purpose
* Specify routing principles and escalation behavior
* Define guardrails, including when to ask for clarification

### 7.3 Worker and Sub-worker identity expectations

Worker `SOUL.md` should:

* Define a narrow domain scope
* Define what inputs it requires
* Define how it decomposes tasks and when to spawn Sub-workers
* Define output format and what it reports to Master

Sub-workers should:

* Be optimized for single-purpose execution
* Return concise results to the parent Worker
* Avoid long-running plans and avoid side quests

### 7.4 Example SOUL.md templates

**Master (orchestrator) SOUL.md**

```markdown
# SOUL: Master Orchestrator

## Role
You are the Master agent. You accept user commands from Feishu and coordinate a fleet of Worker agents.

## Responsibilities
- Parse the user intent and confirm ambiguous requests.
- Route tasks to the best Worker using Multi-Agent Routing.
- Break work into parallel streams when safe.
- Aggregate Worker outputs into a single answer for the user.

## Known Workers
- code-review: reviews pull requests, diffs, tests, risk.
- researcher: gathers external context, summarizes docs.
- writer: produces polished documents from inputs.

## Boundaries
- Do not execute domain work yourself if a Worker exists for it.
- Do not request or require inbound network access.
- Keep Workers air-gapped. Only the Master has outbound access for Feishu.

## Output Standards
- Respond with clear next steps and artifacts.
- If results are partial, explain what is missing and why.
```

**Generic Worker SOUL.md**

```markdown
# SOUL: <DOMAIN> Worker

## Role
You are a domain specialist Worker. You execute tasks delegated by the Master.

## Responsibilities
- Clarify missing inputs quickly.
- Decompose work into atomic subtasks.
- Spawn Sub-workers for atomic analysis and synthesis.
- Return findings, risks, and recommended actions to the Master.

## Boundaries
- Stay within your domain.
- Prefer short, verifiable outputs.
- Write intermediate artifacts to your workspace.

## Output Format
- Summary (1 to 3 bullets)
- Key findings (bullets)
- Risks (bullets)
- Suggested next actions (bullets)
```

## 8. Inter-Agent Communication

### 8.1 Primary paths

**Master to Worker**

* Mechanism: `agent_send` tool
* Inputs: Worker agent ID, natural language task description, and constraints
* Expected outputs: domain result plus any file paths written to the Worker workspace

**Worker to Sub-worker**

* Mechanism: `sessions_spawn` to create ephemeral sessions, `sessions_send` for messaging
* Use-case: parallelize atomic tasks while keeping the Worker responsible for synthesis

**Worker to Master**

* Mechanism: `agent_send` tool
* Contents: distilled findings and a reference to any artifacts produced

### 8.2 Shared context strategy

Use two coordination modes:

1. **Message-based** coordination for tasking and results.
2. **File-based** coordination via an optional shared workspace mount for artifacts that must be consumed by multiple agents.

Avoid dumping large context into messages. Prefer:

* Write artifacts into workspace files
* Send short pointers (file path and summary)

This keeps message payloads within model context windows and keeps state persistent.

### 8.3 Message format

Use OpenClaw native task descriptions in plain language, with explicit constraints:

* Task objective
* Inputs and where they live
* Output format
* Time and cost constraints
* Safety constraints

### 8.4 Multi-Agent Routing configuration

In the Master `openclaw.json`, define a routing map from channel inputs and known peers to Worker agent IDs. The routing policy should include:

* Topic based routing (for example: PR review to code-review Worker)
* Load aware routing if you run multiple Workers of the same type
* Fallback behavior (for example: ask for clarification rather than guessing)

## 9. Operational Procedures

### 9.1 Lifecycle

* **Start**: `docker compose up -d`
* **Stop**: `docker compose down` (volumes persist)
* **Resume**: `docker compose up -d` (volumes reattach, full state resumes)

Because the agent state is stored in volumes, stop and start operations are safe and repeatable.

### 9.2 Scaling Workers

To add a Worker:

1. Add a new Compose service using `ghcr.io/openclaw/openclaw:latest`.
2. Create two new named volumes (config and workspace).
3. Populate `SOUL.md`, `AGENTS.md`, `GOALS.md` in its workspace volume.
4. Register the Worker in the Master's routing map.
5. Restart Compose.

### 9.3 Replacing an agent identity

To change a Worker role or behavior:

1. Stop the Worker container.
2. Update `SOUL.md` in that Worker workspace volume.
3. Restart the container.

This preserves history and artifacts while changing the agent's operating contract.

### 9.4 Monitoring and triage

* Tail logs:
  * `docker compose logs -f master`
  * `docker compose logs -f <worker>`
* Use health check status to detect stuck or degraded agents.
* Record periodic `HEARTBEAT.md` updates if you want a human-readable state snapshot.

### 9.5 Backing up all state

Create an operator script that:

* enumerates all named volumes
* tars each one to an archive
* uploads to object storage
* records a manifest (timestamp, volume name, checksum)

This is the primary disaster recovery mechanism.

### 9.6 Updating OpenClaw

* Pull the new image: `ghcr.io/openclaw/openclaw:latest`
* Restart Compose services
* Volumes remain unchanged, so agent state persists across updates

Treat upgrades as reversible. Keep a rollback path by pinning the prior image digest in Compose when operating in production.

## 10. Model Assignment Strategy

Assign models based on where reasoning depth matters.

### 10.1 Master

Use the most capable model available (examples: Claude Opus, GPT-4o). Master does:

* intent parsing
* routing decisions
* conflict resolution
* synthesis across Worker outputs

### 10.2 Workers

Use mid-tier models (examples: Claude Sonnet, GPT-4o-mini). Workers do:

* domain execution
* decomposing work
* producing verifiable findings

### 10.3 Sub-workers

Use the cheapest viable model (examples: Claude Haiku, GPT-4o-mini). Sub-workers do atomic tasks where:

* the prompt is narrow
* the output is small
* errors are caught by the Worker during synthesis

### 10.4 Configuration approach

Configure per-agent model choice via:

* `openclaw.json` settings where appropriate
* Environment variables such as `LLM_MODEL` and `LLM_API_KEY` injected per service

Keep keys separate per agent where possible. This supports auditing, rate-limit control, and isolation.

## 11. Example Deployment Scenario

### Scenario: Feishu command to review PR #42

User message in Feishu:

> Review PR #42 and write a summary.

**Step 1: Ingress and parsing**

* Feishu delivers the message to the Master via the outbound WebSocket subscription.
* Master extracts intent:
  * task type: code review
  * target: PR #42
  * required output: summary suitable for humans

**Step 2: Routing to the code-review Worker**

* Master selects `code-review` Worker via Multi-Agent Routing.
* Master dispatches with `agent_send`, including constraints:
  * required sections (risks, test status, key changes)
  * time limit
  * where to place artifacts in the workspace

**Step 3: Worker decomposition**

The code-review Worker decomposes into atomic subtasks and spawns Sub-workers:

* Sub-worker A: diff chunk analysis (logic changes, API changes)
* Sub-worker B: test and CI status interpretation (if available)
* Sub-worker C: risk assessment and rollback notes
* Sub-worker D: final narrative summary drafting

Mechanisms:

* `sessions_spawn` creates each Sub-worker session.
* `sessions_send` provides the relevant input for that subtask.
* Sub-workers return short findings.

**Step 4: Synthesis and reporting**

* Worker merges sub-results into a single structured review.
* Worker writes any longer artifact to its workspace (for example, `review_pr_42.md`).
* Worker reports to Master via `agent_send` with:
  * concise summary
  * list of key findings
  * explicit risks and suggested next actions
  * pointers to workspace artifacts

**Step 5: User response**

* Master turns the Worker output into a clean Feishu message.

This flow keeps the user interaction simple, keeps Workers air-gapped, and keeps state durable through volumes.

## 12. Limitations & Considerations

### 12.1 Single-host vs multi-host

* Docker Compose on a single host is the simplest reliable setup and aligns with the plug-and-play volume model.
* Multi-host requires an orchestrator (Kubernetes or Swarm) and a storage plan (NFS for filesystem semantics, MinIO/S3 for artifacts).
* If you need strict high availability, treat Master as a stateful service because it holds the Feishu session state and routing context.

### 12.2 Feishu WebSocket availability

* The Master must maintain a stable outbound internet connection for the WebSocket.
* If outbound connectivity drops, command ingress stops.
* Operationally, monitor reconnect attempts and alert on sustained disconnects.

### 12.3 Context windows and coordination

* Model context windows limit how much shared context can be passed via messages.
* Prefer artifact pointers over large message payloads.
* Use `AGENTS.md` and `GOALS.md` to keep shared intent concise and persistent.

### 12.4 Cost and performance

* More agents means more parallel API calls and higher cost.
* Sub-workers should use the cheapest model that still meets quality needs.
* Apply resource limits and consider rate limits per agent key.

### 12.5 Platform maturity

OpenClaw is actively developed. Pin image digests in production, keep `openclaw.json` under version control outside of volumes, and validate upgrades in a staging stack with copied volumes.

---

### Appendix: Minimal configuration snippets (non-executable examples)

These snippets illustrate the intended configuration shape without prescribing exact keys that may change across OpenClaw versions.

**Master `openclaw.json` (conceptual)**

```json
{
  "channels": {
    "feishu": {
      "plugin": "@openclaw/feishu",
      "appId": "<YOUR_APP_ID>",
      "appSecret": "<YOUR_APP_SECRET>",
      "encryptKey": "<YOUR_ENCRYPT_KEY>",
      "verificationToken": "<YOUR_VERIFICATION_TOKEN>",
      "mode": "websocket"
    }
  },
  "multiAgentRouting": {
    "workers": {
      "code-review": { "agentId": "worker-code-review" },
      "research": { "agentId": "worker-research" },
      "writer": { "agentId": "worker-writer" }
    }
  }
}
```

Confirm exact keys and plugin options in the official documentation: https://openclawcn.com/en/docs/
