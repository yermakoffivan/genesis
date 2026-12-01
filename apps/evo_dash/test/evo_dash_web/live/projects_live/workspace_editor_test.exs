defmodule EvoDashWeb.ProjectsLive.WorkspaceEditorTest do
  @moduledoc """
  The MOUNTED half of the phase-2 WORKSPACE-AS-PROJECT surface: the Project
  Settings workspace editor (`docs/workspace-model.md` §1/§2) as it renders on
  the /projects page — inside the task composer's Project Settings disclosure
  (`#workspace-settings-inline`) and inside the GLOBAL settings dialog
  (`#workspace-settings-dialog`) opened from a sidebar project row.

  A project IS a workspace, so the editor manages ONE workspace: the editable
  display `name` and `description` next to the PERMANENT `vct:///workspaces/<slug>`
  point, and the ORDERED member repository roster (first = primary) with
  move / remove / add controls.

  The editor is NO LONGER page state: `EvoDashWeb.WorkspaceSettingsComponent`
  owns the whole state machine, so every event is driven at the COMPONENT (the
  element's own `phx-target`, or `with_target/2`), every written draft and every
  flash is read from the component's own assigns, and the page only follows
  through its `{:workspace_settings_saved, …}` / `{:vct_updated, node}`
  refreshes (the sidebar rows, the loaded roster, the active display name).

  Every fixture is REAL and private: `EvoDash.Test.IsolatedVCT.isolate!/1`
  boots one `EvoGit.VCT` over its own store for the test, the repositories are
  real directories under a unique temp root, and every assertion reads either
  the PERSISTED entry (`EvoDash.NodeContext.workspace_entries/1`) or the
  rendered markup of this test's own page.

  Every editor write is OFF-PROCESS (`start_async` → `WorkspaceEdit` →
  `NodeContext`), so a test never asserts straight after a click: it first
  polls the component's `saving` marker back to nil AND the reloaded entries to
  the expected shape (`await_settled/4`).

  The pure half (palette rows, `Workspace.*/1` math, `error_message/1`) lives in
  `workspaces_test.exs`.
  """
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias EvoDash.NodeContext
  alias EvoDashWeb.ProjectComponents
  alias EvoDashWeb.ProjectComponents.Workspace, as: WorkspaceView
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoDashWeb.ProjectsLive.WorkspaceEdit
  alias EvoGit.VCT

  # The two mounts of ONE component: the composer's inline editor and the
  # global dialog the sidebar rows open.
  @inline "#workspace-settings-inline"
  @inline_id "workspace-settings-inline"
  @dialog "#workspace-settings-dialog"
  @dialog_id "workspace-settings-dialog"

  @async_wait_budget_ms 30_000
  @assigns_timeout_ms 30_000
  @wait_poll_ms 2

  setup %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("workspace_editor_config")
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "workspace_editor_vct")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.ActiveTasks.invalidate(nil, node())
    {:ok, conn: Plug.Test.init_test_session(conn, %{})}
  end

  describe "the workspace details form (#workspace-details-form)" do
    test "a rename keeps the point, the slug and the stored member order", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta"])
      before = persisted_entry(point)
      view = mount_editor(conn, point)

      submit_details(view, "Renamed project", "A renamed scope")

      await_settled(view, point, &(WorkspaceView.name(&1) == "Renamed project"))

      entry = persisted_entry(point)

      # The display name changed …
      assert entry.name == "Renamed project"
      # … and NOTHING else about the identity did.
      assert entry.point == before.point
      assert entry.slug == before.slug
      assert entry.point == point
      assert ordered_member_ids(entry) == ordered_member_ids(before)

      # The rendered editor keeps showing the permanent point and the new name.
      assert has_element?(view, "#{@inline} #workspace-name-input[value='Renamed project']")
      assert has_element?(view, ~s{#{@inline} [data-workspace-point="#{point}"]})
      assert has_element?(view, "#{@inline} [data-workspace-point]", point)
    end

    test "a description-only save persists the description", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha"])
      before = persisted_entry(point)
      view = mount_editor(conn, point)

      submit_details(view, WorkspaceView.name(before), "Two repos, one scope.")

      await_settled(
        view,
        point,
        &(WorkspaceView.description(&1) == "Two repos, one scope.")
      )

      entry = persisted_entry(point)
      assert entry.description == "Two repos, one scope."
      # The name (and therefore the point/slug) is untouched by a description edit.
      assert entry.name == before.name
      assert entry.point == point

      assert has_element?(
               view,
               "#{@inline} #workspace-description-input",
               "Two repos, one scope."
             )
    end

    test "a blank name is refused: neither the name nor the description is written", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha"])
      before = persisted_entry(point)
      view = mount_editor(conn, point)

      submit_details(view, "   ", "nope")

      # The settle of the REFUSED write: the reloaded rosters still name the
      # project by its stored name (the blank draft never became state).
      await_settled(view, point, &(WorkspaceView.name(&1) == before.name))

      # The blank name is validated BEFORE any core write, so the description of
      # the same submit never lands either: nothing about the entry changed.
      entry = persisted_entry(point)
      assert entry.name == before.name
      assert entry.description == before.description
      assert entry.point == point
      assert ordered_member_ids(entry) == ordered_member_ids(before)

      # The copy the editor maps for a blank name …
      assert Workspace.error_message(:invalid_name) == "Enter a project name."

      # … and the reason its own off-process boundary answers for that input.
      assert {:error, :invalid_name} =
               WorkspaceEdit.save_details(
                 node(),
                 point,
                 "   ",
                 "nope",
                 WorkspaceView.name(before)
               )

      # The refusal REACHES the editor: its `handle_async(:save, …)` error arm
      # unwraps ONE level of the `SafeCall` payload
      # (`{:ok, {:error, :invalid_name}}`) and flashes the mapped line.
      await_error(view, "Enter a project name.")
      assert flash_error(view, @inline_id) == "Enter a project name."

      # … and BOTH drafts stay in the editor for the user to correct, instead
      # of snapping back to the persisted values.
      editor = component_assigns(view, @inline_id)
      assert editor[:name_input] == "   "
      assert editor[:description_input] == "nope"
      assert has_element?(view, "#{@inline} #workspace-description-input", "nope")
    end
  end

  describe "adding a member repository (#workspace-member-add)" do
    test "an absolute directory path becomes the LAST member, as a plain member", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta"])
      before = persisted_entry(point)
      new_path = Path.join(root, "gamma")
      File.mkdir_p!(new_path)

      view = mount_editor(conn, point)

      submit_member(view, new_path)

      await_settled(
        view,
        point,
        &(length(WorkspaceView.members(&1)) == length(WorkspaceView.members(before)) + 1)
      )

      entry = persisted_entry(point)
      members = WorkspaceView.members(entry)

      assert length(members) == length(WorkspaceView.members(before)) + 1

      # Appended, never inserted, and never promoted over the primary.
      last = List.last(members)
      assert last.path == new_path
      assert WorkspaceView.member_role(last) == "member"
      assert ordered_member_ids(entry) == ordered_member_ids(before) ++ [last.id]

      # The path is registered as its own project link while being added.
      assert last.point =~ "vct:///projects/"
      assert {:ok, _link} = VCT.resolve(last.point)

      # The editor re-renders with the new row and the input is cleared.
      assert has_element?(view, ~s{#{@inline} [data-workspace-member-id="#{last.id}"]})
      assert has_element?(view, "#{@inline} #workspace-member-input[value='']")
    end

    test "a project point adds that linked repository", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha"])
      before = persisted_entry(point)
      other = repo!(root, "delta")

      view = mount_editor(conn, point)

      submit_member(view, other.point)

      await_settled(
        view,
        point,
        &(length(WorkspaceView.members(&1)) == length(WorkspaceView.members(before)) + 1)
      )

      entry = persisted_entry(point)
      last = entry |> WorkspaceView.members() |> List.last()

      assert last.point == other.point
      # The member resolves through the link, so it carries the real OS path.
      assert last.path == other.path
      assert WorkspaceView.member_role(last) == "member"
    end

    test "adding a repository that is already a member is refused and writes nothing", %{
      conn: conn
    } do
      root = tmp_root!()
      # The click-time add persists a ref carrying BOTH the point and the OS
      # path; the core resolves it to the same repository as the absolute path
      # submitted below.
      {point, [alpha | _rest]} = workspace_with_path_refs!(root, ["alpha", "beta"])
      before = persisted_entry(point)
      view = mount_editor(conn, point)

      submit_member(view, alpha.path)

      await_settled(
        view,
        point,
        &(ordered_member_ids(&1) == ordered_member_ids(before))
      )

      # The off-process add boundary answers the CORE's own refusal …
      assert {:error, :member_exists} = WorkspaceEdit.add_member(node(), point, alpha.path)

      # … and neither attempt touched the stored roster (no duplicate row, no
      # re-ordering, no role change).
      entry = persisted_entry(point)
      assert ordered_member_ids(entry) == ordered_member_ids(before)
      assert member_roles(entry) == member_roles(before)

      # The line the editor maps for that refusal.
      assert Workspace.error_message(:member_exists) ==
               "That repository is already part of this project."

      # The refusal REACHES the editor: its `handle_async(:save, …)` error arm
      # unwraps ONE level of the `SafeCall` payload
      # (`{:ok, {:error, :member_exists}}`) and flashes the mapped line …
      await_error(view, "That repository is already part of this project.")
      assert flash_error(view, @inline_id) == "That repository is already part of this project."

      # … and the typed value STAYS in the editor so it can be corrected and
      # resubmitted (only a successful add clears the member draft).
      assert component_assigns(view, @inline_id)[:member_input] == alpha.path
      assert has_element?(view, "#{@inline} #workspace-member-input[value='#{alpha.path}']")
    end

    test "a repository that is already a member is refused by its PROJECT POINT and by its absolute path",
         %{conn: conn} do
      root = tmp_root!()
      # The stored refs carry BOTH the point and the OS path (the shape a
      # click-time add-by-path persists).
      {point, [alpha | _rest]} = workspace_with_path_refs!(root, ["alpha", "beta"])
      before = persisted_entry(point)
      view = mount_editor(conn, point)

      # The add form advertises `vct:///projects/…` as a valid value, and this
      # point names the SAME repository the stored ref already covers: the core
      # resolves both refs by repository identity, so it refuses the duplicate
      # instead of minting a second member row.
      submit_member(view, alpha.point)

      await_settled(
        view,
        point,
        &(ordered_member_ids(&1) == ordered_member_ids(before))
      )

      assert {:error, :member_exists} = WorkspaceEdit.add_member(node(), point, alpha.point)

      # The roster keeps exactly ONE row for that repository (no duplicate, no
      # re-ordering, no role change).
      entry = persisted_entry(point)
      assert ordered_member_ids(entry) == ordered_member_ids(before)
      assert member_roles(entry) == member_roles(before)
      assert Enum.count(WorkspaceView.members(entry), &(&1.point == alpha.point)) == 1

      # The refusal is USER-VISIBLE in the editor and the typed value stays so
      # it can be corrected and resubmitted.
      await_error(view, "That repository is already part of this project.")
      assert flash_error(view, @inline_id) == "That repository is already part of this project."
      assert component_assigns(view, @inline_id)[:member_input] == alpha.point

      # … and the REVERSE direction is refused too: a workspace whose member
      # refs carry only their POINT still refuses the same repository added by
      # its absolute path.
      {point2, [gamma | _rest2]} = workspace!(root, ["gamma"])
      before2 = persisted_entry(point2)
      view2 = mount_editor(conn, point2)

      submit_member(view2, gamma.path)

      await_settled(
        view2,
        point2,
        &(ordered_member_ids(&1) == ordered_member_ids(before2))
      )

      assert {:error, :member_exists} = WorkspaceEdit.add_member(node(), point2, gamma.path)

      entry2 = persisted_entry(point2)
      assert ordered_member_ids(entry2) == ordered_member_ids(before2)
      assert Enum.count(WorkspaceView.members(entry2), &(&1.point == gamma.point)) == 1

      await_error(view2, "That repository is already part of this project.")
      assert component_assigns(view2, @inline_id)[:member_input] == gamma.path
    end

    test "an absolute path that is not a directory on the node is refused with :repository_not_found",
         %{
           conn: conn
         } do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha"])
      before = persisted_entry(point)
      view = mount_editor(conn, point)
      missing = Path.join(root, "not-a-directory")

      # Classification alone ACCEPTS it — an absolute path is a well-formed
      # member ref, so the refusal can only come from the filesystem check.
      assert Workspace.member_ref(missing, node()) == {:ok, %{"path" => missing}}

      submit_member(view, missing)

      await_settled(
        view,
        point,
        &(ordered_member_ids(&1) == ordered_member_ids(before))
      )

      # The off-process flow probes the node's filesystem BEFORE linking and
      # names the real problem: the PATH is missing, the workspace is not.
      assert {:error, :repository_not_found} =
               WorkspaceEdit.add_member(node(), point, missing)

      # … so no project link was registered for it and the roster is unchanged.
      refute Enum.any?(NodeContext.projects(node()), &(Map.get(&1, :path) == missing))
      assert ordered_member_ids(persisted_entry(point)) == ordered_member_ids(before)

      # The editor flashes that refusal (the `:repository_not_found` line is
      # owned by the workspace error table) and KEEPS the typed value.
      await_error(view, Workspace.error_message(:repository_not_found))
      assert is_binary(flash_error(view, @inline_id))
      assert flash_error(view, @inline_id) != ""
      assert component_assigns(view, @inline_id)[:member_input] == missing
      assert has_element?(view, "#{@inline} #workspace-member-input[value='#{missing}']")

      # The refusal is NOT the project-gone line any more: a repository that
      # does not exist on the node is a different problem.
      assert Workspace.error_message(:repository_not_found) !=
               Workspace.error_message(:not_found)
    end

    test "a nested project point and a relative path are both refused", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha"])
      {other_point, _other_links} = workspace!(root, ["outer"])
      before = persisted_entry(point)

      view = mount_editor(conn, point)

      submit_member(view, other_point)

      await_settled(
        view,
        point,
        &(ordered_member_ids(&1) == ordered_member_ids(before))
      )

      # A project never contains another project: the dashboard's own member
      # boundary rejects a workspace POINT before anything reaches the core …
      assert Workspace.member_ref(other_point, node()) == {:error, :member_is_workspace}

      # … and this is the line it maps for the core's equivalent refusal.
      assert Workspace.error_message({:member_is_workspace, other_point}) ==
               "A project cannot contain another project: #{other_point}"

      assert ordered_member_ids(persisted_entry(point)) == ordered_member_ids(before)

      submit_member(view, "repos/alpha")

      await_settled(
        view,
        point,
        &(ordered_member_ids(&1) == ordered_member_ids(before))
      )

      # A relative value is not a repository: only absolute OS paths and
      # `vct:///projects/…` points are accepted.
      assert Workspace.member_ref("repos/alpha", node()) == {:error, :invalid_member}

      assert Workspace.error_message({:invalid_member, "repos/alpha"}) ==
               "Invalid repository: repos/alpha"

      assert ordered_member_ids(persisted_entry(point)) == ordered_member_ids(before)
    end
  end

  describe "removing a member repository" do
    test "removing a plain member keeps the remaining order and roles", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = persisted_entry(point) |> WorkspaceView.members()
      view = mount_editor(conn, point)

      click_member_action(view, beta.id, "remove_workspace_member")

      await_settled(
        view,
        point,
        &(ordered_member_ids(&1) == [alpha.id, gamma.id])
      )

      entry = persisted_entry(point)
      assert ordered_member_ids(entry) == [alpha.id, gamma.id]

      assert member_roles(entry) == [
               {alpha.id, "primary"},
               {gamma.id, "member"}
             ]

      refute has_element?(view, ~s{#{@inline} [data-workspace-member-id="#{beta.id}"]})
    end

    test "removing the PRIMARY promotes the first remaining member", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = persisted_entry(point) |> WorkspaceView.members()
      view = mount_editor(conn, point)

      click_member_action(view, alpha.id, "remove_workspace_member")

      await_settled(view, point, &(ordered_member_ids(&1) == [beta.id, gamma.id]))

      entry = persisted_entry(point)

      # The core's `ensure_primary/1`: the first SURVIVING member takes the role.
      assert member_roles(entry) == [
               {beta.id, "primary"},
               {gamma.id, "member"}
             ]

      # … and the rendered badge follows the persisted role.
      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{beta.id}"] .badge-primary}
             )

      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{gamma.id}"] .badge-ghost}
             )
    end

    test "removing the LAST member is refused and leaves the roster alone", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta"])
      [alpha, beta] = persisted_entry(point) |> WorkspaceView.members()
      view = mount_editor(conn, point)

      click_member_action(view, beta.id, "remove_workspace_member")

      await_settled(view, point, &(ordered_member_ids(&1) == [alpha.id]))

      # With one member left the control is disabled in the UI …
      render(view)

      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{alpha.id}"] button[phx-click=remove_workspace_member][disabled]}
             )

      # … and the SERVER refuses it too (the disabled control is not the
      # contract): a project needs at least one repository.
      click_member_action(view, alpha.id, "remove_workspace_member")

      await_settled(view, point, &(ordered_member_ids(&1) == [alpha.id]))

      assert ordered_member_ids(persisted_entry(point)) == [alpha.id]

      # The core's own refusal for the same request, and the copy it maps to.
      assert {:error, :last_member} =
               NodeContext.remove_workspace_member(node(), point, alpha.id)

      assert Workspace.error_message(:last_member) ==
               "A project needs at least one repository."
    end
  end

  describe "reordering the member roster" do
    test "move down / up reorders the stored ids and reassigns roles by position",
         %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = persisted_entry(point) |> WorkspaceView.members()
      view = mount_editor(conn, point)

      click_member_action(view, alpha.id, "move_workspace_member", %{"direction" => "down"})

      await_settled(
        view,
        point,
        &(ordered_member_ids(&1) == [beta.id, alpha.id, gamma.id])
      )

      entry = persisted_entry(point)
      assert ordered_member_ids(entry) == [beta.id, alpha.id, gamma.id]

      # PRODUCTION CONTRACT: the primary is POSITIONAL, so a reorder reassigns
      # roles — the member that lands first is promoted and the previous primary
      # is demoted.
      assert member_roles(entry) == [
               {beta.id, "primary"},
               {alpha.id, "member"},
               {gamma.id, "member"}
             ]

      # The badge follows POSITION: the new first member renders as primary and
      # the demoted one as a plain member.
      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{beta.id}"] .badge-primary}
             )

      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{alpha.id}"] .badge-ghost}
             )

      click_member_action(view, gamma.id, "move_workspace_member", %{"direction" => "up"})

      await_settled(
        view,
        point,
        &(ordered_member_ids(&1) == [beta.id, gamma.id, alpha.id])
      )

      assert ordered_member_ids(persisted_entry(point)) == [beta.id, gamma.id, alpha.id]

      # The first row can only move down and the last only up; both ends are
      # disabled (a clamped move is a no-op, not a write).
      render(view)

      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{beta.id}"] button[phx-value-direction=up][disabled]}
             )

      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{alpha.id}"] button[phx-value-direction=down][disabled]}
             )
    end

    test "a move clamped at either end performs NO write", %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta", "gamma"])
      [alpha, beta, gamma] = persisted_entry(point) |> WorkspaceView.members()
      before = persisted_entry(point)
      ids = ordered_member_ids(before)
      view = mount_editor(conn, point)

      # The off-process boundary answers `{:ok, nil}` for a clamped move — it
      # never reaches the core's reorder write at all …
      assert {:ok, nil} = WorkspaceEdit.move_member(node(), point, alpha.id, "up", ids)
      assert {:ok, nil} = WorkspaceEdit.move_member(node(), point, gamma.id, "down", ids)
      assert {:ok, nil} = WorkspaceEdit.move_member(node(), point, "no-such-member", "up", ids)
      assert {:ok, nil} = WorkspaceEdit.move_member(node(), point, alpha.id, "up", [])

      # … and the component's handler still routes both clamped clicks through
      # the one async path, so the in-flight marker behaves like any other move.
      click_member_action(view, alpha.id, "move_workspace_member", %{"direction" => "up"})
      await_settled(view, point, &(ordered_member_ids(&1) == ids))
      click_member_action(view, gamma.id, "move_workspace_member", %{"direction" => "down"})
      await_settled(view, point, &(ordered_member_ids(&1) == ids))

      # The PERSISTED entry is byte-identical — ids, roles, names, paths and
      # the stored order included: nothing was re-ordered or re-materialized.
      assert persisted_entry(point) == before
      assert beta.id in ids
    end
  end

  describe "an unresolved member ref" do
    test "renders a [data-workspace-missing] row instead of a member row", %{conn: conn} do
      root = tmp_root!()
      primary = repo!(root, "primary-repo")
      ghost_point = "vct:///projects/ghost-#{System.unique_integer([:positive])}"

      name = "Editor missing #{System.unique_integer([:positive])}"

      assert {:ok, workspace} =
               VCT.create_workspace(
                 name,
                 nil,
                 [%{"point" => primary.point}, %{"point" => ghost_point}],
                 []
               )

      view = mount_editor(conn, workspace.point)

      entry = persisted_entry(workspace.point)

      # The unresolvable ref is REPORTED, never silently dropped from the
      # stored member list …
      assert length(WorkspaceView.members(entry)) == 1
      assert [missing] = WorkspaceView.missing(entry)
      assert WorkspaceView.ref_string(missing) == ghost_point

      # … and the editor says so in its own row.
      assert has_element?(view, ~s{#{@inline} [data-workspace-missing="#{ghost_point}"]})

      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-missing="#{ghost_point}"]},
               "Repository unavailable"
             )

      # The resolvable member renders as a normal, primary row.
      assert [member] = WorkspaceView.members(entry)
      assert member.point == primary.point

      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{member.id}"] .badge-primary}
             )

      # A MISSING ref is not editable membership: it has no member id to act
      # on, so its row carries NO move/remove controls — only the unavailable
      # badge — while a real member row right next to it does.
      refute has_element?(view, ~s{#{@inline} [data-workspace-missing="#{ghost_point}"] button})

      refute has_element?(
               view,
               ~s{#{@inline} [data-workspace-missing="#{ghost_point}"] [phx-click]}
             )

      assert has_element?(
               view,
               ~s{#{@inline} [data-workspace-member-id="#{member.id}"] button[phx-click=remove_workspace_member]}
             )
    end
  end

  describe "the project settings dialog, opened from a sidebar row" do
    test "a rename from the row's window refreshes the row, the overview and the top-bar title",
         %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta"])
      before = persisted_entry(point)
      old_name = WorkspaceView.name(before)

      view = mount_overview(conn, point)
      await_sidebar_row(view, point, old_name)

      # The row's own edit button is what the Workbench hook delegates to, and
      # it carries the point the hook pushes to the global dialog as `prepare`.
      button = row_settings_button(view, point)

      assert button != nil
      assert Floki.attribute(button, "data-workbench-project-point") == [point]
      assert Floki.attribute(button, "data-workbench-project-name") == [old_name]

      # Nothing is mounted in the dialog before the push (the global mount
      # renders its chrome only, so the inline composer body never collides).
      refute has_element?(view, "#{@dialog} #workspace-details-form")

      prepare_dialog(view, point)

      # The SAME editor body, inside the dialog chrome, loaded for this point.
      wait_until("the dialog loaded this workspace", fn ->
        has_element?(view, "#{@dialog} #workspace-name-input[value='#{old_name}']")
      end)

      assert has_element?(view, "#{@dialog} #workbench-project-settings-window")
      assert has_element?(view, "#{@dialog} [data-workspace-point='#{point}']")

      submit_dialog_details(view, "Sidebar renamed", "Renamed from the dialog")

      await_settled(view, point, &(WorkspaceView.name(&1) == "Sidebar renamed"), @dialog_id)

      entry = persisted_entry(point)
      assert entry.name == "Sidebar renamed"
      assert entry.description == "Renamed from the dialog"
      # Only the display facts changed: the identity and the order did not.
      assert entry.point == before.point
      assert entry.slug == before.slug
      assert ordered_member_ids(entry) == ordered_member_ids(before)

      # The dialog keeps editing the SAME workspace (its own reload landed).
      assert has_element?(view, "#{@dialog} #workspace-name-input[value='Sidebar renamed']")

      # WITHOUT a remount the chrome follows: the sidebar row …
      await_sidebar_row(view, point, "Sidebar renamed")
      assert has_element?(view, "#workbench-projects .workbench-project-name", "Sidebar renamed")

      # … the overview header …
      assert has_element?(view, "#overview-title[data-overview-name='Sidebar renamed']")
      assert has_element?(view, "#overview-title", "Sidebar renamed")

      # … and the top-bar context title, all still scoped by the SAME point.
      assert has_element?(view, ~s{#app-layout[data-workbench-project="#{point}"]})

      assert has_element?(
               view,
               ~s{#app-layout[data-workbench-project="#{point}"] .workbench-context-title},
               "Sidebar renamed"
             )

      # The page never remounted or lost its selection: the roster reload only
      # re-derived the active display name.
      assert assigns(view)[:active_project_path] == point
      assert assigns(view)[:active_project].point == point
      assert assigns(view)[:active_project].name == "Sidebar renamed"
    end

    test "members add, remove and move through the dialog and the row + editor follow",
         %{conn: conn} do
      root = tmp_root!()
      {point, _links} = workspace!(root, ["alpha", "beta"])
      before = persisted_entry(point)
      [alpha, beta] = WorkspaceView.members(before)
      name = WorkspaceView.name(before)

      view = mount_overview(conn, point)
      await_sidebar_row(view, point, name)
      assert sidebar_row_members(view, point) == "2"

      prepare_dialog(view, point)

      wait_until("the dialog loaded this workspace", fn ->
        has_element?(view, "#{@dialog} [data-workspace-member-id='#{beta.id}']")
      end)

      # ADD — an absolute directory path becomes the LAST member, as a plain one.
      new_path = Path.join(root, "gamma")
      File.mkdir_p!(new_path)
      add_form = element(view, "#{@dialog} #workspace-member-add")
      render_change(add_form, %{"member" => new_path})
      render_submit(add_form, %{"member" => new_path})

      await_settled(view, point, &(length(WorkspaceView.members(&1)) == 3), @dialog_id)

      entry = persisted_entry(point)
      gamma = entry |> WorkspaceView.members() |> List.last()

      assert gamma.path == new_path
      assert WorkspaceView.member_role(gamma) == "member"
      assert ordered_member_ids(entry) == [alpha.id, beta.id, gamma.id]
      # The dialog's own roster re-rendered with the new row and cleared input.
      assert has_element?(view, ~s{#{@dialog} [data-workspace-member-id="#{gamma.id}"]})
      assert has_element?(view, "#{@dialog} #workspace-member-input[value='']")
      # … and the sidebar row's member COUNT follows the stored roster.
      await_sidebar_members(view, point, "3")

      # REMOVE — the plain member's row goes away and the count follows.
      view
      |> with_target(@dialog)
      |> render_click("remove_workspace_member", %{"member-id" => beta.id})

      await_settled(view, point, &(ordered_member_ids(&1) == [alpha.id, gamma.id]), @dialog_id)

      assert ordered_member_ids(persisted_entry(point)) == [alpha.id, gamma.id]
      refute has_element?(view, ~s{#{@dialog} [data-workspace-member-id="#{beta.id}"]})
      await_sidebar_members(view, point, "2")

      # MOVE — the primary is POSITIONAL, so moving the last member up promotes
      # it and demotes the previous primary in both the dialog and the row.
      view
      |> with_target(@dialog)
      |> render_click("move_workspace_member", %{
        "member-id" => gamma.id,
        "direction" => "up"
      })

      await_settled(view, point, &(ordered_member_ids(&1) == [gamma.id, alpha.id]), @dialog_id)

      entry = persisted_entry(point)

      assert member_roles(entry) == [
               {gamma.id, "primary"},
               {alpha.id, "member"}
             ]

      assert has_element?(
               view,
               ~s{#{@dialog} [data-workspace-member-id="#{gamma.id}"] .badge-primary}
             )

      assert has_element?(
               view,
               ~s{#{@dialog} [data-workspace-member-id="#{alpha.id}"] .badge-ghost}
             )

      # The row is still ONE workspace row keyed by the point: membership never
      # splits it into per-repository rows.
      assert Floki.attribute(sidebar_row(view, point), "data-workbench-project-members") == ["2"]
    end
  end

  describe "ProjectComponents.project_settings_body/1" do
    test "a workspace with no member renders the empty-state card" do
      point = "vct:///workspaces/empty-#{System.unique_integer([:positive])}"

      doc =
        render_component(
          &ProjectComponents.project_settings_body/1,
          workspace: %{
            slug: "empty",
            name: "Empty project",
            description: nil,
            point: point,
            path: nil,
            members: [],
            missing: [],
            nested: []
          },
          active_project: point
        )
        |> Floki.parse_document!()

      # A zero-member workspace cannot be CREATED through the core
      # (`{:error, :no_members}`), so this state is only reachable here: the
      # editor degrades to the "add a repository" empty state, never to an
      # empty list.
      assert [_empty] = Floki.find(doc, "#workspace-no-members")
      assert Floki.text(doc) =~ "No repositories yet"
      assert Floki.find(doc, "[data-workspace-member-id]") == []

      # A LOADED entry never shows the disabled loading note — the sibling
      # test proves this exact selector DOES match the nil-workspace state, so
      # the absence here is a real claim about the loaded body.
      assert Floki.find(doc, "#project-workspace-details p[role=status]") == []
    end

    test "the loading note renders ONLY while the workspace entry is missing" do
      point = "vct:///workspaces/loading-#{System.unique_integer([:positive])}"

      loading =
        render_component(
          &ProjectComponents.project_settings_body/1,
          workspace: nil,
          active_project: point
        )
        |> Floki.parse_document!()

      assert [_note] = Floki.find(loading, "#project-workspace-details p[role=status]")

      assert loading
             |> Floki.find("#project-workspace-details p[role=status]")
             |> Floki.text() =~ "Loading project…"

      # The whole roster is withheld in that state: no empty-state card and no
      # member row is rendered before the entry lands.
      assert Floki.find(loading, "#workspace-no-members") == []
      assert Floki.find(loading, "[data-workspace-member-id]") == []
    end

    test "the member roster renders no per-member writability or starting-commit control" do
      point = "vct:///workspaces/roster-#{System.unique_integer([:positive])}"

      doc =
        render_component(
          &ProjectComponents.project_settings_body/1,
          workspace: %{
            slug: "roster",
            name: "Roster project",
            description: nil,
            point: point,
            path: nil,
            members: [
              %{
                id: "alpha",
                role: "primary",
                name: "Alpha",
                path: "/repos/alpha",
                point: "vct:///projects/alpha"
              },
              %{
                id: "beta",
                role: "member",
                name: "Beta",
                path: "/repos/beta",
                point: "vct:///projects/beta"
              }
            ],
            missing: [],
            nested: []
          },
          active_project: point
        )
        |> Floki.parse_document!()

      # This surface CAN render per-member markup — the rows, the badges and
      # the move/remove controls are all here …
      assert [_, _] = Floki.find(doc, "[data-workspace-member-id]")

      assert [_ | _] =
               Floki.find(
                 doc,
                 "[data-workspace-member-id] button[phx-click=move_workspace_member]"
               )

      assert [_ | _] =
               Floki.find(
                 doc,
                 "[data-workspace-member-id] button[phx-click=remove_workspace_member]"
               )

      assert Floki.text(doc) =~ "Primary"

      # … and NONE of it carries the retired per-member writability/read-only
      # notion or a starting commit: every member is writable and starts at
      # its current HEAD (`docs/workspace-model.md` §4).
      markup = Floki.raw_html(doc)
      refute markup =~ "Writable"
      refute markup =~ "writable"
      refute markup =~ "Read-only"
      refute markup =~ "read_only"
      refute markup =~ "Base SHA"
      refute markup =~ "base_sha"
    end
  end

  ## Fixtures

  # One unique temp ROOT per test: every repository below it is a real
  # directory (the add-by-path flow checks the node's filesystem), removed
  # through the deadline-bounded primitive in `on_exit`.
  defp tmp_root! do
    root =
      Path.join(
        System.tmp_dir!(),
        "workspace_editor-#{System.pid()}-#{System.unique_integer([:positive])}-" <>
          Integer.to_string(:rand.uniform(4_294_967_296) - 1, 16)
      )

    File.mkdir_p!(root)
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(root) end)
    root
  end

  # Links ONE real repository directory and answers its project link.
  defp repo!(root, basename) do
    path = Path.join(root, basename)
    File.mkdir_p!(path)

    assert {:ok, link} = VCT.link(path, name: basename)
    link
  end

  # A workspace over one member per basename, as member POINTS (the phase-2
  # member ref the dashboard itself writes).
  defp workspace!(root, basenames) do
    links = Enum.map(basenames, &repo!(root, &1))

    name = "Editor #{System.unique_integer([:positive])}"

    assert {:ok, workspace} =
             VCT.create_workspace(name, nil, Enum.map(links, &%{"point" => &1.point}), [])

    {workspace.point, links}
  end

  # A workspace whose stored member refs carry BOTH the point and the OS path —
  # the shape a click-time add-by-path persists.
  defp workspace_with_path_refs!(root, basenames) do
    links = Enum.map(basenames, &repo!(root, &1))

    name = "Editor paths #{System.unique_integer([:positive])}"
    refs = Enum.map(links, &%{"point" => &1.point, "path" => &1.path})

    assert {:ok, workspace} = VCT.create_workspace(name, nil, refs, [])

    {workspace.point, links}
  end

  ## Mounting the two hosts

  # The COMPOSER host: the inline mount lives in its Project Settings
  # disclosure and prepares itself from `@active_project_path`.
  defp mount_editor(conn, point) do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point, wb_task: "1"}}")

    # The roster arrives off-process (`{:async_project_load, …}`): the editor
    # renders its disabled "Loading project…" state until then.
    wait_until("the page loaded this test's workspace", fn ->
      Workspace.entry(assigns(view)[:projects] || [], point) != nil
    end)

    # … and the component then loads its OWN state in a second async pass.
    wait_until("the inline editor loaded this workspace", fn ->
      has_element?(view, "#{@inline} [data-workspace-point='#{point}']")
    end)

    view
  end

  # The PAGE host the sidebar rows open the DIALOG from: a workspace selection
  # with no compose intent, so the overview header is rendered too.
  defp mount_overview(conn, point) do
    {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: point}}")

    wait_until("the page loaded this test's workspace", fn ->
      Workspace.entry(assigns(view)[:projects] || [], point) != nil
    end)

    view
  end

  ## Driving the inline editor

  defp submit_details(view, name, description) do
    form = element(view, "#{@inline} #workspace-details-form")
    params = %{"name" => name, "description" => description}

    # The submit handler acts on the ASSIGNS the change event seeds, so the
    # draft is written first (exactly as the browser does).
    render_change(form, params)
    render_submit(form, params)
  end

  defp submit_member(view, value) do
    form = element(view, "#{@inline} #workspace-member-add")
    params = %{"member" => value}

    render_change(form, params)
    render_submit(form, params)
  end

  # Both buttons carry `phx-target={@myself}` in the shared body, so the event
  # belongs to the component — this helper bypasses the UI (the disabled
  # control is not the contract) and names the component explicitly.
  defp click_member_action(view, member_id, event, extra \\ %{}) do
    values =
      case event do
        "move_workspace_member" -> Map.merge(%{"member-id" => member_id}, extra)
        _other -> %{"member-id" => member_id}
      end

    view
    |> with_target(@inline)
    |> render_click(event, values)
  end

  ## Driving the dialog

  # What the Workbench JS hook does on the row's edit button:
  # `pushEventTo("#workspace-settings-dialog", "prepare", {mode: "settings",
  # point: row.dataset.workbenchProjectPoint})`.
  defp prepare_dialog(view, point) do
    view
    |> with_target(@dialog)
    |> render_click("prepare", %{"mode" => "settings", "point" => point})
  end

  defp submit_dialog_details(view, name, description) do
    form = element(view, "#{@dialog} #workspace-details-form")
    params = %{"name" => name, "description" => description}

    render_change(form, params)
    render_submit(form, params)
  end

  ## Assertions helpers

  # The settle of ONE editor write: the component's in-flight marker is cleared,
  # its `:load` pass is done, AND both reloaded rosters (the component's own
  # entry and the page's `projects`) satisfy `fun`. The page roster follows the
  # component's notify / the store's `{:vct_updated, node}` refresh.
  defp await_settled(view, point, fun, component_id \\ @inline_id) do
    wait_until("the workspace editor settled", fn ->
      editor = component_assigns(view, component_id)
      roster = Workspace.entry(assigns(view)[:projects] || [], point)

      editor[:saving] == nil and editor[:loading] == false and
        not is_nil(editor[:workspace]) and fun.(editor[:workspace]) and fun.(roster)
    end)
  end

  defp await_error(view, message, component_id \\ @inline_id) do
    wait_until("the editor flashed #{inspect(message)}", fn ->
      flash_error(view, component_id) == message
    end)
  end

  defp await_sidebar_row(view, point, name) do
    wait_until("the sidebar row for #{point} shows #{inspect(name)}", fn ->
      sidebar_row_name(view, point) == name
    end)
  end

  defp await_sidebar_members(view, point, count) do
    wait_until("the sidebar row for #{point} lists #{count} members", fn ->
      sidebar_row_members(view, point) == count
    end)
  end

  # The sidebar row itself: the ONE `[data-workbench-project-row]` block whose
  # inner link carries this workspace POINT (rows are keyed by the point, never
  # by a member repository).
  defp sidebar_row(view, point) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("[data-workbench-project-row]")
    |> Enum.find(fn row ->
      Enum.any?(Floki.find(row, "[data-workbench-project-point='#{point}']"))
    end)
  end

  defp sidebar_row_name(view, point) do
    case sidebar_row(view, point) do
      nil -> nil
      row -> row |> Floki.find(".workbench-project-name") |> Floki.text() |> String.trim()
    end
  end

  defp sidebar_row_members(view, point) do
    case sidebar_row(view, point) do
      nil -> nil
      row -> row |> Floki.attribute("data-workbench-project-members") |> List.first()
    end
  end

  defp row_settings_button(view, point) do
    case sidebar_row(view, point) do
      nil ->
        nil

      row ->
        row
        |> Floki.find(~s{button[data-workbench-project-window="settings"]})
        |> List.first()
    end
  end

  defp persisted_entry(point) when is_binary(point) do
    Workspace.entry(NodeContext.workspace_entries(node()), point)
  end

  defp ordered_member_ids(entry), do: Workspace.ordered_member_ids(entry)

  defp member_roles(entry) do
    entry
    |> WorkspaceView.members()
    |> Enum.map(&{&1.id, WorkspaceView.member_role(&1)})
  end

  defp assigns(view) do
    :sys.get_state(view.pid, @assigns_timeout_ms).socket.assigns
  end

  # A LiveComponent's OWN assigns: `:sys.get_state/1` keeps them in the
  # LiveView's component table, keyed by the component id — NOT at the top
  # level of the LiveView's socket assigns.
  defp component_assigns(view, component_id) do
    %{components: {cids, _ids, _uuids}} = :sys.get_state(view.pid, @assigns_timeout_ms)

    Enum.find_value(cids, %{}, fn {_cid, {_module, id, assigns, _private, _prints}} ->
      if id == component_id, do: assigns
    end)
  end

  defp flash_error(view, component_id) do
    case component_assigns(view, component_id) do
      %{flash: %{"error" => message}} -> message
      _none -> nil
    end
  end

  defp wait_until(description, fun, budget_ms \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll_until(description, fun, deadline)
  end

  defp poll_until(description, fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("timed out after #{@async_wait_budget_ms} ms waiting until #{description}")

      true ->
        Process.sleep(@wait_poll_ms)
        poll_until(description, fun, deadline)
    end
  end
end
