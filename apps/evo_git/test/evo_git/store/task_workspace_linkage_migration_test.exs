defmodule EvoGit.Store.TaskWorkspaceLinkageMigrationTest do
  @moduledoc """
  `20260815000013_task_workspace_linkage` — the ADDITIVE migration that appends
  `tasks.linked_workspace_point` (nullable TEXT) and creates
  `idx_tasks_linked_workspace_point`.

  Three audiences, one suite:

    * a FRESH database → the chain ends on a `tasks` table whose LAST column is
      `linked_workspace_point TEXT` with the NOT NULL flag 0, plus the named
      index on exactly that column;
    * a LEDGER-12 database (every shipped version up to and including
      `20260815000012_vct_links` applied, at least one `tasks` row on disk) →
      migration 13 is the ONLY pending version, it ADDS the column, the
      pre-existing row survives with every value byte-identical and a NULL
      annotation, and the index appears;
    * a RE-RUN → driving `up/0` again on the already-migrated table is a no-op
      (the migration's own probe guard, not the migrator's bookkeeping): no
      raise, no row loss, no shape drift, and the version is stamped again.

  ## Why the ledger-12 fixture is built from the REAL migrations

  Migrations 1..12 are applied through `Ecto.Migrator` over
  `EvoGit.Store.Boot.migration_source/0` (the same pre-loaded source every boot
  uses), so the starting point is exactly the schema an existing install has
  on disk — not a hand-copied DDL that could drift from what those frozen
  migrations actually produce. Only version 13 is then driven by the boot.

  ## Pinned properties

    * SHAPE — `linked_workspace_point` is the 22nd column, type TEXT, notnull 0,
      pk 0 (an appended ALTER column carries no key and no default);
    * INDEX — `idx_tasks_linked_workspace_point` covers exactly
      `[linked_workspace_point]` and is NOT unique (many tasks link to ONE
      workspace);
    * DATA — the migration writes NO task row: the pre-existing row keeps its
      id/status/opts/project_path/updated_at bytes and reads a NULL annotation;
    * IDEMPOTENCE — the re-run path is the migration's own
      `PRAGMA table_info` probe, and the index is `CREATE INDEX IF NOT EXISTS`.
  """

  use ExUnit.Case, async: true

  alias EvoGit.Repo
  alias EvoGit.Store.Boot
  alias EvoGit.Store.RepoScope

  @linkage_version 20_260_815_000_013
  @linkage_module EvoGit.Repo.Migrations.TaskWorkspaceLinkage
  @column "linked_workspace_point"
  @index "idx_tasks_linked_workspace_point"

  # Every shipped version strictly BEFORE the annotation migration, ascending —
  # the ledger a database that has not yet taken migration 13 carries.
  @ledger_12 [
    20_260_815_000_001,
    20_260_815_000_002,
    20_260_815_000_003,
    20_260_815_000_004,
    20_260_815_000_005,
    20_260_815_000_006,
    20_260_815_000_007,
    20_260_815_000_008,
    20_260_815_000_009,
    20_260_815_000_011,
    20_260_815_000_012
  ]

  @shipped_versions @ledger_12 ++ [@linkage_version]

  # The pre-existing task row's values: a legacy PROJECT task keyed by an OS
  # path with no workspace key in `opts` — exactly the row the annotation
  # exists for. Every value is asserted byte-identically after the upgrade.
  @existing_id "ledger12-legacy-task"
  @existing_opts ~S({"objective":"legacy objective","path":"/home/user/projects/alpha"})
  @existing_updated_at "2026-08-15T00:00:00.000Z"

  setup do
    stamp =
      "#{System.system_time(:millisecond)}_#{:os.getpid()}_#{System.unique_integer([:positive])}"

    root = Path.join(System.tmp_dir!(), "evogit_task_ws_linkage_mig_#{stamp}_#{inspect(self())}")
    File.mkdir_p!(root)

    on_exit(fn -> File.rm_rf(root) end)
    {:ok, %{root: root}}
  end

  # ── (a) A fresh database ──────────────────────────────────────────────────

  describe "a fresh database" do
    test "runs the whole chain and ends with the annotation column and its index",
         %{root: root} do
      path = Path.join(root, "fresh.sqlite")
      refute File.exists?(path)

      pid = start_repo!(path)

      assert Boot.run_migrations(pid) == @shipped_versions
      assert migration_versions(pid) == @shipped_versions

      # The column is the LAST one (SQLite appends an ALTERed column at the
      # tail), nullable TEXT and not a key.
      assert List.last(query_rows(pid, "PRAGMA table_info(tasks)")) ==
               [21, @column, "TEXT", 0, nil, 0]

      # The index is NON-unique and covers exactly the annotation column: many
      # tasks link to ONE workspace.
      assert [_, @index, 0, _origin, _partial] = index_row(pid, @index)
      assert index_columns(pid, @index) == [@column]
    end
  end

  # ── (b) The upgrade: ledger 12 → 13 ───────────────────────────────────────

  describe "a ledger-12 database" do
    test "adds the column, keeps the existing row byte-identically and links nothing",
         %{root: root} do
      path = Path.join(root, "from_12.sqlite")
      pid = start_repo!(path)

      # The exact schema an install that stopped at version 12 has on disk.
      assert apply_through_12!(pid) == @ledger_12
      assert migration_versions(pid) == @ledger_12

      insert_legacy_task!(pid)

      # Ground truth BEFORE the migration: no annotation column, and the row as
      # written.
      refute @column in column_names(pid, "tasks")
      refute @index in index_names(pid, "tasks")
      before_ = legacy_task_row(pid)

      # Version 13 is the ONLY pending migration.
      assert Boot.run_migrations(pid) == [@linkage_version]
      assert migration_versions(pid) == @shipped_versions

      # The column and its index appeared.
      assert [21, @column, "TEXT", 0, nil, 0] =
               query_rows(pid, "PRAGMA table_info(tasks)")
               |> Enum.find(fn [_cid, name | _rest] -> name == @column end)

      assert @index in index_names(pid, "tasks")
      assert index_columns(pid, @index) == [@column]

      # The migration writes NO task row: every stored value is byte-identical
      # and the annotation starts NULL (a pre-migration row is linked to
      # nothing until `EvoGit.Store.Operations.WorkspaceLinks` annotates it).
      assert legacy_task_row(pid) == before_
      assert annotation_of_existing_row(pid) == [[nil]]

      # The row is still a legacy PROJECT task: an OS path and opts with no
      # workspace key at all.
      assert [[@existing_id, "completed", @existing_opts, "/home/user/projects/alpha"]] =
               query_rows(
                 pid,
                 "SELECT id, status, opts, project_path FROM tasks WHERE id = ?",
                 [@existing_id]
               )
    end
  end

  # ── (c) A re-run: the guard, not the bookkeeping ──────────────────────────

  describe "a re-run after the column exists" do
    test "driving up/0 again is a no-op that only re-stamps the version", %{root: root} do
      path = Path.join(root, "rerun.sqlite")
      pid = start_repo!(path)

      assert Boot.run_migrations(pid) == @shipped_versions
      insert_legacy_task!(pid)
      # A LINKED row: the re-run must be legitimate on a database whose store
      # already annotated tasks (the migration deliberately has no
      # no-backfill assertion).
      set_annotation!(pid, @existing_id, "vct:///workspaces/first")

      snapshot =
        {query_rows(pid, "PRAGMA table_info(tasks)"), legacy_task_row(pid),
         index_names(pid, "tasks")}

      assert elem(snapshot, 1) ==
               [
                 "/home/user/projects/alpha",
                 @existing_id,
                 "completed",
                 @existing_opts,
                 @existing_updated_at
               ]

      assert annotation_of_existing_row(pid) == [["vct:///workspaces/first"]]

      # Forget the version stamp so the migrator RUNS the body again: this is
      # `up/0` executed twice against an already-migrated table, and its own
      # "column present → skip the ALTER" probe is what must make it a no-op.
      assert_query!(pid, "DELETE FROM schema_migrations WHERE version = ?", [@linkage_version])

      assert Ecto.Migrator.up(Repo, @linkage_version, @linkage_module, dynamic_repo: pid) == :ok

      # Nothing duplicated, nothing lost, no shape or index drift, no raise.
      assert {query_rows(pid, "PRAGMA table_info(tasks)"), legacy_task_row(pid),
              index_names(pid, "tasks")} == snapshot

      # The migrator stamped the version again, so the database is back at the
      # full shipped ledger.
      assert migration_versions(pid) == @shipped_versions
    end
  end

  # ── Fixtures / helpers ────────────────────────────────────────────────────

  # Applies every shipped migration STRICTLY BEFORE the annotation one, in
  # chain order, through the migrator — the schema an existing install has.
  defp apply_through_12!(pid) do
    for {version, module} <- Boot.migration_source(), version < @linkage_version do
      assert Ecto.Migrator.up(Repo, version, module, dynamic_repo: pid) == :ok
      version
    end
  end

  # One legacy project task, written with RAW SQL through the repo: the
  # migration suite must not depend on the Codec's current dump shape.
  defp insert_legacy_task!(pid) do
    assert_query!(
      pid,
      "INSERT INTO tasks (id, type, status, opts, started_at, finished_at, logs, result, " <>
        "agent_count, model_id, project_path, branch_name, error, updated_at) " <>
        "VALUES (?, 'evolve', 'completed', ?, '2026-08-15T00:00:00.000Z', NULL, '[]', NULL, " <>
        "1, 'test-model', '/home/user/projects/alpha', NULL, NULL, ?)",
      [@existing_id, @existing_opts, @existing_updated_at]
    )
  end

  # The legacy row's stored values in a STABLE column order, so the same list
  # can be compared before and after the migration (plus the appended
  # annotation on the post-migration side).
  defp legacy_task_row(pid) do
    [row] =
      query_rows(
        pid,
        "SELECT project_path, id, status, opts, updated_at FROM tasks WHERE id = ?",
        [@existing_id]
      )

    row
  end

  defp annotation_of_existing_row(pid) do
    query_rows(pid, "SELECT #{@column} FROM tasks WHERE id = ?", [@existing_id])
  end

  defp set_annotation!(pid, id, point) do
    assert_query!(pid, "UPDATE tasks SET #{@column} = ? WHERE id = ?", [point, id])
  end

  defp column_names(pid, table) do
    pid
    |> query_rows("PRAGMA table_info(#{table})")
    |> Enum.map(fn [_cid, name | _rest] -> name end)
  end

  defp index_names(pid, table) do
    pid
    |> query_rows("PRAGMA index_list(#{table})")
    |> Enum.map(fn [_seq, name | _rest] -> name end)
  end

  # The `[seq, name, unique, origin, partial]` row of ONE index.
  defp index_row(pid, index) do
    pid
    |> query_rows("PRAGMA index_list(tasks)")
    |> Enum.find(fn [_seq, name | _rest] -> name == index end)
  end

  # The columns ONE index covers, in index order.
  defp index_columns(pid, index) do
    pid
    |> query_rows("PRAGMA index_info('#{index}')")
    |> Enum.map(fn [_seqno, _cid, column] -> column end)
  end

  defp migration_versions(pid) do
    pid
    |> query_rows("SELECT version FROM schema_migrations ORDER BY version")
    |> List.flatten()
  end

  defp query_rows(pid, sql, params \\ []) do
    RepoScope.with_repo(pid, fn -> Repo.query!(sql, params).rows end)
  end

  defp assert_query!(pid, sql, params) do
    RepoScope.with_repo(pid, fn -> {:ok, _result} = Repo.query(sql, params) end)
    :ok
  end

  # The unnamed dynamic repo `mix migrate.store` uses, so the applied-version
  # list `Boot.run_migrations/1` returns stays observable.
  defp start_repo!(path) do
    {:ok, pid} = Repo.start_link(database: Path.expand(path), name: nil, pool_size: 1)
    Process.unlink(pid)
    on_exit(fn -> stop_quietly(pid) end)
    pid
  end

  defp stop_quietly(pid) do
    if Process.alive?(pid), do: :ok = Boot.stop(pid), else: :ok
  end
end
