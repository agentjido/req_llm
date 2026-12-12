defmodule ReqLLM.StreamResponse.Materialization do
  @moduledoc false

  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.StreamResponse.MetadataHandle

  @doc "Keep the selected builder and validation policy private to the stream."
  def start_link(fetch_fun, builder) do
    GenServer.start_link(MetadataHandle, {fetch_fun, builder})
  end

  def configure(handle, contract, config) do
    GenServer.call(handle, {:output_config, {contract, config}})
  end

  def collect(response, stream) do
    {builder, config} = GenServer.call(response.metadata_handle, :materialization)
    builder = builder || ResponseBuilder.for_model(response.model)
    opts = [context: response.context, model: response.model]

    output =
      if builder == DefaultBuilder,
        do: DefaultBuilder.reduce_stream(stream, opts),
        else: Enum.to_list(stream)

    case MetadataHandle.await(response.metadata_handle) do
      %{error: reason} ->
        {:error, reason}

      metadata ->
        result =
          case output do
            %Reduction{} ->
              output |> Reduction.finish(metadata) |> DefaultBuilder.to_response(opts)

            chunks ->
              builder.build_response(chunks, metadata, opts)
          end

        ReqLLM.Output.Validation.finalize_stream_response(result, config)
    end
  end
end
