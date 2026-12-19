defmodule OpenPlaatoKeg.PourDetector do
  @moduledoc """
  Detects finished pours in a keg's pin updates, for last-pour notifications.

  A pour arrives as:

      is_pouring "255"   pour starts
      amount_left ...    weight changes while pouring
      is_pouring "0"     pour ends
      last_pour_string   "0.33L" (and/or last_pour "0.330"), the poured volume

  Small pours: the keg reports a volume of 0.00 for a sip or a splash it does
  not measure itself. When that happens, the weight decides: if the amount
  dropped by at least a few centilitres between the pour's start and now, that
  drop is the volume (see `@min_weight_drop`). Pressing on the scale lowers
  nothing for good, so it still does not count.

  Only a volume that follows a pour end counts: on (re)connect the keg resends
  its previous last-pour value without any pour.

  A pour must also lower the keg's amount by at least half the poured volume.
  Pressing on the scale, or a pouring flag that flickers on and off, makes the
  keg report a "pour" while the amount ends up (about) where it started. The
  drop may be reported shortly after the volume, so a volume without enough
  drop yet waits for later amount updates until the window closes. Amount and
  volume are in the keg's unit; beer is close enough to 1 kg/L for weight mode.
  Only right after connecting, before any amount is known, is a volume trusted
  as is.

  The detector keeps no state of its own: feed it decoded keg data, get back
  the finished pours. Each step of a pour is written to the log at info level,
  so real pours can be checked against the rules above.
  """
  require Logger

  # How long after the pour ends its volume and amount drop may arrive.
  @window_ms 30_000
  # The amount must drop by at least this share of the reported volume.
  @min_drop_share 0.5

  # The smallest pour (in millilitres of beer, about 1 g each) that counts when the keg
  # itself reports no volume, in the keg's unit: how much of that unit is one litre.
  @default_min_ml 30
  @unit_per_litre %{"litre" => 1.0, "kg" => 1.0, "lbs" => 2.20462, "gal" => 0.264172}

  @unit_labels %{"litre" => "L", "kg" => "kg", "lbs" => "lbs", "gal" => "gal"}

  defstruct keg_id: nil,
            min_ml: @default_min_ml,
            pouring?: false,
            amount: nil,
            amount_before: nil,
            ended_at: nil,
            # A volume waiting for the amount to confirm the drop: %{pour, deadline}
            pending: nil

  @type t :: %__MODULE__{}
  @type pour :: %{volume: float(), volume_text: String.t()}

  def new(keg_id \\ nil), do: %__MODULE__{keg_id: keg_id}

  @doc """
  Processes one decoded packet (a keyword list of keg properties).
  `unit` is the keg's beer_left_unit ("litre", "kg", ...), used to label a
  numeric last_pour. `min_ml` is the smallest weight drop, in millilitres, that
  counts as a pour when the keg reports no volume (0 = never go by weight).
  Returns `{detector, finished_pours}`.
  """
  @spec update(t(), keyword(), integer(), String.t() | nil) :: {t(), [pour()]}
  def update(%__MODULE__{} = detector, data, now_ms, unit, min_ml \\ @default_min_ml) do
    detector = %{detector | min_ml: min_ml}

    {detector, pours} =
      Enum.reduce(data, {expire(detector, now_ms), []}, fn {key, value}, {d, pours} ->
        case step(d, key, value, now_ms, unit) do
          {d, nil} -> {d, pours}
          {d, pour} -> {d, [pour | pours]}
        end
      end)

    {detector, Enum.reverse(pours)}
  end

  defp expire(%{pending: %{derived: true, deadline: deadline}} = d, now) when now > deadline do
    log(d, "skipped: no volume reported and the amount dropped only #{fmt(drop(d))}")
    %{d | pending: nil}
  end

  defp expire(%{pending: %{deadline: deadline, pour: pour}} = d, now) when now > deadline do
    log(
      d,
      "skipped #{pour.volume_text}: the amount dropped only #{fmt(drop(d))}, needs at least #{fmt(pour.volume * @min_drop_share)}"
    )

    %{d | pending: nil}
  end

  defp expire(d, _now), do: d

  defp step(d, :amount_left, value, _now, unit) do
    case parse_number(value) do
      nil ->
        {d, nil}

      amount ->
        d = %{d | amount: amount}

        case d.pending do
          %{derived: true} ->
            case weight_pour(d, unit) do
              nil -> {d, nil}
              pour -> {%{d | pending: nil}, pour}
            end

          %{pour: pour} ->
            if dropped_enough?(d, pour.volume) do
              log(
                d,
                "detected #{pour.volume_text}: amount now #{fmt(amount)} (drop #{fmt(drop(d))})"
              )

              {%{d | pending: nil}, pour}
            else
              {d, nil}
            end

          nil ->
            {d, nil}
        end
    end
  end

  defp step(d, :is_pouring, value, now, _unit) do
    pouring? = to_string(value) not in ["0", ""]

    cond do
      pouring? and not d.pouring? ->
        log(d, "started, amount #{fmt(d.amount)}")
        {%{d | pouring?: true, amount_before: d.amount, ended_at: nil, pending: nil}, nil}

      not pouring? and d.pouring? ->
        log(d, "ended, amount #{fmt(d.amount)}")
        {%{d | pouring?: false, ended_at: now}, nil}

      true ->
        {d, nil}
    end
  end

  defp step(d, key, value, now, unit) when key in [:last_pour_string, :last_pour] do
    with true <- awaiting_volume?(d, now),
         volume when is_float(volume) and volume > 0 <- parse_number(value) do
      # One pour per pour end: a second volume pin of the same pour is ignored.
      d = %{d | ended_at: nil}
      pour = %{volume: volume, volume_text: volume_text(key, value, volume, unit)}

      if dropped_enough?(d, volume) do
        log(
          d,
          "detected #{pour.volume_text} (#{key}=#{value}): amount #{fmt(d.amount_before)} → #{fmt(d.amount)} (drop #{fmt(drop(d))})"
        )

        {d, pour}
      else
        log(
          d,
          "#{pour.volume_text} reported (#{key}=#{value}), amount #{fmt(d.amount_before)} → #{fmt(d.amount)}: waiting up to #{div(@window_ms, 1000)} s for a drop of at least #{fmt(volume * @min_drop_share)}"
        )

        {%{d | pending: %{pour: pour, deadline: now + @window_ms}}, nil}
      end
    else
      false ->
        {d, nil}

      zero when is_float(zero) and zero <= 0 ->
        # The keg measured no volume: let the weight decide.
        d = %{d | ended_at: nil}

        cond do
          d.min_ml <= 0 ->
            log(d, "ignoring #{key}=#{value}: no volume")
            {d, nil}

          pour = weight_pour(d, unit) ->
            {d, pour}

          true ->
            log(d, "#{key}=#{value}: no volume, amount #{fmt(d.amount_before)} → #{fmt(d.amount)}: waiting up to #{div(@window_ms, 1000)} s for a drop of at least #{fmt(min_weight_drop(d.min_ml, unit))}")
            {%{d | pending: %{derived: true, deadline: now + @window_ms}}, nil}
        end

      _no_volume ->
        log(d, "ignoring #{key}=#{value}: no volume")
        {d, nil}
    end
  end

  defp step(d, _key, _value, _now, _unit), do: {d, nil}

  # A pour measured by the scale alone: the drop since the pour started.
  defp weight_pour(d, unit) do
    min = min_weight_drop(d.min_ml, unit)

    case drop(d) do
      drop when is_float(drop) and min > 0 and drop >= min ->
        text = String.trim("#{format(drop)} #{Map.get(@unit_labels, unit, unit || "")}")
        log(d, "detected #{text} from the weight alone: amount #{fmt(d.amount_before)} → #{fmt(d.amount)}")
        %{volume: drop, volume_text: text}

      _ ->
        nil
    end
  end

  defp min_weight_drop(min_ml, unit), do: min_ml / 1000 * Map.get(@unit_per_litre, unit, 1.0)

  defp awaiting_volume?(%{ended_at: nil}, _now), do: false
  defp awaiting_volume?(%{ended_at: ended_at}, now), do: now - ended_at <= @window_ms

  defp drop(%{amount_before: before, amount: now}) when is_float(before) and is_float(now),
    do: before - now

  defp drop(_d), do: nil

  defp fmt(nil), do: "unknown"
  defp fmt(number), do: :erlang.float_to_binary(number / 1, decimals: 3)

  defp log(d, message), do: Logger.info("Pour on keg #{d.keg_id}: #{message}")

  # No amount known before the pour (just connected): nothing to compare.
  defp dropped_enough?(%{amount_before: nil}, _volume), do: true

  defp dropped_enough?(%{amount_before: before, amount: now}, volume),
    do: before - now >= volume * @min_drop_share

  # "0.33L" from the keg already carries its unit; a numeric last_pour gets the keg's unit.
  defp volume_text(:last_pour_string, value, volume, unit) do
    case Regex.run(~r/[A-Za-z]+\s*$/, to_string(value)) do
      [suffix] -> "#{format(volume)} #{String.trim(suffix)}"
      nil -> volume_text(:last_pour, value, volume, unit)
    end
  end

  defp volume_text(:last_pour, _value, volume, unit) do
    String.trim("#{format(volume)} #{Map.get(@unit_labels, unit, unit || "")}")
  end

  defp format(volume), do: :erlang.float_to_binary(volume, decimals: 2)

  defp parse_number(value) do
    case Float.parse(to_string(value)) do
      {number, _} -> number
      :error -> nil
    end
  end
end
