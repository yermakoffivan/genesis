defmodule EvoDashWeb.VirtualNodeFacts do
  @moduledoc """
  COMPATIBILITY facade over `EvoDashWeb.WorkspaceFacts`.

  The "virtual node" reading of a workspace task (a read-only run with zero
  repositories) is retired: a workspace task is a multi-repo workspace run
  (`docs/workspace-model.md` §3). Every reader here now delegates to
  `EvoDashWeb.WorkspaceFacts`, so the older call sites keep compiling while
  their behaviour follows the workspace model:

    * `vct_root_result/1`, `vct_root_commit/1`, `vct_root_point/1` read the
      result's `vct` entry — the workspace-context commit in the VCT root
      repository;
    * `vct_point/1` answers the task's workspace point;
    * `virtual_node?/1` answers the HISTORICAL `:virtual_node == true` opt
      (`WorkspaceFacts.legacy_virtual_node?/1`), never a live presentation
      branch.

  New code uses `EvoDashWeb.WorkspaceFacts` directly.
  """

  defdelegate opts(subject), to: EvoDashWeb.WorkspaceFacts
  defdelegate vct_root_result(result), to: EvoDashWeb.WorkspaceFacts
  defdelegate vct_root_commit(result), to: EvoDashWeb.WorkspaceFacts
  defdelegate vct_root_point(result), to: EvoDashWeb.WorkspaceFacts
  defdelegate vct_point(subject), to: EvoDashWeb.WorkspaceFacts

  defdelegate virtual_node?(subject),
    to: EvoDashWeb.WorkspaceFacts,
    as: :legacy_virtual_node?
end
