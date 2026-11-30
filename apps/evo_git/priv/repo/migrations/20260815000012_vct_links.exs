defmodule EvoGit.Repo.Migrations.VctLinks do
  @moduledoc """
  Renames `vct_mounts` to `vct_links`, the Virtual Context Tree (VCT) LINK table.

  ## 1. The rename

  `ALTER TABLE vct_mounts RENAME TO vct_links` — the seven columns, their
  declared types, their notnull/pk flags and the UNIQUE `path` index all stay
  exactly as `20260815000011_vct_workspace_mounts` left them:

  | column           | type | notes |
  |------------------|------|-------|
  | `point`          | TEXT | PRIMARY KEY NOT NULL — the canonical `vct:///…` point |
  | `path`           | TEXT | UNIQUE, NULLABLE — the absolute OS path a git link binds to |
  | `name`           | TEXT | NOT NULL — display name |
  | `kind`           | TEXT | NOT NULL — link kind, `"git"` or `"workspace"` |
  | `last_opened_at` | TEXT | ISO-8601 TEXT, or NULL for a link never opened |
  | `members`        | TEXT | NULLABLE — a JSON ARRAY of member maps, in order |
  | `description`    | TEXT | NULLABLE — an optional free-text description |

  No row is rewritten, re-derived, added or dropped, and the name change is the
  ONLY mutation: a rename keeps every row, every value and the table's identity
  (`CREATE TABLE`/`INSERT … SELECT`/`DROP`/`RENAME` would re-derive the
  autoindex and risk a partial copy). The legacy name survives only in
  `20260815000007_vct_mounts` and `20260815000011_vct_workspace_mounts`, which
  legitimately keep creating/rebuilding `vct_mounts` as frozen history; this
  migration is the ONE place the history is brought to the current name, so a
  fresh database ends with `vct_links` and no `vct_mounts`.

  ## 2. The guards (explicit SQLite, no Postgres syntax)

  SQLite has no `ALTER TABLE … RENAME COLUMN`-style conditional, so every state
  is probed with `sqlite_master` + `PRAGMA table_info` before anything runs,
  which makes a re-run — or a partially-upgraded file — a no-op:

    * `vct_links` already exists → nothing to rename, the post-shape is
      asserted only (this is the re-run path);
    * `vct_links` does not exist and `vct_mounts` does → the pre-shape of
      `vct_mounts` is asserted, then the table is renamed;
    * neither table exists → `Ecto.MigrationError`, because
      `20260815000007_vct_mounts` creates the table and a missing one means the
      chain was tampered with (creating an empty link table here would hide
      that);
    * both exist → `Ecto.MigrationError`, because there is no way to tell which
      one holds the live rows, and merging them is not this migration's job.

  ## 3. Self-contained on purpose

  An applied migration is frozen history and must keep working forever, even
  after `EvoGit.VCT`, `EvoGit.VCT.Table` or `EvoGit.Store` are refactored, so
  this file calls no application code at all: the table names, column list and
  DDL are inlined.

  ## 4. Statements and post-conditions

  Statements run via `repo().query!/3` in body order, never
  `Ecto.Migration.execute/1` (whose string commands are queued until `flush/0`,
  so an in-body probe would read pre-migration state). Every statement is a
  single SQL statement, and the rename shares the migration's own transaction
  with the probes, so a failure leaves `vct_mounts` (and its rows) untouched.

  Post-conditions raise `Ecto.MigrationError` with an actionable message:
  `PRAGMA table_info(vct_links)` must report EXACTLY the seven canonical
  columns in order with the declared types/notnull/pk flags, and one UNIQUE
  index must cover exactly `["path"]`. That index is located by INSPECTING
  `PRAGMA index_list` + `PRAGMA index_info` rather than by its name: SQLite
  names a table-level autoindex `sqlite_autoindex_<table>_<n>`, and the number
  depends on the declaration order of the primary key and the UNIQUE column.

  Defined as `up/0` (no `down/0`), like the siblings: renaming back would not
  restore anything a newer codebase reads, and the historical name belongs to
  the frozen migrations 7 and 11.
  """

  use Ecto.Migration

  @legacy_table "vct_mounts"
  @table "vct_links"
  @statement_timeout 120_000

  # {name, declared type, notnull, pk} — the shape `PRAGMA table_info` must
  # report, in physical order. Identical to migration 11's list: the rename
  # changes the table NAME only.
  @columns [
    {"point", "TEXT", 1, 1},
    {"path", "TEXT", 0, 0},
    {"name", "TEXT", 1, 0},
    {"kind", "TEXT", 1, 0},
    {"last_opened_at", "TEXT", 0, 0},
    {"members", "TEXT", 0, 0},
    {"description", "TEXT", 0, 0}
  ]

  @spec up() :: :ok
  def up do
    cond do
      table_exists?(@table) and table_exists?(@legacy_table) ->
        raise Ecto.MigrationError,
              "both #{@table} and #{@legacy_table} exist, so the rename cannot run: " <>
                "only one of them may hold the VCT link rows " <>
                "(drop or merge the stale table by hand, then re-run the migrations)"

      table_exists?(@table) ->
        :ok

      table_exists?(@legacy_table) ->
        assert_pre_shape!()
        rename_table()

      true ->
        raise Ecto.MigrationError,
              "neither #{@table} nor #{@legacy_table} exists, so the rename cannot run: " <>
                "20260815000007_vct_mounts creates #{@legacy_table} and must have been " <>
                "applied first (the migration chain is out of order or was tampered with)"
    end

    assert_table_shape!()
    assert_unique_path!()
    :ok
  end

  ## The rename

  # ONE statement: SQLite carries the rows, the column definitions and the
  # UNIQUE `path` index across the rename itself, so nothing can diverge.
  defp rename_table do
    sql("ALTER TABLE #{@legacy_table} RENAME TO #{@table}")
  end

  ## Pre-condition

  # The table must already have the seven-column shape migration 11 produced;
  # anything else means this rename would carry a half-built table forward.
  defp assert_pre_shape! do
    observed = column_specs(@legacy_table)

    if observed != @columns do
      raise Ecto.MigrationError,
            "#{@legacy_table} does not have the expected shape before the rename to " <>
              "#{@table}: expected #{inspect(@columns)}, got #{inspect(observed)} " <>
              "(from PRAGMA table_info(#{@legacy_table}))"
    end

    :ok
  end

  ## Post-conditions

  defp assert_table_shape! do
    observed = column_specs(@table)

    if observed != @columns do
      raise Ecto.MigrationError,
            "#{@table} does not have the expected shape: " <>
              "expected #{inspect(@columns)}, got #{inspect(observed)} " <>
              "(from PRAGMA table_info(#{@table}))"
    end

    :ok
  end

  # One UNIQUE index must cover exactly `path`. Located by its COLUMNS, never by
  # its name: a renamed table's autoindex name is derived from the table name
  # (`sqlite_autoindex_<table>_<n>`), and the number depends on the declaration
  # order of the primary key and the UNIQUE column.
  defp assert_unique_path! do
    covered =
      @table
      |> unique_index_names()
      |> Enum.map(&index_columns/1)

    unless ["path"] in covered do
      raise Ecto.MigrationError,
            "#{@table}.path is not UNIQUE after the rename: " <>
              "the UNIQUE indexes cover #{inspect(covered)} " <>
              "(from PRAGMA index_list(#{@table}))"
    end

    :ok
  end

  # The names of every UNIQUE index on the table.
  defp unique_index_names(table) do
    "PRAGMA index_list(#{table})"
    |> query_rows()
    |> Enum.flat_map(fn
      [_seq, name, 1, _origin, _partial] -> [name]
      _other -> []
    end)
  end

  # PRAGMA index_info(<index>) rows: [seqno, cid, name] — the covered columns in
  # index order (`cid` and `name` are NULL for an expression index).
  defp index_columns(index_name) do
    "PRAGMA index_info(#{quote_name(index_name)})"
    |> query_rows()
    |> Enum.map(fn
      [_seqno, _cid, column] -> column
      [_seqno, _cid] -> nil
    end)
  end

  ## Introspection helpers

  # PRAGMA table_info(<table>) rows: [cid, name, type, notnull, dflt_value, pk].
  defp column_specs(table) do
    table
    |> column_info_rows()
    |> Enum.map(fn [_cid, name, type, notnull, _default, pk] ->
      {name, type, notnull, pk}
    end)
  end

  defp column_info_rows(table) do
    case repo().query("PRAGMA table_info(#{table})", [], log: false) do
      {:ok, %{rows: rows}} -> rows
      _other -> []
    end
  end

  defp query_rows(statement) do
    statement
    |> repo().query!([], timeout: @statement_timeout, log: false)
    |> Map.fetch!(:rows)
  end

  defp table_exists?(table) do
    statement = "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?"

    case repo().query(statement, [table], log: false) do
      {:ok, %{rows: [_ | _]}} -> true
      _other -> false
    end
  end

  # A PRAGMA takes a bare identifier, so a quoted name is spelled with SQL
  # string-literal quoting (single quotes escaped by doubling).
  defp quote_name(name) when is_binary(name) do
    "'" <> String.replace(name, "'", "''") <> "'"
  end

  defp sql(statement, params \\ []) do
    repo().query!(statement, params, timeout: @statement_timeout, log: false)
  end
end
