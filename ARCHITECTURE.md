# Architecture

Symphony turns issue-tracker work into repeatable coding-agent runs. The core loop is: poll for active work, create or reuse one workspace per issue, run Codex against the repo-owned workflow prompt, and expose enough status for an operator to understand what is happening. In this repo, `SPEC.md` defines the language-agnostic contract and `elixir/` contains the current reference implementation.

## Repo Shape

- `README.md` is the top-level entrypoint. It explains the split between the spec and the reference implementation.
- `SPEC.md` is the stable system contract. Read it when you need the intended behavior independent of Elixir details.
- `.codex/` contains repo-local skills and workflow helpers used by managed agent runs.
- `elixir/README.md` is the contributor entrypoint for the running implementation.
- `elixir/WORKFLOW.md` is the in-repo policy surface. It configures tracker access, workspace hooks, Codex runtime settings, and the prompt body passed to agents.
- `elixir/mix.exs` and `elixir/Makefile` are the build and test entrypoints.

If you are looking for the implementation, start in `elixir/lib/`. If you are trying to understand expected behavior first, start with `SPEC.md` and `elixir/WORKFLOW.md`.

## Codemap

### Boot And Supervision

`elixir/lib/symphony_elixir.ex` defines both the public entrypoint module and `SymphonyElixir.Application`. The application supervision tree starts the long-lived pieces: workflow caching, orchestration, the optional HTTP endpoint, and the status dashboard.

### Workflow And Typed Config

`elixir/lib/symphony_elixir/workflow.ex` loads `WORKFLOW.md`.

`elixir/lib/symphony_elixir/workflow_store.ex` caches the last known good workflow and reloads it when the file changes.

`elixir/lib/symphony_elixir/config.ex` and `elixir/lib/symphony_elixir/config/schema.ex` turn raw workflow data into typed runtime settings. `SymphonyElixir.Config.Schema` is the durable shape of tracker, workspace, agent, Codex, observability, and server settings.

If you are asking "where does this runtime setting come from?", this is the area to read.

### Tracker Boundary

`elixir/lib/symphony_elixir/tracker.ex` is the seam between orchestration and any issue tracker.

`elixir/lib/symphony_elixir/linear/adapter.ex`, `elixir/lib/symphony_elixir/linear/client.ex`, and `elixir/lib/symphony_elixir/linear/issue.ex` contain the Linear-specific implementation and the normalized `SymphonyElixir.Linear.Issue` type.

`elixir/lib/symphony_elixir/tracker/memory.ex` exists for tests and local non-Linear flows.

If you are asking "where do issue reads and writes happen?", look here.

### Orchestration

`elixir/lib/symphony_elixir/orchestrator.ex` owns the polling loop, dispatch decisions, retries, reconciliation, and runtime bookkeeping. `SymphonyElixir.Orchestrator.State` is the main in-memory coordination state.

`elixir/lib/symphony_elixir/agent_runner.ex` executes one issue attempt: prepare the workspace, start Codex, run turns, and decide whether to continue while the issue stays active.

If you are asking "why did Symphony start, stop, retry, or continue work on this issue?", this is the area to inspect.

### Workspace Isolation

`elixir/lib/symphony_elixir/workspace.ex` maps issue identifiers to deterministic workspace paths, creates or reuses those directories, and runs lifecycle hooks from `WORKFLOW.md`.

`elixir/lib/symphony_elixir/path_safety.ex` canonicalizes paths and prevents workspace-root escapes.

If you are asking "where does the repo copy for an issue come from?" or "why was a workspace path rejected?", look here.

### Codex Integration

`elixir/lib/symphony_elixir/prompt_builder.ex` renders the workflow prompt from issue data.

`elixir/lib/symphony_elixir/codex/app_server.ex` is the JSON-RPC-over-stdio client for `codex app-server`.

`elixir/lib/symphony_elixir/codex/dynamic_tool.ex` exposes client-side tools to Codex turns. Today that mainly means `linear_graphql`.

If you are asking "what exactly gets sent to Codex?" or "how are tool calls handled?", look here.

### Observability

`elixir/lib/symphony_elixir/status_dashboard.ex` renders the terminal status view.

`elixir/lib/symphony_elixir/log_file.ex` owns log-file configuration and log-path handling.

`elixir/lib/symphony_elixir/http_server.ex` enables the Phoenix endpoint when configured.

`elixir/lib/symphony_elixir_web/` contains the observability web layer: `router.ex`, `live/dashboard_live.ex`, `controllers/observability_api_controller.ex`, `observability_pubsub.ex`, presenter code, and static assets.

If you are asking "where can I see current system state?", this is the area to inspect.

### CLI, Checks, And Tests

`elixir/lib/symphony_elixir/cli.ex` is the escript entrypoint.

`elixir/lib/mix/tasks/` contains project-specific checks and maintenance tasks.

`elixir/test/` mirrors the runtime areas: orchestration, workspace/config behavior, Codex integration, observability, and Mix tasks. `elixir/docs/` holds focused notes such as logging and token accounting.

## Invariants And Boundaries

- `WORKFLOW.md` is the source of truth for runtime policy. The orchestrator should consume typed config, not hardcode repo-specific workflow rules.
- Tracker-specific GraphQL and payload normalization belong under `elixir/lib/symphony_elixir/linear/`. `SymphonyElixir.Orchestrator` should depend on `SymphonyElixir.Tracker`, not on Linear details.
- There is one deterministic workspace path per issue identifier. Workspace creation and Codex execution must stay under the configured workspace root.
- `SymphonyElixir.PathSafety` is not optional plumbing. It enforces the filesystem boundary that keeps issue runs from escaping the workspace root or operating on the root itself.
- Codex runs through `SymphonyElixir.Codex.AppServer` inside an issue workspace. Dynamic tools are exposed centrally rather than ad hoc throughout the codebase.
- `elixir/lib/symphony_elixir_web/` and `SymphonyElixir.StatusDashboard` are status surfaces. They report orchestrator state; they are not the source of scheduling truth.
- `SPEC.md` defines the durable intent of the system. The Elixir code may change shape, but it should continue to implement the same high-level contract.

## Cross-cutting Concerns

- Safety and isolation: workspace path validation, workspace hooks, and Codex sandbox settings all work together to keep runs scoped to the per-issue repo copy.
- Observability: logs, the terminal dashboard, and the Phoenix dashboard/API all exist so multi-issue runs can be debugged without attaching directly to worker processes.
- Prompt and policy drift: changes to `elixir/WORKFLOW.md`, `SPEC.md`, `SymphonyElixir.Workflow`, `SymphonyElixir.Config`, and `SymphonyElixir.PromptBuilder` often need to be reasoned about together.
- Validation discipline: `elixir/test/` is the executable check on the layer boundaries above, while `elixir/docs/` captures a few focused operational topics that do not belong in this file.
