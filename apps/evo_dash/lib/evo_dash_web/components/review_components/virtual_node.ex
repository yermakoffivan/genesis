defmodule EvoDashWeb.ReviewComponents.VirtualNode do
  @moduledoc false

  # zh_CN: VCT virtual node → "VCT 虚拟节点"（任务运行在 VCT 工作区点上，
  # 没有独立分支/工作树/提交，因此评审页只陈述事实、不提供合并动作）

  use EvoDashWeb, :html

  # ---------------------------------------------------------------------------
  # virtual_node_card/1 — the honest substitute for the per-repo cards
  # (no merge, no reject, no PR, no merge-all): states WHAT the task ran on and
  # what was (and was not) recorded.
  # ---------------------------------------------------------------------------

  attr(:point, :string, default: nil)
  attr(:commit_sha, :string, default: nil)
  # The point's OS path on the viewed node, resolved best-effort (nil omits the
  # line entirely).
  attr(:physical_path, :string, default: nil)

  def virtual_node_card(assigns) do
    ~H"""
    <div
      id="review-virtual-node"
      class="rounded-xl border border-base-300 bg-base-100 p-4 sm:p-5 space-y-3"
    >
      <div class="flex items-center gap-2">
        <.icon name="hero-cube-transparent" class="size-4 shrink-0 text-base-content/60" />
        <%!-- zh_CN: VCT 虚拟节点（任务在 VCT 工作区点上原地执行，没有独立分支/工作树） --%>
        <h2 class="text-sm font-semibold text-base-content/85">{gettext("VCT virtual node")}</h2>
      </div>

      <div :if={@point} class="min-w-0">
        <span
          id="review-vct-point"
          class="inline-block max-w-full truncate font-mono text-xs bg-base-200 rounded-md px-1.5 py-0.5 leading-none"
          title={@point}
        >
          {@point}
        </span>
      </div>

      <p
        :if={@physical_path}
        class="font-mono text-xs text-base-content/60 truncate leading-none"
        title={@physical_path}
      >
        {@physical_path}
      </p>

      <p class="text-sm text-base-content/80">
        <%!-- zh_CN: 本任务运行在 VCT 虚拟节点上——没有可合并的分支或提交 --%>
        {gettext("This task ran on a VCT virtual node — nothing to merge.")}
      </p>

      <%= if @commit_sha do %>
        <p class="text-sm text-base-content/80">
          <%!-- zh_CN: 变更已提交到 VCT 根仓库（而非任务分支） --%>
          {gettext("Changes were committed to the VCT root repository.")}
        </p>
      <% end %>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # virtual_node_no_diff/1 — the Files-changed / commit-detail body for a task
  # that produced no code diff at all.
  # ---------------------------------------------------------------------------

  attr(:point, :string, default: nil)

  def virtual_node_no_diff(assigns) do
    ~H"""
    <div
      id="review-virtual-node-no-diff"
      class="rounded-xl border border-base-300 bg-base-100 p-6 text-center space-y-2"
    >
      <.icon name="hero-document-minus" class="size-6 text-base-content/50 mx-auto" />
      <p class="text-sm text-base-content/80">
        <%!-- zh_CN: 虚拟节点不产生代码差异（diff） --%>
        {gettext("A virtual node produces no code diff.")}
      </p>
      <p :if={@point} class="font-mono text-xs text-base-content/60 truncate" title={@point}>
        {@point}
      </p>
    </div>
    """
  end
end
