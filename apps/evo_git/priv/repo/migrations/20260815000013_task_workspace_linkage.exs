defmodule EvoGit.Repo.Migrations.TaskWorkspaceLinkage do
  @moduledoc """
  Adds the `tasks.linked_workspace_point` column — a purely ANNOTATIVE link
  from a task row to the (single-member) workspace that now represents the
  repository it ran against.

  ## What the column is, and what it is NOT

  Historical tasks are ordinary PROJECT tasks keyed by `tasks.project_path`, an
  OS path. Workspaces are a post-release project model. The annotation records
  "this legacy task belongs to workspace `vct:///workspaces/<slug>`" so
  workspace-scoped filtering/overview can see legacy tasks, and NOTHING else:

    * it never changes execution semantics — `:workspace` in the JSON `opts`
      column stays the ONE execution-mode switch (`EvoGit.TaskRegistry`'s
      `TaskExecutor`), and this migration writes no data at all;
    * it never rewrites `project_path` (the OS path stays authoritative for
      every path-keyed read), never touches `opts`, and never touches
      `updated_at` — a link is added by a store operation, not by a task write;
    * it is NOT part of `EvoGit.Store.Codec.task_columns/0` and NOT a
      `%EvoGit.TaskInfo{}` field: the annotation must never enter the domain
      struct, so it can never round-trip through a `put_task/2` as a task fact.

  The value is a canonical `vct:///workspaces/<slug>` point (plain TEXT) or
  NULL ("not linked to any workspace" — the state of every pre-migration row
  and of every task started on a plain OS path).

  ## Why a separate migration

  An applied migration is frozen history, so `20260815000001_baseline_adoption`
  is untouched: a fresh install creates its 21 canonical columns and THIS
  migration appends the 22nd, exactly like `…00008_session_mode` and
  `…00009_task_pause_kind` appended theirs. SQLite appends an ALTERed column
  after the previous tail, which is an accepted tail shape (every query in this
  system is name-based; column order carries no meaning here).

  ## Guards: probe first, then one statement

  `PRAGMA table_info(tasks)` decides the branch, so a re-run (or a file that
  gained the column some other way) is a NO-OP that only re-asserts the
  post-shape:

    * `tasks` missing → `Ecto.MigrationError`, because
      `20260815000001_baseline_adoption` creates the table and a missing one
      means the chain was tampered with;
    * column present → skip the ALTER (re-run path);
    * column absent → `ALTER TABLE tasks ADD COLUMN linked_workspace_point TEXT`.

  Statements run via `repo().query!/3` in body order, never
  `Ecto.Migration.execute/1` (whose string commands are queued until
  `flush/0`, so an in-body probe would read pre-migration state).

  ## The index

  `idx_tasks_linked_workspace_point` serves the ONE new filter — "every task
  linked to workspace X" — as an index lookup instead of a `tasks` scan. It is
  a plain non-unique index on the single nullable column (many tasks link to
  ONE workspace, so uniqueness would be wrong), created with
  `IF NOT EXISTS` so the re-run path is idempotent too.

  ## Post-conditions

  `PRAGMA table_info(tasks)` must report the column with type TEXT and NOT NULL
  flag 0, and `PRAGMA index_list(tasks)` must list the index; anything else
  raises `Ecto.MigrationError` with an actionable message. There is
  deliberately NO no-backfill assertion: a RE-RUN of this migration after the
  store has linked tasks is legitimate, so non-NULL values are expected then.
  Defined as `up/0` (no `down/0`), like the siblings — dropping the column
  would discard the linkage.
  """

  use Ecto.Migration

  @table "tasks"
  @column "linked_workspace_point"
  @index "idx_tasks_linked_workspace_point"
  @statement_timeout 120_000

  # The one shape this migration adds: nullable TEXT, not a key. `notnull` is
  # 0 and the NULL default is the canonical "not linked" value.
  @column_spec {"TEXT", 0, 0}

  @spec up() :: :ok
  def up do
    observed = columns()

    cond do
      observed == [] ->
        raise Ecto.MigrationError,
              "task_workspace_linkage migration cannot run: the #{@table} table does not exist " <>
                "(20260815000001_baseline_adoption creates it, so the migration chain is out of " <>
                "order or was tampered with)"

      column?(observed) ->
        :ok

      true ->
        sql("ALTER TABLE #{@table} ADD COLUMN #{@column} TEXT")
    end

    create_index()
    assert_column!()
    assert_index!()
    :ok
  end

  ## Statements

  defp create_index do
    sql("CREATE INDEX IF NOT EXISTS #{@index} ON #{@table}(#{@column})")
  end

  defp sql(statement, params \\ []) do
    repo().query!(statement, params, timeout: @statement_timeout, log: false)
  end

  ## Introspection

  # PRAGMA table_info(<table>) rows: [cid, name, type, notnull, dflt_value, pk]
  # — kept as {name, type, notnull, pk} tuples so the post-condition can check
  # the type and flags, not just the name. An absent table reports [].
  defp columns do
    case repo().query("PRAGMA table_info(#{@table})", [], log: false) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [_cid, name, type, notnull, _default, pk] ->
          {name, type, notnull, pk}
        end)

      _other ->
        []
    end
  end

  defp column?(columns), do: Enum.any?(columns, fn {name, _t, _n, _p} -> name == @column end)

  defp index_names do
    case repo().query("PRAGMA index_list(#{@table})", [], log: false) do
      {:ok, %{rows: rows}} -> Enum.map(rows, fn [_seq, name | _rest] -> name end)
      _other -> []
    end
  end

  ## Post-conditions

  defp assert_column! do
    case Enum.filter(columns(), fn {name, _t, _n, _p} -> name == @column end) do
      [{@column, type, notnull, pk}] ->
        if {type, notnull, pk} == @column_spec do
          :ok
        else
          raise Ecto.MigrationError,
                "task_workspace_linkage migration failed: #{@table}.#{@column} must be a " <>
                  "nullable TEXT non-key column, got #{inspect({type, notnull, pk})}"
        end

      [] ->
        raise Ecto.MigrationError,
              "task_workspace_linkage migration failed: #{@table} has no #{@column} column " <>
                "after the ALTER (PRAGMA table_info reported " <>
                "#{inspect(Enum.map(columns(), &elem(&1, 0)))})"

      other ->
        raise Ecto.MigrationError,
              "task_workspace_linkage migration failed: #{@table}.#{@column} must be a " <>
                "nullable TEXT non-key column, got #{inspect(other)}"
    end
  end

  defp assert_index! do
    unless @index in index_names() do
      raise Ecto.MigrationError,
            "task_workspace_linkage migration failed: #{@index} is missing from " <>
              "PRAGMA index_list(#{@table}) (reported #{inspect(index_names())}) — the " <>
              "workspace-scoped task filter would fall back to a full table scan"
    end

    :ok
  end
end
