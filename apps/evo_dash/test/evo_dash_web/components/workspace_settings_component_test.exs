defmodule EvoDashWeb.WorkspaceSettingsComponentTest.Harness do
  @moduledoc false
  # Use a bare LiveView so we can exercise parent-owned scope changes without
  # the dashboard router or its on_mount hooks.
  use Phoenix.LiveView

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     assign(socket,
       point: session["point"],
       node: node(),
       node_id: session["node_id"],
       saved_scope: nil,
       slug_scope: nil
     )}
  end

  @impl true
  def handle_event("select_scope", %{"point" => point, "node_id" => node_id}, socket) do
    {:noreply, assign(socket, point: point, node_id: node_id)}
  end

  @impl true
  def handle_info({:workspace_settings_saved, node, point}, socket) do
    {:noreply, assign(socket, :saved_scope, {node, point})}
  end

  # A slug change announces the NEW point under a nested tag, so the parent can
  # own the navigation; it is recorded separately from the plain notify.
  def handle_info({{:workspace_settings_saved, :slug_changed}, node, new_point}, socket) do
    {:noreply, assign(socket, :slug_scope, {node, new_point})}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={EvoDashWeb.WorkspaceSettingsComponent}
      id="project-settings-editor"
      dialog?={false}
      point={@point}
      node={@node}
      node_id={@node_id}
      notify={:workspace_settings_saved}
    />
    <output
      :if={@saved_scope}
      id="saved-scope"
      data-node={elem(@saved_scope, 0)}
      data-point={elem(@saved_scope, 1)}
    />
    <output
      :if={@slug_scope}
      id="slug-scope"
      data-node={elem(@slug_scope, 0)}
      data-point={elem(@slug_scope, 1)}
    />
    """
  end
end

defmodule EvoDashWeb.WorkspaceSettingsComponentTest.UnavailablePicker do
  @moduledoc false
  def pick(_reply_to, _picker_id), do: {:error, :unavailable}
end

defmodule EvoDashWeb.WorkspaceSettingsComponentTest do
  # The picker tests temporarily replace an application-wide module.
  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EvoDash.NodeContext
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoDashWeb.WorkspaceSettingsComponent
  alias EvoDashWeb.WorkspaceSettingsComponentTest.{Harness, UnavailablePicker}
  alias EvoGit.VCT

  @editor "#project-settings-editor"
  @async_wait_budget_ms 30_000
  @wait_poll_ms 2

  setup %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("workspace_settings_component_config")
    vct = EvoDash.Test.IsolatedVCT.isolate!(prefix: "workspace_settings_component_vct")
    EvoGit.Config.VersionState.complete_onboarding()
    {:ok, conn: Plug.Test.init_test_session(conn, %{}), vct: vct}
  end

  describe "loading the page's scope" do
    test "loads the display name, description and ordered member roster", %{conn: conn} do
      workspace = workspace!(tmp_root!(), ["alpha", "beta"], description: "Two repos")
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      assert has_element?(view, @editor)
      assert has_element?(view, "#workspace-description-input", "Two repos")
      assert has_element?(view, "[data-workspace-point='#{workspace.point}']")
      assert has_element?(view, "#workspace-member-add")
      assert rendered_member_ids(view) == workspace.member_ids
    end

    test "a disconnected render shows loading without exposing controls" do
      workspace = workspace!(tmp_root!(), ["alpha"])

      html =
        render_component(WorkspaceSettingsComponent,
          id: "project-settings-editor",
          point: workspace.point,
          node: node(),
          node_id: nil
        )

      assert html =~ "Loading workspace…"
      refute html =~ "workspace-details-form"
      refute html =~ workspace.name
    end

    test "an unknown point renders a not-found alert without edit controls", %{conn: conn} do
      view = mount_editor(conn, "vct:///workspaces/does-not-exist")

      await(fn ->
        has_element?(
          view,
          "#workspace-settings-load-error[role=alert]",
          "This workspace no longer exists."
        )
      end)

      refute has_element?(view, "#workspace-details-form")
      refute has_element?(view, "#workspace-member-add")
    end

    test "a repository point does not open the workspace that owns it", %{conn: conn} do
      workspace = workspace!(tmp_root!(), ["alpha"])
      [repo] = workspace.links
      view = mount_editor(conn, repo.point)

      await(fn ->
        has_element?(
          view,
          "#workspace-settings-load-error[role=alert]",
          "This workspace no longer exists."
        )
      end)

      refute has_element?(view, "#workspace-details-form")
    end

    test "a blank point leaves the editor unselected", %{conn: conn} do
      view = mount_editor(conn, " \t")

      assert has_element?(view, "#{@editor} [role=status]", "Select a workspace first.")
      refute has_element?(view, "#workspace-settings-load-error")
      refute has_element?(view, "#workspace-details-form")
    end

    test "an unresolved remote does not fall back to the workspace on the local node", %{
      conn: conn
    } do
      workspace = workspace!(tmp_root!(), ["alpha"])
      view = mount_editor(conn, workspace.point, "remote-node")

      assert has_element?(
               view,
               "#workspace-settings-load-error[role=alert]",
               "The selected node is unavailable."
             )

      refute has_element?(view, "#workspace-details-form")
      refute has_element?(view, "#workspace-member-browse")
      assert rendered_member_ids(view) == []

      select_scope(view, workspace.point)
      await_loaded(view, workspace)
      refute has_element?(view, "#workspace-settings-load-error")
      assert has_element?(view, "#workspace-member-browse")
    end
  end

  describe "saving the details" do
    test "a rename persists, reloads its entry and notifies the page", %{conn: conn} do
      workspace = workspace!(tmp_root!(), ["alpha", "beta"])
      before = persisted_entry(workspace.point)
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      submit_form(view, "#workspace-details-form", %{
        "name" => "Renamed project",
        "description" => "A renamed scope"
      })

      # The draft shows immediately; the parent notification and an enabled
      # fieldset together show that the save and its reload completed.
      await(fn ->
        has_element?(view, "#saved-scope[data-node='#{node()}'][data-point='#{workspace.point}']") and
          has_element?(view, "#{@editor} fieldset:not([disabled]) #workspace-details-form")
      end)

      entry = persisted_entry(workspace.point)
      assert entry.name == "Renamed project"
      assert entry.description == "A renamed scope"
      assert entry.point == before.point
      assert entry.slug == before.slug
      assert Workspace.ordered_member_ids(entry) == Workspace.ordered_member_ids(before)
      assert has_element?(view, "#workspace-name-input[value='Renamed project']")
      assert has_element?(view, "#workspace-description-input", "A renamed scope")
    end

    test "a blank name is rejected without losing the draft or notifying the page", %{conn: conn} do
      workspace = workspace!(tmp_root!(), ["alpha"], description: "Stored description")
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      submit_form(view, "#workspace-details-form", %{
        "name" => "",
        "description" => "Unsaved description"
      })

      await(fn ->
        has_element?(view, "#workspace-settings-error[role=alert]", "Enter a workspace name.")
      end)

      assert has_element?(view, "#workspace-name-input[value='']")
      assert has_element?(view, "#workspace-description-input", "Unsaved description")
      refute has_element?(view, "#saved-scope")

      entry = persisted_entry(workspace.point)
      assert entry.name == workspace.name
      assert entry.description == "Stored description"
    end
  end

  # The slug is the last segment of the `vct:///workspaces/<slug>` point and the
  # store row's primary key, so changing it MOVES the point. The slug RPC is the
  # `:workspace_slug_runner` seam (`Application.put_env/3`), stubbed here in this
  # `async: false` module and restored from the previous value in `on_exit`.
  describe "editing the workspace slug" do
    test "renders the slug field with the current slug", %{conn: conn} do
      workspace = workspace!(tmp_root!(), ["alpha"])
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      entry = persisted_entry(workspace.point)

      assert has_element?(
               view,
               "#workspace-slug-input[name=slug][value='#{entry.slug}']"
             )

      # The read-only point row still shows the FULL point the slug composes.
      assert has_element?(view, "[data-workspace-point='#{workspace.point}']")
      assert render(view) =~ workspace.point
    end

    test "a valid slug change calls the seam and announces the new point", %{conn: conn} do
      test_pid = self()
      workspace = workspace!(tmp_root!(), ["alpha"])
      entry = persisted_entry(workspace.point)
      new_slug = "renamed-" <> Integer.to_string(System.unique_integer([:positive]))
      new_point = "vct:///workspaces/" <> new_slug

      install_slug_runner!(fn node, key, slug ->
        send(test_pid, {:slug_runner_called, node, key, slug})
        {:ok, %{entry | slug: new_slug, point: new_point}}
      end)

      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      submit_form(view, "#workspace-details-form", %{
        "name" => entry.name,
        "description" => entry.description || "",
        "slug" => new_slug
      })

      assert_receive {:slug_runner_called, msg_node, key, ^new_slug}, @async_wait_budget_ms
      assert msg_node == node()
      assert key == workspace.point

      await(fn ->
        has_element?(
          view,
          "#slug-scope[data-node='#{node()}'][data-point='#{new_point}']"
        )
      end)

      # A slug change NEVER sends the plain notify (the old point no longer
      # names the workspace, so the parent navigates instead of reloading).
      refute has_element?(view, "#saved-scope")

      # The component flashed the success line and kept rendering the OLD point;
      # navigating to the new one is the host's job.
      assert editor_flash(view)["info"] == "Workspace slug changed."
      assert has_element?(view, "[data-workspace-point='#{workspace.point}']")
    end

    test "a taken slug renders the localized error and does not navigate", %{conn: conn} do
      test_pid = self()
      workspace = workspace!(tmp_root!(), ["alpha"])
      entry = persisted_entry(workspace.point)
      taken = "already-taken"

      install_slug_runner!(fn _node, _key, slug ->
        send(test_pid, {:slug_runner_called, slug})
        {:error, :slug_taken}
      end)

      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      submit_form(view, "#workspace-details-form", %{
        "name" => entry.name,
        "description" => "",
        "slug" => taken
      })

      assert_receive {:slug_runner_called, ^taken}, @async_wait_budget_ms

      await(fn ->
        has_element?(
          view,
          "#workspace-settings-error[role=alert]",
          "That slug is already in use."
        )
      end)

      # No slug change was announced and the shown point is still the old one.
      refute has_element?(view, "#slug-scope")
      refute has_element?(view, "#saved-scope")
      assert has_element?(view, "[data-workspace-point='#{workspace.point}']")
      assert persisted_entry(workspace.point).point == workspace.point
    end

    test "an invalid slug is refused before any RPC", %{conn: conn} do
      test_pid = self()
      workspace = workspace!(tmp_root!(), ["alpha"])
      entry = persisted_entry(workspace.point)

      install_slug_runner!(fn _node, _key, slug ->
        send(test_pid, {:slug_runner_called, slug})
        {:ok, %{entry | slug: slug, point: "vct:///workspaces/" <> slug}}
      end)

      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)
      invalid_copy = Workspace.error_message(:invalid_slug)

      for invalid <- ["a/b", ".."] do
        submit_form(view, "#workspace-details-form", %{
          "name" => entry.name,
          "description" => "",
          "slug" => invalid
        })

        await(fn ->
          has_element?(view, "#workspace-settings-error[role=alert]", invalid_copy)
        end)

        # The component pre-validates, so no save task (and no slug RPC) ran.
        refute has_element?(view, "#slug-scope")
        refute has_element?(view, "#saved-scope")
        assert has_element?(view, "[data-workspace-point='#{workspace.point}']")
      end

      refute_receive {:slug_runner_called, _slug}, 50
    end

    test "display-name editing still works", %{conn: conn} do
      test_pid = self()
      workspace = workspace!(tmp_root!(), ["alpha"])
      entry = persisted_entry(workspace.point)

      install_slug_runner!(fn _node, _key, slug ->
        send(test_pid, {:slug_runner_called, slug})
        {:error, :slug_taken}
      end)

      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      # No `slug` param: the component keeps the stored slug, so no slug RPC runs.
      submit_form(view, "#workspace-details-form", %{
        "name" => "Renamed by name",
        "description" => entry.description || ""
      })

      await(fn ->
        has_element?(
          view,
          "#saved-scope[data-node='#{node()}'][data-point='#{workspace.point}']"
        )
      end)

      refute_receive {:slug_runner_called, _slug}, 50
      refute has_element?(view, "#slug-scope")
      assert persisted_entry(workspace.point).name == "Renamed by name"
    end

    # The slug rules apply to a slug the user CHANGES, never to the slug a
    # legacy row already carries: a workspace whose display name held a space
    # was minted at `vct:///workspaces/Original label`, and its slug is not a
    # valid VCT segment. A DISPLAY-NAME-only edit must still succeed.
    test "a legacy workspace whose slug has a space still allows a display-name-only edit",
         %{conn: conn} do
      test_pid = self()
      workspace = workspace!(tmp_root!(), ["alpha"], name: "Original label")
      entry = persisted_entry(workspace.point)

      # The legacy point's last segment contains a space, so it is NOT a
      # valid one-segment slug.
      assert entry.point == "vct:///workspaces/Original label"
      assert entry.slug == "Original label"
      refute Workspace.valid_slug?(entry.slug)

      install_slug_runner!(fn _node, _key, slug ->
        send(test_pid, {:slug_runner_called, slug})
        {:error, :slug_taken}
      end)

      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      # ONLY the display name changes: the slug input keeps its SEEDED legacy
      # value, exactly as a browser form submit echoes an untouched input.
      submit_form(view, "#workspace-details-form", %{
        "name" => "Edited display name",
        "description" => entry.description || "",
        "slug" => entry.slug
      })

      # The plain notify proves the save landed on the SAME point (a slug
      # change would announce the nested `:slug_changed` tag instead).
      await(fn ->
        has_element?(view, "#saved-scope[data-node='#{node()}'][data-point='#{workspace.point}']")
      end)

      refute_receive {:slug_runner_called, _slug}, 50
      refute has_element?(view, "#slug-scope")
      # No slug refusal was rendered for an UNCHANGED legacy slug.
      refute has_element?(view, "#workspace-settings-error[role=alert]")

      reloaded = persisted_entry(workspace.point)
      assert reloaded.name == "Edited display name"
      assert reloaded.point == entry.point
      assert reloaded.slug == entry.slug
      assert has_element?(view, "#workspace-name-input[value='Edited display name']")
      assert has_element?(view, "#workspace-slug-input[name=slug][value='#{entry.slug}']")
    end
  end

  describe "member mutations" do
    test "adding a missing directory shows a dismissible error and keeps the input", %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha"])
      missing = Path.join(root, "not-a-directory")
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      submit_form(view, "#workspace-member-add", %{"member" => missing})

      await(fn ->
        has_element?(
          view,
          "#workspace-settings-error[role=alert]",
          "That repository folder does not exist."
        )
      end)

      assert has_element?(view, "#workspace-member-input[value='#{missing}']")
      assert rendered_member_ids(view) == workspace.member_ids

      assert Workspace.ordered_member_ids(persisted_entry(workspace.point)) ==
               workspace.member_ids

      refute has_element?(view, "#saved-scope")

      view |> element("button[phx-click=dismiss_workspace_error]") |> render_click()
      refute has_element?(view, "#workspace-settings-error")
    end

    test "adding a linked repository persists and clears the input", %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha"])
      repo = repo!(root, "beta")
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      submit_form(view, "#workspace-member-add", %{"member" => repo.point})

      await(fn -> length(rendered_member_ids(view)) == 2 end)
      [added_id] = rendered_member_ids(view) -- workspace.member_ids
      expected = workspace.member_ids ++ [added_id]
      assert rendered_member_ids(view) == expected
      assert Workspace.ordered_member_ids(persisted_entry(workspace.point)) == expected
      assert has_element?(view, "#workspace-member-input[value='']")
    end

    test "a member moves one step and the roster re-renders in the new order", %{conn: conn} do
      workspace = workspace!(tmp_root!(), ["alpha", "beta", "gamma"])
      [first, second, third] = workspace.member_ids
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      view
      |> element(
        "button[phx-click=move_workspace_member][phx-value-member-id='#{third}']" <>
          "[phx-value-direction=up]"
      )
      |> render_click()

      expected = [first, third, second]
      await(fn -> rendered_member_ids(view) == expected end)
      assert Workspace.ordered_member_ids(persisted_entry(workspace.point)) == expected
    end

    test "a member is removed and the row disappears", %{conn: conn} do
      workspace = workspace!(tmp_root!(), ["alpha", "beta", "gamma"])
      [first, second, third] = workspace.member_ids
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      view
      |> element("button[phx-click=remove_workspace_member][phx-value-member-id='#{second}']")
      |> render_click()

      await(fn -> rendered_member_ids(view) == [first, third] end)
      assert Workspace.ordered_member_ids(persisted_entry(workspace.point)) == [first, third]
      refute has_element?(view, "[data-workspace-member-id='#{second}']")
    end
  end

  describe "changing scope on the same editor" do
    test "an in-flight load cannot replace the newly selected workspace's roster", %{
      conn: conn,
      vct: vct
    } do
      root = tmp_root!()
      first = workspace!(root, ["alpha", "beta"])
      second = workspace!(root, ["delta"])
      view = mount_editor(conn, nil)

      # Hold the registry so the first scope is still loading when the parent
      # selects the second. Resume it even if a render assertion fails.
      :ok = :sys.suspend(vct)

      try do
        select_scope(view, first.point)
        assert has_element?(view, "#{@editor} [role=status]", "Loading workspace…")
        select_scope(view, second.point)
        assert has_element?(view, "#{@editor} [role=status]", "Loading workspace…")
        refute has_element?(view, "#workspace-details-form")
      after
        :ok = :sys.resume(vct)
      end

      await_loaded(view, second)
      assert has_element?(view, "[data-workspace-point='#{second.point}']")
      assert rendered_member_ids(view) == second.member_ids
      refute has_element?(view, "#workspace-settings-load-error")
    end

    test "switching workspaces drops drafts and errors from the previous scope", %{conn: conn} do
      root = tmp_root!()
      first = workspace!(root, ["alpha"])
      second = workspace!(root, ["beta"], description: "Second description")
      view = mount_editor(conn, first.point)
      await_loaded(view, first)

      view
      |> element("#workspace-details-form")
      |> render_change(%{"name" => "Unsaved name", "description" => "Unsaved description"})

      submit_form(view, "#workspace-member-add", %{"member" => Path.join(root, "missing")})
      await(fn -> has_element?(view, "#workspace-settings-error") end)
      assert has_element?(view, "#workspace-name-input[value='Unsaved name']")

      select_scope(view, second.point)
      await_loaded(view, second)

      assert has_element?(view, "#workspace-description-input", "Second description")
      assert has_element?(view, "#workspace-member-input[value='']")
      assert rendered_member_ids(view) == second.member_ids
      refute has_element?(view, "#workspace-settings-error")
      assert persisted_entry(first.point).name == first.name
    end
  end

  describe "the member-add directory picker" do
    test "a local pick fills the member input without submitting", %{conn: conn} do
      install_picker!(EvoDash.DirectoryPicker.Fake)
      workspace = workspace!(tmp_root!(), ["alpha"])
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      view |> element("#workspace-member-browse") |> render_click()

      await(fn -> has_element?(view, "#workspace-member-input[value='/fake/picked/dir']") end)
      assert rendered_member_ids(view) == workspace.member_ids
      refute has_element?(view, "#saved-scope")
    end

    test "a successful remote load callback renders the roster and manual input without Browse" do
      workspace = workspace!(tmp_root!(), ["alpha", "beta"])
      entry = persisted_entry(workspace.point)

      remote =
        render_loaded_editor(entry, %{
          node: :"workspace-settings-remote@localhost",
          node_id: "remote-node",
          remote: true
        })

      assert Floki.attribute(remote, "[data-workspace-point]", "data-workspace-point") ==
               [workspace.point]

      assert Floki.attribute(remote, "[data-workspace-member-id]", "data-workspace-member-id") ==
               workspace.member_ids

      assert [_] = Floki.find(remote, "#workspace-member-add input#workspace-member-input")
      assert Floki.find(remote, "#workspace-member-browse") == []

      local = render_loaded_editor(entry, %{node: node(), node_id: nil, remote: false})
      assert [_] = Floki.find(local, "#workspace-member-browse[phx-click=pick_member_directory]")
    end

    test "an unavailable picker reports why typing is necessary", %{conn: conn} do
      install_picker!(UnavailablePicker)
      workspace = workspace!(tmp_root!(), ["alpha"])
      view = mount_editor(conn, workspace.point)
      await_loaded(view, workspace)

      view |> element("#workspace-member-browse") |> render_click()

      await(fn ->
        has_element?(view, "#workspace-settings-picker-hint", "file picker is unavailable")
      end)

      assert_push_event(view, "picker_result:workspace_member", %{unavailable: true})
      assert rendered_member_ids(view) == workspace.member_ids
    end
  end

  defp mount_editor(conn, point, node_id \\ nil) do
    {:ok, view, _html} =
      live_isolated(conn, Harness, session: %{"point" => point, "node_id" => node_id})

    view
  end

  # Exercise the component callbacks, not a mounted remote route. The
  # disconnected socket lets update/2 set the load scope without starting RPC.
  defp render_loaded_editor(entry, scope) do
    props = Map.merge(%{id: "project-settings-editor", dialog?: false, point: entry.point}, scope)

    editor_facts = %{
      workspace: entry,
      project_root: Workspace.primary_path(entry),
      project_config: nil,
      worktree_script: nil,
      commands: %{}
    }

    {:ok, socket} = WorkspaceSettingsComponent.mount(%Phoenix.LiveView.Socket{})
    {:ok, socket} = WorkspaceSettingsComponent.update(props, socket)
    assert socket.assigns.loading

    {:noreply, socket} =
      WorkspaceSettingsComponent.handle_async(
        {:load, socket.assigns.generation},
        {:ok, {:ok, {:ok, editor_facts}}},
        socket
      )

    assigns = Map.put(socket.assigns, :myself, %Phoenix.LiveComponent.CID{cid: 1})

    render_component(&WorkspaceSettingsComponent.render/1, assigns)
    |> Floki.parse_document!()
  end

  defp select_scope(view, point) do
    render_click(view, "select_scope", %{"point" => point, "node_id" => nil})
  end

  defp await_loaded(view, workspace) do
    await(fn -> has_element?(view, "#workspace-name-input[value='#{workspace.name}']") end)
  end

  defp submit_form(view, selector, params) do
    form = element(view, selector)
    render_change(form, params)
    render_submit(form, params)
  end

  defp tmp_root! do
    root =
      Path.join(
        System.tmp_dir!(),
        "workspace_settings_component-#{System.pid()}-#{System.unique_integer([:positive])}-" <>
          Integer.to_string(:rand.uniform(4_294_967_296) - 1, 16)
      )

    File.mkdir_p!(root)
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(root) end)
    root
  end

  defp repo!(root, basename) do
    path = Path.join(root, basename)
    File.mkdir_p!(path)
    assert {:ok, link} = VCT.link(path, name: basename)
    link
  end

  defp workspace!(root, basenames, opts \\ []) do
    links = Enum.map(basenames, &repo!(root, &1))

    # The display name doubles as the workspace SLUG in this core, and the new
    # slug rule refuses whitespace — so the default fixture uses a valid
    # one-segment name. Passing an explicit `name` (e.g. a spaced legacy label)
    # mints the historical, not-a-valid-segment slug on purpose.
    name =
      Keyword.get(
        opts,
        :name,
        "settings-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    description = Keyword.get(opts, :description)

    assert {:ok, workspace} =
             VCT.create_workspace(
               name,
               description,
               Enum.map(links, &%{"point" => &1.point}),
               []
             )

    %{
      point: workspace.point,
      name: name,
      links: links,
      member_ids: Workspace.ordered_member_ids(persisted_entry(workspace.point))
    }
  end

  defp persisted_entry(point) do
    Workspace.entry(NodeContext.workspace_entries(node()), point)
  end

  defp rendered_member_ids(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("[data-workspace-member-id]")
    |> Floki.attribute("data-workspace-member-id")
  end

  defp install_picker!(module) do
    original = Application.fetch_env(:evo_dash, :directory_picker_module)
    Application.put_env(:evo_dash, :directory_picker_module, module)

    on_exit(fn ->
      case original do
        {:ok, previous} -> Application.put_env(:evo_dash, :directory_picker_module, previous)
        :error -> Application.delete_env(:evo_dash, :directory_picker_module)
      end
    end)
  end

  # The slug RPC seam is read from app env at CALL time (inside the component's
  # supervised save task), so the stub is installed here in this `async: false`
  # module and restored from its previous value on exit.
  defp install_slug_runner!(fun) do
    original = Application.fetch_env(:evo_dash, :workspace_slug_runner)
    Application.put_env(:evo_dash, :workspace_slug_runner, fun)

    on_exit(fn ->
      case original do
        {:ok, previous} -> Application.put_env(:evo_dash, :workspace_slug_runner, previous)
        :error -> Application.delete_env(:evo_dash, :workspace_slug_runner)
      end
    end)
  end

  # The LiveComponent's OWN flash assign (a component's flash is not copied to
  # its parent unless the component itself navigates).
  defp editor_flash(view) do
    %{components: {cids, _ids, _uuids}} = :sys.get_state(view.pid, @async_wait_budget_ms)

    assigns =
      Enum.find_value(cids, %{}, fn {_cid, {_module, id, assigns, _private, _prints}} ->
        if id == "project-settings-editor", do: assigns
      end)

    Map.get(assigns, :flash, %{})
  end

  defp await(fun) do
    deadline = System.monotonic_time(:millisecond) + @async_wait_budget_ms
    poll_until(fun, deadline)
  end

  defp poll_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk(
          "timed out after #{@async_wait_budget_ms} ms waiting for the workspace settings editor"
        )

      true ->
        Process.sleep(@wait_poll_ms)
        poll_until(fun, deadline)
    end
  end
end
