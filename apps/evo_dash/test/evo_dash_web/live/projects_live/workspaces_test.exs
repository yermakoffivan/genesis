defmodule EvoDashWeb.ProjectsLive.WorkspacesTest do
  @moduledoc """
  The phase-2 WORKSPACE surface, PURE half.

  A workspace groups one or more projects (`docs/workspace-model.md` §1): one palette row per
  workspace entry keyed by its editable `name`, secondary line = description
  (else the member names joined `" · "`), and exactly two actions (Open Project
  by Path and — locally only — Create New Project). There is no separate
  "Workspaces" section, no member picker and no New-Workspace flow: member
  editing lives ONLY in Workspace Settings (mounted half:
  `workspace_editor_test.exs`).

  Everything here runs against in-memory entry maps and `render_component/2`,
  so this module stays `async: true` and touches no registry, store or config
  dir.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias EvoDashWeb.ProjectComponents.Palette
  alias EvoDashWeb.ProjectsLive.Palette, as: Index
  alias EvoDashWeb.ProjectsLive.Workspace

  @workspace_prefix "vct:///workspaces/"

  describe "Palette.menu/1 — ONE flat row per workspace" do
    test "renders exactly one row per workspace, carrying its open event and point" do
      alpha = workspace("Alpha", members: [member("alpha-repo", "primary", "Alpha Repo")])
      beta = workspace("Beta")
      doc = palette([alpha, beta])

      assert length(Floki.find(doc, "[data-workbench-project-point]")) == 2

      for entry <- [alpha, beta] do
        el = row(doc, entry.point)
        assert attr(el, "phx-click") == "open_workspace"
        assert attr(el, "phx-value-point") == entry.point
        assert primary_line(el) == entry.name
      end
    end

    test "a repository PATH is never a row's identity" do
      path = "/home/user/work/alpha-repo"
      entry = workspace("Alpha", members: [member("alpha-repo", "primary", "Alpha Repo", path)])
      doc = palette([entry])
      el = row(doc, entry.point)

      assert primary_line(el) == "Alpha"
      assert secondary_line(el) == "Alpha Repo"
      refute Floki.raw_html(doc) =~ path
    end

    test "the secondary line is the description, else the member names joined" do
      described =
        workspace("Described",
          description: "Two repos, one scope.",
          members: [member("a", "primary", "Alpha Repo"), member("b", "member", "Beta Repo")]
        )

      assert secondary_line(row(palette([described]), described.point)) ==
               "Two repos, one scope."

      plain =
        workspace("Plain",
          description: "   ",
          members: [member("a", "primary", "Alpha Repo"), member("b", "member", "Beta Repo")]
        )

      assert secondary_line(row(palette([plain]), plain.point)) == "Alpha Repo · Beta Repo"

      bare = workspace("Bare")
      assert secondary_line(row(palette([bare]), bare.point)) == nil
    end

    test "the actions are exactly Open Project by Path and Create New Project" do
      doc = palette([workspace("Alpha")])

      assert Enum.map(action_buttons(doc), &attr(&1, "phx-value-mode")) == [
               "open_path",
               "new_project"
             ]

      assert Enum.map(action_buttons(doc), &attr(&1, "data-workbench-project-window")) == [
               "open",
               "create"
             ]

      assert text(doc) =~ "Open Project by Path"
      assert text(doc) =~ "Create New Project"
    end

    test "a remote render hides Create New Project — creating a directory is local-only" do
      doc = palette([workspace("Alpha")], remote: true)

      assert [open] = action_buttons(doc)
      assert attr(open, "phx-value-mode") == "open_path"
      refute text(doc) =~ "Create New Project"
    end

    test "no separate Workspaces section, member picker or New-Workspace flow" do
      doc = palette([workspace("Alpha", members: [member("a", "primary", "Alpha Repo")])])

      markup = Floki.raw_html(doc)
      refute markup =~ "New Workspace"
      refute markup =~ "new_workspace"
      refute markup =~ "toggle_workspace"
      assert Floki.find(doc, "[data-workspace-member]") == []
      assert Floki.find(doc, "[data-workspace-pick]") == []
    end

    test "the selection index marks its row and the footer carries the key hints" do
      entries = [workspace("Alpha"), workspace("Beta")]
      doc = palette(entries, selected: 1)

      # A HEEx boolean attribute renders as bare PRESENCE and is omitted when
      # false, so exactly ONE element in the whole palette carries the marker.
      assert [_only] = Floki.find(doc, "[data-selected]")
      assert Floki.attribute(row(doc, Enum.at(entries, 0).point), "data-selected") == []
      assert Floki.attribute(row(doc, Enum.at(entries, 1).point), "data-selected") != []
      assert [_footer] = Floki.find(doc, ".project-palette-footer")
    end

    test "a search with no match renders the empty line and no rows" do
      doc = palette([workspace("Alpha")], search: "zzz-no-such-project")

      assert Floki.find(doc, "[data-workbench-project-point]") == []
      assert text(doc) =~ "No matching workspaces"
    end

    # NOTE: the retired per-member writability/read-only notion is refuted where
    # member rows actually render — the Workspace Settings roster
    # (`workspace_editor_test.exs`, "the member roster renders no per-member
    # writability or starting-commit control") — not against the palette, which
    # never rendered member flags at all (an absence there proved nothing).
  end

  describe "Palette index math" do
    test "item_count counts every row plus both actions (one for a remote node)" do
      entries = [workspace("Alpha"), workspace("Beta")]

      assert Index.item_count(entries, "", false) == 4
      assert Index.item_count(entries, "", true) == 3
      assert Index.item_count(entries, "alpha", false) == 3
      assert Index.item_count(entries, "zzz-no-such-project", false) == 2
      assert Index.item_count([], "", false) == 2
      assert Index.item_count([], "", true) == 1
    end

    test "next_index/prev_index reach every row and both actions, clamped at both ends" do
      assert Index.next_index(0, 4) == 1
      assert Index.next_index(2, 4) == 3
      assert Index.next_index(3, 4) == 3
      assert Index.prev_index(3) == 2
      assert Index.prev_index(0) == 0
    end

    test "Enter on the last row index + 1 / + 2 switches palette_mode" do
      entries = [workspace("Alpha"), workspace("Beta")]
      base = Index.item_count(entries, "", false) - 2
      assert base == 2

      assert mode_after_enter(entries, base) == :open_path
      assert mode_after_enter(entries, base + 1) == :new_project
    end

    test "a remote context clamps at Open by Path, so the create index is unreachable" do
      entries = [workspace("Alpha"), workspace("Beta")]
      base = Index.item_count(entries, "", false) - 2

      assert Index.item_count(entries, "", true) == base + 1
      assert Index.next_index(base, Index.item_count(entries, "", true)) == base
    end

    test "mode_atom/1 maps the rendered mode strings and ignores anything else" do
      assert Index.mode_atom("open_path") == :open_path
      assert Index.mode_atom("new_project") == :new_project
      assert Index.mode_atom("menu") == :menu
      assert Index.mode_atom("nonsense") == :menu
    end
  end

  describe "Palette.filter_projects/2" do
    test "matches name, slug, point, description, member name and member path" do
      entry =
        workspace("Alpha Project",
          slug: "alpha-project",
          description: "Shared config repo",
          members: [member("alpha-repo", "primary", "Alpha Repo", "/repos/alpha-repo")]
        )

      for query <- [
            "alpha project",
            "ALPHA-PROJECT",
            "vct:///workspaces/alpha-project",
            "shared config",
            "alpha repo",
            "/REPOS/ALPHA-REPO"
          ] do
        assert Palette.filter_projects([entry], query) == [entry],
               "expected #{inspect(query)} to match"
      end

      assert Palette.filter_projects([entry], "no-such-thing") == []
    end

    test "a blank or nil search keeps the entries unchanged" do
      entries = [workspace("Alpha"), workspace("Beta")]

      assert Palette.filter_projects(entries, "") == entries
      assert Palette.filter_projects(entries, nil) == entries
      assert Palette.filter_projects(entries, "   ") == entries
      assert Palette.filter_projects(nil, "alpha") == []
    end
  end

  describe "Workspace.secondary_line/1 and display_name/2" do
    test "the description wins over the member names" do
      entry =
        workspace("Alpha",
          description: "Shared config",
          members: [member("a", "primary", "Alpha Repo", "/repos/a")]
        )

      assert Workspace.secondary_line(entry) == "Shared config"
    end

    test "member names are joined, unresolved refs excluded, nil for none" do
      entry =
        workspace("Alpha",
          members: [
            member("a", "primary", "Alpha Repo", "/repos/a"),
            %{id: "ghost", role: "member", name: "Ghost", path: nil, point: nil},
            member("b", "member", "Beta Repo", "/repos/b")
          ]
        )

      assert Workspace.secondary_line(entry) == "Alpha Repo · Beta Repo"
      assert Workspace.secondary_line(workspace("Bare")) == nil
      assert Workspace.secondary_line(nil) == nil
    end

    test "display_name prefers the entry name and falls back to the point's slug" do
      entry = workspace("Alpha Project")
      assert Workspace.display_name(entry, entry.point) == "Alpha Project"
      assert Workspace.display_name(nil, @workspace_prefix <> "alpha-project") == "alpha-project"
      assert Workspace.display_name(%{name: ""}, @workspace_prefix <> "beta-two") == "beta-two"
    end

    test "slug/1 is the point's last segment, verbatim and total" do
      assert Workspace.slug(@workspace_prefix <> "alpha-two") == "alpha-two"

      # No sanitizing: the raw segment is reported so a caller can refuse it.
      assert Workspace.slug(@workspace_prefix <> "Alpha Two!") == "Alpha Two!"
      assert Workspace.slug(%{point: @workspace_prefix <> "entry-slug"}) == "entry-slug"

      # nil / non-binary / blank answers nil (never an empty string).
      assert Workspace.slug(@workspace_prefix) == nil
      assert Workspace.slug(nil) == nil
      assert Workspace.slug(:point) == nil
    end

    test "valid_slug?/1 accepts ONE canonical VCT segment" do
      assert Workspace.valid_slug?("genesis-web")
      assert Workspace.valid_slug?("a1")
      assert Workspace.valid_slug?("Alpha-Two")
    end

    test "valid_slug?/1 refuses blanks, separators, dots and whitespace" do
      for slug <- ["", "  ", " / ", "a/b", "a\\b", ".", "..", "a b", "a\tb", <<0>>] do
        refute Workspace.valid_slug?(slug), "expected #{inspect(slug)} to be refused"
      end

      refute Workspace.valid_slug?(nil)
      refute Workspace.valid_slug?(:slug)
    end
  end

  describe "Workspace.primary_member/1 and primary_path/1" do
    test "prefers the member whose role is primary, even when it is not first" do
      primary = member("b", "primary", "Beta Repo", "/repos/b")

      entry =
        workspace("Alpha", members: [member("a", "member", "Alpha Repo", "/repos/a"), primary])

      assert Workspace.primary_member(entry) == primary
      assert Workspace.primary_path(entry) == "/repos/b"
    end

    test "falls back to the first member and answers nil without members" do
      first = member("a", "member", "Alpha Repo", "/repos/a")
      entry = workspace("Alpha", members: [first, member("b", "member", "Beta Repo", "/repos/b")])

      assert Workspace.primary_member(entry) == first
      assert Workspace.primary_path(entry) == "/repos/a"
      assert Workspace.primary_member(workspace("Bare")) == nil
      assert Workspace.primary_path(nil) == nil
    end
  end

  describe "Workspace.resolved_members/1, launch gating and missing refs" do
    test "resolved_members keeps only members with a real OS path" do
      entry =
        workspace("Alpha",
          members: [
            member("a", "primary", "Alpha Repo", "/repos/a"),
            %{id: "ghost", role: "member", name: nil, path: "", point: "vct:///projects/ghost"}
          ]
        )

      assert Enum.map(Workspace.resolved_members(entry), & &1.id) == ["a"]
    end

    test "launch is blocked only for a workspace entry with no resolved member" do
      blocked = workspace("Alpha", members: [%{id: "ghost", role: "primary", path: nil}])

      assert Workspace.launch_blocked?(blocked)

      assert Workspace.launch_error_message(:no_resolved_members) ==
               "This workspace has no repository yet. Add one in Workspace Settings before starting a task."

      assert Workspace.launch_blocked?(nil) == false
      assert Workspace.launch_blocked?(%{point: "vct:///projects/alpha"}) == false

      assert Workspace.launch_blocked?(
               workspace("Alpha", members: [member("a", "primary", "A", "/repos/a")])
             ) == false

      assert Workspace.launch_blocked?(workspace("Bare")) == true
    end

    test "missing_refs merges missing and nested refs, deduped and blank-free" do
      entry =
        workspace("Alpha",
          missing: ["vct:///projects/ghost", "/repos/gone", "  "],
          nested: ["vct:///workspaces/outer", "vct:///projects/ghost"]
        )

      assert Workspace.missing_refs(entry) == [
               "vct:///projects/ghost",
               "/repos/gone",
               "vct:///workspaces/outer"
             ]

      assert Workspace.missing_refs(nil) == []
    end

    test "ordered_member_ids keeps stored order and drops blanks" do
      entry =
        workspace("Alpha",
          members: [member("a", "primary", "A"), %{id: nil}, member("b", "member", "B")]
        )

      assert Workspace.ordered_member_ids(entry) == ["a", "b"]
      assert Workspace.ordered_member_ids(nil) == []
    end
  end

  describe "Workspace.move/3" do
    test "moves one step in each direction" do
      assert Workspace.move(["a", "b", "c"], "b", "up") == ["b", "a", "c"]
      assert Workspace.move(["a", "b", "c"], "b", "down") == ["a", "c", "b"]
      assert Workspace.move(["a", "b", "c"], "c", "up") == ["a", "c", "b"]
    end

    test "clamps at both ends and ignores an unknown id or a non-list" do
      assert Workspace.move(["a", "b", "c"], "a", "up") == ["a", "b", "c"]
      assert Workspace.move(["a", "b", "c"], "c", "down") == ["a", "b", "c"]
      assert Workspace.move(["a", "b", "c"], "zzz", "up") == ["a", "b", "c"]
      assert Workspace.move(["a", "b", "c"], "a", "sideways") == ["a", "b", "c"]
      assert Workspace.move(nil, "a", "up") == nil
    end
  end

  describe "Workspace.member_ref/2" do
    test "an absolute path becomes a path ref" do
      assert Workspace.member_ref("/repos/alpha", node()) == {:ok, %{"path" => "/repos/alpha"}}

      assert Workspace.member_ref("  /repos/alpha  ", node()) ==
               {:ok, %{"path" => "/repos/alpha"}}
    end

    test "a project point becomes a point ref" do
      assert Workspace.member_ref("vct:///projects/alpha", node()) ==
               {:ok, %{"point" => "vct:///projects/alpha"}}
    end

    test "ANY workspace point is refused — workspaces never nest" do
      assert Workspace.member_ref("vct:///workspaces/outer", node()) ==
               {:error, :member_is_workspace}

      assert Workspace.error_message({:member_is_workspace, "vct:///workspaces/outer"}) ==
               "A workspace cannot contain another workspace: vct:///workspaces/outer"
    end

    test "a blank, relative or non-binary value is an invalid member" do
      for value <- ["", "   ", "repos/alpha", "./alpha", nil, 42, :path] do
        assert Workspace.member_ref(value, node()) == {:error, :invalid_member},
               "expected #{inspect(value)} to be rejected"
      end

      assert Workspace.error_message({:invalid_member, "repos/alpha"}) ==
               "Invalid repository: repos/alpha"
    end

    test "a member ref is classified as a path ref or a point ref, never a writable one" do
      # The REAL classifications: an absolute OS path answers a `"path"` ref and
      # a project point answers a `"point"` ref — one target key each, and
      # neither carries the retired per-member writability/starting-commit
      # notion.
      assert {:ok, path_ref} = Workspace.member_ref("/repos/alpha", node())
      assert path_ref == %{"path" => "/repos/alpha"}
      assert Map.keys(path_ref) == ["path"]

      assert {:ok, point_ref} = Workspace.member_ref("vct:///projects/alpha", node())
      assert point_ref == %{"point" => "vct:///projects/alpha"}
      assert Map.keys(point_ref) == ["point"]

      for ref <- [path_ref, point_ref], field <- ["writable", "read_only", "base_sha"] do
        refute Map.has_key?(ref, field), "expected #{inspect(ref)} to carry no #{field}"
      end
    end
  end

  describe "Workspace.error_message/1" do
    test "maps every documented core refusal to its own flash line" do
      assert Workspace.error_message(:not_found) == "This workspace no longer exists."

      assert Workspace.error_message(:last_member) ==
               "A workspace needs at least one repository."

      assert Workspace.error_message(:member_exists) ==
               "That repository is already part of this workspace."

      assert Workspace.error_message(:member_not_found) ==
               "That repository is not part of this workspace."
    end

    test "the slug and store refusals each have their own line" do
      assert Workspace.error_message(:invalid_slug) ==
               "Enter a slug of one path segment: no `/` or `\\`, no spaces, not just dots."

      assert Workspace.error_message(:slug_taken) == "That slug is already in use."
      assert Workspace.error_message(:reserved_point) == "That VCT point is reserved."

      assert Workspace.error_message(:store_unavailable) ==
               "The workspace store is unavailable. Please try again."
    end

    test "a bare invalid-member atom is not a vanished workspace" do
      assert Workspace.error_message(:invalid_member) == "Invalid repository."

      refute Workspace.error_message(:invalid_member) == "This workspace no longer exists."
    end

    test "a bare nested-workspace atom says a workspace cannot contain another workspace" do
      assert Workspace.error_message(:member_is_workspace) ==
               "A workspace cannot contain another workspace."
    end

    test "a missing repository folder gets its own line" do
      assert Workspace.error_message(:repository_not_found) ==
               "That repository folder does not exist."
    end

    test "no member error copy names a project" do
      # Only the COPY is asserted: the tuple arms echo the rejected ref, which
      # may itself be a project point. A project is one member repository, so
      # the container-level refusal copy never uses that noun.
      for reason <- [:not_found, :invalid_member, :member_is_workspace, :repository_not_found] do
        refute Workspace.error_message(reason) =~ "project"
      end

      refute Workspace.error_message({:invalid_member, "repos/alpha"}) =~ "project"
    end

    test "a nested-workspace and an invalid-member pair render their ref" do
      assert Workspace.error_message({:member_is_workspace, %{"point" => "vct:///workspaces/x"}}) ==
               "A workspace cannot contain another workspace: vct:///workspaces/x"

      assert Workspace.error_message({:invalid_member, %{"path" => "relative/one"}}) ==
               "Invalid repository: relative/one"
    end
  end

  # The entry readers are TOTAL over the two key shapes: the core's entry has
  # atom keys, a JSON-restored one is string-keyed, and `%EvoGit.VCT.Link{}`
  # structs carry atom keys only.
  describe "Workspace readers over string-keyed maps and VCT.Link structs" do
    test "entry/2 finds a string-keyed entry by point" do
      entry = %{
        "slug" => "stringly",
        "name" => "Stringly",
        "description" => "From JSON.",
        "point" => @workspace_prefix <> "stringly",
        "path" => nil,
        "members" => [
          %{
            "id" => "core",
            "role" => "primary",
            "name" => "Core Repo",
            "path" => "/repos/core",
            "point" => "vct:///projects/core"
          }
        ],
        "missing" => [%{"path" => "/repos/gone"}],
        "nested" => []
      }

      assert Workspace.entry([entry], @workspace_prefix <> "stringly") == entry
      assert Workspace.entry([entry], @workspace_prefix <> "other") == nil
    end

    test "members/1, member_path/1, member_label/1, member_role/1 and primary_path/1 are tolerant" do
      entry = %{
        "members" => [
          %{"id" => "core", "role" => "member", "name" => nil, "path" => "/repos/core"},
          %{"id" => "docs", "role" => "primary", "name" => "Docs Repo", "path" => "/repos/docs"}
        ]
      }

      assert [core, docs] = Workspace.members(entry)
      assert Workspace.member_path(core) == "/repos/core"
      assert Workspace.member_label(core) == "core"
      assert Workspace.member_role(core) == "member"
      assert Workspace.member_label(docs) == "Docs Repo"
      assert Workspace.member_role(docs) == "primary"
      assert Workspace.primary_path(entry) == "/repos/docs"
    end

    test "resolved_members/1, secondary_line/1 and missing_refs/1 read string keys" do
      entry = %{
        "description" => nil,
        "members" => [
          %{"id" => "core", "role" => "primary", "name" => "Core Repo", "path" => "/repos/core"},
          %{"id" => "gone", "role" => "member", "name" => nil, "path" => nil}
        ],
        "missing" => [%{"path" => "/repos/gone"}],
        "nested" => [%{"point" => "vct:///workspaces/outer"}]
      }

      assert Enum.map(Workspace.resolved_members(entry), &Workspace.member_id/1) == ["core"]
      assert Workspace.secondary_line(entry) == "Core Repo"

      assert Workspace.missing_refs(entry) == ["/repos/gone", "vct:///workspaces/outer"]

      # A description always wins; a bare entry is nil.
      assert Workspace.secondary_line(Map.put(entry, "description", "From JSON.")) ==
               "From JSON."

      assert Workspace.secondary_line(%{"description" => nil, "members" => []}) == nil
    end

    test "the readers accept a VCT.Link workspace struct" do
      link = %EvoGit.VCT.Link{
        point: @workspace_prefix <> "structly",
        name: "Structly",
        kind: "workspace",
        description: nil,
        members: [
          %{
            "id" => "core",
            "role" => "primary",
            "name" => nil,
            "path" => "/repos/core",
            "point" => "vct:///projects/core"
          }
        ]
      }

      assert [member] = Workspace.members(link)
      assert Workspace.member_path(member) == "/repos/core"
      assert Workspace.member_label(member) == "core"
      assert Workspace.member_role(member) == "primary"
      assert Workspace.primary_path(link) == "/repos/core"
      assert Workspace.secondary_line(link) == "core"
      assert Workspace.display_name(link, link.point) == "Structly"
      assert Workspace.entry([link], link.point) == link
      refute Workspace.launch_blocked?(link)
    end

    test "launch_blocked?/1 reads a string-keyed entry and a VCT.Link workspace" do
      resolved = %{
        "slug" => "resolved",
        "point" => @workspace_prefix <> "resolved",
        "members" => [
          %{"id" => "core", "role" => "primary", "path" => "/repos/core"}
        ]
      }

      unresolved = %{
        "slug" => "unresolved",
        "point" => @workspace_prefix <> "unresolved",
        "members" => [%{"id" => "gone", "role" => "primary", "path" => nil}]
      }

      refute Workspace.launch_blocked?(resolved)
      assert Workspace.launch_blocked?(unresolved)

      # A git-kind VCT link carries a `members` key too (defaulted to `[]`) and
      # is NEVER a blocked workspace; a workspace-kind one is gated by members.
      git_link = %EvoGit.VCT.Link{point: "vct:///projects/alpha", path: "/repos/alpha"}
      assert Workspace.launch_blocked?(git_link) == false

      workspace_link = %EvoGit.VCT.Link{
        point: @workspace_prefix <> "struct",
        kind: "workspace",
        members: []
      }

      assert Workspace.launch_blocked?(workspace_link)

      assert Workspace.launch_error_message(:no_resolved_members) ==
               "This workspace has no repository yet. Add one in Workspace Settings before starting a task."
    end
  end

  ## Fixtures and selectors

  defp unique, do: System.unique_integer([:positive])

  defp workspace(name, attrs \\ []) do
    slug = Keyword.get(attrs, :slug) || slugify(name) <> "-#{unique()}"

    Map.merge(
      %{
        slug: slug,
        name: name,
        description: nil,
        point: @workspace_prefix <> slug,
        path: nil,
        members: [],
        missing: [],
        nested: []
      },
      Map.new(attrs)
    )
  end

  defp member(id, role, name, path \\ nil) do
    %{id: id, role: role, name: name, path: path, point: "vct:///projects/#{id}"}
  end

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  # Rendered ONCE and PARSED here: `render_component/2` answers an HTML binary
  # and `Floki.find/2` needs a parsed document (a binary always finds nothing).
  defp palette(entries, opts \\ []) do
    render_component(
      &Palette.menu/1,
      projects: entries,
      palette_search: Keyword.get(opts, :search, ""),
      palette_selected_index: Keyword.get(opts, :selected, 0),
      remote: Keyword.get(opts, :remote, false)
    )
    |> Floki.parse_document!()
  end

  # The document's visible text, for the copy assertions (a `=~` against the
  # parsed document would never match — it is a list of nodes, not markup).
  defp text(doc), do: doc |> Floki.text() |> String.trim()

  defp socket(entries, index) do
    %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: nil,
        projects: entries,
        palette_search: "",
        palette_selected_index: index,
        palette_mode: :menu,
        current_node_id: nil,
        current_node: node()
      }
    }
  end

  defp mode_after_enter(entries, index) do
    entries
    |> socket(index)
    |> Index.handle_key("Enter", :menu)
    |> then(& &1.assigns.palette_mode)
  end

  defp row(doc, point) do
    case Floki.find(doc, ~s{[data-workbench-project-point="#{point}"]}) do
      [row] -> row
      other -> flunk("expected exactly one row for #{point}, got #{length(other)}")
    end
  end

  defp action_buttons(doc), do: Floki.find(doc, "[data-workbench-project-window]")

  defp attr(el, name), do: el |> Floki.attribute(name) |> List.first()

  defp primary_line(el) do
    el |> Floki.find("div.text-sm.font-medium") |> Floki.text() |> String.trim()
  end

  defp secondary_line(el) do
    case Floki.find(el, "div.text-xs") do
      [] -> nil
      [line | _] -> line |> Floki.text() |> String.trim()
    end
  end
end
