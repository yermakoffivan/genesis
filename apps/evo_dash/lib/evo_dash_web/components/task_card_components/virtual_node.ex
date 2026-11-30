defmodule EvoDashWeb.TaskCardComponents.VirtualNode do
  @moduledoc """
  VCT virtual-node presentation for the task card.

  A virtual node (`vct:///workspaces/<slug>`) owns NO git repository: no
  branch, no worktree, no task commit and no reviewable diff. Its card shows
  the facts it DOES carry — the VCT point, the node's physical OS path (when
  the owning page hands it in through `task_card/1`'s `:virtual_node_path`
  attr) and the best-effort VCT ROOT commit recorded by the run (a commit in
  the VCT root repository, never a task branch) — and hides every repository
  affordance the task cannot honour.

  Every component here is presentational and TOTAL: nil/blank facts render
  nothing, so a legacy task and a half-populated virtual node both render
  safely. The facts themselves are read through `EvoDashWeb.VirtualNodeFacts`.
  """

  use EvoDashWeb, :html

  @short_sha_length 8

  @doc """
  First 8 characters of a VCT root commit sha, or `nil` for a blank/non-binary
  value. A full sha stays reachable through the badge's `title` attribute.
  """
  @spec short_sha(term()) :: String.t() | nil
  def short_sha(sha) when is_binary(sha) do
    case String.trim(sha) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, @short_sha_length)
    end
  end

  def short_sha(_sha), do: nil

  # ---------------------------------------------------------------------------
  # Collapsed card — the RO badge pair
  # ---------------------------------------------------------------------------

  @doc """
  The two badges the COLLAPSED card adds to its existing badge row for a
  virtual node: `Virtual node` plus `Read-only` (the wording precedent is the
  custom-tools panel's read-only module badge).
  """
  def virtual_node_badges(assigns) do
    ~H"""
    <span class="badge badge-ghost badge-sm gap-1 font-medium">
      <.icon name="hero-share" class="size-3 opacity-70" />
      <%!-- zh_CN: 虚拟节点 = 在 VCT 工作区节点上运行的任务（没有自己的 Git 仓库） --%>
      {gettext("Virtual node")}
    </span>
    <span class="badge badge-ghost badge-sm font-medium">{gettext("Read-only")}</span>
    """
  end

  @doc """
  The COLLAPSED card's VCT line: the `VCT point` and — when the page hands it
  in — the node's physical OS path. Renders nothing when neither is known.

  The point wraps (`break-all`) because a point carries no separator a browser
  could break on; the path truncates with the full value in `title`.
  """
  attr(:point, :string, default: nil)
  attr(:path, :string, default: nil)

  def vct_summary(assigns) do
    assigns = %{
      assigns
      | point: blank_to_nil(assigns.point),
        path: blank_to_nil(assigns.path)
    }

    ~H"""
    <div
      :if={@point || @path}
      class="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-1 text-xs"
    >
      <%= if @point do %>
        <span class="text-base-content/60">{gettext("VCT point")}</span>
        <code class="min-w-0 break-all font-mono text-base-content/80">{@point}</code>
      <% end %>
      <%= if @path do %>
        <span :if={@point} class="text-base-content/40">·</span>
        <span class="text-base-content/60">{gettext("Path")}</span>
        <code
          class="min-w-0 max-w-[24rem] truncate font-mono text-base-content/80"
          title={@path}
        >{@path}</code>
      <% end %>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Expanded card — the compact VCT panel
  # ---------------------------------------------------------------------------

  @doc """
  The EXPANDED card's compact VCT panel: the point, the physical path (when
  handed in) and the VCT ROOT commit (when the run recorded one), all labelled
  so the commit can never be read as a task branch commit.
  """
  attr(:point, :string, default: nil)
  attr(:path, :string, default: nil)
  attr(:root_commit, :string, default: nil)

  def vct_panel(assigns) do
    assigns = %{
      assigns
      | point: blank_to_nil(assigns.point),
        path: blank_to_nil(assigns.path),
        root_commit: blank_to_nil(assigns.root_commit)
    }

    ~H"""
    <div class="task-card-panel p-4 rounded-lg">
      <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
        <h4 class="flex items-center gap-2 text-sm font-semibold">
          <.icon name="hero-share" class="size-4.5 shrink-0 text-primary-standalone" />
          <%!-- zh_CN: VCT 虚拟节点（在 VCT 工作区节点上运行，没有自己的仓库/分支/提交） --%>
          {gettext("VCT virtual node")}
        </h4>
        <span class="badge badge-ghost badge-sm font-medium">{gettext("Read-only")}</span>
      </div>
      <dl class="grid grid-cols-1 gap-3 text-xs sm:grid-cols-2">
        <%= if @point do %>
          <div class="min-w-0">
            <dt class="mb-1 text-base-content/60">{gettext("VCT point")}</dt>
            <dd class="break-all font-mono text-base-content/80">{@point}</dd>
          </div>
        <% end %>
        <%= if @path do %>
          <div class="min-w-0">
            <dt class="mb-1 text-base-content/60">{gettext("Path")}</dt>
            <dd class="truncate font-mono text-base-content/80" title={@path}>{@path}</dd>
          </div>
        <% end %>
        <%= if @root_commit do %>
          <div class="min-w-0">
            <dt class="mb-1 text-base-content/60">{gettext("VCT root commit")}</dt>
            <dd>
              <span class="badge badge-ghost font-mono" title={@root_commit}>
                <.icon name="hero-code-bracket" class="size-3 mr-1 opacity-60" />
                {short_sha(@root_commit)}
              </span>
            </dd>
          </div>
        <% end %>
      </dl>
      <p class="mt-3 text-xs text-base-content/60">
        <%!-- zh_CN: 该任务运行在 VCT 工作区节点上：只读访问关联项目，没有自己的分支或工作树 --%>
        {gettext(
          "This task runs on a VCT workspace node: it owns no Git branch or worktree and reads the linked projects."
        )}
      </p>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Result renderer — labelled VCT facts instead of branch/PR/repo badges
  # ---------------------------------------------------------------------------

  @doc """
  The VCT facts line the Agent Message renderer shows in place of the
  branch/PR/repository badges: the `VCT point` and the labelled
  `VCT root commit`. Renders nothing when the result carries neither.
  """
  attr(:point, :string, default: nil)
  attr(:root_commit, :string, default: nil)
  attr(:size_class, :string, default: "text-xs")

  def result_vct_facts(assigns) do
    assigns = %{
      assigns
      | point: blank_to_nil(assigns.point),
        root_commit: blank_to_nil(assigns.root_commit)
    }

    ~H"""
    <div
      :if={@point || @root_commit}
      class={["flex flex-wrap items-center gap-x-3 gap-y-1.5", @size_class]}
    >
      <%= if @point do %>
        <span class="inline-flex min-w-0 items-center gap-1.5">
          <span class="text-2xs font-semibold uppercase tracking-wide text-base-content/60">
            {gettext("VCT point")}
          </span>
          <code class="break-all font-mono text-base-content/80">{@point}</code>
        </span>
      <% end %>
      <%= if @root_commit do %>
        <span class="inline-flex items-center gap-1.5">
          <%!-- zh_CN: VCT root commit = VCT 根仓库中的提交（不是任务分支的提交） --%>
          <span class="text-2xs font-semibold uppercase tracking-wide text-base-content/60">
            {gettext("VCT root commit")}
          </span>
          <span class="badge badge-ghost font-mono" title={@root_commit}>
            <.icon name="hero-code-bracket" class="size-3 mr-1 opacity-60" />
            {short_sha(@root_commit)}
          </span>
        </span>
      <% end %>
    </div>
    """
  end

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil
end
