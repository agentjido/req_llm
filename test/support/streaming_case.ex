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

  using do
    quote do
      use ExUnit.Case, async: false

      import ReqLLM.StreamingCase
    end
  end

  setup do
    ReqLLM.TestSupport.ApplicationConfig.restore_on_exit([:finch])
    ReqLLM.Test.Env.isolate!(["REQ_LLM_FIXTURES_MODE", "OPENAI_API_KEY"])
    System.put_env("REQ_LLM_FIXTURES_MODE", "replay")
    System.put_env("OPENAI_API_KEY", "test-streaming-key")

    listener =
      start_supervised!(
        {Bandit, plug: __MODULE__, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)
    {:ok, origin: "http://127.0.0.1:#{port}"}
  end

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    {:ok, _body, conn} = Plug.Conn.read_body(conn)

    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream")
    |> Plug.Conn.send_resp(200, "data: [DONE]\n\n")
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
