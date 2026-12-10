defmodule ReqLLM.Test.ReductionParity do
  @moduledoc """
  Buffered-versus-streamed parity harness for the reduction migration
  (roadmap V2-08 and V2-09A to V2-09D).

  Given one protocol family's wire data for the same logical response in
  streamed and buffered form, `run/4` sends each form from a loopback peer
  through the real public functions (`ReqLLM.stream_text/3` with
  `ReqLLM.StreamResponse.to_response/1`, and `ReqLLM.generate_text/3`) and
  returns both `ReqLLM.Response` values, their field views, and the
  field-by-field differences. `run/2` takes the wire data of a
  `ReqLLM.Test.StreamContractFixtures` scenario.

  A V2-09 step asserts that `differences` equals the pinned map minus the
  entries it removes. The view is the parity view of
  `test/contracts/stream_contract_test.exs` plus the sorted usage key set.
  """

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.Response
  alias ReqLLM.StreamResponse
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures
  alias ReqLLM.ToolCall

  @canonical_usage_keys [
    :input_tokens,
    :output_tokens,
    :total_tokens,
    :reasoning_tokens,
    :cached_tokens,
    :cache_creation_tokens
  ]

  @type result :: %{
          streamed: Response.t(),
          buffered: Response.t(),
          streamed_view: map(),
          buffered_view: map(),
          differences: %{optional(atom()) => {term(), term()}}
        }

  @doc "Runs the harness on a contract fixture scenario."
  @spec run(atom(), atom()) :: result()
  def run(family, scenario) do
    run(
      family,
      Fixtures.stream_events(family, scenario),
      Fixtures.buffered_body(family, scenario),
      Fixtures.scenario_options(scenario)
    )
  end

  @doc """
  Runs the harness on streamed provider events and a buffered body for the
  same logical response. `opts` are extra generation options.
  """
  @spec run(atom(), [term()], map(), keyword()) :: result()
  def run(family, stream_events, buffered_body, opts \\ []) do
    {:ok, streamed} = family |> start_stream(stream_events, opts) |> StreamResponse.to_response()
    buffered = buffered_response(family, buffered_body, opts)
    compare(streamed, buffered)
  end

  @doc "Compares two responses field by field."
  @spec compare(Response.t(), Response.t()) :: result()
  def compare(%Response{} = streamed, %Response{} = buffered) do
    streamed_view = view(streamed)
    buffered_view = view(buffered)

    %{
      streamed: streamed,
      buffered: buffered,
      streamed_view: streamed_view,
      buffered_view: buffered_view,
      differences: differences(streamed_view, buffered_view)
    }
  end

  @doc """
  Reduces a streamed scenario into a `ReqLLM.Provider.Reduction` value from
  the same chunks and metadata that `StreamResponse.to_response/1` reads, and
  projects it through the builder `ResponseBuilder.for_model/1` selects.
  """
  @spec reduce_stream(atom(), [term()], keyword()) :: {Reduction.t(), {:ok, Response.t()}}
  def reduce_stream(family, stream_events, opts \\ []) do
    stream_response = start_stream(family, stream_events, opts)
    chunks = Enum.to_list(stream_response.stream)
    metadata = StreamResponse.MetadataHandle.await(stream_response.metadata_handle)
    :ok = StreamResponse.close(stream_response)

    reduction =
      [source: :stream, model: stream_response.model, context: stream_response.context]
      |> Reduction.new()
      |> Reduction.reduce(chunks)
      |> Reduction.finish(metadata)

    {reduction,
     Reduction.builder_response(reduction, ResponseBuilder.for_model(stream_response.model))}
  end

  @doc "The parity view of a response."
  @spec view(Response.t()) :: map()
  def view(%Response{} = response) do
    %{
      id: id_shape(response.id),
      model: response.model,
      object: response.object,
      error: response.error,
      stream?: response.stream?,
      finish_reason: response.finish_reason,
      provider_meta: response.provider_meta,
      role: response.message.role,
      content: normalize(response.message.content),
      tool_calls:
        Enum.map(
          Response.tool_calls(response),
          &{id_shape(&1.id), &1.type, &1.function.name, ToolCall.args_map(&1)}
        ),
      reasoning_details: normalize(response.message.reasoning_details),
      message_metadata: normalize(response.message.metadata),
      usage: Map.take(response.usage || %{}, @canonical_usage_keys),
      usage_keys: (response.usage || %{}) |> Map.keys() |> Enum.sort(),
      context_roles: Enum.map(response.context.messages, & &1.role),
      context_last: normalize(List.last(response.context.messages).content)
    }
  end

  @doc "The view fields that differ, as `{streamed, buffered}` pairs."
  @spec differences(map(), map()) :: %{optional(atom()) => {term(), term()}}
  def differences(streamed_view, buffered_view) do
    for key <- Map.keys(streamed_view),
        streamed_view[key] != buffered_view[key],
        into: %{},
        do: {key, {streamed_view[key], buffered_view[key]}}
  end

  defp start_stream(family, events, opts) do
    peer =
      Fixtures.serve(
        {:stream, Fixtures.stream_content_type(family), Fixtures.encode_stream(family, events)}
      )

    {:ok, response} =
      ReqLLM.stream_text(
        Fixtures.model(family),
        "Say hello",
        Fixtures.request_options(family, peer.url) ++ opts
      )

    response
  end

  defp buffered_response(family, body, opts) do
    peer = Fixtures.serve({:json, body})

    {:ok, response} =
      ReqLLM.generate_text(
        Fixtures.model(family),
        "Say hello",
        Fixtures.request_options(family, peer.url) ++ opts
      )

    response
  end

  defp normalize(%ContentPart{type: type, text: text}), do: {type, text}
  defp normalize(%_{} = struct), do: struct |> Map.from_struct() |> normalize()
  defp normalize(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, normalize(v)} end)
  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)
  defp normalize(value), do: value

  defp id_shape(id) when is_binary(id) do
    cond do
      id =~ ~r/^resp_[0-9a-f]{16}$/ -> {:generated, "resp_"}
      id =~ ~r/^google-\d+$/ -> {:generated, "google-"}
      id =~ ~r/^call_\d+$/ -> {:generated, "call_"}
      id =~ ~r/^tool_call_\d+$/ -> {:generated, "tool_call_"}
      true -> id
    end
  end

  defp id_shape(id), do: id
end
