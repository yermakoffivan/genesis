defmodule EvoGit.VCT.ExecutableLocationTest do
  @moduledoc """
  Isolated-instance tests for `EvoGit.VCT.executable_location/1` — the ONE point
  resolution shared by task admission and interactive-session start.

  Every case starts its OWN `EvoGit.Store` + `EvoGit.VCT` + `Phoenix.PubSub`
  stack (see `EvoGit.VCTTest.Helpers`), so the app-global singletons are never
  touched and the module is `async: true`. The helper pins the
  `:evogit_vct_server` process-dictionary seam in the CALLING process, which is
  exactly where `executable_location/1` resolves its server.

  The ok-map is asserted with map EQUALITY wherever the shape is fully known, so
  an extra or missing key fails. The failure arms are asserted as exact terms,
  which also proves the function is TOTAL (it never raises).
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import EvoGit.VCTTest.Helpers

  alias EvoGit.VCT
  alias EvoGit.VCT.Path, as: VctPath

  @moduletag :tmp_dir

  @unresolvable {:error, :vct_link_unresolvable}

  describe "workspace points" do
    test "resolve to the workspace's physical directory as a virtual node", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      member = dir!(Path.join(tmp, "member-app"))
      assert {:ok, member_link} = VCT.link(member)
      assert {:ok, workspace} = VCT.create_workspace("team", [%{point: member_link.point}])

      path = Path.join([stack.vct_dir, "workspaces", "team"])

      assert VCT.executable_location(workspace.point) ==
               {:ok, %{point: "vct:///workspaces/team", path: path, virtual_node?: true}}

      # The tree is reconciled before the node is handed over: the physical
      # directory exists as a REAL directory holding one member symlink.
      assert File.dir?(path)
      assert {:ok, ^member} = File.read_link(Path.join(path, "member-app"))
    end
  end

  describe "canonical point spelling" do
    test "a non-canonical spelling resolves, and :point is the row's spelling", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      member = dir!(Path.join(tmp, "member"))
      assert {:ok, member_link} = VCT.link(member)
      assert {:ok, _workspace} = VCT.create_workspace("team", [%{point: member_link.point}])

      path = Path.join([stack.vct_dir, "workspaces", "team"])
      expected = %{point: "vct:///workspaces/team", path: path, virtual_node?: true}

      assert VCT.executable_location("vct:////workspaces//team/") == {:ok, expected}
      assert VCT.executable_location("vct:///workspaces/team") == {:ok, expected}

      assert VCT.executable_location(VctPath.parse!("vct:////workspaces//team/")) ==
               {:ok, expected}
    end
  end

  describe "project and reserved link points" do
    test "a project link executes in the OS path it binds", %{tmp_dir: tmp} do
      start_stack(tmp)
      project = dir!(Path.join(tmp, "project"))
      assert {:ok, link} = VCT.link(project)

      expected = %{point: link.point, path: project, virtual_node?: false}
      assert VCT.executable_location(link.point) == {:ok, expected}
      # The parsed value object is the same point term.
      assert VCT.executable_location(VctPath.parse!(link.point)) == {:ok, expected}
    end

    test "a reserved system link executes in the OS path it binds", %{tmp_dir: tmp} do
      start_stack(tmp)
      source = dir!(Path.join(tmp, "genesis-source"))

      assert {:ok, _link} = VCT.ensure_link("vct:///genesis-source", source)

      assert VCT.executable_location("vct:///genesis-source") ==
               {:ok, %{point: "vct:///genesis-source", path: source, virtual_node?: false}}
    end
  end

  describe "unresolvable terms" do
    test "every non-point term answers exactly an unresolvable link", %{tmp_dir: tmp} do
      start_stack(tmp)
      ordinary_dir = dir!(Path.join(tmp, "ordinary"))

      # Not a point at all: absent row, unparseable point, ordinary OS path
      # (this function resolves POINTS only), and non-term-ish values.
      assert VCT.executable_location("vct:///projects/absent") == @unresolvable
      assert VCT.executable_location("vct:garbage") == @unresolvable
      assert VCT.executable_location(ordinary_dir) == @unresolvable
      assert VCT.executable_location(nil) == @unresolvable
      assert VCT.executable_location(:some_atom) == @unresolvable
      assert VCT.executable_location(%{point: "vct:///projects/absent"}) == @unresolvable
      assert VCT.executable_location(42) == @unresolvable
    end

    test "a dead VCT server answers unresolvable for project AND workspace points",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      project = dir!(Path.join(tmp, "project"))
      assert {:ok, link} = VCT.link(project)
      assert {:ok, workspace} = VCT.create_workspace("team", [%{point: link.point}])

      Process.put(:evogit_vct_server, :evogit_vct_absent_executable_location)

      try do
        log =
          capture_log(fn ->
            assert VCT.executable_location(link.point) == @unresolvable
            assert VCT.executable_location(workspace.point) == @unresolvable
          end)

        # The transport layer announces the dead server once per call.
        assert log =~ "evogit_vct_absent_executable_location"
      after
        Process.put(:evogit_vct_server, stack.name)
      end
    end
  end
end
