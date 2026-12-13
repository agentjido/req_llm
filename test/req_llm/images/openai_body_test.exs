defmodule ReqLLM.Images.OpenAIBodyTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.{Request, Response}
  alias ReqLLM.Images.OpenAICompatible, as: Images

  test "stream generation uses the supplied context and preserves response format options" do
    context =
      Context.new([
        Context.user("first"),
        Context.assistant("reply"),
        %{Context.user("last") | content: "last"}
      ])

    assert {:ok, ^context, "last"} = Images.image_context("ignored", context: context)
    assert Images.image_edit?(%{source_image: "data"})
    refute Images.image_edit?(%{})

    for {format, wire} <- [{:webp, "webp"}, {"jpeg", "jpeg"}, {:invalid, nil}] do
      body =
        Images.stream_generation_body(
          [output_format: format, size: :unknown],
          "last",
          "gpt-image-1"
        )

      assert body["output_format"] == wire
      refute Map.has_key?(body, "size")
      assert body["stream"]
      assert body["prompt"] == "last"
    end

    headers =
      Images.stream_request_headers([{"authorization", "test"}],
        http_options: [headers: [{"x-test", "demo"}]]
      )

    assert {"accept", "text/event-stream"} in headers
    assert {"x-test", "demo"} in headers
  end

  test "image errors retain the status and provider body" do
    resp = Response.new(status: 429, headers: [{"retry-after", "2"}], body: "busy")

    assert {:error, %{status: 429, response_body: "busy"}} =
             Images.decode_response(Request.new(), resp)
  end
end
