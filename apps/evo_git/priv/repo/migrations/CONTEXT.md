# Task-Store Ecto Migrations

## Intent
These up-only Ecto migrations prepare `tasks.sqlite` before store access through `EvoGit.Store.Boot.run_migrations/1`.
Every migration executes in its own transaction and uses immediate `repo().query!/3` statements rather than queued `execute/1` commands.
Each file is self-contained on purpose (path/point rules inlined, no application-code calls) because an applied migration is frozen history.
A fresh database finishes the chain with `vct_links` and no `vct_mounts`.

## API Surface
Twelve files, each a distinct migration module with `up/0` (no `down/0`), loaded as ordered `{version, module}` pairs by `Store.Boot`:

| Version | File | Module | What it does |
|---|---|---|---|
| 20260815000001 | `20260815000001_baseline_adoption.exs` | `BaselineAdoption` | The ONE schema-creating step: `CREATE TABLE IF NOT EXISTS tasks` in FINAL 21-column shape, probe-guarded `ADD COLUMN` for legacy tables, final six `tasks` indexes. Deliberately creates no other table (no `projects`, no `archive_metadata`). |
| 20260815000002 | `20260815000002_data_normalization.exs` | `DataNormalization` | Idempotent data rewrites: fixed-ms timestamps (probe-guarded on legacy `projects.last_opened_at`), canonical `result` JSON, legacy opts, `branch_name`/`updated_at` backfills, drops `*_quarantine`. Runs BEFORE 7. |
| 20260815000003 | `20260815000003_composite_indexes.exs` | `CompositeIndexes` | Two `(equality, started_at)` composites. |
| 20260815000004 | `20260815000004_covering_indexes.exs` | `CoveringIndexes` | Two covering indexes for id-oriented reads. |
| 20260815000005 | `20260815000005_task_agent_archives.exs` | `TaskAgentArchives` | Creates `task_agent_archives` (`PRIMARY KEY (task_id, agent_id)`) + its index, fans out legacy `tasks.archive_metadata`, then drops that column. |
| 20260815000006 | `20260815000006_prune_redundant_indexes.exs` | `PruneRedundantIndexes` | Drops four prefix indexes, asserts the final six. |
| 20260815000007 | `20260815000007_vct_mounts.exs` | `VctMounts` | The ONLY create site of `vct_mounts` (five columns, historical name), one-time import + `DROP` of a legacy `projects` table, capped at 100 newest mounts. FROZEN. |
| 20260815000008 | `20260815000008_session_mode.exs` | `SessionMode` | Probe-guarded nullable `tasks.session_mode`, no backfill. |
| 20260815000009 | `20260815000009_task_pause_kind.exs` | `TaskPauseKind` | Probe-guarded nullable `tasks.pause_kind`, no backfill. |
| 20260815000011 | `20260815000011_vct_workspace_mounts.exs` | `VctWorkspaceMounts` | Rebuilds `vct_mounts` into the seven-column workspace-capable shape (`path` nullable UNIQUE, `members`, `description`). FROZEN. |
| 20260815000012 | `20260815000012_vct_links.exs` | `VctLinks` | `ALTER TABLE vct_mounts RENAME TO vct_links` — the current link table; shapes asserted before/after, idempotent, raises when both or neither table exists. |
| 20260815000013 | `20260815000013_task_workspace_linkage.exs` | `TaskWorkspaceLinkage` | Probe-guarded nullable `tasks.linked_workspace_point TEXT` (no backfill) + the non-unique `idx_tasks_linked_workspace_point`; appends the 22nd `tasks` column at the tail. |

CURRENT HIGHEST version: `20260815000013`.
Migrations 7 and 11 are frozen and keep creating/rebuilding the historical `vct_mounts` name; 12 is the ONE place the chain brings the table to the current `vct_links` name; 13 is the ONE place the chain adds the task → workspace annotation column.
Migration 12's rename changes the table NAME only: the seven columns, their types/notnull/pk flags, every row and the UNIQUE `path` index all survive unchanged.

### `vct_links` final shape (after 7 + 11 + 12; was `vct_mounts` before 12)
`point TEXT PRIMARY KEY NOT NULL`, `path TEXT UNIQUE` (NULLABLE since 11), `name TEXT NOT NULL`, `kind TEXT NOT NULL` (`"git"` | `"workspace"`), `last_opened_at TEXT` nullable, `members TEXT` nullable (JSON array of `%{"point", "path"}` maps), `description TEXT` nullable.
No named index is ever created on it; SQLite derives `sqlite_autoindex_<table>_1` (PK) and `_2` (UNIQUE `path`), which 11 and 12 locate by columns via `PRAGMA index_info`, never by name.
11's `up/0`: missing `vct_mounts` → `Ecto.MigrationError`; new shape already present (`members` + `description` and `path` notnull = 0) → no-op; else `CREATE TABLE vct_mounts_new` → `INSERT … SELECT … NULL, NULL` → `DROP TABLE vct_mounts` → `RENAME`.
12's `up/0`: `vct_links` and `vct_mounts` both present → `Ecto.MigrationError`; `vct_links` present → assert post-shape only; `vct_mounts` present → assert its pre-shape (exact seven `{name, type, notnull, pk}` tuples) then rename; neither → `Ecto.MigrationError`.
11 and 12 both end with `PRAGMA table_info` post-conditions asserting the exact `{name, type, notnull, pk}` tuple list plus the UNIQUE `path` index.

### `tasks.linked_workspace_point` (after 13)
`linked_workspace_point TEXT` with notnull 0 and pk 0, appended by `ALTER TABLE` after `updated_at`, so a fresh install's `tasks` table is the baseline 21 columns plus this 22nd.
The value is a canonical `vct:///workspaces/<slug>` point or NULL ("not linked"), written only by `EvoGit.Store.Operations.WorkspaceLinks` — never by a task write, because `put_task/2` excludes the column from its conflict replacement.
`idx_tasks_linked_workspace_point` is a plain non-unique index on that single column (many tasks link to ONE workspace) created with `IF NOT EXISTS`.
13's `up/0`: missing `tasks` → `Ecto.MigrationError` (migration 1 creates it); column present → no-op ALTER (re-run path); else `ALTER TABLE tasks ADD COLUMN linked_workspace_point TEXT`; then create the index and assert type TEXT / notnull 0 / pk 0 plus the index in `PRAGMA index_list`.
There is deliberately no no-backfill assertion, because a re-run after the store annotated tasks is legitimate.

## Constraints
Versions 1 through 9, 11 and 12 are frozen immutable boot migrations and must not be rewritten or renumbered; version 13 is the newest and is append-only history from now on.
Migration version 20260815000010 is retired and must not be reused (it was a historical-identity reconciliation migration, removed; ordinary upgrades run 1–9, 11, 12 and 13 in order).
Any future migration must use a unique module name and a version strictly above 20260815000013.
The historical name `vct_mounts` may only appear in the frozen 7 and 11; no migration after 12 may create, rebuild or read that name.
No migration other than 7/11/12 touches `vct*`/`workspace*` objects; 2 only probe-guards `projects.last_opened_at` before 7 drops the table.
Discovery is directory-driven, not a hardcoded list: `Store.Boot.compile_migration_files/0` globs `<app>/priv/repo/migrations/*.exs` and accepts only `<version>_<name>.exs` files whose module exports `__migration__/0`, sorted ascending (compiled once per BEAM under the `:global` migration lock).

## Routing Table
This node has no child directories.
Runner/discovery code lives outside this node in `apps/evo_git/lib/evo_git/store/boot.ex` (`migration_source/0`, `run_migrations/1`).
Per-version post-conditions and the migration ledger live in `apps/evo_git/lib/evo_git/store/CONTEXT.md`.
Tests live outside this node in `apps/evo_git/test/evo_git/store/` and are owned separately.
