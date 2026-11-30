defmodule EvoGit.VCT.ExecutableLocation do
  @moduledoc """
  Internal helper of `EvoGit.VCT` that resolves a VCT point to the location a
  process can execute in (`docs/vct-links.md` §3, §6).

  This is the ONE point resolution shared by task admission
  (`EvoGit.TaskRegistry.RuntimeOpts`) and interactive-session start, so both
  execute a point the same way. It is a thin layer over the public reads of
  `EvoGit.VCT` (`resolve/1`, `workspace_point?/1`, `physical_path/1`,
  `link_target/1`, `reconcile/0`), so it carries no state of its own.

  - a WORKSPACE point is marked `workspace?: true`: it executes one directory
    above its member repositories, so the path is its physical directory inside
    the VCT root (the tree is reconciled best effort first);
  - every other link (project, reserved system link) runs in the OS path it
    binds (`workspace?: false`);
  - any failure (no row, an unparseable point, a dead VCT server, ...) answers
    exactly `{:error, :vct_link_unresolvable}`;
  - the success map ALSO carries `virtual_node?:`, the same boolean, purely so
    the one not-yet-migrated reader (`EvoGit.TaskControl`'s point readiness,
    which matches on the old key) keeps working; `workspace?:` is the contract;
  - TOTAL, never raises: a term that is not a `"vct:…"` binary and not an
    `%EvoGit.VCT.Path{}` is `{:error, :vct_link_unresolvable}`.
  """

  alias EvoGit.VCT.Path, as: VctPath

  @doc false
  @spec locate(term()) ::
          {:ok, %{point: String.t(), path: String.t(), workspace?: boolean()}}
          | {:error, :vct_link_unresolvable}
  def locate(point) do
    if point?(point), do: resolve(point), else: {:error, :vct_link_unresolvable}
  end

  # The ONE spelling of "this term names a VCT point": the canonical `vct:`
  # scheme prefix, or the parsed value object (which carries no prefix).
  # Deliberately prefix-based, not parse-based, so an unparseable `"vct:garbage"`
  # is still routed through the resolver (and refused) rather than treated as an
  # OS path.
  defp point?(point) when is_binary(point), do: String.starts_with?(point, "vct:")
  defp point?(%VctPath{}), do: true
  defp point?(_point), do: false

  # The point must RESOLVE (a row exists, whose `point` is canonical) and resolve
  # to a location a process can run in. Both halves answer the SAME refusal.
  defp resolve(point) do
    with {:ok, link} <- EvoGit.VCT.resolve(point),
         {:ok, os_path, workspace?} <- executable_path(link.point) do
      # `virtual_node?:` stays as a COMPATIBILITY alias of `workspace?:` until
      # the remaining reader (`EvoGit.TaskControl`'s point readiness) moves to
      # the workspace wording; it is the same boolean, so no caller's behaviour
      # changes. Remove it once that reader is migrated.
      {:ok,
       %{
         point: link.point,
         path: os_path,
         workspace?: workspace?,
         virtual_node?: workspace?
       }}
    else
      _unresolvable -> {:error, :vct_link_unresolvable}
    end
  end

  # A workspace point executes one level ABOVE its members, so it runs in its
  # PHYSICAL directory (the tree is reconciled first — best effort, total);
  # every other link point executes in the OS path it binds.
  defp executable_path(point) do
    if EvoGit.VCT.workspace_point?(point) do
      _ = EvoGit.VCT.reconcile()

      with {:ok, dir} <- EvoGit.VCT.physical_path(point), do: {:ok, dir, true}
    else
      with {:ok, target} <- EvoGit.VCT.link_target(point), do: {:ok, target, false}
    end
  end
end
