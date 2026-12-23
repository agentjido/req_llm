defmodule ReqLLM.Test.VideoFixture do
  @moduledoc """
  One ordered submission and its polls per test. Signed media links are never persisted.
  """

  alias ReqLLM.Test.{Fixtures, Wire}

  def run(model, name, callback) do
    spec = LLMDB.Model.spec(model)
    mode = Fixtures.mode()

    {path, initial} =
      case mode do
        :replay ->
          {:fixture, path} = Fixtures.replay_path(model, fixture: name)
          {path, File.read!(path) |> Jason.decode!() |> Enum.map(&Wire.decode!/1)}

        :record ->
          path = Fixtures.capture_path(model, fixture: name)
          Wire.staging!(path)
          {path, []}
      end

    {:ok, queue} = Agent.start_link(fn -> initial end)

    try do
      adapter = fn req -> exchange(mode, queue, spec, req) end
      opts = [req_http_options: [adapter: adapter], max_retries: 0]
      opts = if mode == :replay, do: Keyword.put(opts, :api_key, "fixture-only"), else: opts
      result = callback.(opts, if(mode == :replay, do: 0, else: 10_000))
      events = Agent.get(queue, & &1)

      case mode do
        :replay -> if events != [], do: raise("Unconsumed video fixture requests")
        :record -> Wire.write!(path, Enum.reverse(events))
      end

      result
    after
      Agent.stop(queue)
    end
  end

  defp exchange(:replay, queue, spec, req) do
    case Agent.get_and_update(queue, fn
           [next | tail] -> {next, tail}
           [] -> {nil, []}
         end) do
      nil ->
        raise "Unexpected video poll"

      t ->
        Wire.verify!(t, spec, Wire.request(req), false)

        {req,
         Req.Response.new(
           status: t.response_meta.status,
           headers: t.response_meta.headers,
           body: ReqLLM.Test.Transcript.joined_data(t)
         )}
    end
  end

  defp exchange(:record, queue, spec, req) do
    req = Req.Request.put_header(req, "accept-encoding", "identity")

    case Req.Finch.run(req) do
      {_, %Req.Response{body: bytes} = res} = pair ->
        {body, removed} = sanitize(bytes)
        doc = Wire.http(spec, Wire.request(req), res.status, res.headers, [body], false)
        Agent.update(queue, &[Map.put(doc, "redacted", removed) | &1])
        pair

      pair ->
        pair
    end
  end

  def sanitize(bytes) do
    json = Jason.decode!(bytes)

    case json do
      %{"task" => %{"content" => %{"url" => url}}} when is_binary(url) ->
        clean = put_in(json, ["task", "content", "url"], "https://fixture.invalid/video.mp4")
        {Jason.encode!(clean), ["/task/content/url"]}

      %{"video" => %{"url" => url}} when is_binary(url) ->
        clean = put_in(json, ["video", "url"], "https://fixture.invalid/video.mp4")
        {Jason.encode!(clean), ["/video/url"]}

      _ ->
        {bytes, []}
    end
  end
end
