defmodule Plumbline.Api.MessageTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Message do
    @spec schema() :: Zoi.schema()
    @spec valid?(t()) :: boolean()
    @struct content: :optional,
            metadata: :optional,
            name: :optional,
            reasoning_details: :optional,
            role: :required,
            tool_call_id: :optional,
            tool_calls: :optional
    @type t() :: %ReqLLM.Message{
            content: [any()],
            metadata: map(),
            name: binary() | nil | nil,
            reasoning_details: [any()] | nil | nil,
            role: :assistant | :system | :tool | :user,
            tool_call_id: binary() | nil | nil,
            tool_calls: [any()] | nil | nil
          }
  end

  public_api ReqLLM.Message.ContentPart do
    @function file: 2
    @function file: 3
    @function image: 1
    @function owned_file_id: 2
    @function provider_block: 2
    @spec file(binary(), String.t(), String.t(), map()) :: t()
    @spec file_id(String.t()) :: t()
    @spec file_id(String.t(), String.t() | map()) :: t()
    @spec file_id(String.t(), String.t(), map()) :: t()
    @spec image(binary(), String.t()) :: t()
    @spec image(binary(), String.t(), map()) :: t()
    @spec image_url(String.t()) :: t()
    @spec image_url(String.t(), map()) :: t()
    @spec inspect_provider_file(map() | t()) :: :error | {:ok, ReqLLM.ProviderFileReference.t()}
    @spec owned_file?(map() | t()) :: boolean()
    @spec owned_file_id(String.t(), String.t() | atom(), keyword()) :: t()
    @spec provider_block(atom(), map(), map()) :: t()
    @spec provider_file_reference(map() | t()) :: :error | {:ok, ReqLLM.ProviderFileReference.t()}
    @spec schema() :: Zoi.schema()
    @spec text(String.t()) :: t()
    @spec text(String.t(), map()) :: t()
    @spec thinking(String.t()) :: t()
    @spec thinking(String.t(), map()) :: t()
    @spec valid?(t()) :: boolean()
    @spec video_url(String.t()) :: t()
    @spec video_url(String.t(), map()) :: t()
    @struct data: :optional,
            file_id: :optional,
            filename: :optional,
            media_type: :optional,
            metadata: :optional,
            text: :optional,
            type: :required,
            url: :optional
    @type t() :: %ReqLLM.Message.ContentPart{
            data: any() | nil | nil,
            file_id: binary() | nil | nil,
            filename: binary() | nil | nil,
            media_type: binary() | nil | nil,
            metadata: map(),
            text: binary() | nil | nil,
            type: :file | :image | :image_url | :provider_block | :text | :thinking | :video_url,
            url: binary() | nil | nil
          }
  end

  public_api ReqLLM.Message.ReasoningDetails do
    @spec from_openai_compatible(map(), atom() | nil, non_neg_integer()) :: t()
    @spec from_openai_compatible(map(), atom() | nil, non_neg_integer(), String.t()) :: t()
    @spec schema() :: Zoi.schema()
    @spec to_openai_compatible(t()) :: map()
    @struct encrypted?: :optional,
            format: :optional,
            index: :optional,
            provider: :optional,
            provider_data: :optional,
            signature: :optional,
            text: :optional
    @type t() :: %ReqLLM.Message.ReasoningDetails{
            encrypted?: boolean(),
            format: binary() | nil | nil,
            index: integer(),
            provider: atom() | nil | nil,
            provider_data: map(),
            signature: binary() | nil | nil,
            text: binary() | nil | nil
          }
  end
end
