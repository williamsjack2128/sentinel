-- =============================================================================
-- SENTINEL DATABASE SCHEMA
-- Version: 1.0 | Created: Feb 27, 2026
-- PostgreSQL with Row-Level Security for multi-tenant isolation
-- Retention: Forever (full audit trail)
-- =============================================================================

-- Enable UUID generation
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- =============================================================================
-- SECTION 1: MULTI-TENANT FOUNDATION
-- =============================================================================

CREATE TABLE tenants (
    id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    name        VARCHAR(255) NOT NULL,
    slug        VARCHAR(100) UNIQUE NOT NULL,       -- URL-safe identifier
    plan        VARCHAR(50)  NOT NULL DEFAULT 'free', -- free | pro | enterprise
    is_active   BOOLEAN      NOT NULL DEFAULT true,
    created_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

CREATE TABLE users (
    id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       UUID         NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    email           VARCHAR(255) NOT NULL,
    password_hash   TEXT         NOT NULL,
    role            VARCHAR(50)  NOT NULL DEFAULT 'member', -- owner | admin | member
    is_active       BOOLEAN      NOT NULL DEFAULT true,
    last_login_at   TIMESTAMPTZ,
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    UNIQUE (tenant_id, email)
);

CREATE TABLE jwt_sessions (
    id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    user_id     UUID        NOT NULL REFERENCES users(id)   ON DELETE CASCADE,
    tenant_id   UUID        NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    token_hash  TEXT        NOT NULL UNIQUE,   -- hashed JWT for revocation
    expires_at  TIMESTAMPTZ NOT NULL,
    revoked_at  TIMESTAMPTZ,                   -- NULL = active
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- =============================================================================
-- SECTION 2: AGENT REGISTRY & TRUST SYSTEM
-- =============================================================================

CREATE TYPE agent_name AS ENUM ('COORDINATOR', 'SAGE', 'FIXER', 'SCRIBE', 'WATCHER');

CREATE TABLE agents (
    id          UUID       PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id   UUID       NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    name        agent_name NOT NULL,
    model       VARCHAR(100) NOT NULL,          -- e.g. 'gpt-oss:20b'
    trust_score INTEGER    NOT NULL DEFAULT 0,  -- current score 0-100
    trust_floor INTEGER    NOT NULL,            -- minimum score, never drops below
    is_active   BOOLEAN    NOT NULL DEFAULT true,
    deployed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (tenant_id, name),
    CONSTRAINT trust_score_bounds CHECK (trust_score BETWEEN 0 AND 100),
    CONSTRAINT trust_floor_bounds CHECK (trust_floor BETWEEN 0 AND 100),
    CONSTRAINT score_above_floor   CHECK (trust_score >= trust_floor)
);

-- Default trust floors per agent (enforced at DB constraint level):
-- COORDINATOR: 55 | SAGE: 40 | FIXER: 25 | SCRIBE: 60 | WATCHER: 60

CREATE TYPE trust_event_type AS ENUM (
    'TASK_PASS',            -- +2
    'TASK_PASS_WITH_NOTES', -- +1
    'TASK_RETRY',           --  0
    'TASK_DOUBLE_RETRY',    -- -3
    'TASK_ESCALATED',       -- -5
    'HUMAN_OVERRIDE'        -- -8
);

CREATE TABLE trust_score_history (
    id           UUID             PRIMARY KEY DEFAULT uuid_generate_v4(),
    agent_id     UUID             NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
    tenant_id    UUID             NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    event_type   trust_event_type NOT NULL,
    score_before INTEGER          NOT NULL,
    score_delta  INTEGER          NOT NULL,  -- can be negative
    score_after  INTEGER          NOT NULL,
    task_id      UUID,                       -- FK added after tasks table created (Section 7)
    notes        TEXT,
    created_at   TIMESTAMPTZ      NOT NULL DEFAULT NOW()
);

-- =============================================================================
-- SECTION 3: TASK LIFECYCLE
-- =============================================================================

CREATE TYPE task_source AS ENUM (
    'GITHUB_ISSUE',
    'USER_INPUT',
    'AUTOMATED_TRIGGER',  -- n8n webhook, cron
    'INTER_AGENT',        -- agent-initiated (from approved WATCHER item)
    'WATCHER_APPROVED'    -- converted from research item
);

CREATE TYPE task_stage AS ENUM (
    'INTAKE',
    'CLASSIFY',
    'PLAN',
    'EXECUTE',
    'REVIEW',
    'CLOSE'
);

CREATE TYPE task_status AS ENUM (
    'ACTIVE',
    'PAUSED',     -- awaiting human input
    'COMPLETED',
    'CANCELLED'
);

CREATE TYPE risk_tier AS ENUM (
    'EPSILON',  -- Tier 1: trivial, fully auto
    'DELTA',    -- Tier 2: low risk, auto with logging
    'GAMMA',    -- Tier 3: medium, execute then notify
    'BETA',     -- Tier 4: high, require pre-approval
    'ALPHA'     -- Tier 5: always human, no exceptions
);

CREATE TYPE review_decision AS ENUM (
    'PASS',
    'PASS_WITH_NOTES',
    'RETRY',
    'ESCALATE'
);

CREATE TABLE tasks (
    id                  UUID        PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id           UUID        NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    source              task_source NOT NULL,
    source_ref          TEXT,                       -- GitHub issue URL, webhook ID, etc.
    title               TEXT        NOT NULL,
    description         TEXT        NOT NULL,
    stage               task_stage  NOT NULL DEFAULT 'INTAKE',
    status              task_status NOT NULL DEFAULT 'ACTIVE',
    risk_tier           risk_tier,                  -- set at CLASSIFY stage
    assigned_agent      agent_name,                 -- set at CLASSIFY stage
    retry_count         INTEGER     NOT NULL DEFAULT 0,
    research_item_id    UUID,                       -- FK to watcher_research_items (Section 7)
    created_by_user_id  UUID        REFERENCES users(id),  -- NULL if automated
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    closed_at           TIMESTAMPTZ,
    CONSTRAINT max_retries CHECK (retry_count <= 3)
);

CREATE TABLE task_plans (
    id                  UUID       PRIMARY KEY DEFAULT uuid_generate_v4(),
    task_id             UUID       NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    tenant_id           UUID       NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    created_by_agent    agent_name NOT NULL DEFAULT 'SAGE',
    objective           TEXT       NOT NULL,
    affected_components TEXT[],                     -- populated by AXON at M5+
    approach            TEXT       NOT NULL,
    estimated_risk      TEXT       NOT NULL,
    definition_of_done  TEXT       NOT NULL,
    rollback_strategy   TEXT       NOT NULL,
    approved_by_user_id UUID       REFERENCES users(id),  -- NULL if auto-approved by tier
    approved_at         TIMESTAMPTZ,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE task_results (
    id                UUID       PRIMARY KEY DEFAULT uuid_generate_v4(),
    task_id           UUID       NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    tenant_id         UUID       NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    attempt_number    INTEGER    NOT NULL DEFAULT 1,      -- 1, 2, or 3
    executed_by_agent agent_name NOT NULL,
    summary           TEXT       NOT NULL,                -- what was done
    files_touched     TEXT[],                             -- list of file paths
    tests_run         BOOLEAN    NOT NULL DEFAULT false,
    tests_passed      BOOLEAN,
    confidence_score  INTEGER,                            -- agent self-reported 0-100
    raw_output        TEXT,                               -- full agent response
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT attempt_bounds    CHECK (attempt_number   BETWEEN 1 AND 3),
    CONSTRAINT confidence_bounds CHECK (confidence_score BETWEEN 0 AND 100)
);

CREATE TABLE task_reviews (
    id                UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    task_id           UUID            NOT NULL REFERENCES tasks(id)        ON DELETE CASCADE,
    result_id         UUID            NOT NULL REFERENCES task_results(id) ON DELETE CASCADE,
    tenant_id         UUID            NOT NULL REFERENCES tenants(id)      ON DELETE CASCADE,
    reviewed_by_agent agent_name      NOT NULL DEFAULT 'SAGE',
    decision          review_decision NOT NULL,
    notes             TEXT,
    created_at        TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE TABLE task_human_checkpoints (
    id                   UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    task_id              UUID        NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    tenant_id            UUID        NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    triggered_by         TEXT        NOT NULL,   -- why escalated
    coordinator_summary  TEXT        NOT NULL,   -- context package for human
    sage_diagnosis       TEXT,
    recommended_action   TEXT,
    resolved_by_user_id  UUID        REFERENCES users(id),
    resolution           TEXT,
    resolved_at          TIMESTAMPTZ,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- =============================================================================
-- SECTION 4: INTER-AGENT MESSAGE BUS
-- =============================================================================

CREATE TYPE message_stage AS ENUM (
    'INTAKE', 'CLASSIFY', 'PLAN', 'EXECUTE', 'REVIEW', 'CLOSE'
);

CREATE TABLE agent_messages (
    id            UUID          PRIMARY KEY DEFAULT uuid_generate_v4(),
    task_id       UUID          NOT NULL REFERENCES tasks(id)   ON DELETE CASCADE,
    tenant_id     UUID          NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    from_agent    agent_name    NOT NULL,
    to_agent      agent_name    NOT NULL,
    stage         message_stage NOT NULL,
    payload       JSONB         NOT NULL,    -- full message content
    trust_context INTEGER       NOT NULL,    -- sending agent trust score at time of send
    retry_count   INTEGER       NOT NULL DEFAULT 0,
    created_at    TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

-- =============================================================================
-- SECTION 5: WATCHER — WORLD INTELLIGENCE
-- =============================================================================

CREATE TYPE signal_category AS ENUM (
    'TECH',         -- GitHub trending, HN, AI model releases
    'FINANCIAL',    -- macro, sector moves, earnings
    'GEOPOLITICAL', -- news, conflict, regulatory
    'RESEARCH'      -- new tools, frameworks, competitive intel
);

CREATE TYPE research_item_status AS ENUM (
    'PENDING_REVIEW',
    'APPROVED',
    'DISMISSED',
    'CONVERTED_TO_TASK'
);

CREATE TYPE research_item_category AS ENUM (
    'TOOL',
    'FRAMEWORK',
    'CONCEPT',
    'COMPETITOR',
    'MARKET_SIGNAL'
);

CREATE TABLE watcher_digests (
    id               UUID            PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id        UUID            NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    category         signal_category NOT NULL,
    cycle_timestamp  TIMESTAMPTZ     NOT NULL,   -- when this ingestion cycle ran
    summary          TEXT            NOT NULL,   -- Ollama-generated summary
    raw_items_count  INTEGER         NOT NULL DEFAULT 0,
    sources_checked  TEXT[],                     -- which feeds were pulled
    created_at       TIMESTAMPTZ     NOT NULL DEFAULT NOW()
);

CREATE TABLE watcher_research_items (
    id                  UUID                   PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id           UUID                   NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    digest_id           UUID                   REFERENCES watcher_digests(id),
    category            research_item_category NOT NULL,
    title               TEXT                   NOT NULL,
    source_url          TEXT,
    watcher_summary     TEXT                   NOT NULL,
    relevance_score     INTEGER                NOT NULL,   -- 1-10, WATCHER self-assessed
    relevance_reason    TEXT                   NOT NULL,
    status              research_item_status   NOT NULL DEFAULT 'PENDING_REVIEW',
    converted_task_id   UUID                   REFERENCES tasks(id),  -- set when CONVERTED_TO_TASK
    reviewed_by_user_id UUID                   REFERENCES users(id),
    reviewed_at         TIMESTAMPTZ,
    review_notes        TEXT,
    discovered_at       TIMESTAMPTZ            NOT NULL DEFAULT NOW(),
    created_at          TIMESTAMPTZ            NOT NULL DEFAULT NOW(),
    CONSTRAINT relevance_bounds CHECK (relevance_score BETWEEN 1 AND 10)
);

CREATE TABLE watcher_cycle_logs (
    id              UUID        PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       UUID        NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    started_at      TIMESTAMPTZ NOT NULL,
    completed_at    TIMESTAMPTZ,
    items_ingested  INTEGER     NOT NULL DEFAULT 0,
    items_flagged   INTEGER     NOT NULL DEFAULT 0,   -- relevance >= 7
    sources_checked INTEGER     NOT NULL DEFAULT 0,
    degraded_mode   BOOLEAN     NOT NULL DEFAULT false, -- true if World Monitor backend unavailable
    error_log       TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE watcher_morning_briefings (
    id                    UUID    PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id             UUID    NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    briefing_date         DATE    NOT NULL,
    tech_headline         TEXT,
    financial_headline    TEXT,
    geopolitical_headline TEXT,
    pending_review_count  INTEGER NOT NULL DEFAULT 0,
    anomalies             TEXT[], -- unusual signals above threshold
    full_briefing         JSONB   NOT NULL,   -- structured summary for COORDINATOR
    delivered_at          TIMESTAMPTZ,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (tenant_id, briefing_date)
);

-- =============================================================================
-- SECTION 6: SYSTEM HEALTH & COORDINATOR MONITORING
-- =============================================================================

CREATE TABLE coordinator_health_snapshots (
    id               UUID    PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id        UUID    NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
    snapshot_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    active_tasks     INTEGER NOT NULL DEFAULT 0,
    paused_tasks     INTEGER NOT NULL DEFAULT 0,
    failure_rate_1h  NUMERIC(5,2),           -- % in last hour
    queue_paused     BOOLEAN NOT NULL DEFAULT false,  -- true if failure rate > 30%
    alert_triggered  BOOLEAN NOT NULL DEFAULT false,
    alert_reason     TEXT
);

-- =============================================================================
-- SECTION 7: DEFERRED FOREIGN KEYS (circular reference resolution)
-- =============================================================================

-- Add task_id FK to trust_score_history now that tasks table exists
ALTER TABLE trust_score_history
    ADD CONSTRAINT fk_trust_task
    FOREIGN KEY (task_id) REFERENCES tasks(id) ON DELETE SET NULL;

-- Add research_item_id FK to tasks now that watcher_research_items exists
ALTER TABLE tasks
    ADD CONSTRAINT fk_task_research_item
    FOREIGN KEY (research_item_id) REFERENCES watcher_research_items(id) ON DELETE SET NULL;

-- =============================================================================
-- SECTION 8: INDEXES
-- =============================================================================

-- Tenant isolation (every query filters by tenant_id)
CREATE INDEX idx_users_tenant             ON users(tenant_id);
CREATE INDEX idx_agents_tenant            ON agents(tenant_id);
CREATE INDEX idx_tasks_tenant             ON tasks(tenant_id);
CREATE INDEX idx_tasks_tenant_status      ON tasks(tenant_id, status);
CREATE INDEX idx_tasks_tenant_stage       ON tasks(tenant_id, stage);
CREATE INDEX idx_agent_messages_task      ON agent_messages(task_id);
CREATE INDEX idx_agent_messages_tenant    ON agent_messages(tenant_id);
CREATE INDEX idx_trust_history_agent      ON trust_score_history(agent_id);
CREATE INDEX idx_task_results_task        ON task_results(task_id);
CREATE INDEX idx_task_reviews_task        ON task_reviews(task_id);
CREATE INDEX idx_task_plans_task          ON task_plans(task_id);
CREATE INDEX idx_checkpoints_task         ON task_human_checkpoints(task_id);
CREATE INDEX idx_research_items_tenant_status ON watcher_research_items(tenant_id, status);
CREATE INDEX idx_research_items_relevance ON watcher_research_items(relevance_score DESC);
CREATE INDEX idx_digests_tenant_category  ON watcher_digests(tenant_id, category, cycle_timestamp DESC);
CREATE INDEX idx_briefings_tenant_date    ON watcher_morning_briefings(tenant_id, briefing_date DESC);
CREATE INDEX idx_health_tenant_time       ON coordinator_health_snapshots(tenant_id, snapshot_at DESC);
CREATE INDEX idx_jwt_token                ON jwt_sessions(token_hash);
CREATE INDEX idx_jwt_user                 ON jwt_sessions(user_id);

-- =============================================================================
-- SECTION 9: ROW-LEVEL SECURITY (multi-tenant isolation)
-- =============================================================================

ALTER TABLE tenants                       ENABLE ROW LEVEL SECURITY;
ALTER TABLE users                         ENABLE ROW LEVEL SECURITY;
ALTER TABLE agents                        ENABLE ROW LEVEL SECURITY;
ALTER TABLE trust_score_history           ENABLE ROW LEVEL SECURITY;
ALTER TABLE tasks                         ENABLE ROW LEVEL SECURITY;
ALTER TABLE task_plans                    ENABLE ROW LEVEL SECURITY;
ALTER TABLE task_results                  ENABLE ROW LEVEL SECURITY;
ALTER TABLE task_reviews                  ENABLE ROW LEVEL SECURITY;
ALTER TABLE task_human_checkpoints        ENABLE ROW LEVEL SECURITY;
ALTER TABLE agent_messages                ENABLE ROW LEVEL SECURITY;
ALTER TABLE watcher_digests               ENABLE ROW LEVEL SECURITY;
ALTER TABLE watcher_research_items        ENABLE ROW LEVEL SECURITY;
ALTER TABLE watcher_cycle_logs            ENABLE ROW LEVEL SECURITY;
ALTER TABLE watcher_morning_briefings     ENABLE ROW LEVEL SECURITY;
ALTER TABLE coordinator_health_snapshots  ENABLE ROW LEVEL SECURITY;

-- RLS policies: each tenant only sees their own data
-- Application sets current_setting('app.tenant_id') on connection

CREATE POLICY tenant_isolation ON users
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON agents
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON trust_score_history
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON tasks
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON task_plans
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON task_results
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON task_reviews
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON task_human_checkpoints
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON agent_messages
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON watcher_digests
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON watcher_research_items
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON watcher_cycle_logs
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON watcher_morning_briefings
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

CREATE POLICY tenant_isolation ON coordinator_health_snapshots
    USING (tenant_id = current_setting('app.tenant_id')::UUID);

-- =============================================================================
-- SECTION 10: SEED DATA — DEFAULT TRUST FLOORS
-- =============================================================================
-- When a new tenant is provisioned, run this to initialize their agent registry.
-- Replace :tenant_id with actual tenant UUID at provisioning time.

-- INSERT INTO agents (tenant_id, name, model, trust_score, trust_floor) VALUES
--     (:tenant_id, 'COORDINATOR', 'qwen2.5:14b',           55, 55),
--     (:tenant_id, 'SAGE',        'gpt-oss:20b',            40, 40),
--     (:tenant_id, 'FIXER',       'qwen3-coder:30b-a3b',    25, 25),
--     (:tenant_id, 'SCRIBE',      'qwen3:30b-a3b',          60, 60),
--     (:tenant_id, 'WATCHER',     'llama3.1:8b',            60, 60);

-- =============================================================================
-- END OF SCHEMA
-- Tables:      16
-- Enums:       10
-- Indexes:     19
-- RLS policies: 14
-- =============================================================================
