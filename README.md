# SENTINEL

**Multi-agent AI development framework**

SENTINEL is a multi-agent system where specialized AI agents plan, build, review, and document software autonomously — coordinated through a merit-based trust framework that controls how much autonomy each agent is granted based on its track record.

The system is being built by the agents themselves. The commit history is the proof.

---

## Agents

| Agent | Role | Model |
|-------|------|-------|
| COORDINATOR | Task intake, routing, health monitoring | qwen2.5:14b |
| SAGE | Architecture, planning, failure diagnosis | gpt-oss:20b |
| FIXER | Code implementation, debugging, refactoring | qwen3-coder:30b-a3b |
| SCRIBE | Documentation, changelogs, knowledge base | qwen3:30b-a3b |
| WATCHER | World intelligence ingestion, research queue | llama3.1:8b |

Every task moves through a fixed lifecycle: `INTAKE → CLASSIFY → PLAN → EXECUTE → REVIEW → CLOSE`. No skipping. Agents earn autonomy through demonstrated competence — trust floors are enforced at the database constraint level and cannot be overridden by application bugs.

---

## Status

| Milestone | Status |
|-----------|--------|
| M0 — Foundation (schema + Docker) | ✅ In progress |
| M1 — Observability (Langfuse + LiteLLM) | ⏳ |
| M2 — COORDINATOR live (ARQ worker) | ⏳ |
| M3 — WATCHER live (6-hour ingestion cycle) | ⏳ |
| M4 — Full task lifecycle end to end | ⏳ |
| M5 — Financial research vertical | ⏳ |
| M6 — Code intelligence layer (AXON) | ⏳ |
| M7 — Workflow automation (n8n) | ⏳ |
| M8 — Customer-facing demo (Dify) | ⏳ |

---

## Stack

- **Backend:** FastAPI + PostgreSQL 16
- **Agent orchestration:** ARQ (async task queue)
- **Model routing:** LiteLLM
- **Observability:** Langfuse
- **Local inference:** Ollama + ROCm
- **Multi-tenancy:** PostgreSQL Row-Level Security

---

## Getting Started (M0)

**Prerequisites:** Docker and Docker Compose installed.

```bash
git clone https://github.com/<your-handle>/sentinel.git
cd sentinel

# Copy and configure environment
cp .env.example .env
# Edit .env — set POSTGRES_PASSWORD at minimum

# Start the database (schema applied automatically on first run)
docker compose up -d

# Verify schema deployed
docker exec sentinel_db psql -U sentinel -d sentinel -c "\dt"
```

You should see all 16 tables. That's M0 complete.

---

## Environment Variables

Copy `.env.example` to `.env` before running.

| Variable | Description | Default |
|----------|-------------|---------|
| `POSTGRES_PASSWORD` | Database password | `changeme` — **change this** |

---

## Architecture

SENTINEL runs on a single machine (Nobara Linux, Ryzen 9950X3D, 64GB RAM, RX 9070 XT).

Two agents stay resident in memory at all times (COORDINATOR + WATCHER). Specialist agents (SAGE, FIXER, SCRIBE) swap in sequentially as tasks demand. This keeps peak memory usage well within 64GB while keeping all models near the 16GB VRAM threshold for full GPU inference via ROCm.

---

## License

TBD
