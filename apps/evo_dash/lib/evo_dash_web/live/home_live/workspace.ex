defmodule EvoDashWeb.HomeLive.Workspace do
  @moduledoc """
  Optional, node-scoped project or workspace selection.

  Selecting a directory reads no project files. The selection is ONE plain,
  term-safe map persisted into `EvoDash.ChatHistory`:

      %{
        kind: :project | :workspace,
        point: String.t() | nil,      # the VCT point (draft-scope identity)
        path: String.t(),             # the ADMISSION path (the point for a workspace)
        name: String.t(),
        node: node(),
        node_id: String.t() | nil,
        members: [%{id: _, role: _, name: _, path: _, point: _}],
        missing: [%{point: _, path: _}]
      }

  A PROJECT selection carries its own link point and its own absolute OS path.
  A WORKSPACE selection (`vct:///workspaces/<slug>`) groups one or more
  projects: an
  editable `name` over an ORDERED member list of real git repositories, which
  is the conversation's read and execution scope. Its `path` IS the workspace
  point — the admission value a task start or an agent-session start takes —
  because the core resolves that point to the workspace's physical directory.
  `members` keep the core's `id`/`role`/`name`/`path`/`point`, ordered primary
  first; `missing` reports the refs this node could not resolve, never
  substituting a member path for the point. A workspace with ZERO resolvable
  members stays selectable (its member list is repaired on the node, not here)
  but cannot start a conversation: it has nothing to read, so the send path
  refuses its first message with an inline error instead of silently starting a
  general repo-less chat (see `empty_workspace?/1`).

  Everything that reaches `link_project`, `start_task` or an agent-session
  start takes `DraftScope.exec_path/1` (the workspace point for a workspace,
  the OS path for a project). No File, project-config or git read may run on a
  `vct:` value — `DraftScope.path/1` answers nil for a point — so a git
  surface takes the PRIMARY member's OS path instead (`git_project/1`).
  """
  use Gettext, backend: EvoDashWeb.Gettext
  import Phoenix.Component, only: [assign: 2]
  alias EvoDash.{NodeContext, SafeCall}
  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.HomeLive.ChatState
  alias EvoDashWeb.ProjectsLive.ProjectFlow
  alias EvoGit.Util.Strings
  alias EvoGit.VCT.Path, as: VctPath

  @workspace_prefix "vct:///workspaces/"

  def scope(assigns), do: {assigns[:current_node_id], assigns[:current_node] || node()}

  def picker_context(%{chat_id: chat_id} = assigns) when not is_nil(chat_id),
    do: if(!locked?(assigns), do: {assigns[:current_node_id], chat_id})

  def picker_context(_assigns), do: nil

  def locked?(assigns),
    do:
      assigns[:session_attach_pending?] == true or
        assigns[:chat_status] in [:running, :cancelling]

  @doc """
  The workbench link label: the selection's tab/draft identity.

  A workspace's identity is its workspace POINT (the `wb_project` value) — the
  core resolves it to the workspace's physical directory while its members stay
  the read scope. A project selection contributes its absolute OS path. Before
  the link resolves, a legacy path-keyed draft key still names the project; a
  point-keyed one does not (nil).
  """
  def draft_project(assigns) do
    case assigns[:workspace] do
      %{kind: :workspace} = selection ->
        DraftScope.workspace(selection) || legacy_draft_project(assigns)

      %{path: path} when is_binary(path) ->
        path

      _ ->
        legacy_draft_project(assigns)
    end
  end

  defp legacy_draft_project(assigns) do
    case assigns[:workbench_draft_key] do
      {_, _, token, _} when is_binary(token) -> if(DraftScope.point?(token), do: nil, else: token)
      _ -> nil
    end
  end

  @doc """
  The optional workbench title of an already resolved project or workspace.

  Only the current target's settled selection can supply a name. An open draft
  must also address the selection (a workspace matches by its own point; it
  never aliases a member's path). An attached conversation can use its scoped
  cached selection without a draft key. Otherwise the shell owns the
  path/route fallback.
  """
  def context_name(assigns) do
    {target_id, target} = current_scope = scope(assigns)

    with false <- assigns[:workspace_loading] == true,
         false <- not is_nil(target_id) and target == node(),
         %{node: ^target, name: name} = selection <- assigns[:workspace],
         true <- Map.get(selection, :node_id) == target_id,
         true <- selection_identity?(selection, target),
         true <- is_binary(name) and Strings.present?(name),
         true <- context_matches_draft?(assigns[:workbench_draft_key], current_scope, selection) do
      name
    else
      _ -> nil
    end
  end

  # A workspace is validated by its workspace POINT — the top-level unit it is,
  # which also carries its name and draft identity — while a project selection
  # is validated by the absolute OS path it executes in.
  defp selection_identity?(%{kind: :workspace, path: path}, _target),
    do: DraftScope.workspace_point?(path)

  defp selection_identity?(%{path: path}, target),
    do: ProjectFlow.absolute_path_for_node?(target, path)

  defp selection_identity?(_selection, _target), do: false

  @doc """
  The OS path a GIT surface may use for the selection.

  A project selection answers its own path. A WORKSPACE selection answers its
  PRIMARY member's OS path (the first member carrying `role: "primary"`, else
  the first member), so Source Control gets one usable repository while the
  workspace's own `path` stays its `vct:` point — that point must never reach a
  git, branch or Source-Control surface. nil when neither is available; total
  and never raises on a hand-built or partial selection map.
  """
  def git_project(%{kind: :project, path: path}) when is_binary(path), do: path

  def git_project(selection) when is_map(selection) do
    case primary_member_path(selection) do
      path when is_binary(path) and path != "" ->
        if String.starts_with?(path, "vct:"), do: nil, else: path

      _none ->
        nil
    end
  end

  def git_project(_selection), do: nil

  # A workspace's default repository: the first member with `role: "primary"`,
  # else the first member (a legacy persisted selection carries no roles).
  defp primary_member_path(selection) do
    members = selection |> Map.get(:members, []) |> List.wrap()

    primary =
      Enum.find(members, fn member ->
        is_map(member) and ref_value(member, :role) == "primary"
      end)

    primary
    |> Kernel.||(List.first(members))
    |> case do
      member when is_map(member) -> ref_value(member, :path)
      _none -> nil
    end
  end

  defp context_matches_draft?(nil, _scope, _selection), do: true

  defp context_matches_draft?({target_id, target, token, _}, {target_id, target}, selection),
    do: token in draft_aliases(selection)

  defp context_matches_draft?(_, _, _), do: false

  @doc "The draft-scope token the open workbench draft is keyed by (nil when none)."
  def draft_scope(%{workbench_draft_key: {_, _, token, _}}) when is_binary(token), do: token
  def draft_scope(_assigns), do: nil

  @doc """
  The draft-scope token a selection contributes: its project point, its
  workspace point, else its raw absolute path (the legacy identity).
  """
  def draft_token(selection) do
    DraftScope.project(selection) || DraftScope.workspace(selection)
  end

  @doc """
  Re-settles the open workbench draft key onto the RESOLVED VCT identity.

  Returns `{settled_key, legacy_keys}`. `settled_key` is
  `{node_id, node, token, draft_id}` with the selection's draft token, and
  `legacy_keys` are the OTHER spellings the same tab may already be stored
  under (the raw path a `?wb_project=` link carries).

  Nothing is re-keyed unless the current key already names the resolved
  selection (by point or by path), so picking a DIFFERENT project in the
  picker never re-scopes an open workbench tab.
  """
  def settle_workbench_key(assigns, selection) do
    case assigns[:workbench_draft_key] do
      {node_id, node, token, draft} = key when is_binary(token) and is_binary(draft) ->
        settled = draft_token(selection)
        aliases = draft_aliases(selection)

        if is_nil(settled) or token not in aliases do
          {key, []}
        else
          legacy =
            for alias_token <- aliases,
                alias_token != settled,
                do: {node_id, node, alias_token, draft}

          {{node_id, node, settled, draft}, legacy}
        end

      _ ->
        {nil, []}
    end
  end

  @doc """
  True when the open workbench tab already addresses `project` + `draft`.

  `project` is the URL path or point. A project path aliases its resolved
  project point; a workspace is addressed only by its own point (it never
  aliases a member's path).
  """
  def open_tab?(assigns, project, draft) do
    case assigns[:workbench_draft_key] do
      {node_id, node, token, ^draft} ->
        scope(assigns) == {node_id, node} and is_binary(token) and
          same_project?(token, project, assigns[:workspace])

      _ ->
        false
    end
  end

  def missing_draft_project?(assigns),
    do: is_nil(assigns[:workspace]) and not is_nil(assigns[:workbench_draft_key])

  @doc """
  Whether a selection is a WORKSPACE with no resolvable member repository.

  Such a workspace has nothing to read, so it cannot start a workspace-scoped
  conversation and must never degrade into a general repo-less chat: the send
  path refuses its first message with an inline error until the node resolves a
  member. Only an EXPLICIT empty member list counts — a selection shape that
  carries no member list at all is never claimed empty — and a project selection
  or no selection at all is not an empty workspace either, so the general
  `/assistant` chat stays repo-less for them.
  """
  def empty_workspace?(%{kind: :workspace} = selection) do
    case Map.get(selection, :members) do
      members when is_list(members) -> members == []
      _unknown -> false
    end
  end

  def empty_workspace?(_selection), do: false

  @doc """
  Normalizes a persisted selection (total; nil for anything unusable).

  A map persisted BEFORE VCT points existed carries neither `:kind` nor
  `:point` and restores as a plain project selection (path token). A persisted
  WORKSPACE selection is MIGRATED to the point admission model: its `path` is
  rewritten to the workspace point (an older selection carried a member OS path
  there), because the point is what a session start hands the core. A workspace
  shape without a workspace point falls back to a project selection with its
  absolute path, and a project path must be absolute for the node.
  `members` are rebuilt into their stable plain shape (`id`/`role`/`name`/
  `path`/`point`, primary first) and `missing` into `%{point, path}` refs.
  """
  def normalize(%{path: path, node: target} = workspace)
      when is_binary(path) and is_atom(target) and target not in [nil, true, false] do
    point = normalize_point(workspace[:point]) || workspace_point_from_path(path)
    kind = normalize_kind(workspace[:kind], point)

    cond do
      kind == :workspace and workspace_point?(point) ->
        # ONE identity per workspace: a non-canonical spelling of its point is
        # canonicalized here too, so `point` (the draft-scope token) and `path`
        # (the admission value) never depend on how the point was spelled.
        point = canonical_point(point)

        %{
          kind: :workspace,
          point: point,
          # The workspace point IS its execution/admission path.
          path: point,
          node: target,
          node_id: workspace[:node_id],
          name: normalize_name(workspace[:name], point),
          members: normalize_members(workspace[:members]),
          missing: normalize_missing(workspace[:missing])
        }

      ProjectFlow.absolute_path_for_node?(target, path) ->
        %{
          kind: :project,
          point: point,
          path: path,
          node: target,
          node_id: workspace[:node_id],
          name: normalize_name(workspace[:name], path),
          members: normalize_members(workspace[:members]),
          missing: normalize_missing(workspace[:missing])
        }

      true ->
        nil
    end
  end

  def normalize(_), do: nil

  def restore(workspace, {node_id, target}) do
    case normalize(workspace) do
      %{node: ^target, node_id: ^node_id} = workspace -> workspace
      _ -> nil
    end
  end

  @doc """
  Lists the node's project links and its VCT workspaces with members resolved.

  Returns `%{projects: [link], workspaces: [%{workspace: entry, members:
  [%{id: id, role: role, name: name, path: path, point: point}], missing:
  [ref]}]}` — the whole workspace roster in ONE batched read
  (`EvoDash.NodeContext.workspace_entries/1`), members PRIMARY FIRST. A
  workspace without resolved members keeps `members: []` and reports every
  stored member ref as missing — it is never substituted with another project.
  """
  def list(node_id, target) do
    with :ok <- ready_target(node_id, target),
         {:ok, projects} <- project_links(target) do
      {:ok, %{projects: projects, workspaces: workspace_entries(target)}}
    else
      _ -> {:error, gettext("Connect to the selected node before choosing a workspace.")}
    end
  end

  def open(node_id, target, input) when is_binary(input) do
    with :ok <- ready_target(node_id, target),
         {:ok, path} <- normalize_path(node_id, target, input),
         true <- ProjectFlow.absolute_path_for_node?(target, path),
         {:ok, true} <- SafeCall.run(fn -> NodeContext.dir?(target, path) end),
         {:ok, {:ok, link}} <-
           SafeCall.run(fn -> NodeContext.link_project(target, path, nil) end),
         %{} = selection <- normalize(project_selection(node_id, target, link)) do
      {:ok, selection}
    else
      {:error, :unavailable} ->
        {:error, gettext("Connect to the selected node before choosing a workspace.")}

      {:error, reason} when reason in [:blank, :relative] ->
        {:error, gettext("Enter a full directory path.")}

      _ ->
        {:error,
         gettext(
           "This directory is unavailable on the selected node. Check the path and try again."
         )}
    end
  end

  def open(_, _, _), do: {:error, gettext("Enter a full directory path.")}

  def toggle(socket) do
    socket = assign(socket, workspace_open: !socket.assigns.workspace_open, workspace_error: nil)
    if socket.assigns.workspace_open, do: load(socket, :list), else: socket
  end

  @doc """
  Closes the picker — the idempotent close of a click-away or an Escape.

  The panel now stays MOUNTED (so the `MotionPanel` hook can fade it out), so
  `phx-window-keydown` still fires while it is closed. An Escape or a click-away
  therefore pushes THIS event instead of `workspace_toggle`: closing an already
  closed panel does nothing, while a toggle would open it from anywhere on the
  page.
  """
  def close(socket) do
    if socket.assigns.workspace_open, do: assign(socket, workspace_open: false), else: socket
  end

  def select(socket, path, kind \\ :open) do
    if locked?(socket.assigns) or socket.assigns.workspace_loading do
      socket
    else
      load(assign(socket, workspace_path: path), {kind, path})
    end
  end

  @doc """
  Selects a VCT WORKSPACE by its point.

  The point is the admission path: the core resolves it to the workspace's
  physical directory, whose member repositories are this conversation's read
  and execution scope. Selecting a workspace never selects one of its members.
  """
  def select_workspace(socket, point) do
    if locked?(socket.assigns) or socket.assigns.workspace_loading or not is_binary(point) do
      socket
    else
      load(socket, {:workspace, point})
    end
  end

  @doc "Toggles one workspace row's expanded member list (pure view state)."
  def toggle_expanded(socket, point) when is_binary(point) do
    expanded = socket.assigns[:workspace_expanded] || MapSet.new()

    expanded =
      if MapSet.member?(expanded, point),
        do: MapSet.delete(expanded, point),
        else: MapSet.put(expanded, point)

    assign(socket, workspace_expanded: expanded)
  end

  def toggle_expanded(socket, _point), do: socket

  def clear(socket) do
    if locked?(socket.assigns) or socket.assigns.workspace_loading do
      socket
    else
      socket
      |> assign(workspace: nil, workspace_error: nil, workspace_open: false, workspace_path: "")
      |> ChatState.persist()
    end
  end

  @doc """
  Resolves a linked project or workspace by PATH or by VCT POINT.

  An absolute path resolves against the project links (a vanished project
  keeps the "no longer open" error); a project point resolves to that link; a
  workspace point resolves to the workspace selection.
  """
  def select_linked(socket, key) do
    if locked?(socket.assigns) do
      assign(socket, workspace: restore(socket.assigns[:workspace], scope(socket.assigns)))
    else
      # The URL's identity wins over a cached selection that may have changed
      # links or workspace members since the draft was last opened.
      socket |> assign(workspace: nil) |> load({:linked, key})
    end
  end

  def apply_result(socket, seq, request_scope, chat_id, kind, result) do
    if seq == socket.assigns.workspace_seq and request_scope == scope(socket.assigns) and
         chat_id == socket.assigns.chat_id do
      socket = assign(socket, workspace_loading: false)

      case {kind, result} do
        {:list, {:ok, {:ok, %{projects: projects} = bundle}}} ->
          assign(socket,
            workspace_projects: projects,
            workspace_workspaces: Map.get(bundle, :workspaces) || []
          )

        {loaded, {:ok, {:ok, workspace}}} when loaded in [:open, :browse, :linked, :workspace] ->
          if locked?(socket.assigns) do
            socket
          else
            assign(socket, workspace: workspace, workspace_open: false, workspace_error: nil)
          end

        {_, {:ok, {:error, message}}} ->
          selection_error(socket, kind, message)

        _ ->
          selection_error(socket, kind, gettext("Could not load the workspace. Try again."))
      end
    else
      socket
    end
  end

  defp selection_error(socket, kind, message) do
    assign(socket,
      workspace_error: message,
      workspace_open: kind == :browse or socket.assigns.workspace_open
    )
  end

  @doc "The display label of a member link or an unresolved member ref."
  def member_label(ref) when is_map(ref) do
    Map.get(ref, :point) || Map.get(ref, "point") ||
      (Map.get(ref, :path) || Map.get(ref, "path")) || gettext("Unknown project")
  end

  def member_label(ref) when is_binary(ref) and ref != "", do: ref
  def member_label(_ref), do: gettext("Unknown project")

  defp same_project?(token, project, selection) do
    aliases = draft_aliases(selection)
    token == project or (token in aliases and project in aliases)
  end

  defp draft_aliases(selection) do
    if point = DraftScope.workspace(selection) do
      [point]
    else
      Enum.uniq(
        Enum.reject([DraftScope.project(selection), DraftScope.path(selection)], &is_nil/1)
      )
    end
  end

  defp load(socket, operation) do
    {node_id, target} = request_scope = scope(socket.assigns)
    seq = socket.assigns.workspace_seq + 1
    kind = operation_kind(operation)
    tag = {:assistant_workspace_loaded, seq, request_scope, socket.assigns.chat_id, kind}

    result = SafeCall.start(self(), tag, fn -> run_operation(operation, node_id, target) end)

    case result do
      {:ok, _} ->
        assign(socket, workspace_seq: seq, workspace_loading: true, workspace_error: nil)

      _ ->
        selection_error(socket, kind, gettext("Could not load the workspace. Try again."))
    end
  end

  defp run_operation(:list, node_id, target), do: list(node_id, target)

  defp run_operation({kind, path}, node_id, target) when kind in [:open, :browse],
    do: open(node_id, target, path)

  defp run_operation({:linked, key}, node_id, target), do: linked(node_id, target, key)

  defp run_operation({:workspace, point}, node_id, target),
    do: workspace_scope(node_id, target, point)

  defp operation_kind(:list), do: :list
  defp operation_kind({kind, _argument}), do: kind

  defp linked(node_id, target, key) when is_binary(key) do
    if workspace_point?(key),
      do: workspace_scope(node_id, target, key),
      else: linked_project(node_id, target, key)
  end

  defp linked(_node_id, _target, _key), do: no_longer_open()

  defp linked_project(node_id, target, key) do
    point? = DraftScope.point?(key)

    with :ok <- ready_target(node_id, target),
         true <- point? or ProjectFlow.absolute_path_for_node?(target, key),
         {:ok, projects} <- project_links(target),
         %{} = link <- Enum.find(projects, &matches_link?(&1, key, point?)) do
      {:ok, project_selection(node_id, target, link)}
    else
      _ -> no_longer_open()
    end
  end

  defp matches_link?(link, key, true), do: link_point(link) == key
  defp matches_link?(link, key, false), do: link.path == key

  # ONE flat-entry read (`NodeContext.workspace_entries/1`, the same shape the
  # roster uses) so a single-point selection keeps each member's `id`/`role` —
  # `workspace_members/2` answers link structs, which carry neither.
  defp workspace_scope(node_id, target, point) do
    with :ok <- ready_target(node_id, target),
         true <- workspace_point?(point),
         %{} = entry <- find_workspace_entry(target, point) do
      build_workspace_selection(node_id, target, resolve_workspace(target, entry, entry))
    else
      _ -> no_longer_available()
    end
  end

  defp find_workspace_entry(target, point) do
    entries =
      case SafeCall.run(fn -> NodeContext.workspace_entries(target) end) do
        {:ok, entries} when is_list(entries) -> Enum.filter(entries, &is_map/1)
        _ -> []
      end

    # The roster's `:point` is CANONICAL, while this point may arrive verbatim
    # from the URL or a persisted draft (`vct:////workspaces//foo/`), so BOTH
    # sides are compared in canonical form — no RPC, no core edit.
    wanted = canonical_point(point)
    Enum.find(entries, &(canonical_point(Map.get(&1, :point)) == wanted))
  end

  # TOTAL: the canonical spelling of a VCT point when
  # `EvoGit.VCT.Path.canonical/1` accepts it, else the raw value — so a point
  # that names nothing still compares (and would be stored) byte-exactly.
  defp canonical_point(point) do
    case VctPath.canonical(point) do
      {:ok, canonical} -> canonical
      {:error, :invalid_point} -> point
    end
  end

  defp build_workspace_selection(node_id, target, entry) do
    point = link_point(Map.get(entry, :workspace))

    if is_binary(point) do
      {:ok,
       %{
         kind: :workspace,
         point: point,
         # The point is the ADMISSION path: the core resolves it to the
         # workspace's physical directory, whose member repositories are this
         # conversation's read and execution scope.
         path: point,
         name: link_name(Map.get(entry, :workspace)),
         node: target,
         node_id: node_id,
         members: entry.members,
         missing: entry.missing
       }}
    else
      no_longer_available()
    end
  end

  defp project_links(target) do
    with {:ok, projects} when is_list(projects) <-
           SafeCall.run(fn -> NodeContext.projects(target) end) do
      {:ok, Enum.filter(projects, &valid_project?(&1, target))}
    else
      _ -> {:error, :unavailable}
    end
  end

  # ONE batched read for the whole roster — every workspace with its members
  # already resolved — so the picker never pays one resolution call per
  # workspace. Each entry is mapped onto the SAME resolution shape
  # `resolve_workspace/3` already understands.
  defp workspace_entries(target) do
    entries =
      case SafeCall.run(fn -> NodeContext.workspace_entries(target) end) do
        {:ok, entries} when is_list(entries) -> Enum.filter(entries, &is_map/1)
        _ -> []
      end

    Enum.map(entries, fn entry ->
      resolve_workspace(target, Map.get(entry, :workspace) || entry, entry)
    end)
  end

  # Members resolve IN STORED ORDER and come back PRIMARY FIRST (the core marks
  # the first member `role: "primary"`); anything the core could not resolve —
  # or that names a path this node cannot use — is reported, never dropped
  # silently and never replaced by another project.
  defp resolve_workspace(target, workspace, %{members: members} = resolution)
       when is_list(members) do
    {resolved, unusable} = Enum.split_with(members, &valid_project?(&1, target))

    %{
      workspace: Map.get(resolution, :workspace) || workspace,
      members: normalize_members(resolved),
      missing:
        normalize_missing(
          List.wrap(Map.get(resolution, :missing)) ++
            List.wrap(Map.get(resolution, :nested)) ++ unusable
        )
    }
  end

  defp resolve_workspace(_target, workspace, _resolution) do
    %{
      workspace: workspace,
      members: [],
      missing: normalize_missing(List.wrap(Map.get(workspace, :members)))
    }
  end

  defp no_longer_open(),
    do: {:error, gettext("This project is no longer open on the selected node.")}

  defp no_longer_available(),
    do: {:error, gettext("This workspace is no longer available on the selected node.")}

  defp ready_target(nil, target) when target == node(), do: :ok

  defp ready_target(id, target)
       when is_binary(id) and id != "" and is_atom(target) and target not in [nil, true, false] do
    if target != node() and target in Node.list(:connected), do: :ok, else: {:error, :unavailable}
  end

  defp ready_target(_, _), do: {:error, :unavailable}
  defp normalize_path(nil, _, input), do: ProjectFlow.normalize_project_path(input)

  defp normalize_path(_, target, input),
    do: ProjectFlow.normalize_remote_project_path(target, input)

  defp valid_project?(%{path: path}, target) when is_binary(path),
    do: ProjectFlow.absolute_path_for_node?(target, path)

  defp valid_project?(_, _), do: false

  defp project_selection(node_id, target, link) when is_map(link) do
    path = Map.get(link, :path) || Map.get(link, "path")

    %{
      kind: :project,
      point: link_point(link),
      path: path,
      name: link_name(link),
      node: target,
      node_id: node_id,
      members: [],
      missing: []
    }
  end

  defp project_selection(_node_id, _target, _link), do: %{}

  defp link_point(link) when is_map(link) do
    case Map.get(link, :point) || Map.get(link, "point") do
      point when is_binary(point) and point != "" -> point
      _ -> nil
    end
  end

  defp link_point(_link), do: nil

  defp link_name(link) when is_map(link) do
    case Map.get(link, :name) || Map.get(link, "name") do
      name when is_binary(name) and name != "" -> name
      _ -> link_point(link) |> file_name(gettext("Workspace"))
    end
  end

  defp link_name(_link), do: gettext("Workspace")

  defp file_name(nil, fallback), do: fallback
  defp file_name(path, _fallback), do: Path.basename(path)

  # A workspace point may arrive in a NON-CANONICAL spelling (`vct:////workspaces//foo/`
  # from a URL or a persisted draft), so the namespace test runs on the
  # canonical form — this is a namespace check, never a spelling check.
  defp workspace_point?(point) do
    case VctPath.canonical(point) do
      {:ok, canonical} -> String.starts_with?(canonical, @workspace_prefix)
      {:error, :invalid_point} -> false
    end
  end

  # A new-shape workspace selection carries its point as `path`; when the
  # `:point` key is absent, a workspace point found there IS the point.
  defp workspace_point_from_path(path), do: if(workspace_point?(path), do: path)

  defp normalize_point(point) when is_binary(point) and point != "", do: point
  defp normalize_point(_point), do: nil

  defp normalize_kind(kind, _point) when kind in [:workspace, "workspace"], do: :workspace
  defp normalize_kind(:project, _point), do: :project

  defp normalize_kind(_kind, point),
    do: if(workspace_point?(point), do: :workspace, else: :project)

  defp normalize_name(name, _path) when is_binary(name) and name != "", do: name
  defp normalize_name(_name, path), do: Path.basename(path)

  defp normalize_members(members) when is_list(members) do
    members
    |> Enum.map(&member_entry/1)
    |> Enum.reject(&is_nil/1)
    |> primary_first()
  end

  defp normalize_members(_members), do: []

  # The core marks the FIRST member `role: "primary"`. Ordering it first makes
  # the read scope AND `git_project/1`'s default repository the same member
  # even for a hand-persisted selection whose order drifted; a list with no
  # primary role keeps its stored order.
  defp primary_first(members) do
    {primary, rest} = Enum.split_with(members, &(Map.get(&1, :role) == "primary"))
    primary ++ rest
  end

  # ONE resolved member: the core's `id`/`role`/`name`/`path`/`point`, with the
  # name falling back to the directory basename. A string-keyed map (the stored
  # ref shape) is accepted too, and `id`/`role` stay nil for a legacy persisted
  # selection that never carried them.
  defp member_entry(ref) do
    case normalize_ref(ref) do
      %{path: path} = entry when is_binary(path) ->
        entry
        |> Map.put(:name, ref_name(ref) || Path.basename(path))
        |> Map.put(:id, ref_value(ref, :id))
        |> Map.put(:role, ref_value(ref, :role))

      _ ->
        nil
    end
  end

  defp normalize_missing(refs) when is_list(refs) do
    refs
    |> Enum.map(&normalize_ref/1)
    |> Enum.reject(&(is_nil(&1) or (is_nil(&1.point) and is_nil(&1.path))))
  end

  defp normalize_missing(_refs), do: []

  defp normalize_ref(ref) when is_map(ref) do
    %{
      point: normalize_point(Map.get(ref, :point) || Map.get(ref, "point")),
      path: normalize_point(Map.get(ref, :path) || Map.get(ref, "path"))
    }
  end

  defp normalize_ref(ref) when is_binary(ref) and ref != "", do: %{point: nil, path: ref}
  defp normalize_ref(_ref), do: nil

  defp ref_name(ref) when is_map(ref) do
    case ref_value(ref, :name) do
      name when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  defp ref_name(_ref), do: nil

  defp ref_value(ref, key) when is_map(ref) do
    Map.get(ref, key) || Map.get(ref, Atom.to_string(key))
  end

  defp ref_value(_ref, _key), do: nil
end
