# Task-Store Ecto Migrations

## Intent
These up-only Ecto migrations prepare `tasks.sqlite` before store access through `EvoGit.Store.Boot.run_migrations/1`.
Every migration executes in its own transaction and uses immediate `repo().query!/3` statements rather than queued `execute/1` commands.
Each file is self-contained on purpose (path/point rules inlined, no application-code calls) because an applied migration is frozen history.

## API Surface
Ten files, each a distinct migration module with `up/0` (no `down/0`), loaded as ordered `{version, module}` pairs by `Store.Boot`:

| Version | File | Module | What it does |
|---|---|---|---|
| 20260815000001 | `20260815000001_baseline_adoption.exs` | `BaselineAdoption` | The ONE schema-creating step: `CREATE TABLE IF NOT EXISTS tasks` in FINAL 21-column shape, probe-guarded `ADD COLUMN` for legacy tables, final six `tasks` indexes. Deliberately creates no other table (no `projects`, no `archive_metadata`). |
| 20260815000002 | `20260815000002_data_normalization.exs` | `DataNormalization` | Idempotent data rewrites: fixed-ms timestamps (probe-guarded on legacy `projects.last_opened_at`), canonical `result` JSON, legacy opts, `branch_name`/`updated_at` backfills, drops `*_quarantine`. Runs BEFORE 7. |
| 20260815000003 | `20260815000003_composite_indexes.exs` | `CompositeIndexes` | Two `(equality, started_at)` composites. |
| 20260815000004 | `20260815000004_covering_indexes.exs` | `CoveringIndexes` | Two covering indexes for id-oriented reads. |
| 20260815000005 | `20260815000005_task_agent_archives.exs` | `TaskAgentArchives` | Creates `task_agent_archives` (`PRIMARY KEY (task_id, agent_id)`) + its index, fans out legacy `tasks.archive_metadata`, then drops that column. |
| 20260815000006 | `20260815000006_prune_redundant_indexes.exs` | `PruneRedundantIndexes` | Drops four prefix indexes, asserts the final six. |
| 20260815000007 | `20260815000007_vct_mounts.exs` | `VctMounts` | The ONLY create site of `vct_mounts` (five columns), one-time import + `DROP` of a legacy `projects` table, capped at 100 newest mounts. |
| 20260815000008 | `20260815000008_session_mode.exs` | `SessionMode` | Probe-guarded nullable `tasks.session_mode`, no backfill. |
| 20260815000009 | `20260815000009_task_pause_kind.exs` | `TaskPauseKind` | Probe-guarded nullable `tasks.pause_kind`, no backfill. |
| 20260815000011 | `20260815000011_vct_workspace_mounts.exs` | `VctWorkspaceMounts` | Rebuilds `vct_mounts` into the seven-column workspace-capable shape (`path` nullable UNIQUE, `members`, `description`). |

CURRENT HIGHEST version: `20260815000011`.

### `vct_mounts` final shape (after 7 + 11)
`point TEXT PRIMARY KEY NOT NULL`, `path TEXT UNIQUE` (NULLABLE since 11), `name TEXT NOT NULL`, `kind TEXT NOT NULL` (`"git"` | `"workspace"`), `last_opened_at TEXT` nullable, `members TEXT` nullable (JSON array of `%{"point", "path"}` maps), `description TEXT` nullable.
No named index is ever created on `vct_mounts`; SQLite derives `sqlite_autoindex_vct_mounts_1` (PK) and `_2` (UNIQUE `path`), which 11 locates by columns via `PRAGMA index_info`, never by name.
11's `up/0`: missing table → `Ecto.MigrationError`; new shape already present (`members` + `description` and `path` notnull = 0) → no-op; else `CREATE TABLE vct_mounts_new` → `INSERT … SELECT … NULL, NULL` → `DROP TABLE vct_mounts` → `RENAME`.
Both 7 and 11 end with `PRAGMA table_info` post-conditions asserting the exact `{name, type, notnull, pk}` tuple list.

## Constraints
Versions 1 through 9 and 11 are frozen immutable boot migrations and must not be rewritten or renumbered.
Migration version 20260815000010 is retired and must not be reused (it was a historical-identity reconciliation migration, removed; ordinary upgrades run 1–9 and 11 in order).
Any future migration must use a unique module name and a version strictly above 20260815000010.
No migration other than 7/11 creates or drops `vct*`/`workspace*` objects; 2 only probe-guards `projects.last_opened_at` before 7 drops the table.
Discovery is directory-driven, not a hardcoded list: `Store.Boot.compile_migration_files/0` globs `<app>/priv/repo/migrations/*.exs` and accepts only `<version>_<name>.exs` files whose module exports `__migration__/0`, sorted ascending (compiled once per BEAM under the `:global` migration lock).

## Routing Table
This node has no child directories.
Runner/discovery code lives outside this node in `apps/evo_git/lib/evo_git/store/boot.ex` (`migration_source/0`, `run_migrations/1`).
Per-version post-conditions and the migration ledger live in `apps/evo_git/lib/evo_git/store/CONTEXT.md` (§Migration ledger (versions 1–9 and 11)).
Tests live outside this node in `apps/evo_git/test/evo_git/store/` and are owned separately.
