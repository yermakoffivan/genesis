defmodule EvoDashWeb.ProjectsLive.FixIssue do
  @moduledoc """
  The ONE shared `:evolve` start path of a GitHub "Fix this issue" launch.

  Callable from a LiveComponent (`EvoDashWeb.WorkbenchGitHub`) and from a
  LiveView alike, so a fix started on `/processes` or `/system` goes through
  exactly the same admission, option policy and task admission as one started
  on `/projects`.

  `start/3` answers `{:ok, task, destination_url}` or `{:error, message}` where
  `message` is the final, already-translated line to flash — the caller only
  flashes and navigates. Nothing is swallowed: every refusal (no usable path,
  an unusable remote node, an invalid model selection, `:no_task_model`, a
  guarded start failure) becomes a value, and a started task is never reported
  as a failure.
  """

  use Gettext, backend: EvoDashWeb.Gettext

  alias EvoGit.TaskRegistry
  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDashWeb.DraftScope
  alias EvoDashWeb.ProjectsLive.GitHub
  alias EvoDashWeb.ProjectsLive.LaunchOptions
  alias EvoDashWeb.WorkbenchComponent

  @type result :: {:ok, map(), String.t()} | {:error, String.t()}

  @doc """
  Starts an `:evolve` task that fixes the issue whose Markdown is `markdown`.

  The admission path is the SELECTION (`DraftScope.exec_path/1`): a workspace
  selection admits its own point, a repository selection its path. The
  objective is an agent prompt (`"Fix <title>\\n\\n<markdown>"`) and is never
  translated.
  """
  @spec start(map(), String.t(), String.t()) :: result()
  def start(assigns, title, markdown) when is_map(assigns) do
    case admission(assigns) do
      {:ok, path} ->
        opts = [path: path, mode: "simple", objective: "Fix #{title}\n\n#{markdown}"]

        with {:ok, opts} <- LaunchOptions.apply(opts, assigns),
             {:ok, task} <- start_task(assigns, opts) do
          {:ok, task, destination_url(assigns)}
        else
          {:error, reason} -> {:error, start_error(reason)}
        end

      {:error, message} ->
        {:error, message}
    end
  end

  def start(_assigns, _title, _markdown) do
    {:error, gettext("Select a workspace before starting a task.")}
  end

  defp admission(assigns) do
    case DraftScope.exec_path(Map.get(assigns, :active_project_path)) do
      path when is_binary(path) and path != "" ->
        if GitHub.usable_node?(assigns) do
          {:ok, path}
        else
          {:error, gettext("Connect to the remote node before starting a task.")}
        end

      _ ->
        {:error, gettext("Select a workspace before starting a task.")}
    end
  end

  defp start_task(assigns, opts) do
    case SafeCall.run(fn -> do_start_task(assigns, opts) end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp do_start_task(assigns, opts) do
    if is_nil(Map.get(assigns, :current_node_id)) do
      TaskRegistry.start_task(:evolve, opts)
    else
      NodeContext.start_task(Map.get(assigns, :current_node), :evolve, opts)
    end
  end

  # No model configured: the launch guard refuses, so nothing was started.
  # Render the SAME friendly, actionable line task submission uses for
  # `:no_task_model` (byte-identical), instead of dumping the raw reason into
  # the generic "Failed to start task" wording.
  # zh_CN: 服务器尚未配置模型，任务未启动，提示用户先去配置模型。
  defp start_error(:no_task_model),
    do: gettext("Configure a model on this server before launching a task.")

  defp start_error(reason),
    do: gettext("Failed to start task: %{reason}", reason: inspect(reason))

  # The destination is the started task's own page; the selection stays what it
  # is (a workspace point stays a point, a repository path stays a path) and a
  # nil selection still produces a valid URL.
  defp destination_url(assigns) do
    WorkbenchComponent.navigation_path("/projects", Map.get(assigns, :current_node_id),
      project: Map.get(assigns, :active_project_path),
      wb_task: "1"
    )
  end
end
