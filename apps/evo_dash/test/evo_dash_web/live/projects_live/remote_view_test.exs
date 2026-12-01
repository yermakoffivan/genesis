defmodule EvoDashWeb.ProjectsLive.RemoteViewTest.Harness do
  @moduledoc """
  The smallest host that renders the composer's shared task-configuration panel
  inside a REAL (connected) LiveView, so the inline
  `EvoDashWeb.WorkspaceSettingsComponent` can be driven exactly like production
  does it: the Workbench JS hook pushes `prepare` AT the component's own DOM
  root (`pushEventTo("#workspace-settings-inline", "prepare", %{"point" => …})`).

  Plain `Phoenix.LiveView` (not `EvoDashWeb, :live_view`): the dashboard's
  `on_mount` hooks read router params (`params["node"]`), which a
  `live_isolated/3` mount does not have.
  """
  use Phoenix.LiveView

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     assign(socket,
       point: Map.get(session, "point"),
       task_mode: Map.get(session, "task_mode", "genesis_new"),
       task_node_path: Map.get(session, "task_node_path", ""),
       task_starting_commit: Map.get(session, "task_starting_commit", "")
     )}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <EvoDashWeb.ProjectsLive.RemoteView.task_configuration
      active_project_path={@point}
      task_mode={@task_mode}
      task_node_path={@task_node_path}
      task_starting_commit={@task_starting_commit}
    />
    """
  end
end

defmodule EvoDashWeb.ProjectsLive.RemoteViewTest do
  # The shared task-configuration panel (`RemoteView.task_configuration/1`)
  # keeps no editor state of its own any more: its Project Settings disclosure
  # body is ONE inline mount of `EvoDashWeb.WorkspaceSettingsComponent`
  # (`dialog?={false}`, id `workspace-settings-inline`), which loads its OWN
  # state off-process for the selection's workspace point.
  #
  # That splits this suite in two, and the split is a CONTRACT:
  #
  #   * a DEAD render (`render_component/2`) can only ever show the panel's
  #     STRUCTURE plus the component's disabled "Loading project…" body —
  #     `WorkspaceSettingsComponent.start_load/1` deliberately does nothing on
  #     an unconnected socket, so NO loaded data exists there;
  #   * every loaded-data assertion therefore runs against a CONNECTED harness
  #     (`…RemoteViewTest.Harness` + `live_isolated/3`) driven through the
  #     component's own `prepare` entry point, with REAL, PRIVATE fixtures: a
  #     per-test `EvoDash.Test.IsolatedVCT` instance, real repository
  #     directories and `EvoGit.VCT.create_workspace/4`.
  #
  # A project IS a workspace (`docs/workspace-model.md` §1), so no
  # foreign-repository machinery exists anywhere.
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias EvoDashWeb.ProjectComponents
  alias EvoDashWeb.ProjectsLive.RemoteView
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoGit.VCT
  alias EvoGit.VCT.Link

  # The component INSTANCE id the composer hands `live_component/1`. The
  # component renders its own wrapper `<div id={@id}>`, so this id really is an
  # observable DOM id (and the target the hook pushes at).
  @inline_id "#workspace-settings-inline"

  @async_wait_budget_ms 30_000
  @poll_interval_ms 2

  # The primary member's genesis.toml, in the shape `Project.load_project_config/2`
  # reads: the dev-command rows come from `[commands]`.
  @genesis_toml """
  [commands]
  format = "mix format"
  test = "mix test"
  """

  setup %{conn: conn} do
    root = EvoDash.Test.ConfigDir.isolate!("remote_view_config")
    vct = EvoDash.Test.IsolatedVCT.isolate!(prefix: "remote_view_vct")
    EvoGit.Config.VersionState.complete_onboarding()

    {:ok, conn: Plug.Test.init_test_session(conn, %{}), root: root, vct: vct}
  end

  describe "task_configuration/1 (dead render: structure only)" do
    test "renders Task Options, the Project Settings disclosure and the inline settings body" do
      doc = render_configuration()

      # Task Options are per-RUN choices, so they always render: archive,
      # persist agent state and the build-system selector.
      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#task-options #task-options-title")
      assert [_] = Floki.find(doc, "#task-options input[name=archive][form=task-form]")
      assert [_] = Floki.find(doc, "#task-options #persist-agent-state-toggle")

      # The disclosure itself stays, with its summary title …
      assert [_] = Floki.find(doc, "#workbench-task-settings")
      assert [_] = Floki.find(doc, "#workbench-task-settings #workbench-task-settings-title")
      assert Floki.text(Floki.find(doc, "#workbench-task-settings-title")) =~ "Project Settings"

      # … and its body is the ONE inline settings component, whose own wrapper
      # div carries the instance id. `dialog?={false}`: the shared DIALOG shell
      # is absent, so no element id (and no authoring comment) of the global
      # mount can collide with this one.
      assert [_] = Floki.find(doc, "#workbench-task-settings div.pb-4 #{@inline_id}")
      assert Floki.find(doc, "#workspace-settings-dialog") == []
      assert Floki.find(doc, "#workbench-project-settings-window") == []
      assert Floki.find(doc, "#workbench-task-settings dialog") == []
    end

    test "the disclosure body is the disabled loading state until the component is prepared" do
      doc = render_configuration()

      # The bare body renders its two sections …
      assert [_] = Floki.find(doc, "#workbench-task-settings #project-workspace-details")
      assert [_] = Floki.find(doc, "#workbench-task-settings #project-workspace-members")

      # The instance IS the body's owner: both sections render inside the
      # component's own wrapper div.
      assert [_] = Floki.find(doc, "#{@inline_id} #project-workspace-details")
      assert [_] = Floki.find(doc, "#{@inline_id} #project-workspace-members")

      # … in the DISABLED "no entry yet" state: a dead render performs no load,
      # so nothing member-editing can exist here.
      assert [status] = Floki.find(doc, "#project-workspace-details [role=status]")
      assert Floki.text(status) =~ "Loading project"

      assert [name_input] = Floki.find(doc, "#project-workspace-details #workspace-name-input")
      assert Floki.attribute(name_input, "disabled") != []

      assert [_] = Floki.find(doc, "#project-workspace-details #workspace-description-input")

      assert Floki.find(doc, "#workspace-member-add") == []
      assert Floki.find(doc, "#workspace-no-members") == []
      assert Floki.find(doc, "[data-workspace-member-id]") == []
      assert Floki.find(doc, "[data-workspace-missing]") == []
    end
  end

  describe "the inline settings component (connected render)" do
    test "loads the display name, the description and the ordered member roster", %{
      conn: conn,
      root: root
    } do
      workspace =
        workspace!(root, ["original", "helper"],
          name: "Group",
          description: "Two repositories behind one project",
          primary_files: [{"genesis.toml", @genesis_toml}]
        )

      [primary_path, member_path] = workspace.paths

      doc =
        conn
        |> mount_panel(workspace.point)
        |> prepare(workspace.point)
        |> await_loaded(workspace.name)
        |> rendered()

      # The loaded inline mount still renders NO dialog shell: the global
      # settings window is a separate mount with its own ids.
      assert Floki.find(doc, "dialog") == []
      assert Floki.find(doc, "#workspace-settings-dialog") == []
      assert Floki.find(doc, "#workbench-project-settings-window") == []

      # The inline BODY carries no read-only link-identity row: that row belongs
      # to `ProjectComponents.project_settings_tab/1` (pinned below), so the
      # composer's disclosure cannot repeat the page's identity block.
      assert Floki.find(doc, "#project-link-identity") == []

      # The permanent VCT point row carries the point and says it cannot change.
      assert [point_row] = Floki.find(doc, "#project-workspace-details [data-workspace-point]")
      assert Floki.attribute(point_row, "data-workspace-point") == [workspace.point]
      assert Floki.text(point_row) =~ workspace.point
      assert Floki.text(point_row) =~ "is permanent"
      assert Floki.text(point_row) =~ "only the display name and description can change"

      # Editable display name and description, seeded from the LOADED entry.
      assert [name_input] = Floki.find(doc, "#project-workspace-details #workspace-name-input")
      assert Floki.attribute(name_input, "value") == [workspace.name]
      assert Floki.attribute(name_input, "disabled") == []

      assert [description] =
               Floki.find(doc, "#project-workspace-details #workspace-description-input")

      assert Floki.text(description) =~ workspace.description

      # Ordered member repository roster (first = primary).
      assert [_] = Floki.find(doc, "#project-workspace-members")

      member_rows = Floki.find(doc, "#project-workspace-members [data-workspace-member-id]")
      assert length(member_rows) == 2

      # The entry's STORED order (first = primary) is the rendered order.
      assert workspace.member_ids == ["original", "helper"]

      assert Enum.map(member_rows, &Floki.attribute(&1, "data-workspace-member-id")) == [
               ["original"],
               ["helper"]
             ]

      [primary_row, member_row] = member_rows
      assert Floki.text(primary_row) =~ primary_path
      assert Floki.text(member_row) =~ member_path

      assert [primary_badge] = Floki.find(primary_row, ".badge")
      assert String.trim(Floki.text(primary_badge)) == "Primary"
      assert Floki.attribute(primary_badge, "class") |> List.first() =~ "badge-primary"

      assert [member_badge] = Floki.find(member_row, ".badge")
      assert String.trim(Floki.text(member_badge)) == "Member"
      assert Floki.attribute(member_badge, "class") |> List.first() =~ "badge-ghost"

      # Reorder controls: snake_case payloads, first "up" and last "down" disabled.
      assert [primary_up, primary_down] =
               Floki.find(primary_row, "[phx-click=move_workspace_member]")

      assert Floki.attribute(primary_up, "phx-value-member-id") == ["original"]
      assert Floki.attribute(primary_up, "phx-value-direction") == ["up"]
      assert Floki.attribute(primary_up, "disabled") != []

      assert Floki.attribute(primary_down, "phx-value-member-id") == ["original"]
      assert Floki.attribute(primary_down, "phx-value-direction") == ["down"]
      assert Floki.attribute(primary_down, "disabled") == []

      assert [member_up, member_down] =
               Floki.find(member_row, "[phx-click=move_workspace_member]")

      assert Floki.attribute(member_up, "phx-value-member-id") == ["helper"]
      assert Floki.attribute(member_up, "phx-value-direction") == ["up"]
      assert Floki.attribute(member_up, "disabled") == []

      assert Floki.attribute(member_down, "phx-value-member-id") == ["helper"]
      assert Floki.attribute(member_down, "phx-value-direction") == ["down"]
      assert Floki.attribute(member_down, "disabled") != []

      # Remove is offered per member while more than one remains.
      assert [remove] = Floki.find(member_row, "[phx-click=remove_workspace_member]")
      assert Floki.attribute(remove, "phx-value-member-id") == ["helper"]
      assert Floki.attribute(remove, "disabled") == []

      # The add-repository form: the component owns the input, and no draft was
      # typed, so it starts empty.
      assert [add_form] = Floki.find(doc, "#workspace-member-add")
      assert Floki.attribute(add_form, "phx-submit") == ["add_workspace_member"]
      assert [member_input] = Floki.find(add_form, "#workspace-member-input")
      assert Floki.attribute(member_input, "value") == [""]

      # Legacy genesis.toml facts, scoped to the PRIMARY member.
      assert Floki.text(doc) =~ "genesis.toml found"
      assert block_text(doc, "Project Root") =~ primary_path

      # Dev-command rows, in their stable (sorted) order.
      assert Enum.map(
               Floki.find(doc, "[phx-click=run_command]"),
               &Floki.attribute(&1, "phx-value-command")
             ) ==
               [["format"], ["test"]]

      assert Floki.text(doc) =~ "mix format"
      assert Floki.text(doc) =~ "mix test"
    end

    test "a single member disables every reorder and remove control", %{conn: conn, root: root} do
      workspace = workspace!(root, ["solo"], name: "Solo")

      doc =
        conn
        |> mount_panel(workspace.point)
        |> prepare(workspace.point)
        |> await_loaded(workspace.name)
        |> rendered()

      assert [row] = Floki.find(doc, "#project-workspace-members [data-workspace-member-id]")

      assert [up, down] = Floki.find(row, "[phx-click=move_workspace_member]")
      assert Floki.attribute(up, "disabled") != []
      assert Floki.attribute(down, "disabled") != []

      assert [remove] = Floki.find(row, "[phx-click=remove_workspace_member]")
      assert Floki.attribute(remove, "disabled") != []

      # The add form stays available so the project can grow.
      assert [_] = Floki.find(doc, "#workspace-member-add")
    end

    test "a workspace with no members renders the empty state and the add form", %{conn: conn} do
      # The core refuses an EMPTY member list, so the reachable zero-member
      # state is a workspace whose stored refs all resolve to nothing: its
      # entry carries `members: []` and the roster section is empty.
      assert {:error, :no_members} = VCT.create_workspace("Empty", nil, [], [])

      assert {:ok, workspace} =
               VCT.create_workspace(
                 "Empty",
                 nil,
                 [%{"point" => "vct:///projects/never-linked"}],
                 []
               )

      assert entry!(workspace.point).members == []

      doc =
        conn
        |> mount_panel(workspace.point)
        |> prepare(workspace.point)
        |> await_loaded("Empty")
        |> rendered()

      assert [_] = Floki.find(doc, "#workspace-no-members")
      assert [_] = Floki.find(doc, "#workspace-member-add")
      assert [_] = Floki.find(doc, "#workspace-member-add #workspace-member-input")

      assert Floki.find(doc, "#project-workspace-members [data-workspace-member-id]") == []
      assert Floki.find(doc, "[phx-click=move_workspace_member]") == []
      assert Floki.find(doc, "[phx-click=remove_workspace_member]") == []
    end

    test "reports unresolved member refs (missing and nested) with an unavailable badge", %{
      conn: conn,
      root: root,
      vct: vct
    } do
      # `create_workspace/4` refuses a WORKSPACE point as a member (workspaces
      # never nest), so a legacy nested row is written straight into this
      # test's PRIVATE store — the same hand-written row the core suites seed —
      # and the isolated VCT is restarted to re-read its table. It holds ONE
      # resolved member next to the two refs that resolve to nothing.
      resolved = repo!(root, "linked", [])
      inner = workspace!(root, ["inner"], name: "other")

      point =
        legacy_workspace!(vct, "Group", [
          %{"point" => resolved.point, "path" => nil},
          %{"point" => "vct:///projects/gone", "path" => nil},
          %{"point" => inner.point, "path" => nil}
        ])

      doc =
        conn
        |> mount_panel(point)
        |> prepare(point)
        |> await_loaded("Group")
        |> rendered()

      missing_rows = Floki.find(doc, "#project-workspace-members [data-workspace-missing]")

      assert Enum.map(missing_rows, &Floki.attribute(&1, "data-workspace-missing")) == [
               ["vct:///projects/gone"],
               ["vct:///workspaces/other"]
             ]

      Enum.each(missing_rows, fn row ->
        assert Floki.text(row) =~ "vct:///"
        assert Floki.text(row) =~ "Repository unavailable"
      end)

      # The RESOLVED member still renders alongside the unresolved refs — and
      # the unresolved refs themselves are not member rows.
      assert [row] = Floki.find(doc, "#project-workspace-members [data-workspace-member-id]")
      assert Floki.attribute(row, "data-workspace-member-id") == ["linked"]
      assert Floki.text(row) =~ resolved.path

      assert [badge] = Floki.find(row, ".badge")
      assert String.trim(Floki.text(badge)) == "Primary"
      assert Floki.find(doc, "#workspace-no-members") == []
    end

    test "evolve mode keeps the advanced Task Options and the primary-member config line", %{
      conn: conn,
      root: root
    } do
      # A primary repository with NO genesis.toml: the loaded config line has
      # to say so, and no dev-command row can exist.
      workspace = workspace!(root, ["solo"], name: "Evolve")
      [primary_path] = workspace.paths

      doc =
        conn
        |> mount_panel(workspace.point, %{
          "task_mode" => "evolve_simple",
          "task_starting_commit" => "release/next",
          "task_node_path" => "./src"
        })
        |> prepare(workspace.point)
        |> await_loaded(workspace.name)
        |> rendered()

      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#task-options #task-advanced-options")

      assert [node_path] =
               Floki.find(doc, "#task-advanced-options #task-node-path[name=node_path]")

      assert Floki.attribute(node_path, "value") == ["./src"]

      assert [commit] = Floki.find(doc, "#task-advanced-options input[name=starting_commit]")
      assert Floki.attribute(commit, "value") == ["release/next"]

      # The settings body is still the disclosure body …
      assert [_] = Floki.find(doc, "#project-workspace-details")
      assert [_] = Floki.find(doc, "#project-workspace-members")

      # … and the genesis.toml line reflects the primary member's absent config.
      assert Floki.text(doc) =~ "No genesis.toml"
      refute Floki.text(doc) =~ "genesis.toml found"
      assert block_text(doc, "Project Root") =~ primary_path
      assert Floki.find(doc, "[phx-click=run_command]") == []
    end

    test "renders no foreign-repository machinery anywhere", %{conn: conn, root: root} do
      workspace = workspace!(root, ["original", "helper"], name: "Group")

      doc =
        conn
        |> mount_panel(workspace.point)
        |> prepare(workspace.point)
        |> await_loaded(workspace.name)
        |> rendered()

      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "form[phx-submit=save_foreign_repo]") == []
      assert Floki.find(doc, "#foreign-repo-path-input") == []
      assert Floki.find(doc, "[phx-click=edit_foreign_repo]") == []
      assert Floki.find(doc, "[phx-click=toggle_add_foreign_repo_form]") == []
      assert Floki.find(doc, "input[name=base_sha]") == []

      # The retired virtual-node degrade is gone: a workspace project is a
      # first-class project surface with a real repository roster.
      assert Floki.find(doc, "#project-settings-virtual-node") == []

      refute Floki.text(doc) =~ "Foreign Repositories"
      refute Floki.text(doc) =~ "Writable"
    end
  end

  # `project_settings_tab/1` still exists (`ProjectComponents.ProjectSettings.tab/1`,
  # re-exported through `defdelegate`), and it is the ONLY render site that also
  # carries the read-only link-identity row.
  describe "ProjectComponents.project_settings_tab/1 (direct render)" do
    test "renders the same workspace editor as the inline disclosure body", %{root: root} do
      workspace = workspace!(root, ["original", "helper"], name: "Group")
      entry = entry!(workspace.point)

      html =
        render_component(&ProjectComponents.project_settings_tab/1,
          active_project: workspace.point,
          workspace: entry,
          project_root: Workspace.primary_path(entry),
          point: workspace.point
        )

      doc = Floki.parse_document!(html)

      assert [_] = Floki.find(doc, "#project-workspace-details")
      assert [_] = Floki.find(doc, "#project-workspace-members")

      # Without a draft the editor is seeded from the loaded entry itself.
      assert [name_input] = Floki.find(doc, "#workspace-name-input")
      assert Floki.attribute(name_input, "value") == [workspace.name]

      assert [description] = Floki.find(doc, "#workspace-description-input")
      assert Floki.text(description) =~ workspace.description

      assert [point_row] = Floki.find(doc, "[data-workspace-point]")
      assert Floki.attribute(point_row, "data-workspace-point") == [workspace.point]

      assert length(Floki.find(doc, "[data-workspace-member-id]")) == 2
      assert [_] = Floki.find(doc, "#workspace-member-add")

      # The read-only link identity row is part of the tab too.
      assert [identity] = Floki.find(doc, "#project-link-identity")
      assert Floki.text(identity) =~ workspace.point

      assert Floki.find(doc, "form[phx-submit=add_foreign_repo]") == []
      assert Floki.find(doc, "#project-settings-virtual-node") == []
    end

    test "degrades to the same loading state when the workspace entry is unknown" do
      html =
        render_component(&ProjectComponents.project_settings_tab/1,
          active_project: "vct:///workspaces/group",
          workspace: nil
        )

      doc = Floki.parse_document!(html)

      assert [status] = Floki.find(doc, "#project-workspace-details [role=status]")
      assert Floki.text(status) =~ "Loading project"

      assert [name_input] = Floki.find(doc, "#workspace-name-input")
      assert Floki.attribute(name_input, "disabled") != []

      assert Floki.find(doc, "#workspace-member-add") == []
      assert Floki.find(doc, "[data-workspace-member-id]") == []
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures — REAL and private
  # ---------------------------------------------------------------------------

  # A real repository directory under this test's private config root, linked
  # into the private VCT instance. Its DIRECTORY basename is the member id the
  # roster is keyed by.
  defp repo!(root, basename, files) do
    path = Path.join(root, basename)
    File.mkdir_p!(path)

    Enum.each(files, fn {name, content} -> File.write!(Path.join(path, name), content) end)

    assert {:ok, link} = VCT.link(path, name: basename)
    link
  end

  # A workspace over `basenames`, in ORDER (the first is the PRIMARY member),
  # created through the real core API. `:primary_files` writes only into the
  # FIRST repository — the only one whose genesis.toml the panel reads.
  defp workspace!(root, basenames, opts) do
    primary_files = Keyword.get(opts, :primary_files, [])

    links =
      basenames
      |> Enum.with_index()
      |> Enum.map(fn {basename, index} ->
        files = if index == 0, do: primary_files, else: []
        repo!(root, basename, files)
      end)

    name = Keyword.get(opts, :name, "Group")
    description = Keyword.get(opts, :description, "Two repositories behind one project")

    assert {:ok, workspace} =
             VCT.create_workspace(name, description, Enum.map(links, &%{"point" => &1.point}), [])

    entry = entry!(workspace.point)

    %{
      point: workspace.point,
      name: entry.name,
      description: entry.description,
      paths: Enum.map(links, & &1.path),
      member_ids: Workspace.ordered_member_ids(entry)
    }
  end

  # A workspace row whose members cannot come from `create_workspace/4` (a
  # WORKSPACE member point is refused, workspaces never nest), written straight
  # into this test's private store and re-read by restarting the isolated VCT —
  # loading is LENIENT and reports such a ref as `nested` instead of dropping
  # the workspace.
  defp legacy_workspace!(vct, name, refs) do
    point = "vct:///workspaces/#{name}"
    store = :sys.get_state(vct).store
    legacy = %{Link.new(point, nil, kind: "workspace", name: name) | members: refs}

    :ok =
      EvoGit.Store.save_vct_links(
        store,
        EvoGit.Store.list_vct_links(store) ++ [Link.to_map(legacy)]
      )

    restart_vct!(vct)

    point
  end

  defp restart_vct!(vct) do
    supervisor = supervisor_of!(vct)

    :ok = Supervisor.terminate_child(supervisor, vct)
    {:ok, _pid} = Supervisor.restart_child(supervisor, vct)
    :ok
  end

  # The supervisor that owns the isolated VCT is the first ancestor of the VCT
  # process whose child list names it (`IsolatedVCT` registers the child under
  # its own registered name).
  defp supervisor_of!(vct) do
    {:dictionary, dictionary} = Process.info(Process.whereis(vct), :dictionary)

    dictionary
    |> Keyword.get(:"$ancestors", [])
    |> Enum.find(fn candidate ->
      case safe_children(candidate) do
        {:ok, children} -> Enum.any?(children, fn {id, _pid, _type, _modules} -> id == vct end)
        :error -> false
      end
    end)
    |> case do
      nil -> flunk("no supervisor owns the isolated VCT #{inspect(vct)}")
      supervisor -> supervisor
    end
  end

  defp safe_children(supervisor) do
    {:ok, Supervisor.which_children(supervisor)}
  catch
    _kind, _reason -> :error
  end

  defp entry!(point) do
    assert {:ok, entry} = VCT.workspace_entries(point, [])
    entry
  end

  # ---------------------------------------------------------------------------
  # Driving the panel
  # ---------------------------------------------------------------------------

  # A DEAD render of the whole panel: no LiveView, no fixtures — structurally
  # nothing beyond the component's disabled body can appear here.
  defp render_configuration(overrides \\ []) do
    assigns = Keyword.merge([active_project_path: "vct:///workspaces/group"], overrides)

    html = render_component(&RemoteView.task_configuration/1, assigns)
    Floki.parse_document!(html)
  end

  defp mount_panel(conn, point, session \\ %{}) do
    {:ok, view, _html} =
      live_isolated(conn, EvoDashWeb.ProjectsLive.RemoteViewTest.Harness,
        session: Map.put(session, "point", point)
      )

    view
  end

  # What the Workbench JS hook does: push `prepare` AT the component.
  defp prepare(view, point) do
    view |> with_target(@inline_id) |> render_click("prepare", %{"point" => point})
    view
  end

  # The component loads OFF-PROCESS, so the loaded frame is awaited on its own
  # rendered evidence: the display-name input only carries the entry's name
  # after the roster answered.
  defp await_loaded(view, name) do
    await(view, "the workspace entry is loaded", fn ->
      has_element?(view, "#workspace-name-input[value='#{name}']")
    end)

    view
  end

  defp rendered(view), do: view |> render() |> Floki.parse_document!()

  defp await(view, description, fun) do
    deadline = System.monotonic_time(:millisecond) + @async_wait_budget_ms
    poll(view, description, fun, deadline)
  end

  defp poll(view, description, fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("""
        timed out after #{@async_wait_budget_ms} ms waiting until #{description}:
        #{render(view)}\
        """)

      true ->
        # The suites' poll cadence: a bounded receive, never a fixed wait.
        receive do
        after
          @poll_interval_ms -> :ok
        end

        poll(view, description, fun, deadline)
    end
  end

  # The text of the innermost block that STARTS with `label` (the legacy
  # `label <p>` + `value <p>` pair), so a value can be pinned to its own row.
  defp block_text(doc, label) do
    doc
    |> Floki.find("div")
    |> Enum.map(fn div -> div |> Floki.text() |> String.trim() end)
    |> Enum.filter(&String.starts_with?(&1, label))
    |> Enum.min_by(&String.length/1, fn -> "" end)
  end
end
