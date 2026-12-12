defmodule ReqLLM.SchemaCacheTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Schema
  alias ReqLLM.TestSupport.ApplicationConfig

  @cache_table :req_llm_schema_cache

  setup do
    ApplicationConfig.put_env(
      schema_cache_max_bytes: 100 * 1024 * 1024,
      schema_cache_max_entries: 512
    )

    :ets.delete_all_objects(@cache_table)

    on_exit(fn ->
      :ets.delete_all_objects(@cache_table)
    end)

    :ok
  end

  test "keeps schemas with the same phash2 value separate" do
    first_schema = collision_schema(6089)
    second_schema = collision_schema(22_462)

    assert :erlang.phash2(first_schema) == :erlang.phash2(second_schema)
    assert {:ok, %{"value" => 6089}} = Schema.validate(%{"value" => 6089}, first_schema)
    assert {:ok, %{"value" => 22_462}} = Schema.validate(%{"value" => 22_462}, second_schema)
    assert {:error, _} = Schema.validate(%{"value" => 6089}, second_schema)
    assert {:error, _} = Schema.validate(%{"value" => 22_462}, first_schema)
    assert :ets.info(@cache_table, :size) == 2
  end

  test "reuses cached compiled schema on cache hit" do
    schema = collision_schema(1)

    assert {:ok, %{"value" => 1}} = Schema.validate(%{"value" => 1}, schema)
    assert [{^schema, cached_root}] = :ets.lookup(@cache_table, schema)

    assert {:ok, %{"value" => 1}} = Schema.validate(%{"value" => 1}, schema)
    assert [{^schema, ^cached_root}] = :ets.lookup(@cache_table, schema)
  end

  test "resets cache when entry limit is reached" do
    Application.put_env(:req_llm, :schema_cache_max_entries, 2)

    first_schema = collision_schema(1)
    second_schema = collision_schema(2)
    third_schema = collision_schema(3)

    assert {:ok, %{"value" => 1}} = Schema.validate(%{"value" => 1}, first_schema)
    assert {:ok, %{"value" => 2}} = Schema.validate(%{"value" => 2}, second_schema)
    assert :ets.info(@cache_table, :size) == 2

    assert {:ok, %{"value" => 3}} = Schema.validate(%{"value" => 3}, third_schema)
    assert :ets.info(@cache_table, :size) == 1
    assert :ets.member(@cache_table, third_schema)
  end

  test "does not retain an entry that exceeds the memory limit" do
    Application.put_env(
      :req_llm,
      :schema_cache_max_bytes,
      schema_cache_bytes() + 1_024
    )

    schema = large_schema(100)

    assert {:ok, %{}} = Schema.validate(%{}, schema)
    assert :ets.info(@cache_table, :size) == 0
  end

  test "restores the memory limit after concurrent cache misses" do
    Application.put_env(
      :req_llm,
      :schema_cache_max_bytes,
      schema_cache_bytes() + 256 * 1024
    )

    results =
      1..50
      |> Task.async_stream(
        fn value -> Schema.validate(%{}, large_schema(10, value)) end,
        max_concurrency: 10,
        ordered: false,
        timeout: 10_000
      )
      |> Enum.to_list()

    assert length(results) == 50
    assert Enum.all?(results, &match?({:ok, {:ok, %{}}}, &1))
    assert schema_cache_bytes() <= Application.fetch_env!(:req_llm, :schema_cache_max_bytes)
  end

  defp collision_schema(value) do
    %{
      "type" => "object",
      "properties" => %{"value" => %{"const" => value}},
      "required" => ["value"]
    }
  end

  defp large_schema(property_count, suffix \\ nil) do
    properties =
      Map.new(1..property_count, fn property ->
        {"property_#{suffix}_#{property}", %{"type" => "string"}}
      end)

    %{
      "type" => "object",
      "properties" => properties,
      "additionalProperties" => false
    }
  end

  defp schema_cache_bytes do
    :ets.info(@cache_table, :memory) * :erlang.system_info(:wordsize)
  end
end
