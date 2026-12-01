defmodule EvoGit.Core.LinkedRootTest do
  @moduledoc """
  Exercises the ONE extra-root funnel: a VCT workspace resolution converges onto
  one ordered `%LinkedRoot{}` list.

  Every VCT-backed case starts its OWN isolated stack through
  `EvoGit.VCTTest.Helpers` (unique store, unique VCT, unique PubSub, cwd
  pdict seam), so the app-global singletons are never touched and the suite
  stays `async: true`. The purely-degraded cases (non-list input, a point the
  table does not hold) run against that same isolated stack.
  """
  use ExUnit.Case, async: true
  import EvoGit.VCTTest.Helpers

  alias EvoGit.Core.LinkedRoot
  alias EvoGit.VCT
  alias EvoGit.VCT.Link

  @moduletag :tmp_dir

  # Links a (created) project directory and returns its link: the point is
  # derived from the basename (`vct:///projects/<basename>`).
  defp link!(path) do
    File.mkdir_p!(path)
    assert {:ok, link} = VCT.link(path)
    link
  end

  describe "from_workspace_members/1" do
    test "splits resolved members into roots and reports missing points", %{tmp_dir: tmp_dir} do
      start_stack(tmp_dir)

      one = link!(Path.join(tmp_dir, "projects/one"))
      two = link!(Path.join(tmp_dir, "projects/two"))

      assert {:ok, workspace} =
               VCT.create_workspace("Team", [
                 %{"point" => one.point},
                 %{"point" => "vct:///projects/ghost"},
                 %{"point" => two.point}
               ])

      assert {:ok, resolution} = VCT.workspace_members(workspace.point)

      {roots, missing} = LinkedRoot.from_workspace_members(resolution)

      assert Enum.map(roots, & &1.root) == [one.path, two.path]
      assert Enum.map(roots, & &1.point) == [one.point, two.point]
      assert Enum.map(roots, & &1.id) == ["one", "two"]
      assert Enum.all?(roots, &(&1.kind == :workspace_member))
      refute Enum.any?(roots, & &1.writable)

      # The unresolvable member is REPORTED, never silently dropped.
      assert missing == ["vct:///projects/ghost"]

      # The `{:ok, resolution}` tuple form answers the same facts.
      assert {tuple_roots, tuple_missing} = LinkedRoot.from_workspace_members({:ok, resolution})
      assert tuple_roots == roots
      assert tuple_missing == missing
    end

    test "carries a member's description", %{tmp_dir: tmp_dir} do
      start_stack(tmp_dir)

      documented = link!(Path.join(tmp_dir, "projects/documented"))

      resolution = %{
        members: [%{"point" => documented.point, "description" => "the documented repo"}],
        missing: []
      }

      assert {[root], []} = LinkedRoot.from_workspace_members(resolution)
      assert root.point == documented.point
      assert root.root == documented.path
      assert root.description == "the documented repo"
    end

    test "dedupes members resolving to the same root, first wins", %{tmp_dir: tmp_dir} do
      start_stack(tmp_dir)

      shared = link!(Path.join(tmp_dir, "projects/shared"))
      other = link!(Path.join(tmp_dir, "projects/other"))

      # The SAME root reached twice — a trailing separator must not defeat the
      # dedupe (the funnel normalizes before comparing).
      resolution = %{
        members: [
          %Link{point: shared.point, path: shared.path, name: "shared"},
          %Link{point: other.point, path: other.path, name: "other"},
          %Link{point: shared.point, path: shared.path <> "/", name: "shared-copy"}
        ],
        missing: []
      }

      {roots, missing} = LinkedRoot.from_workspace_members(resolution)

      assert Enum.map(roots, & &1.id) == ["shared", "other"]
      assert Enum.map(roots, & &1.root) == [shared.path, other.path]
      assert missing == []
    end

    test "falls back to the physical path when the point holds no link", %{tmp_dir: tmp_dir} do
      stack = start_stack(tmp_dir)
      point = "vct:///projects/unlinked"

      {roots, missing} = LinkedRoot.from_workspace_members([%Link{point: point, path: nil}])

      assert [root] = roots
      assert root.point == point
      assert root.root == Path.join(stack.vct_dir, "projects/unlinked")
      assert root.kind == :workspace_member
      assert missing == []
    end

    test "drops a member with neither a point nor a path", %{tmp_dir: tmp_dir} do
      start_stack(tmp_dir)

      # Nothing names a root for this member, so there is no point to report
      # either: it degrades to no root and no missing entry.
      assert LinkedRoot.from_workspace_members([%{"point" => nil, "path" => nil}]) == {[], []}
    end

    test "is total — a non-resolution degrades to no roots", %{tmp_dir: tmp_dir} do
      start_stack(tmp_dir)

      assert LinkedRoot.from_workspace_members([]) == {[], []}
      assert LinkedRoot.from_workspace_members(:nope) == {[], []}
      assert LinkedRoot.from_workspace_members(nil) == {[], []}
      assert LinkedRoot.from_workspace_members({:error, :not_found}) == {[], []}
    end
  end
end
