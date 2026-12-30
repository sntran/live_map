defmodule LiveMap.VectorTile.Plug do
  @moduledoc """
  A mountable Plug that renders a trusted MVT source as standalone SVG tiles.

  Mount it with `forward/3` and point a LiveMap SVG `tile_source` at the same
  path. Upstream source URLs and headers come only from Plug initialization;
  request data selects tile coordinates and never an arbitrary upstream URL.

  The endpoint negotiates gzip responses by default. Set `compress: false` when
  compression is handled by a reverse proxy or CDN.

  The `ETag` of a tile comes from the data of its source, the configuration and
  the version of the renderer. When the client has the tile (`If-None-Match`),
  the Plug gets the data of the source and answers `304` with no render.

  Rendered tiles are not retained in process. Applications can compose this
  Plug behind their preferred cache by initializing it once and calling it
  after a cache miss.
  """

  @behaviour Plug

  import Bitwise, only: [<<<: 2]
  import Plug.Conn

  require Logger

  alias LiveMap.Style
  alias LiveMap.Tile
  alias LiveMap.VectorTile

  @default_max_display_zoom 22
  @default_max_age 86_400

  @impl true
  def init(opts) when is_list(opts) do
    source = opts |> Keyword.fetch!(:source) |> Tile.normalize_source()

    if source.type != :mvt do
      raise ArgumentError, "LiveMap.VectorTile.Plug source must be an MVT tile source"
    end

    base_style = Keyword.get(opts, :base_style, "colorful")
    styles = Keyword.get(opts, :styles, [])
    custom_css = Style.to_css(styles, base_style)
    max_display_zoom = non_negative_option!(opts, :max_display_zoom, @default_max_display_zoom)
    max_age = non_negative_option!(opts, :max_age, @default_max_age)
    compress = boolean_option!(opts, :compress, true)

    # The same on each node and after each restart: the order of the keys of a
    # map is not, without `:deterministic`.
    profile =
      :crypto.hash(:sha256, :erlang.term_to_binary({source, custom_css}, [:deterministic]))
      |> Base.encode16(case: :lower)

    %{
      source: source,
      base_style: base_style,
      styles: styles,
      custom_css: custom_css,
      max_display_zoom: max_display_zoom,
      max_age: max_age,
      compress: compress,
      profile: profile
    }
  end

  @impl true
  def call(%Plug.Conn{method: method} = conn, config) when method in ["GET", "HEAD"] do
    case parse_tile(conn.path_info, config.max_display_zoom) do
      {:ok, {zoom, x, y}} -> serve_tile(conn, config, zoom, x, y)
      :error -> send_error(conn, 404, "vector tile not found")
    end
  end

  def call(conn, _config) do
    conn
    |> put_resp_header("allow", "GET, HEAD")
    |> send_error(405, "method not allowed")
  end

  # The ETag comes from the data of the source, so a client that has the tile
  # gets its answer before the render and the compression.
  defp serve_tile(conn, config, zoom, x, y) do
    gzip? = config.compress and accepts_gzip?(conn)

    with {:ok, data} <- VectorTile.fetch(config.source, zoom, x, y),
         etag = etag(config, "#{zoom}/#{x}/#{y}", data, gzip?),
         {:ok, status, body} <- representation(conn, config, {zoom, x, y}, data, etag, gzip?) do
      conn
      |> put_resp_content_type("image/svg+xml", "utf-8")
      |> put_resp_header("cache-control", "public, max-age=#{config.max_age}")
      |> put_resp_header("vary", "accept-encoding")
      |> put_resp_header("etag", etag)
      |> maybe_put_content_encoding(gzip?)
      |> send_resp(status, body)
    else
      {:error, reason} -> log_and_send_failure(conn, zoom, x, y, reason)
    end
  end

  defp representation(conn, config, {zoom, x, y}, data, etag, gzip?) do
    known = if_none_match(conn)

    if etag in known do
      {:ok, 304, ""}
    else
      options = [
        custom_css: config.custom_css,
        id_prefix: "live-map-vector-tile-#{config.profile}-#{zoom}-#{x}-#{y}"
      ]

      with {:ok, svg} <- VectorTile.render_data(data, config.source, zoom, x, y, options) do
        cond do
          # Each tile matches "*", but only a render tells if there is one.
          "*" in known -> {:ok, 304, ""}
          conn.method == "HEAD" -> {:ok, 200, ""}
          gzip? -> {:ok, 200, :zlib.gzip(svg)}
          true -> {:ok, 200, svg}
        end
      end
    end
  end

  # All that makes the bytes of a response: the source and the CSS (in the
  # profile), the code of the renderer, the place of the tile, its data, and
  # the compression.
  defp etag(config, tile, data, gzip?) do
    hash =
      :crypto.hash(:sha256, [config.profile, VectorTile.renderer_version(), tile, ?:, data])
      |> Base.encode16(case: :lower)

    if gzip?, do: ~s("#{hash}-gzip"), else: ~s("#{hash}")
  end

  defp maybe_put_content_encoding(conn, false), do: conn

  defp maybe_put_content_encoding(conn, true),
    do: put_resp_header(conn, "content-encoding", "gzip")

  defp accepts_gzip?(conn) do
    conn
    |> get_req_header("accept-encoding")
    |> Enum.flat_map(&String.split(&1, ","))
    |> accepted_encoding_quality("gzip")
    |> Kernel.>(0.0)
  end

  defp accepted_encoding_quality(values, encoding) do
    parsed = Enum.map(values, &parse_encoding/1)

    case Enum.filter(parsed, fn {name, _quality} -> name == encoding end) do
      [] -> wildcard_quality(parsed)
      explicit -> explicit |> Enum.map(&elem(&1, 1)) |> Enum.max()
    end
  end

  defp wildcard_quality(parsed) do
    parsed
    |> Enum.filter(fn {name, _quality} -> name == "*" end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.max(fn -> 0.0 end)
  end

  defp parse_encoding(value) do
    [name | parameters] = value |> String.downcase() |> String.split(";")

    quality =
      Enum.find_value(parameters, 1.0, fn parameter ->
        case String.split(parameter, "=", parts: 2) do
          [key, quality] ->
            if String.trim(key) == "q", do: parse_quality(quality)

          _other ->
            nil
        end
      end)

    {String.trim(name), quality}
  end

  defp parse_quality(value) do
    case value |> String.trim() |> Float.parse() do
      {quality, ""} when quality >= 0.0 and quality <= 1.0 -> quality
      _invalid -> 0.0
    end
  end

  # The ETags of the tiles that the client has.
  defp if_none_match(conn) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("W/")))
  end

  defp log_and_send_failure(conn, zoom, x, y, reason) do
    Logger.error("LiveMap.VectorTile.Plug failed to render #{zoom}/#{x}/#{y}: #{inspect(reason)}")

    send_error(conn, 502, "failed to render vector tile")
  end

  defp send_error(conn, status, message) do
    conn
    |> put_resp_content_type("text/plain")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, if(conn.method == "HEAD", do: "", else: message))
  end

  defp parse_tile([zoom, x, y_svg], max_display_zoom) do
    with {zoom, ""} <- Integer.parse(zoom),
         {x, ""} <- Integer.parse(x),
         {y, ""} <- parse_svg_y(y_svg),
         true <- zoom >= 0 and zoom <= max_display_zoom,
         limit = 1 <<< zoom,
         true <- x >= 0 and x < limit and y >= 0 and y < limit do
      {:ok, {zoom, x, y}}
    else
      _invalid -> :error
    end
  end

  defp parse_tile(_path_info, _max_display_zoom), do: :error

  defp parse_svg_y(value) do
    suffix_size = byte_size(".svg")

    if byte_size(value) > suffix_size and String.ends_with?(value, ".svg") do
      value
      |> binary_part(0, byte_size(value) - suffix_size)
      |> Integer.parse()
    else
      :error
    end
  end

  defp non_negative_option!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value >= 0 ->
        value

      value ->
        raise ArgumentError, "#{key} must be a non-negative integer, got: #{inspect(value)}"
    end
  end

  defp boolean_option!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_boolean(value) -> value
      value -> raise ArgumentError, "#{key} must be a boolean, got: #{inspect(value)}"
    end
  end
end
