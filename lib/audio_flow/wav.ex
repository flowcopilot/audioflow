defmodule AudioFlow.Wav do
  @moduledoc """
  Reads mono signed 16-bit PCM WAV data as `AudioFlow.Audio`.

  Supported sample rates are 8 to 192 kHz. Other formats return
  `{:error, :unsupported_wav}`. Convert them first, for example with
  `ffmpeg -i input -ac 1 -ar 16000 -sample_fmt s16 output.wav`.
  """
  alias AudioFlow.Audio

  @max_pcm_bytes 0xFFFFFFFF - 36
  @pcm_guid <<1, 0, 0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113>>
  @rates Audio.sample_rates()

  def read(path) do
    with {:ok, data} <- File.read(path), do: decode(data)
  end

  def decode(<<"RIFF", _size::little-32, "WAVE", chunks::binary>>), do: chunks(chunks, nil, nil)
  def decode(_), do: {:error, :invalid_wav}

  def encode(%Audio{data: data, sample_rate: rate} = audio) do
    unless Audio.valid?(audio) and rate in @rates and byte_size(data) <= @max_pcm_bytes,
      do: raise(ArgumentError, "expected WAV-compatible mono s16le PCM")

    size = byte_size(data)

    <<"RIFF", size + 36::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
      rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data", size::little-32,
      data::binary>>
  end

  defp chunks(<<"fmt ", size::little-32, body::binary-size(size), rest::binary>>, _rate, data) do
    case sample_rate(body) do
      nil -> {:error, :unsupported_wav}
      rate when is_binary(data) -> audio(data, rate)
      rate -> chunks(skip_pad(rest, size), rate, nil)
    end
  end

  defp chunks(<<"data", size::little-32, rest::binary>>, rate, _) when is_integer(rate) do
    # Streamed WAV files can have an unknown (0 or 0xFFFFFFFF) data size.
    size = if size == 0 or size > byte_size(rest), do: byte_size(rest), else: size
    audio(binary_part(rest, 0, size), rate)
  end

  defp chunks(<<"data", size::little-32, data::binary-size(size), rest::binary>>, nil, nil),
    do: chunks(skip_pad(rest, size), nil, data)

  defp chunks(
         <<_id::binary-size(4), size::little-32, _::binary-size(size), rest::binary>>,
         rate,
         data
       ),
       do: chunks(skip_pad(rest, size), rate, data)

  defp chunks(_, _, _), do: {:error, :invalid_wav}

  defp sample_rate(
         <<1::little-16, 1::little-16, rate::little-32, _::little-32, 2::little-16, 16::little-16,
           _::binary>>
       )
       when rate in @rates,
       do: rate

  defp sample_rate(
         <<0xFFFE::little-16, 1::little-16, rate::little-32, _::little-32, 2::little-16,
           16::little-16, extension::little-16, 16::little-16, _mask::little-32, @pcm_guid,
           rest::binary>>
       )
       when rate in @rates and extension >= 22 and byte_size(rest) >= extension - 22,
       do: rate

  defp sample_rate(_), do: nil

  defp audio(data, rate),
    do:
      {:ok,
       %Audio{
         data: binary_part(data, 0, byte_size(data) - rem(byte_size(data), 2)),
         sample_rate: rate
       }}

  # RIFF chunks are padded to an even size.
  defp skip_pad(<<_, rest::binary>>, size) when rem(size, 2) == 1, do: rest
  defp skip_pad(rest, _size), do: rest
end
