defmodule Collector.QueryTest do
  @moduledoc """
  The operator's read-only SQL over the files on the collector's disk.
  """

  use Collector.Case, async: false

  alias Collector.Query

  @moduletag :tmp_dir

  @noon ~U[2026-12-10 12:00:00Z]

  setup %{tmp_dir: tmp_dir} do
    {now_us, _set_clock} = fake_clock(@noon)
    setup = new_setup(tmp_dir, now_us: now_us)
    url = start_collector(setup.config)
    assert %{status: 204} = post(url, setup.tokens["shop"], contract("valid.ndjson"))
    setup
  end

  test "prints the rows of today's file", %{config: config} do
    [first, second | _rest] = Enum.map(contract_lines("valid.ndjson"), &JSON.decode!/1)

    report =
      Query.report(
        config,
        "shop",
        "today",
        "SELECT level, message FROM logs ORDER BY id LIMIT 2"
      )

    assert report ==
             """
             -- shop 2026-12-10 (key k1): 2 rows
             level | message
             #{first["level"]} | #{first["msg"]}
             #{second["level"]} | #{second["msg"]}\
             """

    assert report ==
             Query.report(
               config,
               "shop",
               "2026-12-10",
               "SELECT level, message FROM logs ORDER BY id LIMIT 2"
             )
  end

  test "keeps one row per line and shows what is missing", %{config: config} do
    assert Query.report(
             config,
             "shop",
             "today",
             "SELECT NULL AS a, 1.5 AS b, 'two\nlines' AS c, x'00ff' AS d"
           ) ==
             "-- shop 2026-12-10 (key k1): 1 rows\na | b | c | d\nNULL | 1.5 | two\\nlines | x'00ff'"
  end

  test "stops at a thousand rows and says so", %{config: config} do
    numbers =
      "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1500) SELECT i FROM n"

    assert [title, "i" | rows] =
             config |> Query.report("shop", "today", numbers) |> String.split("\n")

    assert title == "-- shop 2026-12-10 (key k1): first 1000 rows, add a LIMIT"
    assert rows == Enum.map(1..1_000, &Integer.to_string/1)
  end

  test "cannot change a file", %{config: config} do
    before = all_rows(config, "shop", ~D[2026-12-10])

    for statement <- ["DELETE FROM logs", "UPDATE logs SET message = 'x'", "DROP TABLE logs"] do
      assert "error: " <> _message = Query.report(config, "shop", "today", statement)
    end

    assert all_rows(config, "shop", ~D[2026-12-10]) == before
  end

  test "explains what is wrong with a request", %{config: config} do
    assert Query.report(config, "shop", "today", "SELECT nope FROM logs") =~
             "error: no such column: nope"

    assert Query.report(config, "shop", "yesterday", "SELECT 1") ==
             "error: the day must be YYYY-MM-DD"

    assert Query.report(config, "shop", "2026-12-09", "SELECT 1") ==
             "error: this disk has no file of that app for 2026-12-09"

    assert Query.report(config, "../../etc", "today", "SELECT 1") ==
             "error: this disk has no file of that app for 2026-12-10"

    refute File.exists?(Path.join(config.data_dir, "backoffice"))
  end
end
