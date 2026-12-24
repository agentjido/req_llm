defmodule ReqLLM.Telemetry.Values do
  @moduledoc false

  @spec fetch_value(term(), atom()) :: term()
  def fetch_value(data, key) do
    cond do
      is_map(data) ->
        cond do
          Map.has_key?(data, key) -> Map.get(data, key)
          Map.has_key?(data, Atom.to_string(key)) -> Map.get(data, Atom.to_string(key))
          true -> nil
        end

      Keyword.keyword?(data) ->
        Keyword.get(data, key)

      true ->
        nil
    end
  end

  @spec fetch_value(term(), atom(), atom()) :: term()
  def fetch_value(data, key1, key2) do
    data
    |> fetch_value(key1)
    |> fetch_value(key2)
  end

  @spec fetch_value(term(), atom(), atom(), atom()) :: term()
  def fetch_value(data, key1, key2, key3) do
    data
    |> fetch_value(key1)
    |> fetch_value(key2)
    |> fetch_value(key3)
  end
end
