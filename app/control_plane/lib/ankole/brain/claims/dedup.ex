defmodule Ankole.Brain.Claims.Dedup do
  @moduledoc false

  @negation_tokens MapSet.new(~w(
    no not never none neither nor nothing nowhere nobody without
    cannot can't won't don't doesn't didn't isn't aren't wasn't weren't
    haven't hasn't hadn't wouldn't shouldn't couldn't mustn't
  ))
  @polarity_pairs [
    {"enabled", "disabled"},
    {"enable", "disable"},
    {"allowed", "denied"},
    {"allow", "deny"},
    {"approved", "rejected"},
    {"approve", "reject"},
    {"opened", "closed"},
    {"open", "closed"},
    {"passed", "failed"},
    {"pass", "fail"},
    {"true", "false"},
    {"yes", "no"},
    {"active", "inactive"},
    {"present", "absent"},
    {"on", "off"}
  ]

  def normalized_text(text) do
    text
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  def safe_semantic_match?(left, right) do
    if normalized_text(left) == normalized_text(right) do
      true
    else
      left_tokens = claim_tokens(left)
      right_tokens = claim_tokens(right)

      same_negation?(left_tokens, right_tokens) and
        same_polarity?(left_tokens, right_tokens) and
        compatible_numbers?(left, right)
    end
  end

  defp compatible_numbers?(left, right) do
    left_nums = extract_numbers(left)
    right_nums = extract_numbers(right)
    left_nums == [] or right_nums == [] or left_nums == right_nums
  end

  defp claim_tokens(text) do
    text
    |> String.downcase()
    |> then(&Regex.scan(~r/[a-z0-9']+/u, &1))
    |> List.flatten()
    |> MapSet.new()
  end

  defp same_negation?(left_tokens, right_tokens) do
    MapSet.disjoint?(left_tokens, @negation_tokens) ==
      MapSet.disjoint?(right_tokens, @negation_tokens)
  end

  defp same_polarity?(left_tokens, right_tokens) do
    not Enum.any?(@polarity_pairs, fn {pos, neg} ->
      (MapSet.member?(left_tokens, pos) and MapSet.member?(right_tokens, neg)) or
        (MapSet.member?(left_tokens, neg) and MapSet.member?(right_tokens, pos))
    end)
  end

  defp extract_numbers(text) do
    Regex.scan(~r/\d+(?:[.,]\d+)?%?/u, String.downcase(text || ""))
    |> List.flatten()
  end
end
