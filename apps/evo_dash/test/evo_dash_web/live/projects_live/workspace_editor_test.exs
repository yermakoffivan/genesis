defmodule EvoDashWeb.ProjectsLive.WorkspaceEditorTest do
  @moduledoc """
  Mounted coverage of the URL-owned Workspace Settings editor. Forms and member
  controls target the real LiveComponent; mutations run against a private VCT,
  and async results are checked against both the rendered editor and the store.
  """
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias EvoDash.NodeContext
  alias EvoDash.Test.SettingsAwait
  alias EvoDashWeb.ProjectComponents.Workspace, as: WorkspaceView
  alias EvoDashWeb.ProjectsLive.{Workspace, WorkspaceEdit}
  alias EvoGit.VCT

  @editor_id "project-settings-editor"
  @editor "##{@editor_id}"
  @details "#{@editor} #workspace-details-form"
  @member_add "#{@editor} #workspace-member-add"
  @error "#{@editor} #workspace-settings-error[role=alert]"
  @overview "#workbench-project-overview"
  @wait_ms 30_000

  setup %{conn: conn} do
    root = EvoDash.Test.ConfigDir.isolate!("workspace_editor_config")
    vct = EvoDash.Test.IsolatedVCT.isolate!(prefix: "workspace_editor_vct")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.ActiveTasks.invalidate(nil, node())
    {:ok, conn: Plug.Test.init_test_session(conn, %{}), root: root, vct: vct}
  end

  describe "settings page navigation and scope" do
    test "the detached sidebar's Settings links patch into the routed editor", %{
      conn: conn,
      root: root
    } do
      {point, _} = workspace!(root, ["alpha"])
      conn = get(conn, ~p"/projects?#{%{project: point}}")
      tree = conn |> html_response(200) |> Floki.parse_document!()
      assert [sidebar] = Floki.find(tree, "#workbench-shell #workbench-projects")

      header_href = settings_patch_href(sidebar, "a#workbench-project-settings", point)

      row_href =
        settings_patch_href(
          sidebar,
          "[data-workbench-project-row] a.workbench-project-edit",
          point
        )

      assert header_href == row_href

      # LiveViewTest connects to the routed page, not its sibling shell. Check
      # the shell's emitted link above, then exercise that URL on the page.
      {:ok, view, _} = live(conn)
      assert view.module == EvoDashWeb.ProjectsLive
      refute has_element?(view, @editor)
      render_patch(view, row_href)
      assert_patch(view, row_href, @wait_ms)
      await_editor(view, point)
    end

    test "the composer Settings link edits its own project and the overview shows the save", %{
      conn: conn,
      root: root
    } do
      {point, _} = workspace!(root, ["alpha", "beta"])
      {other_point, _} = workspace!(root, ["other"])
      before = persisted_entry(point)
      other_before = persisted_entry(other_point)

      {:ok, view, _} = live(conn, ~p"/projects?#{%{project: point, wb_task: "1"}}")
      refute has_element?(view, @editor)

      settings_link = "a#task-project-settings[data-phx-link=patch]"

      wait_until("the composer offers Workspace Settings", fn ->
        has_element?(view, settings_link, "Workspace Settings")
      end)

      view |> element(settings_link) |> render_click()
      assert_patch(view, settings_path(point, %{}), @wait_ms)
      await_editor(view, point)
      refute has_element?(view, @overview)
      refute has_element?(view, "#workbench-task-composer")
      refute has_element?(view, "#workspace-settings-inline, #workspace-settings-dialog")
      assert has_element?(view, "#{@editor} [data-workspace-point]", point)
      assert has_element?(view, ~s{#{@editor} #workspace-name-input[value="#{before.name}"]})

      submit_details(view, "Renamed project", "Renamed from Settings")
      await_settled(view, point, &(&1.name == "Renamed project"))

      assert persisted_entry(point) == %{
               before
               | name: "Renamed project",
                 description: "Renamed from Settings"
             }

      assert persisted_entry(other_point) == other_before
      assert has_element?(view, ~s{#{@editor} #workspace-name-input[value="Renamed project"]})

      # Leave with an error still visible to prove it was local to this page.
      submit_details(view, "   ", "This draft must not leak")
      await_error(view, :invalid_name)
      render_patch(view, ~p"/projects?#{%{project: point}}")

      wait_until("the overview shows the renamed project", fn ->
        has_element?(view, "#{@overview} #overview-title", "Renamed project")
      end)

      assert has_element?(view, "#{@overview} [data-overview-point]", point)

      assert has_element?(
               view,
               "#{@overview} [data-overview-description]",
               "Renamed from Settings"
             )

      refute has_element?(
               view,
               "#{@editor}, #workspace-details-form, #workspace-settings-error, #workspace-settings-load-error"
             )

      refute render(view) =~ "Enter a workspace name."
      refute render(view) =~ "This draft must not leak"
    end

    test "a direct URL with node=local edits only the selected entry", %{conn: conn, root: root} do
      {point, _} = workspace!(root, ["alpha"])
      {other_point, _} = workspace!(root, ["more-recent"])
      before = persisted_entry(point)
      other_before = persisted_entry(other_point)
      view = mount_editor(conn, point, %{node: "local"})

      assert editor_assigns(view).node == node()

      submit_details(view, before.name, "Two repos, one scope.")
      await_settled(view, point, &(&1.description == "Two repos, one scope."))

      assert persisted_entry(point) == %{before | description: "Two repos, one scope."}
      assert persisted_entry(other_point) == other_before

      assert has_element?(
               view,
               "#{@editor} #workspace-description-input",
               "Two repos, one scope."
             )
    end

    test "an unknown node hides local workspace facts and discards the local draft", %{
      conn: conn,
      root: root
    } do
      {point, _} = workspace!(root, ["local-repository"])
      before = persisted_entry(point)
      # No registered target or connection attempt is needed to exercise the gate.
      unknown_node = "missing-settings-target-#{System.unique_integer([:positive])}"
      local_path = settings_path(point, %{node: "local"})
      view = mount_editor(conn, point, %{node: "local"})
      draft = "Draft on local only"
      render_change(element(view, @details), %{"name" => draft, "description" => ""})
      assert has_element?(view, ~s{#{@editor} #workspace-name-input[value="#{draft}"]})

      remote_path = settings_path(point, %{node: unknown_node})
      render_patch(view, remote_path)
      assert_patch(view, remote_path, @wait_ms)
      assert has_element?(view, ~s{#project-settings-root[data-node-id="#{unknown_node}"]})

      assert has_element?(
               view,
               "#project-settings-root [role=alert]",
               "Cannot connect to #{unknown_node}"
             )

      refute has_element?(view, @editor)

      render_patch(view, local_path)
      await_editor(view, point)
      assert has_element?(view, ~s{#{@editor} #workspace-name-input[value="#{before.name}"]})
      assert persisted_entry(point) == before
    end
  end

  test "Settings reads genesis.toml and Dev Commands from the primary repository only", %{
    conn: conn,
    root: root
  } do
    {point, [primary, secondary]} = workspace!(root, ["z-primary", "a-secondary"])

    File.write!(Path.join(primary.path, "genesis.toml"), """
    [commands]
    test = "mix test"
    format = "mix format"
    """)

    File.write!(Path.join(secondary.path, "genesis.toml"), """
    [commands]
    audit = "echo secondary-only"
    format = "echo secondary-format"
    """)

    view = mount_editor(conn, point, %{node: "local"})
    config = "#{@editor} #project-primary-repo-config"
    assert has_element?(view, config, "genesis.toml found — using project settings")
    assert has_element?(view, ~s{#{config} dd[title="#{primary.path}"]}, primary.path)
    refute has_element?(view, ~s{#{config} dd[title="#{secondary.path}"]})

    rows =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.find("#{@editor} #project-dev-commands li")

    assert Enum.map(rows, fn row ->
             assert [button] = Floki.find(row, "button[phx-click=run_command][phx-target]")
             assert Floki.text(button) =~ "Run"
             assert [name] = Floki.attribute(button, "phx-value-command")
             assert [_, command] = Floki.find(row, "p")
             {name, String.trim(Floki.text(command))}
           end) == [{"format", "mix format"}, {"test", "mix test"}]
  end

  test "Settings keeps the primary Project Root and uses global defaults without genesis.toml", %{
    conn: conn,
    root: root
  } do
    {point, [primary, _secondary]} = workspace!(root, ["z-primary", "a-secondary"])
    assert {:error, :enoent} = File.stat(Path.join(primary.path, "genesis.toml"))

    view = mount_editor(conn, point, %{node: "local"})
    config = "#{@editor} #project-primary-repo-config"
    assert has_element?(view, config, "No genesis.toml — using global defaults")
    assert has_element?(view, "#{config} dt", "Project Root")

    doc = view |> render() |> Floki.parse_document!()
    assert [project_root] = Floki.find(doc, "#{config} dd[title]")
    assert String.trim(Floki.text(project_root)) == primary.path

    refute has_element?(
             view,
             "#{@editor} #project-dev-commands, #{@editor} [phx-click=run_command]"
           )
  end

  test "a blank name writes neither field and keeps both drafts", %{conn: conn, root: root} do
    {point, _} = workspace!(root, ["alpha"])
    before = persisted_entry(point)
    view = mount_editor(conn, point)

    submit_details(view, "   ", "nope")
    await_error(view, :invalid_name)

    assert {:error, :invalid_name} =
             WorkspaceEdit.save_details(node(), point, "   ", "nope", before.name)

    assert Workspace.error_message(:invalid_name) == "Enter a workspace name."
    assert persisted_entry(point) == before
    assert has_element?(view, ~s{#{@editor} #workspace-name-input[value="   "]})
    assert has_element?(view, "#{@editor} #workspace-description-input", "nope")
  end

  describe "adding a repository" do
    test "an absolute directory registers a project link and appends a plain member", %{
      conn: conn,
      root: root
    } do
      {point, _} = workspace!(root, ["alpha", "beta"])
      before = persisted_entry(point)
      new_path = repo_dir!(root, "gamma")
      view = mount_editor(conn, point)

      assert_editor_members(view, 2)
      submit_member(view, new_path)
      await_settled(view, point, &(length(WorkspaceView.members(&1)) == 3))

      entry = persisted_entry(point)
      last = List.last(entry.members)
      assert last.path == new_path
      assert last.role == "member"
      assert ordered_member_ids(entry) == ordered_member_ids(before) ++ [last.id]
      assert last.point =~ "vct:///projects/"
      assert {:ok, _link} = VCT.resolve(last.point)
      assert has_element?(view, member_row(last.id))
      assert has_element?(view, ~s{#{@editor} #workspace-member-input[value=""]})
      assert_editor_members(view, 3)
    end

    test "a project point appends the linked repository", %{conn: conn, root: root} do
      {point, _} = workspace!(root, ["alpha"])
      before = persisted_entry(point)
      other = repo!(root, "delta")
      view = mount_editor(conn, point)

      submit_member(view, other.point)
      await_settled(view, point, &(length(WorkspaceView.members(&1)) == 2))

      entry = persisted_entry(point)
      [_, last] = entry.members
      assert last.point == other.point
      assert last.path == other.path
      assert last.role == "member"
      assert ordered_member_ids(entry) == ordered_member_ids(before) ++ [last.id]
    end

    test "duplicate identities are refused by path and by point, regardless of the stored ref", %{
      conn: conn,
      root: root
    } do
      # An add-by-path stores both the point and the path. Neither spelling of
      # that repository should add/reorder a row or clear the rejected draft.
      {point, [alpha, _]} = workspace!(root, ["alpha", "beta"], path_refs?: true)
      view = mount_editor(conn, point)

      for value <- [alpha.path, alpha.point],
          do: assert_add_refused(view, point, value, :member_exists)

      {point_only, [gamma]} = workspace!(root, ["gamma"])
      other_view = mount_editor(conn, point_only)
      assert_add_refused(other_view, point_only, gamma.path, :member_exists)
    end

    test "an absolute path that is not a directory does not create a project link", %{
      conn: conn,
      root: root
    } do
      {point, _} = workspace!(root, ["alpha"])
      missing = Path.join(root, "not-a-directory")
      view = mount_editor(conn, point)

      assert {:ok, %{"path" => ^missing}} = Workspace.member_ref(missing, node())
      assert_add_refused(view, point, missing, :repository_not_found)
      refute Enum.any?(NodeContext.projects(node()), &(Map.get(&1, :path) == missing))
      refute Workspace.error_message(:repository_not_found) == Workspace.error_message(:not_found)
    end

    test "a nested workspace point and a relative path are both refused", %{
      conn: conn,
      root: root
    } do
      {point, _} = workspace!(root, ["alpha"])
      {other_point, _} = workspace!(root, ["outer"])
      other_before = persisted_entry(other_point)
      view = mount_editor(conn, point)

      assert_add_refused(view, point, other_point, :member_is_workspace)
      assert_add_refused(view, point, "repos/alpha", :invalid_member)
      assert persisted_entry(other_point) == other_before
    end
  end

  describe "removing repositories" do
    test "removing a plain member keeps the remaining order and roles", %{conn: conn, root: root} do
      {point, _} = workspace!(root, ["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = persisted_entry(point).members
      view = mount_editor(conn, point)

      assert_editor_members(view, 3)
      view |> element(remove_button(beta.id)) |> render_click()
      await_settled(view, point, &(ordered_member_ids(&1) == [alpha.id, gamma.id]))

      assert member_roles(persisted_entry(point)) == [{alpha.id, "primary"}, {gamma.id, "member"}]
      refute has_element?(view, member_row(beta.id))
      assert_editor_members(view, 2)
    end

    test "removing the primary promotes the first survivor", %{conn: conn, root: root} do
      {point, _} = workspace!(root, ["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = persisted_entry(point).members
      view = mount_editor(conn, point)

      view |> element(remove_button(alpha.id)) |> render_click()
      await_settled(view, point, &(ordered_member_ids(&1) == [beta.id, gamma.id]))

      assert member_roles(persisted_entry(point)) == [{beta.id, "primary"}, {gamma.id, "member"}]
      assert has_element?(view, member_row(beta.id) <> " span", "Primary")
      assert has_element?(view, member_row(gamma.id) <> " span", "Member")
    end

    test "the server refuses to remove the last member even if the disabled control is bypassed",
         %{
           conn: conn,
           root: root
         } do
      {point, _} = workspace!(root, ["alpha", "beta"])
      [alpha, beta] = persisted_entry(point).members
      view = mount_editor(conn, point)

      view |> element(remove_button(beta.id)) |> render_click()
      await_settled(view, point, &(ordered_member_ids(&1) == [alpha.id]))
      before = persisted_entry(point)
      assert has_element?(view, move_button(alpha.id, "up") <> "[disabled]")
      assert has_element?(view, move_button(alpha.id, "down") <> "[disabled]")
      assert has_element?(view, remove_button(alpha.id) <> "[disabled]")

      view
      |> with_target(@editor)
      |> render_click("remove_workspace_member", %{"member-id" => alpha.id})

      await_error(view, :last_member)

      assert {:error, :last_member} = NodeContext.remove_workspace_member(node(), point, alpha.id)
      assert Workspace.error_message(:last_member) == "A workspace needs at least one repository."
      assert persisted_entry(point) == before
    end
  end

  describe "reordering repositories" do
    test "move down and up reorders the persisted members and assigns roles by position", %{
      conn: conn,
      root: root
    } do
      {point, _} = workspace!(root, ["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = persisted_entry(point).members
      view = mount_editor(conn, point)

      view |> element(move_button(alpha.id, "down")) |> render_click()
      await_settled(view, point, &(ordered_member_ids(&1) == [beta.id, alpha.id, gamma.id]))

      assert member_roles(persisted_entry(point)) == [
               {beta.id, "primary"},
               {alpha.id, "member"},
               {gamma.id, "member"}
             ]

      assert has_element?(view, member_row(beta.id) <> " span", "Primary")
      assert has_element?(view, member_row(alpha.id) <> " span", "Member")

      view |> element(move_button(gamma.id, "up")) |> render_click()
      await_settled(view, point, &(ordered_member_ids(&1) == [beta.id, gamma.id, alpha.id]))
      assert ordered_member_ids(persisted_entry(point)) == [beta.id, gamma.id, alpha.id]
      assert has_element?(view, move_button(beta.id, "up") <> "[disabled]")
      assert has_element?(view, move_button(alpha.id, "down") <> "[disabled]")
      assert_editor_members(view, 3)
    end

    test "moves clamped at either end do not write", %{conn: conn, root: root} do
      {point, _} = workspace!(root, ["alpha", "beta", "gamma"])
      before = persisted_entry(point)
      [alpha, _, gamma] = ids = ordered_member_ids(before)
      view = mount_editor(conn, point)

      for {id, direction} <- [{alpha, "up"}, {gamma, "down"}] do
        assert {:ok, nil} = WorkspaceEdit.move_member(node(), point, id, direction, ids)

        view
        |> with_target(@editor)
        |> render_click("move_workspace_member", %{"member-id" => id, "direction" => direction})

        await_settled(view, point, &(ordered_member_ids(&1) == ids))
        refute has_element?(view, @error)
        assert persisted_entry(point) == before
      end

      assert {:ok, nil} = WorkspaceEdit.move_member(node(), point, "no-such-member", "up", ids)
      assert {:ok, nil} = WorkspaceEdit.move_member(node(), point, alpha, "up", [])
    end
  end

  test "a missing repository is shown as unavailable instead of an actionable member row", %{
    conn: conn,
    root: root
  } do
    ghost_point = "vct:///projects/ghost-#{System.unique_integer([:positive])}"
    {point, [primary]} = workspace!(root, ["alpha"], extra_refs: [%{"point" => ghost_point}])
    view = mount_editor(conn, point)
    entry = persisted_entry(point)

    assert [member] = entry.members
    assert member.point == primary.point
    assert [missing] = WorkspaceView.missing(entry)
    assert WorkspaceView.ref_string(missing) == ghost_point

    missing_row = ~s{#{@editor} [data-workspace-missing="#{ghost_point}"]}
    assert has_element?(view, missing_row, "Repository unavailable")
    refute has_element?(view, missing_row <> " button, " <> missing_row <> " [phx-click]")
    assert has_element?(view, member_row(member.id) <> " span", "Primary")
    assert has_element?(view, remove_button(member.id))
  end

  test "a workspace with only unresolved refs loads an empty roster and keeps Add usable", %{
    conn: conn,
    root: root,
    vct: vct
  } do
    {inner_point, [_]} = workspace!(root, ["inner"])
    point = "vct:///workspaces/legacy"
    refs = [%{"point" => "vct:///projects/never-linked"}, %{"point" => inner_point}]

    # The public creator refuses workspace refs. Seed a legacy row in this
    # test's private store and restart its VCT so the real loader reads it.
    %{store: store} = :sys.get_state(vct)
    {:dictionary, dictionary} = Process.info(Process.whereis(vct), :dictionary)
    [supervisor | _] = Keyword.fetch!(dictionary, :"$ancestors")
    legacy = %{VCT.Link.new(point, nil, kind: "workspace", name: "Legacy") | members: refs}

    assert :ok = Supervisor.terminate_child(supervisor, vct)

    assert :ok =
             EvoGit.Store.save_vct_links(
               store,
               EvoGit.Store.list_vct_links(store) ++ [VCT.Link.to_map(legacy)]
             )

    assert {:ok, _pid} = Supervisor.restart_child(supervisor, vct)

    assert {:ok, %{members: [], nested: [%{"point" => ^inner_point}]}} =
             VCT.workspace_entries(point, [])

    view = mount_editor(conn, point)
    nested_row = ~s{#{@editor} [data-workspace-missing="#{inner_point}"]}

    refute has_element?(view, "#{@editor} #project-workspace-details [role=status]")
    assert has_element?(view, "#{@editor} #workspace-no-members", "No repositories yet")
    assert has_element?(view, nested_row, "Repository unavailable")
    assert_editor_members(view, 0)
    assert has_element?(view, "#{@member_add} #workspace-member-input:not([disabled])")
    assert has_element?(view, "#{@member_add} button[type=submit]:not([disabled])")
  end

  defp repo_dir!(root, name) do
    path = Path.join(root, name)
    File.mkdir_p!(path)
    path
  end

  defp repo!(root, name) do
    assert {:ok, link} = VCT.link(repo_dir!(root, name), name: name)
    link
  end

  defp workspace!(root, names, opts \\ []) do
    links = Enum.map(names, &repo!(root, &1))

    refs =
      Enum.map(links, fn link ->
        ref = %{"point" => link.point}
        if opts[:path_refs?], do: Map.put(ref, "path", link.path), else: ref
      end) ++ Keyword.get(opts, :extra_refs, [])

    # The display name doubles as the workspace SLUG in this core, so it must be
    # a valid one-segment value (the slug rule refuses whitespace).
    name = "editor-" <> Integer.to_string(System.unique_integer([:positive]))
    assert {:ok, workspace} = VCT.create_workspace(name, nil, refs, [])
    {workspace.point, links}
  end

  defp settings_path(point, params),
    do: ~p"/projects/settings?#{Map.put(params, :project, point)}"

  defp settings_patch_href(sidebar, selector, point) do
    assert [link] = Floki.find(sidebar, ~s(#{selector}[data-workbench-project-point="#{point}"]))
    assert Floki.attribute(link, "data-phx-link") == ["patch"]
    assert [href] = Floki.attribute(link, "href")
    assert %URI{path: "/projects/settings", query: query} = URI.parse(href)
    assert URI.decode_query(query) == %{"project" => point}
    href
  end

  defp mount_editor(conn, point, params \\ %{}) do
    {:ok, view, _} = live(conn, settings_path(point, params))
    await_editor(view, point)
    view
  end

  defp await_editor(view, point) do
    assert page_assigns(view).live_action == :settings
    SettingsAwait.await_rendered(view, ~s{#{@editor} [data-workspace-point="#{point}"]})
  end

  defp submit_details(view, name, description),
    do: submit_form(view, @details, %{"name" => name, "description" => description})

  defp submit_member(view, value), do: submit_form(view, @member_add, %{"member" => value})

  defp submit_form(view, selector, params) do
    form = element(view, selector)
    render_change(form, params)
    render_submit(form, params)
  end

  defp member_row(id), do: ~s{#{@editor} [data-workspace-member-id="#{id}"]}
  defp remove_button(id), do: member_row(id) <> " button[phx-click=remove_workspace_member]"

  defp move_button(id, direction),
    do: member_row(id) <> ~s{ button[phx-value-direction="#{direction}"]}

  defp persisted_entry(point), do: Workspace.entry(NodeContext.workspace_entries(node()), point)
  defp ordered_member_ids(entry), do: Workspace.ordered_member_ids(entry)
  defp member_roles(entry), do: Enum.map(entry.members, &{&1.id, &1.role})

  defp page_assigns(view), do: :sys.get_state(view.pid, @wait_ms).socket.assigns

  defp editor_assigns(view) do
    %{components: {cids, _ids, _uuids}} = :sys.get_state(view.pid, @wait_ms)

    Enum.find_value(cids, %{}, fn {_cid, {_module, id, assigns, _private, _prints}} ->
      if id == @editor_id, do: assigns
    end)
  end

  defp await_settled(view, point, predicate) do
    wait_until("the editor finishes saving and reloading #{point}", fn ->
      case editor_assigns(view) do
        %{saving: nil, loading: false, workspace: %{point: ^point} = entry} -> predicate.(entry)
        _ -> false
      end
    end)
  end

  defp assert_add_refused(view, point, value, reason) do
    before = persisted_entry(point)
    submit_member(view, value)
    await_error(view, reason)

    assert {:error, ^reason} = WorkspaceEdit.add_member(node(), point, value)
    assert persisted_entry(point) == before
    assert has_element?(view, ~s{#{@editor} #workspace-member-input[value="#{value}"]})
  end

  defp await_error(view, reason) do
    message = Workspace.error_message(reason)

    wait_until("the editor shows #{inspect(message)}", fn ->
      has_element?(view, @error, message)
    end)
  end

  defp assert_editor_members(view, count) do
    assert view
           |> render()
           |> Floki.parse_document!()
           |> Floki.find("#{@editor} [data-workspace-member-id]")
           |> length() == count
  end

  defp wait_until(description, fun) do
    poll_until(description, fun, System.monotonic_time(:millisecond) + @wait_ms)
  end

  defp poll_until(description, fun, deadline) do
    case fun.() do
      result when result not in [false, nil] ->
        result

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("timed out waiting until #{description}")
        end

        Process.sleep(5)
        poll_until(description, fun, deadline)
    end
  end
end
