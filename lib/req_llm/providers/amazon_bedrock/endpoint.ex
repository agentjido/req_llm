defmodule ReqLLM.Providers.AmazonBedrock.Endpoint do
  @moduledoc false

  @dialyzer :no_match

  @doc false

  def inference_profile_arn(opts) do
    get_in(opts, [:provider_options, :inference_profile_arn])
  end

  # An ARN is the only Bedrock id containing "/"; it is encoded so it stays one
  # path segment, as the AWS SDKs do. Other ids are sent raw, matching recorded fixtures.
  @doc false
  def path_model_id(model_id, opts) do
    case inference_profile_arn(opts) || model_id do
      "arn:" <> _ = arn -> URI.encode(arn, &URI.char_unreserved?/1)
      other -> other
    end
  end

  @doc false

  def provider_option(opts, key), do: get_in(opts, [:provider_options, key]) || opts[key]

  @doc false

  def endpoint(opts), do: provider_option(opts, :endpoint) || :runtime

  @doc false

  def base_url(model, opts, endpoint, region) do
    url = opts[:base_url] || model.base_url || "https://#{host(endpoint, region)}"
    String.trim_trailing(url, "/")
  end

  defp host(:mantle, region), do: "bedrock-mantle.#{region}.api.aws"
  defp host(:runtime, region), do: "bedrock-runtime.#{region}.amazonaws.com"

  @doc false

  def service(:mantle), do: "bedrock-mantle"
  def service(:runtime), do: "bedrock"

  @doc false
  def compatible_api?(opts) do
    endpoint(opts) == :mantle or provider_option(opts, :runtime_api) == :compatible
  end

  @doc false

  def stream_accept(opts) do
    if compatible_api?(opts),
      do: "text/event-stream",
      else: "application/vnd.amazon.eventstream"
  end

  # Each model card states its bedrock-mantle base path:
  # https://docs.aws.amazon.com/bedrock/latest/userguide/model-cards.html
  @doc false
  def mantle_base_path(model_id, opts) do
    provider_option(opts, :mantle_base_path) ||
      if mantle_openai_v1_model?(model_id), do: "/openai/v1", else: "/v1"
  end

  defp mantle_openai_v1_model?("openai.gpt-oss" <> _rest), do: false
  defp mantle_openai_v1_model?("openai." <> _rest), do: true
  defp mantle_openai_v1_model?("google.gemma-4" <> _rest), do: true
  defp mantle_openai_v1_model?("xai." <> _rest), do: true
  defp mantle_openai_v1_model?(_model_id), do: false
end
