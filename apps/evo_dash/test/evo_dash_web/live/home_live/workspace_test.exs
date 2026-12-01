defmodule EvoDashWeb.HomeLive.WorkspaceTest do
  use ExUnit.Case, async: true
  import Phoenix.Component, only: [assign: 2]
  alias EvoDashWeb.HomeLive.{ChatState, Workspace}

  defp socket(overrides \\ %{}) do
    assigns =
      Map.merge(
        %{
          chat_id: 1,
          current_node_id: nil,
          current_node: node(),
          workspace: nil,
          workspace_open: true,
          workspace_loading: true,
          workspace_seq: 1,
          workspace_error: nil,
          workspace_path: "",
          chat_status: :idle,
          chat_draft: "keep this"
        },
        overrides
      )

    assign(%Phoenix.LiveView.Socket{}, assigns)
  end

  test "persisted workspace belongs to its own node and conversation" do
    project = legacy_project()

    restored =
      %{workspace: project, assistant_conversation_id: 123}
      |> ChatState.build()
      |> ChatState.restore()

    # A persisted selection restores in the CURRENT shape: a legacy map without
    # :kind/:point is a plain path-keyed PROJECT selection.
    assert restored.workspace == normalized_project()
    assert restored.assistant_conversation_id == 123
    assert Workspace.restore(project, {nil, node()}) == normalized_project()
    assert Workspace.restore(project, {"another-node", node()}) == nil
    assert Workspace.restore(project, {nil, :remote@host}) == nil
    assert Workspace.restore(project, {nil, :remote@host}) == nil
    assert Workspace.normalize(%{path: "relative", node: node()}) == nil
    assert Workspace.normalize(%{path: "/tmp", node: nil}) == nil
  end

  test "a persisted selection keeps its VCT point and reports unresolved members" do
    point = "vct:///projects/tracked-#{System.unique_integer([:positive])}"

    selection = %{
      kind: :workspace,
      point: "vct:///workspaces/group",
      path: "/tmp/member",
      name: "group",
      node: node(),
      node_id: nil,
      members: [%{point: point, path: "/tmp/member", name: "member"}],
      missing: [%{"point" => "vct:///projects/gone"}]
    }

    # A workspace IS the project unit: its `path` IS its own point (the
    # admission value), never a member's OS path. Its member table is rebuilt
    # into the stable plain shape with id/role/name/path/point (a legacy
    # persisted member keeps nil id/role and gains a basename name).
    assert Workspace.normalize(selection) == %{
             kind: :workspace,
             point: "vct:///workspaces/group",
             path: "vct:///workspaces/group",
             name: "group",
             node: node(),
             node_id: nil,
             members: [
               %{id: nil, role: nil, name: "member", path: "/tmp/member", point: point}
             ],
             missing: [%{point: "vct:///projects/gone", path: nil}]
           }

    # The draft token is the WORKSPACE point (the project-unit identity), while
    # the member rows are the conversation's read and execution scope.
    assert Workspace.draft_token(selection) == "vct:///workspaces/group"
    # A project with no point falls back to the raw path token (legacy identity).
    assert Workspace.draft_token(normalized_project()) == "/tmp/project"

    pointed = %{
      kind: :project,
      point: point,
      path: "/tmp/project",
      name: "project",
      node: node(),
      node_id: nil,
      members: [],
      missing: []
    }

    assert Workspace.draft_token(pointed) == point
    assert Workspace.normalize(%{pointed | kind: nil}) == pointed
    assert Workspace.normalize(%{pointed | kind: nil, point: nil}).kind == :project

    # A workspace SHAPE without a workspace point is not a workspace at all: an
    # absolute path falls back to a plain project selection…
    assert %{kind: :project, point: nil, path: "/tmp/project", members: [], missing: []} =
             Workspace.normalize(%{
               kind: :workspace,
               path: "/tmp/project",
               node: node(),
               name: "project"
             })

    # …while a relative one is unusable (a project path must be absolute).
    assert Workspace.normalize(%{kind: :workspace, path: "relative", node: node()}) == nil
  end

  test "an older persisted workspace selection is MIGRATED to the point execution model" do
    workspace_point = "vct:///workspaces/group-#{System.unique_integer([:positive])}"
    member_point = "vct:///projects/member-#{System.unique_integer([:positive])}"

    # What an older page persisted: the workspace point in `:point`, but a
    # MEMBER's OS path in `:path`.
    legacy = %{
      kind: :workspace,
      point: workspace_point,
      path: "/tmp/member",
      name: "group",
      node: node(),
      node_id: nil,
      members: [%{point: member_point, path: "/tmp/member", name: "member"}],
      missing: []
    }

    # Normalizing rewrites the path to the point — a workspace is admitted at
    # its own point, whose member repositories are the execution scope.
    assert %{
             kind: :workspace,
             point: ^workspace_point,
             path: ^workspace_point,
             members: [%{path: "/tmp/member"}]
           } = Workspace.normalize(legacy)

    # `restore/2` migrates it for the SAME scope instead of dropping it.
    assert %{kind: :workspace, path: ^workspace_point} = Workspace.restore(legacy, {nil, node()})
    assert Workspace.restore(legacy, {"another-node", node()}) == nil
    assert Workspace.restore(legacy, {nil, :remote@host}) == nil

    # A ChatHistory round-trip migrates it too: the persisted old map restores
    # with `path == point` and keeps its conversation identity.
    restored =
      %{workspace: legacy, assistant_conversation_id: 321}
      |> ChatState.build()
      |> ChatState.restore()

    assert %{
             kind: :workspace,
             point: ^workspace_point,
             path: ^workspace_point,
             members: [%{point: ^member_point, path: "/tmp/member"}]
           } = restored.workspace

    assert restored.assistant_conversation_id == 321
  end

  test "the workbench identity is the workspace point while git only ever sees a member OS path" do
    workspace = normalized_workspace()
    project = normalized_pointed_project()

    # A workspace's workbench identity (the tab/draft scope) is its POINT.
    assert Workspace.draft_project(%{workspace: workspace}) == workspace.point
    assert Workspace.draft_project(%{workspace: project}) == project.path
    # A workspace's own `path` is its point, which must never reach a git
    # surface — so git takes the PRIMARY member's OS path instead.
    assert workspace.path == workspace.point
    assert Workspace.git_project(workspace) == "/tmp/member"
    assert Workspace.git_project(project) == project.path
    assert Workspace.git_project(nil) == nil

    # A point-keyed draft key with no resolved workspace contributes nothing
    # (a legacy path-keyed one still names its project).
    point_key = {nil, node(), "vct:///workspaces/other", "123456789012345678901234"}
    path_key = {nil, node(), "/tmp/project", "123456789012345678901234"}

    assert Workspace.draft_project(%{workbench_draft_key: point_key, workspace: nil}) == nil

    assert Workspace.draft_project(%{workbench_draft_key: path_key, workspace: nil}) ==
             "/tmp/project"
  end

  test "git surfaces take a member's OS path, never a workspace point" do
    point = "vct:///workspaces/team-#{System.unique_integer([:positive])}"

    # The FIRST member carrying role: "primary" wins, wherever it sits.
    primary_first =
      workspace_selection(point, [
        %{id: "b", role: "member", path: "/tmp/repo-b", point: "vct:///projects/b"},
        %{id: "a", role: "primary", path: "/tmp/repo-a", point: "vct:///projects/a"}
      ])

    assert Workspace.git_project(primary_first) == "/tmp/repo-a"

    # A legacy workspace with no roles falls back to the FIRST member's path.
    no_roles =
      workspace_selection(point, [
        %{id: "b", role: nil, path: "/tmp/repo-b", point: "vct:///projects/b"},
        %{id: "a", role: nil, path: "/tmp/repo-a", point: "vct:///projects/a"}
      ])

    assert Workspace.git_project(no_roles) == "/tmp/repo-b"

    # A workspace with no members, or a member with no usable OS path, is nil.
    assert Workspace.git_project(workspace_selection(point, [])) == nil

    assert Workspace.git_project(%{
             kind: :workspace,
             point: point,
             path: point,
             members: [%{path: nil}]
           }) == nil

    # A member whose path is itself a `vct:` value never reaches git either.
    vct_member =
      workspace_selection(point, [
        %{id: "a", role: "primary", path: "vct:///projects/a", point: "vct:///projects/a"}
      ])

    assert Workspace.git_project(vct_member) == nil

    # A project selection answers its own OS path; a hand-built junk map is nil.
    assert Workspace.git_project(%{kind: :project, path: "/tmp/project"}) == "/tmp/project"
    assert Workspace.git_project(%{}) == nil
  end

  test "a workspace selection carries its point as the admission path and an ordered member scope" do
    workspace_point = "vct:///workspaces/team-#{System.unique_integer([:positive])}"

    member_a = %{id: "repo-b", role: "member", point: "vct:///projects/b", path: "/tmp/repo-b"}
    member_b = %{id: "repo-a", role: "primary", point: "vct:///projects/a", path: "/tmp/repo-a"}
    # A LEGACY persisted member: neither id nor role.
    legacy_member = %{point: "vct:///projects/c", path: "/tmp/repo-c"}

    selection = %{
      kind: :workspace,
      point: workspace_point,
      # An older page persisted a member OS path here; normalize rewrites it.
      path: "/tmp/repo-b",
      name: "team",
      node: node(),
      node_id: nil,
      members: [member_a, member_b, legacy_member],
      missing: [%{"point" => "vct:///projects/gone", path: "/tmp/gone"}]
    }

    normalized = Workspace.normalize(selection)

    # The workspace's own point IS its admission path, and its name stays editable.
    assert normalized.kind == :workspace
    assert normalized.point == workspace_point
    assert normalized.path == workspace_point
    assert normalized.name == "team"

    # Members keep id/role/name/path/point, PRIMARY FIRST; a legacy member gets
    # nil id/role and a basename name.
    assert Enum.map(normalized.members, & &1.id) == ["repo-a", "repo-b", nil]

    assert Enum.map(normalized.members, & &1.role) == ["primary", "member", nil]

    assert Enum.map(normalized.members, & &1.path) == [
             "/tmp/repo-a",
             "/tmp/repo-b",
             "/tmp/repo-c"
           ]

    assert Enum.map(normalized.members, & &1.point) == [
             "vct:///projects/a",
             "vct:///projects/b",
             "vct:///projects/c"
           ]

    assert List.last(normalized.members).name == "repo-c"

    # `missing` refs are reported verbatim, never substituted with a member path.
    assert normalized.missing == [%{point: "vct:///projects/gone", path: "/tmp/gone"}]

    # The draft identity is the workspace point; git gets the primary member.
    assert Workspace.draft_token(selection) == workspace_point
    assert Workspace.git_project(normalized) == "/tmp/repo-a"
  end

  test "select_workspace/2 selects a point but refuses while locked, loading or non-binary" do
    point = "vct:///workspaces/team-#{System.unique_integer([:positive])}"
    idle = socket(%{workspace_loading: false, workspace_seq: 5})

    # A locked turn (replying or cancelling) never re-scopes the conversation.
    for status <- [:running, :cancelling] do
      locked = socket(%{workspace_loading: false, chat_status: status})
      assert Workspace.select_workspace(locked, point) == locked
    end

    # A load already in flight, or a nil/non-binary point, is a no-op.
    loading = socket(%{workspace_loading: true})
    assert Workspace.select_workspace(loading, point) == loading

    assert Workspace.select_workspace(idle, nil) == idle
    assert Workspace.select_workspace(idle, 42) == idle

    # Selecting a workspace dispatches a load: the request seq bumps and the
    # panel reports loading while the off-process read runs.
    selected = Workspace.select_workspace(idle, point)
    assert selected.assigns.workspace_seq == 6
    assert selected.assigns.workspace_loading == true
    assert selected.assigns.workspace_error == nil
  end

  test "a workbench draft re-settles onto the resolved point and keeps its legacy spelling" do
    point = "vct:///projects/settled-#{System.unique_integer([:positive])}"
    draft = "123456789012345678901234"
    key = {nil, node(), "/tmp/project", draft}

    selection = %{
      kind: :project,
      point: point,
      path: "/tmp/project",
      name: "project",
      node: node(),
      node_id: nil,
      members: [],
      missing: []
    }

    settled = {nil, node(), point, draft}

    assert Workspace.settle_workbench_key(%{workbench_draft_key: key}, selection) ==
             {settled, [key]}

    # Already settled: the key stays, and the path spelling is still searched so
    # a draft stored before the re-key is adopted instead of orphaned.
    assert Workspace.settle_workbench_key(%{workbench_draft_key: settled}, selection) ==
             {settled, [key]}

    # A DIFFERENT project never re-scopes an open workbench tab.
    other = %{selection | point: "vct:///projects/other", path: "/tmp/other"}
    assert Workspace.settle_workbench_key(%{workbench_draft_key: key}, other) == {key, []}
    assert Workspace.settle_workbench_key(%{workbench_draft_key: nil}, selection) == {nil, []}

    # The param a re-keyed tab receives is still the PATH: it addresses the tab.
    assert Workspace.open_tab?(
             %{workbench_draft_key: settled, workspace: selection},
             "/tmp/project",
             draft
           )

    assert Workspace.open_tab?(
             %{workbench_draft_key: settled, workspace: selection},
             point,
             draft
           )

    refute Workspace.open_tab?(
             %{workbench_draft_key: settled, workspace: selection},
             "/tmp/project",
             "999999999999999999999999"
           )

    refute Workspace.open_tab?(
             %{workbench_draft_key: settled, workspace: selection},
             "/tmp/other",
             draft
           )

    # The workbench link label stays an OS path in every case.
    assert Workspace.draft_project(%{workbench_draft_key: settled, workspace: selection}) ==
             "/tmp/project"

    assert Workspace.draft_project(%{workbench_draft_key: settled, workspace: nil}) == nil
    assert Workspace.draft_project(%{workbench_draft_key: key, workspace: nil}) == "/tmp/project"
    assert Workspace.draft_scope(%{workbench_draft_key: settled}) == point
    assert Workspace.draft_scope(%{workbench_draft_key: nil}) == nil
  end

  test "a pending remote target never opens a directory on the local node" do
    assert {:error, _} = Workspace.open("pending-node", node(), System.tmp_dir!())
    assert {:error, _} = Workspace.list("pending-node", node())
    assert {:error, _} = Workspace.open(nil, node(), "relative-path")
  end

  test "closing the picker is idempotent and never a toggle" do
    project = normalized_project()
    open = socket(%{workspace: project, workspace_open: true, workspace_error: "unavailable"})

    closed = Workspace.close(open)

    assert closed.assigns.workspace_open == false
    # Closing is VISIBILITY only: the selection, the draft and the inline error
    # survive, and no project list is reloaded.
    assert closed.assigns.workspace == project
    assert closed.assigns.chat_draft == "keep this"
    assert closed.assigns.workspace_error == "unavailable"
    assert closed.assigns.workspace_loading == open.assigns.workspace_loading
    # A click-away or Escape while the panel is already closed does nothing —
    # which is exactly why it is not `workspace_toggle` (the panel stays
    # mounted for its exit, so its window keydown fires while it is closed).
    assert Workspace.close(closed) == closed
    assert Workspace.close(closed).assigns.workspace_open == false
  end

  test "running replies lock project clearing and selection" do
    project = normalized_project()
    socket = socket(%{workspace: project, chat_status: :running, workspace_loading: false})
    assert Workspace.clear(socket).assigns.workspace == project
    assert Workspace.select(socket, "/tmp/another").assigns.workspace == project
    assert Workspace.select(socket, "/tmp/another").assigns.workspace_loading == false
  end

  test "late project results cannot overwrite another node, conversation, request or running turn" do
    project = normalized_project()
    workspace = normalized_workspace()
    socket = socket()

    for {kind, selection} <- [open: project, workspace: workspace] do
      result = {:ok, {:ok, selection}}

      for {seq, scope, chat} <- [
            {0, {nil, node()}, 1},
            {1, {nil, node()}, 2},
            {1, {"remote", node()}, 1}
          ] do
        assert Workspace.apply_result(socket, seq, scope, chat, kind, result) == socket
      end

      running = socket(%{chat_status: :running})

      assert Workspace.apply_result(running, 1, {nil, node()}, 1, kind, result).assigns.workspace ==
               nil

      applied = Workspace.apply_result(socket, 1, {nil, node()}, 1, kind, result)
      assert applied.assigns.workspace == selection
      assert applied.assigns.chat_draft == "keep this"
    end
  end

  test "late project results cannot overwrite a NEWER selection, while the matching result does" do
    older = normalized_project()

    newer =
      %{normalized_project() | path: "/tmp/newer", name: "newer"}

    result = {:ok, {:ok, older}}

    # The page already applied the newer selection; a stale (older seq) result
    # for the SAME scope and chat must not replace it.
    stale = socket(%{workspace: newer, workspace_seq: 2, workspace_loading: false})

    assert Workspace.apply_result(stale, 1, {nil, node()}, 1, :open, result) == stale

    assert Workspace.apply_result(stale, 1, {nil, node()}, 1, :open, result).assigns.workspace ==
             newer

    # The matching seq/scope/chat applies, closing the picker and clearing error.
    applied =
      Workspace.apply_result(socket(%{workspace: newer}), 1, {nil, node()}, 1, :open, result)

    assert applied.assigns.workspace == older
    assert applied.assigns.workspace_loading == false
    assert applied.assigns.workspace_open == false
  end

  # A selection persisted by an older page: no :kind, no :point.
  defp legacy_project,
    do: %{path: "/tmp/project", node: node(), node_id: nil, name: "project"}

  defp normalized_project,
    do: Map.merge(legacy_project(), %{kind: :project, point: nil, members: [], missing: []})

  # ONE workspace selection in the settled project-unit shape: path == point,
  # the ordered member list is the read/execution scope.
  defp workspace_selection(point, members) do
    %{
      kind: :workspace,
      point: point,
      path: point,
      name: "team",
      node: node(),
      node_id: nil,
      members: members,
      missing: []
    }
  end

  # The settled shape of a workspace project unit: path == point.
  defp normalized_workspace do
    point = "vct:///workspaces/group-#{System.unique_integer([:positive])}"

    %{
      kind: :workspace,
      point: point,
      path: point,
      name: "group",
      node: node(),
      node_id: nil,
      members: [
        %{
          point: "vct:///projects/member-#{System.unique_integer([:positive])}",
          path: "/tmp/member",
          name: "member"
        }
      ],
      missing: []
    }
  end

  defp normalized_pointed_project,
    do: %{
      normalized_project()
      | point: "vct:///projects/pointed-#{System.unique_integer([:positive])}"
    }
end
