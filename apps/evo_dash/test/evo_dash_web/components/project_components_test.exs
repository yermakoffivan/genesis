defmodule EvoDashWeb.ProjectComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias EvoDashWeb.ProjectComponents
  alias EvoDashWeb.ProjectComponents.Workspace
  alias EvoDashWeb.ProjectsLive.Palette
  # The member-value classifier lives on the ProjectsLive helper (the component
  # module only re-exports the display readers).
  alias EvoDashWeb.ProjectsLive.Workspace, as: LiveWorkspace

  # Component-level tests for the project surface under the WORKSPACE-AS-PROJECT
  # model (`docs/workspace-model.md` §1/§2/§6): a project IS a workspace, so the
  # palette lists ONE row per workspace keyed by its editable display name, and
  # the project-settings surface is the editable name/description plus the
  # ORDERED member repository editor.
  #
  # What is deliberately gone: the retired foreign-repo editor (no
  # `foreign_repos`, no `build_foreign_repo`/`add_foreign_repo` events, no
  # writable checkbox, no base-sha input, no `%EvoGit.Core.ForeignRepo{}`), the
  # separate repo-link project list and the separate "Workspaces" section.
  #
  # Background kept from the earlier wiring: LiveView's keydown handler fires
  # ONLY when the event target (the focused element) itself carries
  # `phx-keydown` — it does NOT walk ancestors — so the binding must live on the
  # search input, not the overlay div. Click-outside is guaranteed by
  # `phx-click-away` on the overlay (the fixed backdrop alone is unreliable: it
  # paints below the sidebar and was trapped in the topbar's `backdrop-filter`
  # containing block).

  describe "project_omnibox/1 rendering" do
    test "trigger renders the active project name and never a path" do
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          active_project: %{name: "my-project", path: "/home/user/my-project"}
        )

      assert trigger_label(html) == "my-project"
      # A project's identity is its NAME: the trigger's secondary line carries
      # the description/member prose, never a raw repository path.
      assert trigger_secondary(html) == nil
      refute html =~ "/home/user/my-project"
    end

    test "trigger renders the placeholder when no project is active" do
      html = render_component(&ProjectComponents.project_omnibox/1, active_project: nil)

      assert html =~ "Open a project..."
    end

    test "trigger keeps the enlarged typography classes" do
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          active_project: %{name: "p", path: nil}
        )

      assert trigger_class(html) =~ "px-4"
      assert trigger_class(html) =~ "py-2"
      assert [_] = Floki.find(parse(html), ".project-palette-name.text-base.font-bold.truncate")
    end

    test "palette search input carries the palette_keydown binding" do
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu
        )

      assert attribute(html, "input#palette-search-input", "phx-keydown") == [
               "palette_keydown"
             ]

      # Keydown and search-filter change coexist on the same input.
      assert attribute(html, "input#palette-search-input", "phx-change") == ["palette_search"]
    end

    test "palette overlay carries phx-click-away with the close event" do
      html = render_component(&ProjectComponents.project_omnibox/1, palette_open: true)

      assert attribute(html, ".project-palette-overlay", "phx-click-away") == [
               "close_project_palette"
             ]

      # The backdrop uses the same close event name.
      assert attribute(html, ".project-palette-backdrop", "phx-click") == [
               "close_project_palette"
             ]
    end

    test "only the #project-omnibox wrapper owns a removal binding" do
      # `projects_live.ex` gates the WHOLE component behind `:if`, so a patch
      # discards the wrapper and nothing inside it: a `phx-remove` on the
      # backdrop or the overlay could never run, and carrying one there
      # misstates which node LiveView animates out.
      html = render_component(&ProjectComponents.project_omnibox/1, palette_open: true)

      assert attribute(html, ".project-palette-backdrop", "phx-remove") == []
      assert attribute(html, "#project-palette", "phx-remove") == []
      assert [_js] = attribute(html, "#project-omnibox", "phx-remove")
    end
  end

  # Directory picker browse buttons (Tauri desktop only).
  #
  # Regression guard: these buttons used to carry BOTH `phx-click="pick_directory"`
  # and `phx-hook="DirectoryPicker"`. The hook owns the click (opens the native
  # dialog and fills the input directly) but the leftover phx-click also fired a
  # "pick_directory" event to the server, which had no handle_event/3 clause —
  # crashing the LiveView in the desktop app. The buttons must keep the hook and
  # have NO phx-click binding.
  describe "directory picker browse buttons" do
    test "every browse button keeps the hook but has no phx-click binding" do
      browse_buttons = [
        {[palette_open: true, palette_mode: :open_path, tauri_detected: true],
         "#project-path-browse-button"},
        {[palette_open: true, palette_mode: :new_project, tauri_detected: true],
         "#new-project-location-browse-button"}
      ]

      for {opts, selector} <- browse_buttons do
        html = render_component(&ProjectComponents.project_omnibox/1, opts)
        assert attribute(html, selector, "phx-hook") == ["DirectoryPicker"]
        assert attribute(html, selector, "phx-click") == []
      end
    end
  end

  # Browse buttons are gated on `tauri_detected and !remote`: the native
  # directory picker runs on the LOCAL dashboard machine (a wx dialog on the
  # local display), so the buttons must not render while viewing a remote node
  # even when the dashboard itself runs inside the Tauri desktop shell. The
  # manual path inputs stay rendered in both contexts.
  describe "browse buttons in remote contexts" do
    test "every browse button is gated on tauri_detected and !remote" do
      cases = [
        {"#project-path-browse-button", "#project-path-input",
         fn remote ->
           render_component(&ProjectComponents.project_omnibox/1,
             palette_open: true,
             palette_mode: :open_path,
             tauri_detected: true,
             remote: remote
           )
         end},
        {"#new-project-location-browse-button", "#new-project-path-input",
         fn remote ->
           render_component(&ProjectComponents.project_omnibox/1,
             palette_open: true,
             palette_mode: :new_project,
             tauri_detected: true,
             remote: remote
           )
         end}
      ]

      for {browse, input, render} <- cases do
        remote_html = render.(true)
        assert Floki.find(parse(remote_html), browse) == []
        assert attribute(remote_html, input, "placeholder") == ["Project path"]

        local_html = render.(false)
        assert attribute(local_html, browse, "phx-hook") == ["DirectoryPicker"]
        assert attribute(local_html, input, "placeholder") == ["Project path"]
      end
    end
  end

  # New-project path input autocomplete wiring: the input carries the
  # PathAutocomplete hook, the `new_project_path_input` change event
  # (debounced 150ms), and a datalist fed by `@path_suggestions`.
  describe "new project path input autocomplete" do
    test "input carries hook/list/change/debounce attributes and a datalist" do
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :new_project,
          path_suggestions: ["/tmp/alpha", "/tmp/beta"]
        )

      assert attribute(html, "#new-project-path-input", "phx-hook") == ["PathAutocomplete"]

      assert attribute(html, "#new-project-path-input", "list") == [
               "new-project-path-suggestions"
             ]

      assert attribute(html, "#new-project-path-input", "phx-change") == [
               "new_project_path_input"
             ]

      assert attribute(html, "#new-project-path-input", "phx-debounce") == ["150"]

      # The single path input carries a neutral placeholder and label — the old
      # two-field form (Location + Project name) is gone.
      assert attribute(html, "#new-project-path-input", "placeholder") == ["Project path"]
      assert html =~ "Project path"
      refute html =~ "Project name"

      # The datalist renders one <option> per suggestion
      assert html =~ ~s(<datalist id="new-project-path-suggestions">)
      assert html =~ ~s(<option value="/tmp/alpha"></option>)
      assert html =~ ~s(<option value="/tmp/beta"></option>)
    end
  end

  # Placeholder neutrality: the palette path inputs (open-path and new-project)
  # use the neutral "Project path" placeholder — no example paths baked in.
  describe "neutral placeholders" do
    test "open-path and new-project inputs use the neutral Project path placeholder" do
      open_html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :open_path
        )

      assert attribute(open_html, "#project-path-input", "placeholder") == ["Project path"]
      refute open_html =~ "/home/user"
      refute open_html =~ "my-project"

      new_html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :new_project
        )

      assert attribute(new_html, "#new-project-path-input", "placeholder") == ["Project path"]
      refute new_html =~ "/home/user"
      refute new_html =~ "my-project"
    end
  end

  # Remote-context palette actions: "Create New Project" is a local dashboard
  # concern (it creates directories on the local filesystem), so it is hidden in
  # remote contexts while "Open Project by Path" stays available.
  describe "palette actions in remote contexts" do
    test "remote palette hides Create New Project but keeps Open by Path" do
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          remote: true
        )

      assert html =~ "Open Project by Path"
      refute html =~ "Create New Project"
    end

    test "local palette shows both actions" do
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu
        )

      assert html =~ "Open Project by Path"
      assert html =~ "Create New Project"
    end
  end

  # ONE project list: the palette renders ONE row per WORKSPACE (never a bare
  # repository-path row and never a separate "Workspaces" section), the row's
  # primary line is the workspace's editable display name and its secondary
  # line is the description, else the ordered member names.
  describe "palette lists ONE row per workspace" do
    test "renders one row per workspace keyed by its editable name" do
      alpha = workspace_entry(name: "Alpha Group", description: "Shared tooling")
      bravo = workspace_entry(name: "Bravo Group", description: "Docs and examples")

      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          projects: [alpha, bravo]
        )

      rows = Floki.find(parse(html), "button[phx-click=open_workspace]")
      assert length(rows) == 2

      # The row's identity is the workspace POINT (the task/session admission
      # value), also exposed to the workbench as `data-workbench-project-point`.
      assert Enum.map(rows, &Floki.attribute(&1, "phx-value-point")) == [
               [alpha.point],
               [bravo.point]
             ]

      assert Enum.map(rows, &Floki.attribute(&1, "data-workbench-project-point")) == [
               [alpha.point],
               [bravo.point]
             ]

      # Primary = display name; secondary = the description.
      assert Enum.map(rows, &row_lines/1) == [
               %{primary: "Alpha Group", secondary: "Shared tooling", title: "Shared tooling"},
               %{
                 primary: "Bravo Group",
                 secondary: "Docs and examples",
                 title: "Docs and examples"
               }
             ]
    end

    test "a row's secondary line falls back to the ordered member names" do
      entry =
        workspace_entry(
          description: nil,
          members: [
            member("core", "primary", "/home/user/core"),
            member("docs", "member", "/home/user/docs")
          ]
        )

      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          projects: [entry]
        )

      assert [row] = Floki.find(parse(html), "button[phx-click=open_workspace]")

      assert row_lines(row) == %{
               primary: entry.name,
               secondary: "core · docs",
               title: "core · docs"
             }
    end

    test "no bare repository-path row and no retired select_project action" do
      entry = workspace_entry()

      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          projects: [entry]
        )

      doc = parse(html)

      # A repository path is an implementation detail: it is never the row's
      # value, and the retired path-keyed row action does not exist.
      assert Floki.find(doc, "[phx-value-path]") == []
      assert Floki.find(doc, "button[phx-click=select_project]") == []

      points =
        doc
        |> Floki.find("button[phx-click=open_workspace]")
        |> Floki.attribute("phx-value-point")

      assert points == [entry.point]
      assert Enum.all?(points, &String.starts_with?(&1, "vct:///workspaces/"))
    end

    test "no separate Workspaces section and no New Workspace form" do
      entry = workspace_entry()

      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          projects: [entry]
        )

      # The palette's VCT points contain the lowercase `vct:///workspaces/`
      # fragment; the retired section heading and form copy use a capital W.
      refute html =~ "Workspaces"
      refute html =~ "New Workspace"
      refute html =~ "create_workspace"
      refute html =~ "toggle_workspace"

      assert Floki.find(parse(html), "form[phx-submit=create_workspace]") == []
    end

    test "the selected index marks exactly the addressed row" do
      alpha = workspace_entry()
      bravo = workspace_entry()

      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          projects: [alpha, bravo],
          palette_selected_index: 1
        )

      # Phoenix renders the boolean `data-selected` attribute only for the
      # addressed item (a `false` value emits no attribute at all).
      doc = parse(html)
      selected = doc |> Floki.find(".project-palette-item") |> Enum.filter(&selected?/1)

      assert length(selected) == 1
      assert Floki.attribute(hd(selected), "phx-value-point") == [bravo.point]
    end

    test "an empty search result renders no rows and says so" do
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          palette_search: "zzz-nothing",
          projects: [workspace_entry(), workspace_entry()]
        )

      assert html =~ "No matching projects"
      assert Floki.find(parse(html), "button[phx-click=open_workspace]") == []
      assert Floki.find(parse(html), "button[phx-click=forget_project]") == []
    end
  end

  # Each palette row carries a SIBLING Forget button (the workspace point is
  # the forget value, never a repository path) that is available on LOCAL and
  # REMOTE nodes alike.
  describe "palette project rows and Forget action" do
    test "renders one Forget button per workspace carrying its point" do
      alpha = workspace_entry(name: "Alpha Group")
      bravo = workspace_entry(name: "Bravo Group")

      html =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          projects: [alpha, bravo]
        )

      buttons = Floki.find(parse(html), "button[phx-click=forget_project]")
      assert length(buttons) == 2

      assert Enum.map(buttons, &Floki.attribute(&1, "phx-value-point")) == [
               [alpha.point],
               [bravo.point]
             ]

      assert Enum.map(buttons, &Floki.attribute(&1, "aria-label")) == [
               ["Forget Alpha Group"],
               ["Forget Bravo Group"]
             ]

      assert Enum.all?(buttons, fn button ->
               Floki.attribute(button, "title") == ["Forget project"] and
                 Floki.attribute(button, "phx-stop-propagation") != []
             end)
    end

    test "the Forget action renders on local and remote nodes alike" do
      alpha = workspace_entry()
      bravo = workspace_entry()

      for remote <- [false, true] do
        html =
          render_component(&ProjectComponents.project_omnibox/1,
            palette_open: true,
            palette_mode: :menu,
            remote: remote,
            projects: [alpha, bravo]
          )

        buttons = Floki.find(parse(html), "button[phx-click=forget_project]")
        assert length(buttons) == 2

        assert Enum.map(buttons, &Floki.attribute(&1, "phx-value-point")) == [
                 [alpha.point],
                 [bravo.point]
               ]
      end
    end

    test "trigger shows the active workspace's description, never its path" do
      entry = workspace_entry(name: "Alpha Group", description: "Shared tooling repo.")
      html = render_component(&ProjectComponents.project_omnibox/1, active_project: entry)

      assert trigger_label(html) == "Alpha Group"
      assert trigger_secondary(html) == "Shared tooling repo."
      refute html =~ entry.path
      refute html =~ entry.point
    end

    test "trigger falls back to the ordered member names when there is no description" do
      entry =
        workspace_entry(
          name: "Alpha Group",
          path: nil,
          members: [
            member("core", "primary", "/home/user/core"),
            member("docs", "member", "/home/user/docs")
          ]
        )

      html = render_component(&ProjectComponents.project_omnibox/1, active_project: entry)

      assert trigger_label(html) == "Alpha Group"
      # The SAME secondary identity a palette row carries: ordered member names.
      assert trigger_secondary(html) == "core · docs"
      refute html =~ entry.point
      refute html =~ "/home/user/core"
      refute html =~ "/home/user/docs"
    end

    test "trigger looks the entry up in projects by point and renders its description" do
      entry =
        workspace_entry(
          name: "Alpha Group",
          description: "Resolved from the loaded roster."
        )

      # The trigger holds a STALE/partial selection: no description and no
      # members of its own, but the same point the loaded entry carries.
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          active_project: %{name: "Alpha Group", point: entry.point},
          projects: [entry]
        )

      assert trigger_label(html) == "Alpha Group"
      assert trigger_secondary(html) == "Resolved from the loaded roster."
    end

    test "trigger renders no secondary line when the entry has neither description nor members" do
      html =
        render_component(&ProjectComponents.project_omnibox/1,
          active_project: %{
            name: "Bare Group",
            point: "vct:///workspaces/bare-group",
            description: nil,
            members: []
          }
        )

      assert trigger_label(html) == "Bare Group"
      assert trigger_secondary(html) == nil
      refute html =~ "vct:///workspaces/bare-group"
    end
  end

  # The component's rendered order and `ProjectsLive.Palette`'s index
  # arithmetic must agree: rows first, then Open by Path (+0) and, locally,
  # Create New Project (+1). A mismatch would make Enter/arrow keys open the
  # wrong item.
  describe "palette index arithmetic matches the rendered rows" do
    test "item_count/3 equals the rendered rows plus the rendered actions" do
      projects = [workspace_entry(), workspace_entry()]

      local =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          projects: projects
        )

      remote =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          remote: true,
          projects: projects
        )

      assert length(Floki.find(parse(local), ".project-palette-item")) == 4
      assert length(Floki.find(parse(remote), ".project-palette-item")) == 3

      assert Palette.item_count(projects, "", false) == 4
      assert Palette.item_count(projects, "", true) == 3
      assert Palette.item_count(projects, "zzz-nothing", false) == 2
    end

    test "arrow indices stay inside the rendered items" do
      count = Palette.item_count([workspace_entry()], "", false)

      assert count == 3
      assert Palette.next_index(0, count) == 1
      assert Palette.next_index(2, count) == 2
      assert Palette.next_index(99, count) == 2
      assert Palette.prev_index(0) == 0
      assert Palette.prev_index(2) == 1
    end
  end

  # The palette's one search implementation matches the workspace display name,
  # the immutable slug, the point, the description and every member's name/path
  # — never only a repository path — and is total over odd input.
  describe "filter_projects/2" do
    test "matches the name, slug, point, description and member name/path case-insensitively" do
      alpha =
        entry_with(
          slug: "alpha",
          name: "Alpha Project",
          description: "Shared tooling",
          point: "vct:///workspaces/alpha",
          members: [member("core", "primary", "/home/user/core")]
        )

      bravo =
        entry_with(
          slug: "bravo",
          name: "Bravo Project",
          description: nil,
          point: "vct:///workspaces/bravo",
          members: [member("docs", "primary", "/home/user/docs")]
        )

      projects = [alpha, bravo]

      assert [%{slug: "alpha"}] = ProjectComponents.filter_projects(projects, "alpha project")
      assert [%{slug: "alpha"}] = ProjectComponents.filter_projects(projects, "ALPHA")
      assert [%{slug: "alpha"}] = ProjectComponents.filter_projects(projects, "shared tooling")

      assert [%{slug: "alpha"}] =
               ProjectComponents.filter_projects(projects, "VCT:///WORKSPACES/ALPHA")

      assert [%{slug: "alpha"}] = ProjectComponents.filter_projects(projects, "CORE")
      assert [%{slug: "alpha"}] = ProjectComponents.filter_projects(projects, "/HOME/USER/CORE")
      assert [%{slug: "bravo"}] = ProjectComponents.filter_projects(projects, "docs")
    end

    test "blank, whitespace-only and nil queries return the full list unchanged" do
      projects = [
        entry_with(slug: "alpha", name: "Alpha"),
        entry_with(slug: "bravo", name: "Bravo")
      ]

      assert ProjectComponents.filter_projects(projects, "") == projects
      assert ProjectComponents.filter_projects(projects, "   ") == projects
      assert ProjectComponents.filter_projects(projects, " \t\n ") == projects
      assert ProjectComponents.filter_projects(projects, nil) == projects
    end

    test "a non-binary query is stringified before matching" do
      projects = [entry_with(slug: "build-42", name: "build")]

      assert ProjectComponents.filter_projects(projects, 42) == projects

      assert ProjectComponents.filter_projects([entry_with(slug: "alpha", name: "alpha")], 42) ==
               []
    end

    test "entries missing optional fields still match by name and never crash" do
      projects = [
        %{name: "plain"},
        %{point: "vct:///workspaces/legacy"},
        %{}
      ]

      assert [%{name: "plain"}] = ProjectComponents.filter_projects(projects, "plain")

      assert [%{point: "vct:///workspaces/legacy"}] =
               ProjectComponents.filter_projects(projects, "legacy")

      assert ProjectComponents.filter_projects(projects, "missing") == []
    end

    test "non-list input degrades to an empty list" do
      assert ProjectComponents.filter_projects(nil, "") == []
      assert ProjectComponents.filter_projects(nil, "alpha") == []
    end
  end

  # ONE disclosure vocabulary across the task form and the project settings
  # panel: a leading right-chevron that rotates open. The panel only renders
  # while open, so it keeps the rotated chevron and never carries a second
  # (cog/up-chevron) icon in front of its label.
  describe "project_settings_panel/1 disclosure" do
    test "an open panel leads with the shared right-chevron, not a cog or an up-chevron" do
      html =
        render_component(&ProjectComponents.project_settings_panel/1,
          active_project: "vct:///workspaces/project",
          show: true
        )

      doc = parse(html)
      assert [header] = Floki.find(doc, "[phx-click=toggle_project_settings]")

      # The disclosure icon is the FIRST element of the header row, ahead of
      # the label.
      assert [first_element | _] = header |> Floki.children() |> Enum.reject(&is_binary/1)
      first_classes = classes(first_element)
      assert "hero-chevron-right" in first_classes
      assert "size-4" in first_classes
      assert "shrink-0" in first_classes

      # The icons this row used to carry must never come back.
      assert Floki.find(doc, "span.hero-cog-6-tooth") == []
      assert Floki.find(doc, "span.hero-chevron-up") == []

      # The row still names the panel it opens.
      assert header |> Floki.text() =~ "Project Settings"
    end

    test "a closed panel renders nothing" do
      html =
        render_component(&ProjectComponents.project_settings_panel/1,
          active_project: "vct:///workspaces/project",
          show: false
        )

      assert String.trim(html) == ""
    end
  end

  # The project-settings identity rows: the VCT LINK POINT (registry-owned,
  # `vct:///workspaces/<slug>` under the workspace model) and the
  # core-resolved PHYSICAL PATH. Link vocabulary only — the retired "mount"
  # word never appears — and both rows degrade to rendering nothing.
  describe "project_settings_tab/1 VCT link identity" do
    test "renders the link point and the physical path as compact read-only rows" do
      html =
        render_component(&ProjectComponents.project_settings_tab/1,
          active_project: "vct:///workspaces/project",
          point: "vct:///workspaces/project",
          physical_path: "/home/user/.local/share/genesis/vct/workspaces/project"
        )

      doc = parse(html)
      assert [_] = Floki.find(doc, "#project-link-identity")

      assert [point_row] = Floki.find(doc, "#project-link-identity [data-project-link-point]")
      assert Floki.text(point_row) =~ "vct:///workspaces/project"

      assert attribute(html, "[data-project-link-point]", "title") == [
               "vct:///workspaces/project"
             ]

      assert [path_row] = Floki.find(doc, "[data-project-physical-path]")

      assert Floki.text(path_row) =~ "/home/user/.local/share/genesis/vct/workspaces/project"

      assert attribute(html, "[data-project-physical-path]", "title") == [
               "/home/user/.local/share/genesis/vct/workspaces/project"
             ]

      text = Floki.text(doc)
      assert text =~ "Link point"
      assert text =~ "Physical path"
      refute String.downcase(text) =~ "mount"
    end

    test "renders nothing at all without a point (no placeholder, no stray label)" do
      html =
        render_component(&ProjectComponents.project_settings_tab/1,
          active_project: "vct:///workspaces/project"
        )

      doc = parse(html)
      assert Floki.find(doc, "#project-link-identity") == []
      assert Floki.find(doc, "[data-project-link-point]") == []
      assert Floki.find(doc, "[data-project-physical-path]") == []
      refute Floki.text(doc) =~ "Link point"
      refute Floki.text(doc) =~ "Physical path"
    end

    test "a failed/unavailable physical-path read omits only the physical-path row" do
      html =
        render_component(&ProjectComponents.project_settings_tab/1,
          active_project: "vct:///workspaces/project",
          point: "vct:///workspaces/project",
          physical_path: nil
        )

      doc = parse(html)
      assert [_] = Floki.find(doc, "[data-project-link-point]")
      assert Floki.find(doc, "[data-project-physical-path]") == []
      refute Floki.text(doc) =~ "Physical path"
    end
  end

  # The editable half of the project surface: the workspace's display NAME and
  # DESCRIPTION. Saving them changes only those — the point (and therefore the
  # slug, the storage keys and the draft scope) is permanent.
  describe "workspace details editor" do
    test "renders the editable name and description seeded from the workspace" do
      entry = workspace_entry(name: "Alpha Group", description: "Shared tooling")
      html = render_settings(entry)

      assert attribute(html, "#workspace-details-form", "phx-change") == [
               "workspace_details_input"
             ]

      assert attribute(html, "#workspace-details-form", "phx-submit") == [
               "save_workspace_details"
             ]

      assert attribute(html, "#workspace-name-input", "name") == ["name"]
      assert attribute(html, "#workspace-name-input", "value") == ["Alpha Group"]
      refute disabled?(single(parse(html), "#workspace-name-input"))

      assert attribute(html, "#workspace-description-input", "name") == ["description"]
      assert textarea_text(html, "#workspace-description-input") == "Shared tooling"
    end

    test "draft name/description override the seeded values without moving the point" do
      entry = workspace_entry(name: "Original", description: "Old description")

      html =
        render_settings(entry,
          workspace_name_input: "Renamed Group",
          workspace_description_input: "New description"
        )

      assert attribute(html, "#workspace-name-input", "value") == ["Renamed Group"]
      assert textarea_text(html, "#workspace-description-input") == "New description"

      # The point is read from the loaded workspace entry, never from the
      # editable fields.
      assert attribute(html, "[data-workspace-point]", "data-workspace-point") == [entry.point]
      assert Floki.text(parse(html)) =~ entry.point
      refute html =~ "vct:///workspaces/Renamed"
    end

    test "the point row states that the point and its slug are permanent" do
      entry = workspace_entry()
      html = render_settings(entry)

      assert attribute(html, "[data-workspace-point]", "data-workspace-point") == [entry.point]

      text = Floki.text(parse(html))
      assert text =~ "VCT point"
      assert text =~ "This point (and its slug) is permanent"
      assert text =~ "only the display name and description can change"
    end

    test "a pending rename draft leaves the stored label, slug and point untouched" do
      entry = workspace_entry(name: "Original")

      settings = render_settings(entry, workspace_name_input: "Renamed Group")

      # The editor shows the UNSAVED draft...
      assert attribute(settings, "#workspace-name-input", "value") == ["Renamed Group"]

      # ...while the point row keeps the permanent slug and point.
      point_row = single(parse(settings), "[data-workspace-point]")
      assert Floki.attribute(point_row, "data-workspace-point") == [entry.point]
      assert Floki.text(point_row) =~ entry.point
      assert Floki.text(point_row) =~ "VCT point"
      assert Floki.text(point_row) =~ "This point (and its slug) is permanent"

      # The stored identity is what the palette lists until the save returns:
      # the rename draft never leaks into a row or its point.
      palette =
        render_component(&ProjectComponents.project_omnibox/1,
          palette_open: true,
          palette_mode: :menu,
          projects: [entry]
        )

      [row] = Floki.find(parse(palette), "button[phx-click=open_workspace]")
      assert row_lines(row).primary == "Original"
      assert Floki.attribute(row, "phx-value-point") == [entry.point]
      assert Floki.attribute(row, "data-workbench-project-point") == [entry.point]
    end

    test "a nil target renders NO phx-target, so the events stay page-owned" do
      entry = workspace_entry(members: [member("core", "primary", "/home/user/core")])
      html = render_settings(entry)

      assert attribute(html, "#workspace-details-form", "phx-target") == []
      assert attribute(html, "#workspace-member-add", "phx-target") == []
      assert attribute(html, "#workspace-member-browse", "phx-target") == []

      assert attribute(
               html,
               "[data-workspace-member-id] button[phx-click=move_workspace_member][phx-value-direction=up]",
               "phx-target"
             ) == []
    end

    test "a CID target routes every control to that LiveComponent" do
      # The attribute is rendered through `Phoenix.HTML.Safe`, and a bare PID has
      # no such implementation (it would raise in a dead render) — a
      # LiveComponent passes `@myself`, which IS a `%Phoenix.LiveComponent.CID{}`.
      target = %Phoenix.LiveComponent.CID{cid: 42}

      entry =
        workspace_entry(members: [member("core", "primary", "/home/user/core")])

      html = render_settings(entry, target: target, commands: %{"test" => "mix test"})

      assert attribute(html, "#workspace-details-form", "phx-target") == ["42"]
      assert attribute(html, "#workspace-member-add", "phx-target") == ["42"]
      assert attribute(html, "#workspace-member-browse", "phx-target") == ["42"]
      assert attribute(html, "button[phx-click=run_command]", "phx-target") == ["42"]

      assert attribute(
               html,
               "[data-workspace-member-id] button[phx-click=remove_workspace_member]",
               "phx-target"
             ) == ["42"]
    end

    test "a nil workspace renders the disabled loading state instead of crashing" do
      html = render_component(&ProjectComponents.project_settings_tab/1, active_project: nil)

      doc = parse(html)
      assert Floki.text(doc) =~ "Loading project…"
      assert disabled?(single(doc, "#workspace-name-input"))
      assert disabled?(single(doc, "#workspace-description-input"))
      assert Floki.find(doc, "#workspace-member-add") == []
      assert Floki.find(doc, "[data-workspace-member-id]") == []
    end

    test "a workspace name never falls back to a repository path or a point" do
      assert Workspace.name(%{path: "/home/user/alpha"}) == nil
      assert Workspace.name(%{point: "vct:///workspaces/alpha"}) == "alpha"
      assert Workspace.name(%{slug: "alpha", name: " "}) == "alpha"
    end
  end

  # The member editor: the workspace's ORDERED repository list (first =
  # primary) with move/remove/add controls. Every member is writable by
  # construction — there is no per-member flag and no starting commit.
  describe "workspace member editor" do
    test "renders one row per member with its id, role, label and resolved path" do
      core = member("core", "primary", "/home/user/core")
      docs = member("docs", "member", "/home/user/docs", name: nil)

      html = render_settings(workspace_entry(members: [core, docs]))
      doc = parse(html)

      rows = Floki.find(doc, "[data-workspace-member-id]")

      assert Enum.map(rows, &Floki.attribute(&1, "data-workspace-member-id")) == [
               ["core"],
               ["docs"]
             ]

      assert [core_row, docs_row] = rows
      assert Floki.text(core_row) =~ "Primary"
      assert Floki.text(core_row) =~ "core"
      assert Floki.text(core_row) =~ "/home/user/core"

      # A member without a resolved link name falls back to its stable id.
      assert Floki.text(docs_row) =~ "Member"
      assert Floki.text(docs_row) =~ "docs"
      assert Floki.text(docs_row) =~ "/home/user/docs"
    end

    test "each member row also renders its VCT point beside the resolved path" do
      entry =
        workspace_entry(
          members: [
            %{
              id: "core",
              role: "primary",
              name: "Core Repo",
              path: "/home/user/core",
              point: "vct:///projects/core"
            }
          ]
        )

      doc = parse(render_settings(entry))
      [row] = Floki.find(doc, "[data-workspace-member-id]")

      assert Floki.text(row) =~ "/home/user/core"
      assert Floki.text(row) =~ "vct:///projects/core"
      # Both facts share ONE dense line, already carrying the point.
      assert Floki.text(row) =~ "core"
    end

    test "a string-keyed member map renders its id, label, path and point" do
      entry =
        workspace_entry(
          members: [
            %{
              "id" => "str-core",
              "role" => "primary",
              "name" => "Stringly Repo",
              "path" => "/home/user/str-core",
              "point" => "vct:///projects/str-core"
            }
          ]
        )

      doc = parse(render_settings(entry))
      [row] = Floki.find(doc, "[data-workspace-member-id]")

      # The row is keyed by the STRING id, never blank/"unnamed".
      assert Floki.attribute(row, "data-workspace-member-id") == ["str-core"]
      assert Floki.text(row) =~ "Primary"
      assert Floki.text(row) =~ "Stringly Repo"
      assert Floki.text(row) =~ "/home/user/str-core"
      assert Floki.text(row) =~ "vct:///projects/str-core"
      refute Floki.text(row) =~ "Unnamed repository"
    end

    test "a point-only member renders its point when it has no path" do
      entry =
        workspace_entry(
          members: [
            %{
              "id" => "pointed",
              "role" => "primary",
              "name" => "Pointed Repo",
              "path" => nil,
              "point" => "vct:///projects/pointed"
            }
          ]
        )

      doc = parse(render_settings(entry))
      [row] = Floki.find(doc, "[data-workspace-member-id]")

      assert Floki.text(row) =~ "Pointed Repo"
      assert Floki.text(row) =~ "vct:///projects/pointed"
    end

    test "move controls carry the member id and direction and are disabled at the ends" do
      entry =
        workspace_entry(
          members: [
            member("core", "primary", "/home/user/core"),
            member("docs", "member", "/home/user/docs")
          ]
        )

      html = render_settings(entry)
      moves = Floki.find(parse(html), "button[phx-click=move_workspace_member]")

      assert Enum.map(moves, fn button ->
               {Floki.attribute(button, "phx-value-member-id") |> List.first(),
                Floki.attribute(button, "phx-value-direction") |> List.first()}
             end) == [
               {"core", "up"},
               {"core", "down"},
               {"docs", "up"},
               {"docs", "down"}
             ]

      # The first member cannot move up; the last cannot move down.
      assert disabled?(Enum.at(moves, 0))
      refute disabled?(Enum.at(moves, 1))
      refute disabled?(Enum.at(moves, 2))
      assert disabled?(Enum.at(moves, 3))
    end

    test "remove controls carry the member id and refuse the LAST member" do
      single =
        render_settings(workspace_entry(members: [member("core", "primary", "/home/user/core")]))

      [only_remove] = Floki.find(parse(single), "button[phx-click=remove_workspace_member]")
      assert Floki.attribute(only_remove, "phx-value-member-id") == ["core"]
      assert disabled?(only_remove)

      pair =
        render_settings(
          workspace_entry(
            members: [
              member("core", "primary", "/home/user/core"),
              member("docs", "member", "/home/user/docs")
            ]
          )
        )

      removes = Floki.find(parse(pair), "button[phx-click=remove_workspace_member]")

      assert Enum.map(removes, &Floki.attribute(&1, "phx-value-member-id")) == [
               ["core"],
               ["docs"]
             ]

      refute Enum.any?(removes, &disabled?/1)
    end

    test "missing and nested refs render their unavailable state" do
      entry =
        workspace_entry(
          missing: [%{"path" => "/home/user/gone"}],
          nested: [%{"point" => "vct:///workspaces/other"}]
        )

      html = render_settings(entry)
      doc = parse(html)

      missing = Floki.find(doc, "[data-workspace-missing]")

      assert Enum.map(missing, &Floki.attribute(&1, "data-workspace-missing")) == [
               ["/home/user/gone"],
               ["vct:///workspaces/other"]
             ]

      assert Enum.all?(missing, &(Floki.text(&1) =~ "Repository unavailable"))
    end

    test "a workspace without members renders the empty state and still offers the add form" do
      html = render_settings(workspace_entry(members: []))
      doc = parse(html)

      assert [_] = Floki.find(doc, "#workspace-no-members")
      assert Floki.text(doc) =~ "No repositories yet"
      assert Floki.find(doc, "[data-workspace-member-id]") == []
      assert [_] = Floki.find(doc, "#workspace-member-add")
    end

    test "the add-repository form takes an absolute path or a vct point" do
      html = render_settings(workspace_entry(), workspace_member_input: "/home/user/new-repo")
      doc = parse(html)

      assert attribute(html, "#workspace-member-add", "phx-change") == [
               "workspace_member_input"
             ]

      assert attribute(html, "#workspace-member-add", "phx-submit") == [
               "add_workspace_member"
             ]

      assert attribute(html, "#workspace-member-input", "name") == ["member"]
      assert attribute(html, "#workspace-member-input", "value") == ["/home/user/new-repo"]

      placeholder = attribute(html, "#workspace-member-input", "placeholder") |> List.first()
      assert placeholder =~ "Absolute path or vct:///projects/"

      # The value classification behind the form: a path or a project point is
      # accepted, a workspace point is refused (workspaces never nest).
      assert LiveWorkspace.member_ref("/home/user/new-repo", node()) ==
               {:ok, %{"path" => "/home/user/new-repo"}}

      assert LiveWorkspace.member_ref("vct:///projects/new-repo", node()) ==
               {:ok, %{"point" => "vct:///projects/new-repo"}}

      assert LiveWorkspace.member_ref("vct:///workspaces/other", node()) ==
               {:error, :member_is_workspace}

      assert LiveWorkspace.member_ref("not-a-path", node()) == {:error, :invalid_member}
      assert LiveWorkspace.member_ref("", node()) == {:error, :invalid_member}
      assert Floki.find(doc, "form[phx-submit=add_workspace_member]") != []
    end

    test "an in-flight save disables the save button and the whole member editor" do
      entry =
        workspace_entry(
          members: [
            member("core", "primary", "/home/user/core"),
            member("docs", "member", "/home/user/docs")
          ]
        )

      html = render_settings(entry, workspace_saving: :details)
      doc = parse(html)

      # The submit button becomes the "Saving…" in-flight affordance. NOTE:
      # the details name/description inputs themselves stay enabled in
      # production — only the submit and the member editor use the marker.
      assert disabled?(single(doc, "#workspace-details-form button[type=submit]"))

      assert single(doc, "#workspace-details-form button[type=submit]") |> Floki.text() =~
               "Saving"

      assert disabled?(single(doc, "#workspace-member-input"))
      assert disabled?(single(doc, "#workspace-member-add button[type=submit]"))

      assert Enum.all?(Floki.find(doc, "button[phx-click=move_workspace_member]"), &disabled?/1)
      assert Enum.all?(Floki.find(doc, "button[phx-click=remove_workspace_member]"), &disabled?/1)
    end

    test "the member-add Browse button renders only for a local workspace" do
      # The roster (and therefore the Browse button) exists only once a
      # workspace entry is loaded, so the fixture carries a real member.
      entry = workspace_entry(members: [member("core", "primary", "/home/user/core")])
      target = %Phoenix.LiveComponent.CID{cid: 42}

      local = render_settings(entry, remote: false, target: target)

      assert attribute(local, "#workspace-member-browse", "phx-hook") == ["DirectoryPicker"]

      assert attribute(local, "#workspace-member-browse", "data-picker-id") == [
               "workspace_member"
             ]

      assert attribute(local, "#workspace-member-browse", "phx-click") == [
               "pick_member_directory"
             ]

      assert attribute(local, "#workspace-member-browse", "phx-value-picker-id") == [
               "workspace_member"
             ]

      assert attribute(local, "#workspace-member-browse", "phx-target") == ["42"]

      # A remote node must never pop a wx dialog: the button is GONE, while the
      # hand-typed path input keeps working.
      remote = render_settings(entry, remote: true, target: target)
      assert Floki.find(parse(remote), "#workspace-member-browse") == []
      assert Floki.find(parse(remote), "#workspace-member-input") != []
    end
  end

  # `foreign_repos` is RETIRED, not deprecated in parallel
  # (`docs/workspace-model.md` §4): the workspace member list is its only
  # replacement, so the project-settings surface carries NO foreign-repo
  # editor, event, assign or writable/base-sha control.
  describe "retired foreign-repo editor" do
    test "renders no foreign-repo section, event or legacy copy" do
      entry =
        workspace_entry(
          members: [
            member("core", "primary", "/home/user/core"),
            member("docs", "member", "/home/user/docs")
          ]
        )

      html = render_settings(entry)
      doc = parse(html)

      # The REPLACEMENT surface is rendered — the workspace details form and
      # the ordered member editor — so the refutations below cannot pass on an
      # empty component.
      assert [_] = Floki.find(doc, "#workspace-details-form")
      assert [_] = Floki.find(doc, "#workspace-member-add")

      assert Enum.map(Floki.find(doc, "[data-workspace-member-id]"), fn row ->
               Floki.attribute(row, "data-workspace-member-id") |> List.first()
             end) == ["core", "docs"]

      refute html =~ "foreign_repo"
      refute html =~ "Foreign Repositor"
      refute html =~ "build_foreign_repo"
      refute html =~ "add_foreign_repo"
      refute html =~ "Superseded by VCT links and workspace members"
      refute html =~ "Legacy: foreign repos"
    end

    test "renders no writable checkbox, no base-sha input and no Writable badge" do
      entry =
        workspace_entry(
          members: [
            member("core", "primary", "/home/user/core"),
            member("docs", "member", "/home/user/docs")
          ],
          missing: [%{"path" => "/home/user/gone"}]
        )

      html = render_settings(entry)
      doc = parse(html)

      # The retired per-member CONTROLS were real form fields.
      assert Floki.find(doc, "input[name=writable]") == []
      assert Floki.find(doc, "input[name=base_sha]") == []
      assert Floki.find(doc, "input[type=checkbox]") == []
      assert Floki.find(doc, "code") == []

      # The retired events/ids and the retired row badge copy are gone.
      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "[phx-click=edit_foreign_repo]") == []
      assert Floki.find(doc, "#foreign-repo-path-browse-button") == []
      refute html =~ "base_sha"
      refute html =~ "Writable"
      refute html =~ "Starting commit"

      # The warning-badge slot is NOT reserved for the retired "Writable"
      # badge: the SAME class still marks the unresolved member ref, so a bare
      # `.badge-warning == []` assertion would have been a false proxy.
      [missing] = Floki.find(doc, "[data-workspace-missing]")
      assert [badge] = Floki.find(missing, ".badge-warning")
      assert Floki.text(badge) =~ "Repository unavailable"

      # The positive replacement rows are rendered too.
      assert length(Floki.find(doc, "[data-workspace-member-id]")) == 2
    end
  end

  # --- helpers ---

  # A workspace entry shaped like the core's flat `t:EvoGit.VCT.workspace_entry/0`
  # map (`EvoGit.VCT.workspace_entries/1,2`). Every entry gets its own unique
  # point/name so tests never depend on a shared registry or on each other.
  defp workspace_entry(overrides \\ []) do
    slug = "ws-" <> Integer.to_string(System.unique_integer([:positive]))

    defaults = %{
      slug: slug,
      name: "Project " <> slug,
      description: nil,
      point: "vct:///workspaces/" <> slug,
      path: "/home/user/.local/share/genesis/vct/workspaces/" <> slug,
      members: [member("alpha", "primary", "/home/user/" <> slug <> "/alpha")],
      missing: [],
      nested: []
    }

    Map.merge(defaults, Map.new(overrides))
  end

  # A fixed workspace entry for the pure `filter_projects/2` cases.
  defp entry_with(overrides) do
    Map.merge(
      %{
        slug: "alpha",
        name: "Alpha",
        description: nil,
        point: "vct:///workspaces/alpha",
        path: nil,
        members: [],
        missing: [],
        nested: []
      },
      Map.new(overrides)
    )
  end

  defp member(id, role, path, overrides \\ []) do
    Map.merge(
      %{
        id: id,
        role: role,
        name: Path.basename(path),
        path: path,
        point: "vct:///projects/" <> id
      },
      Map.new(overrides)
    )
  end

  defp render_settings(entry, opts \\ []) do
    render_component(
      &ProjectComponents.project_settings_tab/1,
      Keyword.merge([active_project: entry.point, workspace: entry], opts)
    )
  end

  # The two text lines of one palette row: the primary line (the workspace's
  # editable display name) and the secondary line (its description, else the
  # ordered member names), which also carries that text as its `title`.
  defp row_lines(row) do
    [primary | rest] = Floki.find(row, "div.min-w-0 > div")
    secondary = List.first(rest)

    %{
      primary: primary |> Floki.text() |> String.trim(),
      secondary: secondary && secondary |> Floki.text() |> String.trim(),
      title: secondary && secondary |> Floki.attribute("title") |> List.first()
    }
  end

  # The trigger's secondary line is the ONLY span inside the trigger carrying a
  # `title` (the project's description, else its ordered member names); nil
  # when the entry carries neither.
  defp trigger_secondary(html) do
    case Floki.find(parse(html), "button.project-palette-trigger span[title]") do
      [] -> nil
      [span | _] -> span |> Floki.text() |> String.trim()
    end
  end

  # The trigger's primary line is its only non-empty span WITHOUT a `title`
  # (the icon spans render empty and the secondary span carries the `title`),
  # i.e. the project's display identity.
  defp trigger_label(html) do
    [span] =
      parse(html)
      |> Floki.find("button.project-palette-trigger span")
      |> Enum.filter(&(Floki.attribute(&1, "title") == []))
      |> Enum.filter(&(String.trim(Floki.text(&1)) != ""))

    span |> Floki.text() |> String.trim()
  end

  defp trigger_class(html) do
    [btn] = Floki.find(parse(html), ".project-palette-trigger")
    btn |> Floki.attribute("class") |> List.first() |> to_string()
  end

  defp textarea_text(html, selector) do
    parse(html) |> single(selector) |> Floki.text() |> String.trim()
  end

  defp single(doc, selector) do
    [el] = Floki.find(doc, selector)
    el
  end

  defp disabled?(element), do: Floki.attribute(element, "disabled") != []

  # Phoenix omits a `false` boolean attribute entirely, so its presence means
  # "selected".
  defp selected?(element), do: Floki.attribute(element, "data-selected") != []

  defp attribute(html, selector, attr) do
    [el] = Floki.find(parse(html), selector)
    el |> Floki.attribute(attr) |> Enum.map(&to_string/1)
  end

  # Floki's find/2 + attribute/2 require a parsed tree, not a raw binary.
  defp parse(html), do: Floki.parse_document!(html)

  # A rendered element's class attribute split into its individual tokens.
  defp classes(element) do
    element |> Floki.attribute("class") |> List.first() |> to_string() |> String.split()
  end
end
