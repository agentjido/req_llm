defmodule ReqLLM.Provider.AdapterLoadingTest do
  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Adapter

  @moduletag contract: :provider_extension

  @tag :tmp_dir
  test "optional detection does not load a provider while direct entry points still autoload", %{
    tmp_dir: tmp_dir
  } do
    provider = Module.concat(__MODULE__, ColdProvider)
    install_unloaded_provider(provider, tmp_dir)
    model = %LLMDB.Model{provider: :external_adapter, id: "cold-model"}
    {:ok, context} = ReqLLM.Context.normalize("Hello")
    request = ReqLLM.HTTP.Request.new(private: %{opaque: make_ref()})
    stream_request = ReqLLM.HTTP.Request.new(method: :post, url: "https://adapter.example/cold")
    parser = &ReqLLM.Streaming.SSE.accumulate_and_parse/2
    chunks = [ReqLLM.StreamChunk.text("Hello")]
    websocket = %{url: "wss://adapter.example/cold", headers: []}

    opts = [
      prepared_result: {:ok, request},
      stream_result: {:ok, stream_request},
      parser: parser,
      chunks: chunks,
      websocket: websocket
    ]

    assert :code.is_loaded(provider) == false
    refute function_exported?(provider, :stream_transport, 2)
    refute function_exported?(provider, :stream_protocol_parser, 2)
    refute function_exported?(provider, :attach_in_process_stream, 3)
    refute function_exported?(provider, :attach_websocket_stream, 3)

    assert Adapter.stream_transport(provider, model, opts) == :http
    assert Adapter.stream_protocol_parser(provider, model, opts) == nil

    assert Adapter.attach_in_process_stream(provider, model, context, opts) ==
             {:error, {:missing_callback, :attach_in_process_stream, 3}}

    assert Adapter.attach_websocket_stream(provider, model, context, opts) == false
    assert :code.is_loaded(provider) == false

    assert provider.prepare_request(:ocr, model, "document", opts) === {:ok, request}
    unload(provider)
    assert Adapter.prepare_request(provider, :ocr, model, "document", opts) === {:ok, request}

    stream_opts = Keyword.put(opts, :stream, true)
    assert provider.prepare_request(:chat, model, context, stream_opts) === {:ok, stream_request}
    unload(provider)

    assert Adapter.prepare_request(provider, :chat, model, context, stream_opts) ===
             {:ok, stream_request}

    assert Adapter.stream_transport(provider, model, opts) ===
             provider.stream_transport(model, opts)

    assert Adapter.stream_transport(provider, model, opts) == :websocket
    assert Adapter.stream_protocol_parser(provider, model, opts) === parser

    assert Adapter.stream_protocol_parser(provider, model, opts) ===
             provider.stream_protocol_parser(model, opts)

    assert Adapter.attach_in_process_stream(provider, model, context, opts) === {:ok, chunks}

    assert Adapter.attach_in_process_stream(provider, model, context, opts) ===
             provider.attach_in_process_stream(model, context, opts)

    assert Adapter.attach_websocket_stream(provider, model, context, opts) === {:ok, websocket}

    assert Adapter.attach_websocket_stream(provider, model, context, opts) ===
             provider.attach_websocket_stream(model, context, opts)
  end

  defp install_unloaded_provider(provider, tmp_dir) do
    [{^provider, beam}] =
      Code.compile_quoted(
        quote do
          defmodule unquote(provider) do
            @behaviour ReqLLM.Provider

            def prepare_request(_operation, _model, _input, opts) do
              if Keyword.get(opts, :stream, false) do
                opts[:stream_result]
              else
                opts[:prepared_result]
              end
            end

            def decode_response(_request, response), do: {:ok, response}
            def stream_transport(_model, _opts), do: :websocket
            def stream_protocol_parser(_model, opts), do: opts[:parser]
            def attach_in_process_stream(_model, _context, opts), do: {:ok, opts[:chunks]}
            def attach_websocket_stream(_model, _context, opts), do: {:ok, opts[:websocket]}
          end
        end
      )

    File.write!(Path.join(tmp_dir, "#{provider}.beam"), beam)
    Code.prepend_path(tmp_dir)
    unload(provider)

    on_exit(fn ->
      unload(provider)
      Code.delete_path(tmp_dir)
    end)
  end

  defp unload(provider) do
    :code.purge(provider)
    :code.delete(provider)
  end
end
