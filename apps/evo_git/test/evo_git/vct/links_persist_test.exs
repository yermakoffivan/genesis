defmodule EvoGit.VCT.LinksPersistTest do
  @moduledoc """
  Pins the two DATA-LOSS rules of the VCT link table.

    * An undecodable persisted row is PRESERVED: `EvoGit.VCT.Links.load_table/1`
      reports it separately and `EvoGit.VCT` writes it back verbatim on every
      persist, so a boot that merges a system link or backfills a project can
      never delete it.
    * A FAILED link read is UNKNOWN, never empty: boot keeps `links: []` for
      reads, marks the state `loaded?: false`, skips the merge, the backfill,
      the persist and `EvoGit.VCT.Materialize.reconcile/2`, and every mutation
      answers `{:error, :store_unavailable}`.

  Both cases drive the REAL `EvoGit.VCT.init/1` — the only place either rule can
  go wrong — against an isolated store (a byte copy of the schema-complete
  template) and an isolated PubSub instance.
  """

  use ExUnit.Case, async: true

  import EvoGit.VCTTest.Helpers

  alias EvoGit.Store
  alias EvoGit.VCT

  @moduletag :tmp_dir

  setup_all do
    {:ok, %{copy_db: EvoGit.TestSupport.StoreTemplate.new!()}}
  end

  defp unique, do: System.unique_integer([:positive])

  # `EvoGit.Store.list_vct_links/1` answers STRING-KEYED entry maps; a malformed
  # one is written and re-read through the SAME shapes the store persists.
  defp entry(point, path) do
    %{
      "point" => point,
      "path" => path,
      "name" => "preserved-#{unique()}",
      "kind" => "git",
      "last_opened_at" => nil,
      "members" => [],
      "description" => nil
    }
  end

  # Boots an isolated store + PubSub + VCT over a table PRE-SEEDED with `rows`,
  # so `EvoGit.VCT.init/1` itself sees them (never a manual post-boot write).
  defp start_seeded(tmp_dir, copy_db, rows, opts \\ []) do
    seed = unique()
    root = Path.join(tmp_dir, "seeded-#{seed}")
    File.mkdir_p!(root)
    copy_db.(Path.join(root, "tasks.sqlite"))

    store_name = :"evogit_vct_seeded_store_#{seed}"
    vct_name = :"evogit_vct_seeded_vct_#{seed}"
    pubsub_name = :"evogit_vct_seeded_pubsub_#{seed}"
    data_dir = Path.join(root, "data")

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec({Phoenix.PubSub, name: pubsub_name}, id: pubsub_name)
    )

    ExUnit.Callbacks.start_supervised!(
      Supervisor.child_spec(
        {EvoGit.Store, data_dir: Path.join(root, "tasks.sqlite"), name: store_name},
        id: store_name
      )
    )

    :ok = Store.save_vct_links(store_name, rows)

    pid =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {VCT,
           [name: vct_name, data_dir: data_dir, store: store_name, pubsub: pubsub_name] ++ opts},
          id: vct_name
        )
      )

    Process.put(:evogit_vct_server, vct_name)

    %{
      name: vct_name,
      pid: pid,
      store: store_name,
      pubsub: pubsub_name,
      data_dir: data_dir,
      vct_dir: Path.join(data_dir, "vct")
    }
  end

  defp find_row(rows, point), do: Enum.find(rows, &(&1["point"] == point))

  describe "an undecodable persisted row" do
    test "survives a boot that merges a system link AND backfills a project",
         %{tmp_dir: tmp_dir, copy_db: copy_db} do
      project = dir!(Path.join(tmp_dir, "repos/project"))
      source = dir!(Path.join(tmp_dir, "repos/source"))

      # Neither row can be decoded into a `%Link{}`: the first point is not a
      # VCT URL at all, the second carries a BLANK OS path.
      unparseable = entry("not-a-vct-point", Path.join(tmp_dir, "repos/broken"))
      blank_path = entry("vct:///projects/blank-path", "")
      malformed = [unparseable, blank_path]

      # A DECODABLE project row: boot has to backfill it into a workspace, which
      # is exactly the persist that used to delete the two files above.
      project_row = %{entry("vct:///projects/project", project) | "name" => "project"}

      stack =
        start_seeded(tmp_dir, copy_db, [project_row | malformed],
          system_links: [%{point: "vct:///genesis-source", path: source}]
        )

      # Boot DID work: the system link was merged and the project backfilled.
      assert {:ok, ^source} = VCT.link_target("vct:///genesis-source")

      assert length(VCT.projects()) == 1
      assert [entry] = VCT.workspace_entries()
      assert entry.slug == "project"
      assert entry.members |> hd() |> Map.get(:path) == project

      # …and the two undecodable rows are STILL there, byte-identical.
      rows = Store.list_vct_links(stack.store)
      assert find_row(rows, "not-a-vct-point") == unparseable
      assert find_row(rows, "vct:///projects/blank-path") == blank_path
      # project + system link + backfilled workspace + the two preserved rows.
      assert length(rows) == 5
    end

    test "survives every later MUTATION too (register, ensure and create)",
         %{tmp_dir: tmp_dir, copy_db: copy_db} do
      malformed = [entry("not-a-vct-point", Path.join(tmp_dir, "repos/broken"))]
      stack = start_seeded(tmp_dir, copy_db, malformed)

      first = dir!(Path.join(tmp_dir, "repos/first"))
      second = dir!(Path.join(tmp_dir, "repos/second"))
      third = dir!(Path.join(tmp_dir, "repos/third"))

      assert {:ok, _link} = VCT.link(first)
      assert {:ok, _link} = VCT.ensure_link("vct:///team-member", second)
      assert {:ok, _workspace} = VCT.create_workspace("Team", [%{"path" => third}])

      rows = Store.list_vct_links(stack.store)
      assert find_row(rows, "not-a-vct-point") == hd(malformed)
      assert length(rows) == 4
    end
  end

  describe "a failed link READ" do
    test "boot treats it as UNKNOWN: no wipe, no persist, mutations refused",
         %{tmp_dir: tmp_dir} do
      data_dir = Path.join(tmp_dir, "unknown-data")
      vct_dir = Path.join(data_dir, "vct")
      linked = dir!(Path.join(tmp_dir, "repos/linked"))
      member = dir!(Path.join(tmp_dir, "repos/member"))

      # A materialized tree from a PREVIOUS boot: one project symlink and one
      # workspace directory holding a member symlink. Reconciling an empty link
      # list would prune both.
      File.mkdir_p!(Path.join(vct_dir, "projects"))
      File.mkdir_p!(Path.join(vct_dir, "workspaces/roster"))
      project_link = Path.join([vct_dir, "projects", "linked"])
      member_link = Path.join([vct_dir, "workspaces", "roster", "member"])
      :ok = File.ln_s(linked, project_link)
      :ok = File.ln_s(member, member_link)

      # A DEAD store name: `EvoGit.Store.list_vct_links/1` exits (`:noproc`), the
      # very failure the read must report instead of answering `[]`.
      _stack = start_stack(tmp_dir, data_dir: data_dir, store: :evogit_no_such_store)

      # Reads answer their empty shape…
      assert VCT.projects() == []
      assert VCT.workspaces() == []

      # …the derived tree is UNTOUCHED, both at boot and on an explicit
      # reconcile…
      assert File.read_link!(project_link) == linked
      assert File.read_link!(member_link) == member
      assert VCT.reconcile() == :ok
      assert File.read_link!(project_link) == linked
      assert File.read_link!(member_link) == member

      # …and every mutation funnel refuses instead of persisting "no links".
      assert {:error, :store_unavailable} = VCT.link(linked)
      assert {:error, :store_unavailable} = VCT.ensure_link("vct:///teammate", member)

      assert {:error, :store_unavailable} =
               VCT.create_workspace("Roster", [%{"path" => member}])

      # Nothing was materialized either, and no other tree object appeared.
      refute File.exists?(Path.join(vct_dir, "projects/teammate"))
      assert length(File.ls!(Path.join(vct_dir, "projects"))) == 1
    end
  end
end
