defmodule Ankole.Plugins.LarkAdapter.ConnectionOwner do
  @moduledoc """
  Per-app owner for the Feishu/Lark long-connection client.
  """

  use GenServer

  alias Ankole.Logging
  alias Ankole.Plugins.LarkAdapter.Config
  alias Ankole.Plugins.LarkAdapter.Dispatcher
  alias Ankole.SignalsGateway.AdapterContext
  alias FeishuOpenAPI.WS.Client, as: WSClient

  @registry Ankole.Plugins.LarkAdapter.ConnectionRegistry
  @status_timeout_ms 500

  # Runtime state for one provider app long-connection owner.
  defstruct [
    :key,
    :secret_fingerprint,
    :consumer_fingerprint,
    :consumer_count,
    :consumer_kinds,
    :chat_binding_key,
    :client,
    :dispatcher,
    :ws_pid
  ]

  @doc """
  Starts an owner registered by provider domain and app id.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    config = Keyword.fetch!(opts, :config)
    registry = Keyword.get(opts, :registry, @registry)

    GenServer.start_link(__MODULE__, opts, name: server(config, registry))
  end

  @doc """
  Builds a stable child id so one provider app maps to one supervised owner.
  """
  def child_spec(opts) do
    config = Keyword.fetch!(opts, :config)

    %{
      id: {__MODULE__, Config.connection_key(config)},
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent
    }
  end

  @doc """
  Verifies that an existing owner still matches the requested config and consumers.
  """
  @spec ensure_consumers(GenServer.server(), map(), [map()]) :: {:ok, pid()} | {:error, term()}
  def ensure_consumers(server, config, consumers) do
    GenServer.call(server, {:ensure_consumers, config, consumers})
  end

  @doc """
  Returns lightweight runtime status for tests and operator inspection.
  """
  @spec status(GenServer.server()) :: map()
  def status(server), do: GenServer.call(server, :status)

  @doc """
  Reads the socket status for the chat consumer using the saved credentials.
  The same app can have a directory connection even when chat is unavailable.
  """
  @spec chat_connection_status(map(), {String.t(), String.t()}) ::
          :connected | :upgrading | :disconnected | :unavailable
  def chat_connection_status(config, binding_key) do
    message = {:chat_socket, binding_key, Config.secret_fingerprint(config)}

    case GenServer.call(server(config, @registry), message, @status_timeout_ms) do
      pid when is_pid(pid) -> WSClient.status(pid, @status_timeout_ms)
      nil -> :disconnected
    end
  catch
    :exit, {:timeout, _call} -> :unavailable
    :exit, _reason -> :disconnected
  end

  @spec format_status(term()) :: term()
  @impl true
  def format_status(status) do
    case status do
      %{state: %__MODULE__{} = state} ->
        %{
          status
          | state: %{
              key: state.key,
              secret_fingerprint: short_fingerprint(state.secret_fingerprint),
              consumer_count: state.consumer_count,
              consumer_kinds: state.consumer_kinds,
              ws_pid: state.ws_pid
            }
        }

      _other ->
        status
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    config = Keyword.fetch!(opts, :config)
    consumers = Keyword.get(opts, :consumers, [])
    client = Config.client(config, Keyword.get(opts, :client_opts, []))
    dispatcher = Dispatcher.build(consumers, client: client)

    state = %__MODULE__{
      key: Config.connection_key(config),
      secret_fingerprint: Config.secret_fingerprint(config),
      consumer_fingerprint: consumer_fingerprint(consumers),
      consumer_count: length(consumers),
      consumer_kinds: consumer_kinds(consumers),
      chat_binding_key: Enum.find_value(consumers, &chat_binding_key/1),
      client: client,
      dispatcher: dispatcher
    }

    with {:ok, state} <- start_ws(state) do
      {:ok, state}
    end
  end

  @impl true
  def handle_call({:ensure_consumers, config, consumers}, {from_pid, _tag}, state) do
    cond do
      Config.connection_key(config) != state.key ->
        {:reply, {:error, :connection_key_mismatch}, state}

      Config.secret_fingerprint(config) != state.secret_fingerprint ->
        {:reply, {:error, :conflicting_app_secret}, state}

      consumer_fingerprint(consumers) != state.consumer_fingerprint ->
        # A changed consumer set means the dispatcher behavior changed. Restarting
        # the owner is simpler and safer than patching a live websocket callback.
        {:reply, {:error, :consumer_set_changed}, state}

      true ->
        {:reply, {:ok, from_pid_or_self(from_pid, self())}, state}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       key: state.key,
       consumer_count: state.consumer_count,
       consumer_kinds: state.consumer_kinds,
       ws_pid: state.ws_pid,
       running?: is_pid(state.ws_pid) and Process.alive?(state.ws_pid)
     }, state}
  end

  def handle_call({:chat_socket, binding_key, fingerprint}, _from, state) do
    matches_chat? =
      binding_key == state.chat_binding_key and fingerprint == state.secret_fingerprint

    {:reply, if(matches_chat?, do: state.ws_pid), state}
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, %{ws_pid: pid} = state) do
    Logging.error(
      "lark_adapter.connection_owner.client_exited",
      "lark adapter long-connection client exited",
      %{
        connection_key: inspect(state.key),
        reason: inspect(reason)
      }
    )

    {:stop, reason, %{state | ws_pid: nil}}
  end

  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp start_ws(state) do
    case FeishuOpenAPI.WS.Client.start_link(client: state.client, dispatcher: state.dispatcher) do
      {:ok, pid} -> {:ok, %{state | ws_pid: pid}}
      {:error, _reason} = error -> error
    end
  end

  defp consumer_fingerprint(consumers) do
    # The consumer records are internal trusted terms. Hashing the term binary is
    # enough to detect local dispatcher changes without keeping large config copies.
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(consumers))
    |> Base.encode16(case: :lower)
  end

  defp consumer_kinds(consumers) do
    consumers
    |> Enum.map(&Map.get(&1, :kind))
    |> Enum.sort()
  end

  defp chat_binding_key(%{kind: :chat, context: %AdapterContext{} = context}),
    do: {context.agent_uid, context.binding_name}

  defp chat_binding_key(_consumer), do: nil

  defp server(config, registry), do: {:via, Registry, {registry, Config.connection_key(config)}}

  defp short_fingerprint(value) when is_binary(value) and byte_size(value) >= 8,
    do: String.slice(value, 0, 8)

  defp short_fingerprint(_value), do: :redacted

  defp from_pid_or_self(pid, self_pid) when pid == self_pid, do: self_pid
  defp from_pid_or_self(_pid, self_pid), do: self_pid
end
