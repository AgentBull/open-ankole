defmodule Ankole.Brain.RecallRerankTest do
  use Ankole.AIGatewayCase

  alias Ankole.AppConfigure
  alias Ankole.Brain.{Objects, Recall, SchemaPacks}

  test "recall sends the configured rerank options through the provider adapter" do
    allow_cache_database_access()
    AppConfigure.Cache.clear_for_test()
    on_exit(fn -> AppConfigure.Cache.clear_for_test() end)
    assert {:ok, _} = SchemaPacks.install_packs([])
    %{principal: agent} = agent_fixture()
    parent = self()

    base_url =
      start_upstream_server(fn request ->
        send(parent, {:rerank_request, request})
        {:json, 200, %{"results" => [%{"index" => 0, "relevance_score" => 0.9}]}}
      end)

    assert {:ok, _} =
             ProviderConfigs.create_provider(%{
               provider_id: "brain-rerank-options",
               provider_kind: "jina",
               base_url: base_url,
               credential_pool: %{"entries" => [%{"label" => "Default", "api_key" => "test-key"}]}
             })

    assert {:ok, _} = AppConfigure.put_global_by_key("brain.maintainer_agent_uid", agent.uid)

    assert {:ok, _} =
             AppConfigure.put_global_by_key("brain.rerank_model", %{
               "provider_id" => "brain-rerank-options",
               "model" => "jina-reranker-v3",
               "provider_options" => %{"return_documents" => false}
             })

    assert {:ok, _} =
             Objects.create_object(
               %{
                 slug: "notes/rerank-report",
                 type: "note",
                 title: "Quasar report",
                 body: "Quasar observations belong in this report."
               },
               :system
             )

    assert {:ok, result} = Recall.recall(agent.uid, %{query: "Quasar"})
    assert Enum.any?(result.chunks, &(&1.object_slug == "notes/rerank-report"))
    assert_receive {:rerank_request, %{path: "rerank", body: body}}
    assert body["return_documents"] == false
    assert body["query"] == "Quasar"
    assert Enum.any?(body["documents"], &String.contains?(&1, "Quasar"))
    refute Map.has_key?(body, "provider_options")
  end

  test "recall applies cross-encoder reranking to claim_arm while preserving confidence weighting" do
    allow_cache_database_access()
    AppConfigure.Cache.clear_for_test()
    on_exit(fn -> AppConfigure.Cache.clear_for_test() end)
    assert {:ok, _} = SchemaPacks.install_packs([])
    %{principal: agent} = agent_fixture()
    parent = self()

    base_url =
      start_upstream_server(fn request ->
        send(parent, {:claim_rerank_request, request})

        results =
          request.body["documents"]
          |> Enum.with_index()
          |> Enum.map(fn {text, index} ->
            score =
              cond do
                String.contains?(text, "secondary priority") -> 0.99
                String.contains?(text, "primary priority") -> 0.25
                true -> 0.5
              end

            %{"index" => index, "relevance_score" => score}
          end)

        {:json, 200, %{"results" => results}}
      end)

    assert {:ok, _} =
             ProviderConfigs.create_provider(%{
               provider_id: "brain-claim-rerank",
               provider_kind: "jina",
               base_url: base_url,
               credential_pool: %{"entries" => [%{"label" => "Default", "api_key" => "test-key"}]}
             })

    assert {:ok, _} = AppConfigure.put_global_by_key("brain.maintainer_agent_uid", agent.uid)

    assert {:ok, _} =
             AppConfigure.put_global_by_key("brain.rerank_model", %{
               "provider_id" => "brain-claim-rerank",
               "model" => "jina-reranker-v3"
             })

    {:ok, object} =
      Objects.create_object(
        %{
          slug: "notes/claim-rerank",
          type: "note",
          title: "Claim Rerank",
          body: "General operations."
        },
        :system
      )

    {:ok, %{claim: first_claim}} =
      Ankole.Brain.Claims.write_fact(
        %{
          object_slug: object.slug,
          audience_scope: "world",
          claim: "Cobalt deployment primary priority schedule",
          kind: "fact",
          holder: "world",
          notability: "high",
          confidence: 0.9,
          valid_from: DateTime.utc_now(:microsecond),
          provenance: "test"
        },
        agent.uid,
        embed: false
      )

    {:ok, %{claim: second_claim}} =
      Ankole.Brain.Claims.write_fact(
        %{
          object_slug: object.slug,
          audience_scope: "world",
          claim: "Cobalt deployment secondary priority schedule",
          kind: "fact",
          holder: "world",
          notability: "high",
          confidence: 0.9,
          valid_from: DateTime.utc_now(:microsecond),
          provenance: "test"
        },
        agent.uid,
        embed: false
      )

    assert {:ok, result} = Recall.recall(agent.uid, %{query: "Cobalt deployment"})
    assert [%{id: top_id} | _] = result.claims
    assert top_id == second_claim.id
    assert Enum.any?(result.claims, &(&1.id == first_claim.id))

    assert_receive {:claim_rerank_request, %{path: "rerank", body: body}}
    assert Enum.any?(body["documents"], &String.contains?(&1, "secondary priority"))
  end
end
