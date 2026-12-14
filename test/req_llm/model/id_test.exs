defmodule ReqLLM.Model.IdTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Model.Id

  describe "normalize/2" do
    test "returns model struct ids when available" do
      assert Id.normalize(%LLMDB.Model{provider: :openai, id: "gpt-4o"}, "fallback") ==
               "gpt-4o"
    end

    test "returns string ids unchanged" do
      assert Id.normalize("openai:gpt-4o", "fallback") == "openai:gpt-4o"
    end

    test "falls back for unsupported values" do
      assert Id.normalize(nil, "fallback") == "fallback"
      assert Id.normalize(%{}, "fallback") == "fallback"
    end
  end
end
