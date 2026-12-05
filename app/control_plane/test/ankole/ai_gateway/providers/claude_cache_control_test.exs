defmodule Ankole.AIGateway.Providers.ClaudeCacheControlTest do
  use ExUnit.Case, async: true

  alias Ankole.AIGateway.FailureDiagnostics
  alias Ankole.AIGateway.OpenAIError
  alias Ankole.AIGateway.PrepareContext
  alias Ankole.AIGateway.Providers.Claude
  alias Ankole.AIGateway.UniversalAIRequest

  defp prepare_claude(request, provider_options \\ %{}, opts \\ []) do
    runtime = %{
      "model" => "claude-sonnet-4-6",
      "connection_options" => %{"api_key" => "sk-ant-test"},
      "provider_options" => provider_options
    }

    {:ok, ctx} =
      PrepareContext.build(
        Claude.provider_definition(),
        :language_model,
        runtime,
        request,
        opts
      )

    Claude.prepare_language_model(ctx)
  end

  defp ephemeral(ttl \\ nil) do
    if ttl, do: %{"type" => "ephemeral", "ttl" => ttl}, else: %{"type" => "ephemeral"}
  end

  test "preserves an explicit top-level breakpoint supplied by provider options or the request" do
    explicit = ephemeral("1h")

    assert %UniversalAIRequest{provider_options: %{"cache_control" => ^explicit}} =
             prepare_claude(%{"input" => "hi"}, %{"cache_control" => explicit})

    prepared = prepare_claude(%{"input" => "hi", "cache_control" => explicit})
    assert prepared.ctx.request["cache_control"] == explicit
    refute Map.has_key?(prepared.provider_options, "cache_control")
  end

  test "accepts up to 4 global breakpoints across tools, system, messages, and top-level with 1h before 5m" do
    request = %{
      "tools" => [
        %{
          "type" => "function",
          "name" => "lookup",
          "parameters" => %{},
          "cache_control" => ephemeral("1h")
        }
      ],
      "system" => [
        %{"type" => "text", "text" => "Policy", "cache_control" => ephemeral("1h")}
      ],
      "input" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "input_text", "text" => "Prefix", "cache_control" => ephemeral("5m")},
            %{"type" => "input_text", "text" => "Question"}
          ]
        }
      ]
    }

    assert %UniversalAIRequest{provider_options: %{"cache_control" => %{"type" => "ephemeral"}}} =
             prepare_claude(request)

    at_budget_request =
      put_in(
        request,
        ["input", Access.at(0), "content", Access.at(1), "cache_control"],
        ephemeral("5m")
      )

    prepared_at_budget = prepare_claude(at_budget_request)
    assert %UniversalAIRequest{} = prepared_at_budget
    refute Map.has_key?(prepared_at_budget.provider_options || %{}, "cache_control")

    # Single trailing block already marked 1h must not receive a default top-level 5m breakpoint.
    trailing_1h = %{
      "input" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "input_text", "text" => "Only block", "cache_control" => ephemeral("1h")}
          ]
        }
      ]
    }

    prepared_trailing_1h = prepare_claude(trailing_1h)
    assert %UniversalAIRequest{} = prepared_trailing_1h
    refute Map.has_key?(prepared_trailing_1h.provider_options || %{}, "cache_control")

    # Earlier 1h system block with plain string input still receives default top-level 5m.
    system_1h_string_input = %{
      "system" => [%{"type" => "text", "text" => "Policy", "cache_control" => ephemeral("1h")}],
      "input" => "hello"
    }

    assert %UniversalAIRequest{provider_options: %{"cache_control" => %{"type" => "ephemeral"}}} =
             prepare_claude(system_1h_string_input)
  end

  test "rejects more than 4 global breakpoints with 422 invalid_request" do
    over_budget = %{
      "tools" => [
        %{
          "type" => "function",
          "name" => "t1",
          "parameters" => %{},
          "cache_control" => ephemeral("1h")
        },
        %{
          "type" => "function",
          "name" => "t2",
          "parameters" => %{},
          "cache_control" => ephemeral("1h")
        }
      ],
      "system" => [
        %{"type" => "text", "text" => "s1", "cache_control" => ephemeral("1h")}
      ],
      "input" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "input_text", "text" => "m1", "cache_control" => ephemeral("5m")},
            %{"type" => "input_text", "text" => "m2", "cache_control" => ephemeral("5m")}
          ]
        }
      ]
    }

    assert {:error, %OpenAIError{code: "invalid_request"} = reason} = prepare_claude(over_budget)

    assert %{status: 422, error: %{"code" => "invalid_request"}} =
             FailureDiagnostics.project(reason)

    four_plus_top_level = %{
      "cache_control" => ephemeral("5m"),
      "tools" => [
        %{
          "type" => "function",
          "name" => "t1",
          "parameters" => %{},
          "cache_control" => ephemeral("1h")
        }
      ],
      "system" => [
        %{"type" => "text", "text" => "s1", "cache_control" => ephemeral("1h")}
      ],
      "input" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "m1", "cache_control" => ephemeral("5m")},
            %{"type" => "text", "text" => "m2", "cache_control" => ephemeral("5m")}
          ]
        }
      ]
    }

    assert {:error, %OpenAIError{code: "invalid_request"} = top_reason} =
             prepare_claude(four_plus_top_level)

    assert %{status: 422, error: %{"code" => "invalid_request"}} =
             FailureDiagnostics.project(top_reason)
  end

  test "rejects 5m before 1h across sections or within messages while strictly preserving content block order" do
    cases = [
      # tools 5m before system 1h
      %{
        "tools" => [
          %{
            "type" => "function",
            "name" => "t1",
            "parameters" => %{},
            "cache_control" => ephemeral("5m")
          }
        ],
        "system" => [%{"type" => "text", "text" => "s1", "cache_control" => ephemeral("1h")}],
        "input" => "hello"
      },
      # system 5m before messages 1h
      %{
        "system" => [%{"type" => "text", "text" => "s1", "cache_control" => ephemeral()}],
        "input" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "m1", "cache_control" => ephemeral("1h")}
            ]
          }
        ]
      },
      # message content block 0 (5m) before block 1 (1h)
      %{
        "input" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "first", "cache_control" => ephemeral("5m")},
              %{"type" => "input_text", "text" => "second", "cache_control" => ephemeral("1h")}
            ]
          }
        ]
      },
      # messages 5m before top-level 1h
      %{
        "cache_control" => ephemeral("1h"),
        "input" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "first", "cache_control" => ephemeral("5m")}
            ]
          }
        ]
      }
    ]

    for invalid_request <- cases do
      assert {:error, %OpenAIError{code: "invalid_request"} = reason} =
               prepare_claude(invalid_request)

      assert %{status: 422, error: %{"code" => "invalid_request"}} =
               FailureDiagnostics.project(reason)
    end

    # Valid message content block order is preserved unchanged.
    ordered_blocks = [
      %{"type" => "input_text", "text" => "first", "cache_control" => ephemeral("1h")},
      %{"type" => "input_text", "text" => "second", "cache_control" => ephemeral("5m")}
    ]

    prepared =
      prepare_claude(%{
        "input" => [%{"role" => "user", "content" => ordered_blocks}]
      })

    assert %UniversalAIRequest{ctx: %{request: %{"input" => [%{"content" => ^ordered_blocks}]}}} =
             prepared
  end

  test "rejects invalid cache_control shape or unknown ttl with 422 invalid_request" do
    for bad_cc <- [
          %{"type" => "ephemeral", "ttl" => "2h"},
          %{"type" => "persistent"},
          "ephemeral"
        ] do
      assert {:error, %OpenAIError{code: "invalid_request"} = reason} =
               prepare_claude(%{"cache_control" => bad_cc, "input" => "hi"})

      assert %{status: 422, error: %{"code" => "invalid_request"}} =
               FailureDiagnostics.project(reason)
    end
  end

  test "evaluates equivalent native tool_result and Responses function_call_output cache_control identically" do
    native_valid = %{
      "input" => [
        %{
          "role" => "user",
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "call_1",
              "content" => [
                %{"type" => "text", "text" => "inner", "cache_control" => ephemeral("1h")}
              ],
              "cache_control" => ephemeral("5m")
            }
          ]
        }
      ]
    }

    responses_valid = %{
      "input" => [
        %{
          "type" => "function_call_output",
          "call_id" => "call_1",
          "output" => [
            %{"type" => "input_text", "text" => "inner", "cache_control" => ephemeral("1h")}
          ],
          "cache_control" => ephemeral("5m")
        }
      ]
    }

    assert %UniversalAIRequest{} = prepare_claude(native_valid)
    assert %UniversalAIRequest{} = prepare_claude(responses_valid)

    native_invalid = %{
      "input" => [
        %{
          "role" => "user",
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "call_1",
              "content" => [
                %{"type" => "text", "text" => "inner", "cache_control" => ephemeral("5m")}
              ],
              "cache_control" => ephemeral("1h")
            }
          ]
        }
      ]
    }

    responses_invalid = %{
      "input" => [
        %{
          "type" => "function_call_output",
          "call_id" => "call_1",
          "output" => [
            %{"type" => "input_text", "text" => "inner", "cache_control" => ephemeral("5m")}
          ],
          "cache_control" => ephemeral("1h")
        }
      ]
    }

    for invalid <- [native_invalid, responses_invalid] do
      assert {:error, %OpenAIError{code: "invalid_request"} = reason} = prepare_claude(invalid)

      assert %{status: 422, error: %{"code" => "invalid_request"}} =
               FailureDiagnostics.project(reason)
    end

    # Outer 1h on function_call_output with plain inner output blocks must suppress default top-level 5m.
    responses_outer_1h = %{
      "input" => [
        %{
          "type" => "function_call_output",
          "call_id" => "call_1",
          "output" => [%{"type" => "input_text", "text" => "plain"}],
          "cache_control" => ephemeral("1h")
        }
      ]
    }

    prepared_outer_1h = prepare_claude(responses_outer_1h)
    assert %UniversalAIRequest{} = prepared_outer_1h
    refute Map.has_key?(prepared_outer_1h.provider_options || %{}, "cache_control")
  end

  test "tool_search preserves cache prefixes in caller order for native Claude" do
    search = %{"type" => "tool_search", "execution" => "server"}
    lookup = %{"type" => "function", "name" => "lookup", "cache_control" => ephemeral("1h")}
    archive = %{"type" => "function", "name" => "archive", "cache_control" => ephemeral("5m")}

    runtime = %{
      "provider_id" => "claude",
      "provider_kind" => "claude",
      "model" => "claude-sonnet-4-6",
      "connection_options" => %{"api_key" => "sk-ant-test"}
    }

    prepare = fn tools ->
      request = %{"input" => "hi", "tools" => [search | tools]}

      Ankole.AIGateway.ResponsesPreparation.prepare_with_runtime(
        "reviewer",
        runtime,
        request
      )
    end

    assert {:ok, %{spec: %{response_context: ctx}}} = prepare.([lookup, archive])
    assert [first, second | _] = ctx.request["tools"]
    assert {first["name"], first["cache_control"]} == {"lookup", ephemeral("1h")}
    assert {second["name"], second["cache_control"]} == {"archive", ephemeral("5m")}
    assert {:error, %OpenAIError{code: "invalid_request"}} = prepare.([archive, lookup])
  end

  test "namespace breakpoint follows its children in Claude's cache budget" do
    child = %{"type" => "function", "name" => "lookup", "cache_control" => ephemeral("1h")}
    last = %{"type" => "function", "name" => "archive"}

    namespace = %{
      "type" => "namespace",
      "name" => "records",
      "tools" => [child, last],
      "cache_control" => ephemeral("5m")
    }

    assert %UniversalAIRequest{} = prepare_claude(%{"input" => "hi", "tools" => [namespace]})
    reversed = put_in(namespace, ["tools", Access.at(0), "cache_control"], ephemeral("5m"))
    invalid = Map.put(reversed, "cache_control", ephemeral("1h"))

    assert {:error, %OpenAIError{code: "invalid_request"}} =
             prepare_claude(%{"input" => "hi", "tools" => [invalid]})
  end

  test "a namespace and its last tool share one physical cache breakpoint" do
    group = %{
      "type" => "namespace",
      "name" => "records",
      "cache_control" => ephemeral("5m"),
      "tools" => [%{"type" => "function", "name" => "lookup", "cache_control" => ephemeral()}]
    }

    tools =
      for name <- ~w(a b c),
          do: %{"type" => "function", "name" => name, "cache_control" => ephemeral()}

    assert %UniversalAIRequest{} = prepare_claude(%{"input" => "hi", "tools" => tools ++ [group]})
    conflict = Map.put(group, "cache_control", ephemeral("1h"))

    assert {:error, %OpenAIError{code: "invalid_request"}} =
             prepare_claude(%{"input" => "hi", "tools" => [conflict]})
  end

  test "ToolContract preserves cache_control in response_specs without altering executable fingerprint" do
    alias Ankole.AIGateway.ToolContract

    plain_tool = %{
      "type" => "function",
      "name" => "lookup",
      "description" => "Look up record",
      "parameters" => %{"type" => "object", "properties" => %{}}
    }

    cached_tool = Map.put(plain_tool, "cache_control", ephemeral("1h"))

    assert {:ok, plain_desc} = ToolContract.normalize([plain_tool])
    assert {:ok, cached_desc} = ToolContract.normalize([cached_tool])

    assert ToolContract.executable_snapshot(plain_desc) ==
             ToolContract.executable_snapshot(cached_desc)

    assert ToolContract.fingerprint(plain_desc) == ToolContract.fingerprint(cached_desc)

    assert [%{"name" => "lookup", "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}}] =
             ToolContract.response_specs(cached_desc)

    # Historical replay without cache_control remains compatible against the frozen contract.
    assert {:ok, reconciled} = ToolContract.validate_loaded([plain_tool], known: cached_desc)

    assert [%{"name" => "lookup", "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}}] =
             ToolContract.response_specs(reconciled)
  end
end

defmodule Ankole.AIGateway.Providers.ClaudeCacheControlEndToEndTest do
  use Ankole.AIGatewayCase

  alias Ankole.AIGateway.CredentialPool
  alias Ankole.AIGateway.FailureDiagnostics
  alias Ankole.AIGateway.OpenAIError

  setup do
    :ok = CredentialPool.reset_for_test()
    :ok
  end

  test "Responses entrypoint preserves explicit tool cache_control through tool_search and handles equivalent tool results identically" do
    %{principal: agent} = agent_fixture()
    test_pid = self()
    counter = :atomics.new(1, signed: false)

    base_url =
      start_upstream_server(fn req ->
        n = :atomics.add_get(counter, 1, 1)
        send(test_pid, {:claude_outbound, n, req.body})

        if req.body["stream"] == true do
          events = [
            %{
              "type" => "message_start",
              "message" => %{
                "id" => "msg_cc_#{n}",
                "type" => "message",
                "role" => "assistant",
                "model" => "claude-sonnet-4-6",
                "content" => [],
                "stop_reason" => nil,
                "usage" => %{"input_tokens" => 10, "output_tokens" => 0}
              }
            },
            %{
              "type" => "content_block_start",
              "index" => 0,
              "content_block" => %{"type" => "text", "text" => ""}
            },
            %{
              "type" => "content_block_delta",
              "index" => 0,
              "delta" => %{"type" => "text_delta", "text" => "ok"}
            },
            %{"type" => "content_block_stop", "index" => 0},
            %{
              "type" => "message_delta",
              "delta" => %{"stop_reason" => "end_turn", "stop_sequence" => nil},
              "usage" => %{"output_tokens" => 4}
            },
            %{"type" => "message_stop"}
          ]

          sse =
            Enum.map_join(events, "", fn event ->
              "event: #{event["type"]}\ndata: #{Ankole.JSON.encode!(event)}\n\n"
            end)

          {:raw, 200, "text/event-stream", sse}
        else
          {:json, 200,
           %{
             "id" => "msg_cc_#{n}",
             "type" => "message",
             "role" => "assistant",
             "model" => "claude-sonnet-4-6",
             "stop_reason" => "end_turn",
             "content" => [%{"type" => "text", "text" => "ok"}],
             "usage" => %{"input_tokens" => 10, "output_tokens" => 4}
           }}
        end
      end)

    provider_id = "claude-cc-e2e-#{System.unique_integer([:positive])}"

    assert {:ok, _provider} =
             ProviderConfigs.create_provider(%{
               provider_id: provider_id,
               provider_kind: "claude",
               base_url: base_url,
               credential_pool: %{
                 "entries" => [%{"label" => "Default", "api_key" => "sk-ant-e2e"}]
               }
             })

    assert {:ok, _profile} =
             ModelProfiles.put_model_profile(agent.uid, "primary", %{
               provider_id: provider_id,
               model: "claude-sonnet-4-6"
             })

    # 1. Single-breakpoint counterexample: with tool_search enabled and a plain string input,
    #    explicit 1h cache_control on a direct function survives into the outbound Anthropic body.
    assert {:ok, %{status: 200}} =
             AIGateway.create_response(agent.uid, %{
               "model" => "primary",
               "tools" => [
                 %{"type" => "tool_search", "execution" => "server"},
                 %{
                   "type" => "function",
                   "name" => "lookup",
                   "description" => "Look up record",
                   "parameters" => %{"type" => "object", "properties" => %{}},
                   "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
                 },
                 %{
                   "type" => "function",
                   "name" => "archive_record",
                   "description" => "Archive record",
                   "defer_loading" => true,
                   "parameters" => %{"type" => "object", "properties" => %{}}
                 }
               ],
               "input" => "Hello"
             })

    assert_receive {:claude_outbound, 1, body1}, 2_000
    lookup_tool = Enum.find(body1["tools"], &(&1["name"] == "lookup"))
    assert lookup_tool["cache_control"] == %{"type" => "ephemeral", "ttl" => "1h"}

    # 2. Because tool_search preserves the function's 5m breakpoint, a later 1h system breakpoint
    #    is accurately rejected with 422 invalid_request instead of silently succeeding.
    assert {:error, %OpenAIError{code: "invalid_request"} = invalid_reason} =
             AIGateway.create_response(agent.uid, %{
               "model" => "primary",
               "system" => [
                 %{
                   "type" => "text",
                   "text" => "Policy",
                   "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
                 }
               ],
               "tools" => [
                 %{"type" => "tool_search", "execution" => "server"},
                 %{
                   "type" => "function",
                   "name" => "lookup",
                   "description" => "Look up record",
                   "parameters" => %{"type" => "object", "properties" => %{}},
                   "cache_control" => %{"type" => "ephemeral", "ttl" => "5m"}
                 }
               ],
               "input" => "Hello"
             })

    assert %{status: 422, error: %{"code" => "invalid_request"}} =
             FailureDiagnostics.project(invalid_reason)

    # 3. Equivalent native tool_result and Responses function_call_output (inner 1h + outer 5m)
    #    both pass through the production Responses entrypoint and serialize the same Claude block.
    assert {:ok, %{status: 200}} =
             AIGateway.create_response(agent.uid, %{
               "model" => "primary",
               "input" => [
                 %{
                   "type" => "message",
                   "role" => "user",
                   "content" => [
                     %{
                       "type" => "tool_result",
                       "tool_use_id" => "call_eq_1",
                       "content" => [
                         %{
                           "type" => "text",
                           "text" => "payload",
                           "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
                         }
                       ],
                       "cache_control" => %{"type" => "ephemeral", "ttl" => "5m"}
                     }
                   ]
                 }
               ]
             })

    assert {:ok, %{status: 200}} =
             AIGateway.create_response(agent.uid, %{
               "model" => "primary",
               "input" => [
                 %{
                   "type" => "function_call_output",
                   "call_id" => "call_eq_1",
                   "output" => [
                     %{
                       "type" => "input_text",
                       "text" => "payload",
                       "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
                     }
                   ],
                   "cache_control" => %{"type" => "ephemeral", "ttl" => "5m"}
                 }
               ]
             })

    assert_receive {:claude_outbound, 2, body_native}, 2_000
    assert_receive {:claude_outbound, 3, body_responses}, 2_000
    assert body_native["messages"] == body_responses["messages"]

    expected_block = %{
      "type" => "tool_result",
      "tool_use_id" => "call_eq_1",
      "content" => [
        %{
          "type" => "text",
          "text" => "payload",
          "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
        }
      ],
      "cache_control" => %{"type" => "ephemeral", "ttl" => "5m"}
    }

    assert [%{"role" => "user", "content" => [^expected_block]}] = body_responses["messages"]
  end
end
