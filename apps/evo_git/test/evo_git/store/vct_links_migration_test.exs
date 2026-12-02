defmodule EvoGit.Store.VctLinksMigrationTest do
  @moduledoc """
  `20260815000012_vct_links` — the migration that renames the Virtual Context
  Tree (VCT) table from the historical `vct_mounts` to the CURRENT `vct_links`.

  The rename is the ONLY mutation: `ALTER TABLE vct_mounts RENAME TO vct_links`
  carries the seven columns, their declared types, their notnull/pk flags, the
  UNIQUE `path` index and every row across untouched. No row is rewritten,
  re-derived, added or dropped.

  Five audiences, one suite:

    * a FRESH database → the whole chain runs and ends on `vct_links` with the
      seven canonical columns, NO `vct_mounts` (and no rebuild scratch table),
      and one UNIQUE index covering exactly `path`
    * a RE-RUN after the rename → driving `up/0` again on the already-renamed
      table is a no-op (the migration's own guard, not the migrator's
      bookkeeping): no raise, no row loss, no shape drift, and the version is
      stamped again
    * a PRE-12 database (the post-`…00011` `vct_mounts` table) → every row
      survives BYTE-IDENTICALLY through the rename, including a workspace row
      (`path` NULL, `members` JSON) and a never-opened row, and the shape plus
      the UNIQUE `path` index travel with it
    * NEITHER table → `Ecto.MigrationError` naming
      `20260815000007_vct_mounts` (the create site), because creating an empty
      link table here would hide a tampered chain
    * BOTH tables → `Ecto.MigrationError`, because there is no way to tell which
      one holds the live rows; both are left exactly as they were

  Fixtures are crafted with RAW xqlite (never through the migration modules), so
  the pre-12 DDL below is what `20260815000011_vct_workspace_mounts` itself
  builds.

  ## Pinned properties

    * IDENTITY — the rename preserves `point`/`path`/`name`/`kind`/
      `last_opened_at`/`members`/`description` byte for byte, in physical order
    * UNIQUENESS — exactly one UNIQUE index covers `path`, located by its
      COLUMNS: a renamed table re-derives its autoindex name
      (`sqlite_autoindex_vct_links_<n>`), so a name assertion would be brittle
    * NAMES — after the chain `vct_links` exists and `vct_mounts` does not
      (`vct_mounts_new` from the `…00011` rebuild is gone in both states)
  """

  use ExUnit.Case, async: true

  alias EvoGit.Repo
  alias EvoGit.Store.Boot
  alias EvoGit.Store.RepoScope

  # The seven columns of the link table, in physical order — the projection
  # `EvoGit.Store.list_vct_links/1` reads.
  @link_columns ~w(point path name kind last_opened_at members description)

  # `PRAGMA table_info(vct_links)` — [cid, name, type, notnull, dflt, pk] —
  # identical to `…00011`'s post-rebuild shape: the rename changes the table
  # NAME only.
  @link_table_info [
    [0, "point", "TEXT", 1, nil, 1],
    [1, "path", "TEXT", 0, nil, 0],
    [2, "name", "TEXT", 1, nil, 0],
    [3, "kind", "TEXT", 1, nil, 0],
    [4, "last_opened_at", "TEXT", 0, nil, 0],
    [5, "members", "TEXT", 0, nil, 0],
    [6, "description", "TEXT", 0, nil, 0]
  ]

  # The PRE-12 table, exactly as `20260815000011_vct_workspace_mounts` builds
  # it: `path` nullable and UNIQUE, `members`/`description` at the tail.
  @pre_link_ddl """
  CREATE TABLE vct_mounts (
    point TEXT PRIMARY KEY NOT NULL,
    path TEXT UNIQUE,
    name TEXT NOT NULL,
    kind TEXT NOT NULL,
    last_opened_at TEXT,
    members TEXT,
    description TEXT
  )
  """

  # The same shape under the CURRENT name — the second half of the BOTH-tables
  # state a half-finished manual rename leaves behind.
  @link_ddl """
  CREATE TABLE vct_links (
    point TEXT PRIMARY KEY NOT NULL,
    path TEXT UNIQUE,
    name TEXT NOT NULL,
    kind TEXT NOT NULL,
    last_opened_at TEXT,
    members TEXT,
    description TEXT
  )
  """

  # Ecto's OWN `schema_migrations` DDL, byte-identical to what
  # `Ecto.Migration.SchemaMigration.ensure_schema_migrations_table!/3` emits
  # through `xqlite_ecto3`.
  @schema_migrations_ddl """
  CREATE TABLE "schema_migrations" ("version" INTEGER PRIMARY KEY, "inserted_at" TEXT)
  """

  # Every shipped version EXCEPT `…00012` — the pre-rename state, in which the
  # rename is the ONLY pending migration (version 10 is RETIRED and must never
  # be reused).
  @pre_link_versions [
    20_260_815_000_001,
    20_260_815_000_002,
    20_260_815_000_003,
    20_260_815_000_004,
    20_260_815_000_005,
    20_260_815_000_006,
    20_260_815_000_007,
    20_260_815_000_008,
    20_260_815_000_009,
    20_260_815_000_011
  ]

  @links_version 20_260_815_000_012
  @links_module EvoGit.Repo.Migrations.VctLinks

  # The pre-12 `tasks` table: this suite is about the LINK table, but a real
  # pre-12 file also carries `tasks`, and migration 13 (the annotation column
  # every fixture boot also runs) refuses to run without it.
  @tasks_ddl """
  CREATE TABLE tasks (
    id TEXT PRIMARY KEY,
    type TEXT,
    status TEXT NOT NULL,
    opts TEXT,
    project_path TEXT,
    updated_at TEXT
  )
  """

  # The task → workspace ANNOTATION column + index (migration 13) — the last
  # shipped version, run by every fixture boot after the rename.
  @linked_workspace_point_version 20_260_815_000_013

  # Every shipped version, ascending — what a FRESH boot stamps.
  @shipped_versions @pre_link_versions ++ [@links_version, @linked_workspace_point_version]

  @stamped_at "2026-08-15 00:00:00"

  # A workspace link's ordered member list, as the JSON TEXT the store writes.
  @workspace_members ~S([{"point":"vct:///projects/alpha","path":null},{"point":null,"path":"/home/user/projects/beta"}])

  # The rows a real install carries: a RESERVED system link, two git links (one
  # with a description, one never opened) and a WORKSPACE link whose `path` is
  # NULL and whose `members` is JSON.
  @link_rows [
    {"vct:///genesis-source", "/home/user/.local/share/genesis/genesis-source", "genesis-source",
     "git", "2025-01-01T00:00:00.000Z", nil, nil},
    {"vct:///projects/alpha", "/home/user/projects/alpha", "Alpha", "git",
     "2025-01-04T00:00:00.000Z", nil, "the main project"},
    {"vct:///projects/beta", "/home/user/projects/beta", "Beta", "git", nil, nil, nil},
    {"vct:///workspaces/first", nil, "First", "workspace", "2025-01-02T00:00:00.000Z",
     @workspace_members, "everything I touch"}
  ]

  setup do
    stamp =
      "#{System.system_time(:millisecond)}_#{:os.getpid()}_#{System.unique_integer([:positive])}"

    root = Path.join(System.tmp_dir!(), "evogit_vct_links_mig_#{stamp}_#{inspect(self())}")

    # The fresh-database cases boot a repo straight into this root, so it must
    # exist before SQLite can create the file inside it.
    File.mkdir_p!(root)

    on_exit(fn -> File.rm_rf(root) end)
    {:ok, %{root: root}}
  end

  # ── (a) A fresh database: the chain ENDS on vct_links ─────────────────────

  describe "a fresh database" do
    test "runs the whole chain and ends on vct_links with no vct_mounts", %{root: root} do
      path = Path.join(root, "fresh.sqlite")
      refute File.exists?(path)

      pid = start_repo!(path)

      assert Boot.run_migrations(pid) == @shipped_versions
      assert migration_versions(pid) == @shipped_versions

      tables = table_names(pid)
      assert "vct_links" in tables
      # The rename is the LAST VCT step, and `…00011`'s rebuild scratch table
      # was already renamed onto `vct_mounts` before that.
      refute "vct_mounts" in tables
      refute "vct_mounts_new" in tables

      assert query_rows(pid, "PRAGMA table_info(vct_links)") == @link_table_info

      # ONE UNIQUE index covers exactly `path`, located by its COLUMNS (the
      # rename re-derives the autoindex name from the table name): `point`
      # (the TEXT primary key) is the other unique index.
      assert unique_index_columns(pid) == [["path"], ["point"]]

      assert query_rows(pid, select_links_sql("vct_links")) == []
    end
  end

  # ── (b) A re-run after the rename: the guard, not the bookkeeping ─────────

  describe "a re-run after the rename" do
    test "driving up/0 again on the already-renamed table is a no-op", %{root: root} do
      path = Path.join(root, "rerun.sqlite")

      pid = start_repo!(path)
      assert Boot.run_migrations(pid) == @shipped_versions

      insert_links!(pid, @link_rows)

      snapshot =
        {query_rows(pid, select_links_sql("vct_links")),
         query_rows(pid, "PRAGMA table_info(vct_links)"), unique_index_columns(pid)}

      assert elem(snapshot, 0) == expected_rows()

      # Forget the version stamp so the migrator RUNS the body again: this is
      # `up/0` executed twice against the already-renamed table, and its own
      # "already `vct_links`" guard is what must make the second run a no-op
      # rather than attempt a rename of a table that no longer exists.
      assert_query!(pid, "DELETE FROM schema_migrations WHERE version = ?", [@links_version])

      assert Ecto.Migrator.up(Repo, @links_version, @links_module, dynamic_repo: pid) == :ok

      # Nothing duplicated, nothing lost, no shape or index drift, no raise.
      assert {query_rows(pid, select_links_sql("vct_links")),
              query_rows(pid, "PRAGMA table_info(vct_links)"), unique_index_columns(pid)} ==
               snapshot

      refute "vct_mounts" in table_names(pid)

      # The migrator stamped the version again, so the database is back at the
      # full shipped ledger.
      assert migration_versions(pid) == @shipped_versions
    end
  end

  # ── (c) The PRE-12 state: only vct_mounts exists ──────────────────────────

  describe "a pre-12 database that only has vct_mounts" do
    test "renames the table and carries every row BYTE-IDENTICALLY", %{root: root} do
      path = Path.join(root, "rename.sqlite")
      build_pre_link_db!(path, @link_rows, @pre_link_ddl)

      # Ground truth BEFORE boot: the historical name, the seven-column shape
      # and every value (NULL `path`, JSON `members`, never-opened row).
      assert raw_column_names!(path, "vct_mounts") == @link_columns
      assert raw_link_rows!(path, "vct_mounts") == expected_rows()
      refute "vct_links" in raw_table_names!(path)

      pid = start_repo!(path)

      # The pending set: the rename and the annotation migration after it.
      assert Boot.run_migrations(pid) == [@links_version, @linked_workspace_point_version]
      assert migration_versions(pid) == @shipped_versions

      tables = table_names(pid)
      assert "vct_links" in tables
      refute "vct_mounts" in tables
      refute "vct_mounts_new" in tables

      # The shape and the UNIQUE `path` index travel with the rename.
      assert query_rows(pid, "PRAGMA table_info(vct_links)") == @link_table_info
      assert unique_index_columns(pid) == [["path"], ["point"]]

      # Not one value changed: the same seven columns, byte for byte, straight
      # through the repo and straight off disk.
      assert query_rows(pid, select_links_sql("vct_links")) == expected_rows()
      assert raw_link_rows!(path, "vct_links") == expected_rows()

      # The workspace row is still a workspace row (NULL path, member list).
      assert query_rows(
               pid,
               "SELECT path, kind, members, description FROM vct_links " <>
                 "WHERE point = 'vct:///workspaces/first'"
             ) == [[nil, "workspace", @workspace_members, "everything I touch"]]
    end
  end

  # ── (d) Neither table: refuse instead of creating an empty one ────────────

  describe "a database with neither VCT table" do
    test "refuses to run and names the migration that creates it", %{root: root} do
      path = Path.join(root, "neither.sqlite")
      build_stamped_db!(path)

      pid = start_repo!(path)

      error = assert_raise Ecto.MigrationError, fn -> Boot.run_migrations(pid) end
      message = Exception.message(error)

      assert message =~ "neither vct_links nor vct_mounts exists"
      # The message names the CREATE site, so an operator knows which frozen
      # migration should have produced the table.
      assert message =~ "20260815000007_vct_mounts"

      # Nothing was created to paper over the missing table, and the rename is
      # still pending so the next boot retries it once the chain is repaired.
      tables = table_names(pid)
      refute "vct_links" in tables
      refute "vct_mounts" in tables
      assert migration_versions(pid) == @pre_link_versions
    end
  end

  # ── (e) Both tables: refuse to guess which one holds the rows ─────────────

  describe "a database with both tables" do
    test "refuses to guess which one holds the rows and leaves both untouched", %{root: root} do
      path = Path.join(root, "both.sqlite")
      build_pre_link_db!(path, @link_rows, @pre_link_ddl)

      # A second, CURRENT-name table beside the historical one, with its own
      # row: a half-finished manual rename leaves exactly this.
      exec_raw!(path, @link_ddl)
      exec_raw!(path, insert_links_sql("vct_links"), current_link_row())

      pid = start_repo!(path)

      error = assert_raise Ecto.MigrationError, fn -> Boot.run_migrations(pid) end
      assert Exception.message(error) =~ "both vct_links and vct_mounts exist"

      # Both tables and both row sets are exactly as they were: the guard raised
      # before any statement ran, so no library merge invented a winner.
      tables = table_names(pid)
      assert "vct_links" in tables
      assert "vct_mounts" in tables

      assert query_rows(pid, select_links_sql("vct_mounts")) == expected_rows()

      assert query_rows(pid, select_links_sql("vct_links")) == [
               [
                 "vct:///projects/current",
                 "/home/user/projects/current",
                 "Current",
                 "git",
                 nil,
                 nil,
                 nil
               ]
             ]

      assert migration_versions(pid) == @pre_link_versions
    end
  end

  # ── Fixtures / helpers ────────────────────────────────────────────────────

  defp expected_rows, do: Enum.sort_by(@link_rows, &elem(&1, 0)) |> Enum.map(&Tuple.to_list/1)

  defp current_link_row do
    ["vct:///projects/current", "/home/user/projects/current", "Current", "git", nil, nil, nil]
  end

  defp select_links_sql(table) do
    "SELECT #{Enum.join(@link_columns, ", ")} FROM #{table} ORDER BY point"
  end

  defp insert_links_sql(table) do
    "INSERT INTO #{table} (#{Enum.join(@link_columns, ", ")}) " <>
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)"
  end

  # Raw xqlite: a PRE-12 file — the given VCT table DDL plus a
  # `schema_migrations` stamped with every shipped version EXCEPT `…00012`, so
  # the rename is the ONLY pending migration — and then the fixture rows.
  defp build_pre_link_db!(path, rows, ddl) do
    File.mkdir_p!(Path.dirname(path))
    {:ok, conn} = Xqlite.open(path, journal_mode: :wal, synchronous: :normal)

    for statement <- [ddl, @tasks_ddl, @schema_migrations_ddl], do: exec!(conn, statement)

    for version <- @pre_link_versions do
      exec!(conn, "INSERT INTO schema_migrations (version, inserted_at) VALUES (?1, ?2)", [
        version,
        @stamped_at
      ])
    end

    for row <- rows, do: exec!(conn, insert_links_sql("vct_mounts"), Tuple.to_list(row))

    :ok = XqliteNIF.close(conn)
    :ok
  end

  # Raw xqlite: the version ledger alone, stamped with every PRE-12 version —
  # a file whose VCT table was dropped by hand.
  defp build_stamped_db!(path) do
    File.mkdir_p!(Path.dirname(path))
    {:ok, conn} = Xqlite.open(path, journal_mode: :wal, synchronous: :normal)

    exec!(conn, @schema_migrations_ddl)

    for version <- @pre_link_versions do
      exec!(conn, "INSERT INTO schema_migrations (version, inserted_at) VALUES (?1, ?2)", [
        version,
        @stamped_at
      ])
    end

    :ok = XqliteNIF.close(conn)
    :ok
  end

  defp insert_links!(pid, rows) do
    for row <- rows do
      assert_query!(pid, insert_links_sql("vct_links"), Tuple.to_list(row))
    end
  end

  defp exec!(conn, sql, params \\ []), do: {:ok, _} = XqliteNIF.query(conn, sql, params)

  # Raw write on an existing file, outside any repo (fixture setup only).
  defp exec_raw!(path, sql, params \\ []) do
    {:ok, conn} = Xqlite.open(path, journal_mode: :wal, synchronous: :normal)
    exec!(conn, sql, params)
    :ok = XqliteNIF.close(conn)
    :ok
  end

  defp raw_column_names!(path, table) do
    {:ok, conn} = Xqlite.open(path, journal_mode: :wal, synchronous: :normal)

    {:ok, %{rows: rows}} = XqliteNIF.query(conn, "PRAGMA table_info(#{table})", [])

    :ok = XqliteNIF.close(conn)
    Enum.map(rows, fn [_cid, name | _rest] -> name end)
  end

  # Every row of `table` in `point` order, read straight off disk (no repo, no
  # app code), so the values are ground truth before AND after the boot.
  defp raw_link_rows!(path, table) do
    {:ok, conn} = Xqlite.open(path, journal_mode: :wal, synchronous: :normal)

    {:ok, %{rows: rows}} = XqliteNIF.query(conn, select_links_sql(table), [])

    :ok = XqliteNIF.close(conn)
    rows
  end

  defp raw_table_names!(path) do
    {:ok, conn} = Xqlite.open(path, journal_mode: :wal, synchronous: :normal)

    {:ok, %{rows: rows}} =
      XqliteNIF.query(conn, "SELECT name FROM sqlite_master WHERE type = 'table'", [])

    :ok = XqliteNIF.close(conn)
    Enum.map(rows, &hd/1)
  end

  # Every UNIQUE index's covered columns, sorted — the name-independent way to
  # assert `path` is UNIQUE (the rename re-derives the autoindex name).
  defp unique_index_columns(pid) do
    pid
    |> query_rows("PRAGMA index_list(vct_links)")
    |> Enum.flat_map(fn
      [_seq, name, 1, _origin, _partial] -> [name]
      _other -> []
    end)
    |> Enum.map(fn name ->
      pid
      |> query_rows("PRAGMA index_info('#{name}')")
      |> Enum.map(fn [_seqno, _cid, column] -> column end)
    end)
    |> Enum.sort()
  end

  defp table_names(pid) do
    pid
    |> query_rows("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
    |> List.flatten()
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
