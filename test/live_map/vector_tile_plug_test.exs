defmodule LiveMap.VectorTile.PlugTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias LiveMap.VectorTile.Plug, as: VectorTilePlug

  setup do
    server = LiveMap.TestTileServer.start_link()

    on_exit(fn ->
      LiveMap.TestTileServer.stop(server)
    end)

    %{server: server}
  end

  test "serves standalone SVG with cache headers and a reusable ETag", %{server: server} do
    put_tile(server, "/0/0/0.mvt", 7)
    config = config(server)

    conn = request(config, :get, "/0/0/0.svg")

    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["image/svg+xml; charset=utf-8"]
    assert get_resp_header(conn, "cache-control") == ["public, max-age=60"]
    assert get_resp_header(conn, "vary") == ["accept-encoding"]
    assert get_resp_header(conn, "content-encoding") == []
    assert [etag] = get_resp_header(conn, "etag")
    assert conn.resp_body =~ ~s(<svg xmlns="http://www.w3.org/2000/svg")
    assert conn.resp_body =~ "live-map-shortbread-role-water"

    compressed =
      conn(:get, "/0/0/0.svg")
      |> put_req_header("accept-encoding", "br, gzip")
      |> VectorTilePlug.call(config)

    assert compressed.status == 200
    assert get_resp_header(compressed, "content-encoding") == ["gzip"]
    assert [gzip_etag] = get_resp_header(compressed, "etag")
    assert gzip_etag != etag
    assert byte_size(compressed.resp_body) < byte_size(conn.resp_body)
    assert :zlib.gunzip(compressed.resp_body) == conn.resp_body

    compressed_not_modified =
      conn(:get, "/0/0/0.svg")
      |> put_req_header("accept-encoding", "gzip")
      |> put_req_header("if-none-match", gzip_etag)
      |> VectorTilePlug.call(config)

    assert compressed_not_modified.status == 304
    assert compressed_not_modified.resp_body == ""
    assert get_resp_header(compressed_not_modified, "content-encoding") == ["gzip"]

    identity_validator_for_compressed_request =
      conn(:get, "/0/0/0.svg")
      |> put_req_header("accept-encoding", "gzip")
      |> put_req_header("if-none-match", etag)
      |> VectorTilePlug.call(config)

    assert identity_validator_for_compressed_request.status == 200

    not_modified =
      conn(:get, "/0/0/0.svg")
      |> put_req_header("if-none-match", etag)
      |> VectorTilePlug.call(config)

    assert not_modified.status == 304
    assert not_modified.resp_body == ""

    weak_not_modified =
      conn(:get, "/0/0/0.svg")
      |> put_req_header("if-none-match", "W/#{etag}")
      |> VectorTilePlug.call(config)

    assert weak_not_modified.status == 304
    assert LiveMap.TestTileServer.request_count(server, "/0/0/0.mvt") == 6

    head =
      conn(:head, "/0/0/0.svg")
      |> put_req_header("accept-encoding", "gzip")
      |> VectorTilePlug.call(config)

    assert head.status == 200
    assert head.resp_body == ""
    assert get_resp_header(head, "content-encoding") == ["gzip"]
    assert LiveMap.TestTileServer.request_count(server, "/0/0/0.mvt") == 7
  end

  test "renders and compresses a tile only for a client that needs it", %{server: server} do
    put_tile(server, "/0/0/0.mvt", 7)
    config = config(server)

    call = fn method, headers ->
      calls(fn ->
        headers
        |> Enum.reduce(conn(method, "/0/0/0.svg"), fn {name, value}, conn ->
          put_req_header(conn, name, value)
        end)
        |> VectorTilePlug.call(config)
      end)
    end

    gzip = {"accept-encoding", "gzip"}

    assert {plain, [:render]} = call.(:get, [])
    assert {compressed, [:render, :gzip]} = call.(:get, [gzip])
    assert {%{status: 200}, [:render]} = call.(:head, [gzip])

    [plain_etag] = get_resp_header(plain, "etag")
    [gzip_etag] = get_resp_header(compressed, "etag")

    assert {%{status: 304}, []} = call.(:get, [{"if-none-match", plain_etag}])
    assert {%{status: 304}, []} = call.(:get, [gzip, {"if-none-match", ~s("x", W/#{gzip_etag})}])
    assert {%{status: 304}, []} = call.(:head, [{"if-none-match", plain_etag}])

    # "*" is each tile that exists: only the render tells if there is one.
    assert {%{status: 304}, [:render]} = call.(:get, [gzip, {"if-none-match", "*"}])
  end

  test "a failure has no headers of a tile, also with If-None-Match", %{server: server} do
    LiveMap.TestTileServer.put_responses(server, "/0/0/0.mvt", [{200, [], "not an mvt"}])

    conn =
      conn(:get, "/0/0/0.svg")
      |> put_req_header("accept-encoding", "gzip")
      |> put_req_header("if-none-match", "*")
      |> VectorTilePlug.call(config(server))

    assert conn.status == 502
    assert conn.resp_body == "failed to render vector tile"
    assert get_resp_header(conn, "etag") == []
    assert get_resp_header(conn, "content-encoding") == []
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "the ETag changes with the data, the place, the source and the style", %{server: server} do
    tile = shortbread_tile()
    # A field that the reader does not know: the SVG is the same.
    changed = tile <> <<9 * 8, 1>>

    for path <- ["/0/0/0.mvt", "/1/0/0.mvt"],
        do: LiveMap.TestTileServer.put_responses(server, path, List.duplicate({200, [], tile}, 9))

    etag = fn config, path ->
      conn = request(config, :get, path)
      assert conn.status == 200
      [etag] = get_resp_header(conn, "etag")
      etag
    end

    config = config(server, source_max_zoom: 0)
    first = etag.(config, "/0/0/0.svg")
    assert etag.(config, "/0/0/0.svg") == first
    assert etag.(config(server, source_max_zoom: 0), "/0/0/0.svg") == first

    others = [
      # The same data, in a different place of its source tile.
      etag.(config, "/1/0/0.svg"),
      etag.(config, "/1/1/0.svg"),
      etag.(config(server, source_max_zoom: 1), "/0/0/0.svg"),
      etag.(config(server, source_max_zoom: 0, base_style: "detailed"), "/0/0/0.svg")
    ]

    LiveMap.TestTileServer.put_responses(server, "/0/0/0.mvt", [
      {200, [], changed},
      {200, [], :zlib.gzip(tile)}
    ])

    others = [etag.(config, "/0/0/0.svg") | others]
    assert length(Enum.uniq([first | others])) == 6

    # The compression of the data by the source changes nothing.
    assert etag.(config, "/0/0/0.svg") == first
  end

  test "the version of the renderer has all its modules" do
    modules =
      for module <- Application.spec(:live_map, :modules),
          match?(["LiveMap", "MVT" | _], Module.split(module)),
          do: module

    assert modules != []
    assert modules -- LiveMap.VectorTile.renderer() == []

    assert byte_size(LiveMap.VectorTile.renderer_version()) ==
             16 * length(LiveMap.VectorTile.renderer())
  end

  # The result of the function, and its calls of the renderer and of gzip in
  # their order.
  defp calls(function) do
    functions = %{{LiveMap.MVT, :decode, 2} => :render, {:zlib, :gzip, 1} => :gzip}
    for {name, _call} <- functions, do: :erlang.trace_pattern(name, true, [:global])

    task =
      Task.async(fn ->
        receive do: (:start -> function.())
      end)

    :erlang.trace(task.pid, true, [:call, :arity])
    send(task.pid, :start)
    result = Task.await(task)
    reference = :erlang.trace_delivered(task.pid)
    assert_receive {:trace_delivered, _pid, ^reference}
    for {name, _call} <- functions, do: :erlang.trace_pattern(name, false, [:global])

    {result, traced_calls(functions)}
  end

  defp traced_calls(functions) do
    receive do
      {:trace, _pid, :call, name} -> [Map.fetch!(functions, name) | traced_calls(functions)]
    after
      0 -> []
    end
  end

  test "negotiates gzip quality values and can disable endpoint compression", %{server: server} do
    put_tile(server, "/0/0/0.mvt", 11)
    config = config(server)

    for accept_encoding <- [
          "gzip",
          "GZIP; q=0.5",
          "br, *;q=0.25",
          "gzip; level=1",
          "gzip;q=0, gzip;q=0.5"
        ] do
      conn =
        conn(:get, "/0/0/0.svg")
        |> put_req_header("accept-encoding", accept_encoding)
        |> VectorTilePlug.call(config)

      assert get_resp_header(conn, "content-encoding") == ["gzip"]
    end

    for accept_encoding <- [
          "br",
          "gzip;q=0",
          "*;q=0",
          "gzip;q=invalid, *;q=1",
          "gzip;q=2"
        ] do
      conn =
        conn(:get, "/0/0/0.svg")
        |> put_req_header("accept-encoding", accept_encoding)
        |> VectorTilePlug.call(config)

      assert get_resp_header(conn, "content-encoding") == []
    end

    uncompressed =
      conn(:get, "/0/0/0.svg")
      |> put_req_header("accept-encoding", "gzip")
      |> VectorTilePlug.call(config(server, compress: false))

    assert get_resp_header(uncompressed, "content-encoding") == []
    assert uncompressed.resp_body =~ "<svg"
  end

  test "applies configured styles independently", %{server: server} do
    put_tile(server, "/0/0/0.mvt", 3)

    colorful = config(server)

    styled =
      config(server,
        base_style: "detailed",
        styles: [%{"featureType" => "water", "stylers" => [%{"color" => "#010203"}]}]
      )

    assert request(colorful, :get, "/0/0/0.svg").resp_body !=
             request(styled, :get, "/0/0/0.svg").resp_body

    assert request(styled, :get, "/0/0/0.svg").resp_body =~ "#010203"
    assert LiveMap.TestTileServer.request_count(server, "/0/0/0.mvt") == 3
  end

  test "fetches and crops the parent tile when display zoom exceeds source max zoom", %{
    server: server
  } do
    put_tile(server, "/1/1/1.mvt")
    config = config(server, source_max_zoom: 1, max_display_zoom: 3)

    conn = request(config, :get, "/2/3/2.svg")

    assert conn.status == 200
    assert conn.resp_body =~ ~s(viewBox="0.5 0 0.5 0.5")
    assert conn.resp_body =~ ~s(data-live-map-zoom="2")
    assert LiveMap.TestTileServer.request_count(server, "/1/1/1.mvt") == 1
  end

  test "rejects invalid paths and unsupported methods without fetching upstream", %{
    server: server
  } do
    config = config(server, max_display_zoom: 2)

    for path <- [
          "/3/0/0.svg",
          "/1/2/0.svg",
          "/1/0/2.svg",
          "/1/0/0.png",
          "/1/0/0.svg.svg",
          "/bad"
        ] do
      assert request(config, :get, path).status == 404
    end

    conn = request(config, :post, "/0/0/0.svg")
    assert conn.status == 405
    assert get_resp_header(conn, "allow") == ["GET, HEAD"]
    assert LiveMap.TestTileServer.request_count(server, "/0/0/0.mvt") == 0
  end

  test "returns 502 for upstream and decoding failures", %{server: server} do
    LiveMap.TestTileServer.put_responses(server, "/0/0/0.mvt", [
      {500, [], "failure"},
      {200, [], "not an mvt"}
    ])

    config = config(server)

    assert request(config, :get, "/0/0/0.svg").status == 502
    assert request(config, :get, "/0/0/0.svg").status == 502
    assert LiveMap.TestTileServer.request_count(server, "/0/0/0.mvt") == 2
  end

  test "validates initialization options", %{server: server} do
    assert_raise ArgumentError, ~r/source must be an MVT/, fn ->
      VectorTilePlug.init(source: %{url: "/tiles/{z}/{x}/{y}.svg"})
    end

    assert_raise ArgumentError, ~r/max_display_zoom must be a non-negative integer/, fn ->
      config(server, max_display_zoom: -1)
    end

    assert_raise ArgumentError, ~r/base-style must be one of/, fn ->
      config(server, base_style: "unknown")
    end

    assert_raise ArgumentError, ~r/compress must be a boolean/, fn ->
      config(server, compress: :sometimes)
    end
  end

  defp request(config, method, path) do
    method
    |> conn(path)
    |> VectorTilePlug.call(config)
  end

  test "with drop_hidden, drops the elements that the styles of the endpoint hide", %{
    server: server
  } do
    put_tile(server, "/0/0/0.mvt", 2)
    source = %{url: server.base_url <> "/{z}/{x}/{y}.mvt"}
    hide_water = %{"featureType" => "water", "stylers" => [%{"visibility" => "off"}]}

    [full, dropped] =
      for source <- [source, Map.put(source, :drop_hidden, true)] do
        server
        |> config(source: source, styles: [hide_water])
        |> request(:get, "/0/0/0.svg")
      end

    assert full.resp_body =~
             ~s(<path class="live-map-shortbread-feature live-map-shortbread-role-water)

    refute dropped.resp_body =~
             ~s(<path class="live-map-shortbread-feature live-map-shortbread-role-water)

    assert get_resp_header(dropped, "etag") != get_resp_header(full, "etag")
  end

  defp config(server, opts \\ []) do
    source_max_zoom = Keyword.get(opts, :source_max_zoom, 14)

    defaults = [
      source: %{url: server.base_url <> "/{z}/{x}/{y}.mvt", max_zoom: source_max_zoom},
      max_age: 60
    ]

    VectorTilePlug.init(Keyword.merge(defaults, Keyword.delete(opts, :source_max_zoom)))
  end

  defp put_tile(server, path, count \\ 1) do
    responses = List.duplicate({200, [{"cache-control", "max-age=60"}], shortbread_tile()}, count)
    LiveMap.TestTileServer.put_responses(server, path, responses)
  end

  defp shortbread_tile do
    Path.expand("../fixtures/shortbread_fixture.mvt.base64", __DIR__)
    |> File.read!()
    |> String.replace(~r/\s+/, "")
    |> Base.decode64!()
  end
end
