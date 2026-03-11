# Observability Architecture And Debugging

This guide explains how Symphony's observability surfaces fit together today, what an external
collector stack is expected to preserve, and how operators or Codex should use those signals during
diagnosis and remediation.

The repository currently ships the Symphony-side pieces:

- structured lifecycle logs written to rotating log files
- a terminal status dashboard
- a Phoenix LiveView dashboard at `/`
- a JSON query API at `/api/v1/state`, `/api/v1/refresh`, and `/api/v1/:issue_identifier`
- shared correlation IDs: `issue_id`, `issue_identifier`, and `session_id`

The repository does not currently vendor Vector, OpenTelemetry exporter, or Victoria configuration.
When this guide refers to Vector or Victoria, treat that as deployment guidance around the signals
that Symphony already emits, not as a claim that those services are configured in this repo.

## Topology

Symphony produces two kinds of observability output:

1. durable structured logs
2. live in-memory runtime state for dashboards and APIs

An end-to-end deployment typically looks like this:

```text
Codex App Server / AgentRunner / Orchestrator
  |\
  | \__ structured lifecycle logs -> log/symphony.log*
  |                                -> Vector or another collector
  |                                -> VictoriaLogs
  |
  |__ in-memory runtime state -> StatusDashboard (terminal UI)
  |                          -> Phoenix dashboard (/)
  |                          -> Phoenix JSON API (/api/v1/*)
  |
  \__ token/rate-limit/runtime summaries
                             -> optional derived metrics -> VictoriaMetrics
                             -> optional trace spans with matching IDs -> VictoriaTraces
```

### What each component is responsible for

- Symphony app outputs
  - `SymphonyElixir.Codex.AppServer` creates the canonical `session_id` as
    `<thread_id>-<turn_id>` and logs session start/completion/error events.
  - `SymphonyElixir.AgentRunner` logs issue-scoped run lifecycle details.
  - `SymphonyElixir.Orchestrator` logs dispatch, retry, stall, and termination decisions.
  - `SymphonyElixir.StatusDashboard`, `Presenter`, and the Phoenix web layer expose live runtime
    state for humans and tools.
- Vector or another collector
  - tails `log/symphony.log*`
  - preserves correlation fields
  - ships logs to a backend
  - optionally derives low-cardinality metrics or forwards span-like events
- Victoria backends
  - `VictoriaLogs`: primary searchable history for issue and session lifecycle events
  - `VictoriaMetrics`: aggregate health signals such as retry counts, runtime totals, or token
    throughput
  - `VictoriaTraces`: optional trace storage when deployments emit spans carrying the same
    correlation fields
- Query surfaces
  - local log files: `log/symphony.log*`
  - terminal dashboard rendered by `SymphonyElixir.StatusDashboard`
  - web dashboard: `/`
  - JSON APIs: `/api/v1/state`, `/api/v1/refresh`, `/api/v1/:issue_identifier`
  - external Victoria queries, if your deployment adds them

## Correlation Contract

Symphony relies on three identifiers:

- `issue_id`
  - Linear's stable UUID
  - best key when joining with tracker-side records or comments
- `issue_identifier`
  - human ticket key such as `TER-26`
  - best key for operator-driven searches and issue-specific API requests
- `session_id`
  - the Codex thread-turn pair `<thread_id>-<turn_id>`
  - best key for following one specific Codex execution attempt across logs and runtime views

### Signal-by-signal rules

- Logs
  - Always include `issue_id` and `issue_identifier` for issue-related work.
  - Include `session_id` on Codex session lifecycle events once a turn has started.
  - Keep message text stable and `key=value` oriented so `rg`, Vector parsing, and backend queries
    remain reliable.
- Dashboard and JSON API
  - Surface `issue_id`, `issue_identifier`, `session_id`, state, retry metadata, token totals, and
    recent events from the current in-memory runtime snapshot.
  - Treat these surfaces as live state, not long-term history.
- Metrics
  - Keep labels low-cardinality. Good dimensions are `state`, `outcome`, `service`, or
    `rate_limit_scope`.
  - Do not put `session_id` on metrics, and only use `issue_identifier` or `issue_id` when you
    deliberately accept the cardinality cost for a short-lived local experiment.
  - Use metrics to detect or bound a problem in time, then pivot to logs or traces for exact issue
    correlation.
- Traces
  - The repo does not currently emit native OTel spans.
  - If your deployment adds spans, carry `issue_id`, `issue_identifier`, and `session_id` as span
    or resource attributes so the trace can be joined back to logs and API payloads.

### Correlating one issue or one session

For a single debugging session, use this order:

1. Start with `issue_identifier` if a human reported a ticket.
2. Use `/api/v1/:issue_identifier` or the dashboard to discover the active `session_id`.
3. Search logs by `session_id` to reconstruct the full lifecycle.
4. Use the timestamps from those logs to inspect surrounding metrics.
5. If traces exist in your deployment, query by `session_id` or `issue_id`.

`issue_identifier` is the best entrypoint. `session_id` is the best precise join key.

## Operator And Codex Workflow

This is the intended diagnosis loop for both humans and Codex:

1. Identify the affected issue.
   - Start from Linear or an operator report.
   - Capture `issue_identifier` immediately.
2. Check live state.
   - Open `/` or call `/api/v1/:issue_identifier`.
   - Record the current state, `session_id`, retry attempt, recent event, and workspace path.
3. Reconstruct the lifecycle from logs.
   - Search `log/symphony.log*` by `issue_identifier` first.
   - Narrow to `session_id` once you have it.
   - Confirm whether the problem is startup, active execution, retry/backoff, or cleanup.
4. Check aggregate health.
   - Inspect token totals, runtime, retry pressure, and rate-limit data from `/api/v1/state` or the
     dashboard.
   - If your deployment exports metrics to VictoriaMetrics, use the log timestamps to inspect the
     surrounding window rather than trying to join on a high-cardinality metric label.
5. Decide remediation.
   - config or environment issue: fix the underlying dependency
   - transient runtime issue: let retry/backoff proceed or trigger a refresh
   - code or workflow issue: make the change in-repo, rerun validation, and continue the issue
6. Record evidence.
   - When Codex is operating on a ticket, copy the exact `issue_identifier`, `issue_id`, and
     `session_id` into the workpad or PR evidence so another operator can pick up the same trail.

The repo-local [`../../.codex/skills/debug/SKILL.md`](../../.codex/skills/debug/SKILL.md) follows
the same log-first workflow and is the preferred Codex entrypoint for stuck runs.

## Local Setup

Local observability validation in this repo uses the built-in log files and Phoenix surfaces. A
Vector or Victoria stack is optional deployment infrastructure and is not included here.

### Minimal local workflow

Add observability settings to the workflow front matter:

```yaml
tracker:
  kind: memory
workspace:
  root: ./tmp/observability-workspaces
observability:
  dashboard_enabled: true
  refresh_ms: 1000
  render_interval_ms: 16
server:
  host: 127.0.0.1
  port: 4000
codex:
  command: codex app-server
```

For a local smoke test, `tracker.kind: memory` avoids requiring a live Linear project.
Save that snippet as `./tmp/observability.WORKFLOW.md` before starting Symphony.

### Start Symphony with logs and the web API enabled

```bash
cd elixir
mise trust
mise install
mise exec -- mix setup
mise exec -- mix build
mise exec -- ./bin/symphony \
  --i-understand-that-this-will-be-running-without-the-usual-guardrails \
  --logs-root ./tmp/observability-logs \
  --port 4000 \
  ./tmp/observability.WORKFLOW.md
```

Notes:

- `--port` overrides `server.port` from `WORKFLOW.md`.
- If startup fails with `:eaddrinuse`, choose a different local port or stop the conflicting
  process.
- `--logs-root` changes the effective log file path to
  `<logs-root>/log/symphony.log`.
- The JSON API only knows about issues currently in the runtime snapshot. An idle local process may
  return empty `running` and `retrying` lists.

### Query the live surfaces

```bash
ISSUE_KEY=TER-26
curl http://127.0.0.1:4000/api/v1/state
curl "http://127.0.0.1:4000/api/v1/${ISSUE_KEY}"
ls ./tmp/observability-logs/log/symphony.log*
rg -n 'issue_identifier=|session_id=' ./tmp/observability-logs/log/symphony.log*
```

Expected results:

- `/api/v1/state` returns a JSON snapshot with `counts`, `running`, `retrying`, `codex_totals`, and
  `rate_limits`.
- `/api/v1/:issue_identifier` returns issue-specific JSON for an actively running or retrying issue;
  otherwise it returns `404`.
- the log path exists and can be searched with `rg`

## Troubleshooting

- CLI exits with a warning banner before startup
  - You omitted
    `--i-understand-that-this-will-be-running-without-the-usual-guardrails`.
- Dashboard or API is unreachable
  - Confirm `--port` or `server.port` is set.
  - If startup failed with `:eaddrinuse`, retry with a free port.
  - Confirm the process is still running and bound to `127.0.0.1`.
  - Check the log file for startup or configuration failures.
- `/api/v1/state` is empty
  - The server is healthy but there are no running or retrying issues in the current process.
- `/api/v1/:issue_identifier` returns `404`
  - The identifier does not match a currently running or retrying issue.
  - This endpoint is not a historical issue lookup.
- Log searches find `issue_identifier` but not `session_id`
  - The issue may have failed before Codex started a turn.
  - Search for the first `Codex session started` line to discover the `session_id`.
- External Victoria queries show missing fields
  - Your collector is dropping or renaming `issue_id`, `issue_identifier`, or `session_id`.
  - Fix the collector pipeline first; the join depends on field preservation.
- Metrics explain that something is wrong but not which ticket is affected
  - That is expected for low-cardinality metrics.
  - Pivot from the time window to logs, dashboard state, or traces for issue-level correlation.
