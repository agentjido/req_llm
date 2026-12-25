defmodule ReqLLM.Schema do
  @moduledoc """
  Single schema authority for NimbleOptions ↔ JSON Schema conversion.

  This module consolidates all schema conversion logic, providing unified functions
  for converting keyword schemas to both NimbleOptions compiled schemas and JSON Schema format.
  Supports all common NimbleOptions types and handles nested schemas.

  Also supports direct JSON Schema pass-through when a map is provided instead of a keyword list,
  and Zoi schema structs for advanced schema definitions.

  ## Core Functions

  - `compile/1` - Convert keyword schema to NimbleOptions compiled schema, or pass through maps
  - `to_json/1` - Convert keyword schema to JSON Schema format, pass through maps, or convert Zoi schemas


  ## Basic Usage

      # Compile keyword schema to NimbleOptions
      {:ok, compiled} = ReqLLM.Schema.compile([
        name: [type: :string, required: true, doc: "User name"],
        age: [type: :pos_integer, doc: "User age"]
      ])

      # Convert keyword schema to JSON Schema
      json_schema = ReqLLM.Schema.to_json([
        name: [type: :string, required: true, doc: "User name"],
        age: [type: :pos_integer, doc: "User age"]
      ])
      # => %{
      #      "type" => "object",
      #      "properties" => %{
      #        "name" => %{"type" => "string", "description" => "User name"},
      #        "age" => %{"type" => "integer", "minimum" => 1, "description" => "User age"}
      #      },
      #      "required" => ["name"]
      #    }

      # Use raw JSON Schema directly (map pass-through)
      json_schema = ReqLLM.Schema.to_json(%{
        "type" => "object",
        "properties" => %{
          "location" => %{"type" => "string"},
          "units" => %{"type" => "string", "enum" => ["celsius", "fahrenheit"]}
        },
        "required" => ["location"]
      })
      # => Returns the map unchanged



  ## Supported Types

  All common NimbleOptions types are supported:

  - `:string` - String type
  - `:integer` - Integer type
  - `:pos_integer` - Positive integer (adds minimum: 1 constraint)
  - `:float` - Float/number type
  - `:number` - Generic number type
  - `:boolean` - Boolean type
  - `{:list, type}` - Array of specified type
  - `:map` - Object type
  - `{:or, subtypes}` - Union type. `{:or, [type, nil]}` collapses to `["type", "null"]`
    (nullable). Multi-type unions produce `anyOf`.
  - Custom types fall back to string

  ## Nested Schemas

  Nested schemas are supported through recursive type handling:

      tag_schema = {:map, [title: [type: :string, required: true], id: [type: :integer]]}

      schema = [
        tags: [type: {:list, tag_schema}],
      ]

  """

  require Logger

  @schema_cache :req_llm_schema_cache
  @default_schema_cache_max_bytes 16 * 1024 * 1024
  @default_schema_cache_eviction_strategy ReqLLM.Schema.EvictionStrategy.FIFO

  @doc """
  Compiles a keyword schema to a NimbleOptions compiled schema.

  Takes a keyword list representing a NimbleOptions schema and compiles it
  into a validated NimbleOptions schema that can be used for validation.

  When a map is provided (raw JSON Schema), returns a wrapper with the original schema
  and no compiled version (pass-through mode).

  When a Zoi schema struct is provided, converts it to JSON Schema format.

  ## Parameters

  - `schema` - A keyword list representing a NimbleOptions schema, a map for raw JSON Schema, or a Zoi schema struct

  ## Returns

  - `{:ok, compiled_result}` - Compiled schema wrapper with `:schema` and `:compiled` fields
  - `{:error, error}` - Compilation error with details

  ## Examples

      iex> {:ok, result} = ReqLLM.Schema.compile([
      ...>   name: [type: :string, required: true],
      ...>   age: [type: :pos_integer, default: 0]
      ...> ])
      iex> is_map(result) and Map.has_key?(result, :schema)
      true

      iex> {:ok, result} = ReqLLM.Schema.compile(%{"type" => "object", "properties" => %{}})
      iex> result.schema
      %{"type" => "object", "properties" => %{}}

      iex> ReqLLM.Schema.compile("invalid")
      {:error, %ReqLLM.Error.Invalid.Parameter{}}

  """
  @spec compile(keyword() | map() | struct() | any()) ::
          {:ok,
           %{
             required(:schema) => keyword() | map(),
             required(:compiled) => NimbleOptions.t() | nil,
             optional(:validate) => (term() -> term())
           }}
          | {:error, ReqLLM.Error.t()}
  def compile(schema) when is_map(schema) and not is_struct(schema) do
    case Map.pop(schema, :validate) do
      {nil, json} -> {:ok, %{schema: json, compiled: nil}}
      {validator, json} -> {:ok, %{schema: json, compiled: nil, validate: validator}}
    end
  end

  def compile(%_{} = schema) when is_struct(schema) do
    if zoi_schema?(schema) do
      json_schema = to_json(schema)
      {:ok, %{schema: json_schema, compiled: nil}}
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter: "Schema must be a keyword list, map, or Zoi schema, got: #{inspect(schema)}"
       )}
    end
  end

  def compile(schema) when is_list(schema) do
    compiled = NimbleOptions.new!(schema)
    {:ok, %{schema: schema, compiled: compiled}}
  rescue
    e ->
      {:error,
       ReqLLM.Error.Validation.Error.exception(
         tag: :invalid_schema,
         reason: "Invalid schema: #{Exception.message(e)}",
         context: [schema: schema]
       )}
  end

  def compile(schema) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter: "Schema must be a keyword list, map, or Zoi schema, got: #{inspect(schema)}"
     )}
  end

  @doc """
  Converts a keyword schema to JSON Schema format.

  Takes a keyword list of parameter definitions and converts them to
  a JSON Schema object suitable for LLM tool definitions or structured data schemas.

  When a map is provided (raw JSON Schema), returns it unchanged (pass-through mode).

  When a Zoi schema struct is provided, converts it to JSON Schema.

  ## Parameters

  - `schema` - Keyword list of parameter definitions, a map for raw JSON Schema, or a Zoi schema struct

  ## Returns

  A map representing the JSON Schema object with properties and required fields.

  ## Examples

      iex> ReqLLM.Schema.to_json([
      ...>   name: [type: :string, required: true, doc: "User name"],
      ...>   age: [type: :integer, doc: "User age"],
      ...>   tags: [type: {:list, :string}, default: [], doc: "User tags"]
      ...> ])
      %{
        "type" => "object",
        "properties" => %{
          "name" => %{"type" => "string", "description" => "User name"},
          "age" => %{"type" => "integer", "description" => "User age"},
          "tags" => %{
            "type" => "array",
            "items" => %{"type" => "string"},
            "description" => "User tags"
          }
        },
        "required" => ["name"]
      }

      iex> ReqLLM.Schema.to_json([])
      %{"type" => "object", "properties" => %{}}

      iex> ReqLLM.Schema.to_json(%{"type" => "object", "properties" => %{"foo" => %{"type" => "string"}}})
      %{"type" => "object", "properties" => %{"foo" => %{"type" => "string"}}}

  """
  @spec to_json(keyword() | map() | struct()) :: map()
  def to_json(schema) when is_map(schema) and not is_struct(schema),
    do: Map.delete(schema, :validate)

  def to_json([]), do: %{"type" => "object", "properties" => %{}}

  def to_json(schema) when is_list(schema) do
    property_ordering = Enum.map(schema, fn {key, _opts} -> to_string(key) end)

    properties =
      Map.new(schema, fn {key, opts} ->
        property_name = to_string(key)
        json_prop = nimble_type_to_json_schema(opts[:type] || :string, opts)
        {property_name, json_prop}
      end)

    required =
      for {key, opts} <- schema, opts[:required] do
        to_string(key)
      end

    build_object_schema(properties, required, property_ordering)
  end

  def to_json(%_{} = schema) when is_struct(schema) do
    schema
    |> zoi_to_json_with_metadata()
    |> normalize_json_schema()
  end

  # Private helper functions

  @doc false
  @spec zoi_schema?(any()) :: boolean()
  defp zoi_schema?(value) when is_struct(value) do
    module_name = value.__struct__ |> Module.split() |> List.first()
    module_name == "Zoi"
  end

  @doc false
  @spec schema_kind(any()) :: :nimble | :json | :zoi | :unknown
  defp schema_kind(schema) when is_list(schema), do: :nimble

  defp schema_kind(schema) when is_map(schema) and not is_struct(schema) do
    :json
  end

  defp schema_kind(schema) when is_struct(schema) do
    if zoi_schema?(schema), do: :zoi, else: :unknown
  end

  defp schema_kind(_), do: :unknown

  @doc false
  @spec normalize_json_schema(any()) :: any()
  defp normalize_json_schema(value) when is_map(value) and not is_struct(value) do
    value
    |> Map.new(fn {k, v} ->
      key = if is_atom(k), do: Atom.to_string(k), else: k
      {key, normalize_json_schema(v)}
    end)
  end

  defp normalize_json_schema(value) when is_list(value) do
    Enum.map(value, &normalize_json_schema/1)
  end

  defp normalize_json_schema(value) when is_atom(value) and not is_boolean(value) do
    Atom.to_string(value)
  end

  defp normalize_json_schema(value), do: value

  defp zoi_to_json_with_metadata(schema) do
    base = Zoi.to_json_schema(schema)
    inject_zoi_metadata(schema, base)
  end

  defp inject_zoi_metadata(%Zoi.Types.Map{meta: meta, fields: fields}, json)
       when is_list(fields) do
    properties = Map.get(json, :properties) || %{}
    property_ordering = Enum.map(fields, fn {key, _field_schema} -> to_string(key) end)

    updated_props =
      Enum.reduce(fields, %{}, fn {key, field_schema}, acc ->
        field_json = Map.get(properties, key) || %{}
        Map.put(acc, to_string(key), inject_zoi_metadata(field_schema, field_json))
      end)

    json
    |> maybe_put_description(meta)
    |> Map.put("properties", updated_props)
    |> Map.put("additionalProperties", false)
    |> maybe_put_nonempty("propertyOrdering", property_ordering)
  end

  defp inject_zoi_metadata(%Zoi.Types.Array{meta: meta, inner: inner}, json) do
    items = Map.get(json, :items) || %{}

    json
    |> maybe_put_description(meta)
    |> Map.put("items", inject_zoi_metadata(inner, items))
  end

  defp inject_zoi_metadata(%Zoi.Types.Enum{meta: meta}, json) do
    json |> maybe_put_description(meta)
  end

  defp inject_zoi_metadata(%Zoi.Types.String{meta: meta}, json),
    do: maybe_put_description(json, meta)

  defp inject_zoi_metadata(%Zoi.Types.Number{meta: meta}, json),
    do: maybe_put_description(json, meta)

  defp inject_zoi_metadata(%Zoi.Types.Boolean{meta: meta}, json),
    do: maybe_put_description(json, meta)

  defp inject_zoi_metadata(%Zoi.Types.Map{meta: meta}, json),
    do: maybe_put_description(json, meta)

  defp inject_zoi_metadata(%Zoi.Types.Any{meta: meta}, json),
    do: maybe_put_description(json, meta)

  defp inject_zoi_metadata(_schema, json), do: normalize_json_schema(json)

  defp maybe_put_description(json, %Zoi.Types.Meta{} = meta) do
    case meta_description(meta) do
      nil -> json |> normalize_json_schema()
      desc -> json |> normalize_json_schema() |> Map.put("description", desc)
    end
  end

  defp meta_description(%Zoi.Types.Meta{metadata: metadata, description: desc}) do
    md_desc = Keyword.get(metadata, :description)

    cond do
      is_binary(md_desc) and md_desc != "" -> md_desc
      is_binary(desc) and desc != "" -> desc
      true -> nil
    end
  end

  @doc """
  Converts a NimbleOptions type to JSON Schema property definition.

  Takes a NimbleOptions type atom and options, converting them to the
  corresponding JSON Schema property definition with proper type mapping.

  ## Parameters

  - `type` - The NimbleOptions type atom (e.g., `:string`, `:integer`, `{:list, :string}`)
  - `opts` - Additional options including `:doc` for description

  ## Returns

  A map representing the JSON Schema property definition.

  ## Examples

      iex> ReqLLM.Schema.nimble_type_to_json_schema(:string, doc: "A text field")
      %{"type" => "string", "description" => "A text field"}

      iex> ReqLLM.Schema.nimble_type_to_json_schema({:list, :integer}, [])
      %{"type" => "array", "items" => %{"type" => "integer"}}

      iex> ReqLLM.Schema.nimble_type_to_json_schema(:pos_integer, doc: "Positive number")
      %{"type" => "integer", "minimum" => 1, "description" => "Positive number"}

      iex> ReqLLM.Schema.nimble_type_to_json_schema({:or, [:string, nil]}, [])
      %{"type" => ["string", "null"]}

      iex> ReqLLM.Schema.nimble_type_to_json_schema({:or, [:string, :integer]}, [])
      %{"anyOf" => [%{"type" => "string"}, %{"type" => "integer"}]}

  """
  @spec nimble_type_to_json_schema(atom() | tuple(), keyword()) :: map()
  def nimble_type_to_json_schema(type, opts) do
    base_schema =
      case type do
        :string ->
          %{"type" => "string"}

        :integer ->
          %{"type" => "integer"}

        :pos_integer ->
          %{"type" => "integer", "minimum" => 1}

        :non_neg_integer ->
          %{"type" => "integer", "minimum" => 0}

        :float ->
          %{"type" => "number"}

        :number ->
          %{"type" => "number"}

        :boolean ->
          %{"type" => "boolean"}

        :map ->
          %{"type" => "object"}

        :keyword_list ->
          %{"type" => "object"}

        :atom ->
          %{"type" => "string"}

        {:list, item_type} ->
          %{"type" => "array", "items" => nimble_type_to_json_schema(item_type, [])}

        {:map, opts} when is_list(opts) and opts != [] ->
          property_ordering = Enum.map(opts, fn {key, _prop_opts} -> to_string(key) end)

          required_keys =
            for {key, prop_opts} <- opts, Keyword.get(prop_opts, :required, false) == true do
              to_string(key)
            end

          properties =
            Map.new(opts, fn {prop_name, prop_opts} ->
              prop_type = Keyword.fetch!(prop_opts, :type)
              {to_string(prop_name), nimble_type_to_json_schema(prop_type, prop_opts)}
            end)

          build_object_schema(properties, required_keys, property_ordering)

        {:map, _} ->
          %{"type" => "object"}

        # Handle :in type for enums and ranges
        {:in, choices} when is_list(choices) ->
          enum_schema(choices)

        {:in, first..last//_step} ->
          %{"type" => "integer", "minimum" => first, "maximum" => last}

        {:in, %MapSet{} = choices} ->
          enum_schema(MapSet.to_list(choices))

        {:in, choices} when is_struct(choices) ->
          try do
            enum_schema(Enum.to_list(choices))
          rescue
            _ -> %{"type" => "string"}
          end

        {:or, subtypes} ->
          build_or_schema(subtypes)

        # Fallback to string for unknown types
        _ ->
          %{"type" => "string"}
      end

    # Add description if provided
    case opts[:doc] do
      nil -> base_schema
      doc -> Map.put(base_schema, "description", doc)
    end
  end

  defp enum_schema(choices), do: %{"type" => enum_type(choices), "enum" => choices}

  defp enum_type([_ | _] = choices) do
    cond do
      Enum.all?(choices, &is_integer/1) -> "integer"
      Enum.all?(choices, &is_number/1) -> "number"
      Enum.all?(choices, &is_boolean/1) -> "boolean"
      true -> "string"
    end
  end

  defp enum_type(_choices), do: "string"

  defp build_or_schema(subtypes) do
    nullable? = Enum.any?(subtypes, &is_nil/1)
    non_nil = Enum.reject(subtypes, &is_nil/1)

    case {non_nil, nullable?} do
      {[single], true} ->
        base = nimble_type_to_json_schema(single, [])

        nullable_type =
          case base["type"] do
            t when is_binary(t) -> [t, "null"]
            ts when is_list(ts) -> ts ++ ["null"]
            other -> other
          end

        base
        |> Map.put("type", nullable_type)
        |> nullable_enum_schema()

      {[single], false} ->
        nimble_type_to_json_schema(single, [])

      {many, true} ->
        variants = Enum.map(many, &nimble_type_to_json_schema(&1, []))
        %{"anyOf" => variants ++ [%{"type" => "null"}]}

      {many, false} ->
        %{"anyOf" => Enum.map(many, &nimble_type_to_json_schema(&1, []))}
    end
  end

  defp nullable_enum_schema(%{"enum" => enum} = schema) when is_list(enum) do
    Map.put(schema, "enum", Enum.uniq(enum ++ [nil]))
  end

  defp nullable_enum_schema(schema), do: schema

  @doc """
  Format a tool into Anthropic tool schema format.

  ## Parameters

    * `tool` - A `ReqLLM.Tool.t()` struct

  ## Returns

  A map containing the Anthropic tool schema format.

  ## Examples

      iex> tool = %ReqLLM.Tool{
      ...>   name: "get_weather",
      ...>   description: "Get current weather",
      ...>   parameter_schema: [
      ...>     location: [type: :string, required: true, doc: "City name"]
      ...>   ],
      ...>   callback: fn _ -> {:ok, %{}} end
      ...> }
      iex> ReqLLM.Schema.to_anthropic_format(tool)
      %{
        "name" => "get_weather",
        "description" => "Get current weather",
        "input_schema" => %{
          "type" => "object",
          "properties" => %{
            "location" => %{"type" => "string", "description" => "City name"}
          },
          "required" => ["location"]
        }
      }

  """
  @spec to_anthropic_format(ReqLLM.Tool.t()) :: map()
  def to_anthropic_format(%ReqLLM.Tool{} = tool) do
    base = %{
      "name" => tool.name,
      "description" => tool.description,
      "input_schema" => to_json(tool.parameter_schema)
    }

    base =
      if tool.strict do
        Map.put(base, "strict", true)
      else
        base
      end

    anthropic_options =
      tool
      |> ReqLLM.Tool.provider_options(:anthropic)
      |> Map.drop([
        :name,
        :description,
        :input_schema,
        :strict,
        "name",
        "description",
        "input_schema",
        "strict"
      ])
      |> stringify_tool_option_keys()

    Map.merge(base, anthropic_options)
  end

  @doc """
  Format a tool into OpenAI tool schema format.

  ## Parameters

    * `tool` - A `ReqLLM.Tool.t()` struct

  ## Returns

  A map containing the OpenAI tool schema format.

  ## Examples

      iex> tool = %ReqLLM.Tool{
      ...>   name: "get_weather",
      ...>   description: "Get current weather",
      ...>   parameter_schema: [
      ...>     location: [type: :string, required: true, doc: "City name"]
      ...>   ],
      ...>   callback: fn _ -> {:ok, %{}} end
      ...> }
      iex> ReqLLM.Schema.to_openai_format(tool)
      %{
        "type" => "function",
        "function" => %{
          "name" => "get_weather",
          "description" => "Get current weather",
          "parameters" => %{
            "type" => "object",
            "properties" => %{
              "location" => %{"type" => "string", "description" => "City name"}
            },
            "required" => ["location"]
          }
        }
      }

  """
  @spec to_openai_format(ReqLLM.Tool.t()) :: map()
  def to_openai_format(%ReqLLM.Tool{} = tool) do
    function_def = %{
      "name" => tool.name,
      "description" => tool.description,
      "parameters" => to_json(tool.parameter_schema)
    }

    function_def =
      if tool.strict do
        Map.put(function_def, "strict", true)
      else
        function_def
      end

    %{
      "type" => "function",
      "function" => function_def
    }
  end

  @doc """
  Format a tool into Google tool schema format.

  ## Parameters

    * `tool` - A `ReqLLM.Tool.t()` struct

  ## Returns

  A map containing the Google tool schema format.

  ## Examples

      iex> tool = %ReqLLM.Tool{
      ...>   name: "get_weather",
      ...>   description: "Get current weather",
      ...>   parameter_schema: [
      ...>     location: [type: :string, required: true, doc: "City name"]
      ...>   ],
      ...>   callback: fn _ -> {:ok, %{}} end
      ...> }
      iex> ReqLLM.Schema.to_google_format(tool)
      %{
        "name" => "get_weather",
        "description" => "Get current weather",
        "parameters" => %{
          "type" => "object",
          "properties" => %{
            "location" => %{"type" => "string", "description" => "City name"}
          },
          "required" => ["location"]
        }
      }

  """
  @google_forbidden_schema_keys ["$schema", "additionalProperties"]

  @spec to_google_format(ReqLLM.Tool.t()) :: map()
  def to_google_format(%ReqLLM.Tool{} = tool) do
    json_schema = to_json(tool.parameter_schema)
    parameters = deep_delete_keys(json_schema, @google_forbidden_schema_keys)

    %{
      "name" => tool.name,
      "description" => tool.description,
      "parametersJsonSchema" => parameters
    }
  end

  @doc """
  Format a tool into AWS Bedrock Converse API tool schema format.

  ## Parameters

    * `tool` - A `ReqLLM.Tool.t()` struct

  ## Returns

  A map containing the Bedrock Converse tool schema format.

  ## Examples

      iex> tool = %ReqLLM.Tool{
      ...>   name: "get_weather",
      ...>   description: "Get current weather",
      ...>   parameter_schema: [
      ...>     location: [type: :string, required: true, doc: "City name"]
      ...>   ],
      ...>   callback: fn _ -> {:ok, %{}} end
      ...> }
      iex> ReqLLM.Schema.to_bedrock_converse_format(tool)
      %{
        "toolSpec" => %{
          "name" => "get_weather",
          "description" => "Get current weather",
          "inputSchema" => %{
            "json" => %{
              "type" => "object",
              "properties" => %{
                "location" => %{"type" => "string", "description" => "City name"}
              },
              "required" => ["location"]
            }
          }
        }
      }

  """
  @spec to_bedrock_converse_format(ReqLLM.Tool.t()) :: map()
  def to_bedrock_converse_format(%ReqLLM.Tool{} = tool) do
    base = %{
      "name" => tool.name,
      "description" => tool.description,
      "inputSchema" => %{
        "json" => to_json(tool.parameter_schema)
      }
    }

    tool_spec =
      if tool.strict do
        Map.put(base, "strict", true)
      else
        base
      end

    %{"toolSpec" => tool_spec}
  end

  @doc """
  Validate data against a schema.

  Takes data and validates it against a schema. Supports multiple schema types:
  - NimbleOptions keyword schemas (expects maps)
  - Zoi schema structs (can handle maps, arrays, etc.)
  - Raw JSON Schemas (validated using JSV for JSON Schema draft 2020-12 compliance)

  ## Parameters

    * `data` - Data to validate (map, list, or other type depending on schema)
    * `schema` - Schema definition (keyword list, Zoi struct, or map)

  ## Returns

    * `{:ok, validated_data}` - Successfully validated data
    * `{:error, error}` - Validation error with details

  ## Examples

      iex> schema = [name: [type: :string, required: true], age: [type: :integer]]
      iex> data = %{"name" => "Alice", "age" => 30}
      iex> ReqLLM.Schema.validate(data, schema)
      {:ok, [name: "Alice", age: 30]}

      iex> schema = [name: [type: :string, required: true]]
      iex> data = %{"age" => 30}
      iex> ReqLLM.Schema.validate(data, schema)
      {:error, %ReqLLM.Error.Validation.Error{...}}

  """
  @spec validate(any(), keyword() | map() | struct()) ::
          {:ok, keyword() | map() | list() | any()} | {:error, ReqLLM.Error.t()}
  def validate(data, schema) do
    case schema_kind(schema) do
      :nimble ->
        if is_map(data) do
          validate_with_nimble(data, schema)
        else
          {:error,
           ReqLLM.Error.Invalid.Parameter.exception(
             parameter: "NimbleOptions schemas require map data, got: #{inspect(data)}"
           )}
        end

      :json ->
        {validator, json} = Map.pop(schema, :validate)

        with {:ok, data} <- validate_with_jsv(data, json) do
          run_validator(validator, data)
        end

      :zoi ->
        validate_with_zoi(data, schema)

      :unknown ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter: "Unsupported schema type: #{inspect(schema)}"
         )}
    end
  end

  @doc """
  Run the custom validator from `ReqLLM.json_schema/2` on data that already
  matches the JSON schema. The validator returns `{:ok, value}` or
  `{:error, reason}`. Without a validator, the data passes unchanged.
  """
  @spec run_validator(nil | (term() -> term()), term()) ::
          {:ok, term()} | {:error, ReqLLM.Error.t()}
  def run_validator(nil, data), do: {:ok, data}

  def run_validator(validator, data) when is_function(validator, 1) do
    case validator.(data) do
      {:ok, value} ->
        {:ok, value}

      {:error, reason} ->
        {:error,
         ReqLLM.Error.Validation.Error.exception(
           tag: :custom_validation_failed,
           reason: if(is_binary(reason), do: reason, else: inspect(reason)),
           context: [data: data]
         )}

      other ->
        {:error,
         ReqLLM.Error.Validation.Error.exception(
           tag: :custom_validation_failed,
           reason:
             "expected the validator to return {:ok, value} or {:error, reason}, got: #{inspect(other)}",
           context: [data: data]
         )}
    end
  end

  @doc false
  @spec validate_with_nimble(map(), keyword()) :: {:ok, keyword()} | {:error, ReqLLM.Error.t()}
  defp validate_with_nimble(data, schema) do
    with {:ok, compiled_result} <- compile(schema) do
      keyword_data =
        data
        |> Enum.map(fn {k, v} ->
          key = if is_binary(k), do: String.to_existing_atom(k), else: k
          {key, v}
        end)

      case NimbleOptions.validate(keyword_data, compiled_result.compiled) do
        {:ok, validated_data} ->
          {:ok, validated_data}

        {:error, %NimbleOptions.ValidationError{} = error} ->
          {:error,
           ReqLLM.Error.Validation.Error.exception(
             tag: :schema_validation_failed,
             reason: Exception.message(error),
             context: [data: data, schema: schema]
           )}
      end
    end
  rescue
    ArgumentError ->
      {:error,
       ReqLLM.Error.Validation.Error.exception(
         tag: :invalid_keys,
         reason: "Data contains keys that don't match schema field names",
         context: [data: data, schema: schema]
       )}
  end

  @doc false
  @spec validate_with_jsv(any(), map()) :: {:ok, any()} | {:error, ReqLLM.Error.t()}
  defp validate_with_jsv(data, schema) do
    root = get_or_build_jsv_schema(schema)

    case JSV.validate(data, root) do
      {:ok, _validated_data} ->
        # Discard JSV's cast result to preserve original data types.
        # JSV performs type coercion (e.g., 1.0 -> 1 for integer schemas),
        # but we want to maintain data fidelity.
        {:ok, data}

      {:error, validation_error} ->
        normalized_error = JSV.normalize_error(validation_error)

        {:error,
         ReqLLM.Error.Validation.Error.exception(
           tag: :json_schema_validation_failed,
           reason: format_jsv_errors(normalized_error),
           context: [data: data, schema: schema]
         )}
    end
  rescue
    e in [ArgumentError, RuntimeError, JSV.BuildError] ->
      {:error,
       ReqLLM.Error.Validation.Error.exception(
         tag: :invalid_json_schema,
         reason: "Invalid JSON Schema: #{Exception.message(e)}",
         context: [schema: schema]
       )}
  end

  defp get_or_build_jsv_schema(schema) do
    case :ets.lookup(@schema_cache, schema) do
      [{^schema, cached_root, _inserted_at, _last_access}] ->
        touch_schema_cache_entry(schema)
        cached_root

      [] ->
        built = JSV.build!(schema)
        cache_jsv_schema(schema, built)
        built
    end
  end

  defp touch_schema_cache_entry(schema) do
    :ets.update_element(@schema_cache, schema, {4, next_schema_cache_sequence()})
  end

  defp cache_jsv_schema(schema, built) do
    sequence = next_schema_cache_sequence()

    if :ets.insert_new(@schema_cache, {schema, built, sequence, sequence}) do
      trim_schema_cache()
    else
      touch_existing_schema_cache_entry(schema)
    end
  end

  defp touch_existing_schema_cache_entry(schema) do
    case :ets.lookup(@schema_cache, schema) do
      [{^schema, _cached_root, _inserted_at, _last_access}] ->
        touch_schema_cache_entry(schema)

      [] ->
        false
    end
  end

  defp trim_schema_cache do
    max_bytes = schema_cache_max_bytes()

    cond do
      :ets.info(@schema_cache, :size) == 0 ->
        :ok

      schema_cache_bytes() <= max_bytes ->
        :ok

      true ->
        evict_schema_cache_entry()
        trim_schema_cache()
    end
  end

  defp evict_schema_cache_entry do
    entries = schema_cache_entries()

    case entries do
      [] ->
        :ok

      [_ | _] ->
        entries
        |> select_schema_cache_victim()
        |> delete_schema_cache_entry()
    end
  end

  defp schema_cache_entries do
    @schema_cache
    |> :ets.select([
      {{:"$1", :_, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}
    ])
    |> Enum.map(fn {schema, inserted_at, last_access} ->
      %{schema: schema, inserted_at: inserted_at, last_access: last_access}
    end)
  end

  defp select_schema_cache_victim(entries) do
    strategy =
      Application.get_env(
        :req_llm,
        :schema_cache_eviction_strategy,
        @default_schema_cache_eviction_strategy
      )

    try do
      selected = strategy.select_victim(entries)

      if selected in entries do
        selected
      else
        warn_invalid_schema_cache_strategy(strategy)
        @default_schema_cache_eviction_strategy.select_victim(entries)
      end
    rescue
      exception ->
        warn_failed_schema_cache_strategy(strategy, Exception.message(exception))
        @default_schema_cache_eviction_strategy.select_victim(entries)
    catch
      kind, reason ->
        warn_failed_schema_cache_strategy(strategy, "#{kind}: #{inspect(reason)}")
        @default_schema_cache_eviction_strategy.select_victim(entries)
    end
  end

  defp delete_schema_cache_entry(%{
         schema: schema,
         inserted_at: inserted_at,
         last_access: last_access
       }) do
    case :ets.lookup(@schema_cache, schema) do
      [{^schema, cached_root, ^inserted_at, ^last_access}] ->
        :ets.delete_object(
          @schema_cache,
          {schema, cached_root, inserted_at, last_access}
        )

      _changed_or_removed ->
        false
    end
  end

  defp schema_cache_max_bytes do
    case Application.get_env(
           :req_llm,
           :schema_cache_max_bytes,
           @default_schema_cache_max_bytes
         ) do
      max_bytes when is_integer(max_bytes) and max_bytes >= 0 ->
        max_bytes

      invalid ->
        Logger.warning(
          "Invalid :schema_cache_max_bytes value #{inspect(invalid)}; using #{@default_schema_cache_max_bytes}"
        )

        @default_schema_cache_max_bytes
    end
  end

  defp schema_cache_bytes do
    :ets.info(@schema_cache, :memory) * :erlang.system_info(:wordsize)
  end

  defp next_schema_cache_sequence do
    System.unique_integer([:monotonic, :positive])
  end

  defp warn_invalid_schema_cache_strategy(strategy) do
    Logger.warning(
      "Schema cache eviction strategy #{inspect(strategy)} returned an unknown entry; using FIFO"
    )
  end

  defp warn_failed_schema_cache_strategy(strategy, reason) do
    Logger.warning(
      "Schema cache eviction strategy #{inspect(strategy)} failed (#{reason}); using FIFO"
    )
  end

  @doc false
  @spec validate_with_zoi(any(), struct()) ::
          {:ok, map() | list() | any()} | {:error, ReqLLM.Error.t()}
  defp validate_with_zoi(data, schema) do
    zoi_input = convert_to_zoi_format(data)

    case Zoi.parse(schema, zoi_input) do
      {:ok, parsed} ->
        {:ok, convert_from_zoi_format(parsed)}

      {:error, errors} ->
        {:error,
         ReqLLM.Error.Validation.Error.exception(
           tag: :schema_validation_failed,
           reason: format_zoi_errors(errors),
           context: [data: data, schema: schema]
         )}
    end
  end

  @doc false
  @spec convert_to_zoi_format(any()) :: any()
  defp convert_to_zoi_format(data) when is_map(data) and not is_struct(data) do
    data
    |> Map.new(fn {k, v} ->
      key = if is_binary(k), do: String.to_existing_atom(k), else: k
      {key, convert_to_zoi_format(v)}
    end)
  rescue
    ArgumentError ->
      data
  end

  defp convert_to_zoi_format(data) when is_list(data) do
    if Keyword.keyword?(data) do
      data
    else
      Enum.map(data, &convert_to_zoi_format/1)
    end
  end

  defp convert_to_zoi_format(data), do: data

  @doc false
  @spec convert_from_zoi_format(any()) :: any()
  defp convert_from_zoi_format(data) when is_map(data) and not is_struct(data) do
    data
    |> Map.new(fn {k, v} ->
      key = if is_atom(k), do: Atom.to_string(k), else: k
      {key, convert_from_zoi_format(v)}
    end)
  end

  defp convert_from_zoi_format(data) when is_list(data) do
    if Keyword.keyword?(data) do
      data
    else
      Enum.map(data, &convert_from_zoi_format/1)
    end
  end

  defp convert_from_zoi_format(data), do: data

  @doc false
  @spec format_zoi_errors([Zoi.Error.t()]) :: String.t()
  defp format_zoi_errors(errors) do
    Enum.map_join(errors, ", ", fn %Zoi.Error{path: path, message: message} ->
      case path do
        [] -> message
        _ -> "#{Enum.map_join(path, ".", &to_string/1)}: #{message}"
      end
    end)
  end

  @doc false
  @spec format_jsv_errors(map()) :: String.t()
  defp format_jsv_errors(%{details: details}) when is_list(details) do
    Enum.map_join(details, ", ", &format_jsv_error/1)
  end

  defp format_jsv_errors(error), do: inspect(error)

  @doc false
  @spec format_jsv_error(map()) :: String.t()
  defp format_jsv_error(%{"instanceLocation" => location, "error" => error}) do
    case location do
      "" -> error
      _ -> "#{location}: #{error}"
    end
  end

  defp format_jsv_error(%{"error" => error}), do: error
  defp format_jsv_error(error), do: inspect(error)

  defp build_object_schema(properties, required, property_ordering) do
    %{
      "type" => "object",
      "properties" => properties,
      "additionalProperties" => false
    }
    |> maybe_put_nonempty("required", required)
    |> maybe_put_nonempty("propertyOrdering", property_ordering)
  end

  defp maybe_put_nonempty(map, _key, []), do: map
  defp maybe_put_nonempty(map, key, value), do: Map.put(map, key, value)

  @doc """
  Converts `"properties"` maps to `Jason.OrderedObject` using `"propertyOrdering"`,
  then strips the `"propertyOrdering"` annotation.

  This is intended to be called right before `Jason.encode!` so that the JSON
  wire format has property keys in the declared order. Providers like OpenAI use
  JSON key order (not a separate annotation) to determine structured output field
  ordering.

  Google providers should **not** call this — they read `propertyOrdering` natively.
  """
  @spec apply_property_ordering(term()) :: term()
  def apply_property_ordering(data) when is_map(data) and not is_struct(data) do
    processed = Map.new(data, fn {k, v} -> {k, apply_property_ordering(v)} end)

    case {
      fetch_string_or_atom_key(processed, "properties", :properties),
      fetch_string_or_atom_key(processed, "propertyOrdering", :propertyOrdering)
    } do
      {{:ok, properties_key, props}, {:ok, ordering_key, ordering}}
      when is_map(props) and is_list(ordering) and ordering != [] ->
        ordered_keys = ordering

        ordered_values =
          Enum.flat_map(ordered_keys, fn key ->
            key_string = to_string(key)

            case fetch_property_value(props, key_string) do
              {:ok, val} -> [{key, val}]
              :error -> []
            end
          end) ++ remaining_ordered_values(props, ordered_keys)

        processed
        |> Map.put(
          properties_key,
          Jason.OrderedObject.new(stringify_ordered_keys(ordered_values))
        )
        |> Map.delete(ordering_key)

      _ ->
        processed
    end
  end

  def apply_property_ordering(data) when is_list(data) do
    Enum.map(data, &apply_property_ordering/1)
  end

  def apply_property_ordering(data), do: data

  defp fetch_string_or_atom_key(map, string_key, atom_key) do
    cond do
      Map.has_key?(map, string_key) -> {:ok, string_key, Map.fetch!(map, string_key)}
      Map.has_key?(map, atom_key) -> {:ok, atom_key, Map.fetch!(map, atom_key)}
      true -> :error
    end
  end

  defp fetch_property_value(properties, key_string) do
    Enum.find_value(properties, :error, fn {key, value} ->
      if to_string(key) == key_string, do: {:ok, value}
    end)
  end

  defp remaining_ordered_values(properties, ordered_keys) do
    ordered_key_set = MapSet.new(ordered_keys, &to_string/1)

    properties
    |> Enum.reduce([], fn {key, value}, acc ->
      key_string = to_string(key)

      if MapSet.member?(ordered_key_set, key_string) do
        acc
      else
        [{key, value} | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp stringify_ordered_keys(ordered_values) do
    Enum.map(ordered_values, fn {key, value} -> {to_string(key), value} end)
  end

  @spec deep_delete_keys(term(), [String.t() | atom()]) :: term()
  defp deep_delete_keys(map, keys) when is_map(map) do
    map
    |> Map.drop(key_variants(keys))
    |> Map.new(fn {k, v} -> {k, deep_delete_keys(v, keys)} end)
  end

  defp deep_delete_keys(list, keys) when is_list(list),
    do: Enum.map(list, &deep_delete_keys(&1, keys))

  defp deep_delete_keys(value, _keys), do: value

  defp key_variants(keys) when is_list(keys), do: Enum.flat_map(keys, &key_variants/1)
  defp key_variants(key) when is_binary(key), do: [key, String.to_atom(key)]
  defp key_variants(key) when is_atom(key), do: [key, Atom.to_string(key)]

  defp stringify_tool_option_keys(value) when is_map(value) do
    Map.new(value, fn {key, nested_value} ->
      {stringify_tool_option_key(key), stringify_tool_option_keys(nested_value)}
    end)
  end

  defp stringify_tool_option_keys(value) when is_list(value) do
    if Keyword.keyword?(value) do
      value
      |> Map.new()
      |> stringify_tool_option_keys()
    else
      Enum.map(value, &stringify_tool_option_keys/1)
    end
  end

  defp stringify_tool_option_keys(value), do: value

  defp stringify_tool_option_key(key) when is_atom(key), do: Atom.to_string(key)
  defp stringify_tool_option_key(key) when is_binary(key), do: key
  defp stringify_tool_option_key(key), do: to_string(key)
end
