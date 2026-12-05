defmodule Ankole.Plugins.LarkAdapter.ConnectionCheck do
  @moduledoc false

  alias Ankole.Plugins.LarkAdapter.Config
  alias Ankole.Plugins.LarkAdapter.ConnectionOwner
  alias Ankole.SignalsGateway.Binding
  alias FeishuOpenAPI.{Auth, Error}

  @request_deadline_ms 4_000
  @req_options [
    receive_timeout: 3_000,
    finch: [pool_timeout: 2_000, conn_opts: [transport_opts: [timeout: 2_000]]],
    retry: false
  ]

  # Use the current scope keys from the OpenAnkole setup guide. Feishu also
  # accepts the older group-read scope and its broader read/write equivalent.
  @chat_scopes [
    ~w(im:message:send_as_bot),
    ~w(im:message.p2p_msg:readonly),
    ~w(im:message.group_at_msg:readonly),
    ~w(im:chat:read im:chat:readonly im:chat)
  ]

  @spec check_connection(Binding.t(), map()) ::
          {:ok, map()} | {:error, :binding_config_unavailable}
  def check_connection(%Binding{} = binding, config) do
    with {:ok, config} <- Config.validate_chat_config(config) do
      client = Config.client(config, req_options: @req_options)

      {{status, name, open_id}, missing_scopes} =
        inspect_provider(client, binding.unaddressed_group_message_policy)

      {:ok,
       %{
         bot_status: status,
         bot_name: name,
         bot_open_id: open_id,
         connection_status: connection_status(binding, config),
         missing_scopes: missing_scopes
       }}
    else
      {:error, _reason} -> {:error, :binding_config_unavailable}
    end
  end

  defp inspect_provider(client, group_policy) do
    # A Console probe may read a disabled rule. Fetch a one-time token so the
    # probe cannot start a token refresher for credentials outside live routing.
    case provider_call(fn -> Auth.tenant_access_token(client) end) do
      {:ok, %{token: token}} ->
        opts = [access_token_type: nil, headers: [{"Authorization", "Bearer " <> token}]]
        {status, _name, _open_id} = bot = bot_info(client, opts)
        scopes = if status == :active, do: missing_scopes(client, opts, group_policy)
        {bot, scopes}

      {:error, %Error{code: code}} when code in [10_003, 10_013, 10_014] ->
        {{:credentials_rejected, nil, nil}, nil}

      _unavailable ->
        {{:unavailable, nil, nil}, nil}
    end
  end

  defp bot_info(client, opts) do
    case provider_call(fn -> FeishuOpenAPI.get(client, "bot/v3/info", opts) end) do
      {:ok, %{"bot" => %{} = bot}} ->
        open_id = present_text(bot["open_id"])
        {bot_status(bot["activate_status"], open_id), present_text(bot["app_name"]), open_id}

      _unavailable ->
        {:unavailable, nil, nil}
    end
  end

  defp bot_status(2, open_id) when is_binary(open_id), do: :active
  defp bot_status(0, _open_id), do: :not_installed
  defp bot_status(1, _open_id), do: :disabled
  defp bot_status(3, _open_id), do: :not_enabled
  defp bot_status(4, _open_id), do: :upgrade_pending
  defp bot_status(5, _open_id), do: :license_expired
  defp bot_status(6, _open_id), do: :plan_unavailable
  defp bot_status(_status, _open_id), do: :unavailable

  defp present_text(value) when is_binary(value) and value != "", do: value
  defp present_text(_value), do: nil

  defp connection_status(%Binding{enabled: false}, _config), do: :binding_disabled

  defp connection_status(%Binding{unavailable_reason: reason}, _config) when is_binary(reason),
    do: :binding_unavailable

  defp connection_status(%Binding{agent_uid: agent_uid, name: name}, config),
    do: ConnectionOwner.chat_connection_status(config, {agent_uid, name})

  defp missing_scopes(client, opts, group_policy) do
    case provider_call(fn -> FeishuOpenAPI.get(client, "application/v6/scopes", opts) end) do
      {:ok, %{"data" => %{"scopes" => scopes}}} when is_list(scopes) ->
        granted =
          for %{"scope_name" => scope, "grant_status" => 1} <- scopes,
              into: MapSet.new(),
              do: scope

        required =
          if group_policy in [:record_only, :may_intervene],
            do: @chat_scopes ++ [~w(im:message.group_msg)],
            else: @chat_scopes

        for [preferred | _alternatives] = options <- required,
            not Enum.any?(options, &MapSet.member?(granted, &1)),
            do: preferred

      _unavailable ->
        nil
    end
  end

  defp provider_call(fun) do
    task = Task.async(fun)

    case Task.yield(task, @request_deadline_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _unavailable -> {:error, :timeout}
    end
  end
end
