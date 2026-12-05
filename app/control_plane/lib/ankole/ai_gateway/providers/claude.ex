defmodule Ankole.AIGateway.Providers.Claude do
  @moduledoc """
  Anthropic Claude Messages provider.
  """

  use Ankole.AIGateway.ProviderDSL

  alias Ankole.AIGateway.OpenAIError
  alias Ankole.AIGateway.ProviderConnectionCheck
  alias Ankole.AIGateway.ReasoningEffort
  alias Ankole.AIGateway.UniversalAIRequest

  @anthropic_version "2023-06-01"
  @reasoning_effort_map %{
    "none" => "none",
    "minimal" => "minimal",
    "low" => "low",
    "medium" => "medium",
    "high" => "high",
    "xhigh" => "max"
  }

  provider :claude do
    label(%{"default" => "Claude", "zh-Hans-CN" => "Claude"})
    base_url("https://api.anthropic.com", advanced: true)

    setting(:api_key, encrypted: true, scope: :credential)

    setting(:auth_mode,
      type: :select,
      default: "api_key",
      options: ~w(api_key auth_token oauth),
      scope: :credential,
      advanced: true
    )

    setting(:headers, type: :map, advanced: true)
    setting(:anthropic_version, default: @anthropic_version, advanced: true)
    setting(:anthropic_beta, advanced: true)
    setting(:messages_path, default: "v1/messages", advanced: true)

    setting(:reasoningEffort,
      type: :select,
      default: ReasoningEffort.default(),
      options: ReasoningEffort.values(@reasoning_effort_map),
      scope: :request
    )

    setting(:structuredOutputMode, scope: :request, advanced: true)
    setting(:toolStreaming, type: :boolean, scope: :request, advanced: true)
    setting(:taskBudget, scope: :request, advanced: true)
    setting(:speed, scope: :request, advanced: true)
    setting(:inferenceGeo, scope: :request, advanced: true)
    setting(:anthropicBeta, scope: :request, advanced: true)
    setting(:contextManagement, type: :map, scope: :request, advanced: true)

    language_model do
      upstream(:sse)
      api_resolver(:anthropic_messages)
      prepare(:prepare_language_model)
      supports_parallel_tool_calls()
    end
  end

  @doc """
  Builds an Anthropic Messages request.

  Anthropic keeps version and beta behavior in headers, so the provider adds
  those headers while the Rust `anthropic_messages` resolver owns stream
  normalization.
  """
  def prepare_language_model(ctx) do
    ctx
    |> UniversalAIRequest.new(ctx.settings[:messages_path] || "v1/messages", :anthropic_messages)
    |> UniversalAIRequest.put_new_setting_header("anthropic-version", :anthropic_version)
    |> maybe_put_beta(ctx.settings[:anthropic_beta])
    |> put_auth(ctx)
    |> ReasoningEffort.put_provider_options(ctx,
      target: :output_config,
      map: @reasoning_effort_map
    )
    |> put_default_cache_control(ctx)
  end

  @doc """
  Prepares an Anthropic connection check using the same version/auth headers as model requests.
  """
  @impl true
  def prepare_connection_check(ctx) when is_map(ctx) do
    headers =
      ctx
      |> UniversalAIRequest.raw_headers()
      |> UniversalAIRequest.put_new_header(
        "anthropic-version",
        ctx.settings[:anthropic_version] || @anthropic_version
      )
      |> maybe_put_beta(ctx.settings[:anthropic_beta])
      |> put_auth(ctx)

    ProviderConnectionCheck.get(ctx, "v1/models", headers: headers)
  end

  @max_cache_control_breakpoints 4

  # Anthropic Messages caches a prompt prefix only when `cache_control` is
  # supplied. Top-level ephemeral `cache_control` enables automatic prefix
  # caching across system instructions, tools, and conversation turns while
  # enforcing the global 4-breakpoint budget and 1h-before-5m TTL ordering
  # without ever reordering message content blocks.
  defp put_default_cache_control({:error, _reason} = error, _ctx), do: error

  defp put_default_cache_control(%UniversalAIRequest{} = request, ctx) do
    provider_options = request.provider_options || %{}
    req = if is_map(ctx.request), do: ctx.request, else: %{}

    with {:ok, explicit_count} <- validate_cache_controls(req, provider_options) do
      explicit_top_level? =
        Map.has_key?(provider_options, "cache_control") or Map.has_key?(req, "cache_control")

      cond do
        explicit_top_level? ->
          request

        explicit_count >= @max_cache_control_breakpoints ->
          request

        last_cacheable_block_ttl(req, provider_options) == :h1 ->
          request

        true ->
          UniversalAIRequest.put_provider_options(
            request,
            Map.put(provider_options, "cache_control", %{"type" => "ephemeral"})
          )
      end
    else
      {:error, {:invalid_request, message}} ->
        error = OpenAIError.invalid("cache_control", "invalid_request", message)
        {:error, %{error | status: 422}}
    end
  end

  defp validate_cache_controls(req, provider_options) do
    breakpoints = collect_cache_controls(req, provider_options)

    with {:ok, ttls} <- parse_cache_control_ttls(breakpoints),
         :ok <- enforce_breakpoint_budget(ttls),
         :ok <- enforce_ttl_ordering(ttls) do
      {:ok, length(ttls)}
    end
  end

  defp collect_cache_controls(req, provider_options) do
    tools = Map.get(req, "tools") || Map.get(provider_options, "tools")

    system_source = cache_system_source(req, provider_options)

    input = Map.get(req, "input", Map.get(provider_options, "input"))

    top_level = Map.get(req, "cache_control", Map.get(provider_options, "cache_control"))

    collect_tool_cache_controls(tools) ++
      collect_system_cache_controls(system_source) ++
      collect_message_list_cache_controls(input) ++
      maybe_cache_control(%{"cache_control" => top_level})
  end

  defp cache_system_source(req, provider_options) do
    instructions = Map.get(req, "instructions", Map.get(provider_options, "instructions"))
    system = Map.get(req, "system", Map.get(provider_options, "system"))

    if useful_request_value?(instructions), do: instructions, else: system
  end

  defp collect_tool_cache_controls(tools) when is_list(tools) do
    Enum.flat_map(tools, fn
      %{"type" => "namespace", "tools" => ns_tools} = ns when is_list(ns_tools) ->
        case List.pop_at(ns_tools, -1) do
          {nil, []} ->
            []

          {last, preceding} ->
            tail =
              case {maybe_cache_control(last), maybe_cache_control(ns)} do
                {[child], [parent]} -> [{:shared_tool_breakpoint, child, parent}]
                {child, parent} -> child ++ parent
              end

            collect_tool_cache_controls(preceding) ++ tail
        end

      %{} = tool ->
        maybe_cache_control(tool)

      _other ->
        []
    end)
  end

  defp collect_tool_cache_controls(_tools), do: []

  defp collect_system_cache_controls(blocks) when is_list(blocks) do
    Enum.flat_map(blocks, fn
      %{} = block -> maybe_cache_control(block)
      _other -> []
    end)
  end

  defp collect_system_cache_controls(%{} = block), do: maybe_cache_control(block)
  defp collect_system_cache_controls(_system), do: []

  defp collect_message_list_cache_controls(items) when is_list(items) do
    Enum.flat_map(items, &collect_message_cache_controls/1)
  end

  defp collect_message_list_cache_controls(_items), do: []

  defp collect_message_cache_controls(%{} = item) do
    own =
      case item["type"] do
        type when type in ["function_call", "function_call_output"] -> maybe_cache_control(item)
        _other -> []
      end

    content =
      case Map.get(item, "content") do
        blocks when is_list(blocks) ->
          Enum.flat_map(blocks, &collect_content_block_cache_controls/1)

        _other ->
          []
      end

    output =
      case Map.get(item, "output") do
        blocks when is_list(blocks) ->
          Enum.flat_map(blocks, &collect_content_block_cache_controls/1)

        _other ->
          []
      end

    content ++ output ++ own
  end

  defp collect_message_cache_controls(_item), do: []

  defp collect_content_block_cache_controls(%{} = block) do
    nested =
      case Map.get(block, "content") do
        inner when is_list(inner) ->
          Enum.flat_map(inner, &collect_content_block_cache_controls/1)

        _other ->
          []
      end

    nested ++ maybe_cache_control(block)
  end

  defp collect_content_block_cache_controls(_block), do: []

  defp maybe_cache_control(%{"cache_control" => cc}) when not is_nil(cc), do: [cc]
  defp maybe_cache_control(_map), do: []

  defp parse_cache_control_ttls(breakpoints) do
    Enum.reduce_while(breakpoints, {:ok, []}, fn breakpoint, {:ok, acc} ->
      case parse_cache_control_ttl(breakpoint) do
        {:ok, ttl} -> {:cont, {:ok, [ttl | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, ttls} -> {:ok, Enum.reverse(ttls)}
      {:error, _reason} = error -> error
    end
  end

  defp parse_cache_control_ttl({:shared_tool_breakpoint, child, parent}) do
    with {:ok, child_ttl} <- parse_cache_control_ttl(child),
         {:ok, parent_ttl} <- parse_cache_control_ttl(parent) do
      if child_ttl == parent_ttl do
        {:ok, child_ttl}
      else
        {:error,
         {:invalid_request, "A namespace and its last tool must use the same cache_control TTL."}}
      end
    end
  end

  defp parse_cache_control_ttl(%{"type" => "ephemeral"} = cc) do
    case Map.get(cc, "ttl") do
      nil ->
        {:ok, :m5}

      "5m" ->
        {:ok, :m5}

      "1h" ->
        {:ok, :h1}

      _invalid ->
        {:error, {:invalid_request, "Claude cache_control ttl must be \"5m\" or \"1h\"."}}
    end
  end

  defp parse_cache_control_ttl(_invalid) do
    {:error, {:invalid_request, "Claude cache_control must be an ephemeral object."}}
  end

  defp enforce_breakpoint_budget(ttls) when length(ttls) <= @max_cache_control_breakpoints,
    do: :ok

  defp enforce_breakpoint_budget(_ttls) do
    {:error, {:invalid_request, "Claude requests support at most 4 cache_control breakpoints."}}
  end

  defp enforce_ttl_ordering(ttls) do
    Enum.reduce_while(ttls, :ok, fn
      :h1, :ok ->
        {:cont, :ok}

      :m5, :ok ->
        {:cont, :seen_5m}

      :m5, :seen_5m ->
        {:cont, :seen_5m}

      :h1, :seen_5m ->
        {:halt,
         {:error,
          {:invalid_request,
           "Claude cache_control breakpoints with 1h TTL must precede 5m TTL breakpoints."}}}
    end)
    |> case do
      {:error, _reason} = error -> error
      _valid -> :ok
    end
  end

  defp useful_request_value?(nil), do: false
  defp useful_request_value?(""), do: false
  defp useful_request_value?([]), do: false
  defp useful_request_value?(_value), do: true

  defp last_cacheable_block_ttl(req, provider_options) do
    input = Map.get(req, "input", Map.get(provider_options, "input"))

    system_source = cache_system_source(req, provider_options)

    tools = Map.get(req, "tools") || Map.get(provider_options, "tools")

    last_cc =
      cond do
        is_binary(input) and input != "" ->
          nil

        is_list(input) and input != [] ->
          last_message_block_cache_control(input)

        useful_request_value?(system_source) ->
          last_system_block_cache_control(system_source)

        is_list(tools) and tools != [] ->
          last_tool_cache_control(tools)

        true ->
          nil
      end

    case last_cc do
      nil ->
        nil

      cc ->
        case parse_cache_control_ttl(cc) do
          {:ok, ttl} -> ttl
          _other -> nil
        end
    end
  end

  defp last_message_block_cache_control(items) when is_list(items) and items != [] do
    case items |> Enum.reverse() |> Enum.find(&is_map/1) do
      %{} = item -> last_item_block_cache_control(item)
      nil -> nil
    end
  end

  defp last_item_block_cache_control(%{"type" => type, "cache_control" => cc})
       when type in ["function_call", "function_call_output"] and not is_nil(cc),
       do: cc

  defp last_item_block_cache_control(%{} = item) do
    cond do
      is_list(Map.get(item, "content")) and Map.get(item, "content") != [] ->
        item["content"] |> List.last() |> last_block_cache_control()

      is_list(Map.get(item, "output")) and Map.get(item, "output") != [] ->
        item["output"] |> List.last() |> last_block_cache_control()

      true ->
        nil
    end
  end

  defp last_block_cache_control(%{"cache_control" => cc}) when not is_nil(cc), do: cc

  defp last_block_cache_control(%{"content" => inner}) when is_list(inner) and inner != [] do
    inner |> List.last() |> last_block_cache_control()
  end

  defp last_block_cache_control(_block), do: nil

  defp extract_block_cache_control(%{"cache_control" => cc}) when not is_nil(cc), do: cc
  defp extract_block_cache_control(_block), do: nil

  defp last_system_block_cache_control(blocks) when is_list(blocks) and blocks != [] do
    blocks |> List.last() |> extract_block_cache_control()
  end

  defp last_system_block_cache_control(%{} = block), do: extract_block_cache_control(block)
  defp last_system_block_cache_control(_system), do: nil

  defp last_tool_cache_control(tools) when is_list(tools) and tools != [] do
    case List.last(tools) do
      %{"type" => "namespace", "tools" => [_ | _] = children} = namespace ->
        extract_block_cache_control(namespace) || extract_block_cache_control(List.last(children))

      other ->
        extract_block_cache_control(other)
    end
  end

  # Anthropic-compatible gateways may accept OAuth-style bearer tokens, while
  # first-party Anthropic commonly uses `x-api-key`.
  defp put_auth(request, ctx) do
    credential = ctx.settings[:api_key]

    case ctx.settings[:auth_mode] do
      mode when mode in ["auth_token", "oauth", :auth_token, :oauth] ->
        UniversalAIRequest.bearer_auth(request, credential)

      _mode ->
        UniversalAIRequest.api_key_header(request, "x-api-key", credential)
    end
  end

  # Anthropic beta headers are comma-separated even when the Console stores them
  # as a list for easier editing.
  defp maybe_put_beta(headers, value) when is_binary(value) and value != "",
    do: UniversalAIRequest.put_header(headers, "anthropic-beta", value)

  defp maybe_put_beta(headers, values) when is_list(values),
    do: UniversalAIRequest.put_header(headers, "anthropic-beta", Enum.join(values, ","))

  defp maybe_put_beta(headers, _value), do: headers
end
