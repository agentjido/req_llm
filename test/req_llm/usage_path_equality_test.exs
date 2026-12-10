defmodule ReqLLM.Test.UsagePathEquality.OldStepUsage do
  @moduledoc """
  Centralized Req step that extracts token usage from provider responses,
  normalizes usage values across providers, computes costs, and emits telemetry.

  This step:
  * Extracts token usage numbers from provider responses
  * Normalizes usage data across different provider formats
  * Calculates costs using ReqLLM.Model cost metadata
  * Stores usage data in `response.private[:req_llm][:usage]`
  * Emits telemetry events for monitoring

  ## Usage

      request
      |> ReqLLM.Step.Usage.attach(model)

  ## Telemetry Events

  Emits `[:req_llm, :token_usage]` events with:
  * Measurements: `%{tokens: %{input: 123, output: 456, reasoning: 64}, cost: 0.0123}`
  * Metadata: `%{model: %LLMDB.Model{}}`
  """

  alias ReqLLM.Usage.Cost

  @telemetry_cost_keys [:input_cost, :output_cost, :reasoning_cost, :total_cost]

  @doc """
  Attaches the Usage step to a Req request.

  ## Parameters

  - `req` - The Req.Request struct
  - `model` - Optional ReqLLM.Model struct for cost calculation
  - `opts` - Optional placement settings. `:before` inserts the step before a
    named response step and appends it when that name is absent.

  ## Examples

      request
      |> ReqLLM.Step.Usage.attach(model)

      request
      |> ReqLLM.Step.Usage.attach(model, before: :llm_telemetry_stop)

  """
  @spec attach(Req.Request.t(), LLMDB.Model.t() | nil, keyword()) :: Req.Request.t()
  def attach(%Req.Request{} = req, model \\ nil, opts \\ []) do
    req
    |> attach_response_step(Keyword.get(opts, :before))
    |> then(fn r ->
      if model, do: Req.Request.put_private(r, :req_llm_model, model), else: r
    end)
  end

  defp attach_response_step(req, nil) do
    Req.Request.append_response_steps(req, llm_usage: &__MODULE__.handle/1)
  end

  defp attach_response_step(req, before) when is_atom(before) do
    {leading, trailing} =
      Enum.split_while(req.response_steps, fn {name, _step} -> name != before end)

    %{req | response_steps: leading ++ [llm_usage: &__MODULE__.handle/1] ++ trailing}
  end

  @doc false
  @spec handle({Req.Request.t(), Req.Response.t()}) :: {Req.Request.t(), Req.Response.t()}
  def handle({req, resp}) do
    with {:ok, model} <- fetch_model(req),
         provider_module = provider_module_from_model(model),
         {:ok, usage} <- extract_usage(resp.body, provider_module, model),
         usage <- complete_operation_usage(usage, req.options[:operation]),
         {:ok, cost_breakdown} <-
           Cost.breakdown(usage, model, pricing_context(req, resp.body, model)) do
      meta = usage |> Cost.merge(cost_breakdown) |> telemetry_measurements(usage)

      ReqLLM.Telemetry.emit_token_usage(
        model,
        meta,
        request_id: req.private[:req_llm_request_id],
        operation: req.options[:operation] || :chat,
        mode: :sync,
        provider: model.provider,
        transport: :req
      )

      req_llm_data = Map.get(resp.private, :req_llm, %{})

      updated_req_llm_data =
        case cost_breakdown do
          %{cost: %{} = cost} -> Map.merge(req_llm_data, %{usage: meta, cost: cost})
          _ -> req_llm_data |> Map.put(:usage, meta) |> Map.delete(:cost)
        end

      updated_resp =
        case resp.body do
          %ReqLLM.Response{usage: response_usage} when is_map(response_usage) ->
            cached_read_tokens = usage[:cached_input] || 0
            cache_creation_tokens = usage[:cache_creation] || 0

            augmented_usage =
              response_usage
              |> Map.put_new(:input_tokens, usage.input)
              |> Map.put_new(:output_tokens, usage.output)
              |> maybe_put_total_tokens(usage.total_tokens)
              |> Map.put(:reasoning_tokens, usage.reasoning)
              |> Map.put(:tool_use_input_tokens, usage.tool_use_input_tokens)
              |> Map.put(:cached_tokens, cached_read_tokens)
              |> Map.put(:cache_creation_tokens, cache_creation_tokens)
              |> Map.put(:tool_usage, usage.tool_usage)
              |> Map.put(:image_usage, usage.image_usage)
              |> Map.merge(Map.take(usage, [:provider_cost]))
              |> Cost.merge(cost_breakdown)

            updated_body = %{resp.body | usage: augmented_usage}
            %{resp | body: updated_body}

          _ ->
            resp
        end

      updated_resp = %{
        updated_resp
        | private: Map.put(updated_resp.private, :req_llm, updated_req_llm_data)
      }

      {req, updated_resp}
    else
      _ -> {req, drop_cost(resp)}
    end
  end

  defp drop_cost(%Req.Response{private: %{req_llm: %{cost: _} = data}} = resp),
    do: %{resp | private: Map.put(resp.private, :req_llm, Map.delete(data, :cost))}

  defp drop_cost(resp), do: resp

  defp pricing_context(req, body, %LLMDB.Model{provider: provider}) do
    case ReqLLM.Provider.Declarations.first_party(provider, :resolved_pricing_context, 4) do
      {:ok, provider_module} ->
        provider_module.resolved_pricing_context(
          req.url,
          provider_module.resolved_pricing_metadata(body),
          req.private[:req_llm_pricing_context],
          req.body || req.options[:json]
        )

      :error ->
        req.private[:req_llm_pricing_context]
    end
  end

  defp complete_operation_usage(%{usage_reported: reported} = usage, operation)
       when operation in [:rerank, :embedding] do
    %{usage | usage_reported: Map.put(reported, :output, true)}
  end

  defp complete_operation_usage(usage, _operation), do: usage

  @spec provider_module_from_model(LLMDB.Model.t()) :: module() | nil
  defp provider_module_from_model(%LLMDB.Model{provider: provider_id}) do
    case ReqLLM.provider(provider_id) do
      {:ok, module} -> module
      _ -> nil
    end
  end

  @spec extract_usage(any, module() | nil, LLMDB.Model.t() | nil) :: {:ok, map()} | :error
  defp extract_usage(body, provider_module, model) do
    case provider_module do
      nil -> fallback_extract_usage(body)
      module -> provider_extract_usage(body, module, model) || fallback_extract_usage(body)
    end
  end

  defp provider_extract_usage(body, module, model) when is_atom(module) do
    if function_exported?(module, :extract_usage, 2) do
      case module.extract_usage(body, model) do
        {:ok, usage} -> {:ok, ReqLLM.Usage.normalize(usage)}
        _ -> nil
      end
    end
  end

  @spec fallback_extract_usage(any) :: {:ok, map()} | :error
  defp fallback_extract_usage(%{"usage" => usage}) when is_map(usage) do
    {:ok, ReqLLM.Usage.normalize(usage)}
  end

  defp fallback_extract_usage(%{"prompt_tokens" => input, "completion_tokens" => output}) do
    {:ok, ReqLLM.Usage.normalize(%{input: input, output: output})}
  end

  defp fallback_extract_usage(%{"input_tokens" => input, "output_tokens" => output}) do
    {:ok, ReqLLM.Usage.normalize(%{input: input, output: output})}
  end

  defp fallback_extract_usage(%ReqLLM.Response{usage: usage}) when is_map(usage) do
    {:ok, ReqLLM.Usage.normalize(usage)}
  end

  defp fallback_extract_usage(_), do: :error

  defp maybe_put_total_tokens(map, total) when is_number(total) do
    Map.put_new(map, :total_tokens, total)
  end

  defp maybe_put_total_tokens(map, _total), do: map

  defp telemetry_measurements(priced_usage, tokens) do
    priced_usage
    |> Map.take(@telemetry_cost_keys)
    |> Map.put(:tokens, tokens)
    |> Map.put(:cost, Map.get(priced_usage, :total_cost))
    |> Map.put(:pricing, priced_usage.pricing)
  end

  @spec fetch_model(Req.Request.t()) :: {:ok, LLMDB.Model.t()} | :error
  defp fetch_model(%Req.Request{private: private, options: options}) do
    case private[:req_llm_model] || options[:model] do
      %LLMDB.Model{} = model -> {:ok, model}
      _ -> :error
    end
  end
end

defmodule ReqLLM.Test.UsagePathEquality.OldStreamUsage do
  @moduledoc false

  def reduce_chunk(metadata, chunk, state) do
    updated_metadata =
      case chunk.type do
        :meta ->
          chunk_meta = chunk.metadata || %{}

          usage = Map.get(chunk_meta, :usage)

          merged_metadata =
            Map.merge(
              metadata,
              Map.drop(chunk_meta, [
                :usage,
                "usage",
                :builtin_tool_started,
                "builtin_tool_started"
              ])
            )

          merged_metadata =
            if match?({:ok, _}, pricing_facts_module(state.model.provider)) do
              provider_meta =
                merge_provider_metadata(
                  provider_metadata(metadata),
                  provider_metadata(chunk_meta),
                  state.model.provider
                )

              merged_metadata
              |> Map.delete("provider_meta")
              |> Map.put(:provider_meta, provider_meta)
            else
              merged_metadata
            end

          if usage do
            normalized_usage = ReqLLM.Usage.normalize(usage)

            merged_metadata
            |> Map.update(:usage, normalized_usage, fn existing ->
              ReqLLM.Usage.merge(existing, normalized_usage)
            end)
            |> price_stream_usage(state)
          else
            if returned_pricing_fact?(provider_metadata(chunk_meta), state.model.provider) do
              price_stream_usage(merged_metadata, state)
            else
              merged_metadata
            end
          end

        _ ->
          metadata
      end

    updated_metadata
  end

  defp price_stream_usage(%{usage: usage} = metadata, state) do
    context =
      case ReqLLM.Provider.Declarations.first_party(
             state.model.provider,
             :resolved_pricing_context,
             4
           ) do
        {:ok, provider_module} ->
          provider_module.resolved_pricing_context(
            state.http_context && state.http_context.url,
            Map.get(metadata, :provider_meta),
            state.pricing_context,
            state.canonical_json
          )

        :error ->
          state.pricing_context
      end

    Map.put(
      metadata,
      :usage,
      ReqLLM.Usage.Cost.apply(usage, state.model, pricing_context: context)
    )
  end

  defp price_stream_usage(metadata, _state), do: metadata

  defp provider_metadata(metadata) do
    case ReqLLM.MapAccess.get_raw(metadata, :provider_meta) do
      provider_meta when is_map(provider_meta) -> provider_meta
      _ -> %{}
    end
  end

  defp pricing_fact_keys(provider) do
    case pricing_facts_module(provider) do
      {:ok, provider_module} -> provider_module.resolved_pricing_fact_keys()
      :error -> []
    end
  end

  defp pricing_facts_module(provider),
    do: ReqLLM.Provider.Declarations.first_party(provider, :resolved_pricing_fact_keys, 0)

  defp returned_pricing_fact?(provider_meta, provider) do
    Enum.any?(pricing_fact_keys(provider), fn key ->
      Map.has_key?(provider_meta, key) or Map.has_key?(provider_meta, Atom.to_string(key))
    end)
  end

  defp merge_provider_metadata(existing, incoming, provider) do
    Enum.reduce(pricing_fact_keys(provider), Map.merge(existing, incoming), fn key, merged ->
      string_key = Atom.to_string(key)

      cond do
        Map.has_key?(incoming, key) -> Map.delete(merged, string_key)
        Map.has_key?(incoming, string_key) -> Map.delete(merged, key)
        true -> merged
      end
    end)
  end
end

defmodule ReqLLM.Test.UsagePathEquality.ExtractingProvider do
  @moduledoc false
  @behaviour ReqLLM.Provider

  def provider_id, do: :usage_path_extracting

  def extract_usage(%{"meter" => meter}, _model) when is_map(meter),
    do: {:ok, Map.put(meter, "billing_usage_complete", true)}

  def extract_usage(_body, _model), do: {:error, :no_usage}

  def prepare_request(_op, _model, _data, _opts), do: {:error, :not_implemented}
  def attach(_req, _model, _opts), do: {:error, :not_implemented}
  def encode_body(_req), do: {:error, :not_implemented}
  def decode_response(_resp), do: {:error, :not_implemented}
end

defmodule ReqLLM.Test.UsagePathEquality.PlainProvider do
  @moduledoc false
  @behaviour ReqLLM.Provider

  def provider_id, do: :usage_path_plain

  def prepare_request(_op, _model, _data, _opts), do: {:error, :not_implemented}
  def attach(_req, _model, _opts), do: {:error, :not_implemented}
  def encode_body(_req), do: {:error, :not_implemented}
  def decode_response(_resp), do: {:error, :not_implemented}
end

defmodule ReqLLM.UsagePathEqualityTest do
  @moduledoc """
  V2-13A: buffered and streamed usage and cost go through
  `ReqLLM.Usage.Pipeline`. The old `ReqLLM.Step.Usage` and the old
  `ReqLLM.StreamServer` usage code are copied verbatim into
  `OldStepUsage` and `OldStreamUsage`. Each comparison runs the old and the
  new code on the same input and asserts equal usage maps, cost fields,
  response private data, and telemetry usage values.
  """

  use ExUnit.Case, async: false

  import ReqLLM.Test.StreamServerHelpers

  alias ReqLLM.StreamChunk
  alias ReqLLM.Streaming.Decoder
  alias ReqLLM.StreamServer
  alias ReqLLM.Test.ProviderRegistration
  alias ReqLLM.Test.Transcript
  alias ReqLLM.Test.UsagePathEquality.ExtractingProvider
  alias ReqLLM.Test.UsagePathEquality.OldStepUsage
  alias ReqLLM.Test.UsagePathEquality.OldStreamUsage
  alias ReqLLM.Test.UsagePathEquality.PlainProvider
  alias ReqLLM.Test.VCR

  @moduletag :capture_log

  @families [
    :openai_chat,
    :openai_responses,
    :anthropic,
    :google,
    :bedrock_converse,
    :xai,
    :openai_compatible,
    :third_party_extracting,
    :third_party_plain
  ]

  setup do
    Process.flag(:trap_exit, true)
    ProviderRegistration.register_provider(ExtractingProvider)
    ProviderRegistration.register_provider(PlainProvider)

    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        [[:req_llm, :token_usage], [:req_llm, :request, :stop]],
        &__MODULE__.forward_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "buffered path" do
    test "every family, payload, pricing, and body form gives the old values" do
      count =
        for family <- @families,
            model <- models(family),
            {payload_name, payload} <- payloads(),
            {body_name, body} <- bodies(family, payload),
            pricing_context <- pricing_contexts(),
            operation <- [nil, :rerank],
            private <- [%{}, %{req_llm: %{cost: :stale, other: 1}}],
            reduce: 0 do
          acc ->
            request = buffered_request(family, model, pricing_context, operation)
            response = %Req.Response{status: 200, body: body, private: private}

            assert_same(
              run_buffered(ReqLLM.Step.Usage, request, response),
              run_buffered(OldStepUsage, request, response),
              {family, model.id, payload_name, body_name, pricing_context, operation, private}
            )

            acc + 1
        end

      IO.puts("\nV2-13A buffered table comparisons: #{count}")
      assert count > 10_000
    end

    test "a request without a model is left unchanged except for a stale cost" do
      for body <- [%{"usage" => %{"prompt_tokens" => 1}}, nil],
          private <- [%{}, %{req_llm: %{cost: :stale}}] do
        request = %Req.Request{options: %{}, private: %{}}
        response = %Req.Response{status: 200, body: body, private: private}

        assert_same(
          run_buffered(ReqLLM.Step.Usage, request, response),
          run_buffered(OldStepUsage, request, response),
          {body, private}
        )
      end
    end
  end

  describe "streamed path" do
    test "every family, payload, report sequence, and pricing gives the old values" do
      count =
        for family <- @families,
            model <- models(family),
            {payload_name, payload} <- stream_payloads(),
            {reports_name, chunks} <- report_sequences(payload),
            pricing_context <- stream_pricing_contexts(model),
            reduce: 0 do
          acc ->
            options = stream_options(family, pricing_context)

            assert_same(
              run_new_stream(model, chunks, options),
              run_old_stream(model, chunks, options),
              {family, model.id, payload_name, reports_name, pricing_context}
            )

            acc + 1
        end

      IO.puts("\nV2-13A streamed table comparisons: #{count}")
      assert count > 1_000
    end

    test "a stream without fixture context or with non-map provider metadata gives the old values" do
      for family <- [:openai_chat, :anthropic, :google, :third_party_plain],
          model <- models(family),
          chunks <- [
            [meta(%{usage: %{"prompt_tokens" => 3, "completion_tokens" => 4}})],
            [meta(%{provider_meta: nil}), meta(%{usage: %{input_tokens: 3, output_tokens: 4}})],
            [meta(%{"provider_meta" => %{"service_tier" => "flex"}})],
            [StreamChunk.text("hi")]
          ] do
        options = [pricing_context: nil, http_context: nil, canonical_json: nil]

        assert_same(
          run_new_stream(model, chunks, options),
          run_old_stream(model, chunks, options),
          {family, model.id, chunks}
        )
      end
    end
  end

  describe "recorded fixtures" do
    test "every recorded fixture with usage gives the old values on its path" do
      counts =
        "test/support/fixtures/**/*.json"
        |> Path.wildcard()
        |> Enum.reduce(%{}, fn path, counts ->
          kinds = compare_fixture(path)

          Enum.reduce(kinds, counts, fn kind, acc ->
            Map.update(acc, kind, 1, &(&1 + 1))
          end)
        end)

      IO.puts("\nV2-13A recorded fixture comparisons: #{inspect(counts)}")
      assert Map.get(counts, :buffered, 0) > 500
      assert Map.get(counts, :stream, 0) > 500
    end
  end

  @doc false
  def forward_event(event, measurements, metadata, owner) do
    send(owner, {:usage_path_event, event, metadata[:request_id], measurements, metadata})
  end

  defp run_buffered(module, request, response) do
    request_id = "usage-path-buffered"
    request = Req.Request.put_private(request, :req_llm_request_id, request_id)
    result = outcome(fn -> module.handle({request, response}) end)
    {result, received_events(request_id)}
  end

  defp run_new_stream(model, chunks, options) do
    server =
      start_server(
        provider_mod: PlainProvider,
        model: model,
        canonical_stream?: true,
        high_watermark: 1_000_000,
        pricing_context: options[:pricing_context]
      )

    _task = mock_http_task(server)

    if options[:http_context] do
      :ok =
        StreamServer.set_fixture_context(server, options[:http_context], options[:canonical_json])
    end

    telemetry = stream_telemetry(model)
    :ok = StreamServer.set_telemetry_context(server, telemetry)

    for chunk <- chunks do
      :ok = StreamServer.in_process_event(server, {:chunk, chunk})
    end

    :ok = StreamServer.http_event(server, :done)
    {:ok, metadata} = StreamServer.await_metadata(server, 2_000)
    StreamServer.cancel(server)

    stream_view(metadata, received_events(telemetry.request_id))
  end

  defp run_old_stream(model, chunks, options) do
    state = %{
      model: model,
      pricing_context: options[:pricing_context],
      http_context: options[:http_context],
      canonical_json: options[:canonical_json]
    }

    reduce =
      &Enum.reduce(&1, %{}, fn chunk, acc -> OldStreamUsage.reduce_chunk(acc, chunk, state) end)

    metadata = reduce.(chunks)

    stopped =
      case Enum.find_index(chunks, &Decoder.terminal_chunk?/1) do
        nil -> metadata
        index -> reduce.(Enum.take(chunks, index + 1))
      end

    old_stream_view(model, metadata, stopped[:usage])
  end

  defp old_stream_view(model, metadata, usage) do
    request_id = "usage-path-old-" <> Integer.to_string(System.unique_integer([:positive]))

    if is_map(usage) do
      ReqLLM.Telemetry.emit_token_usage(model, usage, request_id: request_id)
    end

    token_usage =
      Enum.filter(received_events(request_id), &match?({[:req_llm, :token_usage], _}, &1))

    %{
      usage: metadata[:usage],
      provider_meta: metadata[:provider_meta],
      token_usage: token_usage,
      stop_usage: usage
    }
  end

  defp stream_view(metadata, events) do
    stop_usage =
      case Enum.find(events, &match?({[:req_llm, :request, :stop], _}, &1)) do
        {_event, %{usage: usage}} -> usage
        nil -> :no_stop_event
      end

    %{
      usage: metadata[:usage],
      provider_meta: metadata[:provider_meta],
      token_usage: Enum.filter(events, &match?({[:req_llm, :token_usage], _}, &1)),
      stop_usage: stop_usage
    }
  end

  defp stream_telemetry(model) do
    model
    |> ReqLLM.Telemetry.new_context([], mode: :stream, transport: :finch, operation: :chat)
    |> ReqLLM.Telemetry.start_request(%{})
  end

  defp received_events(request_id) do
    receive do
      {:usage_path_event, [:req_llm, :token_usage] = event, ^request_id, measurements, _meta} ->
        [{event, measurements} | received_events(request_id)]

      {:usage_path_event, [:req_llm, :request, :stop] = event, ^request_id, _measurements, meta} ->
        [{event, %{usage: meta[:usage]}} | received_events(request_id)]
    after
      0 -> []
    end
  end

  defp buffered_request(family, model, pricing_context, operation) do
    options =
      %{json: %{"service_tier" => "flex", "speed" => "fast"}}
      |> then(&if(operation, do: Map.put(&1, :operation, operation), else: &1))

    private =
      if pricing_context,
        do: %{req_llm_model: model, req_llm_pricing_context: pricing_context},
        else: %{req_llm_model: model}

    %Req.Request{url: URI.parse(url(family)), options: options, private: private}
  end

  defp stream_options(family, pricing_context) do
    [
      pricing_context: pricing_context,
      http_context: %{url: url(family)},
      canonical_json: %{"service_tier" => "flex", "speed" => "fast"}
    ]
  end

  defp pricing_contexts, do: [nil, %{service_tier: "flex"}, [service_tier: "default"]]

  defp stream_pricing_contexts(%LLMDB.Model{id: "usage-path-tiered"}),
    do: [nil, %{service_tier: "flex"}]

  defp stream_pricing_contexts(_model), do: [nil]

  defp url(:openai_chat), do: "https://api.openai.com/v1/chat/completions"
  defp url(:openai_responses), do: "https://api.openai.com/v1/responses"
  defp url(:anthropic), do: "https://api.anthropic.com/v1/messages"

  defp url(:google),
    do: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:generateContent"

  defp url(:bedrock_converse),
    do: "https://bedrock-runtime.us-east-1.amazonaws.com/model/amazon.nova-lite-v1:0/converse"

  defp url(:xai), do: "https://api.x.ai/v1/chat/completions"
  defp url(:openai_compatible), do: "https://api.groq.com/openai/v1/chat/completions"
  defp url(_family), do: "https://custom.example/v1/generate"

  defp models(family) do
    catalog = catalog_model(family)
    [catalog, %{catalog | pricing: nil, cost: nil}, tiered_model(catalog.provider)]
  end

  defp catalog_model(:openai_chat), do: ReqLLM.model!("openai:gpt-4o")
  defp catalog_model(:openai_responses), do: ReqLLM.model!("openai:gpt-5")
  defp catalog_model(:anthropic), do: ReqLLM.model!("anthropic:claude-sonnet-4-5-20250929")
  defp catalog_model(:google), do: ReqLLM.model!("google:gemini-2.5-pro")
  defp catalog_model(:bedrock_converse), do: ReqLLM.model!("amazon_bedrock:amazon.nova-lite-v1:0")
  defp catalog_model(:xai), do: ReqLLM.model!("xai:grok-3")
  defp catalog_model(:openai_compatible), do: ReqLLM.model!("groq:llama-3.3-70b-versatile")

  defp catalog_model(:third_party_extracting),
    do:
      ReqLLM.model!(%{
        provider: :usage_path_extracting,
        id: "m",
        cost: %{input: 3.0, output: 15.0}
      })

  defp catalog_model(:third_party_plain),
    do:
      ReqLLM.model!(%{
        provider: :usage_path_plain,
        id: "m",
        cost: %{input: 3.0, output: 15.0, cache_read: 0.3}
      })

  defp tiered_model(provider) do
    components =
      for {tier, multiplier} <- [{"default", 1.0}, {"flex", 0.5}],
          {meter, rate} <- [{"input", 0.02}, {"output", 0.04}, {"cache_read", 0.01}] do
        %{
          id: "token.#{meter}.#{tier}",
          kind: "token",
          per: 1,
          rate: rate * multiplier,
          applies_when: %{service_tier: tier}
        }
      end

    %LLMDB.Model{
      provider: provider,
      id: "usage-path-tiered",
      pricing: %{currency: "USD", components: components}
    }
  end

  defp payloads do
    [
      {:nil_usage, nil},
      {:empty, %{}},
      {:openai_plain,
       %{"prompt_tokens" => 100, "completion_tokens" => 50, "total_tokens" => 150}},
      {:openai_cached,
       %{
         "prompt_tokens" => 100,
         "completion_tokens" => 50,
         "prompt_tokens_details" => %{"cached_tokens" => 40}
       }},
      {:openai_reasoning,
       %{
         "prompt_tokens" => 100,
         "completion_tokens" => 50,
         "completion_tokens_details" => %{"reasoning_tokens" => 20}
       }},
      {:openai_provider_cost,
       %{"prompt_tokens" => 10, "completion_tokens" => 5, "cost" => 0.0042, "is_byok" => false}},
      {:responses,
       %{
         "input_tokens" => 100,
         "output_tokens" => 50,
         "total_tokens" => 150,
         "input_tokens_details" => %{"cached_tokens" => 30},
         "output_tokens_details" => %{"reasoning_tokens" => 10}
       }},
      {:anthropic_cache,
       %{
         "input_tokens" => 100,
         "output_tokens" => 50,
         "cache_creation_input_tokens" => 25,
         "cache_read_input_tokens" => 40,
         "service_tier" => "standard"
       }},
      {:anthropic_cache_ttl,
       %{
         "input_tokens" => 100,
         "output_tokens" => 50,
         "cache_creation" => %{
           "ephemeral_5m_input_tokens" => 10,
           "ephemeral_1h_input_tokens" => 15
         },
         "cache_creation_input_tokens" => 25,
         "server_tool_use" => %{"web_search_requests" => 2}
       }},
      {:google_thoughts_cached,
       %{
         "promptTokenCount" => 100,
         "candidatesTokenCount" => 50,
         "thoughtsTokenCount" => 20,
         "cachedContentTokenCount" => 40,
         "toolUsePromptTokenCount" => 7,
         "totalTokenCount" => 177
       }},
      {:bedrock,
       %{
         "inputTokens" => 100,
         "outputTokens" => 50,
         "totalTokens" => 150,
         "cacheReadInputTokens" => 20,
         "cacheWriteInputTokens" => 10
       }},
      {:tool_usage,
       %{
         input_tokens: 10,
         output_tokens: 5,
         tool_usage: %{web_search: %{count: 2, unit: "call"}}
       }},
      {:image_usage,
       %{
         input_tokens: 10,
         output_tokens: 0,
         image_usage: %{generated: %{count: 2, size_class: "1024"}}
       }},
      {:canonical_atoms,
       %{
         input_tokens: 100,
         output_tokens: 50,
         cached_input: 30,
         reasoning: 10,
         cache_creation: 5,
         input_includes_cached: false
       }},
      {:missing_output, %{"prompt_tokens" => 10}},
      {:missing_input, %{"completion_tokens" => 10}},
      {:zero, %{"prompt_tokens" => 0, "completion_tokens" => 0, "total_tokens" => 0}},
      {:nil_values, %{"prompt_tokens" => nil, "completion_tokens" => nil}},
      {:strings,
       %{"prompt_tokens" => "100", "completion_tokens" => "50", "total_tokens" => "150"}},
      {:malformed_strings, %{"prompt_tokens" => "1e2", "completion_tokens" => "x"}},
      {:floats, %{"prompt_tokens" => 10.0, "completion_tokens" => 5.5}},
      {:negative, %{"prompt_tokens" => -1, "completion_tokens" => 5}},
      {:compute_units, %{"input_tokens" => 5, "output_tokens" => 6, "compute_units" => 3}},
      {:reported_flags,
       %{
         input_tokens: 5,
         output_tokens: 6,
         usage_reported: %{input: true, output: false},
         billing_usage_complete: false,
         add_reasoning_to_cost: true
       }}
    ]
  end

  defp stream_payloads do
    Enum.reject(payloads(), fn {name, _payload} -> name in [:nil_usage] end)
  end

  defp bodies(family, payload) do
    wrapped = wrap(family, payload)

    [
      {:wire, wrapped},
      {:response,
       %ReqLLM.Response{
         id: "resp_usage_path",
         model: "m",
         context: ReqLLM.Context.new([]),
         usage: response_usage(payload),
         provider_meta: %{"service_tier" => "flex", "speed" => "fast"}
       }},
      {:top_level_counts, payload_top_level(payload)},
      {:binary, "plain text"},
      {:nil_body, nil}
    ]
  end

  defp response_usage(nil), do: nil
  defp response_usage(payload), do: ReqLLM.Usage.normalize(payload)

  defp payload_top_level(nil), do: %{"choices" => []}
  defp payload_top_level(payload), do: payload

  defp wrap(:openai_chat, payload),
    do: %{"id" => "c", "choices" => [], "usage" => payload, "service_tier" => "flex"}

  defp wrap(:openai_responses, payload),
    do: %{
      "id" => "r",
      "object" => "response",
      "status" => "completed",
      "output" => [],
      "service_tier" => "default",
      "usage" => payload
    }

  defp wrap(:anthropic, payload), do: %{"type" => "message", "content" => [], "usage" => payload}
  defp wrap(:google, payload), do: %{"candidates" => [], "usageMetadata" => payload}
  defp wrap(:bedrock_converse, payload), do: %{"output" => %{}, "usage" => payload}
  defp wrap(:third_party_extracting, payload), do: %{"meter" => payload, "usage" => payload}
  defp wrap(_family, payload), do: %{"usage" => payload}

  defp report_sequences(payload) do
    normalized = ReqLLM.Usage.normalize(payload)
    first = Map.take(payload, input_keys())

    [
      {:single, [meta(%{usage: payload})]},
      {:normalized, [meta(%{usage: normalized})]},
      {:repeated, [meta(%{usage: payload}), meta(%{usage: payload})]},
      {:input_then_full, [meta(%{usage: first}), meta(%{usage: payload})]},
      {:with_content,
       [
         StreamChunk.text("Hel"),
         meta(%{usage: first}),
         StreamChunk.text("lo"),
         meta(%{usage: payload})
       ]},
      {:tier_facts,
       [
         meta(%{provider_meta: %{"service_tier" => "default", "kept" => 1}}),
         meta(%{usage: payload}),
         meta(%{provider_meta: %{service_tier: "flex"}}),
         meta(%{provider_meta: %{system_fingerprint: "fp"}})
       ]},
      {:tier_with_usage,
       [meta(%{usage: payload, provider_meta: %{"service_tier" => "flex", "speed" => "fast"}})]},
      {:string_provider_meta,
       [meta(%{"provider_meta" => %{"service_tier" => "flex"}}), meta(%{usage: payload})]}
    ]
  end

  defp input_keys do
    [
      "prompt_tokens",
      "input_tokens",
      "promptTokenCount",
      "inputTokens",
      "cache_read_input_tokens",
      "cache_creation_input_tokens",
      :input_tokens
    ]
  end

  defp meta(metadata), do: StreamChunk.meta(metadata)

  defp compare_fixture(path) do
    with {:ok, transcript} <- VCR.load(path),
         {:ok, model} <- fixture_model(transcript) do
      if Transcript.streaming?(transcript) do
        compare_stream_fixture(transcript, model)
      else
        compare_buffered_fixture(transcript, model)
      end
    else
      _error -> []
    end
  end

  defp compare_buffered_fixture(transcript, model) do
    case outcome(fn -> VCR.replay_response_body(transcript) end) do
      body when is_map(body) ->
        request = fixture_request(transcript, model)

        for model <- [model, %{model | pricing: nil, cost: nil}],
            body <- [body, fixture_response(body)] do
          request = Req.Request.put_private(request, :req_llm_model, model)
          response = %Req.Response{status: 200, body: body}

          assert_same(
            run_buffered(ReqLLM.Step.Usage, request, response),
            run_buffered(OldStepUsage, request, response),
            {transcript.model_spec, body}
          )

          :buffered
        end

      _body ->
        []
    end
  end

  defp compare_stream_fixture(transcript, model) do
    with {:ok, provider_mod} <- ReqLLM.provider(model.provider),
         {:ok, chunks} <- decoded_chunks(transcript, provider_mod, model),
         true <- Enum.any?(chunks, &usage_chunk?/1) do
      options = [
        pricing_context: nil,
        http_context: %{url: request_value(transcript, "url")},
        canonical_json: request_value(transcript, "canonical_json")
      ]

      for model <- [model, %{model | pricing: nil, cost: nil}] do
        assert_same(
          run_new_stream(model, chunks, options),
          run_old_stream(model, chunks, options),
          {transcript.model_spec, :stream}
        )

        :stream
      end
    else
      _other -> []
    end
  end

  defp decoded_chunks(transcript, provider_mod, model) do
    {:ok, server} =
      StreamServer.start_link(provider_mod: provider_mod, model: model, high_watermark: 1_000_000)

    _task = mock_http_task(server)

    result =
      outcome(fn ->
        Enum.each(transcript.events, fn
          {:status, code} -> StreamServer.http_event(server, {:status, code})
          {:headers, headers} -> StreamServer.http_event(server, {:headers, headers})
          {:data, binary} -> StreamServer.http_event(server, {:data, binary})
          _event -> :ok
        end)

        StreamServer.http_event(server, :done)
        drain(server)
      end)

    StreamServer.cancel(server)

    case result do
      chunks when is_list(chunks) -> {:ok, chunks}
      _error -> :error
    end
  end

  defp drain(server) do
    case StreamServer.next(server, 500) do
      {:ok, chunk} -> [chunk | drain(server)]
      _other -> []
    end
  end

  defp usage_chunk?(%StreamChunk{type: :meta, metadata: %{usage: usage}}) when is_map(usage),
    do: true

  defp usage_chunk?(_chunk), do: false

  defp fixture_request(transcript, model) do
    %Req.Request{
      url: URI.parse(to_string(request_value(transcript, "url") || "")),
      options: %{json: request_value(transcript, "canonical_json")},
      private: %{req_llm_model: model}
    }
  end

  defp fixture_response(body) do
    usage = body["usage"] || body["usageMetadata"]

    %ReqLLM.Response{
      id: "resp_fixture",
      model: "m",
      context: ReqLLM.Context.new([]),
      usage: if(is_map(usage), do: ReqLLM.Usage.normalize(usage)),
      provider_meta: Map.drop(body, ["usage", "usageMetadata", "choices", "content", "output"])
    }
  end

  defp request_value(%Transcript{request: request}, key),
    do: Map.get(request, key) || Map.get(request, String.to_atom(key))

  defp fixture_model(%Transcript{model_spec: spec}) do
    case outcome(fn -> ReqLLM.model(spec) end) do
      {:ok, %LLMDB.Model{} = model} -> {:ok, model}
      _error -> :error
    end
  end

  defp outcome(fun) do
    fun.()
  rescue
    error -> {:raised, error}
  catch
    :exit, reason -> {:exit, reason}
  end

  defp assert_same(new, old, label) do
    assert normalize(new) == normalize(old),
           "#{inspect(label, limit: 8)} differs\nnew: #{inspect(new, limit: :infinity)}\nold: #{inspect(old, limit: :infinity)}"
  end

  defp normalize(%_{} = struct),
    do: struct |> Map.from_struct() |> normalize() |> Map.put(:__struct__, struct.__struct__)

  defp normalize(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {normalize(key), normalize(value)} end)

  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)

  defp normalize(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> normalize() |> List.to_tuple()

  defp normalize(value), do: value
end
