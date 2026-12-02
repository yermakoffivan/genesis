defmodule EvoDashWeb.ProjectsLive.Overview do
  @moduledoc """
  The Projects page's PROJECT OVERVIEW surface.

  Under the workspace model (`docs/workspace-model.md`) a workspace is the
  top-level unit: selecting one in the palette lands here instead of
  dropping straight into the task composer. The page shows WHAT is selected
  (display name, description, VCT point, node, resolved member repositories and
  the primary member's branch/HEAD), offers choices to write a task, chat with
  the Genesis Assistant, or open Workspace Settings, and lists recent activity
  for that workspace.

  A workspace owns no git repository of its own: its members are real git
  repositories (the first is the primary) and ONE agent scope runs over all of
  them. The workspace's POINT (`vct:///workspaces/<slug>`) is therefore its
  execution/admission path; no member path is ever substituted as the
  execution target.

  ## Contract

    * `visible?/1` decides whether this surface REPLACES the composer. It is
      false for the remote-connection gate, Workspace Settings, an explicit
      compose request and the idle workbench, and true only with a selection
      to describe.
    * `settings?/1` identifies the `:settings` LiveView action, regardless of
      whether its node and selection are ready.
    * `settings_path/1` returns the Workspace Settings patch URL for the current
      selection and node, or nil without a usable selection.
    * `workbench_project/1` is the right dock's SCOPE identity of the selection
      (the workspace point, else the repository point/OS path), stable across
      tabs; `git_project/1` is the OS checkout a Git surface may use — a
      workspace answers its PRIMARY member's path, never its `vct:` point.
    * `workspace_token/1` is the selected workspace point: `active_project.point`
      when it is a binary workspace point, else the point
      `active_project_path` encodes. nil when nothing workspace-shaped is
      selected (a raw OS path still resolving).
    * `scope/1` is the ONE description of the current selection:
      `%{kind: :workspace, name:, path: nil, point:, node_label:, exec_path:
      point, members: [member], missing: [ref], available?: boolean}` for a
      workspace, and
      `%{kind: :project, name:, path:, point:, node_label:, exec_path: path,
      members: [], missing: [], available?: true}` for a raw OS path.
    * `member_options/1` lists the RESOLVED members as `%{key:, label:, path:}`
      (stored order, `key` = member VCT point or raw path).
    * `missing_refs/1` renders a workspace's stored missing/nested refs.
    * `workspace_slug/1` derives the display slug a workspace point encodes.
    * `assistant_path/1` returns the HomeLive workbench-draft URL for a
      confirmed selection. A workspace is confirmed by its OWN point (it owns no
      OS path); an unregistered project must be opened through the project
      picker before it can hand off to the Assistant.
    * `default_draft_path/1` adds the automatic-open policy to that same URL:
      only a visible, explicitly selected overview can advertise it.
    * `draft_id/0` mints the 24-lowercase-hex workbench draft id `HomeLive`
      requires (`byte_size(draft) == 24`).
    * `load/2` reads the async payload off-process —
      `%{git: <snapshot | nil>, tasks: [summary map]}` — never raising: an OS
      path reads its git snapshot plus recent tasks (each half its own
      `EvoDash.SafeCall.run/1`), while a workspace POINT has no git identity
      (`git: nil`) and reads the recent tasks of that point directly (a
      workspace task's `project_path` IS the point — no physical-path RPC).
      It is also the DEFAULT body of the `:projects_overview_runner` seam
      (`EvoDash.Seam.get/2`, chain-scoped, resolved at SPAWN time).
    * `maybe_spawn/1` starts that read in `EvoDash.TaskSupervisor` through
      `EvoDash.SafeCall.start/4` with the tag `{:overview_loaded, seq, node,
      path}` — the message arrives NESTED as `{{:overview_loaded, seq, node,
      path}, result}` — and bumps the monotonic `:overview_load_seq`; a repeat
      for the same `{target_id, node, path}` is a no-op.
    * `overview/1` renders the surface from ONE `page` attribute (the LiveView
      assigns map); it never relies on implicit assigns of its own.

  Every user-facing string is `gettext`-wrapped and the markup uses the
  dashboard's density tokens/scale (no arbitrary pixel sizes, `rounded-lg`
  radii, `border-base-300` borders, `text-base-content/60|70` for meta).
  Nothing here raises: unknown/absent assigns degrade to nil/empty values.
  """

  use EvoDashWeb, :html

  import Phoenix.LiveView, only: [connected?: 1]

  alias EvoDash.NodeContext
  alias EvoDash.ProjectGit
  alias EvoDash.SafeCall
  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ProjectsLive.{ModelSelectionScope, ProjectFlow, StatePersistence, Workspace}
  alias EvoDashWeb.WorkbenchComponent

  @runner_seam :projects_overview_runner
  @workspace_prefix "vct:///workspaces/"
  @recent_task_limit 5
  @draft_id_bytes 12

  @status_atoms ~w(pending running finalizing cancelling pausing paused awaiting_input completed failed cancelled)a
  @status_by_name Map.new(@status_atoms, &{Atom.to_string(&1), &1})

  # ───────────────────────────────────────────────────────────────────────────
  # Visibility
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  True when the overview REPLACES the task composer: no remote-connection gate,
  not Workspace Settings, no explicit compose request (`:compose_task?`), not the
  idle workbench, and a selection to describe.
  """
  @spec visible?(map()) :: boolean()
  def visible?(assigns) when is_map(assigns) do
    overview_available?(assigns) and
      not idle?(assigns) and
      (not is_nil(workspace_token(assigns)) or not is_nil(Map.get(assigns, :active_project)))
  end

  def visible?(_assigns), do: false

  @doc "Whether the current route is Workspace Settings, even if its node or selection is pending."
  @spec settings?(map()) :: boolean()
  def settings?(%{live_action: :settings}), do: true
  def settings?(_assigns), do: false

  @doc """
  True when the URL explicitly asks for the composer (`wb_task=1`, a resume or a
  starting commit) — the `handle_event("compose_task", …)` target state.
  Workspace Settings ignores compose intent, including a stale restored flag.
  """
  @spec compose_task?(map()) :: boolean()
  def compose_task?(assigns) when is_map(assigns),
    do: not settings?(assigns) and Map.get(assigns, :compose_task?) == true

  def compose_task?(_assigns), do: false

  defp overview_available?(assigns) do
    not settings?(assigns) and not EvoDashWeb.RemoteGateComponents.gate_active?(assigns) and
      not compose_task?(assigns)
  end

  defp idle?(assigns), do: Map.get(assigns, :workbench_idle?) == true

  # ───────────────────────────────────────────────────────────────────────────
  # Selection token
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  The selected WORKSPACE point, or nil.

  `active_project.point` wins when it names a workspace; otherwise the point is
  derived from `active_project_path` (which IS the workspace point once the
  selection settles, and a raw OS path only transiently while it resolves).
  """
  @spec workspace_token(map()) :: String.t() | nil
  def workspace_token(assigns) when is_map(assigns) do
    case Map.get(assigns, :active_project) do
      %{point: point} when is_binary(point) and point != "" ->
        if DraftScope.workspace_point?(point), do: point

      _ ->
        nil
    end || workspace_point_from_scope(assigns)
  end

  def workspace_token(_assigns), do: nil

  @doc """
  The selection token of the current page: the workspace point when one is
  selected, else the VCT point/OS path of the draft scope.
  """
  @spec token(map()) :: String.t() | nil
  def token(assigns) when is_map(assigns) do
    workspace_token(assigns) || StatePersistence.draft_scope(assigns)
  end

  def token(_assigns), do: nil

  # `StatePersistence.draft_scope/1` is pure and total (it indexes the assigns
  # map and consults the already-loaded workspace list), so it is called directly:
  # a crash there is a real bug and must surface, not degrade to "no workspace".
  defp workspace_point_from_scope(assigns) do
    assigns |> StatePersistence.draft_scope() |> DraftScope.workspace()
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Scope description
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  Describes the current selection as
  `%{kind: :workspace, name:, path:, point:, node_label:, exec_path:, members:,
  missing:, available?:}` (or the `:project` shape for a raw OS path).

  `exec_path` is what task admission and the Assistant take: the workspace POINT
  for a workspace (the core rewrites it to the workspace's physical directory),
  the absolute OS path for a raw path. No member is ever the execution target.
  """
  @spec scope(map()) :: map()
  def scope(assigns) when is_map(assigns) do
    case workspace_token(assigns) do
      nil -> project_scope(assigns)
      point -> workspace_scope(assigns, point)
    end
  end

  def scope(_assigns), do: project_scope(%{})

  # ───────────────────────────────────────────────────────────────────────────
  # Workbench dock scope (right sidebar identity)
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  The right-dock SCOPE identity of the current selection — the value the
  History dock, the tab rail's project label and the sidebar rows key on.

  It is derived from the SELECTION ALONE (never from the current tab, the
  composer state or the browser draft), so switching tabs never changes it:

    * a WORKSPACE selection answers its POINT
      (`vct:///workspaces/<slug>`) — the workspace is the top-level unit;
    * a plain-repository selection answers the repository's VCT point, else its
      raw absolute OS path.

  nil only when nothing is selected (an unresolved or gated route).
  """
  @spec workbench_project(map()) :: String.t() | nil
  def workbench_project(assigns) when is_map(assigns) do
    case binary(Map.get(assigns, :active_project_path)) do
      nil ->
        nil

      path ->
        if DraftScope.workspace_point?(path), do: path, else: repository_token(assigns, path)
    end
  end

  def workbench_project(_assigns), do: nil

  @doc """
  The OS path a GIT surface may use for the current selection.

  A plain-repository selection answers its own path. A WORKSPACE answers its
  PRIMARY member's checkout (`Workspace.primary_path/1`, the first member with
  `role: "primary"`, else the first member), resolved from the ALREADY-LOADED
  workspace entry — never from the draft or the current tab. A workspace owns
  no OS path of its own, so its `vct:` point must never reach a git, branch or
  Source-Control read; nil until the roster (or a primary member) resolves.
  """
  @spec git_project(map()) :: String.t() | nil
  def git_project(assigns) when is_map(assigns) do
    case binary(Map.get(assigns, :active_project_path)) do
      nil ->
        nil

      path ->
        if DraftScope.workspace_point?(path) do
          assigns |> Workspace.selected() |> Workspace.primary_path() |> DraftScope.path()
        else
          DraftScope.path(path)
        end
    end
  end

  def git_project(_assigns), do: nil

  # A registered repository's point wins over its path; a workspace point is
  # never a repository identity, so it falls back to the path itself.
  defp repository_token(assigns, path) do
    point =
      case Map.get(assigns, :active_project) do
        %{point: point} when is_binary(point) and point != "" ->
          point

        _ ->
          ProjectFlow.link_point_for(Map.get(assigns, :projects) || [], path)
      end

    if DraftScope.workspace_point?(point), do: path, else: point || path
  end

  @doc """
  Patch URL for Workspace Settings on the current node and selection, or nil
  without a selection. A workspace always uses its own point, never a member
  path. No composer or Assistant parameters are carried over.
  """
  @spec settings_path(map()) :: String.t() | nil
  def settings_path(assigns) when is_map(assigns) do
    project = scope(assigns).exec_path

    if present?(project) do
      WorkbenchComponent.navigation_path("/projects/settings", Map.get(assigns, :current_node_id),
        project: project
      )
    end
  end

  def settings_path(_assigns), do: nil

  defp project_scope(assigns) do
    project = Map.get(assigns, :active_project)

    path =
      case project do
        %{path: path} when is_binary(path) and path != "" -> path
        _ -> binary(Map.get(assigns, :active_project_path))
      end

    %{
      kind: :project,
      name: project_name(project, path),
      path: path,
      point: project_point(project, assigns, path),
      node_label: node_label(assigns),
      exec_path: path,
      members: [],
      missing: [],
      available?: true
    }
  end

  # TOTAL over a missing entry: the roster may not have landed yet (a deep link
  # resolves its workspace off-process), and the page must still describe the
  # selection by its point.
  defp workspace_scope(assigns, point) do
    entry = Workspace.selected(assigns)

    %{
      kind: :workspace,
      name: Workspace.display_name(entry, point),
      path: nil,
      point: point,
      node_label: node_label(assigns),
      exec_path: point,
      members: Workspace.resolved_members(entry),
      missing: Workspace.missing_refs(entry),
      available?: Workspace.resolved_members(entry) != []
    }
  end

  defp project_name(project, path) do
    case project do
      %{name: name} when is_binary(name) and name != "" -> name
      _ -> if(is_binary(path), do: Path.basename(path), else: nil)
    end
  end

  defp project_point(project, assigns, path) do
    case project do
      %{point: point} when is_binary(point) and point != "" -> point
      _ -> ProjectFlow.link_point_for(Map.get(assigns, :projects) || [], path)
    end
  end

  @doc """
  The display slug a workspace point encodes (`vct:///workspaces/<slug>`).
  A point that sanitises to nothing is returned verbatim; a non-binary point
  answers nil.
  """
  @spec workspace_slug(String.t() | term()) :: String.t() | nil
  def workspace_slug(point) when is_binary(point) do
    slug =
      point
      |> String.replace_prefix(@workspace_prefix, "")
      |> String.replace(~r/[^A-Za-z0-9_-]+/, "-")
      |> String.trim("-")

    if slug == "", do: point, else: slug
  end

  def workspace_slug(_point), do: nil

  defp node_label(assigns) do
    binary(Map.get(assigns, :current_node_name)) ||
      binary(Map.get(assigns, :current_node_id)) || gettext("Local")
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Workspace members
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  The RESOLVED members of a workspace entry as ordered `%{key:, label:, path:,
  role:}` maps; `key` is the member's VCT point, else its raw OS path.
  """
  @spec member_options(map() | nil) :: [map()]
  def member_options(entry) do
    entry
    |> Workspace.resolved_members()
    |> Enum.flat_map(fn member ->
      path = Workspace.member_path(member)
      key = Workspace.member_point(member) || path

      if is_binary(key) do
        [
          %{
            key: key,
            label: Workspace.member_label(member) || key,
            path: path,
            role: Workspace.member_role(member)
          }
        ]
      else
        []
      end
    end)
  end

  @doc """
  The workspace member refs that did NOT resolve (points/paths as stored), plus
  any nested refs — the honest "what is missing" list.
  """
  @spec missing_refs(map() | nil) :: [String.t()]
  def missing_refs(entry), do: Workspace.missing_refs(entry)

  # ───────────────────────────────────────────────────────────────────────────
  # Assistant hand-off
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  The HomeLive workbench-draft URL for the confirmed selection, or nil when
  there is no usable scope or draft id. No automatic-open policy is applied.

  `wb_project` is the registered project's OS path or the WORKSPACE POINT for a
  confirmed workspace: the Assistant resolves the point itself, so a member
  path is never silently substituted.
  """
  @spec assistant_path(map()) :: String.t() | nil
  def assistant_path(assigns) when is_map(assigns), do: assistant_path(assigns, scope(assigns))
  def assistant_path(_assigns), do: nil

  defp assistant_path(assigns, selection) do
    draft = Map.get(assigns, :overview_draft_id)

    if present?(draft) and confirmed_selection?(selection, assigns) do
      WorkbenchComponent.navigation_path("/assistant", Map.get(assigns, :current_node_id),
        wb_project: assistant_scope(selection),
        wb_draft: draft
      )
    end
  end

  defp assistant_scope(%{kind: :workspace, point: point}), do: point
  defp assistant_scope(%{kind: :project, path: path}), do: path

  @doc """
  The same already-minted Assistant draft URL as the overview link, or nil
  until the selection is confirmed. Requires a visible overview with an explicit
  project or workspace URL selection. Implicit recent-project activation does
  not offer a default draft.

  Confirmation uses the loaded roster and the point itself, never Git state or
  extra I/O. Whether to open the draft depends on the browser's restored rail.
  """
  @spec default_draft_path(map()) :: String.t() | nil
  def default_draft_path(
        %{
          workbench_reconnect_params: %{"project" => selected} = params,
          overview_draft_id: draft
        } = assigns
      ) do
    with true <- present?(selected) and present?(draft) and visible?(assigns),
         false <- ModelSelectionScope.pending_remote?(assigns),
         nil <- assigns[:remote_project_loading],
         nil <- assigns[:workbench_project_selection],
         false <-
           assigns[:project_palette_open] == true or assigns[:workbench_open_requested] == true or
             params["wb_open"] == "1",
         false <-
           Enum.any?(
             ~w(wb_home wb_task wb_git_branch resume_from starting_commit),
             &Map.has_key?(params, &1)
           ),
         selection <- scope(assigns),
         true <- selected == assistant_scope(selection) do
      assistant_path(assigns, selection)
    else
      _ -> nil
    end
  end

  def default_draft_path(_assigns), do: nil

  # A workspace is confirmed by its OWN point: it owns no OS path, so the
  # project-only `absolute_path_for_node?/2` check must not apply to it.
  defp confirmed_selection?(%{kind: :workspace} = selection, assigns),
    do: confirmed_scope?(selection, assigns)

  defp confirmed_selection?(%{exec_path: path} = selection, assigns) do
    ProjectFlow.absolute_path_for_node?(assigns[:current_node] || node(), path) and
      confirmed_scope?(selection, assigns)
  end

  defp confirmed_scope?(%{kind: :workspace, point: point}, _assigns),
    do: not is_nil(DraftScope.workspace(point))

  defp confirmed_scope?(%{kind: :project, path: path} = scope, assigns) do
    point = Map.get(scope, :point)

    DraftScope.point?(point) and
      Enum.any?(as_list(assigns[:projects]), fn entry ->
        Map.get(entry, :path) == path and Map.get(entry, :point) == point
      end)
  end

  defp confirmed_scope?(_scope, _assigns), do: false

  @doc """
  A fresh workbench draft id: `:crypto.strong_rand_bytes(12)` hex-encoded →
  24 lowercase characters, the shape `EvoDashWeb.HomeLive.SessionResolution`
  requires (`byte_size(draft) == 24`).
  """
  @spec draft_id() :: String.t()
  def draft_id do
    @draft_id_bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Async load
  # ───────────────────────────────────────────────────────────────────────────

  @doc """
  Reads the overview payload for `path` on `node` OFF the LiveView process:
  `%{git: <normalized snapshot | nil>, tasks: [summary map]}`.

  An OS path reads its git snapshot plus recent tasks as two independent
  `EvoDash.SafeCall.run/1` boundaries, so an unavailable git repository never
  hides recent tasks and vice versa. A workspace POINT owns no git repository:
  it reports no git identity and reads the recent tasks recorded for that point
  (a workspace task's `project_path` IS the point — no physical-path RPC, no
  File call). A non-binary path reads nothing.
  """
  @spec load(node(), term()) :: %{git: map() | nil, tasks: [map()]}
  def load(node, path) when is_binary(path) and path != "" do
    if DraftScope.point?(path) do
      %{git: nil, tasks: recent_tasks(node, path)}
    else
      %{git: git_snapshot(node, path), tasks: recent_tasks(node, path)}
    end
  end

  def load(_node, _path), do: %{git: nil, tasks: []}

  defp git_snapshot(node, path) do
    case SafeCall.run(fn -> ProjectGit.snapshot(node, path) end) do
      {:ok, {:ok, %{} = snapshot}} -> normalize_snapshot(snapshot)
      _ -> nil
    end
  end

  defp normalize_snapshot(snapshot) do
    %{
      branch: binary(Map.get(snapshot, :branch)),
      commit: binary(Map.get(snapshot, :commit)),
      subject: binary(Map.get(snapshot, :subject))
    }
  end

  defp recent_tasks(node, path) do
    case SafeCall.run(fn ->
           NodeContext.list_tasks_page(node, limit: @recent_task_limit, project_path: path)
         end) do
      {:ok, %{rows: rows}} when is_list(rows) ->
        rows |> Enum.filter(&is_map/1) |> Enum.take(@recent_task_limit)

      _ ->
        []
    end
  end

  @doc """
  Spawns the overview read for the current selection, bumping the monotonic
  `:overview_load_seq` stale guard.

  A read starts only on a connected, visible overview with a new
  `{target_id, node, path}` key and a usable execution path — a project's OS
  path, or a workspace POINT (which is why `path` in the message tag carries the
  point there). A repeat never re-reads and a changed scope discards old
  metadata. The payload arrives as `{{:overview_loaded, seq, node, path},
  result}`; `seq`, `node` and `path` are the caller's stale guards.
  """
  @spec maybe_spawn(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def maybe_spawn(socket) do
    assigns = socket.assigns
    path = scope(assigns).exec_path
    node = Map.get(assigns, :current_node) || node()
    key = load_key(assigns, path)

    cond do
      not connected?(socket) or Map.get(assigns, :overview_loaded_for) == key ->
        socket

      true ->
        seq = (Map.get(assigns, :overview_load_seq) || 0) + 1

        socket =
          assign(socket,
            overview_load_seq: seq,
            overview_loaded_for: nil,
            overview_git: nil,
            overview_tasks: nil
          )

        if key && visible?(assigns) do
          runner = runner()

          case SafeCall.start(self(), {:overview_loaded, seq, node, path}, fn ->
                 runner.(node, path)
               end) do
            {:ok, _pid} -> assign(socket, :overview_loaded_for, key)
            {:error, _reason} -> socket
          end
        else
          socket
        end
    end
  end

  defp load_key(assigns, path) when is_binary(path) and path != "" do
    {Map.get(assigns, :current_node_id), Map.get(assigns, :current_node) || node(), path}
  end

  defp load_key(_assigns, _path), do: nil

  # The runner seam is resolved AT SPAWN TIME through the chain-scoped
  # `EvoDash.Seam.get/2`, so a test can stub the read without reaching another
  # test's page.
  defp runner do
    case EvoDash.Seam.get(@runner_seam) do
      fun when is_function(fun, 2) -> fun
      _ -> &load/2
    end
  end

  # ───────────────────────────────────────────────────────────────────────────
  # Render
  # ───────────────────────────────────────────────────────────────────────────

  attr(:page, :map, default: nil)

  @doc """
  Renders the project overview. Takes the LiveView `page` assigns map and
  derives every value through this module's helpers.
  """
  def overview(assigns) do
    page =
      Map.get(assigns, :page) || Map.get(assigns, :assigns) || assigns

    scope = scope(page)
    entry = if scope.kind == :workspace, do: Workspace.selected(page)
    key = load_key(page, scope.exec_path)
    loaded_for_scope? = not is_nil(key) and Map.get(page, :overview_loaded_for) == key
    assistant_path = assistant_path(page, scope)

    # A workspace is BLOCKED only once its loaded entry proves it has no
    # resolved member: the overview is rendered from the POINT alone before the
    # async roster batch lands, and an unloaded roster must not disable the
    # entry point (that would flash a disabled "New task" on every deep link).
    blocked? =
      scope.kind == :workspace and not is_nil(entry) and
        Map.get(scope, :available?, true) == false

    assigns =
      assign(assigns,
        scope: scope,
        description: entry_description(entry),
        member_options: member_options(entry),
        missing_refs: Map.get(scope, :missing) || [],
        git: if(loaded_for_scope?, do: git_snapshot_assign(page)),
        tasks: if(loaded_for_scope?, do: task_rows(page), else: []),
        assistant_path: assistant_path,
        settings_path: settings_path(page),
        blocked?: blocked?,
        needs_project_picker?:
          scope.kind == :project and not is_nil(key) and is_nil(assistant_path),
        kind_label: kind_label(scope.kind),
        workspace?: scope.kind == :workspace,
        runnable?: is_binary(scope.exec_path) and not blocked?
      )

    ~H"""
    <section
      id="workbench-project-overview"
      class="flex-1 flex flex-col min-h-0 overflow-y-auto"
      aria-labelledby="overview-title"
      data-overview-kind={@scope.kind}
    >
      <div class="space-y-4">
        <header class="space-y-1">
          <p class="text-2xs uppercase tracking-wide text-base-content/60">{@kind_label}</p>
          <h1 id="overview-title" class="text-xl font-semibold" data-overview-name={@scope.name}>
            {@scope.name}
          </h1>
          <p
            :if={@description}
            class="text-sm text-base-content/70"
            data-overview-description
          >
            {@description}
          </p>
          <p class="text-sm text-base-content/70" data-overview-meta>
            {meta_line(@scope, @git)}
          </p>
        </header>

        <div class="flex flex-wrap items-center gap-3">
          <button
            id="overview-new-task"
            type="button"
            phx-click="compose_task"
            class="btn btn-primary"
            disabled={!@runnable?}
          >
            <.icon name="hero-plus" class="size-4" />
            {gettext("New task")}
          </button>
          <.link
            :if={@assistant_path}
            id="overview-chat-assistant"
            navigate={@assistant_path}
            class="btn btn-outline"
          >
            {gettext("Chat with Assistant")}
          </.link>
          <button
            :if={is_nil(@assistant_path)}
            id="overview-chat-assistant"
            type="button"
            class="btn btn-outline"
            aria-describedby={if @needs_project_picker?, do: "overview-assistant-project-picker"}
            disabled
          >
            {gettext("Chat with Assistant")}
          </button>
          <.link
            :if={@settings_path}
            id="overview-project-settings"
            patch={@settings_path}
            class="btn btn-outline"
          >
            <.icon name="hero-cog-6-tooth" class="size-4" />
            {gettext("Workspace Settings")}
          </.link>
        </div>
        <p
          :if={@needs_project_picker?}
          id="overview-assistant-project-picker"
          class="text-sm text-base-content/70"
        >
          {gettext("Open this project through the project picker to chat with Assistant.")}
        </p>

        <dl class="space-y-2 text-sm">
          <div :if={is_binary(@scope.path)} class="flex flex-wrap items-start gap-x-3 gap-y-1">
            <dt class="w-28 shrink-0 text-base-content/60">{gettext("Path")}</dt>
            <dd class="min-w-0 flex-1 font-medium break-all" data-overview-path>
              {@scope.path}
            </dd>
          </div>
          <div :if={is_binary(@scope.point)} class="flex flex-wrap items-start gap-x-3 gap-y-1">
            <dt class="w-28 shrink-0 text-base-content/60">{gettext("VCT point")}</dt>
            <dd class="min-w-0 flex-1 font-mono break-all" data-overview-point>
              {@scope.point}
            </dd>
          </div>
          <div class="flex flex-wrap items-start gap-x-3 gap-y-1">
            <dt class="w-28 shrink-0 text-base-content/60">{gettext("Node")}</dt>
            <dd class="min-w-0 flex-1 font-medium break-all" data-overview-node>
              {@scope.node_label}
            </dd>
          </div>
          <div class="flex flex-wrap items-start gap-x-3 gap-y-1">
            <dt class="w-28 shrink-0 text-base-content/60">{gettext("Branch / HEAD")}</dt>
            <dd class="min-w-0 flex-1 font-medium break-all" data-overview-head>
              <%= if @workspace? do %>
                <%!-- zh_CN: 项目（工作区）本身没有仓库，git 状态按成员仓库各自管理。 --%>
                {gettext("Managed per member repository")}
              <% else %>
                {head_line(@git) || gettext("Unavailable")}
              <% end %>
            </dd>
          </div>
        </dl>

        <div :if={@workspace?} class="space-y-3">
          <ol
            :if={@member_options != [] or @missing_refs != []}
            class="space-y-1 text-sm"
          >
            <li
              :for={member <- @member_options}
              class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5"
              data-overview-member
            >
              <span class={[
                "badge badge-sm shrink-0",
                member.role == "primary" && "badge-primary",
                member.role != "primary" && "badge-ghost"
              ]}>
                {role_label(member.role)}
              </span>
              <span class="font-medium">{member.label}</span>
              <span :if={is_binary(member.path)} class="min-w-0 break-all text-base-content/60">
                {member.path}
              </span>
            </li>
            <li
              :for={ref <- @missing_refs}
              class="flex items-center gap-2 text-base-content/70"
              data-overview-missing
            >
              <.icon name="hero-exclamation-triangle" class="size-4 shrink-0 text-warning" />
              <span class="min-w-0 font-mono break-all">{ref}</span>
              <span class="text-xs">{gettext("missing")}</span>
            </li>
          </ol>

          <div
            :if={@member_options == []}
            role="status"
            class="rounded-lg border border-base-300 bg-base-200 p-4 text-sm"
            id="overview-no-members"
          >
            <p class="font-medium">{Workspace.launch_error_message(:no_resolved_members)}</p>
            <.link
              :if={@blocked? and @settings_path}
              id="overview-add-repository"
              patch={@settings_path}
              class="btn btn-sm btn-outline mt-2"
            >
              {gettext("Add a repository")}
            </.link>
          </div>
        </div>

        <div :if={@tasks != []} class="space-y-2">
          <h2 class="text-lg font-semibold">{gettext("Recent activity")}</h2>
          <ul class="divide-y divide-base-300">
            <li
              :for={task <- @tasks}
              class="flex min-h-[var(--row-h-tall)] items-center gap-3 py-2"
            >
              <% status = status_atom(Map.get(task, :status)) %>
              <div class="min-w-0 flex-1">
                <%= if objective = objective_text(task) do %>
                  <p class="break-words text-sm text-base-content/80">
                    {truncate_string(objective, 120)}
                  </p>
                <% end %>
                <div class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5 text-xs text-base-content/60">
                  <span class="break-all font-mono" data-overview-task-id={task.id}>{task.id}</span>
                  <span>{format_datetime(Map.get(task, :started_at))}</span>
                </div>
              </div>
              <span class={"shrink-0 px-2 py-0.5 text-xs " <> task_status_badge(status)}>
                {task_status_label(status)}
              </span>
            </li>
          </ul>
        </div>
      </div>
    </section>
    """
  end

  defp git_snapshot_assign(page) do
    case Map.get(page, :overview_git) do
      %{} = git -> git
      _ -> nil
    end
  end

  defp task_rows(page) do
    case Map.get(page, :overview_tasks) do
      list when is_list(list) ->
        list
        |> Enum.filter(fn
          %{id: id} -> is_integer(id) or present?(id)
          _ -> false
        end)
        |> Enum.take(@recent_task_limit)

      _ ->
        []
    end
  end

  # A workspace's description (nil for a raw-path project scope, which carries
  # none): read from the loaded entry, never from the derived scope map.
  defp entry_description(entry) do
    case Workspace.description(entry) do
      text when is_binary(text) -> String.trim(text)
      _ -> nil
    end
  end

  defp role_label("primary"), do: gettext("Primary")
  defp role_label(_role), do: gettext("Member")

  # zh_CN: 一个工作区可含多个仓库 → “工作区”；单仓库项目 → “项目”。
  defp kind_label(:workspace), do: gettext("Workspace")
  defp kind_label(_kind), do: gettext("Project")

  defp meta_line(scope, git) do
    [scope.node_label, head_line(git), subject_line(git)]
    |> Enum.filter(&present?/1)
    |> Enum.join(" · ")
  end

  defp head_line(%{branch: branch, commit: commit}) do
    case {branch, short_sha(commit)} do
      {nil, nil} -> nil
      {branch, nil} -> branch
      {nil, sha} -> sha
      {branch, sha} -> branch <> " @ " <> sha
    end
  end

  defp head_line(_git), do: nil

  defp subject_line(%{subject: subject}) when is_binary(subject) and subject != "",
    do: subject

  defp subject_line(_git), do: nil

  defp short_sha(commit) when is_binary(commit) and commit != "",
    do: String.slice(commit, 0, 7)

  defp short_sha(_commit), do: nil

  defp status_atom(status) when is_atom(status) and not is_nil(status), do: status
  defp status_atom(status) when is_binary(status), do: Map.get(@status_by_name, status, :unknown)
  defp status_atom(_status), do: :unknown

  # A task's objective: `opts[:objective]` (falling back to the legacy
  # `opts[:prompt]`), whichever key-map shape the decoded opts carry.
  defp objective_text(task) do
    opts = Map.get(task, :opts)

    text =
      cond do
        is_list(opts) and Keyword.keyword?(opts) ->
          Keyword.get(opts, :objective) || Keyword.get(opts, :prompt)

        is_map(opts) ->
          Map.get(opts, :objective) || Map.get(opts, "objective") ||
            Map.get(opts, :prompt) || Map.get(opts, "prompt")

        true ->
          nil
      end

    if present?(text), do: String.trim(text)
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp binary(value) when is_binary(value) and value != "", do: value
  defp binary(_value), do: nil

  defp as_list(value) when is_list(value), do: value
  defp as_list(_value), do: []
end
