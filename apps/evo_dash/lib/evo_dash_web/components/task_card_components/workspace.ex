defmodule EvoDashWeb.TaskCardComponents.Workspace do
  @moduledoc """
  WORKSPACE presentation for the task card.

  A workspace groups one or more projects (`docs/workspace-model.md` §1): one
  `vct:///workspaces/<slug>` point (an editable slug), one editable display
  name and an ORDERED member list of real git repositories. A task admitted on a
  workspace point is a WORKSPACE RUN — a MULTI-REPO task that writes one
  worktree per member, is never pausable and is never a read-only node with
  zero repositories.

  The card therefore shows the facts the run really owns:

    * `workspace_badges/1` — the display name plus the member count;
    * `workspace_summary/1` — the labelled VCT point of the run;
    * `workspace_panel/1` — the expanded card's panel: the name, the point, the
      ORDERED member roster (`role` / repo name / path) and the
      workspace-context commit, labelled `Workspace context commit` so it can
      never be read as a member-branch commit;
    * `context_facts/1` — the same labelled context commit as one line, used by
      the Agent Message renderer next to the per-member repository badges.

  Every component here is presentational and TOTAL: nil/blank facts render
  nothing, so a legacy task and a half-populated workspace both render safely.
  The facts themselves are read through `EvoDashWeb.WorkspaceFacts` — never
  re-derived here.
  """

  use EvoDashWeb, :html

  @short_sha_length 8

  @doc """
  First 8 characters of a commit sha, or `nil` for a blank/non-binary value.

  A full sha always stays reachable through the rendered badge's `title`.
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
  # Collapsed card — name + member count badges
  # ---------------------------------------------------------------------------

  @doc """
  The COLLAPSED card's workspace badges: the workspace display name plus its
  member count (`1 repo` / `n repos`).

  Deliberately carries NO "Read-only" and no "Virtual node" wording: a
  workspace run writes one worktree per member.
  """
  attr(:name, :string, default: nil)
  attr(:member_count, :integer, default: 0)

  def workspace_badges(assigns) do
    assigns = %{assigns | name: blank_to_nil(assigns.name)}

    ~H"""
    <span :if={@name} class="badge badge-ghost badge-sm gap-1 font-medium">
      <.icon name="hero-share" class="size-3 opacity-70" />
      {@name}
    </span>
    <span :if={@member_count > 0} class="badge badge-ghost badge-sm gap-1 font-medium">
      <.icon name="hero-server-stack" class="size-3 opacity-70" />
      {repo_count_label(@member_count)}
    </span>
    """
  end

  # ---------------------------------------------------------------------------
  # Collapsed card — the VCT point line
  # ---------------------------------------------------------------------------

  @doc """
  The COLLAPSED card's workspace line: the `VCT point` of the run.

  The point wraps (`break-all`) because a point carries no separator a browser
  could break on. When no point is known the workspace NAME is rendered instead
  (the badges then carry no identity of their own), and a blank pair renders
  nothing at all.
  """
  attr(:name, :string, default: nil)
  attr(:point, :string, default: nil)

  def workspace_summary(assigns) do
    assigns = %{
      assigns
      | name: blank_to_nil(assigns.name),
        point: blank_to_nil(assigns.point)
    }

    ~H"""
    <div :if={@point || @name} class="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-1 text-xs">
      <%= if @point do %>
        <span class="text-base-content/60">{gettext("VCT point")}</span>
        <code class="min-w-0 break-all font-mono text-base-content/80">{@point}</code>
      <% else %>
        <span class="text-base-content/60">{gettext("Workspace")}</span>
        <span class="min-w-0 break-words font-medium text-base-content/80">{@name}</span>
      <% end %>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Expanded card — the workspace panel
  # ---------------------------------------------------------------------------

  @doc """
  The EXPANDED card's workspace panel: the display name, the VCT point, the
  ORDERED member roster (`role` / repo name / absolute path, in stored order,
  primary first) and the workspace-context commit.

  `members` accepts the `EvoDashWeb.WorkspaceFacts.members/1` roster (and any
  superset of it, e.g. the `repo_entries/1` rows); the panel reads only
  `:role`, `:name`/`:id` and `:path`. A member whose repository no longer
  resolves renders an explicit missing-path line instead of vanishing.
  """
  attr(:name, :string, default: nil)
  attr(:point, :string, default: nil)
  attr(:members, :list, default: [])
  attr(:context_commit, :string, default: nil)

  def workspace_panel(assigns) do
    assigns = %{
      assigns
      | name: blank_to_nil(assigns.name),
        point: blank_to_nil(assigns.point),
        context_commit: blank_to_nil(assigns.context_commit),
        members: Enum.filter(List.wrap(assigns.members), &is_map/1)
    }

    ~H"""
    <div id="task-workspace-panel" class="task-card-panel p-4 rounded-lg">
      <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
        <h4 class="flex items-center gap-2 text-sm font-semibold">
          <.icon name="hero-server-stack" class="size-4.5 shrink-0 text-primary-standalone" />
          <%!-- zh_CN: 工作区（一个项目 = 一组 Git 仓库成员） --%>
          {gettext("Workspace")}
          <span :if={@name} class="badge badge-ghost badge-sm font-medium">{@name}</span>
        </h4>
        <span :if={@members != []} class="badge badge-ghost badge-sm font-medium">
          {repo_count_label(length(@members))}
        </span>
      </div>

      <dl class="grid grid-cols-1 gap-3 text-xs sm:grid-cols-2">
        <%= if @point do %>
          <div class="min-w-0">
            <dt class="mb-1 text-base-content/60">{gettext("VCT point")}</dt>
            <dd class="break-all font-mono text-base-content/80">{@point}</dd>
          </div>
        <% end %>
        <%= if @context_commit do %>
          <div class="min-w-0">
            <dt class="mb-1 text-base-content/60">{gettext("Workspace context commit")}</dt>
            <dd>
              <span class="badge badge-ghost font-mono" title={@context_commit}>
                <.icon name="hero-code-bracket" class="size-3 mr-1 opacity-60" />
                {short_sha(@context_commit)}
              </span>
            </dd>
          </div>
        <% end %>
      </dl>

      <%= if @members != [] do %>
        <div class="mt-4">
          <h5 class="mb-2 flex items-center gap-1.5 text-2xs font-semibold uppercase tracking-wide text-base-content/60">
            <.icon name="hero-folder" class="size-3" />
            <%!-- zh_CN: 工作区成员仓库（按顺序，第一个为主仓库） --%>
            {gettext("Member repositories")}
          </h5>
          <div class="space-y-1.5">
            <div
              :for={member <- @members}
              class="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-1 rounded-lg border border-base-200 px-3 py-2 text-xs"
            >
              <span class="badge badge-ghost badge-sm font-medium">
                {role_label(Map.get(member, :role))}
              </span>
              <span class="min-w-0 font-medium text-base-content">{member_label(member)}</span>
              <%= if path = blank_to_nil(Map.get(member, :path)) do %>
                <code
                  class="min-w-0 max-w-[32rem] truncate font-mono text-base-content/70"
                  title={path}
                >{path}</code>
              <% else %>
                <span class="text-base-content/60">{gettext("path unavailable")}</span>
              <% end %>
            </div>
          </div>
        </div>
      <% end %>

      <p class="mt-3 text-xs text-base-content/60">
        <%!-- zh_CN: 智能体在这个工作区的成员仓库里工作：每个成员各自有工作树、提交和分支，工作区本身不是 Git 仓库 --%>
        {gettext(
          "This task runs over the workspace: every member repository gets its own worktree, commit and branch, and the workspace itself is not a Git repository."
        )}
      </p>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Result renderer — the labelled workspace-context commit
  # ---------------------------------------------------------------------------

  @doc """
  The workspace-context facts line the Agent Message renderer shows beside the
  per-member repository badges: the `VCT point` and the labelled
  `Workspace context commit` (a commit in the VCT root repository, never on a
  member branch). Renders nothing when neither is known.
  """
  attr(:point, :string, default: nil)
  attr(:commit_sha, :string, default: nil)
  attr(:size_class, :string, default: "text-xs")

  def context_facts(assigns) do
    assigns = %{
      assigns
      | point: blank_to_nil(assigns.point),
        commit_sha: blank_to_nil(assigns.commit_sha)
    }

    ~H"""
    <div
      :if={@point || @commit_sha}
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
      <%= if @commit_sha do %>
        <span class="inline-flex items-center gap-1.5">
          <%!-- zh_CN: 工作区上下文提交 = VCT 根仓库中的提交（不是成员分支的提交） --%>
          <span class="text-2xs font-semibold uppercase tracking-wide text-base-content/60">
            {gettext("Workspace context commit")}
          </span>
          <span class="badge badge-ghost font-mono" title={@commit_sha}>
            <.icon name="hero-code-bracket" class="size-3 mr-1 opacity-60" />
            {short_sha(@commit_sha)}
          </span>
        </span>
      <% end %>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # private helpers
  # ---------------------------------------------------------------------------

  defp repo_count_label(count) when is_integer(count) and count > 0 do
    ngettext("%{count} repo", "%{count} repos", count)
  end

  defp repo_count_label(_count), do: ""

  defp role_label("primary"), do: gettext("Primary")
  defp role_label("member"), do: gettext("Member")
  defp role_label(role) when is_binary(role) and role != "", do: role
  defp role_label(_role), do: gettext("Member")

  # A roster entry's display label: its name, then its stable id, then its path
  # basename — one of them always survives for a normalized member.
  defp member_label(member) do
    blank_to_nil(Map.get(member, :name)) || blank_to_nil(Map.get(member, :id)) ||
      blank_to_nil(Map.get(member, :path)) || gettext("Unnamed member")
  end

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_value), do: nil
end
