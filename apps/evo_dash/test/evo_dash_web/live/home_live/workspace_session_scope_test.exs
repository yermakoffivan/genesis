defmodule EvoDashWeb.HomeLive.WorkspaceSessionScopeTest do
  @moduledoc """
  Pins the workspace-scoped conversation contract of `/assistant`:

    * a workspace WITH at least one resolvable member is admitted at its
      workspace POINT (as `:path`) as the READ-ONLY workspace-scoped session,
      with the member repositories riding in `:assistant_workspace`;
    * a ZERO-member workspace has nothing to read, so its first message is
      REFUSED at the send path with an inline error — it never silently
      degrades into a general repo-less conversation, and `SessionActions`
      never emits a workspace-scoped admission for it either;
    * the general `/assistant` repo-less path (no selection, a project
      selection) is unchanged, and the refusal is scoped to the session-START
      decision so a live session keeps its own workspace facts.
  """

  use ExUnit.Case, async: true

  alias EvoDashWeb.HomeLive.{SendPath, SessionActions, Workspace}

  @agent_module EvoGit.Agents.SelfReflective
  @refusal "This workspace has no resolvable member repository."

  describe "a workspace with a resolvable member" do
    test "is a workspace selection, not an empty one" do
      workspace = normalize(workspace_selection(members: [member_ref()], missing: []))

      assert workspace.kind == :workspace
      assert Workspace.empty_workspace?(workspace) == false
    end

    test "is admitted at its workspace point as the read-only workspace scope" do
      member = member_ref()
      workspace = normalize(workspace_selection(members: [member], missing: []))

      opts = SessionActions.session_opts("read this workspace", assistant_workspace: workspace)

      # The session stays repo-less because a workspace-scoped assistant has no
      # worktree of its own; the POINT is the admission value and the member
      # repositories are the read/execution scope.
      assert opts[:agent_module] == @agent_module
      assert opts[:repo_less] == true
      assert opts[:session_mode] == :interactive
      assert opts[:path] == workspace.point
      assert opts[:assistant_workspace].kind == :workspace
      assert opts[:assistant_workspace].point == workspace.point
      assert opts[:assistant_workspace].path == workspace.point
      assert [resolved] = opts[:assistant_workspace].members
      assert resolved.path == "/tmp/member"
      assert resolved.point == member.point
      refute opts[:path] == member.path
    end

    test "is never refused by the empty-workspace send gate" do
      workspace = normalize(workspace_selection(members: [member_ref()], missing: []))

      refused =
        SendPath.send_draft(
          socket(%{workspace: workspace, chat_status: :idle, session_id: nil}),
          "read this workspace",
          :queue
        )

      # The send continues past the gate; with no model snapshot loaded the page
      # stops later at the model guard, never at the workspace refusal.
      assert {:noreply, socket} = refused
      refute flash_error(socket) =~ @refusal
      assert socket.assigns.session_id == nil
    end
  end

  describe "a workspace with zero resolvable members" do
    test "is an empty workspace whose members and missing refs are preserved" do
      workspace =
        normalize(workspace_selection(members: [], missing: [%{point: "vct:///projects/gone"}]))

      assert workspace.kind == :workspace
      assert workspace.path == workspace.point
      assert workspace.members == []
      assert Workspace.empty_workspace?(workspace) == true
      assert workspace.missing == [%{point: "vct:///projects/gone", path: nil}]
    end

    test "cannot be admitted as a workspace-scoped session" do
      workspace = normalize(workspace_selection(members: [], missing: []))

      opts = SessionActions.session_opts("read this workspace", assistant_workspace: workspace)

      # No admission path is emitted, so nothing here can build a workspace
      # scope; the page refuses the message before a start (below) instead of
      # letting this repo-less shape become a general chat.
      refute Keyword.has_key?(opts, :path)
      assert opts[:repo_less] == true
      assert opts[:assistant_workspace].kind == :workspace
      assert opts[:assistant_workspace].members == []
    end

    test "is refused with an inline error and starts no session" do
      workspace = normalize(workspace_selection(members: [], missing: []))

      refused =
        SendPath.send_draft(
          socket(%{workspace: workspace, chat_status: :idle, session_id: nil}),
          "read this workspace",
          :queue
        )

      assert {:noreply, socket} = refused
      assert flash_error(socket) =~ @refusal

      # Nothing was optimistically started or queued: no session, no turn in
      # flight, and the draft survives for the retry.
      assert socket.assigns.session_id == nil
      assert socket.assigns.chat_status == :idle
      assert socket.assigns.send_in_flight == false
      assert Map.get(socket.assigns, :send_pending) == nil
      assert Map.get(socket.assigns, :chat_draft) == "read this workspace"
    end

    test "is refused whatever the send policy" do
      workspace = normalize(workspace_selection(members: [], missing: []))

      refused =
        SendPath.send_draft(
          socket(%{workspace: workspace, chat_status: :idle, session_id: nil}),
          "read this workspace",
          :interrupt
        )

      assert {:noreply, refused} = refused
      assert flash_error(refused) =~ @refusal
    end
  end

  describe "the general repo-less /assistant path" do
    test "no selection, a project selection and an unknown member list are not empty" do
      refute Workspace.empty_workspace?(nil)
      refute Workspace.empty_workspace?(%{})
      refute Workspace.empty_workspace?(%{kind: :project, path: "/tmp/project"})
      refute Workspace.empty_workspace?(normalize(project_ref()))

      # Only an EXPLICIT empty member list is an empty workspace: a hand-built
      # shape that carries no member list at all makes no claim either way.
      refute Workspace.empty_workspace?(%{
               kind: :workspace,
               point: "vct:///workspaces/group",
               path: "vct:///workspaces/group"
             })

      assert SessionActions.session_opts("hi")[:repo_less] == true
      refute Keyword.has_key?(SessionActions.session_opts("hi"), :path)
    end

    test "a project selection is not refused by the workspace gate" do
      refused =
        SendPath.send_draft(
          socket(%{workspace: normalize(project_ref()), chat_status: :idle, session_id: nil}),
          "hello",
          :queue
        )

      refute flash_error(refused) =~ @refusal
    end

    test "a LIVE session keeps its own workspace facts (the gate is session start only)" do
      workspace = normalize(workspace_selection(members: [], missing: []))

      refused =
        SendPath.send_draft(
          socket(%{workspace: workspace, chat_status: :running, session_id: 4242}),
          "continue",
          :queue
        )

      # A started session already holds its workspace identity in the core; the
      # dashboard does not re-open the session-start decision on every message.
      refute flash_error(refused) =~ @refusal
    end
  end

  ## Helpers

  defp flash_error({:noreply, socket}), do: flash_error(socket)

  defp flash_error(%{assigns: assigns}) do
    flash = Map.get(assigns, :flash) || %{}
    flash["error"] || flash[:error] || ""
  end

  # The minimal hand-built LiveView socket `SendPath.send_draft/3` needs: a
  # flash map (`put_flash/3` reads it), the viewed node and the send state it
  # guards on.
  defp socket(overrides) do
    %Phoenix.LiveView.Socket{
      assigns:
        Map.merge(
          %{
            __changed__: nil,
            flash: %{},
            current_node: node(),
            current_node_id: nil,
            workspace: nil,
            workspace_loading: false,
            session_attach_pending?: false,
            chat_status: :idle,
            session_id: nil,
            send_in_flight: false,
            chat_draft: "read this workspace",
            workbench_draft_key: nil,
            transcript: [],
            pending_attachments: [],
            model_snapshot: nil,
            model_selection_error: nil,
            model_selection_scope: nil,
            selected_model_id: nil,
            model_spec: nil,
            chat_id: 1,
            assistant_conversation_id: nil
          },
          Map.new(overrides)
        )
    }
  end

  defp project_ref, do: %{path: "/tmp/project", node: node(), node_id: nil, name: "project"}

  defp workspace_selection(opts) do
    point = "vct:///workspaces/team-#{System.unique_integer([:positive])}"

    %{
      kind: :workspace,
      point: point,
      path: point,
      name: "team",
      node: node(),
      node_id: nil,
      members: Keyword.get(opts, :members, []),
      missing: Keyword.get(opts, :missing, [])
    }
  end

  defp member_ref do
    %{
      id: "m1",
      role: "primary",
      name: "member",
      path: "/tmp/member",
      point: "vct:///projects/member-#{System.unique_integer([:positive])}"
    }
  end

  defp normalize(selection) do
    Workspace.normalize(selection) ||
      flunk("selection is not normalizable: #{inspect(selection)}")
  end
end
