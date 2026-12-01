defmodule EvoDashWeb.ProjectsLive.GitHubTest do
  @moduledoc """
  Pure unit tests for `EvoDashWeb.ProjectsLive.GitHub.maybe_reset/2`, the
  module's ONE per-selection GitHub state reset.

  Every request/scope key the module sets (`:github_status_request`,
  `:github_issues_request`, `:github_fix_request`) carries the spawn-time
  `{ref, target_id, selection}` scope `current_request?/5` matches against, so
  it must be cleared together with the state it guards: a surviving key on a
  node/workspace switch could make a late response from the PREVIOUS selection
  look current.
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.ProjectsLive.GitHub

  @request_keys [:github_status_request, :github_issues_request, :github_fix_request]

  describe "maybe_reset/2" do
    test "a changed selection clears the GitHub state AND every request scope" do
      stale = {make_ref(), nil, "vct:///workspaces/previous"}

      socket =
        socket(%{
          github_status: %{state: :ok, owner: "acme", repo: "widgets"},
          github_status_request: stale,
          github_modal_open: true,
          github_issues: %{GitHub.idle_issues() | status: :ok, issues: [%{number: 1}]},
          github_issues_request: stale,
          github_fixing: 7,
          github_fix_request: stale
        })

      reset = GitHub.maybe_reset(socket, true)

      assert is_nil(reset.assigns.github_status)
      assert reset.assigns.github_modal_open == false
      assert reset.assigns.github_issues == GitHub.idle_issues()
      assert is_nil(reset.assigns.github_fixing)
      for key <- @request_keys, do: assert(is_nil(reset.assigns[key]))
    end

    test "a same-selection re-activation keeps the state and the in-flight scope" do
      socket =
        socket(%{
          github_status: %{state: :ok, owner: "a", repo: "b"},
          github_status_request: {make_ref(), nil, "vct:///workspaces/same"}
        })

      assert GitHub.maybe_reset(socket, false) == socket
    end
  end

  defp socket(overrides) do
    %Phoenix.LiveView.Socket{
      assigns: Map.merge(%{__changed__: nil}, Map.new(overrides)),
      transport_pid: self()
    }
  end
end
