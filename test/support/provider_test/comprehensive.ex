defmodule ReqLLM.ProviderTest.Comprehensive do
  @moduledoc """
  Generate per-model ExUnit tests with stable scenario tags and fixture names.
  All providers run the same scenario functions. The catalog controls eligibility.
  """

  import ExUnit.Assertions
  import ReqLLM.ProviderTest.ComprehensiveAssertions
  import ReqLLM.Test.Helpers

  alias ReqLLM.{Context, Response, StreamResponse}
  alias ReqLLM.Test.{CompatibilityScenario, Fixtures}

  def supports_object_generation?(model_spec) do
    case ReqLLM.model(model_spec) do
      {:ok, model} ->
        object_generation_supported?(model)

      {:error, _} ->
        false
    end
  end

  def supports_text_streaming?(model_spec) do
    case ReqLLM.model(model_spec) do
      {:ok, model} -> match?({:ok, _}, ReqLLM.ProviderDispatch.get(model, :chat, stream: true))
      {:error, _} -> false
    end
  end

  def supports_streaming_object_generation?(model_spec) do
    case ReqLLM.model(model_spec) do
      {:ok, model} ->
        caps = model.capabilities || %{}

        supports_object = supports_object_generation?(model_spec)
        supports_streaming = get_in(caps, [:streaming, :tool_calls]) != false

        (supports_object && supports_streaming) and
          match?({:ok, _}, ReqLLM.ProviderDispatch.get(model, :object, stream: true))

      {:error, _} ->
        false
    end
  end

  def supports_tool_calling?(model_spec) do
    case ReqLLM.model(model_spec) do
      {:ok, model} -> get_in(model.capabilities, [:tools, :enabled]) == true
      {:error, _} -> false
    end
  end

  def supports_reasoning?(model_spec) do
    case ReqLLM.model(model_spec) do
      {:ok, model} -> get_in(model.capabilities, [:reasoning, :enabled]) == true
      {:error, _} -> false
    end
  end

  def supports_forced_tool_choice?(model_spec) do
    case ReqLLM.model(model_spec) do
      {:ok, %LLMDB.Model{provider: :anthropic} = model} ->
        get_in(model.capabilities, [:tools, :forced_choice]) != false and
          ReqLLM.ModelHelpers.anthropic_thinking_off_type(model) == "disabled"

      {:ok, model} ->
        get_in(model.capabilities, [:tools, :forced_choice]) != false

      {:error, _} ->
        true
    end
  end

  defp object_generation_supported?(%LLMDB.Model{} = model) do
    match?({:ok, _}, ReqLLM.ProviderDispatch.get(model, :object)) and
      structured_outputs_supported?(model) and
      (execution_object_supported?(model) or
         json_output_supported?(model) or
         strict_tool_output_supported?(model) or
         tool_workaround_supported?(model))
  end

  defp execution_object_supported?(%LLMDB.Model{execution: execution}) when is_map(execution) do
    execution
    |> map_value(:object)
    |> supported_entry?()
  end

  defp execution_object_supported?(_model), do: false

  defp json_output_supported?(%LLMDB.Model{capabilities: capabilities}) do
    capability_enabled?(capabilities, [:json, :native]) or
      capability_enabled?(capabilities, [:json, :schema])
  end

  defp strict_tool_output_supported?(%LLMDB.Model{capabilities: capabilities}) do
    capability_enabled?(capabilities, [:tools, :strict])
  end

  defp tool_workaround_supported?(%LLMDB.Model{provider: :anthropic}), do: false

  defp tool_workaround_supported?(%LLMDB.Model{capabilities: capabilities}) do
    capability_enabled?(capabilities, [:tools, :enabled])
  end

  defp structured_outputs_supported?(%LLMDB.Model{provider: :anthropic, extra: extra}) do
    cond do
      get_in(extra || %{}, [:provider_capabilities, :structured_outputs, :supported]) == false ->
        false

      get_in(extra || %{}, [:capabilities, :structured_outputs, :supported]) == false ->
        false

      true ->
        true
    end
  end

  defp structured_outputs_supported?(_model), do: true

  defp capability_enabled?(capabilities, path) do
    capabilities
    |> path_value(path)
    |> enabled_value?()
  end

  defp supported_entry?(entry) when is_map(entry),
    do: enabled_value?(map_value(entry, :supported))

  defp supported_entry?(_entry), do: false

  defp enabled_value?(true), do: true
  defp enabled_value?(_value), do: false

  defp path_value(value, []), do: value

  defp path_value(value, [key | rest]) when is_map(value) do
    value
    |> map_value(key)
    |> path_value(rest)
  end

  defp path_value(_value, _path), do: nil

  defp map_value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, to_string(key))
    end
  end

  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)
    integration_scenarios = Keyword.get(opts, :integration_scenarios, [])

    quote bind_quoted: [provider: provider, integration_scenarios: integration_scenarios] do
      use ExUnit.Case, async: false

      alias ReqLLM.ProviderTest.Comprehensive
      alias ReqLLM.Test.{CompatibilityScenario, ModelMatrix}

      @moduletag :coverage
      @moduletag provider: to_string(provider), timeout: 300_000
      @provider provider
      @integration_scenarios integration_scenarios

      for model_spec <- ModelMatrix.models_for_provider(provider, operation: :text) do
        @model_spec model_spec

        describe model_spec do
          @describetag model: model_spec |> String.split(":", parts: 2) |> List.last()

          @tag CompatibilityScenario.tag!(:basic)
          test "basic generate_text (non-streaming)" do
            Comprehensive.basic(@provider, @model_spec)
          end

          if CompatibilityScenario.applicable?(:streaming, model_spec) do
            @tag CompatibilityScenario.tag!(:streaming)
            test "stream_text with system context and creative params" do
              Comprehensive.streaming(@provider, @model_spec)
            end
          end

          @tag CompatibilityScenario.tag!(:token_limit)
          @tag timeout: 600_000
          test "token limit constraints" do
            Comprehensive.token_limit(@provider, @model_spec)
          end

          @tag CompatibilityScenario.tag!(:usage)
          test "usage metrics and cost calculations" do
            Comprehensive.usage(@provider, @model_spec)
          end

          @tag CompatibilityScenario.tag!(:context_append)
          if :context_append in @integration_scenarios, do: @tag(:integration)

          test "context append continues conversation" do
            Comprehensive.context_append(@provider, @model_spec)
          end

          if CompatibilityScenario.applicable?(:tool_multi, model_spec) do
            @tag CompatibilityScenario.tag!(:tool_multi)
            test "tool calling - multi-tool selection" do
              Comprehensive.tool_multi(@provider, @model_spec)
            end
          end

          if CompatibilityScenario.applicable?(:tool_round_trip, model_spec) do
            @tag CompatibilityScenario.tag!(:tool_round_trip)
            test "tool calling - round trip execution" do
              Comprehensive.tool_round_trip(@provider, @model_spec)
            end
          end

          if CompatibilityScenario.applicable?(:tool_none, model_spec) do
            @tag CompatibilityScenario.tag!(:tool_none)
            test "tool calling - no tool when inappropriate" do
              Comprehensive.tool_none(@provider, @model_spec)
            end
          end

          if CompatibilityScenario.applicable?(:object_basic, model_spec) do
            @tag CompatibilityScenario.tag!(:object_basic)
            test "object generation (non-streaming)" do
              Comprehensive.object_basic(@provider, @model_spec)
            end
          end

          if CompatibilityScenario.applicable?(:object_streaming, model_spec) do
            @tag CompatibilityScenario.tag!(:object_streaming)
            test "object generation (streaming)" do
              Comprehensive.object_streaming(@provider, @model_spec)
            end
          end

          if CompatibilityScenario.applicable?(:reasoning, model_spec) do
            @tag CompatibilityScenario.tag!(:reasoning)
            test "reasoning/thinking tokens (non-streaming + streaming)" do
              Comprehensive.reasoning(@provider, @model_spec)
            end
          end
        end
      end
    end
  end

  defp weather_tools do
    [
      ReqLLM.tool(
        name: "get_weather",
        description: "Get current weather information for a location",
        parameter_schema: [
          location: [type: :string, required: true],
          unit: [type: {:in, ["celsius", "fahrenheit"]}]
        ],
        callback: fn _args -> {:ok, "Weather data"} end
      ),
      ReqLLM.tool(
        name: "tell_joke",
        description: "Tell a funny joke",
        parameter_schema: [
          topic: [type: :string, doc: "Topic for the joke"]
        ],
        callback: fn _args -> {:ok, "Why did the cat cross the road?"} end
      ),
      ReqLLM.tool(
        name: "get_time",
        description: "Get the current time",
        parameter_schema: [],
        callback: fn _args -> {:ok, "12:00 PM"} end
      )
    ]
  end

  defp unused_tools do
    [
      ReqLLM.tool(
        name: "get_weather",
        description: "Get current weather information for a location",
        parameter_schema: [
          location: [type: :string, required: true]
        ],
        callback: fn _args -> {:ok, "Weather data"} end
      )
    ]
  end

  defp addition_tools do
    [
      ReqLLM.tool(
        name: "add",
        description: "Add two integers",
        parameter_schema: [
          a: [type: :integer, required: true],
          b: [type: :integer, required: true]
        ],
        callback: fn %{a: a, b: b} -> {:ok, a + b} end
      )
    ]
  end

  def basic(provider, spec) do
    opts = reasoning_overlay(spec, param_bundles().deterministic)
    provider |> text(spec, :basic, "Hello world!", opts) |> assert_complete_text()
  end

  def streaming(provider, spec) do
    context =
      Context.new([
        Context.system("You are a helpful, creative assistant."),
        Context.user("Say hello in one short, imaginative sentence.")
      ])

    opts = reasoning_overlay(spec, param_bundles().creative)
    response = stream(provider, spec, :streaming, context, opts)
    if response.usage, do: assert(%{cached_input: _, reasoning: _} = response.usage)
    assert_complete_text(response)
  end

  def token_limit(provider, spec) do
    name = CompatibilityScenario.fixture!(:token_limit)
    {opts, expected} = token_limit_opts(spec, name)
    opts = fixture_opts(provider, name, scenario_params(spec, :token_limit, opts))
    prompt = "Write a very long story about dragons and adventures"
    spec |> text(prompt, opts) |> assert_limited(Keyword.fetch!(opts, :max_tokens), expected)
  end

  # Older probes enabled reasoning, which can raise the provider's minimum token budget.
  defp token_limit_opts(spec, name) do
    base = param_bundles().minimal

    case Fixtures.replay_path(spec, fixture: name) do
      :no_fixture ->
        {base, :length}

      {:fixture, path} ->
        fixture = read_fixture(path)
        limit = recorded_budget(fixture, path)

        {opts, expected} =
          if limit > base[:max_tokens] do
            {reasoning_overlay(spec, base),
             recorded_finish(get_in(fixture, ["response", "body"]))}
          else
            {base, :length}
          end

        opts = recorded_thinking(opts, spec, :token_limit, fixture)
        {Keyword.put(opts, :max_tokens, limit), expected}
    end
  end

  # Some legacy recordings finished naturally. Require their actual stop reason on replay.
  defp recorded_finish(%{"choices" => [%{"finish_reason" => "stop"} | _]}), do: :stop
  defp recorded_finish(%{"candidates" => [%{"finishReason" => "STOP"} | _]}), do: :stop
  defp recorded_finish(%{"status" => "completed"}), do: :stop
  defp recorded_finish(_), do: :length

  def usage(provider, spec) do
    opts = param_bundles().deterministic
    provider |> text(spec, :usage, "Hi there!", opts) |> assert_usage_response()
  end

  def context_append(provider, spec) do
    opts = param_bundles().deterministic
    ctx = Context.new([Context.user("Respond with a single word 'Hi'.")])
    first = text(provider, spec, :context_append, ctx, opts)
    assert_complete_text(first)
    next = Context.append(first.context, Context.user("Hi again"))
    second = text(provider, spec, :context_append, next, opts, 1)
    assert_complete_text(second)
    assert second.context.messages == next.messages ++ [second.message]
  end

  def tool_multi(provider, spec) do
    prompt = "What's the weather like in Paris, France?"
    opts = tool_options(spec, weather_tools())
    response = text(provider, spec, :tool_multi, prompt, opts)
    assert %{"location" => location} = assert_tool(response, "get_weather")
    assert is_binary(location) and location =~ ~r/\bParis\b/i
  end

  def tool_none(provider, spec) do
    opts = tool_options(spec, unused_tools())

    provider
    |> text(spec, :tool_none, "Tell me a joke about cats", opts)
    |> assert_complete_text()
  end

  defp tool_options(spec, tools) do
    reasoning_overlay(spec, param_bundles().deterministic) ++ [tools: tools]
  end

  def tool_round_trip(provider, spec) do
    tools = addition_tools()
    base = param_bundles().deterministic

    choice =
      cond do
        provider == :meta -> :auto
        supports_forced_tool_choice?(spec) -> %{type: "tool", name: "add"}
        provider == :anthropic -> :auto
        true -> "required"
      end

    prompt =
      "Use the add tool to compute 2 + 3. After the tool result arrives, respond with 'sum=<value>'."

    opts = base ++ [tools: tools, tool_choice: choice]
    first = text(provider, spec, :tool_round_trip, prompt, opts)
    assert %{"a" => a, "b" => b} = assert_tool(first, "add")
    assert Enum.sort([a, b]) === [2, 3]
    ctx = Context.execute_and_append_tools(first.context, Response.tool_calls(first), tools)
    provider |> text(spec, :tool_round_trip, ctx, base, 1) |> assert_sum()
  end

  @profile_prompt "Generate a software engineer profile"
  @profile_schema [
    name: [type: :string, required: true, doc: "Person's full name"],
    age: [type: :pos_integer, required: true, doc: "Person's age in years"],
    occupation: [type: :string, doc: "Person's job or profession"]
  ]

  def object_basic(provider, spec) do
    opts = profile_options(provider, spec, :object_basic)

    assert {:ok, %Response{} = response} =
             ReqLLM.generate_object(spec, @profile_prompt, @profile_schema, opts)

    if response.usage, do: assert_usage(response.usage)
    assert_profile(response)
  end

  def object_streaming(provider, spec) do
    opts = profile_options(provider, spec, :object_streaming)

    ReqLLM.stream_object(spec, @profile_prompt, @profile_schema, opts)
    |> finish_stream()
    |> assert_profile()
  end

  defp profile_options(provider, spec, scenario) do
    opts = reasoning_overlay(spec, param_bundles().deterministic)
    scenario_opts(provider, spec, scenario, opts, 0)
  end

  def reasoning(provider, spec) do
    config = param_bundles(provider)
    prompts = config.reasoning_prompts

    settings = [
      temperature: 1.0,
      reasoning_effort: config.reasoning[:reasoning_effort]
    ]

    opts = Keyword.merge(Keyword.delete(config.deterministic, :temperature), settings)
    prompt = reasoning_prompt(spec, prompts.basic)
    response = text(provider, spec, :reasoning, prompt, opts)
    assert_reasoning(response, ~r/\b84\b/)

    if supports_text_streaming?(spec) do
      context =
        Context.new([
          Context.system(prompts.streaming_system),
          Context.user(prompts.streaming_user)
        ])

      opts = Keyword.merge(Keyword.delete(config.creative, :temperature), settings)
      provider |> stream(spec, :reasoning, context, opts, 1) |> assert_reasoning(~r/\b45\b/)
    end
  end

  # Keep the original input for older recordings without asking live models for private reasoning.
  defp reasoning_prompt(spec, prompt) do
    legacy = "Solve 12*7 and show your internal thinking (brief)."

    case Fixtures.replay_path(spec, fixture: CompatibilityScenario.fixture!(:reasoning)) do
      {:fixture, path} ->
        case read_fixture(path) do
          %{"format" => _} -> prompt
          %{"request" => request} -> if Jason.encode!(request) =~ legacy, do: legacy, else: prompt
        end

      :no_fixture ->
        prompt
    end
  end

  defp scenario_opts(provider, spec, scenario, opts, index) do
    name = CompatibilityScenario.fixture!(scenario, index)

    {opts, budget} =
      case Fixtures.replay_path(spec, fixture: name) do
        {:fixture, path} ->
          fixture = read_fixture(path)
          {recorded_thinking(opts, spec, scenario, fixture), recorded_budget(fixture, path)}

        :no_fixture ->
          {opts, token_budget_for(spec)}
      end

    opts = scenario_params(spec, scenario, opts)
    fixture_opts(provider, name, Keyword.put(opts, :max_tokens, budget))
  end

  # At temperature zero, audio replies can continue until the cap. Streams require PCM16.
  defp scenario_params("openai:gpt-audio" <> _, scenario, opts) when scenario != :token_limit do
    opts = Keyword.put(opts, :temperature, 0.7)

    if scenario in [:streaming, :object_streaming] do
      Keyword.put(opts, :audio, %{voice: "alloy", format: "pcm16"})
    else
      opts
    end
  end

  defp scenario_params("google:" <> _ = spec, _, opts) do
    if ReqLLM.Providers.Google.supports_sampling?(ReqLLM.model!(spec)),
      do: opts,
      else: Keyword.drop(opts, [:temperature, :top_p])
  end

  defp scenario_params(_, _, opts), do: opts

  defp read_fixture(path), do: path |> File.read!() |> Jason.decode!()

  # Older Gemini requests distinguished an explicit zero budget from an omitted option.
  defp recorded_thinking(opts, "google:" <> _, scenario, fixture)
       when not is_map_key(fixture, "format") do
    case get_in(fixture, ["request", "canonical_json", "generationConfig", "thinkingConfig"]) do
      %{"thinkingBudget" => 0} -> merge_provider_options(opts, google_thinking_budget: 0)
      nil when scenario in [:basic, :token_limit] -> Keyword.delete(opts, :reasoning_effort)
      _ -> opts
    end
  end

  defp recorded_thinking(opts, _, _, _), do: opts

  # The recorded limit is a scenario input. The adapter must still encode it correctly.
  defp recorded_budget(fixture, path) do
    body = get_in(fixture, ["request", "canonical_json"])

    limit =
      body["max_tokens"] || body["max_completion_tokens"] || body["max_output_tokens"] ||
        get_in(body, ["generationConfig", "maxOutputTokens"]) ||
        get_in(body, ["inferenceConfig", "maxTokens"])

    assert is_integer(limit) and limit > 0, "Missing or invalid token budget in #{path}"
    limit
  end

  defp text(provider, spec, scenario, input, opts, index \\ 0) do
    text(spec, input, scenario_opts(provider, spec, scenario, opts, index))
  end

  defp text(spec, input, opts) do
    assert {:ok, %Response{} = response} = ReqLLM.generate_text(spec, input, opts)
    assert_assistant_response(response)
    if response.usage, do: assert_usage(response.usage)
    response
  end

  defp stream(provider, spec, scenario, input, opts, index \\ 0) do
    opts = scenario_opts(provider, spec, scenario, opts, index)
    ReqLLM.stream_text(spec, input, opts) |> finish_stream()
  end

  defp finish_stream(result) do
    assert {:ok, %StreamResponse{} = stream} = result
    assert stream.stream
    assert stream.metadata_handle
    assert {:ok, %Response{} = response} = StreamResponse.to_response(stream)
    assert response.message.role == :assistant
    if response.usage, do: assert_usage(response.usage)
    response
  end
end
