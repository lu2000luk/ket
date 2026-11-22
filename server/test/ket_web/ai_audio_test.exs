Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIAudioTest do
  # Text-to-speech and speech-to-text (04 §24.5, §24.6, #143) over a real listener against bench/mock-provider: the
  # golden fixtures of bench/fixtures/ai/kinds (openai speech and transcription passthrough, Google Interactions
  # speech unary and streamed, OpenRouter JSON transcription, Google generateContent transcription), streaming
  # without a scanner, the Google limits (strict and lenient), validation, usage units, and no audio bytes in logs.
  # Shares the key cache and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog

  alias Ket.{Keys, Tenancy}
  alias Ket.AI.{Catalog, Providers}

  @fixtures Path.expand("../../../bench/fixtures/ai/kinds", __DIR__)
  @golden ~w(openai_speech google_speech_wav google_speech_pcm openai_transcription openrouter_transcription
    google_transcription)

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    test_pid = self()
    handler = "ai-audio-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward_event/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base} <- [
            {"oai", :openai, up <> "/v1"},
            {"or", :openrouter, up <> "/api/v1"},
            {"ant", :anthropic, up},
            {"gem", :google, up}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{slug: slug, api_type: type, base_url: base, api_key: "up-#{slug}"},
            "t"
          )

        {slug, row.id}
      end

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    %{env: env.id, prj: prj.id, target: target, port: port, up: up, providers: providers, sk: sk}
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp send_request(c, path, ctype, body, extra \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        "POST",
        path,
        [{"content-type", ctype}, {"authorization", "Bearer " <> c.sk} | extra],
        body
      )

    collect(conn, ref, %{status: nil, headers: [], body: ""})
  end

  defp json_request(c, path, body, extra \\ []),
    do: send_request(c, path, "application/json", JSON.encode!(body), extra)

  defp form_request(c, fields, file, extra \\ []) do
    boundary = "testboundary42"

    parts =
      for {k, v} <- fields,
          do: "--#{boundary}\r\ncontent-disposition: form-data; name=\"#{k}\"\r\n\r\n#{v}\r\n"

    file_part =
      if file,
        do: [
          "--#{boundary}\r\ncontent-disposition: form-data; name=\"file\"; filename=\"#{file.filename}\"\r\n",
          "content-type: #{file.content_type}\r\n\r\n",
          file.data,
          "\r\n"
        ],
        else: []

    body = IO.iodata_to_binary([parts, file_part, "--#{boundary}--\r\n"])

    send_request(
      c,
      "/ai/v1/audio/transcriptions",
      "multipart/form-data; boundary=#{boundary}",
      body,
      extra
    )
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {acc, done} =
      Enum.reduce(responses, {acc, false}, fn
        {:status, ^ref, s}, {a, d} -> {%{a | status: s}, d}
        {:headers, ^ref, h}, {a, d} -> {%{a | headers: a.headers ++ h}, d}
        {:data, ^ref, b}, {a, d} -> {%{a | body: a.body <> b}, d}
        {:done, ^ref}, {a, _} -> {a, true}
        _, x -> x
      end)

    if done do
      Mint.HTTP.close(conn)

      json =
        case JSON.decode(acc.body) do
          {:ok, j} -> j
          _ -> nil
        end

      Map.put(acc, :json, json)
    else
      collect(conn, ref, acc)
    end
  end

  defp header(r, name), do: for({^name, v} <- r.headers, do: v)

  defp allow(c, slug, model),
    do: {:ok, _} = Providers.set_direct(c.env, c.providers[slug], model, true, :cancel)

  defp golden(name), do: @fixtures |> Path.join(name <> ".json") |> File.read!() |> JSON.decode!()

  defp fixture_provider(c, name, f) do
    p = f["provider"]

    {:ok, %{row: row}} =
      Providers.create(
        c.target,
        %{
          slug: "fx",
          api_type: String.to_existing_atom(p["api_type"]),
          base_url: c.up <> p["base_path"],
          settings: p["settings"],
          headers: %{"x-mock-fixture" => name},
          api_key: "up-fx"
        },
        "t"
      )

    if cat = f["catalog"], do: {:ok, _} = Catalog.override(c.prj, row.id, f["model"], cat)
    {:ok, _} = Providers.set_direct(c.env, row.id, f["model"], true, :cancel)
    row.id
  end

  defp upstream do
    assert_receive {:mock_request, r}, 5_000
    r
  end

  defp event do
    assert_receive {:ai, _m, meta}, 10_000
    meta
  end

  defp error_code(r), do: r.json["error"]["code"]

  # `name => value` of a multipart body's plain fields, and the file part's headers and bytes
  defp multipart(body) do
    [boundary | _] = String.split(body, "\r\n", parts: 2)

    body
    |> String.split(boundary)
    |> Enum.flat_map(fn part ->
      case String.split(part, "\r\n\r\n", parts: 2) do
        [head, value] ->
          value = String.replace_suffix(value, "\r\n", "")

          case Regex.run(~r/name="([^"]+)"(; filename="([^"]+)")?/, head) do
            [_, "file", _, filename] ->
              [{"file", %{filename: filename, head: head, data: value}}]

            [_, name] ->
              [{name, value}]

            _ ->
              []
          end

        _ ->
          []
      end
    end)
    |> Map.new()
  end

  defp wav(rate, data) do
    <<"RIFF", byte_size(data) + 36::32-little, "WAVEfmt ", 16::32-little, 1::16-little,
      1::16-little, rate::32-little, rate::32-little, 1::16-little, 8::16-little, "data",
      byte_size(data)::32-little, data::binary>>
  end

  defp assert_usage(meta, f) do
    for {k, v} <- f["usage"],
        do: assert({k, Map.fetch!(meta.usage, String.to_existing_atom(k))} == {k, v})

    assert meta.usage_estimated == f["usage_estimated"]
  end

  # --- golden fixtures ----------------------------------------------------------------------------------------------

  for name <- @golden do
    test "golden fixture #{name}", c do
      name = unquote(name)
      f = golden(name)
      provider_id = fixture_provider(c, name, f)
      model = "fx/" <> f["model"]

      r =
        case f do
          %{"client_form" => form} ->
            file = form["file"]

            form_request(c, Map.put(form["fields"], "model", model), %{
              filename: file["filename"],
              content_type: file["content_type"],
              data: Base.decode64!(file["data_base64"])
            })

          _ ->
            json_request(c, f["endpoint"], Map.put(f["client_request"], "model", model))
        end

      assert r.status == 200, r.body

      if b64 = f["client_response_base64"] do
        assert r.body == Base.decode64!(b64)
        assert [f["client_content_type"]] == header(r, "content-type")
      else
        assert KetWeb.AIGolden.strip(r.json) == KetWeb.AIGolden.strip(f["client_response"])
      end

      u = upstream()
      assert u.path == f["upstream_request"]["path"]
      assert {"x-mock-fixture", name} in u.headers

      case f["upstream_request"] do
        %{"multipart_fields" => fields, "multipart_file" => file} ->
          parts = multipart(u.body)
          for {k, v} <- fields, do: assert(parts[k] == v, k)
          assert parts["file"].filename == file["filename"]
          assert parts["file"].head =~ "content-type: #{file["content_type"]}"
          assert parts["file"].data == Base.decode64!(f["client_form"]["file"]["data_base64"])

        %{"body" => body} ->
          assert JSON.decode!(u.body) == body
      end

      meta = event()
      kind = if f["endpoint"] =~ "speech", do: :tts, else: :stt
      assert %{status: :ok, model_kind: ^kind, provider_id: ^provider_id} = meta
      assert_usage(meta, f)
    end
  end

  # --- speech -------------------------------------------------------------------------------------------------------

  test "speech is relayed chunk by chunk with the upstream content type and estimated seconds",
       c do
    allow(c, "or", "openai/gpt-4o-mini-tts;chunks=4")

    r =
      json_request(c, "/ai/v1/audio/speech", %{
        "model" => "or/openai/gpt-4o-mini-tts;chunks=4",
        "input" => "Hello",
        "voice" => %{"id" => "voice_123"},
        "response_format" => "opus"
      })

    assert r.status == 200
    assert r.body == :binary.copy(<<0xFF>>, 256)
    assert header(r, "content-type") == ["audio/ogg"]
    assert header(r, "transfer-encoding") == ["chunked"]
    assert %{path: "/api/v1/audio/speech", headers: h} = upstream()
    assert {"accept", "*/*"} in h

    assert %{status: :ok, model_kind: :tts, stream: true, usage_estimated: true, usage: u} =
             event()

    assert %{input_chars: 5, audio_seconds_out: 0.064} = u
  end

  test "speech with stream_format sse takes token usage from the last event", c do
    allow(c, "oai", "gpt-4o-mini-tts")

    r =
      json_request(c, "/ai/v1/audio/speech", %{
        "model" => "oai/gpt-4o-mini-tts",
        "input" => "Hello",
        "voice" => "alloy",
        "stream_format" => "sse"
      })

    assert r.status == 200
    assert header(r, "content-type") == ["text/event-stream"]
    assert r.body =~ "speech.audio.done"
    assert %{usage: %{input: 4, output: 20, input_chars: 5}} = event()
  end

  test "a speech catalog row billed in tokens gets the input estimate when the provider reports none",
       c do
    allow(c, "oai", "gpt-4o-mini-tts")

    {:ok, _} =
      Catalog.override(c.prj, c.providers["oai"], "gpt-4o-mini-tts", %{
        "kind" => "tts",
        "billing" => "tokens"
      })

    r =
      json_request(c, "/ai/v1/audio/speech", %{
        "model" => "oai/gpt-4o-mini-tts",
        "input" => "abcdefgh",
        "voice" => "a"
      })

    assert r.status == 200
    assert %{usage: %{input: 2, input_chars: 8}, usage_estimated: true} = event()
  end

  test "token-billed speech estimates output tokens from the seconds when the provider reports none",
       c do
    allow(c, "oai", "gpt-4o-mini-tts")

    {:ok, _} =
      Catalog.override(c.prj, c.providers["oai"], "gpt-4o-mini-tts", %{
        "kind" => "tts",
        "billing" => "tokens"
      })

    r =
      json_request(c, "/ai/v1/audio/speech", %{
        "model" => "oai/gpt-4o-mini-tts",
        "input" => "abcdefgh",
        "voice" => "a"
      })

    assert r.status == 200
    assert %{usage: %{audio_seconds_out: s, output: out}, usage_estimated: true} = event()
    assert out == round(s * 25)
  end

  test "a mid-stream upstream failure ends the audio early and the row says upstream_error", c do
    allow(c, "oai", "tts-1;chunks=3;fail_after=1")

    r =
      json_request(c, "/ai/v1/audio/speech", %{
        "model" => "oai/tts-1;chunks=3;fail_after=1",
        "input" => "Hello",
        "voice" => "alloy"
      })

    assert r.status == 200
    assert byte_size(r.body) == 64
    assert %{status: :upstream_error, usage: %{audio_seconds_out: 0.004}} = event()
  end

  test "an upstream speech error before the first byte passes through", c do
    allow(c, "oai", "tts-1;status=400")

    r =
      json_request(c, "/ai/v1/audio/speech", %{
        "model" => "oai/tts-1;status=400",
        "input" => "x",
        "voice" => "a"
      })

    assert r.status == 400
    assert r.json["error"]["message"] == "mock error 400"
    assert %{status: :upstream_error, http_status: 400} = event()
  end

  test "Google speech: wav by default, pcm streamed, other formats refused (no transcoding)", c do
    allow(c, "gem", "gemini-2.5-flash-preview-tts")
    base = %{"model" => "gem/gemini-2.5-flash-preview-tts", "input" => "Hi", "voice" => "Kore"}

    r = json_request(c, "/ai/v1/audio/speech", base)
    assert r.status == 200
    assert header(r, "content-type") == ["audio/wav"]
    assert <<"RIFF", _::binary>> = r.body
    assert JSON.decode!(upstream().body)["stream"] == false

    assert %{usage: %{audio_seconds_out: 0.1, input: 3, output: 60}, usage_estimated: false} =
             event()

    r = json_request(c, "/ai/v1/audio/speech", Map.put(base, "response_format", "pcm"))
    assert r.status == 200
    assert byte_size(r.body) == 9600
    assert JSON.decode!(upstream().body)["stream"] == true
    assert %{usage: %{audio_seconds_out: 0.2, output: 60}} = event()

    r = json_request(c, "/ai/v1/audio/speech", Map.put(base, "response_format", "mp3"))
    assert r.status == 400
    assert error_code(r) == "unsupported_feature"
    assert r.json["error"]["message"] =~ "transcode"
    refute_received {:mock_request, _}
  end

  test "Google speech refuses speed, or drops it with ket-warning under lenient translation", c do
    allow(c, "gem", "gemini-2.5-flash-preview-tts")

    body = %{
      "model" => "gem/gemini-2.5-flash-preview-tts",
      "input" => "Hi",
      "voice" => "Kore",
      "speed" => 1.5
    }

    r = json_request(c, "/ai/v1/audio/speech", body)
    assert r.status == 400
    assert error_code(r) == "unsupported_feature"
    refute_received {:mock_request, _}

    r = json_request(c, "/ai/v1/audio/speech", body, [{"ket-translation", "lenient"}])
    assert r.status == 200
    assert header(r, "ket-warning") == ["speed_dropped"]
    refute Map.has_key?(JSON.decode!(upstream().body), "speed")
  end

  # --- transcription ------------------------------------------------------------------------------------------------

  test "a text transcript passes through as text; seconds from the WAV header, flagged", c do
    allow(c, "oai", "whisper-1")
    audio = wav(8000, :binary.copy(<<128>>, 4000))

    r =
      form_request(
        c,
        %{"model" => "oai/whisper-1", "response_format" => "text", "temperature" => "0.2"},
        %{
          filename: "a.wav",
          content_type: "audio/wav",
          data: audio
        }
      )

    assert r.status == 200
    assert r.body == "mock transcript"
    assert ["text/plain" <> _] = header(r, "content-type")
    parts = multipart(upstream().body)
    assert parts["temperature"] == "0.2"
    assert parts["model"] == "whisper-1"
    assert %{model_kind: :stt, usage: %{audio_seconds_in: 0.5}, usage_estimated: true} = event()
  end

  test "extra multipart file parts are removed after the request", c do
    allow(c, "oai", "whisper-1")
    marker = "ket-extra-" <> Base.encode16(:crypto.strong_rand_bytes(8))
    boundary = "testboundary42"

    body =
      IO.iodata_to_binary([
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"model\"\r\n\r\noai/whisper-1\r\n",
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"other\"; filename=\"x.bin\"\r\n\r\n",
        marker,
        "\r\n",
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n",
        "content-type: audio/wav\r\n\r\n",
        wav(8000, :binary.copy(<<128>>, 800)),
        "\r\n--#{boundary}--\r\n"
      ])

    r =
      send_request(
        c,
        "/ai/v1/audio/transcriptions",
        "multipart/form-data; boundary=#{boundary}",
        body
      )

    assert r.status in 200..499

    left =
      for f <- Path.wildcard(Path.join(System.tmp_dir!(), "plug-*/**/*")),
          File.regular?(f),
          File.read(f) == {:ok, marker},
          do: f

    assert left == []
  end

  test "a text/srt/vtt transcript is never scanned for usage (a spoken usage object)" do
    spoken = ~s(1\n00:00:00 --> 00:00:01\n"usage":{"seconds":1}\n)

    for f <- ~w(text srt vtt) do
      ctx = %{req: %{kind: :stt, format: :oa_transcribe, body: %{"response_format" => f}}}
      assert KetWeb.AI.Proxy.whole_usage(ctx, spoken) == {nil, nil}
    end
  end

  test "a JSON transcription to an openai server is sent as multipart", c do
    allow(c, "oai", "whisper-1")
    audio = wav(8000, :binary.copy(<<128>>, 800))

    r =
      json_request(c, "/ai/v1/audio/transcriptions", %{
        "model" => "oai/whisper-1",
        "input_audio" => %{"data" => Base.encode64(audio), "format" => "wav"},
        "timestamp_granularities" => ["word", "segment"]
      })

    assert r.status == 200
    assert r.json["text"] == "mock transcript"
    u = upstream()

    assert [{"content-type", "multipart/form-data; boundary=" <> _}] =
             Enum.filter(u.headers, &(elem(&1, 0) == "content-type"))

    parts = multipart(u.body)
    assert parts["file"].data == audio
    assert parts["file"].filename == "audio.wav"
    assert u.body =~ ~s(name="timestamp_granularities[]"\r\n\r\nword)
    assert %{usage: %{audio_seconds_in: 1}, usage_estimated: false} = event()
  end

  test "Google transcription refuses verbose_json and timestamps, or drops them under lenient",
       c do
    allow(c, "gem", "gemini-2.5-flash")

    {:ok, _} =
      Catalog.override(c.prj, c.providers["gem"], "gemini-2.5-flash", %{"kind" => "stt"})

    audio = Base.encode64(wav(8000, :binary.copy(<<128>>, 80)))

    body = %{
      "model" => "gem/gemini-2.5-flash",
      "input_audio" => %{"data" => audio, "format" => "wav"},
      "response_format" => "verbose_json",
      "timestamp_granularities" => ["word"]
    }

    r = json_request(c, "/ai/v1/audio/transcriptions", body)
    assert r.status == 400
    assert error_code(r) == "unsupported_feature"
    refute_received {:mock_request, _}

    r = json_request(c, "/ai/v1/audio/transcriptions", body, [{"ket-translation", "lenient"}])
    assert r.status == 200

    assert Enum.sort(header(r, "ket-warning")) == [
             "response_format_dropped",
             "timestamp_granularities_dropped"
           ]

    assert %{"text" => "tok tok tok tok tok", "usage" => %{"type" => "tokens"}} = r.json
    assert %{path: "/v1beta/models/gemini-2.5-flash:generateContent"} = upstream()
    assert %{usage_estimated: false, translated: true, egress_format: :gm_stt} = event()

    r =
      json_request(
        c,
        "/ai/v1/audio/transcriptions",
        Map.merge(body, %{"response_format" => "text", "timestamp_granularities" => nil})
      )

    assert r.status == 200
    assert r.body == "tok tok tok tok tok"
    assert ["text/plain" <> _] = header(r, "content-type")
    assert %{usage: %{output: 5}, usage_estimated: false} = event()
  end

  # --- validation and kinds -----------------------------------------------------------------------------------------

  test "speech and transcription bodies are validated in the OpenAI envelope", c do
    allow(c, "oai", "tts-1")

    for body <- [
          %{"model" => "oai/tts-1", "voice" => "a"},
          %{"model" => "oai/tts-1", "input" => "", "voice" => "a"},
          %{"model" => "oai/tts-1", "input" => "x"},
          %{"model" => "oai/tts-1", "input" => "x", "voice" => %{"name" => "a"}},
          %{"model" => "oai/tts-1", "input" => "x", "voice" => "a", "response_format" => "ogg"},
          %{"model" => "oai/tts-1", "input" => "x", "voice" => "a", "speed" => 5},
          %{"model" => "oai/tts-1", "input" => "x", "voice" => "a", "stream_format" => "chunks"}
        ] do
      r = json_request(c, "/ai/v1/audio/speech", body)
      assert r.status == 400, inspect(body)
      assert error_code(r) == "invalid_input"
    end

    audio = Base.encode64(wav(8000, "abc"))

    for body <- [
          %{"model" => "oai/whisper-1"},
          %{"model" => "oai/whisper-1", "input_audio" => %{"data" => "not base64!"}},
          %{
            "model" => "oai/whisper-1",
            "input_audio" => %{"data" => audio},
            "response_format" => "xml"
          },
          %{"model" => "oai/whisper-1", "input_audio" => %{"data" => audio}, "temperature" => 2},
          %{
            "model" => "oai/whisper-1",
            "input_audio" => %{"data" => audio},
            "timestamp_granularities" => ["char"]
          }
        ] do
      r = json_request(c, "/ai/v1/audio/transcriptions", body)
      assert r.status == 400, inspect(body)
      assert error_code(r) == "invalid_input"
    end

    r = form_request(c, %{"model" => "oai/whisper-1"}, nil)
    assert r.status == 400
    assert r.json["error"]["message"] =~ "file"

    r =
      form_request(c, %{"model" => "oai/whisper-1", "temperature" => "warm"}, %{
        filename: "a.wav",
        content_type: "audio/wav",
        data: "x"
      })

    assert error_code(r) == "invalid_input"

    r =
      form_request(c, %{"model" => "oai/whisper-1", "stream" => "true"}, %{
        filename: "a.wav",
        content_type: "audio/wav",
        data: "x"
      })

    assert error_code(r) == "unsupported_feature"

    r =
      send_request(c, "/ai/v1/audio/transcriptions", "multipart/form-data; boundary=x", "garbage")

    assert r.status == 400

    refute_received {:mock_request, _}
  end

  test "the kind must match and anthropic serves no audio", c do
    allow(c, "or", "openai/gpt-4o-mini")

    r =
      json_request(c, "/ai/v1/audio/speech", %{
        "model" => "or/openai/gpt-4o-mini",
        "input" => "x",
        "voice" => "a"
      })

    assert r.status == 400
    assert r.json["error"]["message"] =~ "chat model"

    allow(c, "oai", "tts-1")
    {:ok, _} = Catalog.override(c.prj, c.providers["oai"], "tts-1", %{"kind" => "tts"})

    r =
      form_request(c, %{"model" => "oai/tts-1"}, %{
        filename: "a.wav",
        content_type: "audio/wav",
        data: "x"
      })

    assert r.json["error"]["message"] =~ "tts model"

    allow(c, "ant", "claude-x")

    r =
      json_request(c, "/ai/v1/audio/speech", %{
        "model" => "ant/claude-x",
        "input" => "x",
        "voice" => "a"
      })

    assert error_code(r) == "unsupported_feature"
    refute_received {:mock_request, _}
  end

  # --- no audio bytes in logs ---------------------------------------------------------------------------------------

  test "audio bytes never reach the logs or the request event", c do
    allow(c, "oai", "whisper-1")
    allow(c, "oai", "tts-1")
    marker = "KETAUDIOMARKER"
    audio = wav(8000, :binary.copy(marker, 200))

    log =
      capture_log([level: :debug], fn ->
        r =
          form_request(c, %{"model" => "oai/whisper-1"}, %{
            filename: "a.wav",
            content_type: "audio/wav",
            data: audio
          })

        assert r.status == 200

        assert json_request(c, "/ai/v1/audio/speech", %{
                 "model" => "oai/tts-1",
                 "input" => "x",
                 "voice" => "a"
               }).status == 200
      end)

    refute log =~ marker
    refute log =~ Base.encode64(audio)

    for meta <- [event(), event()] do
      blob = inspect(meta, limit: :infinity, printable_limit: :infinity)
      refute blob =~ marker
      refute blob =~ <<0xFF, 0xFF, 0xFF, 0xFF>>
    end
  end
end
