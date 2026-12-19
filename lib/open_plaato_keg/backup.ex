defmodule OpenPlaatoKeg.Backup do
  @moduledoc """
  Exports the whole setup to one JSON document and imports it again: for
  moving the server (e.g. to a Raspberry Pi) and as a backup.

  Exported: taps, beverages, tap handle images, the tap list logo and
  background, each keg's user choices (`my_*` fields and the settings-restore
  choices `desired_*`), airlock settings, and the app settings (theme, home
  page, time format, notifications). Secrets — Brewfather/Grainfather/
  Watchtower credentials and airlock forwarding URLs — only when asked for.
  Not exported: measured history (DataLog) and transfer scales.

  Import treats the document as untrusted: only known fields and values are
  taken, ids and file names are checked, files must be real images within a
  size limit, and anything invalid is skipped and reported. Import merges:
  items in the backup are added or replace their namesakes; nothing else is
  deleted, so importing into an empty server restores it.
  """

  alias OpenPlaatoKeg.AppConfig
  alias OpenPlaatoKeg.Models.AirlockData
  alias OpenPlaatoKeg.Models.BeerDB
  alias OpenPlaatoKeg.Models.BeverageDB
  alias OpenPlaatoKeg.Models.KegData

  @format "open-plaato-keg-backup"
  @version 1

  @max_text 5_000
  @max_file_bytes 5_000_000

  @tap_fields ~w(tap_number tap_name name brewery style abv ibu color description tasting_notes expiration_date keg_id handle_image device_id)a
  @beverage_fields ~w(name brewery style abv ibu color description tasting_notes og fg srm source brewfather_batch_id created_at)a
  @airlock_fields ~w(label grainfather_enabled grainfather_unit grainfather_specific_gravity brewfather_enabled brewfather_temp_unit brewfather_sg brewfather_og brewfather_batch_volume)a
  @airlock_secret_fields ~w(grainfather_url brewfather_url)a
  @keg_field ~r/\A(my_[a-z0-9_]+|desired_(unit|measure_unit|keg_mode_c02_beer))\z/
  @theme_keys ~w(accent_color bg_color card_bg text_color font_family taplist_title_font taplist_body_font bg_image bg_opacity taplist_title)
  @secret_config ~w(brewfather_user_id brewfather_api_key grainfather_api_token grainfather_user_name watchtower_url watchtower_token)a

  @id ~r/\A[A-Za-z0-9_.-]{1,64}\z/
  @handle_name ~r/\A[a-z0-9][a-z0-9._-]{0,99}\z/

  # ── Export ────────────────────────────────────────────────────────────

  @doc "The whole setup as a JSON-encodable map."
  def export(opts \\ []) do
    secrets? = Keyword.get(opts, :include_secrets, false)

    %{
      format: @format,
      version: @version,
      app_version: OpenPlaatoKeg.Version.current(),
      exported_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      secrets_included: secrets?,
      # Empty fields are kept, so a restored tap or beverage is an exact copy.
      taps: Enum.map(BeerDB.all_taps(), &Map.take(&1, [:id | @tap_fields])),
      beverages: Enum.map(BeverageDB.all(), &Map.take(&1, [:id | @beverage_fields])),
      kegs: export_kegs(),
      airlocks: export_airlocks(secrets?),
      tap_handles: Enum.map(BeerDB.all_handles(), &Map.take(&1, [:filename, :uploaded_at])),
      config: export_config(secrets?),
      files: export_files()
    }
  end

  defp export_kegs do
    for id <- KegData.devices(),
        fields = KegData.get(id) |> Enum.filter(fn {k, _} -> Atom.to_string(k) =~ @keg_field end) |> Map.new(),
        fields != %{},
        into: %{},
        do: {id, fields}
  end

  defp export_airlocks(secrets?) do
    fields = if secrets?, do: @airlock_fields ++ @airlock_secret_fields, else: @airlock_fields

    for id <- AirlockData.devices(),
        settings = AirlockData.get(id) |> Map.take(fields) |> drop_nils(),
        settings != %{},
        into: %{},
        do: {id, settings}
  end

  defp export_config(secrets?) do
    keys = [:theme, :home_page, :time_format, :notifications, :airlock_enabled, :min_pour_ml] ++ if(secrets?, do: @secret_config, else: [])
    AppConfig.all() |> Map.take(keys) |> drop_nils()
  end

  defp export_files do
    dir = OpenPlaatoKeg.tap_handle_dir()

    handles = for %{filename: name} <- BeerDB.all_handles(), do: {"tap-handles/#{name}", Path.join(dir, name)}

    (handles ++ [{"logo", Path.join(dir, "logo")}, {"background", Path.join(dir, "background")}])
    |> Enum.flat_map(fn {key, path} ->
      case File.read(path) do
        {:ok, content} -> [{key, Base.encode64(content)}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  defp drop_nils(map), do: map |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()

  @keep_backups 5

  @doc """
  Saves an export (without secrets) as `backups/pre-update-<time>-<version>.json`
  (the time first, so sorting by name is sorting by age)
  in the database folder, readable by the server's user only, and keeps the
  newest #{@keep_backups}. Returns `{:ok, file_name}` or `{:error, reason}`.
  """
  def save_to_disk do
    dir = Path.join(Path.dirname(Application.get_env(:open_plaato_keg, :db)[:file_path]), "backups")
    version = OpenPlaatoKeg.Version.current() |> String.replace(~r/[^A-Za-z0-9._-]/, "_")
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")
    name = "pre-update-#{stamp}-#{version}.json"
    path = Path.join(dir, name)

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(path, Poison.encode!(export())),
         :ok <- File.chmod(path, 0o600) do
      prune_backups(dir)
      {:ok, name}
    end
  end

  defp prune_backups(dir) do
    dir
    |> Path.join("pre-update-*.json")
    |> Path.wildcard()
    |> Enum.sort(:desc)
    |> Enum.drop(@keep_backups)
    |> Enum.each(&File.rm/1)
  end

  # ── Import ────────────────────────────────────────────────────────────

  @doc """
  Checks a backup and, with `apply: true`, writes it. Returns
  `{:ok, summary}` (what was/would be imported, and what was skipped) or
  `{:error, reason}` when the document isn't a usable backup at all.
  """
  def import(json, opts \\ []) when is_binary(json) do
    with {:ok, doc} <- decode(json),
         :ok <- check_format(doc) do
      plan = plan(doc)
      if Keyword.get(opts, :apply, false), do: write(plan)
      {:ok, summary(plan)}
    end
  end

  defp decode(json) do
    case Poison.decode(json) do
      {:ok, %{} = doc} -> {:ok, doc}
      _ -> {:error, "not_json"}
    end
  end

  defp check_format(%{"format" => @format, "version" => @version}), do: :ok
  defp check_format(%{"format" => @format}), do: {:error, "unsupported_version"}
  defp check_format(_), do: {:error, "not_a_backup"}

  # Everything validated up front; write/1 only writes what passed.
  defp plan(doc) do
    {taps, s1} = items(doc["taps"], "tap", @tap_fields)
    {beverages, s2} = items(doc["beverages"], "beverage", @beverage_fields)
    {kegs, s3} = kegs(doc["kegs"])
    {airlocks, s4} = airlocks(doc["airlocks"])
    {handles, s5} = handles(doc["tap_handles"])
    {files, s6} = files(doc["files"])
    {config, s7} = config(doc["config"])

    %{
      taps: taps,
      beverages: beverages,
      kegs: kegs,
      airlocks: airlocks,
      handles: handles,
      files: files,
      config: config,
      skipped: s1 ++ s2 ++ s3 ++ s4 ++ s5 ++ s6 ++ s7
    }
  end

  defp items(list, kind, fields) when is_list(list) do
    Enum.reduce(list, {[], []}, fn item, {ok, skipped} ->
      with %{"id" => id} when is_binary(id) <- item,
           true <- id =~ @id,
           {:ok, data} <- known_fields(item, fields) do
        {[{id, data} | ok], skipped}
      else
        _ -> {ok, ["#{kind} #{inspect_id(item)}: invalid" | skipped]}
      end
    end)
    |> then(fn {ok, skipped} -> {Enum.reverse(ok), Enum.reverse(skipped)} end)
  end

  defp items(nil, _kind, _fields), do: {[], []}
  defp items(_, kind, _fields), do: {[], ["#{kind}s: not a list"]}

  # Only the listed fields, with plain values (text, numbers, booleans).
  defp known_fields(item, fields) do
    Enum.reduce_while(fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case Map.fetch(item, Atom.to_string(field)) do
        :error -> {:cont, {:ok, acc}}
        {:ok, value} -> if plain?(value), do: {:cont, {:ok, Map.put(acc, field, value)}}, else: {:halt, :error}
      end
    end)
  end

  defp plain?(value) when is_binary(value), do: String.length(value) <= @max_text
  defp plain?(value), do: is_number(value) or is_boolean(value) or is_nil(value)

  defp kegs(map) when is_map(map) do
    Enum.reduce(map, {[], []}, fn {id, fields}, {ok, skipped} ->
      with true <- is_binary(id) and id =~ @id,
           %{} <- fields,
           {:ok, data} <- keg_fields(fields) do
        {[{id, data} | ok], skipped}
      else
        _ -> {ok, ["keg #{inspect(id)}: invalid" | skipped]}
      end
    end)
  end

  defp kegs(nil), do: {[], []}
  defp kegs(_), do: {[], ["kegs: not an object"]}

  # my_* and desired_* fields the server knows about (existing atoms only, so
  # a backup can't create atoms), with text values.
  defp keg_fields(fields) do
    Enum.reduce_while(fields, {:ok, []}, fn {key, value}, {:ok, acc} ->
      atom = if is_binary(key) and key =~ @keg_field, do: existing_atom(key)

      cond do
        atom && is_binary(value) && String.length(value) <= @max_text -> {:cont, {:ok, [{atom, value} | acc]}}
        atom == nil -> {:cont, {:ok, acc}}
        true -> {:halt, :error}
      end
    end)
  end

  defp existing_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp airlocks(map) when is_map(map) do
    fields = @airlock_fields ++ @airlock_secret_fields

    Enum.reduce(map, {[], []}, fn {id, settings}, {ok, skipped} ->
      with true <- is_binary(id) and id =~ @id,
           %{} <- settings,
           {:ok, data} <- known_fields(settings, fields) do
        {[{id, Map.to_list(data)} | ok], skipped}
      else
        _ -> {ok, ["airlock #{inspect(id)}: invalid" | skipped]}
      end
    end)
  end

  defp airlocks(nil), do: {[], []}
  defp airlocks(_), do: {[], ["airlocks: not an object"]}

  defp handles(list) when is_list(list) do
    Enum.reduce(list, {[], []}, fn
      %{"filename" => name} = h, {ok, skipped} when is_binary(name) ->
        if name =~ @handle_name and not String.contains?(name, ".."),
          do: {[{name, %{uploaded_at: to_string(h["uploaded_at"] || "")}} | ok], skipped},
          else: {ok, ["tap handle #{inspect(name)}: invalid file name" | skipped]}

      other, {ok, skipped} ->
        {ok, ["tap handle #{inspect(other, limit: 3)}: invalid" | skipped]}
    end)
  end

  defp handles(nil), do: {[], []}
  defp handles(_), do: {[], ["tap_handles: not a list"]}

  defp files(map) when is_map(map) do
    Enum.reduce(map, {[], []}, fn {key, encoded}, {ok, skipped} ->
      with {:ok, name} <- file_target(key),
           true <- is_binary(encoded) and byte_size(encoded) <= div(@max_file_bytes * 4, 3) + 4,
           {:ok, content} <- Base.decode64(encoded),
           true <- image?(content) do
        {[{name, content} | ok], skipped}
      else
        _ -> {ok, ["file #{inspect(key)}: not a valid image (PNG, JPEG, WebP or GIF, max 5 MB)" | skipped]}
      end
    end)
  end

  defp files(nil), do: {[], []}
  defp files(_), do: {[], ["files: not an object"]}

  # Files can only land in the tap handle folder, under a checked name.
  defp file_target("logo"), do: {:ok, "logo"}
  defp file_target("background"), do: {:ok, "background"}

  defp file_target("tap-handles/" <> name) do
    if name =~ @handle_name and not String.contains?(name, ".."), do: {:ok, name}, else: :error
  end

  defp file_target(_), do: :error

  defp image?(<<0xFF, 0xD8, _::binary>>), do: true
  defp image?(<<0x89, 0x50, 0x4E, 0x47, _::binary>>), do: true
  defp image?(<<"RIFF", _::32, "WEBP", _::binary>>), do: true
  defp image?(<<"GIF8", _::binary>>), do: true
  defp image?(_), do: false

  defp config(map) when is_map(map) do
    entries = [
      {:theme, theme(map["theme"])},
      {:home_page, one_of(map["home_page"], ["taplist", "kegs"])},
      {:time_format, one_of(map["time_format"], ["12h", "24h"])},
      {:notifications, notifications(map["notifications"])},
      {:airlock_enabled, if(is_boolean(map["airlock_enabled"]), do: map["airlock_enabled"])},
      {:min_pour_ml, case map["min_pour_ml"] do ml when is_integer(ml) and ml >= 0 and ml <= 500 -> ml; _ -> nil end}
      | Enum.map(@secret_config, fn key ->
          value = map[Atom.to_string(key)]
          {key, if(is_binary(value) and String.length(value) <= @max_text, do: value)}
        end)
    ]

    {for({key, value} <- entries, value != nil, do: {key, value}), []}
  end

  defp config(nil), do: {[], []}
  defp config(_), do: {[], ["config: not an object"]}

  defp theme(%{} = theme) do
    theme |> Map.take(@theme_keys) |> Enum.filter(fn {_, v} -> plain?(v) end) |> Map.new()
  end

  defp theme(_), do: nil

  defp one_of(value, allowed), do: if(value in allowed, do: value)

  defp notifications(%{} = n) do
    for kind <- OpenPlaatoKeg.Notifications.kinds(), is_boolean(n[kind]), into: %{}, do: {kind, n[kind]}
  end

  defp notifications(_), do: nil

  defp write(plan) do
    Enum.each(plan.taps, fn {id, data} -> BeerDB.put_tap(id, data) end)
    Enum.each(plan.beverages, fn {id, data} -> BeverageDB.put(id, data) end)
    Enum.each(plan.kegs, fn {id, fields} -> KegData.publish(id, [{:id, id} | fields]) end)
    Enum.each(plan.airlocks, fn {id, fields} -> AirlockData.publish(id, fields) end)

    dir = OpenPlaatoKeg.tap_handle_dir()
    File.mkdir_p!(dir)
    Enum.each(plan.files, fn {name, content} -> File.write!(Path.join(dir, name), content) end)
    Enum.each(plan.handles, fn {name, meta} -> BeerDB.put_handle(name, meta) end)

    Enum.each(plan.config, fn {key, value} -> AppConfig.put(key, value) end)
  end

  defp summary(plan) do
    %{
      taps: length(plan.taps),
      beverages: length(plan.beverages),
      kegs: length(plan.kegs),
      airlocks: length(plan.airlocks),
      tap_handles: length(plan.handles),
      files: Enum.map(plan.files, &elem(&1, 0)),
      settings: Enum.map(plan.config, &elem(&1, 0)),
      skipped: plan.skipped
    }
  end

  defp inspect_id(%{"id" => id}), do: inspect(id)
  defp inspect_id(other), do: inspect(other, limit: 3, printable_limit: 40)
end
