defmodule OpenPlaatoKeg.PourSettingsTest do
  # Changes application env: not async.
  use ExUnit.Case
  use Plug.Test

  alias OpenPlaatoKeg.{AppConfig, HttpRouter}

  setup do
    previous = Application.get_env(:open_plaato_keg, :app_config)
    dir = Path.join(System.tmp_dir!(), "opk_pours_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    System.put_env("DATABASE_FILE_PATH", Path.join(dir, "keg_data.bin"))
    Application.put_env(:open_plaato_keg, :app_config, %{min_pour_ml: 30})

    on_exit(fn ->
      System.delete_env("DATABASE_FILE_PATH")
      if previous, do: Application.put_env(:open_plaato_keg, :app_config, previous), else: Application.delete_env(:open_plaato_keg, :app_config)
      File.rm_rf(dir)
    end)
  end

  defp call(conn), do: HttpRouter.call(conn, HttpRouter.init([]))

  defp post(body, same_origin \\ true) do
    conn = conn(:post, "/api/config/pours", Poison.encode!(body)) |> put_req_header("content-type", "application/json")
    conn = if same_origin, do: put_req_header(conn, "x-requested-with", "open-plaato-keg"), else: conn
    conn = call(conn)
    {conn.status, Poison.decode!(conn.resp_body)}
  end

  test "the smallest pour defaults to 30 ml and can be changed" do
    assert {200, %{"min_pour_ml" => 30}} = conn(:get, "/api/config/pours") |> call() |> then(&{&1.status, Poison.decode!(&1.resp_body)})
    assert {200, %{"min_pour_ml" => 10}} = post(%{"min_pour_ml" => 10})
    assert AppConfig.get(:min_pour_ml) == 10
    assert {200, _} = post(%{"min_pour_ml" => 0})
    assert AppConfig.get(:min_pour_ml) == 0
  end

  test "values that are not a whole number from 0 to 500 are refused" do
    for bad <- [-1, 501, 12.5, "30", nil, true] do
      assert {400, _} = post(%{"min_pour_ml" => bad})
    end

    assert AppConfig.get(:min_pour_ml) == 30
  end

  test "a request from another site is refused" do
    assert {403, _} = post(%{"min_pour_ml" => 5}, false)
    assert AppConfig.get(:min_pour_ml) == 30
  end
end
