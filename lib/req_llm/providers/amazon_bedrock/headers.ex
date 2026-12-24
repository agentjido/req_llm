defmodule ReqLLM.Providers.AmazonBedrock.Headers do
  @moduledoc false

  alias ReqLLM.Providers.AmazonBedrock

  @dialyzer :no_match

  @spec route_headers(:mantle | :runtime, String.t() | :converse | nil, keyword()) ::
          [{String.t(), String.t()}]
  def route_headers(:mantle, model_family, opts), do: compatible_headers(model_family, opts)

  def route_headers(:runtime, model_family, opts) do
    if AmazonBedrock.compatible_api?(opts),
      do: compatible_headers(model_family, opts) ++ guardrail_headers(opts),
      else: native_headers(model_family, opts)
  end

  defp compatible_headers("anthropic", opts) do
    project_header("anthropic-workspace-id", opts) ++
      AmazonBedrock.Anthropic.mantle_headers(opts)
  end

  defp compatible_headers(_openai, opts), do: project_header("openai-project", opts)

  defp native_headers(:converse, _opts), do: []
  defp native_headers(_model_family, opts), do: guardrail_headers(opts)

  defp guardrail_headers(opts) do
    case AmazonBedrock.provider_option(opts, :guardrail_identifier) do
      nil ->
        []

      identifier ->
        version =
          AmazonBedrock.provider_option(opts, :guardrail_version) ||
            raise ArgumentError, "guardrail_version is required when guardrail_identifier is set"

        [
          {"x-amzn-bedrock-guardrailidentifier", identifier},
          {"x-amzn-bedrock-guardrailversion", version}
        ] ++ trace_header(AmazonBedrock.provider_option(opts, :guardrail_trace))
    end
  end

  defp trace_header(nil), do: []
  defp trace_header(trace), do: [{"x-amzn-bedrock-trace", String.upcase(trace)}]

  defp project_header(name, opts) do
    case AmazonBedrock.provider_option(opts, :project) do
      nil -> []
      project -> [{name, project}]
    end
  end
end
