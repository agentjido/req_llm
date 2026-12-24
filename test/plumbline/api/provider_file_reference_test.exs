defmodule Plumbline.Api.ProviderFileReferenceTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.ProviderFileReference do
    @spec fetch(ReqLLM.Message.ContentPart.t() | map()) :: :error | {:ok, t()}
    @spec metadata_path() :: [String.t()]
    @spec owned?(ReqLLM.Message.ContentPart.t() | map()) :: boolean()
    @spec redacted(ReqLLM.Message.ContentPart.t() | map()) :: :error | {:ok, t()}
    @type t() :: %{required(String.t()) => term()}
  end
end
