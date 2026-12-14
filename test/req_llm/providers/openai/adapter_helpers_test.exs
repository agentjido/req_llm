defmodule ReqLLM.Providers.OpenAI.AdapterHelpersTest do
  use ExUnit.Case, async: true
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  test "message updates preserve wire key style and leave other fields alone" do
    for key <- [:messages, "messages"] do
      body = %{key => [%{metadata: :internal, content: "text"}], model: "sample"}
      expected = %{key => [%{content: "text"}], model: "sample"}
      assert AdapterHelpers.map_messages(body, &Map.delete(&1, :metadata)) == expected
    end

    for body <- [%{}, %{messages: nil}, %{"messages" => "opaque"}] do
      assert AdapterHelpers.map_messages(body, fn _ -> flunk("expected no messages") end) == body
    end
  end

  test "response formats convert both schema DSL key styles and retain the envelope" do
    fields = [value: [type: :string]]
    json = ReqLLM.Schema.to_json(fields)
    strict = AdapterHelpers.enforce_strict_recursive(json)

    for {input, expected} <- [{fields, json}, {json, json}] do
      for flag <- [false, true] do
        spec = %{"name" => "out", "strict" => flag, "schema" => input}
        fmt = %{"type" => "json_schema", "json_schema" => spec}

        body =
          AdapterHelpers.add_response_format(%{"response_format" => :old}, response_format: fmt)

        wanted = if flag, do: strict, else: expected
        assert body == %{response_format: put_in(fmt, ["json_schema", "schema"], wanted)}

        atom_fmt = %{
          type: "json_schema",
          json_schema: %{name: "out", strict: flag, schema: input}
        }

        converted = AdapterHelpers.add_response_format(%{}, response_format: atom_fmt)

        assert converted.response_format.json_schema.schema ==
                 if(is_list(input), do: wanted, else: input)
      end
    end
  end

  test "model profiles apply fixed effort and preserve explicit audio formats" do
    pro = %LLMDB.Model{provider: :openai, id: "gpt-5-pro"}

    for effort <- [:high, :low, :default] do
      {opts, warnings} = OpenAI.translate_options(:chat, pro, reasoning_effort: effort)
      assert opts[:reasoning_effort] == "high"
      if effort == :low, do: assert(Enum.any?(warnings, &String.contains?(&1, "high")))
    end

    {audio, _} =
      OpenAI.translate_options(:chat, %{pro | id: "gpt-audio"}, audio: %{format: "wav"})

    assert audio[:audio] == %{format: "wav"}
    assert audio[:modalities] == ["text", "audio"]
  end
end
