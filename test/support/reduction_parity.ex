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

  Both suites compare the observed fields, including sorted usage keys,
  with the independent values in `ReqLLM.Test.StreamExpectations`.
  """

  alias ReqLLM.Message.ContentPart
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
    streamed = streamed_response(family, stream_events, opts)
    buffered = Fixtures.buffered_response(family, buffered_body, opts)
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

  @doc "Materializes a new stream through the public API."
  def streamed_response(family, events, opts) do
    {response, _peer} = Fixtures.serve_stream(family, events, opts)
    {:ok, streamed} = StreamResponse.to_response(response)
    streamed
  end

  @doc "Returns decoded chunks and metadata before the provider reduction."
  def decode_stream(family, events, opts) do
    {response, _peer} = Fixtures.serve_stream(family, events, opts)

    try do
      chunks = Enum.to_list(response.stream)
      metadata = StreamResponse.MetadataHandle.await(response.metadata_handle)
      {chunks, metadata, response.model, response.context}
    after
      :ok = StreamResponse.close(response)
    end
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
