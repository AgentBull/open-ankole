defmodule Ankole.Brain.ClaimsTest do
  use Ankole.DataCase, async: true

  import Ankole.PrincipalsFixtures

  alias Ankole.Brain.Claims
  alias Ankole.Brain.Objects
  alias Ankole.Brain.SchemaPacks
  alias Ankole.Brain.Schemas.Claim

  setup do
    {:ok, _result} = SchemaPacks.install_packs([])
    %{principal: human} = human_fixture()

    {:ok, object} =
      Objects.create_object(
        %{slug: "companies/acme", type: "company", title: "Acme"},
        human.uid
      )

    %{human: human, object: object}
  end

  defp fact_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        object_slug: "companies/acme",
        claim: "Acme raised a Series B round",
        kind: "event",
        holder: "world",
        audience_scope: "world",
        notability: "medium",
        confidence: 0.75,
        valid_from: DateTime.utc_now(:microsecond),
        provenance: "test conversation"
      },
      overrides
    )
  end

  describe "Console read models" do
    test "hide extraction watermarks from claim and Principal audit views", %{
      human: human,
      object: object
    } do
      {:ok, %{claim: external}} = Claims.write_fact(fact_attrs(), human.uid)

      internal =
        Repo.insert!(%Claim{
          author_uid: human.uid,
          claim_type: "fact",
          object_slug: object.slug,
          claim: "EXTRACTION_COMPLETE",
          kind: "event",
          holder: "brain",
          audience_scope: "world",
          notability: "low",
          confidence: 1.0,
          valid_from: DateTime.utc_now(:microsecond),
          provenance: Claims.internal_provenance_prefix() <> "extraction"
        })

      console_ids = Claims.list_for_console(limit: 20) |> Enum.map(& &1.id)
      audit_ids = Claims.list_for_principal_audit(human.uid, limit: 20) |> Enum.map(& &1.id)

      assert external.id in console_ids
      assert external.id in audit_ids
      refute internal.id in console_ids
      refute internal.id in audit_ids
    end
  end

  describe "write_fact/3" do
    test "writes a degraded fact without an embedding model", %{human: human} do
      assert {:ok, %{claim: claim, status: :inserted}} =
               Claims.write_fact(fact_attrs(), human.uid)

      assert claim.claim_type == "fact"
      assert claim.author_uid == human.uid
      assert is_nil(claim.embedding)
      assert is_nil(claim.embedding_signature)
    end

    test "semantic dedup compares only the same embedding signature", %{human: human} do
      vector =
        [1.0 | List.duplicate(0.0, 4095)]
        |> Pgvector.new()

      assert {:ok, %{claim: first, status: :inserted}} =
               Claims.write_fact(
                 fact_attrs(%{claim: "Acme opened its Singapore office"}),
                 human.uid,
                 embedding: {vector, "model-a"}
               )

      assert {:ok, %{claim: second, status: :inserted}} =
               Claims.write_fact(
                 fact_attrs(%{claim: "Acme closed its Singapore office"}),
                 human.uid,
                 embedding: {vector, "model-b"}
               )

      assert Repo.get!(Ankole.Brain.Schemas.Claim, first.id).expired_at == nil

      assert {:ok, %{claim: duplicate, status: :duplicate}} =
               Claims.write_fact(
                 fact_attrs(%{claim: "Acme closed its Singapore office"}),
                 human.uid,
                 embedding: {vector, "model-b"}
               )

      assert duplicate.id == second.id
    end

    test "time-expired facts (valid_until in past) stay lifecycle-active for forget but are excluded from dedup and access",
         %{human: human} do
      past = DateTime.add(DateTime.utc_now(:microsecond), -3600, :second)
      future = DateTime.add(DateTime.utc_now(:microsecond), 3600, :second)

      {:ok, %{status: :inserted, claim: expired_valid_until}} =
        Claims.write_fact(
          fact_attrs(%{
            claim: "Acme quarterly pricing promo ended",
            valid_from: DateTime.add(past, -3600, :second),
            valid_until: past
          }),
          human.uid,
          embed: false
        )

      {:ok, %{status: :inserted, claim: fresh}} =
        Claims.write_fact(
          fact_attrs(%{
            claim: "Acme quarterly pricing promo ended",
            valid_from: DateTime.utc_now(:microsecond),
            valid_until: future
          }),
          human.uid,
          embed: false
        )

      assert fresh.id != expired_valid_until.id

      {:ok, access} = Ankole.Brain.Access.for_querier(human.uid)

      visible_ids =
        Claim
        |> where([claim], claim.id in ^[expired_valid_until.id, fresh.id])
        |> Ankole.Brain.Access.filter_claims(access)
        |> Ankole.Brain.Access.filter_current_claims()
        |> Repo.all()
        |> Enum.map(& &1.id)

      assert visible_ids == [fresh.id]

      assert {:ok, _} =
               Ankole.Brain.Forget.forget_claim(expired_valid_until.id, "outdated", human.uid)

      assert Repo.get!(Claim, expired_valid_until.id).expired_at != nil
    end

    test "exact text deduplicates when no semantic embedding is available", %{human: human} do
      assert {:ok, %{status: :inserted, claim: first}} =
               Claims.write_fact(
                 fact_attrs(%{claim: "Acme raised a Series B round"}),
                 human.uid,
                 embed: false
               )

      assert {:ok, %{status: :duplicate, claim: duplicate}} =
               Claims.write_fact(
                 fact_attrs(%{claim: "Acme raised  a series B round"}),
                 human.uid,
                 embed: false
               )

      assert duplicate.id == first.id
    end

    test "keeps contradictory wording and different numbers despite equivalent vectors", %{
      human: human
    } do
      vector = Pgvector.new([1.0 | List.duplicate(0.0, 4095)])

      for {{first_text, second_text}, case_number} <-
            Enum.with_index([
              {"Acme shipping is approved", "Acme shipping is rejected"},
              {"Acme ships on Friday", "Acme does not ship on Friday"},
              {"Acme charge is 10%", "Acme charge is 12%"}
            ]) do
        embedding = {vector, "model-#{case_number}"}

        assert {:ok, %{status: :inserted, claim: first}} =
                 Claims.write_fact(fact_attrs(%{claim: first_text}), human.uid,
                   embedding: embedding
                 )

        assert {:ok, %{status: :inserted, claim: second}} =
                 Claims.write_fact(fact_attrs(%{claim: second_text}), human.uid,
                   embedding: embedding
                 )

        assert first.id != second.id
        assert Repo.get!(Claim, first.id).expired_at == nil
      end
    end

    test "remembers a current assertion after the matching fact's validity ends", %{human: human} do
      vector = Pgvector.new([1.0 | List.duplicate(0.0, 4095)])
      embedding = {vector, "model-a"}
      yesterday = DateTime.add(DateTime.utc_now(:microsecond), -1, :day)

      assert {:ok, %{claim: old, status: :inserted}} =
               Claims.write_fact(
                 fact_attrs(%{valid_from: yesterday, valid_until: yesterday}),
                 human.uid,
                 embedding: embedding
               )

      assert {:ok, %{claim: current, status: :inserted}} =
               Claims.write_fact(fact_attrs(), human.uid, embedding: embedding)

      refute current.id == old.id
      assert %{valid_until: ^yesterday, superseded_by: nil} = Repo.get!(Claim, old.id)
    end

    test "late embeddings for historical facts leave the current assertion intact", %{
      human: human
    } do
      vector = Pgvector.new([1.0 | List.duplicate(0.0, 4095)])
      yesterday = DateTime.add(DateTime.utc_now(:microsecond), -1, :day)

      assert {:ok, %{claim: current}} =
               Claims.write_fact(fact_attrs(), human.uid, embedding: {vector, "model-a"})

      assert {:ok, %{claim: old}} =
               Claims.write_fact(
                 fact_attrs(%{valid_from: yesterday, valid_until: yesterday}),
                 human.uid,
                 embed: false
               )

      assert {:ok, :embedded} = Claims.attach_embedding(old, vector, "model-a")
      assert %{superseded_by: nil} = Repo.get!(Claim, current.id)
      assert %{valid_until: ^yesterday, superseded_by: nil} = Repo.get!(Claim, old.id)
    end

    test "persists integer confidence endpoints as floats", %{human: human} do
      for confidence <- [0, 1] do
        assert {:ok, %{claim: claim, status: :inserted}} =
                 Claims.write_fact(
                   fact_attrs(%{
                     claim: "Confidence endpoint #{confidence}",
                     confidence: confidence
                   }),
                   human.uid
                 )

        assert Repo.get!(Claim, claim.id).confidence === confidence * 1.0
      end
    end

    test "rejects off-grid confidence", %{human: human} do
      assert {:error, {:off_weight_grid, :confidence}} =
               Claims.write_fact(fact_attrs(%{confidence: 0.42}), human.uid)

      assert {:error, {:out_of_range, :confidence}} =
               Claims.write_fact(fact_attrs(%{confidence: 1.2}), human.uid)
    end

    test "rejects invalid kind, notability, and holder", %{human: human} do
      assert {:error, {:invalid_fact_kind, "opinion", _kinds}} =
               Claims.write_fact(fact_attrs(%{kind: "opinion"}), human.uid)

      assert {:error, {:invalid_notability, "extreme", _values}} =
               Claims.write_fact(fact_attrs(%{notability: "extreme"}), human.uid)

      assert {:error, {:unresolvable_holder, "people/ghost"}} =
               Claims.write_fact(fact_attrs(%{holder: "people/ghost"}), human.uid)
    end

    test "rejects group scopes the writer does not satisfy", %{human: human} do
      {:ok, group} =
        Ankole.AuthZ.create_principal_group(%{
          name: "claims-team-#{System.unique_integer([:positive])}",
          display_name: "Team",
          domain: :operator,
          kind: :static
        })

      assert {:error, {:writer_not_in_scope_group, _name}} =
               Claims.write_fact(
                 fact_attrs(%{audience_scope: "group:#{group.name}"}),
                 human.uid
               )

      # A system path validates existence only.
      assert {:ok, %{status: :inserted}} =
               Claims.write_fact(
                 fact_attrs(%{audience_scope: "group:#{group.name}"}),
                 :system
               )
    end

    test "content gates reject junk", %{human: human} do
      assert {:error, :blank_claim} = Claims.write_fact(fact_attrs(%{claim: "  "}), human.uid)

      assert {:error, {:claim_too_long, _limit}} =
               Claims.write_fact(fact_attrs(%{claim: String.duplicate("a b ", 1000)}), human.uid)

      assert {:error, :claim_garbled} =
               Claims.write_fact(fact_attrs(%{claim: String.duplicate("!", 64)}), human.uid)
    end

    test "reserves the internal provenance prefix", %{human: human} do
      assert {:error, :reserved_provenance_prefix} =
               Claims.write_fact(
                 fact_attrs(%{provenance: "ankole-brain-internal:fake"}),
                 human.uid
               )
    end
  end

  describe "write_take/3 and lifecycle" do
    test "persists integer weight endpoints as floats", %{human: human} do
      for weight <- [0, 1] do
        assert {:ok, take} =
                 Claims.write_take(
                   %{
                     object_slug: "companies/acme",
                     claim: "Weight endpoint #{weight}",
                     kind: "bet",
                     holder: "people/#{human.uid}",
                     audience_scope: "world",
                     weight: weight,
                     provenance: "analysis session"
                   },
                   human.uid
                 )

        assert Repo.get!(Claim, take.id).weight === weight * 1.0
      end
    end

    test "writes an active take with open kind", %{human: human} do
      assert {:ok, take} =
               Claims.write_take(
                 %{
                   object_slug: "companies/acme",
                   claim: "Acme will win the enterprise segment",
                   kind: "bet",
                   holder: "people/#{human.uid}",
                   audience_scope: "world",
                   weight: 0.65,
                   provenance: "analysis session"
                 },
                 human.uid
               )

      assert take.active == true
      assert take.claim_type == "take"
    end

    test "resolution is immutable and outcome must match quality", %{human: human} do
      {:ok, take} =
        Claims.write_take(
          %{
            object_slug: "companies/acme",
            claim: "Acme closes the deal this quarter",
            kind: "bet",
            holder: "people/#{human.uid}",
            audience_scope: "world",
            weight: 0.6,
            provenance: "chat"
          },
          human.uid
        )

      assert {:error, :resolution_outcome_required} =
               Claims.resolve_take(take.id, %{resolved_quality: "correct"}, human.uid)

      assert {:ok, resolved} =
               Claims.resolve_take(
                 take.id,
                 %{resolved_quality: "correct", resolved_outcome: true},
                 human.uid
               )

      assert resolved.resolved_quality == "correct"
      assert resolved.active == false

      assert {:error, :already_resolved} =
               Claims.resolve_take(
                 take.id,
                 %{resolved_quality: "incorrect", resolved_outcome: false},
                 human.uid
               )
    end

    test "supersede replaces and expires the old fact", %{human: human} do
      {:ok, %{claim: original}} = Claims.write_fact(fact_attrs(), human.uid)

      assert {:ok, replacement} =
               Claims.supersede_claim(
                 original.id,
                 %{claim: "Acme raised a Series B round of 20M USD"},
                 human.uid
               )

      original = Repo.get!(Ankole.Brain.Schemas.Claim, original.id)
      assert original.superseded_by == replacement.id
      assert original.expired_at != nil

      assert {:error, :already_superseded} =
               Claims.supersede_claim(original.id, %{claim: "again"}, human.uid)
    end

    test "expire_fact and deactivate_take leave history", %{human: human} do
      {:ok, %{claim: fact}} = Claims.write_fact(fact_attrs(), human.uid)
      assert {:ok, expired} = Claims.expire_fact(fact.id)
      assert expired.expired_at != nil

      {:ok, take} =
        Claims.write_take(
          %{
            object_slug: "companies/acme",
            claim: "A take to deactivate",
            kind: "take",
            holder: "world",
            audience_scope: "world",
            weight: 0.5,
            provenance: "chat"
          },
          human.uid
        )

      assert {:ok, inactive} = Claims.deactivate_take(take.id)
      assert inactive.active == false
    end
  end

  describe "extraction terminals" do
    test "writes and finds idempotency terminals per version token", %{human: human} do
      channel = insert_channel!()

      assert Claims.extraction_terminal(channel.id, "token-1") == nil

      boundary_at = DateTime.utc_now(:microsecond)

      assert {:ok, terminal} =
               Claims.write_extraction_terminal(channel.id, "token-1", :complete,
                 boundary: {boundary_at, "entry-9"}
               )

      assert terminal.claim == "EXTRACTION_COMPLETE"
      assert terminal.valid_from == boundary_at
      assert terminal.context == "entry-9"
      assert String.starts_with?(terminal.provenance, Claims.internal_provenance_prefix())

      found = Claims.extraction_terminal(channel.id, "token-1")
      assert found.id == terminal.id

      assert Claims.extraction_terminal(channel.id, "token-2") == nil

      # Internal terminals never enter fact dedup or recall candidates; a
      # normal fact write from the same human still works.
      assert {:ok, %{status: :inserted}} = Claims.write_fact(fact_attrs(), human.uid)

      # The unique terminal index fences a concurrent rerun of the same
      # slice: the second commit fails instead of double-writing memory.
      # This raise aborts the sandbox transaction, so it stays last.
      assert_raise Ecto.ConstraintError, fn ->
        Claims.write_extraction_terminal(channel.id, "token-1", :complete,
          boundary: {boundary_at, "entry-9"}
        )
      end
    end
  end

  defp insert_channel! do
    now = DateTime.utc_now(:microsecond)

    Repo.insert!(
      Ankole.SignalsGateway.Channel.changeset(%Ankole.SignalsGateway.Channel{}, %{
        id: "test:channel-#{System.unique_integer([:positive])}",
        kind: :im_group,
        reply_mode: :entry,
        metadata: %{},
        raw_payload: %{},
        first_seen_at: now,
        last_seen_at: now
      })
    )
  end
end
