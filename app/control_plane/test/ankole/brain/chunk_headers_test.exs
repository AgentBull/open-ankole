defmodule Ankole.Brain.ChunkHeadersTest do
  use Ankole.DataCase, async: true

  import Ankole.PrincipalsFixtures

  alias Ankole.Brain.Objects
  alias Ankole.Brain.SchemaPacks
  alias Ankole.Brain.Schemas.Chunk

  setup do
    assert {:ok, _} = SchemaPacks.install_packs([])
    :ok
  end

  test "prefixes knowledge chunks with page hierarchy and headings and preserves unchanged embeddings" do
    body = """
    # Overview
    Initial overview content without code fence confusion.

    ```bash
    # Not a markdown heading inside code fence
    echo "hello"
    ```

    ## Pricing Tiers
    #{String.duplicate("Enterprise pricing details and SLA commitments across tiers. ", 250)}

    ## Deployment
    Deploy across multi-region clusters with automatic failover.
    """

    assert {:ok, object} =
             Objects.create_object(
               %{
                 slug: "projects/alpha/runbooks/deploy-guide",
                 type: "note",
                 title: "Deploy Guide",
                 body: body
               },
               :system
             )

    [first, _next | _rest] = chunks(object)

    assert String.starts_with?(
             first.chunk_text,
             "[projects > alpha > runbooks > Deploy Guide | Overview]"
           )

    refute Enum.any?(chunks(object), &String.contains?(&1.chunk_text, "| Not a markdown heading"))

    assert Enum.any?(
             chunks(object),
             &String.starts_with?(
               &1.chunk_text,
               "[projects > alpha > runbooks > Deploy Guide | Pricing Tiers]"
             )
           )

    vector = Pgvector.new(List.duplicate(0.25, 4096))
    assert {:ok, :updated} = Objects.record_chunk_embedding(first, {:ok, vector, "sig-1"})

    assert {:ok, _updated} =
             Objects.update_object(
               object.slug,
               %{
                 body:
                   String.replace(body, "automatic failover.", "automatic multi-zone failover."),
                 expected_content_hash: object.content_hash
               },
               :system
             )

    first_after = Repo.get!(Chunk, first.id)
    assert first_after.chunk_text == first.chunk_text
    assert first_after.embedding != nil
  end

  test "keeps long location and heading prefixes within the configured chunk limits" do
    title = String.duplicate("Shared Contract Specification ", 7)
    heading = String.duplicate("Quarterly Financial Reconciliation ", 10)
    text = String.duplicate("Clause wording and obligations across territories. ", 25)

    assert {:ok, object} =
             Objects.create_object(
               %{
                 slug: "projects/alpha/contract",
                 type: "note",
                 title: title,
                 body: "# #{heading}\n\n#{text}"
               },
               :system
             )

    chunking = %{
      "chunk_size" => 40,
      "chunk_overlap" => 10,
      "max_chars" => 240,
      "max_tokens" => 60
    }

    assert {:ok, _} = Objects.reconcile_chunks(object, chunking: chunking)

    [first | _rest] = indexed = chunks(object)
    assert first.chunk_text =~ "[projects > alpha > Shared Contract Specification"

    for chunk <- indexed do
      assert String.length(chunk.chunk_text) <= chunking["max_chars"]
      assert chunk.token_count <= chunking["max_tokens"]
    end
  end

  test "resolves section headings within each audience segment" do
    %{principal: human} = human_fixture()

    body = """
    # Public overview
    General notes.

    {% audience scope="principal:#{human.uid}" %}
    # Restricted heading
    Restricted information.
    {% /audience %}

    General next steps.
    """

    assert {:ok, object} =
             Objects.create_object(
               %{slug: "notes/audience", type: "note", title: "Audience", body: body},
               human.uid
             )

    {public, [private]} = Enum.split_with(chunks(object), &(&1.audience_scope == "world"))
    assert length(public) == 2
    refute Enum.any?(public, &String.contains?(&1.chunk_text, "Restricted heading"))
    assert String.starts_with?(private.chunk_text, "[notes > Audience | Restricted heading]")
  end

  defp chunks(object) do
    Repo.all(
      from(chunk in Chunk, where: chunk.object_id == ^object.id, order_by: chunk.chunk_index)
    )
  end
end
