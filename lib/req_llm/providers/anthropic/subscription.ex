defmodule ReqLLM.Providers.Anthropic.Subscription do
  @moduledoc false

  alias ReqLLM.Providers.Anthropic.Headers

  @claude_subscription_identity "You are a Claude agent, built on Anthropic's Claude Agent SDK."
  @claude_subscription_billing_salt "59cf53e54c78"
  @claude_subscription_billing_positions [4, 7, 20]
  @claude_subscription_entrypoint "sdk-cli"

  @spec shape_subscription_body(
          map(),
          Req.Request.t() | {ReqLLM.Providers.Anthropic.Headers.credential(), keyword() | map()}
        ) :: map()
  def shape_subscription_body(body, %Req.Request{} = request) do
    case Req.Request.get_private(request, :req_llm_claude_subscription?) do
      true -> do_shape_subscription_body(body, request.options)
      _ -> body
    end
  end

  def shape_subscription_body(body, {credential, opts}) do
    if Headers.claude_subscription?(credential, opts) do
      do_shape_subscription_body(body, opts)
    else
      body
    end
  end

  defp do_shape_subscription_body(body, opts) do
    system = map_value(body, :system)
    messages = map_value(body, :messages) || []
    version = Headers.claude_subscription_code_version(opts)

    Map.put(body, :system, subscription_system_blocks(system, messages, version))
  end

  defp subscription_system_blocks(system, messages, version) do
    blocks = system_blocks(system)
    blocks = prepend_subscription_identity(blocks)

    case subscription_billing_header(messages, version) do
      nil ->
        blocks

      billing_header ->
        prepend_subscription_billing_header(blocks, billing_header)
    end
  end

  defp system_blocks(nil), do: []
  defp system_blocks(system) when is_list(system), do: Enum.map(system, &text_block/1)
  defp system_blocks(system), do: [text_block(system)]

  defp text_block(block) when is_binary(block), do: %{type: "text", text: block}

  defp text_block(block) when is_map(block) do
    block
    |> Map.put(:type, "text")
    |> Map.put(:text, block_text(block))
  end

  defp text_block(block), do: %{type: "text", text: to_string(block)}

  defp prepend_subscription_identity(blocks) do
    if Enum.any?(blocks, &(block_text(&1) == @claude_subscription_identity)) do
      blocks
    else
      [%{type: "text", text: @claude_subscription_identity} | blocks]
    end
  end

  defp prepend_subscription_billing_header(blocks, billing_header) do
    if Enum.any?(
         blocks,
         &String.contains?(block_text(&1), "x-anthropic-billing-header:")
       ) do
      blocks
    else
      [%{type: "text", text: billing_header} | blocks]
    end
  end

  defp subscription_billing_header(messages, version) when is_list(messages) do
    case first_subscription_user_text(messages) do
      "" ->
        nil

      text ->
        cch = sha256_prefix(text, 5)

        sampled =
          Enum.map_join(
            @claude_subscription_billing_positions,
            "",
            &(String.at(text, &1) || "0")
          )

        suffix =
          sha256_prefix(
            @claude_subscription_billing_salt <> sampled <> version,
            3
          )

        "x-anthropic-billing-header: cc_version=#{version}.#{suffix}; cc_entrypoint=#{@claude_subscription_entrypoint}; cch=#{cch};"
    end
  end

  defp subscription_billing_header(_messages, _version), do: nil

  defp first_subscription_user_text(messages) do
    messages
    |> Enum.find(&(subscription_message_role(&1) == "user"))
    |> subscription_message_text()
  end

  defp subscription_message_role(message) when is_map(message) do
    map_value(message, :role)
  end

  defp subscription_message_role(_message), do: nil

  defp subscription_message_text(nil), do: ""

  defp subscription_message_text(message) when is_map(message) do
    message
    |> map_value(:content)
    |> subscription_content_text()
  end

  defp subscription_message_text(_message), do: ""

  defp subscription_content_text(content) when is_binary(content), do: content

  defp subscription_content_text(content) when is_list(content) do
    content
    |> Enum.find(&(block_type(&1) == "text"))
    |> block_text()
  end

  defp subscription_content_text(_content), do: ""

  defp block_type(block) when is_map(block), do: map_value(block, :type)
  defp block_type(_block), do: nil

  defp block_text(block) when is_map(block), do: map_value(block, :text) || ""
  defp block_text(_block), do: ""

  defp map_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp map_value(_map, _key), do: nil

  defp sha256_prefix(value, length) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
    |> binary_part(0, length)
  end
end
