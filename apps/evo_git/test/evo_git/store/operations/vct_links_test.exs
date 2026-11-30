defmodule EvoGit.Store.Operations.VctLinksTest do
  @moduledoc """
  Tests for `EvoGit.Store.Operations.VctLinks` — the Ecto operations behind the
  Virtual Context Tree link table (`vct_links`).

  Pinned contracts:

    * `list/1` (and therefore `EvoGit.Store.list_vct_links/1`) is
      NEWEST-FIRST with a `nil` `last_opened_at` LAST and a deterministic
      `point ASC` tie-break, so callers never depend on SQLite's scan order;
    * `save/2` (and therefore `EvoGit.Store.save_vct_links/2`) treats the
      caller's list as the DESIRED WHOLE STATE and reconciles the table to it
      with a TRANSACTIONAL DIFF inside one immediate transaction: rows whose
      point disappeared are DELETED first, then every supplied row is inserted
      or replaced — so a re-pointed link can claim the UNIQUE `path` its
      previous owner held. An empty list still empties the table, a reader
      sees either the old table or the new one (never a half-written mix), and
      a failure AFTER the deletes rolls them back — the previous table
      survives intact;
    * the store facade maps a disk-full-class failure to
      `{:error, :disk_full}`;
    * the workspace columns cross the JSON boundary HERE: `members` is DECODED
      to an ordered list of maps on the way out (`NULL`/corrupt → `[]`, one
      warning per corrupt row) and ENCODED to JSON TEXT on the way in (absent
      or `nil` → `"[]"`, a non-list-of-maps value raises), while `path` may be
      `nil` and `description` stays plain TEXT.

  ## The disk-full arm

  Same technique as `test/evo_git/store_disk_full_test.exs`: `PRAGMA
  query_only = ON` on the store's OWN dynamic repo, reached through the
  sanctioned test seams `EvoGit.Store.__repo_pid__/1` +
  `XqliteEcto3.with_xqlite/2`. The pragma is CONNECTION-scoped, so the store is
  started with an explicit `pool_size: 1` — the armed connection IS the one
  every write is handed — and re-armed before each write because a read-only
  `BEGIN` failure makes the adapter tear the connection down.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias EvoGit.Store
  alias EvoGit.Store.Boot
  alias EvoGit.Store.Operations.VctLinks, as: Ops
  alias EvoGit.TestSupport.StoreTemplate

  setup_all do
    {:ok, %{copy_db: StoreTemplate.new!()}}
  end

  setup %{copy_db: copy_db} do
    stamp =
      "#{System.unique_integer([:positive])}_#{:os.getpid()}_#{System.system_time(:millisecond)}"

    root = Path.join(System.tmp_dir!(), "evogit_vct_links_#{stamp}")
    File.mkdir_p!(root)
    sqlite_path = Path.join(root, "tasks.sqlite")
    copy_db.(sqlite_path)
    on_exit(fn -> File.rm_rf(root) end)

    {:ok, root: root, sqlite_path: sqlite_path}
  end

  ## Helpers

  # Boots a SUPERVISED store on this test's database file. `pool_size: 1` is
  # only required by the disk-full arm (a connection-scoped pragma must be the
  # connection every write is handed); every other case passes the default.
  defp start_store!(sqlite_path, opts \\ []) do
    name = :"vct_links_test_store_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Store, Keyword.merge([data_dir: sqlite_path, name: name], opts)},
        id: name
      )
    )

    name
  end

  defp entry(point, path, name, last_opened_at \\ nil) do
    %{
      "point" => point,
      "path" => path,
      "name" => name,
      "kind" => "git",
      "last_opened_at" => last_opened_at
    }
  end

  # A WORKSPACE entry: no OS path of its own, an ORDERED member list and an
  # optional description — the shape the VCT layer writes for a workspace link.
  defp workspace_entry(point, name, members, description, last_opened_at \\ nil) do
    %{
      "point" => point,
      "path" => nil,
      "name" => name,
      "kind" => "workspace",
      "last_opened_at" => last_opened_at,
      "members" => members,
      "description" => description
    }
  end

  defp points(rows), do: Enum.map(rows, & &1["point"])

  ## Ordering

  describe "list/1 ordering" do
    test "is newest-first with nil last and a point ASC tie-break", %{sqlite_path: path} do
      store = start_store!(path)

      :ok =
        Store.save_vct_links(store, [
          entry("vct:///projects/nil_one", "/p/nil_one", "Nil One", nil),
          entry("vct:///projects/old", "/p/old", "Old", ~U[2020-01-01 00:00:00.000Z]),
          entry("vct:///projects/tie_b", "/p/tie_b", "Tie B", ~U[2023-05-05 10:00:00.500Z]),
          entry("vct:///projects/tie_a", "/p/tie_a", "Tie A", ~U[2023-05-05 10:00:00.500Z]),
          entry("vct:///projects/newest", "/p/newest", "Newest", ~U[2024-06-01 00:00:00.000Z]),
          entry("vct:///projects/nil_two", "/p/nil_two", "Nil Two", nil)
        ])

      assert points(Store.list_vct_links(store)) == [
               "vct:///projects/newest",
               "vct:///projects/tie_a",
               "vct:///projects/tie_b",
               "vct:///projects/old",
               "vct:///projects/nil_one",
               "vct:///projects/nil_two"
             ]
    end

    test "returns STRING-KEYED entries with a loaded DateTime", %{sqlite_path: path} do
      store = start_store!(path)
      at = ~U[2024-06-01 12:34:56.789Z]

      :ok = Store.save_vct_links(store, [entry("vct:///projects/alpha", "/p/a", "Alpha", at)])

      assert [
               %{
                 "point" => "vct:///projects/alpha",
                 "path" => "/p/a",
                 "name" => "Alpha",
                 "kind" => "git",
                 "last_opened_at" => %DateTime{} = loaded
               }
             ] = Store.list_vct_links(store)

      assert loaded == at
    end

    test "an empty table lists as []", %{sqlite_path: path} do
      store = start_store!(path)
      assert Store.list_vct_links(store) == []
    end
  end

  ## Desired-state diff writes

  describe "save/2 desired-state diff" do
    test "a smaller list removes the rows that are no longer present", %{sqlite_path: path} do
      store = start_store!(path)

      :ok =
        Store.save_vct_links(store, [
          entry("vct:///projects/alpha", "/p/a", "Alpha", ~U[2024-01-01 00:00:00Z]),
          entry("vct:///projects/beta", "/p/b", "Beta", ~U[2024-02-01 00:00:00Z]),
          entry("vct:///projects/gamma", "/p/c", "Gamma", ~U[2024-03-01 00:00:00Z])
        ])

      assert length(Store.list_vct_links(store)) == 3

      :ok =
        Store.save_vct_links(store, [
          entry("vct:///projects/beta", "/p/b", "Beta Renamed", ~U[2024-02-01 00:00:00Z])
        ])

      assert [%{"point" => "vct:///projects/beta", "name" => "Beta Renamed"}] =
               Store.list_vct_links(store)

      # An empty list empties the table (still one transaction).
      :ok = Store.save_vct_links(store, [])
      assert Store.list_vct_links(store) == []
    end

    test "a re-pointed link can claim the path its previous owner held", %{sqlite_path: path} do
      store = start_store!(path)

      :ok =
        Store.save_vct_links(store, [
          entry("vct:///projects/old", "/p/shared", "Old")
        ])

      # ONE desired state: the old point disappears and a NEW point takes its
      # exact OS path. The diff deletes the removed point BEFORE the upserts,
      # so the UNIQUE `path` index never sees two owners — a whole-table
      # insert-or-replace would fail here on the stale row.
      :ok =
        Store.save_vct_links(store, [
          entry("vct:///projects/new", "/p/shared", "New")
        ])

      assert [%{"point" => "vct:///projects/new", "path" => "/p/shared"}] =
               Store.list_vct_links(store)
    end

    test "an invalid entry raises before anything is written", %{sqlite_path: path} do
      # Operations-level, on a plain dynamic repo: the write path's non-disk-full
      # errors re-raise (by design), so the atomicity is asserted where it lives
      # — inside `save/2`'s single transaction — without killing a supervised
      # GenServer.
      {:ok, repo} = Boot.start_dynamic(path)

      :ok = Ops.save(repo, [entry("vct:///projects/kept", "/p/kept", "Kept", nil)])
      assert points(Ops.list(repo)) == ["vct:///projects/kept"]

      # Rows are normalized/validated BEFORE the diff runs, so the bad timestamp
      # raises with the previous table still intact (nothing was deleted yet).
      assert_raise ArgumentError, ~r/invalid vct_links.last_opened_at/, fn ->
        Ops.save(repo, [
          entry("vct:///projects/broken", "/p/broken", "Broken", "not-a-timestamp")
        ])
      end

      assert points(Ops.list(repo)) == ["vct:///projects/kept"]
      assert [%{"path" => "/p/kept"}] = Ops.list(repo)

      # Stopped from the TEST process (the dynamic repo is linked to it, so an
      # `on_exit/1` stop would race the test process's own exit).
      :ok = Boot.stop(repo)
    end

    test "a failure while writing the NEW rows rolls the deletes back", %{sqlite_path: path} do
      # Operations-level, like the invalid-entry case above. The desired state
      # drops BOTH stored links and adds one new one; a trigger makes that
      # insert abort deterministically, AFTER the diff's deletes ran inside the
      # same immediate transaction.
      {:ok, repo} = Boot.start_dynamic(path)

      :ok =
        Ops.save(repo, [
          entry("vct:///projects/kept", "/p/kept", "Kept", nil),
          entry("vct:///projects/dropped", "/p/dropped", "Dropped", nil)
        ])

      assert points(Ops.list(repo)) == ["vct:///projects/dropped", "vct:///projects/kept"]

      raw_exec_repo!(repo, """
      CREATE TRIGGER vct_links_reject_insert
      BEFORE INSERT ON vct_links
      BEGIN
        SELECT RAISE(ABORT, 'boom');
      END
      """)

      assert_raise XqliteEcto3.Error, ~r/boom/, fn ->
        Ops.save(repo, [entry("vct:///projects/new", "/p/new", "New", nil)])
      end

      # The whole diff rolled back: the DELETED rows are back and the new one
      # never landed.
      assert points(Ops.list(repo)) == ["vct:///projects/dropped", "vct:///projects/kept"]
      assert [%{"path" => "/p/dropped"}, %{"path" => "/p/kept"}] = Ops.list(repo)

      # The trigger was the only failure: once it is gone the SAME desired state
      # applies cleanly, so the rollback left nothing half-written behind.
      raw_exec_repo!(repo, "DROP TRIGGER vct_links_reject_insert")
      :ok = Ops.save(repo, [entry("vct:///projects/new", "/p/new", "New", nil)])
      assert points(Ops.list(repo)) == ["vct:///projects/new"]

      :ok = Boot.stop(repo)
    end

    test "accepts atom-keyed entries too", %{sqlite_path: path} do
      store = start_store!(path)

      :ok =
        Store.save_vct_links(store, [
          %{point: "vct:///projects/atom", path: "/p/atom", name: "Atom"}
        ])

      assert [%{"point" => "vct:///projects/atom", "kind" => "git", "name" => "Atom"}] =
               Store.list_vct_links(store)
    end
  end

  ## Workspace links (`members` + `description`)

  describe "workspace links" do
    test "round-trips the member list IN ORDER plus the description", %{sqlite_path: path} do
      store = start_store!(path)

      # Order is significant, and a member may be point-only or path-only — both
      # shapes must survive verbatim.
      members = [
        %{"point" => "vct:///projects/beta", "path" => nil},
        %{"point" => nil, "path" => "/p/legacy"},
        %{"point" => "vct:///projects/alpha", "path" => "/p/a"}
      ]

      :ok =
        Store.save_vct_links(store, [
          workspace_entry("vct:///workspaces/all", "All", members, "everything I touch")
        ])

      assert [
               %{
                 "point" => "vct:///workspaces/all",
                 "path" => nil,
                 "name" => "All",
                 "kind" => "workspace",
                 "members" => ^members,
                 "description" => "everything I touch"
               }
             ] = Store.list_vct_links(store)

      # Stored as ONE JSON TEXT array (never a NULL column, never binary blobs).
      assert [["vct:///workspaces/all", encoded]] =
               raw_rows!(store, "SELECT point, members FROM vct_links")

      assert Jason.decode!(encoded) == members
    end

    test "a link with no members key and no description reads back as []/nil",
         %{sqlite_path: path} do
      store = start_store!(path)

      # `entry/4` carries neither key: a git link, i.e. the pre-workspace shape.
      :ok = Store.save_vct_links(store, [entry("vct:///projects/plain", "/p/plain", "Plain")])

      assert [%{"members" => [], "description" => nil}] = Store.list_vct_links(store)

      # An absent key is persisted as the EMPTY array, so the read never has to
      # special-case it.
      assert [["[]"]] = raw_rows!(store, "SELECT members FROM vct_links")
    end

    test "a pre-workspace row with NULL members and NULL description reads as []/nil",
         %{sqlite_path: path} do
      store = start_store!(path)

      :ok = Store.save_vct_links(store, [entry("vct:///projects/old", "/p/old", "Old")])

      # What a row written by the OLD five-column table actually holds.
      raw_exec!(store, "UPDATE vct_links SET members = NULL, description = NULL")

      assert [%{"members" => [], "description" => nil, "path" => "/p/old"}] =
               Store.list_vct_links(store)
    end

    test "an undecodable or non-list members column degrades to []", %{sqlite_path: path} do
      store = start_store!(path)

      :ok =
        Store.save_vct_links(store, [
          entry("vct:///projects/a", "/p/a", "A"),
          entry("vct:///projects/b", "/p/b", "B")
        ])

      raw_exec!(store, "UPDATE vct_links SET members = 'not json' WHERE point = ?", [
        "vct:///projects/a"
      ])

      raw_exec!(store, "UPDATE vct_links SET members = '{\"point\":\"x\"}' WHERE point = ?", [
        "vct:///projects/b"
      ])

      # One warning per corrupt row, and the rest of the table is unaffected —
      # a bad column never takes the whole link list down.
      log =
        capture_log(fn ->
          assert Enum.map(Store.list_vct_links(store), & &1["members"]) == [[], []]
        end)

      assert log =~ "vct:///projects/a"
      assert log =~ "vct:///projects/b"
    end

    test "a members value that is not a list of maps raises at the write boundary",
         %{sqlite_path: path} do
      # Operations-level, like the last_opened_at case above: a write that
      # raises crashes the writer, so the contract is asserted where it lives.
      {:ok, repo} = Boot.start_dynamic(path)
      :ok = Ops.save(repo, [entry("vct:///projects/kept", "/p/kept", "Kept")])

      for bad <- ["not-a-list", %{"point" => "vct:///projects/a"}, ["not a map"], [1, 2]] do
        assert_raise ArgumentError, ~r/invalid vct_links.members/, fn ->
          Ops.save(repo, [
            %{
              "point" => "vct:///workspaces/bad",
              "path" => nil,
              "name" => "Bad",
              "kind" => "workspace",
              "members" => bad
            }
          ])
        end
      end

      # Every raise happened before the diff ran, so the previous table survives.
      assert points(Ops.list(repo)) == ["vct:///projects/kept"]

      :ok = Boot.stop(repo)
    end

    test "atom-keyed workspace entries are accepted too", %{sqlite_path: path} do
      store = start_store!(path)

      :ok =
        Store.save_vct_links(store, [
          %{
            point: "vct:///workspaces/atom",
            path: nil,
            name: "Atom",
            kind: "workspace",
            members: [%{point: "vct:///projects/a", path: nil}],
            description: "desc"
          }
        ])

      assert [
               %{
                 "members" => [%{"point" => "vct:///projects/a", "path" => nil}],
                 "description" => "desc"
               }
             ] = Store.list_vct_links(store)
    end
  end

  ## Disk full

  describe "disk-full mapping" do
    test "save_vct_links/2 returns {:error, :disk_full} and changes nothing",
         %{sqlite_path: path} do
      store = start_store!(path, pool_size: 1)

      :ok = Store.save_vct_links(store, [entry("vct:///projects/kept", "/p/kept", "Kept")])

      set_query_only(store, "ON")

      log =
        capture_log(fn ->
          assert {:error, :disk_full} =
                   Store.save_vct_links(store, [
                     entry("vct:///projects/new", "/p/new", "New")
                   ])
        end)

      assert log =~ "disk", "expected an actionable disk-full warning, got: #{log}"

      set_query_only(store, "OFF")

      # The store survived the failed write and the previous table is intact.
      assert Process.alive?(Process.whereis(store))
      assert points(Store.list_vct_links(store)) == ["vct:///projects/kept"]

      # A retried write succeeds once the condition clears.
      assert :ok =
               Store.save_vct_links(store, [
                 entry("vct:///projects/new", "/p/new", "New")
               ])

      assert points(Store.list_vct_links(store)) == ["vct:///projects/new"]
    end
  end

  # See the moduledoc: a connection-scoped pragma on the store's one pooled
  # connection.
  defp set_query_only(store, value) do
    repo_pid = Store.__repo_pid__(store)

    :ok =
      XqliteEcto3.with_xqlite(repo_pid, fn conn ->
        {:ok, _} = XqliteNIF.query(conn, "PRAGMA query_only = #{value}", [])
        :ok
      end)
  end

  # Raw write / read on the store's own pooled connection: the only way to plant
  # a value the operations module would never write (a NULL `members` column, an
  # undecodable one) or to observe the exact bytes it did write.
  defp raw_exec!(store, statement, params \\ []) do
    :ok =
      XqliteEcto3.with_xqlite(Store.__repo_pid__(store), fn conn ->
        {:ok, _} = XqliteNIF.query(conn, statement, params)
        :ok
      end)
  end

  defp raw_rows!(store, statement, params \\ []) do
    XqliteEcto3.with_xqlite(Store.__repo_pid__(store), fn conn ->
      {:ok, %{rows: rows}} = XqliteNIF.query(conn, statement, params)
      rows
    end)
  end

  # Raw DDL on a DYNAMIC repo PID (the rollback arm drives `Ops.save/2`
  # directly, so there is no named store to resolve a repo pid through).
  defp raw_exec_repo!(repo, statement, params \\ []) do
    :ok =
      XqliteEcto3.with_xqlite(repo, fn conn ->
        {:ok, _} = XqliteNIF.query(conn, statement, params)
        :ok
      end)
  end
end
