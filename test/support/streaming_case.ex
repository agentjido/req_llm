defmodule ReqLLM.StreamingCase do
  @moduledoc """
  Test case template for streaming tests that need to configure Finch pools.

  Automatically saves and restores Finch configuration between tests.

  ## Example

      defmodule MyStreamingTest do
        use ReqLLM.StreamingCase

        test "something with HTTP/2" do
          configure_http2_pools!()
          # test code
        end
      end
  """

  use ExUnit.CaseTemplate

  defmodule LocalStream do
    @moduledoc "Serves local stream events and can wait for the test process before sending them."

    @behaviour Plug

    @impl true
    def init(owner), do: owner

    @impl true
    def call(conn, owner) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn)

      if owner do
        send(owner, {:stream_request, self()})

        receive do
          :reply -> :ok
        after
          5_000 -> raise "Timed out waiting for the test to release the response"
        end
      end

      data =
        if String.ends_with?(conn.request_path, "/responses") do
          ~s({"type":"response.output_text.delta","delta":"hello"})
        else
          ~s({"id":"chatcmpl-1","choices":[{"delta":{"content":"hello"}}]})
        end

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, "data: #{data}\n\ndata: [DONE]\n\n")
    end
  end

  @doc "Returns a Finch callback that sends the request to a supervised loopback endpoint."
  def local_stream_redirect(owner \\ nil) do
    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {LocalStream, owner}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    ExUnit.Callbacks.on_exit(fn -> Finch.stop_pool(ReqLLM.Finch, "http://127.0.0.1:#{port}") end)
    fn request -> %{request | scheme: :http, host: "127.0.0.1", port: port} end
  end

  using do
    quote do
      use ExUnit.Case, async: false

      import ReqLLM.StreamingCase
    end
  end

  setup do
    original_finch = Application.fetch_env(:req_llm, :finch)
    original_mode = System.get_env("REQ_LLM_FIXTURES_MODE")
    original_api_key = System.get_env("OPENAI_API_KEY")

    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")
    System.put_env("OPENAI_API_KEY", "test-streaming-key")

    on_exit(fn ->
      case original_finch do
        {:ok, config} -> Application.put_env(:req_llm, :finch, config)
        :error -> Application.delete_env(:req_llm, :finch)
      end

      case original_mode do
        nil -> System.delete_env("REQ_LLM_FIXTURES_MODE")
        _ -> System.put_env("REQ_LLM_FIXTURES_MODE", original_mode)
      end

      case original_api_key do
        nil -> System.delete_env("OPENAI_API_KEY")
        _ -> System.put_env("OPENAI_API_KEY", original_api_key)
      end
    end)

    :ok
  end

  @doc """
  Configure Finch pools with a custom protocol list or pool map.
  """
  def configure_pools!(protocols) when is_list(protocols) do
    configure_pools!(%{
      default: [protocols: protocols, size: 1, count: 8]
    })
  end

  def configure_pools!(pools) when is_map(pools) do
    Application.put_env(:req_llm, :finch,
      name: ReqLLM.Finch,
      pools: pools
    )
  end

  @doc """
  Configure Finch pools to use HTTP/2 with HTTP/1 fallback.
  """
  def configure_http2_pools! do
    configure_pools!([:http2, :http1])
  end

  @doc """
  Configure Finch pools to use HTTP/2 only.
  """
  def configure_http2_only_pools! do
    configure_pools!([:http2])
  end

  @doc """
  Configure Finch pools to use HTTP/1 only (default).
  """
  def configure_http1_pools! do
    configure_pools!([:http1])
  end
end
