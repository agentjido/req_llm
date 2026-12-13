defmodule ReqLLM.MigrationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Migration

  test "ships a valid JSON ledger with unique owned records" do
    assert :ok = Migration.validate_ledger()

    ledger = Migration.ledger()
    records = ledger["deprecations"] ++ ledger["migration_checks"]

    assert ledger["schema_version"] == 1
    assert length(records) == length(Enum.uniq_by(records, & &1["id"]))
    assert Enum.all?(records, &is_binary(&1["owner"]))
    assert Enum.all?(records, &is_binary(&1["guide"]))
    assert Jason.decode!(Jason.encode!(ledger)) == ledger
  end

  test "preserves the V1.32.0 migration guidance" do
    approved_deprecations =
      Migration.deprecations()
      |> Enum.filter(&(&1["v2_scope"] == "approved"))
      |> Enum.map(& &1["contract"])
      |> Enum.sort()

    assert approved_deprecations == [
             "ReqLLM.Generation.stream_object!/4",
             "ReqLLM.Generation.stream_text!/3",
             "ReqLLM.stream_object!/4",
             "ReqLLM.stream_text!/3"
           ]

    approved_checks =
      Migration.migration_checks()
      |> Enum.filter(&(&1["v2_scope"] == "approved"))
      |> Enum.map(& &1["id"])
      |> Enum.sort()

    assert approved_checks == [
             "v2.implicit_output_validation",
             "v2.legacy_provider_options",
             "v2.provider_behaviour",
             "v2.raw_stream_field"
           ]
  end

  test "the historical V1 ledger names the same functions as the exact deprecated list" do
    contracts =
      Path.expand("../contracts/v1_deprecated.txt", __DIR__)
      |> File.stream!()
      |> Enum.map(&(String.split(&1) |> hd()))
      |> Enum.group_by(&(String.split(&1, "/") |> hd()))
      |> Enum.map(fn {_name, signatures} -> Enum.max(signatures) end)
      |> Enum.sort()

    assert Enum.sort(Enum.map(Migration.deprecations(), & &1["contract"])) == contracts
  end
end
