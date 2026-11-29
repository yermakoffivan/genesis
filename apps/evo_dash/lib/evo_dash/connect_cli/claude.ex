defmodule EvoDash.ConnectCLI.Claude do
  @moduledoc """
  The `genesis connect claude` terminal commands: `import` (the default action, also accepted as `connect`) and `status`.

  Claude access comes from the Claude Code CLI credential file that `claude` — or `claude setup-token` plus `CLAUDE_CODE_OAUTH_TOKEN` — leaves on the node, so nothing is signed in here: `import` asks `EvoGit.Auth.ensure_credentials/2` for a usable managed entry (which imports that file on demand) and `status` reports `EvoGit.Auth.credential_status/2` WITHOUT importing anything.
  `import` reads the status first, so an already-usable credential prints an "already available" line instead of re-importing it.

  A vendor login that does not exist yet is INFORMATION, not a failure: the command explains how to log in with the Claude Code CLI and returns `:ok`. Any other credential error is returned unchanged so the caller can render it.
  The auth module is a call-time seam (`opts[:auth]`, default `EvoGit.Auth`), so both the commands and `status_line/1` never read the real home directory in a test.
  """

  @provider :anthropic
  @default_auth EvoGit.Auth

  @already_available "Claude (Anthropic) credentials are already available; nothing to import."
  @connected "Connected Claude (Anthropic) via the Claude Code CLI credentials."

  @missing_credentials """
  No Claude Code CLI credentials were found on this node.
  Run `claude` once and log in (or run `claude setup-token` and export CLAUDE_CODE_OAUTH_TOKEN).
  Then run `genesis connect claude` — it imports that credential into Genesis.\
  """

  @doc """
  Runs one `genesis connect claude <import|status>` command and returns `:ok` or `{:error, reason}`.

  A bare provider runs `import`; `connect` is accepted as the same action.
  """
  @spec run([String.t()], keyword()) :: :ok | {:error, term()}
  def run(args, opts \\ [])

  def run([flag], _opts) when flag in ["help", "-h", "--help"], do: usage()

  def run(positional, opts) when is_list(positional) do
    case positional do
      [] -> import_credentials(opts)
      [command] when command in ["import", "connect"] -> import_credentials(opts)
      ["status"] -> status(opts)
      _other -> usage()
    end
  end

  @doc """
  One line describing the stored Claude credential, shared by the `genesis connect` roster and the `status` command.

  `credential_status/2` never imports: `"Connected via the Claude Code CLI credentials."`, `"Not connected (no Claude Code CLI credentials found)."` or `"Unavailable: <reason>."`.
  """
  @spec status_line(keyword()) :: String.t()
  def status_line(opts \\ []) when is_list(opts), do: render_status_line(credential_status(opts))

  @doc "Prints this provider's usage block."
  @spec usage() :: :ok
  def usage do
    IO.puts("""
    Usage: genesis connect claude <import|status>
    `import` (the default) imports the Claude Code CLI credential file written by `claude` or
    `claude setup-token`; `connect` is accepted as the same action. `status` only reports it.
    Genesis also accepts a CLAUDE_CODE_OAUTH_TOKEN already exported in the environment.
    """)

    :ok
  end

  defp import_credentials(opts) do
    case credential_status(opts) do
      {:ok, _status} ->
        IO.puts(@already_available)
        :ok

      _not_available ->
        import_now(opts)
    end
  end

  defp import_now(opts) do
    case auth(opts).ensure_credentials(@provider, []) do
      :ok ->
        IO.puts(@connected)
        :ok

      {:error, :no_credentials} ->
        IO.puts(@missing_credentials)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp status(opts) do
    case credential_status(opts) do
      {:ok, _status} = status ->
        IO.puts("Claude (Anthropic): #{render_status_line(status)}")
        :ok

      {:error, :no_credentials} = status ->
        IO.puts("Claude (Anthropic): #{render_status_line(status)}")
        IO.puts(@missing_credentials)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp credential_status(opts), do: auth(opts).credential_status(@provider, [])

  defp render_status_line({:ok, _status}), do: "Connected via the Claude Code CLI credentials."

  defp render_status_line({:error, :no_credentials}),
    do: "Not connected (no Claude Code CLI credentials found)."

  defp render_status_line({:error, reason}), do: "Unavailable: #{inspect(reason)}."

  defp auth(opts), do: opts[:auth] || @default_auth
end
