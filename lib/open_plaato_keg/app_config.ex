defmodule OpenPlaatoKeg.AppConfig do
  @defaults %{
    airlock_enabled: true,
    brewfather_user_id: "",
    brewfather_api_key: "",
    grainfather_api_token: "",
    grainfather_user_name: "",
    watchtower_url: "",
    watchtower_token: "",
    theme: %{},
    home_page: "taplist",
    time_format: "12h",
    notifications: %{},
    update_check: true,
    min_pour_ml: 30
  }

  @doc "Load persisted config from disk into Application env. Call once at startup."
  def load do
    case File.read(config_path()) do
      {:ok, content} ->
        case Poison.decode(content) do
          {:ok, map} ->
            # Explicitly map known string keys to atoms (Poison 6 does not support keys: :atoms)
            loaded = %{
              airlock_enabled: Map.get(map, "airlock_enabled", @defaults.airlock_enabled),
              brewfather_user_id: Map.get(map, "brewfather_user_id", @defaults.brewfather_user_id),
              brewfather_api_key: Map.get(map, "brewfather_api_key", @defaults.brewfather_api_key),
              grainfather_api_token: Map.get(map, "grainfather_api_token", @defaults.grainfather_api_token),
              grainfather_user_name: Map.get(map, "grainfather_user_name", @defaults.grainfather_user_name),
              watchtower_url: Map.get(map, "watchtower_url", @defaults.watchtower_url),
              watchtower_token: Map.get(map, "watchtower_token", @defaults.watchtower_token),
              theme: Map.get(map, "theme", @defaults.theme),
              home_page: Map.get(map, "home_page", @defaults.home_page),
              time_format: Map.get(map, "time_format", @defaults.time_format),
              notifications: Map.get(map, "notifications", @defaults.notifications),
              update_check: Map.get(map, "update_check", @defaults.update_check),
              min_pour_ml: Map.get(map, "min_pour_ml", @defaults.min_pour_ml)
            }
            Application.put_env(:open_plaato_keg, :app_config, Map.merge(@defaults, loaded))

          _ ->
            Application.put_env(:open_plaato_keg, :app_config, @defaults)
        end

      _ ->
        Application.put_env(:open_plaato_keg, :app_config, @defaults)
    end

    :ok
  end

  def get(key, default \\ nil) do
    Application.get_env(:open_plaato_keg, :app_config, @defaults)
    |> Map.get(key, default)
  end

  def put(key, value) do
    current = Application.get_env(:open_plaato_keg, :app_config, @defaults)
    updated = Map.put(current, key, value)
    Application.put_env(:open_plaato_keg, :app_config, updated)

    case save(updated) do
      :ok -> :ok
      {:ok} -> :ok
      {:error, reason} -> {:error, reason}
      _ -> {:error, :save_failed}
    end
  end

  def all do
    Application.get_env(:open_plaato_keg, :app_config, @defaults)
  end

  defp config_path do
    db_file = Application.get_env(:open_plaato_keg, :db)[:file_path]
    Path.join(Path.dirname(db_file), "app_config.json")
  end

  defp save(config) do
    case Poison.encode(config) do
      {:ok, json} -> write_private(config_path(), json)
      {:error, reason} -> {:error, reason}
    end
  end

  # The config holds API keys and login tokens: keep it readable by the
  # server's user only.
  defp write_private(path, content) do
    with :ok <- File.write(path, content) do
      File.chmod(path, 0o600)
    end
  end
end
