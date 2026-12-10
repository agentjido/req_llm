defmodule ReqLLM.ImagesPlanningTest do
  use ExUnit.Case, async: true

  @moduletag contract: :public_api

  alias ReqLLM.{Images, Response}

  setup do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "created" => 1_234,
        "data" => [%{"b64_json" => Base.encode64("image-bytes")}]
      })
    end)

    :ok
  end

  test "generate_image returns a response through the planning input" do
    assert {:ok, %Response{} = response} =
             Images.generate_image(
               %{provider: :openai, id: "gpt-image-1.5"},
               "A blue square",
               api_key: "test-key",
               req_http_options: [plug: {Req.Test, __MODULE__}]
             )

    assert Response.image_data(response) == "image-bytes"
  end

  test "generate_image and stream_image return the same error for an unknown model" do
    assert {:error, error} = Images.generate_image("unsupported:model", "A blue square")
    assert {:error, ^error} = Images.stream_image("unsupported:model", "A blue square")
  end
end
