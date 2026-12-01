defmodule EvoDashWeb.TaskCardComponents.ResultRender do
  @moduledoc """
  Task-result rendering for the task card: `render_result/1,2` (the capped
  in-card body), `render_result_full/1` (the uncapped Full Result modal body),
  `result_copy_text/1` (the copyable plain text) and the shared branch-badge
  truncation class.

  A WORKSPACE run's result carries `repos: %{member_id => …}` plus
  `vct: %{"point" => …, "commit_sha" => …}` for the workspace-context commit
  (`docs/workspace-model.md` §3). The renderer shows the per-member repository
  badges in MEMBER ORDER — which needs the roster, so `render_result/2` accepts
  the task under `:workspace` — and always LABELS the context commit
  `Workspace context commit`, because it lives in the VCT root repository and
  never on a member branch.

  Every fact is read through `EvoDashWeb.WorkspaceFacts`; a legacy result
  (no workspace facts) renders exactly as before.
  """

  use EvoDashWeb, :html

  alias EvoDashWeb.TaskCardComponents
  alias EvoDashWeb.TaskCardComponents.{Repos, Workspace}
  alias EvoDashWeb.WorkspaceFacts

  # ---------------------------------------------------------------------------
  # Public helpers — render_result/2
  # ---------------------------------------------------------------------------

  def render_result(data) do
    render_result(data, [])
  end

  # `{:ok, data}` envelope — unwrap and dispatch on the inner result map.
  def render_result({:ok, data}, opts) when is_map(data), do: render_result(data, opts)

  def render_result({:error, reason}, opts) do
    # `truncate: true` = expanded-card body (capped preview of the inspected
    # reason); `truncate: false` = zoomed view (the modal's own container
    # scrolls, full text).
    truncate = Keyword.get(opts, :truncate, true)
    size_class = if truncate, do: "text-xs", else: "text-sm"
    scroll_class = if truncate, do: "max-h-48 overflow-y-auto", else: ""

    wrapper_class =
      if truncate,
        do: "bg-error/10 border border-error/20 p-3 rounded-xl",
        else: "bg-error/10 border border-error/20 rounded-xl p-4 max-h-[70vh] overflow-y-auto"

    assigns = %{
      reason: TaskCardComponents.text_preview(inspect(reason, limit: :infinity), truncate),
      size_class: size_class,
      wrapper_class: wrapper_class,
      scroll_class: scroll_class
    }

    ~H"""
    <div class={@wrapper_class}>
      <h5 class="text-2xs font-semibold text-error mb-2 uppercase tracking-wide flex items-center gap-1.5">
        <.icon name="hero-x-circle" class="size-3" /> {gettext("Error")}
      </h5>
      <pre class={["whitespace-pre-wrap break-words", @size_class, @scroll_class]}><%= @reason.text %></pre>
      <EvoDashWeb.TaskCardComponents.preview_limit_note preview={@reason} />
    </div>
    """
  end

  def render_result({:exit, reason}, opts) do
    # `truncate: true` = expanded-card body (capped preview of the inspected
    # reason); `truncate: false` = zoomed view (the modal's own container
    # scrolls, full text).
    truncate = Keyword.get(opts, :truncate, true)
    size_class = if truncate, do: "text-xs", else: "text-sm"
    scroll_class = if truncate, do: "max-h-48 overflow-y-auto", else: ""

    wrapper_class =
      if truncate,
        do: "bg-error/10 border border-error/20 p-3 rounded-xl",
        else: "bg-error/10 border border-error/20 rounded-xl p-4 max-h-[70vh] overflow-y-auto"

    assigns = %{
      reason: TaskCardComponents.text_preview(inspect(reason, limit: :infinity), truncate),
      size_class: size_class,
      wrapper_class: wrapper_class,
      scroll_class: scroll_class
    }

    ~H"""
    <div class={@wrapper_class}>
      <h5 class="text-2xs font-semibold text-error mb-2 uppercase tracking-wide flex items-center gap-1.5">
        <.icon name="hero-x-circle" class="size-3" /> {gettext("Crashed")}
      </h5>
      <pre class={["whitespace-pre-wrap break-words", @size_class, @scroll_class]}><%= @reason.text %></pre>
      <EvoDashWeb.TaskCardComponents.preview_limit_note preview={@reason} />
    </div>
    """
  end

  # Plain map result (atom- or string-keyed, in-memory or Codec-decoded). The
  # per-repository badges come from the result's `repos` map — in MEMBER ORDER
  # when the caller hands the workspace task in under `:workspace`, in the
  # legacy "primary first, rest by id" order otherwise — and a WORKSPACE result
  # adds the labelled workspace-context commit line under the body. A result
  # without workspace facts keeps its historical template exactly.
  def render_result(data, opts) when is_map(data) do
    truncate = Keyword.get(opts, :truncate, true)
    repos = repos_for(data, opts)

    case WorkspaceFacts.vct_root_result(data) do
      nil ->
        ordinary_result(%{data: data, truncate: truncate, repos: repos})

      context ->
        assigns = %{
          data: data,
          truncate: truncate,
          repos: repos,
          point: context.point,
          commit_sha: context.commit_sha,
          size_class: if(truncate, do: "text-xs", else: "text-sm")
        }

        ~H"""
        <div class={if @truncate, do: "space-y-3", else: "space-y-4"}>
          <.ordinary_result data={@data} truncate={@truncate} repos={@repos} />
          <Workspace.context_facts
            point={@point}
            commit_sha={@commit_sha}
            size_class={@size_class}
          />
        </div>
        """
    end
  end

  # Fallthrough for a non-map, non-tagged result value: a pretty-inspected
  # preview (the historical behaviour). Kept AFTER the map dispatcher so a map
  # result is never swallowed here.
  def render_result(result, opts) do
    truncate = Keyword.get(opts, :truncate, true)
    size_class = if truncate, do: "text-xs", else: "text-sm"
    scroll_class = if truncate, do: "max-h-48 overflow-y-auto", else: ""

    wrapper_class =
      if truncate,
        do: "bg-base-100 p-3 rounded-xl border border-base-200 overflow-x-auto shadow-inner",
        else: "bg-base-200 rounded-xl p-4 max-h-[70vh] overflow-y-auto"

    assigns = %{
      result:
        TaskCardComponents.text_preview(inspect(result, pretty: true, limit: :infinity), truncate),
      size_class: size_class,
      wrapper_class: wrapper_class,
      scroll_class: scroll_class
    }

    ~H"""
    <pre class={["overflow-x-auto", @size_class, @wrapper_class, @scroll_class]}><%= @result.text %></pre>
    <EvoDashWeb.TaskCardComponents.preview_limit_note preview={@result} />
    """
  end

  # Which repository entries to render: the roster-aware ones only when the
  # caller handed in a workspace task AND the run really is a workspace run —
  # a legacy multi-repo result (including one handed in with a NON-workspace
  # task, or without a task at all) keeps `result_repos/1`'s historical order.
  defp repos_for(data, opts) do
    subject = Keyword.get(opts, :workspace)

    if WorkspaceFacts.workspace?(subject) do
      Repos.workspace_repos(subject, data)
    else
      Repos.result_repos(data)
    end
  end

  # ---------------------------------------------------------------------------
  # The ordinary (non-workspace-specific) body
  # ---------------------------------------------------------------------------

  attr(:data, :map, required: true)
  attr(:truncate, :boolean, default: true)
  attr(:repos, :list, default: nil)

  @doc false
  def ordinary_result(assigns) do
    case assigns.data do
      %{result: result, no_changes: true} when is_binary(result) ->
        no_changes_body(result, assigns.truncate, assigns.repos)

      %{result: result} when is_binary(result) ->
        message_body(result, assigns.truncate, assigns.repos, assigns.data)

      other ->
        inspected_body(other, assigns.truncate)
    end
  end

  # `no_changes: true` — the run finished without touching any repository.
  defp no_changes_body(result, truncate, repos) do
    assigns = %{
      result: TaskCardComponents.text_preview(result, truncate),
      repos: repos,
      truncate: truncate
    }

    ~H"""
    <div class={if @truncate, do: "space-y-3", else: "space-y-4"}>
      <%= if @truncate do %>
        <div class="bg-base-100 p-3 rounded-xl border border-base-200 shadow-inner">
          <div class="text-sm whitespace-pre-wrap break-words max-h-48 overflow-y-auto">
            {@result.text}
          </div>
          <EvoDashWeb.TaskCardComponents.preview_limit_note preview={@result} />
        </div>
        <div class="bg-warning/10 border border-warning/20 p-3 rounded-xl">
          <h5 class="text-2xs font-semibold text-warning mb-2 uppercase tracking-wide flex items-center gap-1.5">
            <.icon name="hero-information-circle" class="size-3" /> {gettext("No Changes")}
          </h5>
          <p class="text-sm text-warning">
            <%!-- zh_CN: agent → "智能体" --%>{gettext(
              "The agent completed without making any changes to the codebase."
            )}
          </p>
        </div>
      <% else %>
        <div class="bg-warning/10 border border-warning/20 rounded-xl p-4 max-h-[70vh] overflow-y-auto">
          <h5 class="text-2xs font-semibold text-warning mb-2 uppercase tracking-wide flex items-center gap-1.5">
            <.icon name="hero-information-circle" class="size-3" /> {gettext("No Changes")}
          </h5>
          <p class="text-sm text-warning">
            <%!-- zh_CN: agent → "智能体" --%>{gettext(
              "The agent completed without making any changes to the codebase."
            )}
          </p>
        </div>
        <div class="bg-success/10 border border-success/20 rounded-xl p-4 max-h-[70vh] overflow-y-auto">
          <h5 class="text-2xs font-semibold text-base-content/70 mb-2 uppercase tracking-wide flex items-center gap-1.5">
            <.icon name="hero-chat-bubble-left-ellipsis" class="size-3" />
            <%!-- zh_CN: Agent → "智能体" --%>{gettext("Agent Message")}
          </h5>
          <pre class="text-sm whitespace-pre-wrap break-words"><%= @result.text %></pre>
        </div>
      <% end %>
      <%= if @repos do %>
        <div>
          <h5 class="text-2xs font-semibold text-base-content/70 mb-2 uppercase tracking-wide flex items-center gap-1.5">
            <.icon name="hero-server-stack" class="size-3" />
            <%!-- zh_CN: 各仓库（工作区成员仓库）的提交与分支 --%>{gettext(
              "Repositories"
            )}
          </h5>
          <EvoDashWeb.TaskCardComponents.result_repos_badges
            repos={@repos}
            size_class={if @truncate, do: "text-xs", else: "text-sm"}
          />
        </div>
      <% end %>
    </div>
    """
  end

  # A completed run with a text result: branch/commit/tag/PR badges plus the
  # per-repository rows (both spellings of "what changed where").
  defp message_body(result, truncate, repos, data) do
    assigns = %{
      result: TaskCardComponents.text_preview(result, truncate),
      repos: repos,
      truncate: truncate,
      commit_sha: Map.get(data, :commit_sha) || Map.get(data, "commit_sha"),
      tag: Map.get(data, :tag) || Map.get(data, "tag"),
      branch_name: Map.get(data, :branch_name) || Map.get(data, "branch_name"),
      pr_url: Map.get(data, :pr_url) || Map.get(data, "pr_url")
    }

    ~H"""
    <div class={if @truncate, do: "space-y-3", else: "space-y-4"}>
      <%= if !@truncate do %>
        <div class="flex flex-wrap gap-2 mb-4">
          <%= if @branch_name do %>
            <span class={[branch_badge_class(), "text-sm"]}>
              <.icon name="hero-code-bracket-square" class="size-4 mr-1 shrink-0" />
              <span class="truncate min-w-0">{@branch_name}</span>
            </span>
          <% end %>
          <%= if @commit_sha do %>
            <span class="badge badge-ghost font-mono text-sm" title={@commit_sha}>
              <.icon name="hero-code-bracket" class="size-4 mr-1" />
              {Workspace.short_sha(@commit_sha)}
            </span>
          <% end %>
          <%= if @tag do %>
            <span class="badge badge-ghost font-mono text-sm">
              <.icon name="hero-tag" class="size-4 mr-1" />
              {@tag}
            </span>
          <% end %>
          <%= if @pr_url do %>
            <a
              href={@pr_url}
              target="_blank"
              class="badge badge-success font-mono text-sm hover:opacity-80 transition-opacity"
            >
              <.icon name="hero-arrow-top-right-on-square" class="size-4 mr-1" />
              {gettext("View PR")}
            </a>
          <% end %>
        </div>
        <%= if @repos do %>
          <div class="mb-4">
            <h5 class="text-2xs font-semibold text-base-content/70 mb-2 uppercase tracking-wide flex items-center gap-1.5">
              <.icon name="hero-server-stack" class="size-3" />
              <%!-- zh_CN: 各仓库（工作区成员仓库）的提交与分支 --%>{gettext(
                "Repositories"
              )}
            </h5>
            <EvoDashWeb.TaskCardComponents.result_repos_badges repos={@repos} size_class="text-sm" />
          </div>
        <% end %>
      <% end %>
      <div class={
        if @truncate,
          do: "bg-base-100 p-3 rounded-xl border border-base-200 shadow-inner",
          else: "bg-success/10 border border-success/20 rounded-xl p-4 max-h-[70vh] overflow-y-auto"
      }>
        <%= if !@truncate do %>
          <h5 class="text-2xs font-semibold text-base-content/70 mb-2 uppercase tracking-wide flex items-center gap-1.5">
            <.icon name="hero-chat-bubble-left-ellipsis" class="size-3" /> {gettext("Agent Message")}
          </h5>
        <% end %>
        <%= if @truncate do %>
          <div class="text-sm whitespace-pre-wrap break-words max-h-48 overflow-y-auto">
            {@result.text}
          </div>
          <EvoDashWeb.TaskCardComponents.preview_limit_note preview={@result} />
        <% else %>
          <pre class="text-sm whitespace-pre-wrap break-words"><%= @result.text %></pre>
        <% end %>
      </div>
      <%= if @truncate do %>
        <div class="flex flex-wrap gap-2 text-xs">
          <%= if @commit_sha do %>
            <span class="badge badge-ghost font-mono" title={@commit_sha}>
              <.icon name="hero-code-bracket" class="size-3 mr-1" />
              {Workspace.short_sha(@commit_sha)}
            </span>
          <% end %>
          <%= if @tag do %>
            <span class="badge badge-ghost font-mono">
              <.icon name="hero-tag" class="size-3 mr-1" />
              {@tag}
            </span>
          <% end %>
          <%= if @branch_name do %>
            <span class={branch_badge_class()}>
              <.icon name="hero-code-bracket-square" class="size-3 mr-1 shrink-0" />
              <span class="truncate min-w-0">{@branch_name}</span>
            </span>
          <% end %>
          <%= if @pr_url do %>
            <a
              href={@pr_url}
              target="_blank"
              class="badge badge-success font-mono hover:opacity-80 transition-opacity"
            >
              <.icon name="hero-arrow-top-right-on-square" class="size-3 mr-1" />
              {gettext("View PR")}
            </a>
          <% end %>
        </div>
        <%= if @repos do %>
          <div>
            <h5 class="text-2xs font-semibold text-base-content/70 mb-2 uppercase tracking-wide flex items-center gap-1.5">
              <.icon name="hero-server-stack" class="size-3" />
              <%!-- zh_CN: 各仓库（工作区成员仓库）的提交与分支 --%>{gettext(
                "Repositories"
              )}
            </h5>
            <EvoDashWeb.TaskCardComponents.result_repos_badges repos={@repos} />
          </div>
        <% end %>
      <% end %>
    </div>
    """
  end

  # Any other map shape — a pretty-inspected preview (historical behaviour).
  defp inspected_body(result, truncate) do
    size_class = if truncate, do: "text-xs", else: "text-sm"
    scroll_class = if truncate, do: "max-h-48 overflow-y-auto", else: ""

    wrapper_class =
      if truncate,
        do: "bg-base-100 p-3 rounded-xl border border-base-200",
        else: "bg-success/10 border border-success/20 rounded-xl p-4 max-h-[70vh] overflow-y-auto"

    assigns = %{
      result:
        TaskCardComponents.text_preview(inspect(result, pretty: true, limit: :infinity), truncate),
      size_class: size_class,
      wrapper_class: wrapper_class,
      scroll_class: scroll_class
    }

    ~H"""
    <pre class={["overflow-x-auto", @size_class, @wrapper_class, @scroll_class]}><%= @result.text %></pre>
    <EvoDashWeb.TaskCardComponents.preview_limit_note preview={@result} />
    """
  end

  # ---------------------------------------------------------------------------
  # Public API — render_result_full/1 renders full task result without truncation
  # ---------------------------------------------------------------------------

  # The Full Result modal is reached from the task LIST, where the only row
  # carrying a result is the lazily-fetched per-card detail. `tasks_live.ex`
  # hands this renderer just the result VALUE, so the WORKSPACE ROSTER (the task
  # row) rides along INSIDE that value under this ONE private key — attached by
  # `EvoDashWeb.ModalHelpers.view_full_result/2` through
  # `with_workspace_roster/2` — and is stripped before anything is rendered. A
  # real result never carries this key (`EvoGit.Store.Codec` atomizes only the
  # known result-data fields), and a legacy task's value is handed over
  # untouched, so its Full Result modal is byte-identical to before.
  @workspace_roster_key :__workspace_roster__

  @doc """
  Returns the result VALUE with the task ROW attached as its workspace roster.

  The Full Result modal renderer (`render_result_full/1`) is handed only a
  result value, never the task it belongs to — so this carries the roster along
  for a WORKSPACE run, which is what lets the modal keep showing each member's
  display name and role in MEMBER ORDER instead of the roster-less `repos` map
  order. Any non-workspace task (and `nil`) answers the value UNCHANGED, so a
  legacy task's modal is byte-compatible.
  """
  @spec with_workspace_roster(term(), term()) :: term()
  def with_workspace_roster({:ok, %{} = data}, roster) do
    if WorkspaceFacts.workspace?(roster) do
      {:ok, Map.put(data, @workspace_roster_key, roster)}
    else
      {:ok, data}
    end
  end

  def with_workspace_roster(%{} = data, roster) do
    if WorkspaceFacts.workspace?(roster) do
      Map.put(data, @workspace_roster_key, roster)
    else
      data
    end
  end

  def with_workspace_roster(result, _roster), do: result

  # `truncate: false` = the Full Result MODAL body: THE complete, uncapped text
  # (no byte cap, no limit note) — reached only by an explicit user action
  # (`view_full_result`) and scrolled by the modal's own container.
  #
  # NOTE: this is a plain render helper, NOT an assigns-based function
  # component. Its single argument is the task RESULT VALUE (historical
  # `assigns`-named parameter): `tasks_live.ex` calls it as
  # `TaskCardComponents.render_result_full(result)`, so it is deliberately
  # declared WITHOUT `attr`/`slot` metadata — callers pass a value, never an
  # assigns map.
  def render_result_full(assigns) do
    case strip_workspace_roster(assigns) do
      {result, nil} -> render_result(result, truncate: false)
      {result, roster} -> render_result(result, truncate: false, workspace: roster)
    end
  end

  @doc """
  Returns the copyable plain-text representation of a task result value.

  Used by both the unzoomed "Agent Message" card copy button and the zoomed
  Full Result modal copy button (`tasks_live.ex`). Success/no-changes results
  copy the raw agent message; error/crash results copy the inspected reason
  (unlimited); anything else falls back to a pretty-inspected representation.

  Deliberately returns the COMPLETE text — this function itself never truncates
  so the Full Result modal (`tasks_live.ex`) can copy the whole thing. The
  in-card copy button deliberately does NOT use the raw value: it bounds its
  HTML-materialized `data-content` through `copy_payload/1` (1 MiB) and renders
  only a preview in the body (`render_result/2` with `truncate: true`).
  """
  def result_copy_text({:ok, %{result: result}}) when is_binary(result), do: result
  def result_copy_text({:error, reason}), do: inspect(reason, limit: :infinity)
  def result_copy_text({:exit, reason}), do: inspect(reason, limit: :infinity)
  def result_copy_text(%{result: result}) when is_binary(result), do: result

  def result_copy_text(result) do
    result |> strip_workspace_roster() |> elem(0) |> inspect(pretty: true, limit: :infinity)
  end

  # Splits the private roster carrier (`with_workspace_roster/2`) back out of a
  # result value: `{clean_result, roster | nil}`. Every value without the key —
  # i.e. every result not produced by `view_full_result/2` and every LEGACY
  # task — comes back byte-identical with a nil roster.
  defp strip_workspace_roster({:ok, %{} = data}) do
    {roster, data} = Map.pop(data, @workspace_roster_key)
    {{:ok, data}, roster}
  end

  defp strip_workspace_roster(%{} = data) do
    {roster, data} = Map.pop(data, @workspace_roster_key)
    {data, roster}
  end

  defp strip_workspace_roster(result), do: {result, nil}

  # Shared truncation classes for branch-name badges (all 3 render sites).
  # daisyUI `.badge` is `display: inline-flex; width: fit-content` with no
  # wrapping, so a long unbreakable branch name (`genesis/agent_<id>`) would
  # force the badge wider than the card. `min-w-0` lets the badge (a flex
  # item) shrink below its content width, the responsive `max-w-*` caps it at
  # narrow widths only (`md:max-w-none` = full name on desktop), and the text
  # itself is wrapped in a `truncate` span — text-overflow ellipsis does NOT
  # apply on the flex badge container itself, only on a block container.
  def branch_badge_class do
    "badge badge-primary font-mono min-w-0 max-w-[10rem] sm:max-w-[14rem] md:max-w-none"
  end
end
