defmodule EvoGit.VCT.BackfillTest do
  @moduledoc """
  Exercises `EvoGit.VCT.Backfill` — the idempotent BOOT backfill that turns
  every PROJECT link no workspace references into a single-member workspace.

  The planning rules are PURE, so `plan/1` / `apply/1` / `apply_safe/1` are
  driven with hand-built `%EvoGit.VCT.Link{}` structs: the planned spec, the
  coverage rules (by point, by path, and through the link a member resolves to),
  the RESERVED exclusion and the slug-collision skip. The boot entry point is
  exercised through the isolated VCT stack, where `EvoGit.VCT.init/1` — never a
  manual call — is what backfills a table that already holds project links.

  `apply/1` is a STRICT no-op on its own output: a second pass reports `false`
  and leaves every row, name and member untouched.
  """
  use ExUnit.Case, async: true

  import EvoGit.VCTTest.Helpers

  alias EvoGit.VCT
  alias EvoGit.VCT.Backfill
  alias EvoGit.VCT.Link
  alias EvoGit.VCT.Table
  alias EvoGit.VCT.WorkspaceEntry

  @moduletag :tmp_dir

  defp project(segment, opts \\ []) do
    %Link{
      point: "vct:///projects/" <> segment,
      path: Keyword.get(opts, :path, "/repos/" <> segment),
      name: Keyword.get(opts, :name, segment),
      kind: "git"
    }
  end

  defp workspace(slug, members) do
    %Link{
      point: "vct:///workspaces/" <> slug,
      path: nil,
      name: slug,
      kind: "workspace",
      members: members
    }
  end

  # `EvoGit.Store.list_vct_links/1` answers STRING-KEYED entry maps; the backfill
  # takes links, so the rows go through the SAME decoder boot uses.
  defp decode(rows) do
    Enum.map(rows, fn row ->
      assert {:ok, link} = Link.from_map(row)
      link
    end)
  end

  defp by_point(links), do: Enum.sort_by(links, & &1.point)

  defp unique, do: System.unique_integer([:positive])

  describe "plan/1" do
    test "plans ONE single-member workspace for an unreferenced project link" do
      link = project("alpha", path: "/repos/alpha-repo")

      assert [spec] = Backfill.plan([link])

      # ONE identity feeds BOTH: the repository basename, so the slug follows the
      # directory the link actually points at.
      assert spec.slug == "alpha-repo"
      assert spec.point == "vct:///workspaces/alpha-repo"
      assert spec.name == "alpha-repo"

      assert [
               %{
                 "id" => "alpha-repo",
                 "role" => "primary",
                 "point" => "vct:///projects/alpha",
                 "path" => "/repos/alpha-repo"
               }
             ] = spec.members
    end

    test "the identity falls back to the link name, then to the point segment" do
      no_path = %Link{point: "vct:///projects/beta", path: nil, name: "Beta Display", kind: "git"}
      assert [spec] = Backfill.plan([no_path])
      assert spec.name == "Beta Display"
      # The slug is that SAME identity through `Table.point_segment/1`.
      assert spec.slug == "Beta Display"
      assert spec.point == "vct:///workspaces/Beta Display"
      assert [%{"id" => "Beta Display", "path" => nil}] = spec.members

      blank_name = %Link{point: "vct:///projects/gamma", path: nil, name: "  ", kind: "git"}
      assert [spec] = Backfill.plan([blank_name])
      assert spec.name == "gamma"
      assert spec.slug == "gamma"
      assert [%{"id" => "gamma", "point" => "vct:///projects/gamma"}] = spec.members
    end

    test "a point and an OS path that DISAGREE derive ONE identity (the repo basename)" do
      # The user-visible bug: `vct:///projects/foobar` bound to
      # `/home/bill/Source/genesis` used to backfill a workspace POINTED at
      # `foobar` but NAMED `genesis`. Both now come from the basename.
      link = project("foobar", path: "/home/bill/Source/genesis")

      assert [spec] = Backfill.plan([link])

      assert spec.slug == "genesis"
      assert spec.name == "genesis"
      assert spec.point == "vct:///workspaces/genesis"

      assert [%{"id" => "genesis", "point" => "vct:///projects/foobar", "path" => path}] =
               spec.members

      assert path == "/home/bill/Source/genesis"
    end

    test "the member id is the SANITIZED repository basename" do
      link = project("delta", path: "/repos/del\u0007ta")

      assert [spec] = Backfill.plan([link])

      # The display name is the raw basename; the STABLE member id is sanitized
      # exactly once, here, and the slug is the SAME sanitizer applied to it.
      assert spec.name == "del\u0007ta"
      assert spec.slug == "delta"
      assert [%{"id" => "delta"}] = spec.members
    end

    test "a project covered by a workspace POINT plans nothing" do
      link = project("alpha")
      covering = workspace("team", [%{"point" => link.point}])

      assert Backfill.plan([link, covering]) == []
    end

    test "a project covered by a workspace PATH plans nothing" do
      link = project("alpha", path: "/repos/alpha-repo")
      covering = workspace("team", [%{"path" => link.path}])

      assert Backfill.plan([link, covering]) == []
    end

    test "a project covered through the link its member RESOLVES to plans nothing" do
      link = project("alpha", path: "/repos/alpha-repo")

      # The stored spelling is not the canonical point, so only resolution (not
      # string equality) can tell this member already names the project.
      assert "vct:////projects//alpha/" != link.point
      covering = workspace("team", [%{"point" => "vct:////projects//alpha/"}])

      assert Backfill.plan([covering, link]) == []
    end

    test "a RESERVED (system) link is never backfilled" do
      reserved = %Link{point: "vct:///genesis-source", path: "/opt/genesis", kind: "git"}

      assert Backfill.plan([reserved]) == []
    end

    test "an existing workspace already holding the derived slug DEDUPES the project" do
      link = project("alpha", path: "/repos/alpha")
      occupied = workspace("alpha", [%{"point" => "vct:///projects/somewhere-else"}])

      # No project is ever skipped: the same identity lands on `alpha-2`.
      assert [spec] = Backfill.plan([link, occupied])
      assert spec.slug == "alpha-2"
      assert spec.name == "alpha"
      assert spec.point == "vct:///workspaces/alpha-2"

      {links, true} = Backfill.apply([link, occupied])
      assert List.last(links).point == "vct:///workspaces/alpha-2"
      assert Backfill.apply(links) == {links, false}
    end

    test "every colliding project gets its OWN workspace (-2, -3, …)" do
      # Three distinct repositories that share one directory basename.
      alpha = project("alpha", path: "/repos/one/shared")
      beta = project("beta", path: "/repos/two/shared")
      gamma = project("gamma", path: "/repos/three/shared")
      # …plus a workspace already sitting on the base slug.
      occupied = workspace("shared", [%{"point" => "vct:///projects/elsewhere"}])

      assert [first, second, third] = Backfill.plan([alpha, beta, gamma, occupied])

      assert {first.slug, first.name, first.point} ==
               {"shared-2", "shared", "vct:///workspaces/shared-2"}

      assert {second.slug, second.point} == {"shared-3", "vct:///workspaces/shared-3"}
      assert {third.slug, third.point} == {"shared-4", "vct:///workspaces/shared-4"}
      assert Enum.all?([first, second, third], &(&1.name == "shared"))

      # EVERY project is covered: the planned member refs name each source point.
      member_points =
        [first, second, third] |> Enum.flat_map(& &1.members) |> Enum.map(& &1["point"])

      assert Enum.sort(member_points) ==
               ["vct:///projects/alpha", "vct:///projects/beta", "vct:///projects/gamma"]

      # The deduped slugs are still LEGAL workspace slugs, and a second pass over
      # the applied table is the strict no-op.
      assert Enum.all?([first, second, third], &(Table.point_segment(&1.slug) == &1.slug))

      assert {links, true} = Backfill.apply([alpha, beta, gamma, occupied])
      assert length(links) == 7
      assert Backfill.apply(links) == {links, false}
    end

    test "a non-list link table plans nothing" do
      assert Backfill.plan(nil) == []
      assert Backfill.plan(%{point: "vct:///projects/alpha"}) == []
    end
  end

  describe "path coverage" do
    test "a member path differing only by TRAILING separators/whitespace plans nothing" do
      link = project("alpha", path: "/repos/alpha")

      # `Table.normalize_os_path/1` trims surrounding whitespace and every
      # trailing separator — the SAME normalization the backfill's coverage
      # check applies — so these are not new repositories.
      for member_path <- ["/repos/alpha/", "/repos/alpha///", "  /repos/alpha/  "] do
        covering = workspace("team", [%{"path" => member_path}])
        assert Backfill.plan([link, covering]) == []
      end
    end

    test "LETTER CASE is NOT folded: an OS path is case-sensitive identity" do
      # Pinned because the normalizer deliberately keeps the path as given
      # (`EvoGit.VCT.Table.normalize_os_path/1` trims separators/whitespace but
      # never downcases), so `/repos/Alpha` and `/repos/alpha` are DISTINCT
      # repositories and the project is backfilled once.
      link = project("alpha", path: "/repos/Alpha")
      covering = workspace("team", [%{"path" => "/repos/alpha"}])

      assert [spec] = Backfill.plan([link, covering])
      assert spec.slug == "Alpha"
    end

    test "a project whose OS path is MISSING on disk is still wrapped (metadata-only)" do
      missing = Path.join(System.tmp_dir!(), "evogit_backfill_missing_#{unique()}")
      refute File.exists?(missing)

      link = project("ghost", path: missing)

      # Planning/applying never probes the filesystem: the link is metadata.
      assert [spec] = Backfill.plan([link])
      assert [%{"id" => id, "role" => "primary", "path" => ^missing}] = spec.members
      assert id == Path.basename(missing)

      assert {links, true} = Backfill.apply([link])
      workspace = List.last(links)
      assert workspace.point == "vct:///workspaces/" <> Path.basename(missing)

      assert [%{"point" => "vct:///projects/ghost", "path" => ^missing}] =
               workspace.members

      # The generated ref resolves through the PROJECT LINK (its point), even
      # though the OS path does not exist…
      assert {:ok, %Link{point: "vct:///projects/ghost"}} =
               Table.member_link(links, hd(workspace.members))

      # …while a ref naming only the missing OS path — nothing resolves it —
      # is REPORTED MISSING instead of being dropped.
      orphan = %{
        workspace
        | members: [%{"id" => "ghost", "role" => "primary", "point" => nil, "path" => missing}]
      }

      assert %{members: [], missing: [%{"path" => ^missing}]} =
               WorkspaceEntry.resolve([orphan], orphan)
    end
  end

  describe "apply/1" do
    test "appends one workspace row and is a strict no-op on its own output" do
      link = project("alpha", path: "/repos/alpha-repo")

      assert {[kept, added], true} = Backfill.apply([link])
      assert kept == link
      assert added.point == "vct:///workspaces/alpha-repo"
      assert added.kind == "workspace"
      assert added.path == nil
      assert added.name == "alpha-repo"
      assert added.last_opened_at == nil
      assert added.description == nil

      assert [
               %{
                 "id" => "alpha-repo",
                 "role" => "primary",
                 "point" => "vct:///projects/alpha",
                 "path" => "/repos/alpha-repo"
               }
             ] = added.members

      # No row, name or member churn on the second pass.
      assert Backfill.apply([kept, added]) == {[kept, added], false}
      assert Backfill.apply([kept, added] |> Enum.reverse()) == {[added, kept], false}
    end

    test "carries the source project link's last_opened_at (nil stays nil)" do
      opened = %DateTime{
        year: 2026,
        month: 1,
        day: 2,
        hour: 3,
        minute: 4,
        second: 5,
        microsecond: {0, 0},
        time_zone: "Etc/UTC",
        zone_abbr: "UTC",
        utc_offset: 0,
        std_offset: 0
      }

      stale = %Link{project("beta") | last_opened_at: opened}
      fresh = project("gamma", path: "/repos/gamma")

      {links, true} = Backfill.apply([stale, fresh])
      by_point = Map.new(links, &{&1.point, &1})

      # A backfilled workspace sorts by the recency of the project it wraps…
      assert by_point["vct:///workspaces/beta"].last_opened_at == opened
      # …and a never-opened project stays nil instead of being stamped now.
      assert by_point["vct:///workspaces/gamma"].last_opened_at == nil
    end

    test "a divergent identity is still COVERED by the normalized OS path" do
      # The generated workspace is named after the repository, not the point, so
      # only PATH coverage can keep the second pass a strict no-op.
      link = project("foobar", path: "/home/bill/Source/genesis")

      {links, true} = Backfill.apply([link])
      assert Backfill.plan(links) == []
      assert Backfill.apply(links) == {links, false}

      # The same holds for a hand-written member naming only the trailing-slash
      # spelling of the path.
      covering = workspace("team", [%{"path" => "/home/bill/Source/genesis/"}])
      assert Backfill.plan([link, covering]) == []
    end

    test "appends one workspace per uncovered project, in project-link order" do
      alpha = project("alpha")
      beta = project("beta")

      {links, true} = Backfill.apply([alpha, beta])

      assert Enum.map(links, & &1.point) == [
               "vct:///projects/alpha",
               "vct:///projects/beta",
               "vct:///workspaces/alpha",
               "vct:///workspaces/beta"
             ]
    end
  end

  describe "apply_safe/1" do
    test "is TOTAL — a term that is not a link list is answered unchanged" do
      assert Backfill.apply_safe(nil) == {nil, false}
      assert Backfill.apply_safe(:nonsense) == {:nonsense, false}
      assert Backfill.apply_safe([:garbage, 42]) == {[:garbage, 42], false}
    end

    test "matches apply/1 on a real link table" do
      link = project("alpha")

      assert Backfill.apply_safe([link]) == Backfill.apply([link])
      assert {links, true} = Backfill.apply_safe([link])

      assert by_point(links) |> Enum.map(& &1.point) ==
               ["vct:///projects/alpha", "vct:///workspaces/alpha"]
    end
  end

  describe "boot backfill" do
    test "VCT boot backfills a table that already holds project links, idempotently",
         %{tmp_dir: tmp_dir} do
      alpha = dir!(Path.join(tmp_dir, "repos/alpha"))
      beta = dir!(Path.join(tmp_dir, "repos/beta"))

      # The `:system_links` merge is the ONLY way to hand a boot a table that
      # already holds rows, so boot itself is what has to backfill them.
      stack =
        start_stack(tmp_dir,
          system_links: [
            %{point: "vct:///projects/alpha", path: alpha},
            %{point: "vct:///projects/beta", path: beta}
          ]
        )

      # The server's OWN boot already turned each project into one single-member
      # workspace.
      assert Enum.sort(Enum.map(VCT.workspace_entries(), & &1.slug)) == ["alpha", "beta"]

      for entry <- VCT.workspace_entries() do
        assert entry.path == Path.join([stack.vct_dir, "workspaces", entry.slug])

        assert [%{id: id, role: "primary", name: name, path: path, point: point}] = entry.members
        assert id == entry.slug
        assert name == entry.slug
        assert path == Path.join(tmp_dir, "repos/" <> entry.slug)
        assert point == "vct:///projects/" <> entry.slug

        member = Path.join(entry.path, id)
        assert File.lstat!(member).type == :symlink
        assert File.read_link!(member) == path
      end

      assert length(VCT.workspaces()) == 2

      # The PROJECT list is untouched by the backfill.
      projects = VCT.projects()
      assert length(projects) == 2

      assert by_point(projects) |> Enum.map(&{&1.point, &1.path}) == [
               {"vct:///projects/alpha", alpha},
               {"vct:///projects/beta", beta}
             ]

      # A RUNTIME link is not backfilled on the spot — the backfill is boot-only.
      gamma = dir!(Path.join(tmp_dir, "repos/gamma"))
      assert {:ok, _link} = VCT.link(gamma)
      assert length(VCT.workspace_entries()) == 2

      # Replaying the plan over the REAL rows catches the new project exactly
      # once, and a second pass changes nothing at all.
      rows = EvoGit.Store.list_vct_links(stack.store)
      assert length(rows) == 5

      links = decode(rows)
      assert length(links) == 5

      {once, true} = Backfill.apply(links)

      assert Enum.map(once -- links, &{&1.point, &1.members}) == [
               {"vct:///workspaces/gamma",
                [
                  %{
                    "id" => "gamma",
                    "role" => "primary",
                    "point" => "vct:///projects/gamma",
                    "path" => gamma
                  }
                ]}
             ]

      assert {twice, false} = Backfill.apply(once)
      assert twice == once

      # The pure pass never writes: the stored row set is byte-identical.
      assert EvoGit.Store.list_vct_links(stack.store) == rows
    end
  end
end
