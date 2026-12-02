# EvoGit Application Library — `lib/`

## Intent
Top-level source directory for the `:evo_git` OTP application.
Holds the application entry point and delegates to subdirectories for core modules, agent implementations, adapters, the Virtual Context Tree and runtime phases.
All source modules live under `./evo_git/`; release-time Mix tasks live under `./mix/tasks/`.
No tests live here — the ExUnit suite is `./apps/evo_git/test/`.

## Routing Table
- `./evo_git/` → All application source modules: Agent behaviour, AgentSpec, AgentScheduler, Task orchestration, Core types, Git adapter, Runtime, ProjectConfig, plus agent/ and tools/ subdirectories.
- `./evo_git/vct/` → Virtual Context Tree workspace model: the `EvoGit.VCT` GenServer facade (`./evo_git/vct.ex`), link value object + pure table rules, the persist/cache-replace funnel, materialization under `<data_dir>/vct`, the boot backfill of project links into single-member workspaces, and the workspace admin mutations (`workspace_admin.ex`) + flat entry builder (`workspace_entry.ex`) — detail: `./evo_git/vct/CONTEXT.md`
- `./evo_git/config/` → Canonical LLM provider accounts, model inventories, reasoning defaults, legacy migration, validation and selection resolution.
- `./evo_git/agent_scheduler/` → Provider-account capacity/backoff and full model-selection inheritance; `remote_api.ex` is the node-local half of every cross-node RPC pair (the node-first half is `./evo_git/remote_node.ex`).
- `./evo_git/task_registry/` + `./evo_git/runtime/` → Explicit task selection admission, persistence and runtime threading.
- `./evo_git/process_manager.ex` + `./evo_git/process_manager/` → `EvoGit.ProcessManager` — the single source of truth for the live OS executions an agent/task holds (one `Execution` + normalized `Handle` per foreground tool call / detached background job), with timer sampling, owner-pid lifetime, retention and pause/resume/signal/kill over `systemctl --user`, `/proc`/`ps` and `tasklist`; PubSub topic `"processes"` — detail in `./evo_git/process_manager/CONTEXT.md`
- `./mix/tasks/` → Release/operator Mix tasks (`Changelog`, `Bump.Version`, `Migrate.Store`, `Store.Maintenance`, `Vct.Workspace`, `Bench.Io`) — detail in `./mix/tasks/CONTEXT.md`
- `./evo_git/` → Repo-less Genesis assistant with one tiered `elixir_eval` tool (`agent/tools/elixir_eval/`), SelfReflective persona (`agents/`), runtime targeting (`runtime/`) and exact-code approval (`command_approval.ex`).
- `./evo_git/` → The literal-command registry behind the `run_command` agent tool remains in `command_shell.ex`; the assistant exposes read/write Dune evaluation and explicitly approved native sudo rather than `run_command`.
- `./evo_git/agent/tools/elixir_eval/CONTEXT.md` → Dune dependency/API, capability whitelist, authorization, resource limits and parent-owned evaluator test contracts.

## API Surface
| File | Module | Description |
|---|---|---|
| `evo_git.ex` | `EvoGit` | Sandboxing utilities, safe shell command execution |
| `application.ex` | `EvoGit.Application` | OTP application callback — starts AgentScheduler and TaskSupervisor |
| `evo_git/vct.ex` | `EvoGit.VCT` | Public VCT facade: `link/2`, `ensure_link/3`, `projects/1`, `search/2`, `forget/1`, `resolve/1`, plus the workspace surface `create_workspace/2,3,4`, `rename_workspace/2`, `set_workspace_description/2`, `add_workspace_member/2,3`, `remove_workspace_member/2`, `reorder_workspace_members/2`, `delete_workspace/1`, `workspace_entries/0,1,2`, `workspace_for_path/1`, `workspace_members/1`, `workspaces/0,1`, `workspaces_for/1` — detail: `./evo_git/vct/CONTEXT.md` |
| `evo_git/remote_node.ex` | `EvoGit.RemoteNode` | Node-FIRST RPC wrappers (`:erpc.call/5`); degrades reads to `[]` and writes to `{:error, {kind, reason}}` |

## Constraints
- This is the standard Elixir `lib/` directory for the `:evo_git` child app.
- All source modules live under `./evo_git/` subdirectory following Elixir convention.
- A workspace GROUPS one or more projects (each member one real git repository): one IMMUTABLE `slug` (`vct:///workspaces/<slug>` never recomputed from `name`), an editable display `name`, an optional `description` and an ORDERED member list of >=1 real git repo whose member `id`s are stable for the life of the membership.
- Workspace member refs live in the existing `members` JSON column as 4-key string maps (`id`, `role`, `point`, `path`) — no migration; a legacy ref without `id`/`role` is read LENIENTLY with deterministically derived ids in stored order.
- Every workspace mutation persists through the ONE `EvoGit.VCT.Links.commit/4` funnel, re-materializes the workspace directory and broadcasts exactly ONE `{:vct_updated, node}`; a no-op or failed persist broadcasts nothing.
- `remote_api.ex` and `remote_node.ex` are intentionally long cohesive RPC wrappers — do NOT split them; add new RPC pairs there.
- This directory holds NO tests: the suite is `./apps/evo_git/test/`, and library changes are verified with `mix format`, `mix compile --warnings-as-errors` and `mix test` from `./apps/evo_git`.
