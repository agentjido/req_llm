defmodule Plumbline.Api.KinoTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Kino do
    @spec result(form()) ::
            :idle
            | :running
            | {:error, String.t()}
            | {:ok, ReqLLM.Response.t() | [ReqLLM.Kino.Comparison.row()]}
    @spec view(form()) :: Kino.Layout.t()
    @struct state: :optional, view: :optional
    @type form() :: %ReqLLM.Kino{state: pid(), view: Kino.Layout.t()}
    @type t() :: %ReqLLM.Kino{state: pid(), view: Kino.Layout.t()}
  end

  public_api ReqLLM.Kino.Comparison do
    @function new: 1
    @spec new([ReqLLM.model_input()], keyword()) :: ReqLLM.Kino.form()
    @type row() :: %{
            model: LLMDB.Model.t(),
            elapsed_ms: non_neg_integer(),
            result: {:error, String.t()} | {:ok, ReqLLM.Response.t()}
          }
  end

  public_api ReqLLM.Kino.Image do
    @function new: 1
    @spec new(ReqLLM.model_input(), keyword()) :: ReqLLM.Kino.form()
  end

  public_api ReqLLM.Kino.ModelPicker do
    @function new: 1
    @function provider_input: 0
    @spec new(provider(), keyword()) :: t()
    @spec provider_input(keyword()) :: Kino.Input.t()
    @spec read(t()) :: {:error, String.t()} | {:ok, LLMDB.Model.t()}
    @spec request_options(LLMDB.Model.t()) :: keyword()
    @spec view(t()) :: Kino.Layout.t()
    @struct base_url: :optional,
            manual_input: :optional,
            model_input: :optional,
            operation: :optional,
            provider: :optional,
            view: :optional
    @type operation() :: :image | :text
    @type provider() :: :anthropic | :azure | :google | :lmstudio | :openai | :xai
    @type t() :: %ReqLLM.Kino.ModelPicker{
            base_url: String.t() | nil,
            manual_input: Kino.Input.t(),
            model_input: Kino.Input.t(),
            operation: operation(),
            provider: provider(),
            view: Kino.Layout.t()
          }
  end

  public_api ReqLLM.Kino.Prompt do
    @function new: 1
    @spec new(ReqLLM.model_input(), keyword()) :: ReqLLM.Kino.form()
  end
end
