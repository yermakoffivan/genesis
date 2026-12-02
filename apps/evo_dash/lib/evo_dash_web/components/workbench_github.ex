defmodule EvoDashWeb.WorkbenchGitHub do
  @moduledoc """
  The ONE owner of GitHub state for the workbench shell.

  It owns upstream detection, the repository status, the issue list with its
  open/closed/all filter, the issues modal and the "Fix this issue" flow — for
  EVERY page that mounts it, so a fix started here is identical to one started
  from any other page. The Source-Control pane (`EvoDashWeb.ProjectGit`) never
  issues its own detection: it renders the status passed from this component
  and opens the modal through the footer hook. The pane portal and the modal
  share a routed LiveView and update from the same repository scope.

  All GitHub data access goes through the node-aware `EvoDash.NodeContext`
  (`gh` runs on the node where the repository lives — local or SSH remote; the
  dashboard never touches gh/git directly). Nothing blocks the caller's
  render: every call runs in a `start_async/4` task (the `EvoDash.Seam` runner
  is resolved in the LiveView process at dispatch time so tests can stub it)
  and reports back with an opaque `{ref, target_id, selection}` scope that is
  compared against the CURRENT request before the result is applied.

  The `detection_path` attr is the PRIMARY member repository's OS path the
  parent resolved — the ONLY path that reaches the `gh` seam. A `vct:` point is
  never given to gh: the selection (`active_project_path`) is only the
  staleness/execution identity.

  The mounting parent forwards its model-picker bundle through `launch_assigns`
  when it has one (the `/projects` task form); that payload is used verbatim.
  Every other page supplies none, so this component loads the bundle ON DEMAND
  — once per repository scope, only when Issues are available — instead of
  letting a fix refuse with `:model_selection_not_loaded`.
  """

  use EvoDashWeb, :live_component

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDash.Seam
  alias EvoDashWeb.{DraftScope, GitHubComponents, ProjectGit}
  alias EvoDashWeb.ProjectsLive.FixIssue
  alias EvoDashWeb.ProjectsLive.GitHub
  alias EvoDashWeb.ProjectsLive.Project

  @issue_states ~w(open closed all)

  attr(:project, :string, default: nil, doc: "the displayed project (workbench selection)")
  attr(:active_project_path, :string, default: nil, doc: "the current selection (identity)")

  attr(:git_project, :string,
    default: nil,
    doc: "the project whose Source-Control pane renders this status"
  )

  attr(:scope_pending?, :boolean,
    default: false,
    doc: "the last checkout is retained only as a candidate while the page resolves its scope"
  )

  attr(:detection_pending?, :boolean,
    default: false,
    doc: "the workspace registry lookup has not yet confirmed the detection path"
  )

  attr(:detection_path, :string,
    default: nil,
    doc:
      "the PRIMARY member repository OS path the upstream is detected in; nil = no resolvable " <>
        "repository, hence no GitHub affordance"
  )

  attr(:current_node_id, :string, default: nil, doc: "the viewed SSH target id (nil = local)")
  attr(:current_node, :atom, default: nil, doc: "the viewed BEAM node (nil while pending)")
  attr(:targets, :list, default: [], doc: "the known remote targets")
  attr(:statuses, :map, default: %{}, doc: "the per-target connection statuses")

  attr(:gate_active?, :boolean,
    default: false,
    doc: "the parent's connection-gate flag (`RemoteGateComponents.gate_active?/1`)"
  )

  attr(:refresh, :boolean,
    default: false,
    doc: "one-shot `send_update` trigger that re-runs detection"
  )

  attr(:launch_assigns, :map,
    default: %{},
    doc:
      "extra assigns for the shared launch policy (`LaunchOptions.apply/2`) — the parent " <>
        "page forwards its model-picker bundle here; a bundle supplied this way always wins " <>
        "over the one loaded on demand"
  )

  @impl true
  def mount(socket), do: {:ok, socket |> assign(:identity, nil) |> reset_state()}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.drop(assigns, [:github_status, :refresh]))

    identity =
      {socket.assigns[:current_node_id], socket.assigns[:current_node],
       socket.assigns[:active_project_path], socket.assigns[:git_project],
       socket.assigns[:detection_path], GitHub.usable_node?(socket.assigns)}

    socket =
      cond do
        socket.assigns.identity != identity or assigns[:refresh] == true ->
          socket |> reset_state() |> assign(:identity, identity)

        confirmation_pending?(socket.assigns) ->
          # Invalidate list and Fix requests without discarding upstream state
          # that still applies if the checkout and primary path are unchanged.
          close_modal(socket)

        true ->
          socket
      end

    {:ok, socket |> maybe_check() |> maybe_load_launch_bundle()}
  end

  @impl true
  def handle_event("open_github_issues", _params, socket) do
    socket =
      if github_available?(socket.assigns),
        do: socket |> close_modal() |> assign(:github_modal_open, true) |> fetch_issues("open"),
        else: socket

    {:noreply, socket}
  end

  def handle_event("close_github_modal", _params, socket), do: {:noreply, close_modal(socket)}

  def handle_event("github_filter_state", %{"state" => state}, socket)
      when state in @issue_states do
    socket =
      if socket.assigns.github_modal_open,
        do: fetch_issues(socket, state),
        else: socket

    {:noreply, socket}
  end

  def handle_event("github_filter_state", _params, socket), do: {:noreply, socket}

  def handle_event("github_fix_issue", %{"number" => number}, socket) when is_binary(number) do
    case Integer.parse(number) do
      {issue_number, ""} when issue_number > 0 -> {:noreply, fix_issue(socket, issue_number)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("github_fix_issue", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async({:github_status_result, path, node, scope}, async_result, socket) do
    {:noreply, handle_status_result(socket, path, node, payload(scope, async_result))}
  end

  def handle_async({:github_issues_result, path, node, state, scope}, async_result, socket) do
    {:noreply, handle_issues_result(socket, path, node, state, payload(scope, async_result))}
  end

  def handle_async({:github_fix_result, path, node, number, scope}, async_result, socket) do
    {:noreply, handle_fix_result(socket, path, node, number, payload(scope, async_result))}
  end

  def handle_async({:launch_bundle_result, identity, ref}, async_result, socket) do
    {:noreply, handle_launch_bundle_result(socket, identity, ref, async_result)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="workbench-github-owner" class="contents">
      <%!-- A portal moves the DOM, not the LiveComponent. The pane keeps the
        routed LiveView (and its footer's event target) as its owner. --%>
      <Phoenix.Component.portal
        :if={git_pane?(assigns)}
        id="workbench-git-portal"
        target="#workbench-git"
      >
        <.live_component
          module={ProjectGit}
          id="workbench-git-content"
          node_id={@current_node_id}
          target={@current_node}
          project={@git_project}
          scope_pending?={assigns[:scope_pending?] == true}
          github_status={footer_status(assigns)}
        />
      </Phoenix.Component.portal>

      <GitHubComponents.issues_modal
        :if={@github_modal_open and github_available?(assigns)}
        github_status={@github_status}
        issues={@github_issues}
        fixing={@github_fixing}
        fix_error={@github_fix_error}
        target={@myself}
      />
    </div>
    """
  end

  defp git_pane?(assigns) do
    project = assigns[:git_project]
    present?(project) and not DraftScope.point?(project) and GitHub.usable_node?(assigns)
  end

  defp footer_status(assigns) do
    if github_available?(assigns) and
         (DraftScope.workspace_point?(assigns[:active_project_path]) or
            assigns[:git_project] == assigns[:detection_path]) do
      assigns.github_status
    end
  end

  defp github_available?(%{github_status: %{state: :ok, owner: owner, repo: repo}} = assigns) do
    not confirmation_pending?(assigns) and present?(owner) and present?(repo) and
      detection_ready?(assigns)
  end

  defp github_available?(_assigns), do: false

  defp confirmation_pending?(assigns) do
    assigns[:scope_pending?] == true or assigns[:detection_pending?] == true
  end

  # --- upstream detection ---------------------------------------------------

  defp detection_ready?(assigns) do
    path = assigns[:detection_path]

    present?(assigns[:active_project_path]) and present?(path) and
      not DraftScope.point?(path) and GitHub.usable_node?(assigns)
  end

  defp maybe_check(socket) do
    if connected?(socket) and not confirmation_pending?(socket.assigns) and
         is_nil(socket.assigns.github_status) and detection_ready?(socket.assigns) do
      socket
      |> assign(:github_status, %{state: :checking, owner: nil, repo: nil})
      |> start_status_request(socket.assigns.detection_path)
    else
      socket
    end
  end

  defp start_status_request(socket, path) do
    node = Map.get(socket.assigns, :current_node)
    scope = new_scope(socket)
    runner = Seam.get(:github_runner) || (&NodeContext.github_upstream/2)

    socket
    |> assign(:github_status_request, scope)
    |> start_async({:github_status_result, path, node, scope}, fn ->
      {:github_request, scope, guarded(fn -> runner.(node, path) end)}
    end)
  end

  # Applies ONLY the current request: a result for a previous selection/request
  # or a status that is no longer `:checking` is dropped.
  defp handle_status_result(socket, path, result_node, {:github_request, scope, result}) do
    if current_request?(socket, :github_status_request, scope, path, result_node) and
         match?(%{state: :checking}, socket.assigns[:github_status]) do
      status =
        case result do
          {:ok, %{gh_available: true, owner: owner, repo: repo}}
          when is_binary(owner) and owner != "" and is_binary(repo) and repo != "" ->
            %{state: :ok, owner: owner, repo: repo}

          _ ->
            %{state: :error, owner: nil, repo: nil}
        end

      socket
      |> assign(github_status_request: nil, github_status: status)
      |> maybe_load_launch_bundle()
    else
      socket
    end
  end

  defp handle_status_result(socket, _path, _result_node, _result), do: socket

  # --- launch bundle (on demand) -------------------------------------------

  # A page without a task form supplies no picker bundle, so the shared launch
  # policy would refuse with `:model_selection_not_loaded`. Load it once per
  # repository scope after detection succeeds. A parent-supplied bundle wins.
  defp maybe_load_launch_bundle(socket) do
    identity = {Map.get(socket.assigns, :current_node_id), Map.get(socket.assigns, :current_node)}

    cond do
      parent_launch_bundle?(socket) ->
        socket

      Map.get(socket.assigns, :launch_bundle_identity) == identity ->
        # Already loaded, loading, or failed for THIS identity: a load is a
        # one-shot, not a retry loop.
        socket

      not connected?(socket) ->
        socket

      not github_available?(socket.assigns) ->
        socket

      true ->
        start_launch_bundle(socket, identity)
    end
  end

  # The load is a cross-node config read on a remote target: it runs in a
  # component-owned `start_async` task wrapped in `EvoDash.SafeCall.run/1`, so
  # the render process never blocks and an exit becomes a value.
  defp start_launch_bundle(socket, {_node_id, current_node} = identity) do
    ref = make_ref()

    socket
    |> assign(launch_bundle_identity: identity, launch_bundle_request: ref)
    |> start_async({:launch_bundle_result, identity, ref}, fn ->
      SafeCall.run(fn -> Project.load_model_selection(current_node || node(), nil) end)
    end)
  end

  # Applies ONLY the current load: an identity switch (or a newer load for the
  # same identity) drops the result instead of reviving a stale bundle.
  defp handle_launch_bundle_result(socket, identity, ref, async_result) do
    if Map.get(socket.assigns, :launch_bundle_request) == ref and
         Map.get(socket.assigns, :launch_bundle_identity) == identity do
      bundle =
        case async_result do
          # The loader's own value (`load_model_selection/2` answers an error
          # tuple) arrives inside `SafeCall.run/1`'s `{:ok, value}`.
          {:ok, {:ok, {:error, reason}}} -> launch_bundle(nil, identity, reason)
          {:ok, {:ok, %{} = data}} -> launch_bundle(data, identity, nil)
          {:ok, {:ok, _other}} -> launch_bundle(nil, identity, :invalid_model_selection_bundle)
          {:ok, {:error, reason}} -> launch_bundle(nil, identity, reason)
          {:exit, reason} -> launch_bundle(nil, identity, reason)
          _other -> launch_bundle(nil, identity, :model_selection_load_failed)
        end

      socket
      |> assign(:launch_bundle_request, nil)
      |> assign(:launch_bundle, bundle)
    else
      socket
    end
  end

  # Exactly the `LaunchOptions` bundle shape `/projects` supplies. On failure the
  # REAL reason is recorded with `ready?: false`, so `LaunchOptions.apply/2`
  # surfaces it instead of starting an implicit Auto launch.
  defp launch_bundle(data, {node_id, current_node}, error) do
    %{
      model_selection: if(is_nil(error), do: data, else: nil),
      model_selection_scope: {node_id, current_node || node()},
      model_selection_ready?: is_nil(error),
      model_selection_error: error,
      pending_model_selection: nil,
      selected_model_spec: nil,
      selected_agent_id: nil,
      quality_level: nil,
      persist_agent_state?: nil
    }
  end

  # `/projects` already forwards its picker bundle: that payload is used
  # verbatim (today's behaviour) and this component never loads its own.
  defp parent_launch_bundle?(socket) do
    case Map.get(socket.assigns, :launch_assigns) do
      map when is_map(map) -> Map.has_key?(map, :model_selection)
      _ -> false
    end
  end

  # The launch payload for one fix: the parent's bundle when it carries one,
  # otherwise the parent's assigns plus this component's on-demand bundle.
  defp launch_assigns(socket) do
    extra =
      case Map.get(socket.assigns, :launch_assigns) do
        map when is_map(map) -> map
        _ -> %{}
      end

    if parent_launch_bundle?(socket) do
      extra
    else
      Map.merge(extra, Map.get(socket.assigns, :launch_bundle) || %{})
    end
  end

  # --- issue list -----------------------------------------------------------

  defp fetch_issues(socket, state) do
    path = Map.get(socket.assigns, :detection_path)

    if github_available?(socket.assigns) do
      node = socket.assigns.current_node
      scope = new_scope(socket)
      runner = Seam.get(:github_issues_runner) || (&NodeContext.list_github_issues/3)

      socket
      |> assign(:github_fix_error, nil)
      |> assign(:github_issues, %{
        status: :loading,
        error: nil,
        state_filter: state,
        issues: []
      })
      |> assign(:github_issues_request, scope)
      |> start_async({:github_issues_result, path, node, state, scope}, fn ->
        {:github_request, scope, guarded(fn -> runner.(node, path, state: state) end)}
      end)
    else
      socket
    end
  end

  defp handle_issues_result(socket, path, result_node, state, {:github_request, scope, result}) do
    issues = socket.assigns.github_issues

    if current_request?(socket, :github_issues_request, scope, path, result_node) and
         socket.assigns.github_modal_open and issues.status == :loading and
         state == issues.state_filter do
      issues =
        case result do
          {:ok, list} when is_list(list) ->
            %{issues | status: :ok, error: nil, issues: list}

          {:error, reason} ->
            %{issues | status: :error, error: reason, issues: []}

          _ ->
            %{issues | status: :error, error: :fetch_failed, issues: []}
        end

      socket
      |> assign(:github_issues_request, nil)
      |> assign(:github_issues, issues)
    else
      socket
    end
  end

  defp handle_issues_result(socket, _path, _result_node, _state, _result), do: socket

  # --- fix issue ------------------------------------------------------------

  defp fix_issue(socket, number) do
    path = Map.get(socket.assigns, :detection_path)

    if socket.assigns.github_modal_open and github_available?(socket.assigns) and
         socket.assigns.github_fixing != number do
      node = socket.assigns.current_node
      scope = new_scope(socket)
      runner = Seam.get(:github_issue_markdown_runner) || (&NodeContext.github_issue_markdown/3)

      socket
      |> assign(:github_fixing, number)
      |> assign(:github_fix_request, scope)
      |> assign(:github_fix_error, nil)
      |> start_async({:github_fix_result, path, node, number, scope}, fn ->
        {:github_request, scope, guarded(fn -> runner.(node, path, number) end)}
      end)
    else
      socket
    end
  end

  defp handle_fix_result(socket, path, result_node, number, {:github_request, scope, result}) do
    if current_request?(socket, :github_fix_request, scope, path, result_node) and
         socket.assigns.github_modal_open and is_integer(number) and number > 0 and
         socket.assigns.github_fixing == number do
      socket =
        socket
        |> assign(:github_fixing, nil)
        |> assign(:github_fix_request, nil)

      case result do
        {:ok, markdown} when is_binary(markdown) ->
          start_fix_task(socket, number, markdown)

        {:error, reason} ->
          assign(socket, :github_fix_error, GitHubComponents.error_message(reason))

        _ ->
          assign(socket, :github_fix_error, GitHubComponents.error_message(:fetch_failed))
      end
    else
      socket
    end
  end

  defp handle_fix_result(socket, _path, _result_node, _number, _result), do: socket

  # The admission path is the SELECTION (a workspace's exec path is its own
  # point), never the detected primary member path.
  defp start_fix_task(socket, number, markdown) do
    title =
      case Enum.find(socket.assigns.github_issues.issues, &(&1[:number] == number)) do
        nil -> "GitHub issue ##{number}"
        issue -> GitHub.issue_title(issue, number)
      end

    extra = launch_assigns(socket)

    case FixIssue.start(Map.merge(extra, socket.assigns), title, markdown) do
      {:ok, task, destination_url} ->
        socket
        |> put_flash(
          :info,
          gettext("%{type} task started with ID: %{id}", type: "Evolve", id: task.id)
        )
        |> close_modal()
        |> push_navigate(to: destination_url)

      # A refusal keeps the modal open: nothing was started, so nothing is
      # navigated to and no success is faked.
      {:error, message} ->
        assign(socket, :github_fix_error, message)
    end
  end

  defp close_modal(socket) do
    assign(socket,
      github_modal_open: false,
      github_issues: GitHub.idle_issues(),
      github_fixing: nil,
      github_issues_request: nil,
      github_fix_request: nil,
      github_fix_error: nil
    )
  end

  # --- shared plumbing ------------------------------------------------------

  defp reset_state(socket) do
    socket
    |> close_modal()
    |> assign(
      github_status: nil,
      github_status_request: nil,
      launch_bundle: nil,
      launch_bundle_identity: nil,
      launch_bundle_request: nil
    )
  end

  defp new_scope(socket) do
    {make_ref(), Map.get(socket.assigns, :current_node_id),
     Map.get(socket.assigns, :active_project_path)}
  end

  # The ref identifies one async request, while the selection and checkout are
  # separate: neither a switch nor a path bounce may reuse an earlier response.
  defp current_request?(socket, key, {ref, target_id, selection} = scope, path, result_node)
       when is_reference(ref) do
    detection_ready?(socket.assigns) and socket.assigns[key] == scope and
      target_id == socket.assigns[:current_node_id] and
      selection == socket.assigns[:active_project_path] and
      path == socket.assigns[:detection_path] and result_node == socket.assigns[:current_node]
  end

  defp current_request?(_socket, _key, _scope, _path, _result_node), do: false

  # The async fun's whole body: the runner call, with every failure mode — a
  # dead node, an RPC timeout, a raise — turned into a value.
  defp guarded(fun) do
    case SafeCall.run(fun) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp payload(_scope, {:ok, payload}), do: payload
  defp payload(scope, {:exit, reason}), do: {:github_request, scope, {:error, reason}}

  defp present?(value), do: is_binary(value) and value != ""
end
