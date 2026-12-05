defmodule Ankole.AIGateway.CodexVision.Cache do
  @moduledoc false

  use GenServer

  @table :ankole_ai_gateway_codex_vision_cache
  @default_ttl_ms :timer.hours(24)
  @sweep_interval_ms :timer.minutes(10)
  @max_entries 4_096
  @max_concurrent_fallbacks 16

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec get(term()) :: {:ok, String.t()} | :miss
  def get(nil), do: :miss

  def get(key) do
    with true <- table_exists?(),
         [{^key, description, expires_at_ms}] <- :ets.lookup(@table, key),
         true <- System.monotonic_time(:millisecond) < expires_at_ms do
      {:ok, description}
    else
      _miss -> :miss
    end
  end

  @spec put(term(), String.t(), pos_integer()) :: :ok
  def put(key, description, ttl_ms \\ @default_ttl_ms)
  def put(nil, _description, _ttl_ms), do: :ok

  def put(key, description, ttl_ms)
      when is_binary(description) and is_integer(ttl_ms) and ttl_ms > 0 do
    if table_exists?() do
      now_ms = System.monotonic_time(:millisecond)

      if :ets.info(@table, :size) >= @max_entries do
        GenServer.cast(__MODULE__, :evict_overflow)
      end

      true = :ets.insert(@table, {key, description, now_ms + ttl_ms})
    end

    :ok
  catch
    :error, :badarg -> :ok
  end

  @spec with_concurrency_limit((-> {:ok, term()} | :error)) :: {:ok, term()} | :error
  def with_concurrency_limit(fun) when is_function(fun, 0) do
    case acquire_slot() do
      {:ok, ref} ->
        try do
          fun.()
        after
          release_slot(ref)
        end

      :none ->
        fun.()

      :saturated ->
        :error
    end
  end

  if Mix.env() == :test do
    @spec reset_for_test() :: :ok
    def reset_for_test do
      if table_exists?(), do: :ets.delete_all_objects(@table)

      try do
        GenServer.call(__MODULE__, :reset_for_test)
      catch
        :exit, {:noproc, _reason} -> :ok
      end
    catch
      :error, :badarg -> :ok
    end
  end

  @impl true
  def init(_opts) do
    _table =
      :ets.new(@table, [
        :named_table,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])

    Process.send_after(self(), :sweep_expired, @sweep_interval_ms)
    {:ok, %{leases: %{}, eviction_pending?: false}}
  end

  @impl true
  def handle_call({:checkout, pid}, _from, state) do
    if map_size(state.leases) >= @max_concurrent_fallbacks do
      {:reply, :saturated, state}
    else
      ref = Process.monitor(pid)
      {:reply, {:ok, ref}, %{state | leases: Map.put(state.leases, ref, pid)}}
    end
  end

  def handle_call({:checkin, ref}, _from, state) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, %{state | leases: Map.delete(state.leases, ref)}}
  end

  if Mix.env() == :test do
    def handle_call(:reset_for_test, _from, state) do
      Enum.each(Map.keys(state.leases), &Process.demonitor(&1, [:flush]))
      {:reply, :ok, %{state | leases: %{}, eviction_pending?: false}}
    end
  end

  @impl true
  def handle_cast(:evict_overflow, %{eviction_pending?: true} = state) do
    {:noreply, state}
  end

  def handle_cast(:evict_overflow, state) do
    case :ets.info(@table, :size) do
      size when is_integer(size) and size >= @max_entries ->
        send(self(), :run_evict_overflow)
        {:noreply, %{state | eviction_pending?: true}}

      _under_limit ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, %{state | leases: Map.delete(state.leases, ref)}}
  end

  def handle_info(:run_evict_overflow, state) do
    case :ets.info(@table, :size) do
      size when is_integer(size) and size >= @max_entries ->
        sweep_expired()

        case :ets.info(@table, :size) do
          after_sweep when is_integer(after_sweep) and after_sweep >= @max_entries ->
            drop_oldest(after_sweep - div(@max_entries, 2))

          _under_limit ->
            :ok
        end

      _under_limit ->
        :ok
    end

    {:noreply, %{state | eviction_pending?: false}}
  end

  def handle_info(:sweep_expired, state) do
    sweep_expired()
    Process.send_after(self(), :sweep_expired, @sweep_interval_ms)
    {:noreply, state}
  end

  defp acquire_slot do
    GenServer.call(__MODULE__, {:checkout, self()})
  catch
    :exit, {:noproc, _reason} -> :none
  end

  defp release_slot(ref) do
    GenServer.call(__MODULE__, {:checkin, ref})
  catch
    :exit, _reason -> :ok
  end

  defp sweep_expired do
    now_ms = System.monotonic_time(:millisecond)

    :ets.foldl(
      fn {key, _desc, expires_at_ms}, :ok ->
        if now_ms >= expires_at_ms, do: :ets.delete(@table, key)
        :ok
      end,
      :ok,
      @table
    )
  catch
    :error, :badarg -> :ok
  end

  defp drop_oldest(count) when count <= 0, do: :ok

  defp drop_oldest(count) do
    @table
    |> :ets.tab2list()
    |> Enum.sort_by(fn {_key, _desc, expires_at_ms} -> expires_at_ms end)
    |> Enum.take(count)
    |> Enum.each(fn {key, _desc, _expires_at_ms} -> :ets.delete(@table, key) end)
  catch
    :error, :badarg -> :ok
  end

  defp table_exists?, do: :ets.info(@table) != :undefined
end
