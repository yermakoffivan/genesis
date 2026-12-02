defmodule EvoGit.VCTTest do
  @moduledoc """
  Isolated-instance tests for the DB-backed Virtual Context Tree link store.

  Every case starts its OWN `EvoGit.Store` + `EvoGit.VCT` pair (see
  `EvoGit.VCTTest.Helpers`), so the app-global singletons are never touched and
  the module is `async: true`. Each stack also owns its `<data_dir>/vct` ROOT,
  so the MATERIALIZED tree (one symlink per project/reserved link, a real
  directory of member symlinks per workspace) is exercised for real inside the
  test's own temp dir.

  Broadcast assertions are ISOLATED, not merely eventual: each stack also starts
  its own `Phoenix.PubSub` instance and the VCT publishes `"vct"` there, so a
  case subscribes to `stack.pubsub` and a sibling test can never inject its own
  `{:vct_updated, node}` message into a `refute_receive` window.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import EvoGit.VCTTest.Helpers

  alias EvoGit.VCT
  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Path, as: VctPath

  @moduletag :tmp_dir

  ## Linking

  describe "link/2" do
    test "links an absolute path without requiring it to exist", %{tmp_dir: tmp} do
      start_stack(tmp)
      path = Path.join(tmp, "does-not-exist")

      assert {:ok, %Link{} = link} = VCT.link(path, name: "My Project")
      assert link.point == "vct:///projects/does-not-exist"
      assert link.path == path
      assert link.name == "My Project"
      assert link.kind == "git"
      assert %DateTime{} = link.last_opened_at
      refute File.exists?(path)
      assert [^link] = VCT.projects()
    end

    test "rejects a relative, blank or non-binary path", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      assert {:error, :relative_path} = VCT.link("relative/dir")
      assert {:error, :invalid_path} = VCT.link("  ")
      assert {:error, :invalid_path} = VCT.link(nil)
      assert VCT.projects() == []
      assert EvoGit.Store.list_vct_links(stack.store) == []
    end

    test "is idempotent per OS path and keeps the point stable", %{tmp_dir: tmp} do
      start_stack(tmp)
      path = Path.join(tmp, "stable")

      assert {:ok, first} = VCT.link(path, name: "Stable")
      # A trailing separator is the same OS path.
      assert {:ok, second} = VCT.link(path <> "/")

      assert second.point == first.point
      assert second.path == path
      # An absent name keeps the previous display name.
      assert second.name == "Stable"
      assert length(VCT.projects()) == 1
    end

    test "refreshes last_opened_at and a non-blank name", %{tmp_dir: tmp} do
      old = ~U[2020-01-01 00:00:00.000Z]
      stack = start_stack(tmp)
      path = Path.join(tmp, "renamed")

      # Seed the link with an OLD timestamp, then re-link the same path.
      :ok =
        EvoGit.Store.save_vct_links(stack.store, [
          %{
            "point" => "vct:///projects/renamed",
            "path" => path,
            "name" => "First",
            "kind" => "git",
            "last_opened_at" => old
          }
        ])

      stop_vct!(stack)
      stack = restart_stack(tmp, stack)

      assert {:ok, first} = VCT.link(path)
      assert first.name == "First"
      assert DateTime.compare(first.last_opened_at, old) == :gt

      assert {:ok, second} = VCT.link(path, name: " Second ")
      assert second.point == first.point
      assert second.name == "Second"

      # A blank name is a no-op, not a rename to "".
      assert {:ok, third} = VCT.link(path, name: "   ")
      assert third.name == "Second"
      assert length(VCT.projects()) == 1
      # The refresh is persisted, not just in-memory. Boot ALSO backfilled the
      # seeded project link into its single-member workspace, so the table
      # holds that row alongside the refreshed project row.
      assert [row, backfilled] = EvoGit.Store.list_vct_links(stack.store)
      assert row["point"] == "vct:///projects/renamed"
      assert row["path"] == path
      assert row["kind"] == "git"
      assert row["name"] == "Second"
      assert row["last_opened_at"] == ms(third.last_opened_at)
      assert backfilled == backfilled_workspace_row("vct:///projects/renamed", path, ms(old))
    end

    test "dedupes points for different paths sharing a basename", %{tmp_dir: tmp} do
      start_stack(tmp)

      first = dir!(Path.join(tmp, "a/foo"))
      second = dir!(Path.join(tmp, "b/foo"))
      third = dir!(Path.join(tmp, "c/foo"))

      assert {:ok, m1} = VCT.link(first)
      assert {:ok, m2} = VCT.link(second)
      assert {:ok, m3} = VCT.link(third)

      assert m1.point == "vct:///projects/foo"
      assert m2.point == "vct:///projects/foo-2"
      assert m3.point == "vct:///projects/foo-3"
      assert length(VCT.projects()) == 3
    end

    test "links survive a server restart (DB-backed table)", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      path = Path.join(tmp, "persisted")

      assert {:ok, link} = VCT.link(path, name: "Persisted")
      stop_vct!(stack)
      restart_stack(tmp, stack)

      assert [loaded] = VCT.projects()
      assert loaded.point == link.point
      assert loaded.path == link.path
      assert loaded.name == "Persisted"
      assert ms(loaded.last_opened_at) == ms(link.last_opened_at)
    end
  end

  ## A project opening a path a system link holds

  describe "a project taking over a reserved link's OS path" do
    test "Table.register/4 re-points the reserved row onto a fresh project point" do
      now = ~U[2026-01-02 03:04:05.000Z]
      reserved = Link.new("vct:///genesis-source", "/src/genesis", name: "genesis-source")

      assert {:ok, [link], link} =
               EvoGit.VCT.Table.register([reserved], "/src/genesis", nil, now)

      # New rule: the reserved point is not a user's project, so the row is
      # RE-POINTED onto a project point derived from the path basename.
      assert link.point == "vct:///projects/genesis"
      assert link.path == "/src/genesis"
      assert link.last_opened_at == now
      # An absent name keeps the existing display name.
      assert link.name == "genesis-source"

      # The reserved point no longer holds the row.
      assert EvoGit.VCT.Table.find_by_point([link], "vct:///genesis-source") == nil
      assert EvoGit.VCT.Table.find_by_point([link], "vct:///projects/genesis") == link
      assert EvoGit.VCT.Table.find_by_os_path([link], "/src/genesis") == link
      assert points(EvoGit.VCT.Table.project_links([link])) == ["vct:///projects/genesis"]
    end

    test "the new project point is deduplicated against the taken one" do
      now = ~U[2026-01-02 03:04:05.000Z]
      reserved = Link.new("vct:///genesis-source", "/src/genesis")
      taken = Link.new("vct:///projects/genesis", "/elsewhere/genesis")

      assert {:ok, links, link} =
               EvoGit.VCT.Table.register([reserved, taken], "/src/genesis", nil, now)

      assert link.point == "vct:///projects/genesis-2"
      assert link.path == "/src/genesis"
      assert EvoGit.VCT.Table.find_by_os_path(links, "/elsewhere/genesis") == taken

      assert Enum.sort(points(EvoGit.VCT.Table.project_links(links))) ==
               ["vct:///projects/genesis", "vct:///projects/genesis-2"]
    end

    test "VCT.link/2 makes the project listable end to end", %{tmp_dir: tmp} do
      source = Path.join(tmp, "genesis")

      stack =
        start_stack(tmp, system_links: [%{point: "vct:///genesis-source", path: source}])

      assert {:ok, %Link{point: "vct:///genesis-source", path: ^source}} =
               VCT.resolve("vct:///genesis-source")

      # Opening the OS path the system link holds yields a REAL project.
      assert {:ok, project} = VCT.link(source)
      assert project.point == "vct:///projects/genesis"
      assert project.path == source
      assert %DateTime{} = project.last_opened_at

      assert points(VCT.projects()) == ["vct:///projects/genesis"]
      assert VCT.resolve("vct:///genesis-source") == {:error, :not_found}
      assert {:ok, %Link{point: "vct:///projects/genesis", path: ^source}} = VCT.resolve(source)

      assert stack.store |> EvoGit.Store.list_vct_links() |> Enum.map(& &1["point"]) ==
               ["vct:///projects/genesis"]
    end
  end

  describe "re-pointing (portability across machines)" do
    test "re-points a link whose recorded OS path no longer exists", %{tmp_dir: tmp} do
      start_stack(tmp)

      gone = Path.join(tmp, "machine-a/foo")
      replacement = Path.join(tmp, "machine-b/foo")

      assert {:ok, first} = VCT.link(gone)
      refute File.exists?(gone)

      assert {:ok, second} = VCT.link(replacement)

      assert second.point == first.point
      assert second.path == replacement
      assert [link] = VCT.projects()
      assert link.point == first.point
      assert link.path == replacement
    end

    test "does NOT re-point a link whose OS path still exists", %{tmp_dir: tmp} do
      start_stack(tmp)

      kept = dir!(Path.join(tmp, "machine-a/foo"))
      other = dir!(Path.join(tmp, "machine-b/foo"))

      assert {:ok, first} = VCT.link(kept)
      assert {:ok, second} = VCT.link(other)

      assert second.point != first.point
      assert length(VCT.projects()) == 2
    end

    test "does not re-point a link with a different name", %{tmp_dir: tmp} do
      start_stack(tmp)

      gone = Path.join(tmp, "machine-a/foo")
      replacement = Path.join(tmp, "machine-b/foo")

      assert {:ok, first} = VCT.link(gone, name: "One")
      assert {:ok, second} = VCT.link(replacement, name: "Two")

      assert second.point != first.point
      assert length(VCT.projects()) == 2
    end
  end

  ## Lookups and removal

  describe "resolve/1, link_for_path/1 and vct_path_for/2" do
    test "resolves points and OS paths", %{tmp_dir: tmp} do
      start_stack(tmp)
      path = Path.join(tmp, "proj")

      assert {:ok, link} = VCT.link(path)

      assert {:ok, %Link{point: point}} = VCT.resolve(link.point)
      assert point == link.point
      assert {:ok, %Link{point: ^point}} = VCT.resolve(VctPath.parse!(link.point))
      assert {:ok, %Link{point: ^point}} = VCT.resolve(path)

      assert {:error, :not_found} = VCT.resolve("vct:///projects/nope")
      assert {:error, :invalid_point} = VCT.resolve("vct://host/projects/foo")
      assert {:error, :not_found} = VCT.resolve("/definitely/not/linked")
    end

    test "link_for_path uses the longest prefix with a path boundary", %{tmp_dir: tmp} do
      start_stack(tmp)

      outer = dir!(Path.join(tmp, "a"))
      inner = dir!(Path.join(tmp, "a/b"))

      assert {:ok, outer_link} = VCT.link(outer)
      assert {:ok, inner_link} = VCT.link(inner)

      assert %Link{point: point} = VCT.link_for_path(outer)
      assert point == outer_link.point

      assert %Link{point: point} = VCT.link_for_path(Path.join(inner, "src/auth"))
      assert point == inner_link.point

      # "/a/bc" is a SIBLING of "/a/b", not a child: the boundary must hold.
      assert VCT.link_for_path(Path.join(tmp, "a") <> "bc") == nil
      # Separator-insensitive comparison (Windows-style spelling).
      assert %Link{point: ^point} = VCT.link_for_path(String.replace(inner, "/", "\\"))
    end

    test "vct_path_for builds canonical URLs under the containing link", %{tmp_dir: tmp} do
      start_stack(tmp)
      repo = dir!(Path.join(tmp, "repo"))

      assert {:ok, link} = VCT.link(repo)

      assert VCT.vct_path_for(repo, "./") == link.point
      assert VCT.vct_path_for(repo, "") == link.point
      assert VCT.vct_path_for(repo, "./src/auth") == link.point <> "/src/auth"
      assert VCT.vct_path_for(repo, "src/auth") == link.point <> "/src/auth"
      assert VCT.vct_path_for(repo, "src/auth/") == link.point <> "/src/auth"

      # Out-of-range / malformed relative paths.
      assert VCT.vct_path_for(repo, "../escape") == nil
      assert VCT.vct_path_for(repo, "./a/../b") == nil
      assert VCT.vct_path_for(repo, Path.join(tmp, "absolute")) == nil

      assert VCT.vct_path_for(Path.join(tmp, "unlinked"), "./") == nil
    end

    test "forget/1 removes by VCT point and by OS path", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      first = Path.join(tmp, "first")
      second = Path.join(tmp, "second")

      assert {:ok, m1} = VCT.link(first)
      assert {:ok, m2} = VCT.link(second)

      assert :ok = VCT.forget(m1.point)
      assert [%Link{point: remaining}] = VCT.projects()
      assert remaining == m2.point
      assert length(EvoGit.Store.list_vct_links(stack.store)) == 1

      assert :ok = VCT.forget(VctPath.parse!(m2.point))
      assert VCT.projects() == []
      assert EvoGit.Store.list_vct_links(stack.store) == []

      assert {:ok, m3} = VCT.link(second)
      assert :ok = VCT.forget(second)
      assert VCT.projects() == []
      assert m3.point == m2.point
    end

    test "forget/1 reports missing or invalid targets", %{tmp_dir: tmp} do
      start_stack(tmp)

      assert {:error, :not_found} = VCT.forget("vct:///projects/absent")
      assert {:error, :not_found} = VCT.forget("/not/linked")
      assert {:error, :invalid_point} = VCT.forget("vct://host/projects/foo")
    end
  end

  ## Listing and search

  describe "projects/1 and search/2" do
    test "projects/1 is newest first with nil last and honours :limit", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      :ok =
        EvoGit.Store.save_vct_links(stack.store, [
          %{
            "point" => "vct:///projects/alpha",
            "path" => Path.join(tmp, "alpha"),
            "name" => "Alpha",
            "kind" => "git",
            "last_opened_at" => ~U[2020-01-01 00:00:00Z]
          },
          %{
            "point" => "vct:///projects/beta",
            "path" => Path.join(tmp, "beta"),
            "name" => "Beta",
            "kind" => "git",
            "last_opened_at" => nil
          },
          %{
            "point" => "vct:///projects/gamma",
            "path" => Path.join(tmp, "gamma"),
            "name" => "Gamma",
            "kind" => "git",
            "last_opened_at" => ~U[2024-06-01 00:00:00Z]
          }
        ])

      stop_vct!(stack)
      restart_stack(tmp, stack)

      assert points(VCT.projects()) == [
               "vct:///projects/gamma",
               "vct:///projects/alpha",
               "vct:///projects/beta"
             ]

      assert points(VCT.projects(limit: 2)) == [
               "vct:///projects/gamma",
               "vct:///projects/alpha"
             ]

      # The :limit is a projection concern only — every link is retained.
      assert length(VCT.projects()) == 3
      assert length(VCT.projects(limit: 0)) == 3
    end

    test "search/2 is a case-insensitive substring match over name, path and point",
         %{tmp_dir: tmp} do
      start_stack(tmp)

      assert {:ok, _} = VCT.link(Path.join(tmp, "AlphaRepo"), name: "First")
      assert {:ok, _} = VCT.link(Path.join(tmp, "beta"), name: "Second Project")
      assert {:ok, _} = VCT.link(Path.join(tmp, "gamma"), name: "Third")

      # By name, case-insensitively.
      assert points(VCT.search("first")) == ["vct:///projects/AlphaRepo"]
      assert points(VCT.search("SECOND")) == ["vct:///projects/beta"]
      # By OS path.
      assert points(VCT.search("alpharepo")) == ["vct:///projects/AlphaRepo"]
      # By VCT point.
      assert points(VCT.search("projects/gamma")) == ["vct:///projects/gamma"]

      # A blank query matches everything; a non-binary query matches nothing.
      assert length(VCT.search("")) == 3
      assert length(VCT.search("   ")) == 3
      assert VCT.search(nil) == []
      assert VCT.search(42) == []

      # Newest first, capped by :limit.
      assert length(VCT.search("", limit: 2)) == 2
      assert points(VCT.search("", limit: 1)) == VCT.projects() |> points() |> Enum.take(1)
    end
  end

  ## Reserved (system) links

  describe "ensure_link/3 at a reserved point" do
    test "inserts a reserved link without requiring the path to exist", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      path = Path.join(tmp, "genesis-source-does-not-exist")

      assert {:ok, %Link{} = link} =
               VCT.ensure_link("vct:///genesis-source", path, name: "genesis-source")

      assert link.point == "vct:///genesis-source"
      assert link.path == path
      assert link.name == "genesis-source"
      assert link.kind == "git"
      # A system link is not "opened": it carries no recency timestamp.
      assert link.last_opened_at == nil
      refute File.exists?(path)

      # Persisted…
      assert [row] = EvoGit.Store.list_vct_links(stack.store)
      assert row["point"] == "vct:///genesis-source"
      assert row["path"] == path
      assert row["last_opened_at"] == nil

      # …but NOT part of the user's project list.
      assert VCT.projects() == []
      assert VCT.search("") == []
    end

    test "is idempotent for the same point and path (no write, no churn)", %{tmp_dir: tmp} do
      old = ~U[2020-01-01 00:00:00.000Z]
      stack = start_stack(tmp)
      path = Path.join(tmp, "source")

      :ok =
        EvoGit.Store.save_vct_links(stack.store, [
          %{
            "point" => "vct:///genesis-source",
            "path" => path,
            "name" => "Source",
            "kind" => "git",
            "last_opened_at" => old
          }
        ])

      stop_vct!(stack)
      restart_stack(tmp, stack)

      assert {:ok, first} = VCT.ensure_link("vct:///genesis-source", path)
      assert first.name == "Source"
      assert ms(first.last_opened_at) == ms(old)

      # A second ensure — even with a trailing separator and a blank name — is a
      # no-op: same link, unchanged name and timestamp.
      assert {:ok, second} =
               VCT.ensure_link(VctPath.parse!("vct:///genesis-source"), path <> "/")

      assert second == first
      assert ms(second.last_opened_at) == ms(old)
      assert second.name == "Source"

      # Exactly one row, still at the original timestamp.
      assert [row] = EvoGit.Store.list_vct_links(stack.store)
      assert row["point"] == "vct:///genesis-source"
      assert row["name"] == "Source"
      assert row["last_opened_at"] == ms(old)
    end

    test "re-points an existing reserved point to a different path", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      first_path = Path.join(tmp, "machine-a/source")
      second_path = Path.join(tmp, "machine-b/source")

      assert {:ok, first} = VCT.ensure_link("vct:///genesis-source", first_path, name: "Source")

      # No supplied name: the previous display name is kept.
      assert {:ok, second} = VCT.ensure_link("vct:///genesis-source", second_path)
      assert second.point == first.point
      assert second.path == second_path
      assert second.name == "Source"
      assert second.last_opened_at == first.last_opened_at

      # A same-path ensure never renames (no churn)…
      assert {:ok, %Link{name: "Source"}} =
               VCT.ensure_link("vct:///genesis-source", second_path, name: " Ignored ")

      # …while a re-point to a new path takes a non-blank name.
      third_path = Path.join(tmp, "machine-c/source")

      assert {:ok, third} =
               VCT.ensure_link("vct:///genesis-source", third_path, name: " Renamed ")

      assert third.name == "Renamed"
      assert third.path == third_path

      assert [row] = EvoGit.Store.list_vct_links(stack.store)
      assert row["point"] == "vct:///genesis-source"
      assert row["path"] == third_path
      assert row["name"] == "Renamed"
    end

    test "moves a link that the same path holds at another point", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      path = dir!(Path.join(tmp, "shared-source"))

      assert {:ok, project} = VCT.link(path, name: "Project")
      assert project.point == "vct:///projects/shared-source"

      assert {:ok, moved} = VCT.ensure_link("vct:///genesis-source", path)
      assert moved.point == "vct:///genesis-source"
      assert moved.path == path
      assert moved.name == "Project"
      assert ms(moved.last_opened_at) == ms(project.last_opened_at)

      # The project row is gone — one OS path, one row.
      assert VCT.projects() == []
      assert [row] = EvoGit.Store.list_vct_links(stack.store)
      assert row["point"] == "vct:///genesis-source"
      assert VCT.resolve(path) == {:ok, moved}
    end

    test "removes a row that already links the new path elsewhere", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      first_path = Path.join(tmp, "first")
      shared = Path.join(tmp, "shared")

      assert {:ok, _} = VCT.ensure_link("vct:///genesis-source", first_path)
      assert {:ok, other} = VCT.link(shared)
      assert other.point == "vct:///projects/shared"

      assert {:ok, repointed} = VCT.ensure_link("vct:///genesis-source", shared)
      assert repointed.point == "vct:///genesis-source"
      assert repointed.path == shared

      points_in_store =
        stack.store |> EvoGit.Store.list_vct_links() |> Enum.map(& &1["point"])

      assert points_in_store == ["vct:///genesis-source"]
      assert VCT.projects() == []
    end

    test "rejects an invalid point or path", %{tmp_dir: tmp} do
      start_stack(tmp)
      path = Path.join(tmp, "repo")

      assert {:error, :invalid_point} = VCT.ensure_link("not-a-vct-url", path)
      assert {:error, :invalid_point} = VCT.ensure_link("vct://host/genesis-source", path)
      assert {:error, :invalid_point} = VCT.ensure_link(nil, path)
      assert {:error, :relative_path} = VCT.ensure_link("vct:///genesis-source", "relative/dir")
      assert {:error, :invalid_path} = VCT.ensure_link("vct:///genesis-source", "  ")
      assert EvoGit.Store.list_vct_links(start_stack(tmp).store) == []
    end
  end

  describe "reserved links and the project-facing API" do
    test "projects/1 and search/2 hide them while resolution finds them", %{tmp_dir: tmp} do
      start_stack(tmp)
      source = dir!(Path.join(tmp, "source"))
      project = Path.join(tmp, "project")

      assert {:ok, reserved} = VCT.ensure_link("vct:///genesis-source", source, name: "Source")
      assert {:ok, project_link} = VCT.link(project)

      # Lists/searches see the project only — even a blank search, and even a
      # query that only the reserved link would match.
      assert points(VCT.projects()) == [project_link.point]
      assert points(VCT.search("")) == [project_link.point]
      assert VCT.search("genesis-source") == []
      assert VCT.search("vct:///genesis-source") == []

      # Resolution includes the reserved link.
      assert {:ok, ^reserved} = VCT.resolve("vct:///genesis-source")
      assert {:ok, ^reserved} = VCT.resolve(source)
      assert %Link{point: "vct:///genesis-source"} = VCT.link_for_path(source)

      assert VCT.link_for_path(Path.join(source, "src/auth")).point == "vct:///genesis-source"
      assert VCT.vct_path_for(source, "./src") == "vct:///genesis-source/src"
      assert VCT.vct_path_for(source, "./") == "vct:///genesis-source"
      # The project link still wins for paths under it.
      assert VCT.vct_path_for(project, "./src") == project_link.point <> "/src"
    end

    test "forget/1 refuses a reserved point and its OS path", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      source = Path.join(tmp, "source")

      assert {:ok, reserved} = VCT.ensure_link("vct:///genesis-source", source)

      # A reserved POINT is refused whether or not a row exists.
      assert {:error, :reserved_point} = VCT.forget("vct:///genesis-source")
      assert {:error, :reserved_point} = VCT.forget(VctPath.parse!("vct:///genesis-source"))
      assert {:error, :reserved_point} = VCT.forget("vct:///genesis-source/nested")
      assert {:error, :reserved_point} = VCT.forget("vct:///")
      assert {:error, :reserved_point} = VCT.forget("vct:///projects")
      assert {:error, :reserved_point} = VCT.forget("vct:///not-linked-at-all")

      # …and so is the OS-path form.
      assert {:error, :reserved_point} = VCT.forget(source)

      # The link survives and is still resolvable, and nothing was persisted away.
      assert VCT.resolve("vct:///genesis-source") == {:ok, reserved}
      assert [row] = EvoGit.Store.list_vct_links(stack.store)
      assert row["point"] == "vct:///genesis-source"

      # Project links keep today's behaviour.
      assert {:ok, project} = VCT.link(Path.join(tmp, "project"))
      assert :ok = VCT.forget(project.point)
      assert {:error, :not_found} = VCT.forget("vct:///projects/absent")
      assert {:error, :invalid_point} = VCT.forget("vct://host/projects/foo")
    end
  end

  describe "Table.enforce_cap/2 (pure)" do
    test "caps project links only and retains reserved ones" do
      reserved = Link.new("vct:///genesis-source", "/src/genesis-source", last_opened_at: nil)

      oldest =
        Link.new("vct:///projects/oldest", "/p/oldest", last_opened_at: ~U[2020-01-01 00:00:00Z])

      middle =
        Link.new("vct:///projects/middle", "/p/middle", last_opened_at: ~U[2022-01-01 00:00:00Z])

      newest =
        Link.new("vct:///projects/newest", "/p/newest", last_opened_at: ~U[2024-01-01 00:00:00Z])

      links = [oldest, reserved, middle, newest]

      # cap 2 over 3 projects: exactly the oldest project is evicted, the
      # reserved link survives, and surviving members keep their positions.
      assert EvoGit.VCT.Table.enforce_cap(links, 2) == [reserved, middle, newest]
      # A cap at (or above) the project count is a no-op.
      assert EvoGit.VCT.Table.enforce_cap(links, 3) == links
      assert EvoGit.VCT.Table.enforce_cap(links, 10) == links
      # Non-positive / non-integer caps leave the list untouched.
      assert EvoGit.VCT.Table.enforce_cap(links, 0) == links
      assert EvoGit.VCT.Table.enforce_cap(links, "many") == links
    end

    test "reserved links alone never trigger eviction" do
      reserved = [
        Link.new("vct:///genesis-source", "/src/a"),
        Link.new("vct:///", "/src/b")
      ]

      assert EvoGit.VCT.Table.enforce_cap(reserved, 1) == reserved
    end
  end

  describe "the :system_links init option" do
    test "ensures a host-declared reserved link at boot", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      source = Path.join(tmp, "genesis-source")

      # Booted without system links first: the table is empty.
      assert VCT.projects() == []

      stop_vct!(stack)

      system_links = [
        %{point: "vct:///genesis-source", path: source, name: "genesis-source"},
        %{point: "vct:///extra-system", path: Path.join(tmp, "extra")}
      ]

      restart_stack(tmp, stack, system_links: system_links)

      assert {:ok, %Link{} = link} = VCT.resolve("vct:///genesis-source")
      assert link.path == source
      assert link.name == "genesis-source"
      assert {:ok, %Link{name: "extra"}} = VCT.resolve("vct:///extra-system")

      # Persisted, but invisible to the project list.
      assert stack.store
             |> EvoGit.Store.list_vct_links()
             |> Enum.map(& &1["point"])
             |> Enum.sort() ==
               ["vct:///extra-system", "vct:///genesis-source"]

      assert VCT.projects() == []
      assert VCT.search("") == []

      # A SECOND boot with the same list must not duplicate the rows.
      stop_vct!(stack)
      restart_stack(tmp, stack, system_links: system_links)

      rows = EvoGit.Store.list_vct_links(stack.store)
      assert length(rows) == 2
      assert {:ok, %Link{path: ^source}} = VCT.resolve("vct:///genesis-source")
    end

    test "a system link never steals a project link's OS path", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      path = Path.join(tmp, "genesis")

      assert {:ok, project} = VCT.link(path)
      assert project.point == "vct:///projects/genesis"

      Phoenix.PubSub.subscribe(stack.pubsub, "vct")

      # The system link names the SAME OS path at a different (reserved) point.
      # `Table.ensure_link/4` alone would MOVE the project row onto the reserved
      # point — and `projects/1` would silently stop listing it.
      stop_vct!(stack)
      restart_stack(tmp, stack, system_links: [%{point: "vct:///genesis-source", path: path}])

      # The project row is untouched: same point, same path, still listed.
      assert [listed] = VCT.projects()
      assert listed.point == project.point
      assert listed.path == project.path
      assert ms(listed.last_opened_at) == ms(project.last_opened_at)

      assert {:ok, %Link{point: "vct:///projects/genesis", path: ^path}} =
               VCT.resolve("vct:///projects/genesis")

      assert {:ok, %Link{point: "vct:///projects/genesis", path: ^path}} = VCT.resolve(path)

      # The reserved entry took NOTHING: its point keeps its previous binding
      # (here: none at all).
      assert VCT.resolve("vct:///genesis-source") == {:error, :not_found}

      # Nothing was written for the SKIPPED entry (its point keeps no binding),
      # and nothing was announced. The table DOES hold the boot backfill's
      # single-member workspace for the untouched project link.
      assert [row, backfilled] = EvoGit.Store.list_vct_links(stack.store)
      assert row["point"] == "vct:///projects/genesis"
      assert row["path"] == path

      assert backfilled ==
               backfilled_workspace_row(project.point, path, ms(project.last_opened_at))

      refute_receive {:vct_updated, _node}, 100
    end

    test "still re-points a reserved link between reserved points", %{tmp_dir: tmp} do
      first = Path.join(tmp, "machine-a/genesis")
      second = Path.join(tmp, "machine-b/genesis")

      stack =
        start_stack(tmp, system_links: [%{point: "vct:///genesis-source", path: first}])

      assert {:ok, %Link{path: ^first}} = VCT.resolve("vct:///genesis-source")

      stop_vct!(stack)
      restart_stack(tmp, stack, system_links: [%{point: "vct:///genesis-source", path: second}])

      # A reserved→reserved move is not a project takeover: it is still applied.
      assert {:ok, %Link{path: ^second}} = VCT.resolve("vct:///genesis-source")

      assert stack.store |> EvoGit.Store.list_vct_links() |> Enum.map(& &1["point"]) ==
               ["vct:///genesis-source"]

      assert VCT.projects() == []
    end

    test "skips malformed system links and never fails boot", %{tmp_dir: tmp} do
      good = Path.join(tmp, "good")

      {stack, log} =
        with_log(fn ->
          start_stack(tmp,
            system_links: [
              "garbage",
              %{point: "not-a-vct-url", path: good},
              %{point: "vct:///blank-path", path: "   "},
              %{path: good},
              %{point: "vct:///good", path: good}
            ]
          )
        end)

      assert {:ok, %Link{path: ^good}} = VCT.resolve("vct:///good")
      assert log =~ "malformed system link"

      # Only the well-formed entry reached the table (and the store).
      assert stack.store |> EvoGit.Store.list_vct_links() |> Enum.map(& &1["point"]) ==
               ["vct:///good"]
    end

    test "defaults to no system links", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      assert VCT.projects() == []
      assert VCT.search("") == []
      assert VCT.resolve("vct:///genesis-source") == {:error, :not_found}
      assert EvoGit.Store.list_vct_links(stack.store) == []
    end
  end

  ## The VCT root

  describe "root_dir/0" do
    test "answers the stack's <data_dir>/vct, also after a restart", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      assert VCT.root_dir() == stack.vct_dir
      assert VCT.root_dir() == Path.join(stack.data_dir, "vct")
      # The root is a real directory (and a git repository) from boot.
      assert File.dir?(VCT.root_dir())

      stop_vct!(stack)
      restart_stack(tmp, stack)

      assert VCT.root_dir() == stack.vct_dir
    end

    test "an isolated instance with its own :data_dir answers ITS OWN root", %{tmp_dir: tmp} do
      first = start_stack(tmp)
      assert VCT.root_dir() == first.vct_dir

      second_data = Path.join(tmp, "second-data")
      second = start_stack(tmp, data_dir: second_data)

      assert second.vct_dir == Path.join(second_data, "vct")
      assert VCT.root_dir() == second.vct_dir
      assert VCT.root_dir() != first.vct_dir
    end

    test "with no reachable server it falls back to the configured data dir" do
      Process.put(:evogit_vct_server, :evogit_vct_absent_for_vct_test)

      expected = Path.join(Application.get_env(:evo_git, :data_dir), "vct")
      assert VCT.root_dir() == expected

      # Drop the dead seam: the app-global singleton answers again.
      Process.delete(:evogit_vct_server)
      assert is_binary(VCT.root_dir())
    end
  end

  describe "physical_path/1" do
    test "maps every point class into the materialized tree", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      assert VCT.physical_path("vct:///projects/genesis") ==
               {:ok, Path.join([stack.vct_dir, "projects", "genesis"])}

      assert VCT.physical_path("vct:///workspaces/team") ==
               {:ok, Path.join([stack.vct_dir, "workspaces", "team"])}

      assert VCT.physical_path("vct:///genesis-source") ==
               {:ok, Path.join(stack.vct_dir, "genesis-source")}

      # The root point IS the root.
      assert VCT.physical_path("vct:///") == {:ok, stack.vct_dir}

      # A `%EvoGit.VCT.Path{}` names the same point as its URL.
      assert VCT.physical_path(VctPath.parse!("vct:///projects/genesis")) ==
               {:ok, Path.join([stack.vct_dir, "projects", "genesis"])}
    end

    test "answers the path without requiring it to exist", %{tmp_dir: tmp} do
      start_stack(tmp)
      dir = dir!(Path.join(tmp, "project"))

      assert {:ok, link} = VCT.link(dir)
      assert {:ok, physical} = VCT.physical_path(link.point)
      assert {:ok, ^dir} = File.read_link(physical)

      # A point with no link still has a physical path, and nothing exists there.
      assert {:ok, absent} = VCT.physical_path("vct:///projects/never-linked")
      refute File.exists?(absent)

      assert :ok = VCT.forget(link.point)
      # Forgetting removes the SYMLINK; the answer is still the same path.
      assert VCT.physical_path(link.point) == {:ok, physical}
      refute File.exists?(physical)
    end

    test "rejects garbage points", %{tmp_dir: tmp} do
      start_stack(tmp)

      assert VCT.physical_path(nil) == {:error, :invalid_point}
      assert VCT.physical_path(123) == {:error, :invalid_point}
      assert VCT.physical_path("http://x") == {:error, :invalid_point}
      assert VCT.physical_path("vct://") == {:error, :invalid_point}
    end

    test "an unreachable server degrades to {:error, :vct_unavailable}", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      Process.put(:evogit_vct_server, :evogit_vct_absent_for_vct_test)
      assert VCT.physical_path("vct:///projects/genesis") == {:error, :vct_unavailable}

      # Restore the stack's own seam: the answer comes back.
      Process.put(:evogit_vct_server, stack.name)
      assert {:ok, _physical} = VCT.physical_path("vct:///projects/genesis")
    end
  end

  describe "link_target/1" do
    test "answers the OS path of a project or reserved link", %{tmp_dir: tmp} do
      start_stack(tmp)
      project = dir!(Path.join(tmp, "project"))
      source = dir!(Path.join(tmp, "genesis-source"))

      assert {:ok, project_link} = VCT.link(project)
      assert {:ok, ^project} = VCT.link_target(project_link.point)
      assert {:ok, ^project} = VCT.link_target(VctPath.parse!(project_link.point))
      # An EXACT OS path resolves too.
      assert {:ok, ^project} = VCT.link_target(project)

      assert {:ok, _} = VCT.ensure_link("vct:///genesis-source", source)
      assert {:ok, ^source} = VCT.link_target("vct:///genesis-source")
      assert {:ok, ^source} = VCT.link_target(source)
    end

    test "a workspace point owns no OS path", %{tmp_dir: tmp} do
      start_stack(tmp)
      member = dir!(Path.join(tmp, "member"))

      assert {:ok, member_link} = VCT.link(member)
      assert {:ok, workspace} = VCT.create_workspace("team", [%{point: member_link.point}])

      assert VCT.link_target(workspace.point) == {:error, :not_a_link}
      assert VCT.link_target(VctPath.parse!(workspace.point)) == {:error, :not_a_link}
    end

    test "reports unknown points and paths as :not_found", %{tmp_dir: tmp} do
      start_stack(tmp)

      assert VCT.link_target("vct:///projects/absent") == {:error, :not_found}
      assert VCT.link_target("/definitely/not/linked") == {:error, :not_found}
    end

    test "reports an unparseable vct: point as :invalid_point", %{tmp_dir: tmp} do
      start_stack(tmp)

      assert VCT.link_target("vct://host/projects/foo") == {:error, :invalid_point}
      # A non-`vct:` argument is an OS PATH, so it is a genuine absence.
      assert VCT.link_target("http://x") == {:error, :not_found}
      assert VCT.link_target(nil) == {:error, :not_found}
    end

    test "an unreachable server degrades to {:error, :vct_unavailable}", %{tmp_dir: tmp} do
      stack = start_stack(tmp)

      Process.put(:evogit_vct_server, :evogit_vct_absent_for_vct_test)
      assert VCT.link_target("vct:///projects/genesis") == {:error, :vct_unavailable}

      Process.put(:evogit_vct_server, stack.name)
      assert VCT.link_target("vct:///projects/genesis") == {:error, :not_found}
    end
  end

  describe "reconcile/0" do
    test "is idempotent and restores deleted objects", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      project = dir!(Path.join(tmp, "project"))
      member = dir!(Path.join(tmp, "member"))

      assert {:ok, project_link} = VCT.link(project)
      assert {:ok, member_link} = VCT.link(member)
      assert {:ok, workspace} = VCT.create_workspace("team", [%{point: member_link.point}])

      assert {:ok, project_physical} = VCT.physical_path(project_link.point)
      assert {:ok, workspace_physical} = VCT.physical_path(workspace.point)
      member_physical = Path.join(workspace_physical, "member")
      assert project_physical == Path.join([stack.vct_dir, "projects", "project"])

      assert {:ok, ^project} = File.read_link(project_physical)
      assert {:ok, ^member} = File.read_link(member_physical)

      # Somebody deletes the materialized objects; the TABLE is untouched.
      assert :ok = File.rm(project_physical)
      assert :ok = File.rm(member_physical)
      refute File.exists?(project_physical)
      refute File.exists?(member_physical)

      assert :ok = VCT.reconcile()

      assert {:ok, ^project} = File.read_link(project_physical)
      assert {:ok, ^member} = File.read_link(member_physical)

      # Idempotent: further passes change nothing, in the tree or the table.
      assert :ok = VCT.reconcile()
      assert :ok = VCT.reconcile()
      assert {:ok, ^project} = File.read_link(project_physical)
      assert {:ok, ^member} = File.read_link(member_physical)
      assert length(VCT.projects()) == 2
    end

    test "prunes a stale symlink the link table no longer holds", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      dir = dir!(Path.join(tmp, "project"))

      assert {:ok, link} = VCT.link(dir)
      assert {:ok, physical} = VCT.physical_path(link.point)

      # A hand-made symlink under a point with no row is stale.
      stale = Path.join([stack.vct_dir, "projects", "ghost"])
      assert :ok = File.ln_s(dir, stale)

      assert :ok = VCT.reconcile()

      assert {:ok, ^dir} = File.read_link(physical)
      refute File.exists?(stale)
    end

    test "a dead server degrades to :ok", %{tmp_dir: tmp} do
      start_stack(tmp)

      Process.put(:evogit_vct_server, :evogit_vct_absent_for_vct_test)
      assert VCT.reconcile() == :ok
      Process.delete(:evogit_vct_server)
    end
  end

  ## Materialization (the derived tree under the VCT root)

  describe "materialization" do
    test "link/2 creates a symlink to the linked OS path inside the root", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      dir = dir!(Path.join(tmp, "project"))

      assert {:ok, link} = VCT.link(dir)

      assert {:ok, physical} = VCT.physical_path(link.point)
      assert physical == Path.join([stack.vct_dir, "projects", "project"])
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(physical)
      assert {:ok, ^dir} = File.read_link(physical)
      # Materialization never writes INTO the linked project.
      assert File.ls!(dir) == []
    end

    test "a link to an absent OS path is a BROKEN symlink, never a directory", %{tmp_dir: tmp} do
      start_stack(tmp)
      path = Path.join(tmp, "does-not-exist")

      assert {:ok, link} = VCT.link(path)
      assert {:ok, physical} = VCT.physical_path(link.point)

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(physical)
      assert {:ok, ^path} = File.read_link(physical)
      refute File.exists?(path)
      refute File.exists?(physical)
    end

    test "ensure_link/3 materializes a reserved top-level symlink", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      dir = dir!(Path.join(tmp, "genesis-source"))

      assert {:ok, %Link{point: "vct:///genesis-source"}} =
               VCT.ensure_link("vct:///genesis-source", dir)

      assert VCT.physical_path("vct:///genesis-source") ==
               {:ok, Path.join(stack.vct_dir, "genesis-source")}

      physical = Path.join(stack.vct_dir, "genesis-source")
      assert {:ok, ^dir} = File.read_link(physical)
    end

    test "re-pointing a reserved link re-points its symlink", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      first = dir!(Path.join(tmp, "machine-a/source"))
      second = dir!(Path.join(tmp, "machine-b/source"))
      physical = Path.join(stack.vct_dir, "genesis-source")

      assert {:ok, _} = VCT.ensure_link("vct:///genesis-source", first)
      assert {:ok, ^first} = File.read_link(physical)

      assert {:ok, _} = VCT.ensure_link("vct:///genesis-source", second)
      assert {:ok, ^second} = File.read_link(physical)
    end

    test "forget/1 removes the symlink and never the target directory", %{tmp_dir: tmp} do
      start_stack(tmp)
      dir = dir!(Path.join(tmp, "project"))

      assert {:ok, link} = VCT.link(dir)
      assert {:ok, physical} = VCT.physical_path(link.point)
      assert {:ok, ^dir} = File.read_link(physical)

      assert :ok = VCT.forget(link.point)

      assert {:error, :enoent} = File.read_link(physical)
      # The link TARGET is untouched: the VCT never deletes a linked project.
      assert File.dir?(dir)
    end

    test "create_workspace/3 materializes a real directory of member symlinks",
         %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      alpha = dir!(Path.join(tmp, "alpha"))
      beta = dir!(Path.join(tmp, "beta"))

      assert {:ok, alpha_link} = VCT.link(alpha)
      assert {:ok, beta_link} = VCT.link(beta)

      assert {:ok, workspace} =
               VCT.create_workspace("team", [
                 %{point: beta_link.point},
                 %{point: alpha_link.point}
               ])

      assert workspace.point == "vct:///workspaces/team"
      assert {:ok, physical} = VCT.physical_path(workspace.point)
      assert physical == Path.join([stack.vct_dir, "workspaces", "team"])
      assert File.dir?(physical)
      # ONE symlink per resolved member, in STORED order.
      assert physical |> File.ls!() |> Enum.sort() == ["alpha", "beta"]
      assert {:ok, ^beta} = File.read_link(Path.join(physical, "beta"))
      assert {:ok, ^alpha} = File.read_link(Path.join(physical, "alpha"))
    end

    test "forgetting a workspace removes its member symlinks", %{tmp_dir: tmp} do
      stack = start_stack(tmp)
      alpha = dir!(Path.join(tmp, "alpha"))

      assert {:ok, alpha_link} = VCT.link(alpha)
      assert {:ok, workspace} = VCT.create_workspace("team", [%{point: alpha_link.point}])

      assert {:ok, physical} = VCT.physical_path(workspace.point)
      member_physical = Path.join(physical, "alpha")
      assert {:ok, ^alpha} = File.read_link(member_physical)

      assert :ok = VCT.forget(workspace.point)

      assert {:error, :enoent} = File.read_link(member_physical)
      refute File.dir?(physical)
      # The member's own project link and its target survive.
      assert File.dir?(alpha)
      assert {:ok, ^alpha} = File.read_link(Path.join([stack.vct_dir, "projects", "alpha"]))
    end
  end

  ## Broadcasts

  describe "broadcasts" do
    test "publishes only on \"vct\" for link, forget and put_global_context", %{tmp_dir: tmp} do
      # The stack's OWN PubSub instance: no sibling test can publish here.
      stack = start_stack(tmp)
      own_node = node()

      Phoenix.PubSub.subscribe(stack.pubsub, "vct")
      Phoenix.PubSub.subscribe(stack.pubsub, "recent_projects")

      path = Path.join(tmp, "broadcast")

      assert {:ok, link} = VCT.link(path)
      assert_receive {:vct_updated, ^own_node}, 2_000

      assert :ok = VCT.forget(link.point)
      assert_receive {:vct_updated, ^own_node}, 2_000

      assert :ok = VCT.put_global_context("# Global context\n")
      assert_receive {:vct_updated, ^own_node}, 2_000

      # Link mutations publish only `{:vct_updated, node}` on "vct": there is
      # no "recent_projects" topic in EvoGit at all.
      refute_receive {:recent_projects_updated}, 200
    end

    test "does not publish when a mutation fails", %{tmp_dir: tmp} do
      # Subscribing to the stack's ISOLATED PubSub instance is what makes this
      # deterministic: every other VCT case broadcasts on its own instance.
      stack = start_stack(tmp)
      own_node = node()

      Phoenix.PubSub.subscribe(stack.pubsub, "vct")

      # Failed mutations are answered BEFORE the broadcast point, so nothing may
      # arrive — now or after the failures.
      refute_receive {:vct_updated, ^own_node}, 100

      assert {:error, :relative_path} = VCT.link("relative/dir")
      assert {:error, :not_found} = VCT.forget("vct:///projects/absent")

      refute_receive {:vct_updated, ^own_node}, 100
    end
  end

  ## Degradation

  describe "a store that is unavailable" do
    test "degrades reads and mutations without crashing init", %{tmp_dir: tmp} do
      dead_store = :"vct_dead_store_#{System.unique_integer([:positive])}"

      # init must never crash on a dead store.
      start_stack(tmp, store: dead_store)

      path = Path.join(tmp, "repo")

      assert VCT.projects() == []
      assert VCT.projects(limit: 5) == []
      assert VCT.search("repo") == []
      assert VCT.link_for_path(path) == nil
      assert VCT.vct_path_for(path, "./src") == nil
      assert VCT.resolve("vct:///projects/foo") == {:error, :not_found}

      assert {:error, :store_unavailable} = VCT.link(path)
      # A failed persist leaves the in-memory table untouched: nothing was
      # linked, so a forget finds nothing (and persists nothing).
      assert VCT.projects() == []
      assert {:error, :not_found} = VCT.forget(path)
    end

    test "a dead server degrades every call to its documented empty value", %{tmp_dir: tmp} do
      absent = :"vct_absent_#{System.unique_integer([:positive])}"
      Process.delete(:evogit_vct_server)
      Process.put(:evogit_vct_server, absent)

      assert VCT.projects() == []
      assert VCT.projects(limit: 5) == []
      assert VCT.search("x") == []
      assert VCT.link_for_path(Path.join(tmp, "repo")) == nil
      assert VCT.vct_path_for(Path.join(tmp, "repo"), "./src") == nil
      assert VCT.resolve("vct:///projects/foo") == {:error, :vct_unavailable}
      assert VCT.global_context() == ""
      assert is_binary(VCT.global_context_path())
      assert VCT.link(Path.join(tmp, "repo")) == {:error, :vct_unavailable}
      assert VCT.forget("vct:///projects/foo") == {:error, :vct_unavailable}
      assert VCT.put_global_context("x") == {:error, :vct_unavailable}

      # Leave the process dictionary clean (the app-global singleton is then
      # resolved again, so nothing else is asserted here).
      Process.delete(:evogit_vct_server)
    end
  end

  ## Global context

  describe "global context" do
    test "has no context file and no commit before the first write", %{tmp_dir: tmp} do
      vct = start_stack(tmp)

      assert VCT.global_context_path() == Path.join(vct.vct_dir, "CONTEXT.md")
      assert VCT.global_context() == ""
      refute File.exists?(Path.join(vct.vct_dir, "CONTEXT.md"))

      # The VCT ROOT is a real git repository from boot (`mkdir_p` + `git init`
      # + the root `.gitignore`), so it exists but holds NO commit yet.
      assert File.dir?(Path.join(vct.vct_dir, ".git"))
      assert File.exists?(Path.join(vct.vct_dir, ".gitignore"))
      assert {:error, {_tag, _output}} = EvoGit.Adapters.Git.rev_parse(vct.vct_dir)
    end

    test "writes the context file and commits it into the root repository", %{tmp_dir: tmp} do
      vct = start_stack(tmp)

      assert :ok = VCT.put_global_context("# Global context\n\nBody.\n")
      assert VCT.global_context() == "# Global context\n\nBody.\n"
      assert File.exists?(Path.join(vct.vct_dir, "CONTEXT.md"))
      assert File.exists?(Path.join(vct.vct_dir, ".git"))

      gitignore = File.read!(Path.join(vct.vct_dir, ".gitignore"))
      assert gitignore =~ "*.tmp"

      assert {:ok, head_sha} = EvoGit.Adapters.Git.rev_parse(vct.vct_dir)

      # An identical write stages nothing, so HEAD must not move.
      assert :ok = VCT.put_global_context("# Global context\n\nBody.\n")
      assert {:ok, ^head_sha} = EvoGit.Adapters.Git.rev_parse(vct.vct_dir)

      # A real edit produces a new commit.
      assert :ok = VCT.put_global_context("# Global context\n\nChanged.\n")
      assert {:ok, changed_sha} = EvoGit.Adapters.Git.rev_parse(vct.vct_dir)
      assert changed_sha != head_sha
      assert VCT.global_context() == "# Global context\n\nChanged.\n"
    end

    test "blank content never commits", %{tmp_dir: tmp} do
      vct = start_stack(tmp)

      assert :ok = VCT.put_global_context("")
      assert File.exists?(Path.join(vct.vct_dir, "CONTEXT.md"))
      assert {:error, {_tag, _output}} = EvoGit.Adapters.Git.rev_parse(vct.vct_dir)

      assert :ok = VCT.put_global_context("   \n\t\n")
      assert {:error, {_tag, _output}} = EvoGit.Adapters.Git.rev_parse(vct.vct_dir)
      assert VCT.global_context() == "   \n\t\n"
    end

    test "rejects non-binary content", %{tmp_dir: tmp} do
      start_stack(tmp)

      assert {:error, :invalid_content} = VCT.put_global_context(nil)
      assert {:error, :invalid_content} = VCT.put_global_context(123)
    end

    test "syncing a restored global context at boot is idempotent", %{tmp_dir: tmp} do
      data_dir = Path.join(tmp, "restored-#{System.unique_integer([:positive])}")
      vct_dir = Path.join(data_dir, "vct")
      File.mkdir_p!(vct_dir)
      content = "# Restored global context\n\nBody.\n"
      File.write!(Path.join(vct_dir, "CONTEXT.md"), content)

      vct = start_stack(tmp, data_dir: data_dir)

      # Boot ensured the root repository and committed the existing file (the
      # root `.gitignore` is staged by the same `git add .`, so the tree ends
      # up CLEAN).
      assert vct.vct_dir == vct_dir
      assert File.exists?(Path.join(vct_dir, ".git"))
      assert {:ok, ""} = EvoGit.Adapters.Git.status(vct_dir)

      assert {:ok, "Update global context"} =
               EvoGit.Adapters.Git.log(vct_dir, ["-1", "--pretty=%s"])

      assert {:ok, committed} = EvoGit.Adapters.Git.show(vct_dir, ["HEAD:CONTEXT.md"])
      assert String.trim(committed) == String.trim(content)

      assert {:ok, first_sha} = EvoGit.Adapters.Git.rev_parse(vct_dir)

      # A second boot over the SAME data dir stages nothing: no new commit.
      stop_vct!(vct)
      restart_stack(tmp, vct)
      assert {:ok, ^first_sha} = EvoGit.Adapters.Git.rev_parse(vct_dir)
      assert {:ok, ""} = EvoGit.Adapters.Git.status(vct_dir)
    end

    test "an absent or blank global context commits nothing at boot", %{tmp_dir: tmp} do
      absent = start_stack(tmp)
      assert File.dir?(Path.join(absent.vct_dir, ".git"))
      refute File.exists?(Path.join(absent.vct_dir, "CONTEXT.md"))
      assert {:error, {_tag, _output}} = EvoGit.Adapters.Git.rev_parse(absent.vct_dir)

      data_dir = Path.join(tmp, "blank-#{System.unique_integer([:positive])}")
      vct_dir = Path.join(data_dir, "vct")
      File.mkdir_p!(vct_dir)
      File.write!(Path.join(vct_dir, "CONTEXT.md"), "   \n\t\n")

      blank = start_stack(tmp, data_dir: data_dir)
      assert blank.vct_dir == vct_dir
      assert File.dir?(Path.join(vct_dir, ".git"))
      assert {:error, {_tag, _output}} = EvoGit.Adapters.Git.rev_parse(vct_dir)
      assert VCT.global_context() == "   \n\t\n"
    end

    test "a boot-time git failure is logged and never crashes boot", %{tmp_dir: tmp} do
      data_dir = Path.join(tmp, "broken-#{System.unique_integer([:positive])}")
      vct_dir = Path.join(data_dir, "vct")
      File.mkdir_p!(vct_dir)
      File.write!(Path.join(vct_dir, "CONTEXT.md"), "# Restored context\n")
      # A `.git` that is not a usable repository, so every git command fails.
      File.write!(Path.join(vct_dir, ".git"), "not a git repository\n")

      {_stack, log} = with_log(fn -> start_stack(tmp, data_dir: data_dir) end)

      # Boot survived (the instance is up and the file is untouched)...
      assert VCT.projects() == []
      assert VCT.global_context() == "# Restored context\n"
      # ...and the git failure was reported, not raised.
      assert log =~ "global context git sync"
    end
  end

  ## Restart helpers

  # `EvoGit.VCT.Backfill` runs at `EvoGit.VCT.init/1`: a PROJECT link that no
  # workspace member covers yet becomes ONE single-member workspace whose slug
  # AND display name are the repository directory basename (one identity), and
  # whose only member carries the project's point and path as the `"primary"`
  # member. It keeps the source project link's `last_opened_at`. A store holding
  # one project link therefore holds TWO rows after boot, and re-running the
  # backfill appends nothing.
  defp backfilled_workspace_row(project_point, path, last_opened_at) do
    base = Path.basename(path)

    %{
      "point" => "vct:///workspaces/#{base}",
      "path" => nil,
      "name" => base,
      "kind" => "workspace",
      "description" => nil,
      "last_opened_at" => last_opened_at,
      "members" => [
        %{"id" => base, "role" => "primary", "point" => project_point, "path" => path}
      ]
    }
  end

  defp stop_vct!(%{name: name}) do
    stop_supervised!(name)
    :ok
  end

  # Reboots the SAME store-backed VCT (fresh pid, same store, same data dir),
  # which re-reads the link table from SQLite exactly like a process restart.
  defp restart_stack(_tmp, %{name: name, data_dir: data_dir, store: store} = stack, opts \\ []) do
    pid =
      start_supervised!(
        Supervisor.child_spec(
          {EvoGit.VCT, Keyword.merge([name: name, data_dir: data_dir, store: store], opts)},
          id: name
        ),
        restart: :temporary
      )

    %{stack | pid: pid}
  end
end

defmodule EvoGit.VCTTest.CapTest do
  @moduledoc """
  Capacity-cap tests for the VCT link table.

  ## Why this module is `async: false`

  `EvoGit.VCT.max_projects/0` reads the BEAM-global app env key
  `:vct_max_projects` (`Application.get_env(:evo_git, :vct_max_projects)`), and
  the cap is applied inside the VCT server, so there is no per-process seam to
  override. These tests therefore mutate that global configuration and must not
  run alongside any other module that links projects — the documented forcing
  global is `:vct_max_projects` (restored in `on_exit/1`).
  """

  use ExUnit.Case, async: false

  import EvoGit.VCTTest.Helpers

  alias EvoGit.VCT

  @moduletag :tmp_dir

  setup do
    previous = Application.get_env(:evo_git, :vct_max_projects)

    on_exit(fn ->
      if previous == nil do
        Application.delete_env(:evo_git, :vct_max_projects)
      else
        Application.put_env(:evo_git, :vct_max_projects, previous)
      end
    end)

    :ok
  end

  test "max_projects/0 reads the app env with a positive-integer guard", %{tmp_dir: tmp} do
    start_stack(tmp)

    assert VCT.max_projects() == 100

    Application.put_env(:evo_git, :vct_max_projects, 7)
    assert VCT.max_projects() == 7

    # Non-positive / non-integer values fall back to the default.
    Application.put_env(:evo_git, :vct_max_projects, 0)
    assert VCT.max_projects() == 100
    Application.put_env(:evo_git, :vct_max_projects, "many")
    assert VCT.max_projects() == 100
  end

  test "linking beyond the cap evicts the OLDEST links", %{tmp_dir: tmp} do
    Application.put_env(:evo_git, :vct_max_projects, 2)
    stack = start_stack(tmp)

    assert {:ok, oldest} = VCT.link(Path.join(tmp, "oldest"))
    assert {:ok, middle} = VCT.link(Path.join(tmp, "middle"))
    assert {:ok, newest} = VCT.link(Path.join(tmp, "newest"))

    assert points(VCT.projects()) == [newest.point, middle.point]
    refute Enum.any?(VCT.projects(), &(&1.point == oldest.point))

    # The eviction is PERSISTED: the store holds exactly the surviving rows.
    assert stack.store |> EvoGit.Store.list_vct_links() |> Enum.map(& &1["point"]) |> Enum.sort() ==
             Enum.sort([newest.point, middle.point])
  end
end
