defmodule ReqLLM.Response.GeneratedMediaStreamTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Response, StreamResponse}

  defmodule MediaPlug do
    @behaviour Plug
    @impl true
    def init(owner), do: owner

    @impl true
    def call(conn, owner) do
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(owner, {:wire, Jason.decode!(raw)})

      events =
        if String.ends_with?(conn.request_path, "/responses") do
          item = %{
            "type" => "image_generation_call",
            "status" => "completed",
            "result" => "AQI=",
            "id" => "ig",
            "output_format" => "png"
          }

          [
            %{"type" => "response.output_item.done", "output_index" => 0, "item" => item},
            %{
              "type" => "response.completed",
              "response" => %{"id" => "r", "status" => "completed", "output" => [item]}
            }
          ]
        else
          media = %{"inlineData" => %{"mimeType" => "image/png", "data" => "AQI="}}
          [%{"candidates" => [%{"content" => %{"parts" => [media]}, "finishReason" => "STOP"}]}]
        end

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(200, ReqLLM.Test.GeneratedMediaHelpers.sse(events))
    end
  end

  test "public stream_text can materialize media-only SSE without a public media chunk" do
    server =
      start_supervised!(
        {Bandit, plug: {MediaPlug, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    on_exit(fn -> Finch.stop_pool(ReqLLM.Finch, "http://127.0.0.1:#{port}") end)

    for {model, extra} <- [
          {"openai:gpt-5-nano", [tools: [%{"type" => "image_generation"}]]},
          {"xai:grok-4.3",
           [provider_options: [xai_api: :responses, xai_tools: [%{type: "image_generation"}]]]},
          {"google:gemini-2.5-flash-image",
           [provider_options: [google_api: :generate_content, response_modalities: ["IMAGE"]]]}
        ] do
      opts =
        [
          base_url: "http://127.0.0.1:#{port}/v1",
          api_key: "synthetic",
          capture_generated_media: true,
          max_retries: 0
        ] ++ extra

      assert {:ok, view} = ReqLLM.stream_text(model, "Draw.", opts)
      assert {:ok, response} = StreamResponse.to_response(view)
      assert_receive {:wire, body}
      refute Map.has_key?(body, "capture_generated_media")

      if String.starts_with?(model, "google:") do
        assert get_in(body, ["generationConfig", "responseModalities"]) == ["IMAGE"]
      end

      assert [%{data: <<1, 2>>, media_type: "image/png"}] = Response.generated_media(response)
      assert [] == Response.images(response)
      assert [] == Response.files(response)
    end
  end
end
