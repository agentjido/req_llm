defmodule Plumbline.Api.OcrTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.OCR do
    @function ocr!: 2
    @function ocr: 2
    @function ocr_file!: 2
    @function ocr_file: 2
    @spec ocr!(String.t() | struct(), binary(), keyword()) :: ocr_result()
    @spec ocr(String.t() | struct(), binary(), keyword()) ::
            {:error, term()} | {:ok, ocr_result()}
    @spec ocr_file!(String.t() | struct(), String.t(), keyword()) :: ocr_result()
    @spec ocr_file(String.t() | struct(), String.t(), keyword()) ::
            {:error, term()} | {:ok, ocr_result()}
    @spec schema() :: NimbleOptions.t()
    @spec validate_model(ReqLLM.model_input()) :: {:error, term()} | {:ok, LLMDB.Model.t()}
    @type ocr_result() :: %{markdown: String.t(), pages: [map()]}
  end
end
