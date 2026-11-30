defmodule EvoGit.Core.LinkedRootTest do
  @moduledoc """
  Exercises the ONE extra-root funnel: `foreign_repos` entries and VCT
  workspace members converge onto one ordered `%LinkedRoot{}` list.

  Every VCT-backed case starts its OWN isolated stack through
  `EvoGit.VCTTest.Helpers` (unique store, unique VCT, unique PubSub, cwd
  pdict seam), so the app-global singletons are never touched and the suite
  stays `async: true`. The purely-degraded cases (non-list input, a point the
  table does not hold) run against that same isolated stack.
  """
  use ExUnit.Case, async: true
  import EvoGit.VCTTest.Helpers

  alias EvoGit.Core.ForeignRepo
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

  describe "from_foreign_repos/1" do
    test "drops the primary repo and un-normalizable entries, preserving order", %{
      tmp_dir: tmp_dir
    } do
      start_stack(tmp_dir)

      primary = Path.join(tmp_dir, "primary-root")
      alpha = Path.join(tmp_dir, "alpha")
      beta = Path.join(tmp_dir, "beta")

      roots =
        LinkedRoot.from_foreign_repos([
          ForeignRepo.new("primary", primary),
          %{"id" => "alpha", "path" => alpha, "description" => "the alpha repo"},
          %{id: "beta", path: beta, writable: true},
          # Un-normalizable: no id / not a map at all.
          %{"id" => ""},
          :nope
        ])

      assert Enum.map(roots, & &1.id) == ["alpha", "beta"]
      assert Enum.map(roots, & &1.root) == [alpha, beta]
      assert Enum.map(roots, & &1.kind) == [:foreign_repo, :foreign_repo]
      assert Enum.map(roots, & &1.writable) == [false, true]
      assert Enum.at(roots, 0).description == "the alpha repo"
      assert Enum.at(roots, 1).description == nil
      # Neither root is linked in this stack, so no point is claimed.
      assert Enum.map(roots, & &1.point) == [nil, nil]
    end

    test "carries the VCT point of a linked root, including a sub-directory root", %{
      tmp_dir: tmp_dir
    } do
      start_stack(tmp_dir)

      target = Path.join(tmp_dir, "projects/alpha")
      link = link!(target)

      assert [root] = LinkedRoot.from_foreign_repos([%{"id" => "alpha", "root" => target}])
      assert root.point == link.point

      # A root BELOW the linked project resolves to the containing point.
      sub = Path.join(target, "apps/evo_git")
      assert [sub_root] = LinkedRoot.from_foreign_repos([ForeignRepo.new("sub", sub)])
      assert sub_root.point == link.point

      # ...and an unrelated OS path claims no point.
      assert [unlinked] =
               LinkedRoot.from_foreign_repos([
                 ForeignRepo.new("elsewhere", Path.join(tmp_dir, "elsewhere"))
               ])

      assert unlinked.point == nil
    end

    test "is total — a non-list degrades to no roots" do
      assert LinkedRoot.from_foreign_repos(nil) == []
      assert LinkedRoot.from_foreign_repos(%{}) == []
      assert LinkedRoot.from_foreign_repos([]) == []
    end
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

    test "is total — a non-resolution degrades to no roots", %{tmp_dir: tmp_dir} do
      start_stack(tmp_dir)

      assert LinkedRoot.from_workspace_members([]) == {[], []}
      assert LinkedRoot.from_workspace_members(:nope) == {[], []}
      assert LinkedRoot.from_workspace_members(nil) == {[], []}
      assert LinkedRoot.from_workspace_members({:error, :not_found}) == {[], []}
    end
  end

  describe "for_task/2" do
    test "dedupes by normalized root, foreign repos first", %{tmp_dir: tmp_dir} do
      start_stack(tmp_dir)

      shared = link!(Path.join(tmp_dir, "projects/shared"))
      other = link!(Path.join(tmp_dir, "projects/other"))

      assert {:ok, workspace} =
               VCT.create_workspace("Mix", [
                 %{"point" => shared.point},
                 %{"point" => other.point}
               ])

      assert {:ok, resolution} = VCT.workspace_members(workspace.point)

      foreign = [
        ForeignRepo.new("primary", Path.join(tmp_dir, "primary-root")),
        # The SAME project through the other input: a trailing separator must
        # not defeat the dedupe.
        %{"id" => "shared-copy", "path" => shared.path <> "/"},
        %{"id" => "unique", "path" => Path.join(tmp_dir, "unlinked-proj")}
      ]

      {roots, missing} = LinkedRoot.for_task(foreign, resolution)

      assert Enum.map(roots, & &1.id) == ["shared-copy", "unique", "other"]
      assert Enum.map(roots, & &1.kind) == [:foreign_repo, :foreign_repo, :workspace_member]

      assert Enum.map(roots, & &1.root) == [
               shared.path,
               Path.join(tmp_dir, "unlinked-proj"),
               other.path
             ]

      assert missing == []
    end

    test "accepts no workspace members", %{tmp_dir: tmp_dir} do
      start_stack(tmp_dir)
      path = Path.join(tmp_dir, "solo")

      {roots, missing} = LinkedRoot.for_task([%{"id" => "solo", "path" => path}], [])

      assert [%LinkedRoot{id: "solo", root: ^path, kind: :foreign_repo}] = roots
      assert missing == []
    end
  end
end
