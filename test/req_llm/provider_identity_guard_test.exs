defmodule ReqLLM.ProviderIdentityGuardTest do
  use ExUnit.Case, async: true

  @cleaned_files [
    "lib/req_llm/auth.ex",
    "lib/req_llm/images.ex",
    "lib/req_llm/ocr.ex",
    "lib/req_llm/provider/declarations.ex",
    "lib/req_llm/provider/options.ex",
    "lib/req_llm/provider/reasoning.ex",
    "lib/req_llm/provider/response_builder.ex",
    "lib/req_llm/rerank.ex",
    "lib/req_llm/runtime.ex",
    "lib/req_llm/usage/pipeline.ex",
    "lib/req_llm/stream_server.ex",
    "lib/req_llm/availability.ex",
    "lib/req_llm/doctor.ex",
    "lib/req_llm/model/capabilities.ex",
    "lib/req_llm/operation/descriptor.ex",
    "lib/req_llm/request_plan.ex",
    "lib/req_llm/video.ex"
  ]

  @allowlist [
    {"lib/req_llm/ocr.ex", ~s(model = ReqLLM.model!(%{provider: :google_vertex),
     "documentation example (C)"},
    {"lib/req_llm/ocr.ex", ~s(Model specification (e.g., `%{provider: :google_vertex),
     "documentation example (C)"},
    {"lib/req_llm/provider/options.ex",
     ~s(provider_options: [openai: [reasoning_summary: "auto"]]), "moduledoc example (C)"},
    {"lib/req_llm/provider/options.ex", "providers therefore use names such as `:azure`",
     "moduledoc text (C)"},
    {"lib/req_llm/provider/options.ex", "`:openrouter`, rather than an upstream wire protocol",
     "moduledoc text (C)"},
    {"lib/req_llm/provider/options.ex", "`:google`.", "moduledoc text (C)"},
    {"lib/req_llm/provider/options.ex",
     "iex> ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI",
     "doctest example (C)"},
    {"lib/req_llm/provider/response_builder.ex",
     "      ReqLLM.Providers.Anthropic.ResponseBuilder", "doc example result (C)"},
    {"lib/req_llm/provider/response_builder.ex",
     "    do: ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder",
     "wire-protocol fallback for models of providers without a declaration (B)"},
    {"lib/req_llm/stream_server.ex", "provider_mod: ReqLLM.Providers.OpenAI,",
     "documentation example (C)"},
    {"lib/req_llm/stream_server.ex", ~s(model: %LLMDB.Model{provider: :openai, name: "gpt-4o"}),
     "documentation example (C)"}
  ]

  describe "provider identity guard" do
    test "cleaned core files name no first-party provider outside the allowlist" do
      pattern = provider_identity_pattern()

      found =
        for file <- @cleaned_files,
            {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            Regex.match?(pattern, line),
            not allowed?(file, line),
            do: "#{file}:#{number}: #{String.trim(line)}"

      assert found == []
    end

    test "the guard detects each form it forbids" do
      pattern = provider_identity_pattern()

      for line <- [
            "when provider in [:openai, :anthropic] do",
            "%LLMDB.Model{provider: :google} = model",
            "openai: \"OpenAI\",",
            "ReqLLM.Providers.Minimax.video_api_mod(model)"
          ] do
        assert Regex.match?(pattern, line), line
      end

      for line <- [
            "%StreamChunk{type: :meta, metadata: meta}",
            "meta: normalize_meta(fetch_value(body, :meta))"
          ] do
        refute Regex.match?(pattern, line), line
      end
    end
  end

  defp provider_identity_pattern do
    {:ok, modules} = :application.get_key(:req_llm, :modules)

    ids =
      for module <- modules,
          String.starts_with?(Atom.to_string(module), "Elixir.ReqLLM.Providers."),
          Code.ensure_loaded?(module),
          function_exported?(module, :provider_id, 0),
          id <- [module.provider_id()],
          is_atom(id),
          id != :meta,
          uniq: true,
          do: Regex.escape(Atom.to_string(id))

    alternation = ids |> Enum.sort_by(&(-String.length(&1))) |> Enum.join("|")

    Regex.compile!(
      "(?<![\\w.:]):(#{alternation})(?![\\w?!])|(?<![\\w.:])(#{alternation}):\\s|ReqLLM\\.Providers\\.[A-Z]"
    )
  end

  defp allowed?(file, line) do
    Enum.any?(@allowlist, fn {allowed_file, fragment, _reason} ->
      allowed_file == file and String.contains?(line, fragment)
    end)
  end
end
