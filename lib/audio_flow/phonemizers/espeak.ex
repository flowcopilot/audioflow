defmodule AudioFlow.Phonemizers.ESpeak do
  @moduledoc """
  Local English phoneme conversion for Kokoro v1 with espeak-ng.

  Requires the `espeak-ng` executable. Options: `:executable` and `:language`
  (`"en-us"` or `"en-gb"`). Punctuation is retained as model pause tokens.
  Speech inference runs in Nx; espeak-ng only converts text to phonemes.
  """
  @behaviour AudioFlow.Phonemizer
  alias AudioFlow.OSProcess

  @max_parts 64
  @deadline_ms 5_000
  @max_output_bytes 65_536

  @impl true
  def phonemize(text, options \\ []) when is_binary(text) do
    language = Keyword.get(options, :language, "en-us")
    executable = Keyword.get(options, :executable) || System.find_executable("espeak-ng")

    cond do
      language not in ["en-us", "en-gb"] -> {:error, :unsupported_language}
      executable == nil -> {:error, :espeak_not_found}
      byte_size(text) > 16_384 -> {:error, :text_too_large}
      not String.valid?(text) or :binary.match(text, <<0>>) != :nomatch -> {:error, :invalid_text}
      true -> convert(text, executable, language)
    end
  end

  defp convert(text, executable, language) do
    executable = System.find_executable(executable) || Path.expand(executable)
    text = text |> String.replace(["’", "‘"], "'") |> String.replace(["“", "”"], "\"")

    parts =
      Regex.split(~r/([,.;:!?…—]+)/u, text, include_captures: true, trim: true)
      |> Enum.reject(&(String.trim(&1) == ""))

    if length(parts) <= @max_parts do
      convert_parts(parts, executable, language, OSProcess.now() + @deadline_ms)
    else
      {:error, :too_many_text_parts}
    end
  rescue
    error in [ArgumentError, ErlangError] -> {:error, {:espeak_start, Exception.message(error)}}
  end

  defp convert_parts(parts, executable, language, deadline) do
    result =
      Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, output} ->
        case convert_part(part, executable, language, deadline) do
          {:ok, ipa} -> {:cont, {:ok, [ipa | output]}}
          error -> {:halt, error}
        end
      end)

    with {:ok, output} <- result do
      phonemes = output |> Enum.reverse() |> Enum.join(" ") |> String.trim()
      {:ok, Regex.replace(~r/\s+([,.;:!?…—])/u, phonemes, "\\1")}
    end
  end

  defp convert_part(part, executable, language, deadline) do
    cond do
      OSProcess.remaining(deadline) == 0 ->
        {:error, :espeak_timeout}

      Regex.match?(~r/^[,.;:!?…—]+$/u, part) ->
        {:ok, part}

      true ->
        port = OSProcess.open(executable, ["-q", "--ipa", "-v", language, "--", part])

        with {:ok, ipa} <- collect(port, deadline, [], 0), do: {:ok, normalize(ipa, language)}
    end
  end

  defp collect(port, deadline, data, size) do
    receive do
      {^port, {:data, bytes}} when size + byte_size(bytes) <= @max_output_bytes ->
        collect(port, deadline, [bytes | data], size + byte_size(bytes))

      {^port, {:data, _}} ->
        OSProcess.stop(port)
        {:error, :espeak_output_limit}

      {^port, {:exit_status, 0}} ->
        {:ok, data |> Enum.reverse() |> IO.iodata_to_binary()}

      {^port, {:exit_status, status}} ->
        {:error, {:espeak_exit, status}}
    after
      OSProcess.remaining(deadline) ->
        OSProcess.stop(port)
        {:error, :espeak_timeout}
    end
  end

  # English Kokoro v1 diphthongs and affricates use single vocabulary symbols.
  # Mapping follows the English fallback in hexgrad/misaki (Apache-2.0).
  defp normalize(ipa, language) do
    replacements = [
      {"aɪ", "I"},
      {"aʊ", "W"},
      {"eɪ", "A"},
      {"ɔɪ", "Y"},
      {"dʒ", "ʤ"},
      {"tʃ", "ʧ"},
      {"ɚ", "əɹ"},
      {"ɐ", "ə"},
      {"r", "ɹ"},
      {"ɾ", "T"},
      {"ʔ", "t"}
    ]

    ipa =
      Enum.reduce(replacements, ipa, fn {from, to}, result -> String.replace(result, from, to) end)

    ipa = Regex.replace(~r/(\S)\x{0329}/u, ipa, "ᵊ\\1")

    ipa =
      if language == "en-us" do
        ipa
        |> String.replace("oʊ", "O")
        |> String.replace("ɜːɹ", "ɜɹ")
        |> String.replace("ɜː", "ɜɹ")
        |> String.replace("ː", "")
      else
        ipa |> String.replace("əʊ", "Q") |> String.replace("eə", "ɛː")
      end

    ipa |> String.replace(~r/\s+/u, " ") |> String.trim()
  end
end
