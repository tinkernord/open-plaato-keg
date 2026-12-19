defmodule OpenPlaatoKeg.HttpRouter do
  use Plug.Router
  require Logger
  alias OpenPlaatoKeg.KegCommander
  alias OpenPlaatoKeg.Models.AirlockData
  alias OpenPlaatoKeg.Models.BeerDB
  alias OpenPlaatoKeg.Models.BeverageDB
  alias OpenPlaatoKeg.Models.DataLog
  alias OpenPlaatoKeg.Models.KegData
  alias OpenPlaatoKeg.Models.TransferScaleData
  alias OpenPlaatoKeg.WebSocketHandler

  plug(Plug.Static,
    at: "/",
    from: :open_plaato_keg
  )

  plug(Plug.Parsers,
    parsers: [:urlencoded, :json, :multipart],
    pass: ["*/*"],
    json_decoder: Poison,
    length: 10_000_000
  )

  plug(:match)
  plug(:dispatch)

  get "/" do
    target =
      if OpenPlaatoKeg.AppConfig.get(:home_page, "taplist") == "kegs",
        do: "/index.html",
        else: "/taplist.html"

    conn
    |> put_resp_header("location", target)
    |> send_resp(302, "")
  end

  # ============================================
  # Global App Config
  # ============================================

  get "api/config" do
    # The Grainfather login token grants access to the user's Grainfather account.
    json_response(conn, 200, Map.delete(OpenPlaatoKeg.AppConfig.all(), :grainfather_api_token))
  end

  get "api/config/home-page" do
    page = OpenPlaatoKeg.AppConfig.get(:home_page, "taplist")
    json_response(conn, 200, %{home_page: page})
  end

  post "api/config/home-page" do
    params = conn.body_params || %{}
    page = if params["home_page"] == "kegs", do: "kegs", else: "taplist"
    OpenPlaatoKeg.AppConfig.put(:home_page, page)
    json_response(conn, 200, %{status: "ok", home_page: page})
  end

  get "api/config/time-format" do
    format = OpenPlaatoKeg.AppConfig.get(:time_format, "12h")
    json_response(conn, 200, %{time_format: format})
  end

  post "api/config/time-format" do
    params = conn.body_params || %{}
    format = if params["time_format"] == "24h", do: "24h", else: "12h"
    OpenPlaatoKeg.AppConfig.put(:time_format, format)
    json_response(conn, 200, %{status: "ok", time_format: format})
  end

  post "api/config/airlock-enabled" do
    params = conn.body_params || %{}
    enabled = params["enabled"] in [true, "true", "1"]

    case OpenPlaatoKeg.AppConfig.put(:airlock_enabled, enabled) do
      :ok ->
        Logger.info("Airlock support #{if enabled, do: "enabled", else: "disabled"}", [])
        json_response(conn, 200, %{status: "ok", airlock_enabled: enabled, persisted: true})

      {:error, reason} ->
        # In-memory config is already updated; only the on-disk save failed.
        Logger.error("Failed to persist app config: #{inspect(reason)}", [])

        # Still report success to the client so the toggle works at runtime.
        json_response(conn, 200, %{
          status: "ok",
          airlock_enabled: enabled,
          persisted: false
        })
    end
  end

  # ============================================
  # Keg Data Endpoints
  # ============================================

  get "api/kegs/devices" do
    data = KegData.devices()

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Poison.encode!(data))
  end

  get "api/kegs/connected" do
    data = KegCommander.connected_kegs()

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Poison.encode!(data))
  end

  # Connection status for the offline badges: every keg, whether it's
  # connected, and when it last sent anything.
  get "api/kegs/status" do
    connected = MapSet.new(KegCommander.connected_kegs())
    connects = OpenPlaatoKeg.KegWatchdog.connects_last_24h()

    status =
      Enum.map(KegData.devices(), fn id ->
        keg = KegData.get(id)

        %{
          id: id,
          connected: MapSet.member?(connected, id),
          last_seen: keg[:last_seen],
          wifi_signal_strength: keg[:wifi_signal_strength],
          connections_24h: Map.get(connects, id, 0)
        }
      end)

    json_response(conn, 200, status)
  end

  get "api/kegs" do
    data = KegData.all()

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Poison.encode!(data))
  end

  get "api/kegs/:id" do
    case KegData.get(conn.params["id"]) do
      %{} = data when map_size(data) > 0 ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Poison.encode!(data))

      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(404, Poison.encode!(%{error: "not_found"}))
    end
  end

  # ============================================
  # Debug Commands
  # ============================================

  post "api/kegs/:id/temperature-offset" do
    keg_id = conn.params["id"]
    case numeric_value(conn) do
      {:ok, value} ->
        # Save to our local database so it persists across reconnects
        KegData.publish(keg_id, [{:temperature_offset, value}])

        case KegCommander.set_temperature_offset(keg_id, value) do
          :ok ->
            json_response(conn, 200, %{status: "ok", command: "temperature_offset", value: value})

          {:error, reason} ->
            json_response(conn, 503, %{error: reason})
        end

      :error ->
        json_response(conn, 400, %{error: "invalid_value"})
    end
  end

  post "api/kegs/:id/ota" do
    keg_id = conn.params["id"]
    params = conn.body_params || %{}

    url_param = Map.get(params, "url")
    path_param = Map.get(params, "path")

    url =
      cond do
        is_binary(url_param) and url_param != "" ->
          url_param

        is_binary(path_param) and path_param != "" ->
          scheme = if conn.scheme == :https, do: "https", else: "http"
          host = conn.host
          port = conn.port
          port_str = if port in [80, 443], do: "", else: ":#{port}"
          path =
            if String.starts_with?(path_param, "/"),
              do: path_param,
              else: "/" <> path_param

          "#{scheme}://#{host}#{port_str}#{path}"

        true ->
          nil
      end

    if is_nil(url) do
      json_response(conn, 400, %{error: "missing_url_or_path"})
    else
      # Manual OTA only. We just send the OTA command; device will decide
      # whether to download/flash. Wrong firmware can brick the scale.
      case KegCommander.send_internal_ota(keg_id, url) do
        :ok ->
          json_response(conn, 200, %{status: "ok"})

        {:error, reason} ->
          json_response(conn, 400, %{error: to_string(reason)})
      end
    end
  end

  post "api/kegs/:id/calibrate-known-weight" do
    keg_id = conn.params["id"]
    case numeric_value(conn) do
      {:ok, value} ->
        case KegCommander.calibrate_with_known_weight(keg_id, value) do
          :ok ->
            json_response(conn, 200, %{status: "ok", command: "known_weight_calibrate", value: value})

          {:error, reason} ->
            json_response(conn, 503, %{error: reason})
        end

      :error ->
        json_response(conn, 400, %{error: "invalid_value"})
    end
  end

  # ============================================
  # Keg Setup Commands
  # ============================================

  post "api/kegs/:id/tare" do
    keg_id = conn.params["id"]

    case KegCommander.tare(keg_id) do
      :ok -> json_response(conn, 200, %{status: "ok", command: "tare"})
      {:error, reason} -> json_response(conn, 503, %{error: reason})
    end
  end

  post "api/kegs/:id/tare-release" do
    keg_id = conn.params["id"]

    case KegCommander.tare_release(keg_id) do
      :ok -> json_response(conn, 200, %{status: "ok", command: "tare_release"})
      {:error, reason} -> json_response(conn, 503, %{error: reason})
    end
  end

  post "api/kegs/:id/empty-keg" do
    keg_id = conn.params["id"]

    case KegCommander.set_empty_keg(keg_id) do
      :ok -> json_response(conn, 200, %{status: "ok", command: "empty_keg"})
      {:error, reason} -> json_response(conn, 503, %{error: reason})
    end
  end

  post "api/kegs/:id/empty-keg-release" do
    keg_id = conn.params["id"]

    case KegCommander.set_empty_keg_release(keg_id) do
      :ok -> json_response(conn, 200, %{status: "ok", command: "empty_keg_release"})
      {:error, reason} -> json_response(conn, 503, %{error: reason})
    end
  end

  post "api/kegs/:id/reset-last-pour" do
    keg_id = conn.params["id"]

    KegData.publish(keg_id, [{:last_pour, "0"}])
    WebSocketHandler.publish(keg_id, [])

    json_response(conn, 200, %{status: "ok", command: "reset_last_pour"})
  end

  post "api/kegs/:id/empty-keg-weight" do
    keg_id = conn.params["id"]
    case numeric_value(conn) do
      {:ok, value} ->
        KegData.publish(keg_id, [{:empty_keg_weight, value}])

        case KegCommander.set_empty_keg_weight_value(keg_id, value) do
          :ok ->
            json_response(conn, 200, %{status: "ok", command: "empty_keg_weight", value: value})

          {:error, reason} ->
            json_response(conn, 503, %{error: reason})
        end

      :error ->
        json_response(conn, 400, %{error: "invalid_value"})
    end
  end

  post "api/kegs/:id/max-keg-volume" do
    keg_id = conn.params["id"]
    case numeric_value(conn) do
      {:ok, value} ->
        case KegCommander.set_max_keg_volume(keg_id, value) do
          :ok -> json_response(conn, 200, %{status: "ok", command: "max_keg_volume", value: value})
          {:error, reason} -> json_response(conn, 503, %{error: reason})
        end

      :error ->
        json_response(conn, 400, %{error: "invalid_value"})
    end
  end

  post "api/kegs/:id/label" do
    keg_id = conn.params["id"]
    value = (conn.body_params || %{})["value"] |> Kernel.to_string() |> String.trim()

    KegData.publish(keg_id, [{:my_label, value}])
    WebSocketHandler.publish(keg_id, [])

    json_response(conn, 200, %{status: "ok", command: "label", value: value})
  end

  post "api/kegs/:id/display-mode" do
    keg_id = conn.params["id"]

    value =
      (conn.body_params || %{})["value"]
      |> Kernel.to_string()
      |> String.trim()

    case value do
      v when v in ["weight_primary", "percent_primary"] ->
        KegData.publish(keg_id, [{:my_display_mode, v}])
        WebSocketHandler.publish(keg_id, [])

        json_response(conn, 200, %{status: "ok", command: "display_mode", value: v})

      _ ->
        json_response(conn, 400, %{error: "Invalid display mode"})
    end
  end

  post "api/kegs/order" do
    ordered_ids =
      case (conn.body_params || %{})["ordered_ids"] do
        ids when is_list(ids) -> ids
        _ -> []
      end

    if ordered_ids == [] do
      json_response(conn, 400, %{error: "ordered_ids must be a non-empty array"})
    else
      ordered_ids
      |> Enum.map(&Kernel.to_string/1)
      |> Enum.with_index()
      |> Enum.each(fn {keg_id, index} ->
        KegData.publish(keg_id, [{:my_sort_order, Integer.to_string(index)}])
        WebSocketHandler.publish(keg_id, [])
      end)

      json_response(conn, 200, %{status: "ok", ordered_ids: ordered_ids})
    end
  end

  # ============================================
  # Monitor Commands
  # ============================================

  # NOTE: Beer style and keg date are saved to custom properties (my_beer_style, my_keg_date)
  # in our local database. The hardware pins (64, 67) are also updated on the keg,
  # but there is no read feedback from those pins, so we store our own copy.

  post "api/kegs/:id/beer-style" do
    keg_id = conn.params["id"]
    %{"value" => value} = conn.body_params

    # Save to our local database
    KegData.publish(keg_id, [{:my_beer_style, value}])

    # Also send to keg hardware pin (no read feedback available)
    KegCommander.set_beer_style(keg_id, value)

    json_response(conn, 200, %{status: "ok", command: "beer_style", value: value})
  end

  post "api/kegs/:id/date" do
    keg_id = conn.params["id"]
    %{"value" => value} = conn.body_params

    # Save to our local database
    KegData.publish(keg_id, [{:my_keg_date, value}])

    # Also send to keg hardware pin (no read feedback available)
    KegCommander.set_date(keg_id, value)

    json_response(conn, 200, %{status: "ok", command: "date", value: value})
  end

  post "api/kegs/:id/og" do
    keg_id = conn.params["id"]
    %{"value" => value} = conn.body_params

    # Save to our local database only (no hardware pin for this)
    KegData.publish(keg_id, [{:my_og, value}])

    json_response(conn, 200, %{status: "ok", command: "og", value: value})
  end

  post "api/kegs/:id/fg" do
    keg_id = conn.params["id"]
    %{"value" => value} = conn.body_params

    # Save to our local database only (no hardware pin for this)
    KegData.publish(keg_id, [{:my_fg, value}])

    json_response(conn, 200, %{status: "ok", command: "fg", value: value})
  end

  post "api/kegs/:id/abv" do
    keg_id = conn.params["id"]
    %{"og" => og_str, "fg" => fg_str} = conn.body_params

    with {og, ""} <- Float.parse(og_str),
         {fg, ""} <- Float.parse(fg_str) do
      # Standard homebrewing ABV formula: (OG - FG) × 131.25
      abv = (og - fg) * 131.25
      abv_rounded = Float.round(abv, 2)

      # Save to our local database only (no hardware pin for this)
      KegData.publish(keg_id, [{:my_abv, "#{abv_rounded}"}])

      json_response(conn, 200, %{abv: abv_rounded})
    else
      _ ->
        json_response(conn, 400, %{error: "Invalid OG or FG format"})
    end
  end

  # ============================================
  # Delete a keg and all its stored data from DETS (e.g. decommissioned or phantom kegs).
  post "api/kegs/:id/delete" do
    keg_id = conn.params["id"]
    KegCommander.disconnect(keg_id)
    KegData.delete(keg_id)
    WebSocketHandler.broadcast_keg_removed(keg_id)
    Logger.info("Deleted keg #{keg_id} from DETS", [])
    json_response(conn, 200, %{status: "ok", deleted: keg_id})
  end

  # Airlock (fermentation) devices – separate from keg scales
  # ============================================

  get "api/airlocks" do
    data = AirlockData.all()

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Poison.encode!(data))
  end

  get "api/airlocks/:id" do
    id = conn.params["id"]
    data = AirlockData.get(id)

    if id in AirlockData.devices() do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Poison.encode!(data))
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(404, Poison.encode!(%{error: "not_found"}))
    end
  end

  # Submit temperature and/or bubbles per minute from an airlock device (id chosen by device/user).
  post "api/airlocks/:id/data" do
    airlock_id = conn.params["id"]
    params = conn.body_params || %{}

    temperature = parse_airlock_value(params["temperature"])
    bubbles_per_min = parse_airlock_value(params["bubbles_per_min"])

    cond do
      temperature == nil and bubbles_per_min == nil ->
        json_response(conn, 400, %{error: "At least one of temperature or bubbles_per_min is required"})

      true ->
        data =
          []
          |> maybe_append(:temperature, temperature)
          |> maybe_append(:bubbles_per_min, bubbles_per_min)

        AirlockData.publish(airlock_id, data)
        WebSocketHandler.publish_airlock(airlock_id, data)

        # Send to Grainfather/Brewfather if enabled (throttled to every 15 min by each module)
        OpenPlaatoKeg.Grainfather.maybe_send(airlock_id, temperature, bubbles_per_min)
        OpenPlaatoKeg.Brewfather.maybe_send(airlock_id, temperature, bubbles_per_min)

        log_data =
          %{"temperature" => temperature, "bubbles_per_min" => bubbles_per_min}
          |> Enum.reject(fn {_, v} -> v == nil end)
          |> Map.new()

        DataLog.log(:airlock, airlock_id, log_data)

        response =
          %{status: "ok", command: "airlock_data"}
          |> maybe_put_response("temperature", temperature)
          |> maybe_put_response("bubbles_per_min", bubbles_per_min)

        json_response(conn, 200, response)
    end
  end

  # Set airlock label (e.g. "Primary", "Secondary"). Configurable from setup page.
  post "api/airlocks/:id/label" do
    airlock_id = conn.params["id"]
    value = (conn.body_params || %{})["value"] |> Kernel.to_string() |> String.trim()

    AirlockData.publish(airlock_id, [{:label, value}])
    WebSocketHandler.publish_airlock(airlock_id, [{:label, value}])

    json_response(conn, 200, %{status: "ok", command: "airlock_label", value: value})
  end

  # Grainfather: enable/disable and options for sending this airlock's data to Grainfather web app (max every 15 min).
  post "api/airlocks/:id/grainfather" do
    airlock_id = conn.params["id"]
    params = conn.body_params || %{}

    enabled = params["enabled"] in [true, "true", "1"]
    unit = case params["unit"] do
      "fahrenheit" -> "fahrenheit"
      _ -> "celsius"
    end
    sg = params["specific_gravity"] |> parse_airlock_value() |> Kernel.||("1.0")
    url = (params["url"] || "") |> to_string() |> String.trim()

    data = [
      {:grainfather_enabled, to_string(enabled)},
      {:grainfather_unit, unit},
      {:grainfather_specific_gravity, sg},
      {:grainfather_url, url}
    ]

    AirlockData.publish(airlock_id, data)
    WebSocketHandler.publish_airlock(airlock_id, data)

    json_response(conn, 200, %{
      status: "ok",
      command: "grainfather",
      grainfather_enabled: enabled,
      grainfather_unit: unit,
      grainfather_specific_gravity: sg,
      grainfather_url: url
    })
  end

  # Brewfather: enable/disable and options for sending this airlock's data to Brewfather custom stream (max every 15 min).
  post "api/airlocks/:id/brewfather" do
    airlock_id = conn.params["id"]
    params = conn.body_params || %{}

    enabled = params["enabled"] in [true, "true", "1"]
    unit = case params["unit"] do
      "fahrenheit" -> "fahrenheit"
      _ -> "celsius"
    end
    sg = params["specific_gravity"] |> parse_airlock_value() |> Kernel.||("1.0")
    og = params["og"] |> parse_airlock_value()
    batch_volume = params["batch_volume"] |> parse_airlock_value()
    url = (params["url"] || "") |> to_string() |> String.trim()

    data =
      [
        {:brewfather_enabled, to_string(enabled)},
        {:brewfather_temp_unit, unit},
        {:brewfather_sg, sg},
        {:brewfather_url, url}
      ]
      |> then(fn d -> if og, do: [{:brewfather_og, og} | d], else: d end)
      |> then(fn d -> if batch_volume, do: [{:brewfather_batch_volume, batch_volume} | d], else: d end)

    AirlockData.publish(airlock_id, data)
    WebSocketHandler.publish_airlock(airlock_id, data)

    json_response(conn, 200, %{
      status: "ok",
      command: "brewfather",
      brewfather_enabled: enabled,
      brewfather_temp_unit: unit,
      brewfather_sg: sg,
      brewfather_og: og,
      brewfather_batch_volume: batch_volume,
      brewfather_url: url
    })
  end

  # ============================================
  # Settings Commands
  # ============================================

  post "api/kegs/:id/unit" do
    keg_id = conn.params["id"]
    %{"value" => value} = conn.body_params

    unit_pin =
      case value do
        v when v in ["metric", "1"] -> "1"
        v when v in ["us", "2"] -> "2"
        _ -> nil
      end

    result =
      case unit_pin do
        "1" -> KegCommander.set_unit_metric(keg_id)
        "2" -> KegCommander.set_unit_us(keg_id)
        nil -> {:error, :invalid_value}
      end

    if unit_pin do
      OpenPlaatoKeg.SettingsRestore.remember(keg_id, :unit, unit_pin)
      current = KegData.get(keg_id)
      measure_unit = to_string(current[:measure_unit] || "2")
      keg_mode = to_string(current[:keg_mode_c02_beer] || "1")

      KegData.publish(keg_id, [
        {:unit, unit_pin},
        {:beer_left_unit, derive_beer_left_unit(unit_pin, measure_unit, keg_mode)},
        {:temperature_unit, derive_temperature_unit(unit_pin)}
      ])

      WebSocketHandler.publish(keg_id, [])
    end

    case result do
      :ok -> json_response(conn, 200, %{status: "ok", command: "unit", value: value})
      {:error, reason} -> json_response(conn, 503, %{error: reason})
    end
  end

  post "api/kegs/:id/measure-unit" do
    keg_id = conn.params["id"]
    %{"value" => value} = conn.body_params

    measure_pin =
      case value do
        v when v in ["weight", "1"] -> "1"
        v when v in ["volume", "2"] -> "2"
        _ -> nil
      end

    result =
      case measure_pin do
        "1" -> KegCommander.set_measure_unit_weight(keg_id)
        "2" -> KegCommander.set_measure_unit_volume(keg_id)
        nil -> {:error, :invalid_value}
      end

    if measure_pin do
      OpenPlaatoKeg.SettingsRestore.remember(keg_id, :measure_unit, measure_pin)
      current = KegData.get(keg_id)
      unit = to_string(current[:unit] || "1")
      keg_mode = to_string(current[:keg_mode_c02_beer] || "1")

      KegData.publish(keg_id, [
        {:measure_unit, measure_pin},
        {:beer_left_unit, derive_beer_left_unit(unit, measure_pin, keg_mode)}
      ])

      WebSocketHandler.publish(keg_id, [])
    end

    case result do
      :ok -> json_response(conn, 200, %{status: "ok", command: "measure_unit", value: value})
      {:error, reason} -> json_response(conn, 503, %{error: reason})
    end
  end

  post "api/kegs/:id/keg-mode" do
    keg_id = conn.params["id"]
    %{"value" => value} = conn.body_params

    {result, mode_pin} =
      case value do
        v when v in ["beer", "1"] -> {KegCommander.set_keg_mode_beer(keg_id), "1"}
        v when v in ["co2", "2"]  -> {KegCommander.set_keg_mode_co2(keg_id), "2"}
        _ -> {{:error, :invalid_value}, nil}
      end

    if mode_pin do
      OpenPlaatoKeg.SettingsRestore.remember(keg_id, :keg_mode, mode_pin)
      current = KegData.get(keg_id)
      unit = to_string(current[:unit] || "1")
      measure_unit = to_string(current[:measure_unit] || "2")

      KegData.publish(keg_id, [
        {:keg_mode_c02_beer, mode_pin},
        {:beer_left_unit, derive_beer_left_unit(unit, measure_unit, mode_pin)}
      ])

      WebSocketHandler.publish(keg_id, [])
    end

    case result do
      :ok -> json_response(conn, 200, %{status: "ok", command: "keg_mode", value: value})
      {:error, reason} -> json_response(conn, 503, %{error: reason})
    end
  end

  post "api/kegs/:id/co2-capacity" do
    keg_id = conn.params["id"]
    %{"value" => value} = conn.body_params

    capacity =
      cond do
        is_number(value) -> to_string(value)
        is_binary(value) ->
          case Float.parse(value) do
            {_, ""} -> value
            _ -> nil
          end
        true -> nil
      end

    if capacity do
      KegData.publish(keg_id, [{:my_co2_capacity, capacity}])
      json_response(conn, 200, %{status: "ok", co2_capacity: capacity})
    else
      json_response(conn, 400, %{error: "value must be a number"})
    end
  end

  post "api/kegs/:id/sensitivity" do
    keg_id = conn.params["id"]
    level =
      case (conn.body_params || %{})["value"] do
        v when v in ["very_low", "1", 1] -> 1
        v when v in ["low", "2", 2] -> 2
        v when v in ["medium", "3", 3] -> 3
        v when v in ["high", "4", 4] -> 4
        _ -> nil
      end

    case level && KegCommander.set_sensitivity(keg_id, level) do
      nil -> json_response(conn, 400, %{error: "invalid_value"})
      :ok -> json_response(conn, 200, %{status: "ok", command: "sensitivity", value: level})
      {:error, reason} -> json_response(conn, 503, %{error: reason})
    end
  end

  # ============================================
  # Tap List (beer.db)
  # ============================================

  get "api/taps" do
    json_response(conn, 200, BeerDB.all_taps())
  end

  get "api/taps/:id" do
    case BeerDB.get_tap(conn.params["id"]) do
      nil -> json_response(conn, 404, %{error: "not_found"})
      tap -> json_response(conn, 200, tap)
    end
  end

  post "api/taps/:id" do
    id = conn.params["id"]
    p = conn.body_params || %{}

    raw_device_id = to_string(p["device_id"] || "") |> String.trim() |> String.slice(0, 6)

    data = %{
      tap_number: parse_int_or_nil(p["tap_number"]),
      # Optional display name for the tap itself ("Keezer left"); the number still sets the order.
      tap_name: to_string(p["tap_name"] || "") |> String.trim() |> String.slice(0, 60),
      name: to_string(p["name"] || ""),
      brewery: to_string(p["brewery"] || ""),
      style: to_string(p["style"] || ""),
      abv: to_string(p["abv"] || ""),
      ibu: to_string(p["ibu"] || ""),
      color: to_string(p["color"] || "#c9a849"),
      description: to_string(p["description"] || ""),
      tasting_notes: to_string(p["tasting_notes"] || ""),
      expiration_date: to_string(p["expiration_date"] || ""),
      keg_id: nilify_empty(p["keg_id"]),
      handle_image: nilify_empty(p["handle_image"]),
      device_id: nilify_empty(raw_device_id)
    }

    BeerDB.put_tap(id, data)
    json_response(conn, 200, %{status: "ok", id: id})
  end

  post "api/taps/:id/delete" do
    BeerDB.delete_tap(conn.params["id"])
    json_response(conn, 200, %{status: "ok"})
  end

  # ============================================
  # open-tap ESP32 endpoint
  # GET /get_keg/:device_id
  # Returns tap + live keg data in open-tap JSON format.
  # Weights are in KG (floats); logo_url points to the handle image.
  # device_id is up to 6 chars (configured in ESP32 NVS).
  # ============================================

  get "get_keg/:device_id" do
    device_id = conn.params["device_id"]

    tap =
      BeerDB.all_taps()
      |> Enum.find(fn t ->
        did = Map.get(t, :device_id) || Map.get(t, "device_id")
        did && String.downcase(to_string(did)) == String.downcase(device_id)
      end)

    case tap do
      nil ->
        json_response(conn, 404, %{error: "no tap configured for device_id '#{device_id}'"})

      tap ->
        keg_id = Map.get(tap, :keg_id) || Map.get(tap, "keg_id")
        keg = if keg_id, do: KegData.get(keg_id), else: %{}

        # max_keg_volume is the total full weight in kg (Plaato pin 76)
        keg_capacity_kg =
          case keg[:max_keg_volume] || keg["max_keg_volume"] do
            nil -> nil
            v -> parse_float_or_nil(v)
          end

        # empty_keg_weight is the tare/empty weight in kg (Plaato pin 62)
        empty_keg_weight_kg =
          case keg[:empty_keg_weight] || keg["empty_keg_weight"] do
            nil -> nil
            v -> parse_float_or_nil(v)
          end

        # current_weight: always total weight in kg so open-tap can compute beer left =
        # current_weight - empty_keg_weight. Uses weight_raw when valid (then + empty to get
        # total, since scale often reports net); else fallback = empty + amount_left in kg.
        current_weight_kg =
          compute_get_keg_current_weight(
            keg[:weight_raw] || keg["weight_raw"],
            keg,
            empty_keg_weight_kg
          )

        handle_image = Map.get(tap, :handle_image) || Map.get(tap, "handle_image")

        logo_url =
          if handle_image && handle_image != "" do
            scheme = if conn.scheme == :https, do: "https", else: "http"
            host = conn.host
            port = conn.port
            port_str = if port in [80, 443], do: "", else: ":#{port}"
            "#{scheme}://#{host}#{port_str}/uploads/tap-handles/#{URI.encode(handle_image)}"
          else
            nil
          end

        beer_name = Map.get(tap, :name) || Map.get(tap, "name") || ""
        brewery = Map.get(tap, :brewery) || Map.get(tap, "brewery") || ""

        description =
          [Map.get(tap, :description) || Map.get(tap, "description"),
           Map.get(tap, :tasting_notes) || Map.get(tap, "tasting_notes")]
          |> Enum.reject(&(is_nil(&1) || &1 == ""))
          |> Enum.join(" | ")

        full_name = if brewery != "", do: "#{beer_name} - #{brewery}", else: beer_name

        json_response(conn, 200, %{
          id: device_id,
          name: full_name,
          description: description,
          logo_url: logo_url,
          keg_capacity: round_kg(keg_capacity_kg),
          empty_keg_weight: round_kg(empty_keg_weight_kg),
          current_weight: round_kg(current_weight_kg),
          keg_id: keg_id
        })
    end
  end

  # ============================================
  # Tap Handle Images
  # ============================================

  get "api/tap-handles" do
    json_response(conn, 200, BeerDB.all_handles())
  end

  # Serve uploaded handle images from the persistent data directory
  get "uploads/tap-handles/:filename" do
    filename = conn.params["filename"]

    if Regex.match?(~r/^[a-zA-Z0-9_\-]+\.jpg$/i, filename) do
      path = Path.join(OpenPlaatoKeg.tap_handle_dir(), filename)

      if File.exists?(path) do
        conn
        |> put_resp_content_type("image/jpeg")
        |> send_resp(200, File.read!(path))
      else
        json_response(conn, 404, %{error: "not_found"})
      end
    else
      json_response(conn, 400, %{error: "invalid_filename"})
    end
  end

  post "api/tap-handles/upload" do
    case conn.params["image"] do
      %Plug.Upload{filename: original_name, path: temp_path} ->
        fname_lower = String.downcase(original_name)

        cond do
          not String.ends_with?(fname_lower, ".jpg") ->
            json_response(conn, 400, %{error: "Only .jpg files are allowed"})

          true ->
            content = File.read!(temp_path)

            case jpeg_dimensions(content) do
              {200, 200} ->
                safe_name = sanitize_filename(fname_lower)
                dest = Path.join(OpenPlaatoKeg.tap_handle_dir(), safe_name)
                File.cp!(temp_path, dest)
                BeerDB.put_handle(safe_name, %{uploaded_at: DateTime.utc_now() |> to_string()})
                json_response(conn, 200, %{status: "ok", filename: safe_name})

              {w, h} ->
                json_response(conn, 400, %{error: "Image must be exactly 200×200 px (got #{w}×#{h})"})

              nil ->
                json_response(conn, 400, %{error: "Could not read JPEG dimensions — ensure file is a valid JPEG"})
            end
        end

      _ ->
        json_response(conn, 400, %{error: "No image file provided (field name must be 'image')"})
    end
  end

  post "api/tap-handles/:filename/delete" do
    filename = conn.params["filename"]

    if Regex.match?(~r/^[a-zA-Z0-9_\-]+\.jpg$/i, filename) do
      File.rm(Path.join(OpenPlaatoKeg.tap_handle_dir(), filename))
      BeerDB.delete_handle(filename)
      json_response(conn, 200, %{status: "ok"})
    else
      json_response(conn, 400, %{error: "invalid_filename"})
    end
  end

  # ============================================
  # Beverage Library
  # ============================================

  get "api/beverages" do
    json_response(conn, 200, BeverageDB.all())
  end

  get "api/beverages/:id" do
    case BeverageDB.get(conn.params["id"]) do
      nil -> json_response(conn, 404, %{error: "not_found"})
      bev -> json_response(conn, 200, bev)
    end
  end

  post "api/beverages/:id" do
    id = conn.params["id"]
    p = conn.body_params || %{}

    og_str = to_string(p["og"] || "") |> String.trim()
    fg_str = to_string(p["fg"] || "") |> String.trim()
    sg_str = to_string(p["sg"] || "") |> String.trim()
    # Some users might provide "sg" instead of "fg" (FG = final gravity).
    fg_input_str = if fg_str != "", do: fg_str, else: sg_str

    abv_str = to_string(p["abv"] || "") |> String.trim()
    computed_abv_str =
      if String.trim(abv_str) == "" do
        with {og, ""} <- Float.parse(og_str),
             {fg, ""} <- Float.parse(fg_input_str) do
          abv = (og - fg) * 131.25
          "#{Float.round(abv, 2)}"
        else
          _ -> ""
        end
      else
        ""
      end

    data = %{
      name:                to_string(p["name"] || ""),
      brewery:             to_string(p["brewery"] || ""),
      style:               to_string(p["style"] || ""),
      abv:                 (if computed_abv_str != "", do: computed_abv_str, else: abv_str),
      ibu:                 to_string(p["ibu"] || ""),
      color:               to_string(p["color"] || "#c9a849"),
      description:         to_string(p["description"] || ""),
      tasting_notes:       to_string(p["tasting_notes"] || ""),
      og:                  og_str,
      fg:                  fg_input_str,
      srm:                 to_string(p["srm"] || ""),
      source:              to_string(p["source"] || "manual"),
      brewfather_batch_id: to_string(p["brewfather_batch_id"] || ""),
      created_at:          to_string(p["created_at"] || DateTime.utc_now())
    }

    BeverageDB.put(id, data)
    json_response(conn, 200, %{status: "ok", id: id})
  end

  post "api/beverages/:id/delete" do
    BeverageDB.delete(conn.params["id"])
    json_response(conn, 200, %{status: "ok"})
  end

  # ============================================
  # BeerXML file import (Grainfather, Brewfather, BeerSmith, ...)
  # ============================================

  post "api/beerxml/import" do
    with :ok <- require_same_origin(conn),
         %{"file" => %Plug.Upload{path: path}} <- conn.body_params,
         {:ok, xml} <- File.read(path),
         {:ok, beverages} <- OpenPlaatoKeg.BeerXml.parse(xml) do
      created_at = to_string(DateTime.utc_now())

      imported =
        Enum.map(beverages, fn bev ->
          id = BeverageDB.generate_id()
          BeverageDB.put(id, Map.put(bev, :created_at, created_at))
          %{id: id, name: bev.name}
        end)

      json_response(conn, 200, %{status: "ok", imported: imported})
    else
      {:error, :cross_site} -> json_response(conn, 403, %{error: "cross_site_request"})
      {:error, reason} when is_binary(reason) -> json_response(conn, 400, %{error: reason})
      {:error, _file_error} -> json_response(conn, 400, %{error: "unreadable_file"})
      _ -> json_response(conn, 400, %{error: "no_file"})
    end
  end

  # ============================================
  # Brewfather API credentials + batch import
  # ============================================

  get "api/config/brewfather" do
    user_id = OpenPlaatoKeg.AppConfig.get(:brewfather_user_id, "")
    configured = is_binary(user_id) && user_id != ""
    json_response(conn, 200, %{configured: configured})
  end

  post "api/config/brewfather" do
    p = conn.body_params || %{}
    user_id = to_string(p["user_id"] || "") |> String.trim()
    api_key  = to_string(p["api_key"] || "") |> String.trim()

    OpenPlaatoKeg.AppConfig.put(:brewfather_user_id, user_id)
    OpenPlaatoKeg.AppConfig.put(:brewfather_api_key, api_key)

    json_response(conn, 200, %{status: "ok", configured: user_id != ""})
  end

  get "api/brewfather/batches" do
    user_id = OpenPlaatoKeg.AppConfig.get(:brewfather_user_id, "")
    api_key  = OpenPlaatoKeg.AppConfig.get(:brewfather_api_key, "")

    if user_id == "" || api_key == "" do
      json_response(conn, 400, %{error: "no_credentials"})
    else
      case OpenPlaatoKeg.BrewfatherApi.fetch_batches(user_id, api_key) do
        {:ok, batches} ->
          simplified = Enum.map(batches, fn b ->
            %{
              id:     b["_id"],
              name:   "#{b["name"] || ""} ##{b["batchNo"] || ""} - #{get_in(b, ["recipe", "name"]) || ""}",
              style:  get_in(b, ["recipe", "style", "name"]) || "",
              abv:    b["measuredAbv"] || b["estimatedAbv"],
              status: b["status"] || ""
            }
          end)
          json_response(conn, 200, simplified)

        {:error, reason} ->
          json_response(conn, 502, %{error: reason})
      end
    end
  end

  post "api/brewfather/import/:batch_id" do
    batch_id = conn.params["batch_id"]
    user_id  = OpenPlaatoKeg.AppConfig.get(:brewfather_user_id, "")
    api_key  = OpenPlaatoKeg.AppConfig.get(:brewfather_api_key, "")

    if user_id == "" || api_key == "" do
      json_response(conn, 400, %{error: "no_credentials"})
    else
      case OpenPlaatoKeg.BrewfatherApi.fetch_batches(user_id, api_key) do
        {:ok, batches} ->
          case Enum.find(batches, fn b -> b["_id"] == batch_id end) do
            nil ->
              json_response(conn, 404, %{error: "batch_not_found"})

            batch ->
              bev_data =
                batch
                |> OpenPlaatoKeg.BrewfatherApi.batch_to_beverage()
                |> Map.put(:created_at, to_string(DateTime.utc_now()))

              new_id = BeverageDB.generate_id()
              BeverageDB.put(new_id, bev_data)
              json_response(conn, 200, %{status: "ok", id: new_id})
          end

        {:error, reason} ->
          json_response(conn, 502, %{error: reason})
      end
    end
  end

  # ============================================
  # Grainfather login + recipe / brew session import
  # Only the login token is stored, never the password.
  # ============================================

  get "api/config/grainfather" do
    token = OpenPlaatoKeg.AppConfig.get(:grainfather_api_token, "")

    json_response(conn, 200, %{
      connected: is_binary(token) && token != "",
      name: OpenPlaatoKeg.AppConfig.get(:grainfather_user_name, "")
    })
  end

  post "api/config/grainfather" do
    p = conn.body_params || %{}
    email = to_string(p["email"] || "") |> String.trim()
    password = to_string(p["password"] || "")

    cond do
      require_same_origin(conn) != :ok ->
        json_response(conn, 403, %{error: "cross_site_request"})

      email == "" || password == "" ->
        json_response(conn, 400, %{error: "missing_credentials"})

      true ->
        case OpenPlaatoKeg.GrainfatherApi.login(email, password) do
          {:ok, %{token: token, name: name}} ->
            OpenPlaatoKeg.AppConfig.put(:grainfather_api_token, token)
            OpenPlaatoKeg.AppConfig.put(:grainfather_user_name, name)
            json_response(conn, 200, %{connected: true, name: name})

          {:error, "invalid_credentials"} ->
            json_response(conn, 401, %{error: "invalid_credentials"})

          {:error, reason} ->
            json_response(conn, 502, %{error: reason})
        end
    end
  end

  post "api/config/grainfather/disconnect" do
    if require_same_origin(conn) == :ok do
      OpenPlaatoKeg.AppConfig.put(:grainfather_api_token, "")
      OpenPlaatoKeg.AppConfig.put(:grainfather_user_name, "")
      json_response(conn, 200, %{connected: false})
    else
      json_response(conn, 403, %{error: "cross_site_request"})
    end
  end

  get "api/grainfather/brew-sessions" do
    with_grainfather_token(conn, :read, fn token ->
      with {:ok, sessions} <- OpenPlaatoKeg.GrainfatherApi.list_brew_sessions(token) do
        {:ok, Enum.map(sessions, &OpenPlaatoKeg.GrainfatherApi.session_summary/1)}
      end
    end)
  end

  get "api/grainfather/recipes" do
    with_grainfather_token(conn, :read, fn token ->
      with {:ok, recipes} <- OpenPlaatoKeg.GrainfatherApi.list_recipes(token) do
        {:ok, Enum.map(recipes, &OpenPlaatoKeg.GrainfatherApi.recipe_summary/1)}
      end
    end)
  end

  post "api/grainfather/import/recipe/:recipe_id" do
    recipe_id = conn.params["recipe_id"]

    with_grainfather_token(conn, :write, fn token ->
      with {:ok, recipe} <- OpenPlaatoKeg.GrainfatherApi.get_recipe(token, recipe_id) do
        {:ok, store_imported_beverage(OpenPlaatoKeg.GrainfatherApi.recipe_to_beverage(recipe))}
      end
    end)
  end

  post "api/grainfather/import/brew-session/:recipe_id/:session_id" do
    %{"recipe_id" => recipe_id, "session_id" => session_id} = conn.params

    with_grainfather_token(conn, :write, fn token ->
      with {:ok, session} <- OpenPlaatoKeg.GrainfatherApi.get_brew_session(token, recipe_id, session_id),
           {:ok, recipe} <- OpenPlaatoKeg.GrainfatherApi.get_recipe(token, recipe_id) do
        beverage = OpenPlaatoKeg.GrainfatherApi.brew_session_to_beverage(session, recipe)
        {:ok, store_imported_beverage(beverage)}
      end
    end)
  end

  # ============================================
  # Watchtower / Software Update
  # ============================================

  get "api/config/watchtower" do
    {url, token} = OpenPlaatoKeg.Updater.settings()
    json_response(conn, 200, %{url: url, has_token: token != ""})
  end

  post "api/config/watchtower" do
    p = conn.body_params || %{}
    url = to_string(p["url"] || "") |> String.trim()
    # An empty token keeps the saved one (the page never shows it).
    token =
      case to_string(p["token"] || "") |> String.trim() do
        "" -> OpenPlaatoKeg.AppConfig.get(:watchtower_token, "")
        new -> new
      end

    cond do
      require_same_origin(conn) != :ok ->
        json_response(conn, 403, %{error: "cross_site_request"})

      url != "" and not String.starts_with?(url, ["http://", "https://"]) ->
        json_response(conn, 400, %{error: "invalid_url"})

      true ->
        OpenPlaatoKeg.AppConfig.put(:watchtower_url, url)
        OpenPlaatoKeg.AppConfig.put(:watchtower_token, token)
        json_response(conn, 200, %{status: "ok", url: url, has_token: token != ""})
    end
  end

  # Saves a backup, then asks Watchtower to pull the newest image and restart
  # this server (see OpenPlaatoKeg.Updater). The browser then waits for the
  # server to come back.
  post "api/system/update" do
    with :ok <- require_same_origin(conn),
         {:ok, backup} <- OpenPlaatoKeg.Updater.trigger() do
      json_response(conn, 200, %{status: "ok", backup: backup})
    else
      {:error, :cross_site} -> json_response(conn, 403, %{error: "cross_site_request"})
      {:error, "not_configured"} -> json_response(conn, 400, %{error: "not_configured"})
      {:error, reason} -> json_response(conn, 502, %{error: reason})
    end
  end

  # ── Update notification ──────────────────────────────────────────────

  get "api/update/status" do
    json_response(conn, 200, Map.put(OpenPlaatoKeg.UpdateChecker.status(), :notify, OpenPlaatoKeg.Notifications.enabled?("update_available")))
  end

  post "api/update/check" do
    if require_same_origin(conn) == :ok do
      json_response(conn, 200, OpenPlaatoKeg.UpdateChecker.check_now())
    else
      json_response(conn, 403, %{error: "cross_site_request"})
    end
  end

  # {"check": true | false}: the daily check for new releases
  post "api/update/settings" do
    with :ok <- require_same_origin(conn),
         check when is_boolean(check) <- (conn.body_params || %{})["check"] do
      OpenPlaatoKeg.AppConfig.put(:update_check, check)
      json_response(conn, 200, %{check_enabled: check})
    else
      {:error, :cross_site} -> json_response(conn, 403, %{error: "cross_site_request"})
      _ -> json_response(conn, 400, %{error: "invalid_value"})
    end
  end

  # ============================================
  # Theme & Dashboard Setup
  # ============================================

  get "/theme.css" do
    theme = OpenPlaatoKeg.AppConfig.get(:theme, %{})
    css = build_theme_css(theme)

    conn
    |> put_resp_content_type("text/css")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(200, css)
  end

  get "api/config/theme" do
    json_response(conn, 200, OpenPlaatoKeg.AppConfig.get(:theme, %{}))
  end

  post "api/config/theme" do
    p = conn.body_params || %{}

    theme =
      Map.take(p, [
        "accent_color",
        "bg_color",
        "card_bg",
        "text_color",
        "font_family",
        "taplist_title_font",
        "taplist_body_font",
        "bg_image",
        "bg_opacity",
        "taplist_title"
      ])
      |> normalize_taplist_title()

    OpenPlaatoKeg.AppConfig.put(:theme, theme)
    json_response(conn, 200, %{status: "ok", theme: theme})
  end

  get "uploads/background" do
    path = Path.join(OpenPlaatoKeg.tap_handle_dir(), "background")

    if File.exists?(path) do
      content = File.read!(path)
      content_type = detect_bg_image_type(content)

      conn
      |> put_resp_content_type(content_type)
      |> send_resp(200, content)
    else
      json_response(conn, 404, %{error: "no_background_image"})
    end
  end

  post "api/uploads/background" do
    case conn.params["image"] do
      %Plug.Upload{path: temp_path, content_type: ct} ->
        allowed = ["image/jpeg", "image/jpg", "image/png", "image/webp", "image/gif"]

        if ct in allowed do
          content = File.read!(temp_path)
          dest = Path.join(OpenPlaatoKeg.tap_handle_dir(), "background")
          File.write!(dest, content)
          json_response(conn, 200, %{status: "ok", url: "/uploads/background"})
        else
          json_response(conn, 400, %{error: "unsupported image type, use jpg/png/webp/gif"})
        end

      _ ->
        json_response(conn, 400, %{error: "No image file provided (field name must be 'image')"})
    end
  end

  delete "api/uploads/background" do
    path = Path.join(OpenPlaatoKeg.tap_handle_dir(), "background")
    File.rm(path)
    json_response(conn, 200, %{status: "ok"})
  end

  # ============================================
  # Notifications (pop-ups in the web UI); every kind is off by default
  # ============================================

  get "api/config/notifications" do
    json_response(conn, 200, OpenPlaatoKeg.Notifications.settings())
  end

  post "api/config/notifications" do
    if require_same_origin(conn) == :ok do
      json_response(conn, 200, OpenPlaatoKeg.Notifications.update_settings(conn.body_params || %{}))
    else
      json_response(conn, 403, %{error: "cross_site_request"})
    end
  end

  # The smallest pour (ml) that counts when the keg reports no volume of its own.
  # Stored in millilitres; the page shows it in the unit of the scale (ml, g, fl oz or oz).
  get "api/config/pours" do
    json_response(conn, 200, %{min_pour_ml: OpenPlaatoKeg.AppConfig.get(:min_pour_ml, 30)})
  end

  post "api/config/pours" do
    with :ok <- require_same_origin(conn),
         ml when is_integer(ml) and ml >= 0 and ml <= 500 <- (conn.body_params || %{})["min_pour_ml"] do
      OpenPlaatoKeg.AppConfig.put(:min_pour_ml, ml)
      json_response(conn, 200, %{min_pour_ml: ml})
    else
      {:error, _} -> json_response(conn, 403, %{error: "cross_site_request"})
      _ -> json_response(conn, 400, %{error: "min_pour_ml must be a whole number from 0 to 500"})
    end
  end

  post "api/notifications/test" do
    if require_same_origin(conn) == :ok do
      OpenPlaatoKeg.Notifications.send_test()
      json_response(conn, 200, %{status: "ok"})
    else
      json_response(conn, 403, %{error: "cross_site_request"})
    end
  end

  # ============================================
  # Backup: export / import the whole setup (OpenPlaatoKeg.Backup)
  # POST (not GET) with X-Requested-With, so neither can be triggered from
  # another web page.
  # ============================================

  post "api/backup/export" do
    if require_same_origin(conn) == :ok do
      include_secrets = (conn.body_params || %{})["include_secrets"] in [true, "true"]
      backup = Poison.encode!(OpenPlaatoKeg.Backup.export(include_secrets: include_secrets))
      date = Date.utc_today() |> Date.to_iso8601()

      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("content-disposition", ~s(attachment; filename="open-plaato-keg-backup-#{date}.json"))
      |> send_resp(200, backup)
    else
      json_response(conn, 403, %{error: "cross_site_request"})
    end
  end

  # multipart: "file" (the backup), "mode" = "preview" (default) or "apply"
  post "api/backup/import" do
    apply? = (conn.body_params || %{})["mode"] == "apply"

    with :ok <- require_same_origin(conn),
         %{"file" => %Plug.Upload{path: path}} <- conn.body_params,
         {:ok, json} <- File.read(path),
         {:ok, summary} <- OpenPlaatoKeg.Backup.import(json, apply: apply?) do
      json_response(conn, 200, Map.put(summary, :applied, apply?))
    else
      {:error, :cross_site} -> json_response(conn, 403, %{error: "cross_site_request"})
      {:error, reason} when is_binary(reason) -> json_response(conn, 400, %{error: reason})
      _ -> json_response(conn, 400, %{error: "no_file"})
    end
  end

  # ============================================
  # QR code sign (/qr.html)
  # ============================================

  # QR code (SVG) for a web address — only http(s) URLs, so the endpoint can't
  # be used to render arbitrary content.
  get "api/qr.svg" do
    text = to_string(conn.query_params["text"] || "")

    if text =~ ~r{\Ahttps?://[^\s<>"]+\z} and byte_size(text) <= 300 do
      svg = text |> EQRCode.encode() |> EQRCode.svg(viewbox: true)

      conn
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_content_type("image/svg+xml", nil)
      |> send_resp(200, svg)
    else
      json_response(conn, 400, %{error: "invalid_url"})
    end
  end

  # The server's addresses on the local network (IPv4, no loopback), so a QR
  # code made from a page opened as http://localhost still works for phones.
  get "api/server/addresses" do
    port = OpenPlaatoKeg.http_listener_config()[:port]

    addresses =
      case :inet.getifaddrs() do
        {:ok, interfaces} ->
          for {_name, opts} <- interfaces,
              {:addr, {a, b, c, d} = ip} <- opts,
              ip != {127, 0, 0, 1},
              uniq: true,
              do: "http://#{a}.#{b}.#{c}.#{d}:#{port}"

        _ ->
          []
      end

    json_response(conn, 200, %{addresses: addresses})
  end

  # Custom logo shown left of the tap list title instead of the beer glass.
  # The file content must be a PNG/JPEG/WebP/GIF image (checked by its magic
  # bytes, not the browser's content type); SVG is refused because it can
  # carry script.

  get "uploads/logo" do
    with {:ok, content} <- File.read(logo_path()),
         type when type != "application/octet-stream" <- detect_bg_image_type(content) do
      conn
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_content_type(type, nil)
      |> send_resp(200, content)
    else
      _ -> json_response(conn, 404, %{error: "no_logo"})
    end
  end

  post "api/uploads/logo" do
    with :ok <- require_same_origin(conn),
         {:ok, path} <- uploaded_file(conn.params["image"]),
         {:ok, content} <- read_logo_upload(path) do
      File.mkdir_p!(OpenPlaatoKeg.tap_handle_dir())
      File.write!(logo_path(), content)
      json_response(conn, 200, %{status: "ok", url: "/uploads/logo"})
    else
      {:error, :cross_site} -> json_response(conn, 403, %{error: "cross_site_request"})
      {:error, reason} -> json_response(conn, 400, %{error: reason})
    end
  end

  delete "api/uploads/logo" do
    if require_same_origin(conn) == :ok do
      File.rm(logo_path())
      json_response(conn, 200, %{status: "ok"})
    else
      json_response(conn, 403, %{error: "cross_site_request"})
    end
  end

  # ============================================
  # Other Endpoints
  # ============================================

  get "/api/metrics" do
    conn
    |> put_resp_content_type(:prometheus_text_format.content_type())
    |> send_resp(200, OpenPlaatoKeg.Metrics.scrape_data())
  end

  get "/ws" do
    conn
    |> WebSockAdapter.upgrade(OpenPlaatoKeg.WebSocketHandler, [], timeout: :infinity)
    |> halt()
  end

  get "/api/alive" do
    json_response(conn, 200, %{
      status: "ok",
      version: OpenPlaatoKeg.Version.current(),
      source_url: OpenPlaatoKeg.Version.source_url()
    })
  end

  # ============================================
  # Transfer Scale Endpoints
  # ============================================

  get "api/transfer-scales" do
    data = TransferScaleData.all()
    json_response(conn, 200, data)
  end

  get "api/transfer-scales/:id" do
    id = conn.params["id"]
    data = TransferScaleData.get(id)

    if id in TransferScaleData.devices() do
      json_response(conn, 200, data)
    else
      json_response(conn, 404, %{error: "not_found"})
    end
  end

  post "api/transfer-scales/:id/data" do
    scale_id = conn.params["id"]
    params = conn.body_params || %{}

    case parse_transfer_scale_float(params["raw_weight"]) do
      nil ->
        json_response(conn, 400, %{error: "raw_weight is required and must be a number"})

      raw_weight ->
        last_updated = System.os_time(:second)

        TransferScaleData.publish(scale_id, [
          {:raw_weight, raw_weight},
          {:last_updated, last_updated}
        ])

        WebSocketHandler.publish_transfer_scale(scale_id)

        updated = TransferScaleData.get(scale_id)

        json_response(conn, 200, %{
          status: "ok",
          id: scale_id,
          raw_weight: raw_weight,
          fill_percent: updated[:fill_percent]
        })
    end
  end

  post "api/transfer-scales/:id/config" do
    scale_id = conn.params["id"]
    params = conn.body_params || %{}

    label = params["label"]
    empty_keg_weight = parse_transfer_scale_float(params["empty_keg_weight"])
    target_weight = parse_transfer_scale_float(params["target_weight"])

    data =
      []
      |> then(fn d -> if is_binary(label), do: [{:label, label} | d], else: d end)
      |> then(fn d ->
        if is_number(empty_keg_weight), do: [{:empty_keg_weight, empty_keg_weight} | d], else: d
      end)
      |> then(fn d ->
        if is_number(target_weight), do: [{:target_weight, target_weight} | d], else: d
      end)

    TransferScaleData.publish(scale_id, data)

    json_response(conn, 200, %{status: "ok", id: scale_id})
  end

  post "api/transfer-scales/:id/delete" do
    scale_id = conn.params["id"]

    :dets.match_delete(:transfer_scale_data, {{scale_id, :_}, :_})

    json_response(conn, 200, %{status: "ok", deleted: scale_id})
  end

  # ============================================
  # Data Log – time-series history for kegs and airlocks
  # ============================================

  get "api/kegs/:id/log/csv" do
    id = conn.params["id"]
    range = conn.query_params["range"] || "30d"
    {from_ts, to_ts} = parse_time_range(range)
    entries = DataLog.get(:keg, id, from_ts, to_ts)
    csv = DataLog.to_csv(:keg, entries)

    conn
    |> put_resp_content_type("text/csv")
    |> put_resp_header("content-disposition", "attachment; filename=\"keg-#{id}-log.csv\"")
    |> send_resp(200, csv)
  end

  get "api/kegs/:id/log" do
    id = conn.params["id"]
    range = conn.query_params["range"] || "24h"
    {from_ts, to_ts} = parse_time_range(range)
    entries = DataLog.get(:keg, id, from_ts, to_ts)
    json_response(conn, 200, entries)
  end

  get "api/airlocks/:id/log/csv" do
    id = conn.params["id"]
    range = conn.query_params["range"] || "30d"
    {from_ts, to_ts} = parse_time_range(range)
    entries = DataLog.get(:airlock, id, from_ts, to_ts)
    csv = DataLog.to_csv(:airlock, entries)

    conn
    |> put_resp_content_type("text/csv")
    |> put_resp_header("content-disposition", "attachment; filename=\"airlock-#{id}-log.csv\"")
    |> send_resp(200, csv)
  end

  get "api/airlocks/:id/log" do
    id = conn.params["id"]
    range = conn.query_params["range"] || "24h"
    {from_ts, to_ts} = parse_time_range(range)
    entries = DataLog.get(:airlock, id, from_ts, to_ts)
    json_response(conn, 200, entries)
  end

  match _ do
    send_resp(conn, 404, "Not found")
  end

  # Helper functions

  defp parse_time_range(range) do
    now = System.system_time(:second)

    seconds =
      case range do
        "1h" -> 3_600
        "6h" -> 21_600
        "24h" -> 86_400
        "7d" -> 604_800
        "30d" -> 2_592_000
        _ -> 86_400
      end

    {now - seconds, now}
  end

  # Numeric setting from {"value": ...}: a number, or numeric text with a
  # decimal point or comma ("4,5" as typed in many locales). Returned as text
  # with a decimal point, the form the keg firmware parses — it would read
  # "4,5" as 4.
  defp numeric_value(conn) do
    case (conn.body_params || %{})["value"] do
      value when is_number(value) ->
        {:ok, to_string(value)}

      value when is_binary(value) ->
        text = value |> String.trim() |> String.replace(",", ".")

        case Float.parse(text) do
          {_number, ""} -> {:ok, text}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp json_response(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Poison.encode!(data))
  end

  # Cross-site request guard for endpoints that change state. Browsers only
  # send a custom header cross-origin after a CORS preflight, which this
  # server never grants, so a foreign web page cannot forge these requests.
  # The beverages page sends the header on every such call.
  defp require_same_origin(conn) do
    if get_req_header(conn, "x-requested-with") == [], do: {:error, :cross_site}, else: :ok
  end

  # Runs fun with the stored Grainfather token and turns its result into a
  # response. A rejected token is cleared, so the page asks to log in again.
  # :write calls must also pass the cross-site request guard.
  defp with_grainfather_token(conn, access, fun) do
    token = OpenPlaatoKeg.AppConfig.get(:grainfather_api_token, "")

    cond do
      access == :write and require_same_origin(conn) != :ok ->
        json_response(conn, 403, %{error: "cross_site_request"})

      is_binary(token) and token != "" ->
        case fun.(token) do
          {:ok, data} ->
            json_response(conn, 200, data)

          {:error, "unauthorized"} ->
            OpenPlaatoKeg.AppConfig.put(:grainfather_api_token, "")
            json_response(conn, 401, %{error: "not_connected"})

          {:error, "invalid_id"} ->
            json_response(conn, 400, %{error: "invalid_id"})

          {:error, reason} ->
            json_response(conn, 502, %{error: reason})
        end

      true ->
        json_response(conn, 401, %{error: "not_connected"})
    end
  end

  defp store_imported_beverage(beverage) do
    id = BeverageDB.generate_id()
    BeverageDB.put(id, Map.put(beverage, :created_at, to_string(DateTime.utc_now())))
    %{status: "ok", id: id, name: beverage.name}
  end

  # Airlock: accept number or string that parses as a complete number (no trailing junk); return string for storage/metrics
  defp parse_airlock_value(nil), do: nil
  defp parse_airlock_value(v) when is_number(v), do: to_string(v)
  defp parse_airlock_value(v) when is_binary(v) do
    case Float.parse(v) do
      {_num, ""} -> v
      {_num, _rest} -> nil
      :error -> nil
    end
  end
  defp parse_airlock_value(_), do: nil

  # Transfer scale: accept number or string, return float (nil if invalid)
  defp parse_transfer_scale_float(nil), do: nil
  defp parse_transfer_scale_float(v) when is_float(v), do: v
  defp parse_transfer_scale_float(v) when is_integer(v), do: v * 1.0
  defp parse_transfer_scale_float(v) when is_binary(v) do
    case Float.parse(v) do
      {num, ""} -> num
      _ -> nil
    end
  end
  defp parse_transfer_scale_float(_), do: nil

  defp maybe_append(list, _key, nil), do: list
  defp maybe_append(list, key, value), do: [{key, value} | list] |> Enum.reverse()

  defp maybe_put_response(map, _key, nil), do: map
  defp maybe_put_response(map, key, value), do: Map.put(map, key, value)

  # unit "1" = metric, "2" = US; measure_unit "1" = weight; keg_mode "2" = CO2
  defp derive_beer_left_unit("1", _, "2"), do: "kg CO\u2082"
  defp derive_beer_left_unit("2", _, "2"), do: "lbs CO\u2082"
  defp derive_beer_left_unit("1", "1", _), do: "kg"
  defp derive_beer_left_unit("1", _, _),   do: "litre"
  defp derive_beer_left_unit("2", "1", _), do: "lbs"
  defp derive_beer_left_unit("2", _, _),   do: "gal"
  defp derive_beer_left_unit(_, _, _),     do: "litre"

  defp derive_temperature_unit("2"), do: "°F"
  defp derive_temperature_unit(_),   do: "°C"

  # Plausible net (beer) weight in kg (0–200). weight_raw outside this is ignored.
  @get_keg_weight_kg_max 200.0

  # Always return total weight (empty + beer) for open-tap so device can compute
  # beer left = current_weight - empty_keg_weight. When weight_raw is valid we treat it
  # as scale/net (beer only) and add empty_keg_weight to get total; when invalid we use
  # fallback total = empty_keg_weight + amount_left converted to kg.
  defp compute_get_keg_current_weight(weight_raw, keg, empty_keg_weight_kg) do
    fallback_total =
      (fn ->
        amount_left = parse_float_or_nil(keg[:amount_left] || keg["amount_left"])
        unit = to_string(keg[:beer_left_unit] || keg["beer_left_unit"] || "")

        beer_kg =
          cond do
            amount_left == nil -> nil
            unit in ["litre", "l", "liter"] -> amount_left * 1.0
            unit in ["lbs", "lb", "pounds"] -> amount_left * 0.453592
            unit in ["gal", "gallon", "gallons"] -> amount_left * 3.78541
            true -> amount_left
          end

        case {empty_keg_weight_kg, beer_kg} do
          {e, b} when is_float(e) and is_float(b) -> e + b
          _ -> nil
        end
      end).()

    case parse_float_or_nil(weight_raw) do
      nil ->
        fallback_total
      w when w < 0 or w > @get_keg_weight_kg_max ->
        fallback_total
      w ->
        # Scale (pin 53) typically reports net/beer weight when tare'd; add empty for total.
        case empty_keg_weight_kg do
          e when is_float(e) -> e + w
          _ -> fallback_total
        end
    end
  end

  defp parse_int_or_nil(nil), do: nil
  defp parse_int_or_nil(v) do
    case Integer.parse(to_string(v)) do
      {i, _} -> i
      :error -> nil
    end
  end

  defp parse_float_or_nil(nil), do: nil
  defp parse_float_or_nil(v) do
    case Float.parse(to_string(v)) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp round_kg(nil), do: nil
  defp round_kg(w) when is_number(w), do: Float.round(w, 2)

  defp nilify_empty(nil), do: nil
  defp nilify_empty(""), do: nil
  defp nilify_empty(v), do: to_string(v)

  defp sanitize_filename(name) do
    name
    |> String.replace(~r/[^a-z0-9_\-\.]/, "_")
    |> String.replace(~r/_+/, "_")
  end

  # Parse JPEG image dimensions from raw binary data.
  # Returns {width, height} or nil if not a valid JPEG or SOF not found.
  defp jpeg_dimensions(<<0xFF, 0xD8, rest::binary>>), do: find_jpeg_sof(rest)
  defp jpeg_dimensions(_), do: nil

  @sof_markers [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF]

  # SOF marker: precision(1) height(2) width(2)
  defp find_jpeg_sof(<<0xFF, m, _size::big-16, _prec, h::big-16, w::big-16, _::binary>>)
       when m in @sof_markers,
       do: {w, h}

  # Non-SOF segment: skip payload and recurse
  defp find_jpeg_sof(<<0xFF, _m, size::big-16, rest::binary>>) when size >= 2 do
    skip = size - 2

    if byte_size(rest) >= skip do
      find_jpeg_sof(binary_part(rest, skip, byte_size(rest) - skip))
    end
  end

  defp find_jpeg_sof(_), do: nil

  defp build_theme_css(theme) when is_map(theme) do
    accent = Map.get(theme, "accent_color", "")
    bg = Map.get(theme, "bg_color", "")
    card_bg = Map.get(theme, "card_bg", "")
    text = Map.get(theme, "text_color", "")
    font = Map.get(theme, "font_family", "")
    taplist_title_font = Map.get(theme, "taplist_title_font", "")
    taplist_body_font = Map.get(theme, "taplist_body_font", "")
    bg_image = Map.get(theme, "bg_image") in [true, "true"]

    bg_opacity =
      case Integer.parse(to_string(Map.get(theme, "bg_opacity", "15"))) do
        {n, _} -> Float.round(n / 100.0, 2)
        :error -> 0.15
      end

    font_import =
      [font, taplist_title_font, taplist_body_font]
      |> Enum.reject(&(&1 in ["", "Outfit", nil, "System"]))
      |> Enum.uniq()
      |> Enum.map_join(fn f ->
        encoded = String.replace(f, " ", "+")
        "@import url('https://fonts.googleapis.com/css2?family=#{encoded}:wght@300;400;500;600;700&display=swap');\n"
      end)

    font_stack =
      case font do
        f when f in ["", "Outfit", nil] ->
          "'Outfit', -apple-system, BlinkMacSystemFont, sans-serif"

        "System" ->
          "-apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif"

        f ->
          "'#{f}', -apple-system, BlinkMacSystemFont, sans-serif"
      end

    taplist_title_stack =
      case taplist_title_font do
        f when f in ["", nil] -> "var(--font-serif)"
        "System" -> "-apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif"
        f -> "'#{f}', -apple-system, BlinkMacSystemFont, sans-serif"
      end

    taplist_body_stack =
      case taplist_body_font do
        f when f in ["", nil] -> "var(--font-sans)"
        "System" -> "-apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif"
        f -> "'#{f}', -apple-system, BlinkMacSystemFont, sans-serif"
      end

    vars =
      []
      |> then(fn v ->
        if accent != "" do
          v ++
            [
              "  --amber-400: #{accent};",
              "  --amber-500: #{accent};",
              "  --amber-600: #{accent};",
              "  --amber-700: #{accent};",
              "  --amber-800: #{accent};",
              "  --gold: #{accent};",
              "  --gold-light: #{accent};"
            ]
        else
          v
        end
      end)
      |> then(fn v ->
        if bg != "" do
          v ++ ["  --slate-950: #{bg};", "  --bg: #{bg};"]
        else
          v
        end
      end)
      |> then(fn v ->
        if card_bg != "" do
          v ++
            [
              "  --slate-900: #{card_bg};",
              "  --slate-800: #{card_bg};",
              "  --surface: #{card_bg};",
              "  --surface-2: #{card_bg};"
            ]
        else
          v
        end
      end)
      |> then(fn v ->
        if text != "" do
          v ++
            [
              "  --foam: #{text};",
              "  --foam-muted: #{text}80;",
              "  --text: #{text};",
              "  --text-muted: #{text}80;"
            ]
        else
          v
        end
      end)
      |> then(fn v ->
        v ++
          [
            "  --font-sans: #{font_stack};",
            "  --taplist-title-font: #{taplist_title_stack};",
            "  --taplist-body-font: #{taplist_body_stack};"
          ]
      end)

    root_block = ":root {\n#{Enum.join(vars, "\n")}\n}\n"

    html_block =
      cond do
        bg_image ->
          overlay = "rgba(0,0,0,#{bg_opacity})"

          "html {\n  background: linear-gradient(#{overlay}, #{overlay}), url('/uploads/background') !important;\n  background-size: cover !important;\n  background-attachment: fixed !important;\n  background-position: center !important;\n}\n"

        bg != "" ->
          "html {\n  background: #{bg} !important;\n}\n"

        true ->
          ""
      end

    "#{font_import}#{root_block}#{html_block}"
  end

  defp build_theme_css(_), do: ""

  @logo_max_bytes 2_000_000

  defp logo_path, do: Path.join(OpenPlaatoKeg.tap_handle_dir(), "logo")

  defp uploaded_file(%Plug.Upload{path: path}), do: {:ok, path}
  defp uploaded_file(_), do: {:error, "no_file"}

  defp read_logo_upload(path) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         true <- size <= @logo_max_bytes || {:error, "file_too_large"},
         {:ok, content} <- File.read(path),
         true <- detect_bg_image_type(content) != "application/octet-stream" || {:error, "unsupported_image"} do
      {:ok, content}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "unreadable_file"}
    end
  end

  # Custom tap list title: trimmed and capped; empty means the default "TAP ROOM".
  defp normalize_taplist_title(%{"taplist_title" => title} = theme) when is_binary(title) do
    Map.put(theme, "taplist_title", title |> String.trim() |> String.slice(0, 40))
  end

  defp normalize_taplist_title(theme), do: Map.delete(theme, "taplist_title")

  defp detect_bg_image_type(<<0xFF, 0xD8, _::binary>>), do: "image/jpeg"
  defp detect_bg_image_type(<<0x89, 0x50, 0x4E, 0x47, _::binary>>), do: "image/png"
  defp detect_bg_image_type(<<"RIFF", _::32, "WEBP", _::binary>>), do: "image/webp"
  defp detect_bg_image_type(<<"GIF8", _::binary>>), do: "image/gif"
  defp detect_bg_image_type(_), do: "application/octet-stream"
end
