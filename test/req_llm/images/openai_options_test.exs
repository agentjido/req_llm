defmodule ReqLLM.Images.OpenAIOptionsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Images
  alias ReqLLM.Images.OpenAIOptions

  test "a new option needs an explicit classification before it can be used" do
    schema = Images.schema()
    assert :ok = OpenAIOptions.validate!(schema)

    extended = Keyword.put(schema.schema, :transport_secret, type: :string)

    assert_raise CompileError, ~r/unclassified: \[:transport_secret\]/, fn ->
      OpenAIOptions.validate!(%{schema | schema: extended})
    end
  end

  test "removing either a wire or a transport option invalidates the classification" do
    schema = Images.schema()

    for key <- [:source_image, :req_http_options] do
      reduced = Keyword.delete(schema.schema, key)

      error =
        assert_raise CompileError, fn ->
          OpenAIOptions.validate!(%{schema | schema: reduced})
        end

      assert error.description =~ "unknown: #{inspect([key])}"
    end
  end
end
