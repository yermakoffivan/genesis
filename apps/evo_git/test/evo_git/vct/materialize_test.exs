defmodule EvoGit.VCT.MaterializeTest do
  @moduledoc """
  Exercises the MATERIALIZED VCT tree through the isolated VCT stack.

  The link TABLE is authoritative; the physical tree under `<data_dir>/vct` is
  its derived, best-effort mirror. A project/reserved link's physical path is a
  SYMLINK to the link's OS path (which need not exist), a workspace's physical
  path is a REAL DIRECTORY holding one symlink per resolved member, a point
  nested deeper than two segments only gets its parent directories, and nothing
  but a symlink this module owns is ever deleted.

  Every case runs against its OWN `EvoGit.VCT` instance (the
  `:evogit_vct_server` pdict seam from `EvoGit.VCTTest.Helpers`), so the suite
  is `async: true`.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import EvoGit.VCTTest.Helpers

  alias EvoGit.VCT

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    stack = start_stack(tmp_dir)
    %{root: stack.vct_dir}
  end

  # `with_log/2` captures GLOBALLY, so every warning assertion is scoped to the
  # exact artefact under test: a warning counts only when its own line names
  # BOTH the message and the path this test created.
  defp warning_count(log, message, path) do
    log
    |> String.split("\n")
    |> Enum.count(&(String.contains?(&1, message) and String.contains?(&1, path)))
  end

  defp physical!(point) do
    assert {:ok, physical} = VCT.physical_path(point)
    physical
  end

  defp target!(path) do
    File.mkdir_p!(path)
    path
  end

  describe "project links" do
    test "the physical path is a symlink to the recorded target, which need not exist",
         %{tmp_dir: tmp_dir} do
      target = Path.join([tmp_dir, "targets", "alpha"])
      refute File.exists?(target)

      assert {:ok, link} = VCT.link(target)
      assert link.point == "vct:///projects/alpha"

      physical = physical!(link.point)
      assert physical == Path.join(VCT.root_dir(), "projects/alpha")
      assert File.lstat!(physical).type == :symlink
      assert File.read_link!(physical) == target
    end

    test "re-linking the same target is a no-op", %{tmp_dir: tmp_dir} do
      target = target!(Path.join(tmp_dir, "targets/alpha"))

      assert {:ok, link} = VCT.link(target)
      physical = physical!(link.point)
      assert File.read_link!(physical) == target

      assert {:ok, again} = VCT.link(target)
      assert again.point == link.point
      assert File.read_link!(physical) == target

      assert VCT.reconcile() == :ok
      assert VCT.reconcile() == :ok
      assert File.lstat!(physical).type == :symlink
      assert File.read_link!(physical) == target
    end

    test "ensure_link/3 re-points the symlink to the new target", %{tmp_dir: tmp_dir} do
      first = target!(Path.join(tmp_dir, "src/first"))
      second = target!(Path.join(tmp_dir, "src/second"))

      assert {:ok, _link} = VCT.ensure_link("vct:///genesis-source", first)
      physical = physical!("vct:///genesis-source")
      assert physical == Path.join(VCT.root_dir(), "genesis-source")
      assert File.read_link!(physical) == first

      assert {:ok, _link} = VCT.ensure_link("vct:///genesis-source", second)
      assert File.read_link!(physical) == second
    end

    test "a REAL directory at the physical path is left untouched", %{tmp_dir: tmp_dir} do
      physical = physical!("vct:///projects/occupied")
      File.mkdir_p!(physical)
      marker = Path.join(physical, "KEEP.md")
      File.write!(marker, "keep")

      target = target!(Path.join(tmp_dir, "targets/occupied"))

      {result, log} = with_log(fn -> VCT.ensure_link("vct:///projects/occupied", target) end)

      assert {:ok, link} = result
      assert link.point == "vct:///projects/occupied"
      assert File.lstat!(physical).type == :directory
      assert File.read!(marker) == "keep"
      assert warning_count(log, "VCT: leaving existing", physical) == 1
    end

    test "forget/1 removes the symlink and never touches the target", %{tmp_dir: tmp_dir} do
      target = target!(Path.join(tmp_dir, "targets/keep"))
      File.write!(Path.join(target, "CONTEXT.md"), "# keep\n")

      assert {:ok, link} = VCT.link(target)
      physical = physical!(link.point)
      assert File.lstat!(physical).type == :symlink

      assert VCT.forget(link.point) == :ok

      assert {:error, :enoent} = File.lstat(physical)
      assert File.dir?(target)
      assert File.read!(Path.join(target, "CONTEXT.md")) == "# keep\n"
    end

    test "forget/1 of a link whose physical path is a REAL directory deletes nothing",
         %{tmp_dir: tmp_dir} do
      physical = physical!("vct:///projects/real")
      File.mkdir_p!(physical)
      File.write!(Path.join(physical, "keep.md"), "keep")

      target = target!(Path.join(tmp_dir, "targets/real"))
      assert {:ok, _link} = VCT.ensure_link("vct:///projects/real", target)

      assert VCT.forget("vct:///projects/real") == :ok

      assert File.dir?(physical)
      assert File.read!(Path.join(physical, "keep.md")) == "keep"
      assert File.dir?(target)
    end
  end

  describe "nested points" do
    test "a point nested deeper than two segments only gets its parent directories",
         %{tmp_dir: tmp_dir, root: root} do
      target = target!(Path.join(tmp_dir, "targets/nested"))

      assert {:ok, link} = VCT.ensure_link("vct:///projects/foo/src", target)
      assert link.point == "vct:///projects/foo/src"

      assert File.lstat!(Path.join(root, "projects")).type == :directory
      assert File.lstat!(Path.join([root, "projects", "foo"])).type == :directory
      refute File.exists?(Path.join([root, "projects", "foo", "src"]))
    end
  end

  describe "workspaces" do
    test "the physical path is a REAL directory with one symlink per resolved member",
         %{tmp_dir: tmp_dir} do
      alpha = target!(Path.join(tmp_dir, "targets/alpha"))
      beta = target!(Path.join(tmp_dir, "targets/beta"))

      assert {:ok, a} = VCT.link(alpha)
      assert {:ok, b} = VCT.link(beta)

      assert {:ok, workspace} =
               VCT.create_workspace("Mixed", [%{"point" => b.point}, %{"point" => a.point}])

      assert workspace.point == "vct:///workspaces/Mixed"
      assert Enum.map(workspace.members, & &1["point"]) == [b.point, a.point]

      workspace_dir = physical!(workspace.point)
      assert File.lstat!(workspace_dir).type == :directory
      refute File.lstat!(workspace_dir).type == :symlink
      assert Enum.sort(File.ls!(workspace_dir)) == ["alpha", "beta"]
      assert File.read_link!(Path.join(workspace_dir, "beta")) == beta
      assert File.read_link!(Path.join(workspace_dir, "alpha")) == alpha
    end

    test "colliding member display names become name and name-2", %{tmp_dir: tmp_dir} do
      one = target!(Path.join(tmp_dir, "one/proj"))
      two = target!(Path.join(tmp_dir, "two/proj"))

      assert {:ok, first} = VCT.link(one)
      assert {:ok, second} = VCT.link(two)
      assert first.name == "proj"
      assert second.name == "proj"

      assert {:ok, workspace} =
               VCT.create_workspace("Collide", [
                 %{"point" => first.point},
                 %{"point" => second.point}
               ])

      workspace_dir = physical!(workspace.point)
      assert Enum.sort(File.ls!(workspace_dir)) == ["proj", "proj-2"]
      assert File.read_link!(Path.join(workspace_dir, "proj")) == one
      assert File.read_link!(Path.join(workspace_dir, "proj-2")) == two
    end

    test "a missing member yields no symlink", %{tmp_dir: tmp_dir} do
      real = target!(Path.join(tmp_dir, "targets/real"))
      assert {:ok, link} = VCT.link(real)

      assert {:ok, workspace} =
               VCT.create_workspace("Ghostly", [
                 %{"point" => link.point},
                 %{"point" => "vct:///projects/ghost"}
               ])

      workspace_dir = physical!(workspace.point)
      assert File.ls!(workspace_dir) == ["real"]
      assert File.read_link!(Path.join(workspace_dir, "real")) == real
    end

    test "a REAL file at a member symlink path survives with ONE warning", %{tmp_dir: tmp_dir} do
      target = target!(Path.join(tmp_dir, "targets/clash"))
      assert {:ok, link} = VCT.link(target)
      assert link.name == "clash"

      workspace_dir = physical!("vct:///workspaces/Occupied")
      File.mkdir_p!(workspace_dir)
      member_path = Path.join(workspace_dir, "clash")
      File.write!(member_path, "handwritten")

      {result, log} =
        with_log(fn -> VCT.create_workspace("Occupied", [%{"point" => link.point}]) end)

      assert {:ok, _workspace} = result
      assert File.lstat!(member_path).type == :regular
      assert File.read!(member_path) == "handwritten"
      assert warning_count(log, "VCT: leaving existing", member_path) == 1
    end

    test "reconcile/0 repoints a workspace member after its link is re-pointed",
         %{tmp_dir: tmp_dir} do
      first = target!(Path.join(tmp_dir, "first/proj"))
      second = target!(Path.join(tmp_dir, "second/proj"))

      assert {:ok, link} = VCT.link(first)
      assert {:ok, workspace} = VCT.create_workspace("Team", [%{"point" => link.point}])

      workspace_dir = physical!(workspace.point)
      member = Path.join(workspace_dir, "proj")
      assert File.read_link!(member) == first

      assert {:ok, _repointed} = VCT.ensure_link(link.point, second)
      assert VCT.reconcile() == :ok

      assert File.read_link!(member) == second
    end

    test "forget/1 removes member symlinks and preserves a real file", %{tmp_dir: tmp_dir} do
      alpha = target!(Path.join(tmp_dir, "targets/alpha"))
      beta = target!(Path.join(tmp_dir, "targets/beta"))
      File.write!(Path.join(alpha, "a.txt"), "a")

      assert {:ok, a} = VCT.link(alpha)
      assert {:ok, b} = VCT.link(beta)

      assert {:ok, workspace} =
               VCT.create_workspace("Kept", [%{"point" => a.point}, %{"point" => b.point}])

      workspace_dir = physical!(workspace.point)
      note = Path.join(workspace_dir, "NOTES.md")
      File.write!(note, "handwritten")

      assert VCT.forget(workspace.point) == :ok

      assert File.dir?(workspace_dir)
      assert File.ls!(workspace_dir) == ["NOTES.md"]
      assert File.read!(note) == "handwritten"
      assert File.dir?(alpha)
      assert File.dir?(beta)
      assert File.read!(Path.join(alpha, "a.txt")) == "a"
    end

    test "member symlinks are named by the member's stable id, across a rename and a re-point",
         %{tmp_dir: tmp_dir} do
      first = target!(Path.join(tmp_dir, "one/alpha-repo"))
      second = target!(Path.join(tmp_dir, "two/beta-repo"))

      assert {:ok, link} = VCT.link(first)
      assert link.name == "alpha-repo"

      assert {:ok, workspace} = VCT.create_workspace("Stable", [%{"point" => link.point}])
      workspace_dir = physical!(workspace.point)
      member = Path.join(workspace_dir, "alpha-repo")

      assert File.lstat!(member).type == :symlink
      assert File.read_link!(member) == first
      assert {:ok, entry} = VCT.workspace_entries(workspace.point, [])
      assert [%{id: "alpha-repo", role: "primary", name: "alpha-repo"}] = entry.members

      # A display-name rename never renames the member symlink: the id is the
      # member's STABLE identity, the display name is not.
      assert {:ok, renamed} = VCT.link(first, name: "Display Renamed")
      assert renamed.point == link.point
      assert renamed.name == "Display Renamed"

      assert VCT.reconcile() == :ok
      assert File.ls!(workspace_dir) == ["alpha-repo"]
      assert File.read_link!(member) == first
      assert {:ok, renamed_entry} = VCT.workspace_entries(workspace.point, [])
      assert [%{id: "alpha-repo", name: "Display Renamed"}] = renamed_entry.members

      # Neither does re-pointing the project link at a directory with another
      # basename: the member keeps its id and follows the point.
      assert {:ok, repointed} = VCT.ensure_link(link.point, second)
      assert repointed.point == link.point
      assert repointed.path == second

      assert VCT.reconcile() == :ok
      assert File.ls!(workspace_dir) == ["alpha-repo"]
      assert File.read_link!(member) == second
    end

    test "reconcile/0 PRUNES a stale member symlink and keeps a hand-written real file",
         %{tmp_dir: tmp_dir} do
      alpha = target!(Path.join(tmp_dir, "targets/alpha"))
      beta = target!(Path.join(tmp_dir, "targets/beta"))

      assert {:ok, a} = VCT.link(alpha)
      assert {:ok, b} = VCT.link(beta)

      assert {:ok, workspace} =
               VCT.create_workspace("Pruned", [%{"point" => a.point}, %{"point" => b.point}])

      workspace_dir = physical!(workspace.point)
      stale = Path.join(workspace_dir, "beta")
      notes = Path.join(workspace_dir, "NOTES.md")
      File.write!(notes, "handwritten")

      assert Enum.sort(File.ls!(workspace_dir)) == ["NOTES.md", "alpha", "beta"]
      assert File.read_link!(stale) == beta

      # Removing the member rewrites the row and only PLACES the survivors, so
      # the orphaned symlink stays until the whole-tree reconcile prunes it.
      assert {:ok, entry} = VCT.remove_workspace_member(workspace.point, "beta")
      assert Enum.map(entry.members, & &1.id) == ["alpha"]
      assert File.read_link!(stale) == beta

      assert VCT.reconcile() == :ok

      assert {:error, :enoent} = File.lstat(stale)
      assert File.read_link!(Path.join(workspace_dir, "alpha")) == alpha
      assert File.read!(notes) == "handwritten"
      assert Enum.sort(File.ls!(workspace_dir)) == ["NOTES.md", "alpha"]
      assert File.dir?(beta)
    end

    test "reconcile/0 leaves the workspace's own CONTEXT.md byte-identical",
         %{tmp_dir: tmp_dir} do
      target = target!(Path.join(tmp_dir, "targets/contextual"))
      assert {:ok, link} = VCT.link(target)
      assert {:ok, workspace} = VCT.create_workspace("Contextual", [%{"point" => link.point}])

      workspace_dir = physical!(workspace.point)
      context = Path.join(workspace_dir, "CONTEXT.md")
      body = "# Contextual\n\nhand-written workspace context\n"
      File.write!(context, body)

      assert VCT.reconcile() == :ok
      assert VCT.reconcile() == :ok

      assert File.lstat!(context).type == :regular
      assert File.read!(context) == body
      assert File.read_link!(Path.join(workspace_dir, "contextual")) == target
    end

    test "forget/1 of an EMPTY workspace removes the directory too", %{tmp_dir: tmp_dir} do
      target = target!(Path.join(tmp_dir, "targets/solo"))
      assert {:ok, link} = VCT.link(target)
      assert {:ok, workspace} = VCT.create_workspace("Emptied", [%{"point" => link.point}])

      workspace_dir = physical!(workspace.point)
      assert File.dir?(workspace_dir)

      assert VCT.forget(workspace.point) == :ok

      assert {:error, :enoent} = File.lstat(workspace_dir)
      assert File.dir?(target)
    end
  end

  describe "reconcile/0" do
    test "is idempotent and REPAIRS a manually deleted symlink", %{tmp_dir: tmp_dir} do
      target = target!(Path.join(tmp_dir, "targets/alpha"))
      assert {:ok, link} = VCT.link(target)
      physical = physical!(link.point)
      assert File.read_link!(physical) == target

      File.rm!(physical)
      assert {:error, :enoent} = File.lstat(physical)

      assert VCT.reconcile() == :ok
      assert File.lstat!(physical).type == :symlink
      assert File.read_link!(physical) == target

      inode = File.lstat!(physical).inode
      {result, log} = with_log(fn -> VCT.reconcile() end)

      assert result == :ok
      assert File.read_link!(physical) == target
      assert File.lstat!(physical).inode == inode
      refute log =~ physical
    end
  end
end
