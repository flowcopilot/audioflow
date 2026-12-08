defmodule AudioFlow.Resampler do
  @moduledoc """
  Converts complete mono s16le PCM to another sample rate.

  It uses a polyphase windowed-sinc filter with 8 zero crossings on each side.
  The cut-off is 0.9 of the lower Nyquist frequency, so downsampling removes
  content that would alias. The conversion is not stateful: convert a complete
  utterance, not separate stream chunks. Rates from 8 to 192 kHz are supported.
  Common ratios reuse a filter table. Large ratios compute one phase at a time.
  It runs in Elixir. On an Apple M-series
  CPU, one minute of 48 kHz input takes about 1.8 seconds, and one minute of
  8 kHz input about 0.9 seconds.
  """
  alias AudioFlow.Audio

  @zero_crossings 8
  @max_table_weights 32_768

  def convert(%Audio{} = audio, rate) when is_integer(rate) and rate > 0 do
    unless Audio.valid?(audio), do: raise(ArgumentError, "expected mono s16le PCM")

    unless audio.sample_rate in Audio.sample_rates() and rate in Audio.sample_rates(),
      do: raise(ArgumentError, "expected sample rates between 8000 and 192000 Hz")

    cond do
      audio.sample_rate == rate -> audio
      audio.data == <<>> -> %Audio{audio | sample_rate: rate}
      true -> resample(audio, rate)
    end
  end

  defp resample(audio, rate) do
    divisor = Integer.gcd(audio.sample_rate, rate)
    up = div(rate, divisor)
    down = div(audio.sample_rate, divisor)

    count = div(byte_size(audio.data), 2)
    output_count = div(count * up, down)
    cutoff = 0.9 * min(1.0, up / down)
    half = ceil(@zero_crossings / cutoff)
    phase_weights = phase_weights(up, cutoff, half, output_count)
    # Zero padding keeps every filter window inside the input.
    padding = :binary.copy(<<0, 0>>, half)
    input = padding <> audio.data <> padding
    width = 4 * half

    data =
      for k <- 0..(output_count - 1)//1, into: <<>> do
        position = k * down
        # Window start: input sample center - half + 1, shifted by the padding.
        start = div(position, up) + 1
        window = binary_part(input, 2 * start, width)
        value = dot(window, phase_weights.(rem(position, up)), 0.0)
        <<value |> round() |> max(-32_768) |> min(32_767)::little-signed-16>>
      end

    %Audio{data: data, sample_rate: rate}
  end

  defp dot(<<sample::little-signed-16, rest::binary>>, [weight | weights], acc),
    do: dot(rest, weights, acc + weight * sample)

  defp dot(<<>>, [], acc), do: acc

  # One weight list for each output phase. Weight j of phase p applies to input
  # sample center - half + 1 + j, at distance (j + 1 - half - p / up) samples.
  defp phase_weights(up, cutoff, half, output_count) do
    if up <= output_count and up * 2 * half <= @max_table_weights do
      table = 0..(up - 1) |> Enum.map(&weights(&1, up, cutoff, half)) |> List.to_tuple()
      &elem(table, &1)
    else
      &weights(&1, up, cutoff, half)
    end
  end

  defp weights(phase, up, cutoff, half) do
    offset = phase / up
    weights = for j <- 0..(2 * half - 1), do: kernel(j + 1 - half - offset, cutoff, half)
    sum = Enum.sum(weights)
    Enum.map(weights, &(&1 / sum))
  end

  defp kernel(distance, cutoff, half) do
    window = 0.5 + 0.5 * :math.cos(:math.pi() * distance / half)
    x = :math.pi() * cutoff * distance
    sinc = if abs(x) < 1.0e-9, do: 1.0, else: :math.sin(x) / x
    if abs(distance) >= half, do: 0.0, else: cutoff * sinc * window
  end
end
