defmodule LiveMap.VectorTile do
  @moduledoc """
  Renders a configured MVT source tile as a standalone SVG image.
  """

  import Bitwise, only: [<<<: 2]

  alias LiveMap.MVT
  alias LiveMap.Style
  alias LiveMap.Tile

  @type coordinate :: non_neg_integer()

  @doc """
  Fetches and renders the display tile at `zoom/x/y`.

  The source's `max_zoom` is respected by fetching and cropping the appropriate
  ancestor while still applying label and style rules for the display zoom.
  """
  @spec render(Tile.source(), non_neg_integer(), coordinate(), coordinate(), keyword()) ::
          {:ok, binary()} | {:error, term()}
  def render(source, zoom, x, y, opts \\ [])
      when is_integer(zoom) and zoom >= 0 and is_integer(x) and x >= 0 and is_integer(y) and
             y >= 0 do
    source = Tile.normalize_source(source)

    if source.type != :mvt do
      raise ArgumentError, "LiveMap.VectorTile.render/5 requires an MVT tile source"
    end

    with {:ok, data} <- fetch(source, zoom, x, y),
         do: render_data(data, source, zoom, x, y, opts)
  end

  @doc false
  # The first step of `render/5`: the data of the source tile of a display
  # tile, with no gzip.
  @spec fetch(Tile.source(), non_neg_integer(), coordinate(), coordinate()) ::
          {:ok, binary()} | {:error, term()}
  def fetch(source, zoom, x, y) do
    {source_zoom, scale} = source_zoom(source, zoom)
    source_tile = %{z: source_zoom, x: div(x, scale), y: div(y, scale)}

    with {:ok, body} <- Tile.fetch_vector_tile(source, source_tile), do: MVT.gunzip(body)
  end

  @doc false
  # The second step of `render/5`: the SVG of a display tile, from the data
  # of its source tile.
  @spec render_data(
          binary(),
          Tile.source(),
          non_neg_integer(),
          coordinate(),
          coordinate(),
          keyword()
        ) :: {:ok, binary()} | {:error, term()}
  def render_data(data, source, zoom, x, y, opts) do
    {source_zoom, scale} = source_zoom(source, zoom)

    custom_css =
      Keyword.get_lazy(opts, :custom_css, fn ->
        Style.to_css(Keyword.get(opts, :styles, []), Keyword.get(opts, :base_style, "colorful"))
      end)

    id_prefix =
      Keyword.get_lazy(opts, :id_prefix, fn ->
        hash =
          :crypto.hash(:sha256, :erlang.term_to_binary({source, zoom, x, y, custom_css}))
          |> Base.encode16(case: :lower)
          |> binary_part(0, 16)

        "live-map-vector-tile-#{hash}"
      end)

    with {:ok, svg} <-
           MVT.decode(data,
             id_prefix: id_prefix,
             custom_css: custom_css,
             zoom: zoom,
             source_zoom: source_zoom,
             schema: source[:schema],
             drop_hidden: source[:drop_hidden] == true
           ) do
      svg = svg |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
      {:ok, put_overzoom_view_box(svg, x, y, scale)}
    end
  end

  # The modules that make the SVG from the data of a tile.
  @renderer [
    LiveMap.MVT,
    LiveMap.MVT.OpenMapTiles,
    LiveMap.MVT.Protomaps,
    LiveMap.MVT.Visibility,
    __MODULE__
  ]

  @doc false
  def renderer, do: @renderer

  @doc false
  # The version of the code of the renderer. With the same version, the same
  # data and the same options, the SVG is the same.
  @spec renderer_version() :: binary()
  def renderer_version, do: Enum.map_join(@renderer, & &1.module_info(:md5))

  # The zoom of the source tile, and the number of display tiles on its side.
  defp source_zoom(source, zoom) do
    source_zoom = min(zoom, source.max_zoom || zoom)
    {source_zoom, 1 <<< (zoom - source_zoom)}
  end

  defp put_overzoom_view_box(svg, _x, _y, 1), do: svg

  defp put_overzoom_view_box(svg, x, y, scale) do
    size = 1 / scale

    view_box =
      Enum.map_join([rem(x, scale) * size, rem(y, scale) * size, size, size], " ", fn number ->
        number
        |> :erlang.float_to_binary(decimals: 12)
        |> String.trim_trailing("0")
        |> String.trim_trailing(".")
      end)

    String.replace(svg, ~s(viewBox="0 0 1 1"), ~s(viewBox="#{view_box}"), global: false)
  end
end
