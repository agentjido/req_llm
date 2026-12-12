defmodule ReqLLM.MapAccess do
  @moduledoc false

  @spec get(map(), atom() | String.t(), any()) :: any()
  def get(map, key, default \\ nil)

  def get(map, key, default) when is_map(map) and is_atom(key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key)) || default
  end

  def get(map, key, default) when is_map(map) and is_binary(key) do
    Map.get(map, key) ||
      case existing_atom(key) do
        nil -> default
        atom -> Map.get(map, atom) || default
      end
  end

  def get(_map, _key, default), do: default

  @spec get_raw(any(), atom() | String.t(), any()) :: any()
  def get_raw(map, key, default \\ nil)

  def get_raw(map, key, default) when is_map(map) and is_atom(key) do
    case Map.get(map, key) do
      nil -> Map.get(map, Atom.to_string(key), default)
      value -> value
    end
  end

  def get_raw(map, key, default) when is_map(map) and is_binary(key) do
    case Map.get(map, key) do
      nil ->
        case existing_atom(key) do
          nil -> default
          atom -> Map.get(map, atom, default)
        end

      value ->
        value
    end
  end

  def get_raw(_map, _key, default), do: default

  @spec first_present(map(), [atom() | String.t()], any()) :: any()
  def first_present(map, keys, default \\ nil)

  def first_present(_map, [], default), do: default

  def first_present(map, [key | rest], default) do
    case get_raw(map, key) do
      nil -> first_present(map, rest, default)
      value -> value
    end
  end

  defp existing_atom(value) when is_binary(value) do
    String.to_existing_atom(value)
  rescue
    ArgumentError -> nil
  end

  def get_nested(value, []), do: value

  def get_nested(value, [key | rest]) when is_map(value) do
    case Map.fetch(value, key) do
      {:ok, item} -> get_nested(item, rest)
      :error -> get_nested(Map.get(value, to_string(key)), rest)
    end
  end

  def get_nested(_, _), do: nil
end
