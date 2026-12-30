defmodule LiveMap.Tile do
  @moduledoc """
  This module contains functions to manipulate map tiles.
  """

  require Logger

  alias :math, as: Math
  alias __MODULE__, as: Tile
  alias LiveMap.MVT

  @type latitude :: number()
  @type longitude :: number()
  @type zoom :: non_neg_integer()
  @type x :: non_neg_integer()
  @type y :: non_neg_integer()
  @type source_type :: :raster | :svg | :mvt
  @type source :: %{
          required(:type) => source_type(),
          required(:url) => String.t(),
          required(:headers) => [{String.t(), String.t()}],
          optional(:version) => String.t() | nil,
          optional(:max_zoom) => non_neg_integer() | nil,
          optional(:attribution) => String.t(),
          optional(:attribution_url) => String.t(),
          optional(:schema) => String.t(),
          optional(:drop_hidden) => true
        }
  @type prepared_tile_layer :: %{
          required(:source) => source(),
          required(:defs) => list(),
          optional(:def_ids) => list(String.t()),
          optional(:definitions) => map(),
          optional(:definition_order) => list(String.t()),
          optional(:cached_tiles) => %{optional(String.t()) => map()},
          optional(:cache_order) => list(String.t()),
          required(:tiles) => list(map())
        }

  @type vector_tile_delta :: %{
          optional(:def_id) => String.t(),
          optional(:definition) => map(),
          optional(:error) => map(),
          required(:tiles) => list(map())
        }

  @enforce_keys [:x, :y, :z]
  defstruct [:latitude, :longitude, :raw_x, :raw_y, :x, :y, :z]

  @type t :: %__MODULE__{
          latitude: latitude(),
          longitude: longitude(),
          raw_x: number(),
          raw_y: number(),
          x: x(),
          y: y(),
          z: zoom()
        }

  # Use Bitwise operations for performant 2^z calculation.
  import Bitwise, only: [<<<: 2]
  # Precalculates at compile time to avoid calling :math.pi
  # and performing a division at runtime.
  @pi Math.pi()
  @deg_to_rad @pi / 180.0
  @rad_to_deg 180.0 / @pi
  @tile_size 256
  @default_source %{
    type: :raster,
    url: "https://tile.openstreetmap.org/{zoom}/{x}/{y}.png",
    version: nil,
    max_zoom: nil,
    headers: []
  }
  @default_vector_source %{
    type: :mvt,
    url: "https://vector.openstreetmap.org/$VERSION/{zoom}/{x}/{y}.mvt",
    version: "shortbread_v1",
    max_zoom: 14,
    headers: []
  }
  @default_physical_source %{
    type: :raster,
    url:
      "https://server.arcgisonline.com/ArcGIS/rest/services/World_Physical_Map/MapServer/tile/{z}/{y}/{x}",
    version: nil,
    max_zoom: 8,
    headers: [],
    attribution:
      "Physical map: U.S. National Park Service · Map data © OpenStreetMap contributors",
    attribution_url: "https://goto.arcgisonline.com/maps/World_Physical_Map"
  }
  @default_mvt_max_zoom 14
  @default_vector_tile_cache_size 64
  @default_user_agent "LiveMap/#{Application.spec(:live_map, :vsn) || "dev"}"
  @req_module :"Elixir.Req"

  @doc """
  Returns the default raster tile source.

  Examples:

      iex> LiveMap.Tile.default_source().type
      :raster

  """
  @spec default_source() :: source()
  def default_source, do: @default_source

  @doc """
  Returns the default Shortbread-compatible OpenStreetMap vector tile source.

  Examples:

      iex> LiveMap.Tile.default_vector_source().type
      :mvt

  """
  @spec default_vector_source() :: source()
  def default_vector_source, do: @default_vector_source

  @doc """
  Returns the default Web Mercator physical raster underlay.

  The source is the U.S. National Park Service Natural Earth physical map
  published through ArcGIS Online.

  Examples:

      iex> LiveMap.Tile.default_physical_source().type
      :raster

  """
  @spec default_physical_source() :: source()
  def default_physical_source, do: @default_physical_source

  @doc false
  @spec fetch_vector_tile(source(), %{
          required(:x) => x(),
          required(:y) => y(),
          required(:z) => zoom()
        }) ::
          {:ok, binary()} | {:error, term()}
  def fetch_vector_tile(source, %{x: _x, y: _y, z: _z} = tile) do
    source = normalize_source(source)

    if source.type != :mvt do
      raise ArgumentError, "fetch_vector_tile/2 requires an MVT tile source"
    end

    fetch_source_tile(source, tile)
  end

  # The bytes of a tile of a source: from its PMTiles archive, or from the
  # URL of its template.
  defp fetch_source_tile(%{archive: :pmtiles, url: url} = source, tile) do
    unless String.starts_with?(url, "file://"), do: ensure_req!()

    LiveMap.PMTiles.tile(url, tile.z, tile.x, tile.y,
      headers: merge_default_headers(source.headers)
    )
  end

  defp fetch_source_tile(source, tile) do
    ensure_req!()
    fetch_vector_body(expand_url(source, tile), source.headers)
  end

  @doc """
  Retrieves a tile at certain coordinates and zoom level.

  Based on https://wiki.openstreetmap.org/wiki/Slippy_map_tilenames.

  Examples:

      iex> tile = LiveMap.Tile.at(0, 0, 0)
      iex> Kernel.match?(%Tile{x: 0, y: 0}, tile)
      true

      iex> tile = LiveMap.Tile.at(360, 170.1022, 0)
      iex> Kernel.match?(%Tile{x: 0, y: 0}, tile)
      true

      iex> tile = LiveMap.Tile.at(47.47607, 7.56198, 16)
      iex> Kernel.match?(%Tile{x: 34144, y: 22923}, tile)
      true

  """
  @spec at(latitude(), longitude(), zoom()) :: t()
  def at(latitude, longitude, zoom) when is_integer(zoom) do
    x = Tile.x(longitude, zoom)
    y = Tile.y(latitude, zoom)

    %Tile{
      latitude: latitude,
      longitude: longitude,
      raw_x: x,
      raw_y: y,
      x: floor(x),
      y: floor(y),
      z: zoom
    }
  end

  @doc """
  Converts a longitude at certain zoom to tile x number

  Notes that the return value is not rounded. If used with slippy map,
  round it down to the nearest integer.

  Examples:

      iex> floor(Tile.x(0, 0))
      0

      iex> floor(Tile.x(170.1022, 0))
      0

      iex> floor(Tile.x(7.56198, 16))
      34144

  """
  @spec x(longitude(), zoom()) :: number()
  def x(longitude, zoom) do
    (1 <<< zoom) * ((longitude + 180) / 360)
  end

  @doc """
  Converts a latitude at certain zoom to tile y number

  Notes that the return value is not rounded. If used with slippy map,
  round it down to the nearest integer.

  Examples:

      iex> floor(Tile.y(0, 0))
      0

      iex> floor(Tile.y(360, 0))
      0

      iex> floor(Tile.y(47.47607, 16))
      22923

  """
  @spec y(latitude(), zoom()) :: number()
  def y(latitude, zoom) do
    radian = latitude * @deg_to_rad
    r = Math.log(Math.tan(radian) + 1 / Math.cos(radian)) / @pi
    (1 <<< zoom) * (1 - r) / 2
  end

  @doc """
  Converts a tile x number to longitude at certain zoom level.

  Examples:

      iex> Tile.longitude(0, 0)
      -180.0

      iex> Tile.longitude(34144, 16)
      7.55859375
  """
  @spec longitude(x(), zoom()) :: longitude()
  def longitude(x, zoom) do
    x / (1 <<< zoom) * 360 - 180
  end

  @doc """
  Converts a tile y number to latitude at certain zoom level.

  Examples:

      iex> Tile.latitude(0, 0)
      85.0511287798066

      iex> Tile.latitude(22923, 16)
      47.47637579720934
  """
  @spec latitude(y(), zoom()) :: latitude()
  def latitude(y, zoom) do
    Math.atan(Math.sinh(@pi * (1 - 2 * y / (1 <<< zoom)))) * @rad_to_deg
  end

  @doc """
  Maps tiles around a center tile that covers a rectangle box.

  Note that by default, the resulting tiles do not have latitude and longitude
  coordinates. If such values are desired, use the last parameter to provide
  a custom mapper function to also load the coordinates.

  Examples:

      iex> center = LiveMap.Tile.at(0, 0, 0)
      iex> [tile] = LiveMap.Tile.map(center, 256, 256)
      iex> {tile.x, tile.y, tile.z}
      {0, 0, 0}

      # At zoom 1, 4 tiles are used on a 512x512 map.
      iex> center = LiveMap.Tile.at(0, 0, 1)
      iex> tiles = LiveMap.Tile.map(center, 512, 512)
      iex> Enum.map(tiles, fn %{x: x, y: y} -> {x, y} end)
      [{0, 0}, {0, 1}, {1, 0}, {1, 1}]

      # Can also pass a mapper function to transform the tiles.
      iex> center = LiveMap.Tile.at(0, 0, 1)
      iex> LiveMap.Tile.map(center, 512, 512, fn %{x: x, y: y} -> {x, y} end)
      [{0, 0}, {0, 1}, {1, 0}, {1, 1}]

  """
  @spec map(t(), number(), number(), function()) :: list()
  def map(center, width, height, mapper \\ &Function.identity/1)

  def map(%Tile{raw_x: center_x, raw_y: center_y, z: zoom}, width, height, mapper)
      when zoom >= 0 do
    half_width = 0.5 * abs(width) / @tile_size
    half_height = 0.5 * abs(height) / @tile_size

    x_min = floor(center_x - half_width)
    y_min = floor(center_y - half_height)
    x_max = ceil(center_x + half_width)
    y_max = ceil(center_y + half_height)

    if x_max <= x_min or y_max <= y_min do
      []
    else
      n = 1 <<< zoom

      for x <- x_min..(x_max - 1),
          y <- y_min..(y_max - 1),
          y >= 0,
          y < n do
        mapper.(%Tile{
          raw_x: x,
          raw_y: y,
          x: x,
          y: y,
          z: zoom
        })
      end
    end
  end

  @doc """
  Maps tiles around a center coordinates and zoom that covers a rectangle box.

  The coordinates and zoom are used to generate a `Tile` and pass to `map/4`.

  Examples:

      iex> [center] = LiveMap.Tile.map(0, 0, 0, 256, 256)
      iex> center.x
      0
      iex> center.y
      0

  """
  @spec map(latitude(), longitude(), zoom(), number(), number(), function()) :: list()
  def map(latitude, longitude, zoom, width, height, mapper \\ &Function.identity/1) do
    center = Tile.at(latitude, longitude, zoom)
    Tile.map(center, width, height, mapper)
  end

  @doc """
  Normalizes a tile source and prepares renderable tile layer data.

  Raster sources are expanded into `<image>` tile entries. Vector sources are
  fetched with Req, decoded through LiveMap's internal MVT decoder, and returned
  as shared SVG definitions plus per-tile `<use>` entries.

  Examples:

      iex> layer = LiveMap.Tile.prepare_layer([%{x: 0, y: 0, z: 0}], %{url: "https://tiles.example.com/{z}/{x}/{y}.png"})
      iex> layer.source.type
      :raster
      iex> hd(layer.tiles).href
      "https://tiles.example.com/0/0/0.png"

  """
  @spec prepare_layer(list(map()), map() | nil, map()) :: prepared_tile_layer()
  def prepare_layer(tiles, source, existing_layer \\ %{defs: [], tiles: []})
      when is_list(tiles) do
    source = normalize_source(source)

    case source.type do
      type when type in [:raster, :svg] ->
        %{
          source: source,
          defs: [],
          tiles: Enum.map(tiles, &prepare_image_tile(&1, source))
        }

      :mvt ->
        ensure_req!()

        definitions = layer_definitions(existing_layer)
        definition_order = layer_definition_order(existing_layer, definitions)
        cached_tiles = layer_cached_tiles(existing_layer, definitions)
        cache_order = layer_cache_order(existing_layer, cached_tiles)

        {prepared_tiles, reused_cache_keys} =
          Enum.map_reduce(tiles, [], fn tile, reused_keys ->
            display_tile = format_display_tile(tile)

            case Map.get(cached_tiles, display_tile) do
              nil ->
                {prepared_tile, fallback_key} =
                  prepare_missing_tile(tile, source, cached_tiles, definitions)

                keys = if fallback_key, do: [fallback_key | reused_keys], else: reused_keys
                {prepared_tile, keys}

              cached_tile ->
                {cached_tile, [display_tile | reused_keys]}
            end
          end)

        cache_order = Enum.reduce(reused_cache_keys, cache_order, &touch_cache_key(&2, &1))

        {cached_tiles, cache_order} =
          cache_ready_tiles(cached_tiles, cache_order, prepared_tiles, definitions)

        %{
          source: source,
          tiles: prepared_tiles
        }
        |> put_vector_cache(definitions, definition_order, cached_tiles, cache_order)
    end
  end

  @doc """
  Fetches and decodes the vector layer for the given tiles and source.
  """
  def fetch_vector_layer(
        tiles,
        source,
        custom_css \\ "",
        existing_layer \\ %{defs: [], tiles: []}
      ) do
    source = normalize_source(source)

    if source.type == :mvt do
      prepared_layer = prepare_layer(tiles, source, existing_layer)

      tiles
      |> build_pending_vector_requests(prepared_layer, source, custom_css)
      |> fetch_vector_results()
      |> Enum.reduce(prepared_layer, fn {request, result}, layer ->
        merge_vector_delta(layer, prepare_vector_delta(request, result))
      end)
      |> complete_vector_layer()
    else
      prepare_layer(tiles, source, existing_layer)
    end
  end

  @doc false
  @spec stream_vector_layer(
          list(map()),
          map(),
          String.t(),
          %{required(:tiles) => list(map()), optional(any()) => any()},
          (vector_tile_delta() -> any())
        ) :: :ok
  def stream_vector_layer(tiles, source, custom_css, prepared_layer, on_result)
      when is_list(tiles) and is_function(on_result, 1) do
    source = normalize_source(source)

    if source.type != :mvt do
      raise ArgumentError, "stream_vector_layer/5 requires an MVT tile source"
    end

    tiles
    |> build_pending_vector_requests(prepared_layer, source, custom_css)
    |> fetch_vector_results()
    |> Enum.each(fn {request, result} -> on_result.(prepare_vector_delta(request, result)) end)

    :ok
  end

  @doc false
  @spec merge_vector_delta(map(), vector_tile_delta()) :: map()
  def merge_vector_delta(layer, delta) do
    new_tiles = delta.tiles ++ waiting_tiles(layer.tiles, delta)
    replacement_tiles = Map.new(new_tiles, &{&1.display_tile, &1})

    tiles =
      Enum.map(layer.tiles, fn tile ->
        Map.get(replacement_tiles, tile[:display_tile], tile)
      end)

    definitions = layer_definitions(layer)
    definition_order = layer_definition_order(layer, definitions)

    {definitions, definition_order} =
      put_definition(definitions, definition_order, delta[:definition])

    cached_tiles = layer_cached_tiles(layer, definitions)
    cache_order = layer_cache_order(layer, cached_tiles)

    {cached_tiles, cache_order} =
      cache_ready_tiles(cached_tiles, cache_order, new_tiles, definitions)

    layer
    |> Map.put(:tiles, tiles)
    |> put_vector_cache(definitions, definition_order, cached_tiles, cache_order)
  end

  # The tiles that wait for the definition of a delta, but came into the view
  # after its request: the delta does not have them.
  defp waiting_tiles(tiles, %{def_id: def_id} = delta) do
    for %{state: "loading", request: %{def_id: ^def_id} = request} <- tiles do
      case delta do
        %{error: error} -> prepare_error_tile(request.display_tile, error)
        _ready -> prepare_vector_tile(request.display_tile, request)
      end
    end
  end

  defp waiting_tiles(_tiles, _delta), do: []

  @doc false
  # The tiles of a layer that wait for a definition that no request in
  # `requests`, a map with the IDs of the definitions as its keys, gets.
  @spec tiles_to_request(map(), map()) :: list(map())
  def tiles_to_request(layer, requests) do
    Enum.filter(layer.tiles, fn tile ->
      tile.state == "loading" and not is_map_key(requests, tile[:request][:def_id])
    end)
  end

  @doc false
  # The tiles that still wait when the requests end are errors, but not the
  # tiles of the other `requests`.
  @spec complete_vector_layer(map(), map()) :: map()
  def complete_vector_layer(layer, requests \\ %{}) do
    error = sanitize_error(:fetch, :task_exit)
    lost = layer |> tiles_to_request(requests) |> MapSet.new(& &1.display_tile)

    tiles =
      Enum.map(layer.tiles, fn tile ->
        if MapSet.member?(lost, tile[:display_tile]),
          do: prepare_error_tile(tile, error),
          else: tile
      end)

    %{layer | tiles: tiles}
  end

  defp prepare_image_tile(tile, source) do
    display_tile = format_display_tile(tile)
    source_zoom = min(tile.z, source.max_zoom || tile.z)
    overzoom_levels = tile.z - source_zoom
    overzoom_scale = 1 <<< overzoom_levels

    n = 1 <<< tile.z
    display_x = rem(rem(tile.x, n) + n, n)
    display_y = tile.y
    source_x = div(display_x, overzoom_scale)
    source_y = div(display_y, overzoom_scale)

    tile = %{
      type: if(source.type == :svg, do: :svg_image, else: :image),
      x: tile.x * 256,
      y: tile.y * 256,
      width: 256,
      height: 256,
      href: expand_url(source, %{x: source_x, y: source_y, z: source_zoom})
    }

    tile =
      if source.type == :svg,
        do: Map.put(tile, :display_tile, display_tile),
        else: tile

    case raster_child_view_box(display_x, display_y, overzoom_scale) do
      nil -> tile
      view_box -> Map.put(tile, :view_box, view_box)
    end
  end

  defp raster_child_view_box(_x, _y, 1), do: nil

  defp raster_child_view_box(x, y, overzoom_scale) do
    child_size = 256 / overzoom_scale
    child_x = rem(x, overzoom_scale) * child_size
    child_y = rem(y, overzoom_scale) * child_size

    Enum.map_join([child_x, child_y, child_size, child_size], " ", &format_number/1)
  end

  defp build_vector_requests(tiles, source, custom_css) do
    Enum.reduce(tiles, %{}, fn tile, requests ->
      request = vector_request(tile, source, custom_css)

      Map.update(requests, request.key, request, fn existing ->
        %{existing | display_tiles: [request.display_tile | existing.display_tiles]}
      end)
    end)
  end

  defp build_pending_vector_requests(tiles, prepared_layer, source, custom_css) do
    pending_display_tiles =
      prepared_layer.tiles
      |> Enum.filter(&(&1.state == "loading"))
      |> MapSet.new(& &1.display_tile)

    tiles
    |> Enum.filter(&MapSet.member?(pending_display_tiles, format_display_tile(&1)))
    |> build_vector_requests(source, custom_css)
  end

  defp vector_request(tile, source, custom_css) do
    source_zoom = min(tile.z, source.max_zoom || tile.z)
    overzoom_levels = tile.z - source_zoom
    overzoom_scale = 1 <<< overzoom_levels

    n = 1 <<< tile.z
    fetch_x = rem(rem(tile.x, n) + n, n)
    fetch_y = tile.y

    source_tile = %{
      x: div(fetch_x, overzoom_scale),
      y: div(fetch_y, overzoom_scale),
      z: source_zoom
    }

    source_url = expand_url(source, source_tile)
    source_key = {source_zoom, source_tile.x, source_tile.y, Enum.sort(source.headers)}

    def_id =
      "live-map-vector-source-#{source_zoom}-#{source_tile.x}-#{source_tile.y}-display-#{tile.z}-#{short_hash(source_url)}"

    display_tile = %{
      display_tile: format_display_tile(tile),
      z: tile.z,
      x: tile.x * 256,
      y: tile.y * 256,
      width: 256,
      height: 256,
      source_tile: source_tile,
      view_box: child_view_box(fetch_x, fetch_y, overzoom_scale)
    }

    %{
      key: source_key,
      url: source_url,
      source: source,
      headers: source.headers,
      def_id: def_id,
      display_zoom: tile.z,
      source_tile: source_tile,
      display_tile: display_tile,
      display_tiles: [display_tile],
      custom_css: custom_css
    }
  end

  defp fetch_vector_results(requests) do
    requests
    |> Map.values()
    |> Task.async_stream(&fetch_vector_request/1,
      max_concurrency: vector_tile_concurrency(),
      timeout: 30_000,
      ordered: false,
      zip_input_on_exit: true
    )
    |> Stream.flat_map(fn
      {:ok, {request, result}} ->
        [{request, result}]

      {:exit, {request, reason}} ->
        Logger.error("LiveMap vector tile task exited: #{inspect(reason)}")
        [{request, {:error, sanitize_error(:fetch, reason)}}]
    end)
  end

  defp fetch_vector_request(request) do
    result =
      case fetch_source_tile(request.source, request.source_tile) do
        {:ok, body} ->
          case MVT.decode(body,
                 id_prefix: request.def_id,
                 custom_css: request.custom_css,
                 zoom: request.display_zoom,
                 source_zoom: request.source_tile.z,
                 schema: request.source[:schema],
                 drop_hidden: request.source[:drop_hidden] == true
               ) do
            {:ok, svg} ->
              {:ok, svg |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()}

            {:error, reason} ->
              Logger.error(
                "LiveMap failed to decode vector tile #{request.url}: #{inspect(reason)}"
              )

              {:error, sanitize_error(:decode, reason)}
          end

        {:error, reason} ->
          Logger.error("LiveMap failed to fetch vector tile #{request.url}: #{inspect(reason)}")
          {:error, sanitize_error(:fetch, reason)}
      end

    {request, result}
  end

  # The reader of the tiles knows gzip only. With `compressed: true`, Req also
  # asks for brotli and zstd when the application has their packages.
  defp fetch_vector_body(url, headers) do
    options = [
      headers: headers |> merge_default_headers() |> put_new_header("accept-encoding", "gzip"),
      compressed: false,
      raw: true,
      decode_body: false,
      http_errors: :return,
      retry: false
    ]

    case apply(@req_module, :get, [url, options]) do
      {:ok, %{status: status} = response} when status >= 200 and status < 300 ->
        case unknown_encoding(response) do
          nil -> {:ok, normalize_response_body(Map.get(response, :body, ""))}
          encoding -> {:error, {:unsupported_content_encoding, encoding}}
        end

      {:ok, %{status: status}} when is_integer(status) ->
        {:error, {:http_status, status}}

      {:error, exception} ->
        {:error, normalize_req_error(exception)}
    end
  end

  # A server can send brotli or zstd also when the request accepts only gzip.
  # The other names are not errors: some servers give a wrong name to data
  # that the reader knows.
  defp unknown_encoding(response) do
    response.headers
    |> Map.get("content-encoding", [])
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.find(&(&1 in ["br", "zstd"]))
  end

  defp prepare_vector_tile(display_tile, request) do
    %{
      type: :svg_use,
      def_id: request.def_id,
      display_tile: display_tile.display_tile,
      z: display_tile.z,
      x: display_tile.x,
      y: display_tile.y,
      width: display_tile.width,
      height: display_tile.height,
      view_box: display_tile.view_box,
      state: "ready",
      source_tile: format_source_tile(display_tile.source_tile)
    }
  end

  defp prepare_error_tile(display_tile, error_meta) do
    %{
      type: :error,
      display_tile: display_tile.display_tile,
      z: display_tile.z,
      x: display_tile.x,
      y: display_tile.y,
      width: display_tile.width,
      height: display_tile.height,
      state: "error",
      error_kind: error_meta.kind,
      error_reason: error_meta.reason,
      source_tile: formatted_source_tile(display_tile.source_tile)
    }
  end

  defp prepare_missing_tile(tile, source, cached_tiles, definitions) do
    request = vector_request(tile, source, "")
    display_tile = request.display_tile

    if Map.has_key?(definitions, request.def_id) do
      {prepare_vector_tile(display_tile, request), nil}
    else
      prepare_loading_tile(display_tile, request.def_id)
      |> maybe_put_parent_placeholder(tile, cached_tiles, definitions)
    end
  end

  defp prepare_loading_tile(display_tile, def_id) do
    %{
      type: :svg_use,
      state: "loading",
      display_tile: display_tile.display_tile,
      z: display_tile.z,
      x: display_tile.x,
      y: display_tile.y,
      width: display_tile.width,
      height: display_tile.height,
      view_box: "0 0 256 256",
      def_id: "loading-#{display_tile.display_tile}",
      source_tile: format_source_tile(display_tile.source_tile),
      request: %{def_id: def_id, display_tile: display_tile}
    }
  end

  defp maybe_put_parent_placeholder(
         loading_tile,
         tile,
         cached_tiles,
         definitions
       ) do
    case find_cached_ancestor(tile, cached_tiles, definitions) do
      {ancestor_key, ancestor_tile, ancestor_coords} ->
        {%{
           loading_tile
           | def_id: ancestor_tile.def_id,
             view_box: fallback_view_box(tile, ancestor_coords, ancestor_tile)
         }
         |> Map.put(:placeholder, true)
         |> Map.put(:fallback_tile, ancestor_key), ancestor_key}

      nil ->
        {loading_tile, nil}
    end
  end

  defp prepare_vector_delta(request, {:ok, svg_binary}) do
    definition = %{
      id: request.def_id,
      content:
        Phoenix.HTML.raw(inject_definition_id(svg_binary, request.def_id, request.source_tile))
    }

    %{
      def_id: request.def_id,
      definition: definition,
      tiles: Enum.map(request.display_tiles, &prepare_vector_tile(&1, request))
    }
  end

  defp prepare_vector_delta(request, {:error, error_meta}) do
    %{
      def_id: request.def_id,
      error: error_meta,
      tiles: Enum.map(request.display_tiles, &prepare_error_tile(&1, error_meta))
    }
  end

  @doc false
  @spec normalize_source(map() | nil) :: source()
  def normalize_source(nil), do: @default_source

  def normalize_source(source) when is_map(source) do
    url = source[:url] || source["url"] || raise ArgumentError, "source.url is required"
    normalized_url = normalize_url(url)
    type = source[:type] || source["type"] || infer_source_type(normalized_url)
    version = source[:version] || source["version"]
    max_zoom = source[:max_zoom] || source["max_zoom"]
    headers = normalize_headers(source[:headers] || source["headers"] || [])
    attribution = source[:attribution] || source["attribution"]
    attribution_url = source[:attribution_url] || source["attribution_url"]
    schema = source[:schema] || source["schema"]
    drop_hidden = Map.get(source, :drop_hidden, source["drop_hidden"])
    normalized_type = normalize_type(type)

    normalized_source =
      %{
        type: normalized_type,
        url: normalized_url,
        version: normalize_version(version),
        max_zoom: normalize_max_zoom(max_zoom, normalized_type),
        headers: headers
      }
      |> maybe_put_source_text(:attribution, attribution)
      |> maybe_put_source_url(:attribution_url, attribution_url)
      |> maybe_put_source_text(:schema, schema)
      |> maybe_put_drop_hidden(drop_hidden)
      |> maybe_put_archive()

    validate_source!(normalized_source)
  end

  # A vector source whose URL is a file `.pmtiles`: all its tiles are in
  # one archive (LiveMap.PMTiles), with no template.
  defp maybe_put_archive(%{type: :mvt, url: url} = source) do
    if pmtiles_url?(url), do: Map.put(source, :archive, :pmtiles), else: source
  end

  defp maybe_put_archive(source), do: source

  defp pmtiles_url?(url), do: Regex.match?(~r/\.pmtiles(?:$|[?#])/i, url)

  defp maybe_put_source_text(source, _key, nil), do: source

  defp maybe_put_source_text(source, key, value) when is_binary(value) and value != "",
    do: Map.put(source, key, value)

  defp maybe_put_source_text(_source, key, value) do
    raise ArgumentError, "source.#{key} must be a non-empty string, got: #{inspect(value)}"
  end

  defp maybe_put_drop_hidden(source, true), do: Map.put(source, :drop_hidden, true)
  defp maybe_put_drop_hidden(source, unset) when unset in [nil, false], do: source

  defp maybe_put_drop_hidden(_source, value) do
    raise ArgumentError, "source.drop_hidden must be a boolean, got: #{inspect(value)}"
  end

  defp maybe_put_source_url(source, _key, nil), do: source

  defp maybe_put_source_url(source, key, value) do
    value = normalize_url(value)
    validate_absolute_http_url!(value)
    Map.put(source, key, value)
  end

  defp validate_absolute_http_url!(value) do
    uri = URI.parse(value)

    unless uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
      raise ArgumentError,
            "source.attribution_url must be an absolute http(s) URL, got: #{inspect(value)}"
    end

    value
  end

  defp expand_url(%{archive: :pmtiles, url: url}, tile),
    do: "#{url}##{tile.z}/#{tile.x}/#{tile.y}"

  defp expand_url(source, tile) do
    url =
      source.url
      |> String.replace("{zoom}", Integer.to_string(tile.z))
      |> String.replace("{z}", Integer.to_string(tile.z))
      |> String.replace("{x}", Integer.to_string(tile.x))
      |> String.replace("{y}", Integer.to_string(tile.y))

    case source.version do
      nil ->
        if version_placeholder?(url) do
          raise ArgumentError,
                "source.version is required when the URL contains version placeholders"
        end

        url

      version ->
        url
        |> String.replace("{version}", version)
        |> String.replace("$VERSION", version)
    end
  end

  defp normalize_type(type) when type in [:raster, :svg, :mvt], do: type
  defp normalize_type("raster"), do: :raster
  defp normalize_type("svg"), do: :svg
  defp normalize_type("mvt"), do: :mvt
  defp normalize_type(type), do: raise(ArgumentError, "unsupported source type: #{inspect(type)}")

  defp infer_source_type(url) do
    cond do
      Regex.match?(~r/(?:\.mvt|\.pbf|\.pmtiles)(?:$|[?#])/i, url) -> :mvt
      Regex.match?(~r/\.svg(?:$|[?#])/i, url) -> :svg
      true -> :raster
    end
  end

  defp normalize_url(url) when is_binary(url) and url != "", do: url

  defp normalize_url(url),
    do: raise(ArgumentError, "source.url must be a non-empty string, got: #{inspect(url)}")

  defp normalize_version(nil), do: nil
  defp normalize_version(version) when is_binary(version) and version != "", do: version

  defp normalize_version(version) do
    raise ArgumentError, "source.version must be a non-empty string, got: #{inspect(version)}"
  end

  defp normalize_max_zoom(nil, :mvt), do: @default_mvt_max_zoom
  defp normalize_max_zoom(nil, _type), do: nil

  defp normalize_max_zoom(max_zoom, _type) when is_integer(max_zoom) and max_zoom >= 0,
    do: max_zoom

  defp normalize_max_zoom(max_zoom, _type) do
    raise ArgumentError,
          "source.max_zoom must be a non-negative integer, got: #{inspect(max_zoom)}"
  end

  defp normalize_headers(headers) when is_list(headers) do
    Enum.map(headers, fn
      {name, value} when is_binary(name) and is_binary(value) -> {name, value}
      %{name: name, value: value} when is_binary(name) and is_binary(value) -> {name, value}
      header -> raise ArgumentError, "invalid tile source header: #{inspect(header)}"
    end)
  end

  defp normalize_headers(headers) do
    raise ArgumentError, "source.headers must be a list, got: #{inspect(headers)}"
  end

  defp validate_source!(%{archive: :pmtiles, url: url} = source) do
    uri = URI.parse(url)

    http? = uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != ""

    file? =
      uri.scheme == "file" and uri.host in [nil, ""] and is_binary(uri.path) and
        String.starts_with?(uri.path, "/")

    unless http? or file? do
      raise ArgumentError,
            "a PMTiles source.url must be an absolute http(s) or file URL, got: #{inspect(url)}"
    end

    source
  end

  defp validate_source!(%{url: url} = source) do
    uri = URI.parse(url)

    absolute_http? =
      uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != ""

    root_relative? =
      uri.scheme == nil and uri.host == nil and String.starts_with?(url, "/") and
        not String.starts_with?(url, "//")

    unless absolute_http? or root_relative? do
      raise ArgumentError,
            "source.url must be an absolute http(s) URL or root-relative URL, got: #{inspect(url)}"
    end

    if source.type == :mvt and not absolute_http? do
      raise ArgumentError,
            "MVT source.url must be an absolute http(s) URL, got: #{inspect(url)}"
    end

    unless Regex.match?(~r/\{zoom\}|\{z\}/, url) do
      raise ArgumentError, "source.url must include a zoom placeholder"
    end

    unless Regex.match?(~r/\{x\}/, url) do
      raise ArgumentError, "source.url must include an x placeholder"
    end

    unless Regex.match?(~r/\{y\}/, url) do
      raise ArgumentError, "source.url must include a y placeholder"
    end

    if is_nil(source.version) and version_placeholder?(url) do
      raise ArgumentError, "source.version is required when the URL contains version placeholders"
    end

    source
  end

  defp version_placeholder?(url), do: Regex.match?(~r/\{version\}|\$VERSION/, url)

  defp merge_default_headers(headers) do
    user_agent = Application.get_env(:live_map, :tile_user_agent, @default_user_agent)
    put_new_header(headers, "user-agent", user_agent)
  end

  defp put_new_header(headers, new_name, value) do
    if Enum.any?(headers, fn {name, _value} -> String.downcase(name) == new_name end),
      do: headers,
      else: [{new_name, value} | headers]
  end

  defp normalize_response_body(body) when is_binary(body), do: body
  defp normalize_response_body(body) when is_list(body), do: IO.iodata_to_binary(body)

  defp normalize_response_body(body),
    do: raise(ArgumentError, "unexpected vector tile response body: #{inspect(body)}")

  defp normalize_req_error(%{reason: reason}) when is_atom(reason), do: reason
  defp normalize_req_error(exception), do: Exception.message(exception)

  defp ensure_req! do
    case Code.ensure_loaded(@req_module) do
      {:module, _module} ->
        case Application.ensure_all_started(:req) do
          {:ok, _apps} -> :ok
          {:error, reason} -> raise RuntimeError, missing_req_message(reason)
        end

      {:error, _reason} ->
        raise RuntimeError, missing_req_message(:not_loaded)
    end
  end

  defp missing_req_message(reason) do
    """
    Vector tile sources require the optional Req dependency at runtime.

    Add {:req, "~> 0.6.2"} to your application's dependencies, or switch the source to a raster URL.
    Req startup failure: #{inspect(reason)}
    """
  end

  defp vector_tile_concurrency do
    default = min(8, max(1, System.schedulers_online()))

    case Application.get_env(:live_map, :vector_tile_concurrency, default) do
      concurrency when is_integer(concurrency) and concurrency > 0 -> concurrency
      _invalid -> default
    end
  end

  defp vector_tile_cache_size do
    case Application.get_env(
           :live_map,
           :vector_tile_cache_size,
           @default_vector_tile_cache_size
         ) do
      cache_size when is_integer(cache_size) and cache_size >= 0 -> cache_size
      _invalid -> @default_vector_tile_cache_size
    end
  end

  defp find_cached_ancestor(%{z: zoom}, _cached_tiles, _definitions) when zoom <= 0,
    do: nil

  defp find_cached_ancestor(tile, cached_tiles, definitions) do
    find_cached_ancestor(tile, tile.z - 1, cached_tiles, definitions)
  end

  defp find_cached_ancestor(_tile, ancestor_zoom, _cached_tiles, _definitions)
       when ancestor_zoom < 0,
       do: nil

  defp find_cached_ancestor(tile, ancestor_zoom, cached_tiles, definitions) do
    scale = 1 <<< (tile.z - ancestor_zoom)
    ancestor_x = floor_div(tile.x, scale)
    ancestor_y = floor_div(tile.y, scale)
    ancestor_key = format_display_tile(%{z: ancestor_zoom, x: ancestor_x, y: ancestor_y})

    case Map.get(cached_tiles, ancestor_key) do
      %{state: "ready", def_id: def_id} = ancestor_tile
      when is_binary(def_id) and is_map_key(definitions, def_id) ->
        {ancestor_key, ancestor_tile, %{z: ancestor_zoom, x: ancestor_x, y: ancestor_y}}

      _other ->
        find_cached_ancestor(tile, ancestor_zoom - 1, cached_tiles, definitions)
    end
  end

  defp fallback_view_box(tile, ancestor, ancestor_tile) do
    scale = 1 <<< (tile.z - ancestor.z)
    offset_x = tile.x - ancestor.x * scale
    offset_y = tile.y - ancestor.y * scale
    {base_x, base_y, base_width, base_height} = parse_view_box(ancestor_tile.view_box)

    width = base_width / scale
    height = base_height / scale

    [
      format_number(base_x + offset_x * width),
      " ",
      format_number(base_y + offset_y * height),
      " ",
      format_number(width),
      " ",
      format_number(height)
    ]
  end

  defp parse_view_box(view_box) do
    values =
      view_box
      |> IO.iodata_to_binary()
      |> String.split()
      |> Enum.map(fn value ->
        case Float.parse(value) do
          {number, ""} -> number
          _other -> nil
        end
      end)

    case values do
      [x, y, width, height]
      when is_number(x) and is_number(y) and is_number(width) and is_number(height) ->
        {x, y, width, height}

      _other ->
        {0.0, 0.0, 1.0, 1.0}
    end
  end

  defp floor_div(dividend, divisor) when dividend >= 0, do: div(dividend, divisor)
  defp floor_div(dividend, divisor), do: -div(-dividend + divisor - 1, divisor)

  defp child_view_box(fetch_x, fetch_y, overzoom_scale) do
    offset_x = rem(fetch_x, overzoom_scale)
    offset_y = rem(fetch_y, overzoom_scale)
    scale = 1 / overzoom_scale

    [
      format_number(offset_x * scale),
      " ",
      format_number(offset_y * scale),
      " ",
      format_number(scale),
      " ",
      format_number(scale)
    ]
  end

  defp inject_definition_id(svg_binary, def_id, source_tile) do
    replacement =
      ~s(<svg id="#{def_id}" data-live-map-source-tile="#{format_source_tile(source_tile)}" )

    String.replace_prefix(svg_binary, "<svg ", replacement)
  end

  defp sanitize_error(kind, {:http_status, status}) do
    %{kind: Atom.to_string(kind), reason: "http-status-#{status}"}
  end

  defp sanitize_error(kind, reason) when is_atom(reason) do
    %{kind: Atom.to_string(kind), reason: reason |> Atom.to_string() |> sanitize_token()}
  end

  defp sanitize_error(kind, reason) do
    %{kind: Atom.to_string(kind), reason: reason |> inspect() |> sanitize_token()}
  end

  defp sanitize_token(token) do
    token
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "-")
    |> String.trim("-")
    |> case do
      "" -> "unknown"
      value -> value
    end
  end

  defp normalize_definitions(definitions) when is_list(definitions) do
    Enum.reduce(definitions, %{}, fn
      %{id: id, content: content}, acc when is_binary(id) ->
        Map.put(acc, id, %{id: id, content: content})

      definition, acc ->
        case definition_id(definition) do
          nil -> acc
          id -> Map.put(acc, id, %{id: id, content: definition})
        end
    end)
  end

  defp layer_definitions(%{definitions: definitions}) when map_size(definitions) > 0,
    do: definitions

  defp layer_definitions(layer), do: normalize_definitions(Map.get(layer, :defs, []))

  defp layer_definition_order(%{definition_order: order}, definitions) when is_list(order) do
    Enum.filter(order, &Map.has_key?(definitions, &1))
  end

  defp layer_definition_order(layer, definitions) do
    layer
    |> Map.get(:defs, [])
    |> Enum.map(&definition_id/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&Map.has_key?(definitions, &1))
  end

  defp put_definition(definitions, order, nil), do: {definitions, order}

  defp put_definition(definitions, order, %{id: id} = definition) do
    order = if Map.has_key?(definitions, id), do: order, else: order ++ [id]
    {Map.put(definitions, id, definition), order}
  end

  defp layer_cached_tiles(layer, definitions) do
    cached_tiles = Map.get(layer, :cached_tiles, %{})

    layer
    |> Map.get(:tiles, [])
    |> Enum.reduce(cached_tiles, fn
      %{state: "ready", display_tile: display_tile, def_id: def_id} = tile, cache
      when is_binary(display_tile) and is_binary(def_id) ->
        if Map.has_key?(definitions, def_id) do
          Map.put(cache, display_tile, tile)
        else
          cache
        end

      _tile, cache ->
        cache
    end)
    |> Map.filter(fn {_key, tile} ->
      tile.state == "ready" and is_binary(tile[:def_id]) and
        Map.has_key?(definitions, tile.def_id)
    end)
  end

  defp layer_cache_order(layer, cached_tiles) do
    existing_order =
      layer
      |> Map.get(:cache_order, [])
      |> Enum.filter(&Map.has_key?(cached_tiles, &1))

    ordered = MapSet.new(existing_order)

    missing_keys =
      cached_tiles
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(ordered, &1))
      |> Enum.sort()

    visible_keys =
      layer
      |> Map.get(:tiles, [])
      |> Enum.flat_map(fn
        %{state: "ready", display_tile: display_tile} -> [display_tile]
        _tile -> []
      end)

    Enum.reduce(missing_keys ++ visible_keys, existing_order, &touch_cache_key(&2, &1))
  end

  defp cache_ready_tiles(cached_tiles, cache_order, tiles, definitions) do
    Enum.reduce(tiles, {cached_tiles, cache_order}, fn
      %{state: "ready", display_tile: display_tile, def_id: def_id} = tile, {cache, order}
      when is_binary(display_tile) and is_binary(def_id) ->
        if Map.has_key?(definitions, def_id) do
          {Map.put(cache, display_tile, tile), touch_cache_key(order, display_tile)}
        else
          {cache, order}
        end

      _tile, cache_and_order ->
        cache_and_order
    end)
  end

  defp touch_cache_key(order, key) do
    Enum.reject(order, &(&1 == key)) ++ [key]
  end

  defp put_vector_cache(layer, definitions, definition_order, cached_tiles, cache_order) do
    protected_keys =
      layer.tiles
      |> Enum.flat_map(fn
        %{state: "ready", display_tile: display_tile} -> [display_tile]
        %{fallback_tile: fallback_tile} -> [fallback_tile]
        _tile -> []
      end)
      |> MapSet.new()

    {cached_tiles, cache_order} =
      trim_tile_cache(cached_tiles, cache_order, protected_keys, vector_tile_cache_size())

    retained_definition_ids =
      cached_tiles
      |> Map.values()
      |> Kernel.++(layer.tiles)
      |> Enum.flat_map(fn
        %{def_id: def_id} when is_binary(def_id) -> [def_id]
        _tile -> []
      end)
      |> MapSet.new()

    definitions =
      Map.filter(definitions, fn {id, _definition} -> id in retained_definition_ids end)

    definition_order = Enum.filter(definition_order, &Map.has_key?(definitions, &1))

    layer
    |> Map.put(:cached_tiles, cached_tiles)
    |> Map.put(:cache_order, cache_order)
    |> put_visible_definitions(definitions, definition_order)
  end

  defp trim_tile_cache(cached_tiles, cache_order, protected_keys, cache_size) do
    overflow = max(map_size(cached_tiles) - cache_size, 0)

    evictable_keys = Enum.reject(cache_order, &MapSet.member?(protected_keys, &1))
    evicted_keys = Enum.take(evictable_keys, overflow)
    evicted_set = MapSet.new(evicted_keys)

    {
      Map.drop(cached_tiles, evicted_keys),
      Enum.reject(cache_order, &MapSet.member?(evicted_set, &1))
    }
  end

  defp put_visible_definitions(layer, definitions, order) do
    active_ids =
      layer.tiles
      |> Enum.flat_map(fn
        %{type: :svg_use, def_id: def_id} when is_binary(def_id) -> [def_id]
        _tile -> []
      end)
      |> Enum.filter(&Map.has_key?(definitions, &1))
      |> Enum.uniq()

    active_set = MapSet.new(active_ids)
    ordered_ids = Enum.filter(order, &MapSet.member?(active_set, &1))
    ordered_set = MapSet.new(ordered_ids)
    missing_ids = Enum.reject(active_ids, &MapSet.member?(ordered_set, &1))

    visible =
      (ordered_ids ++ missing_ids)
      |> Enum.flat_map(fn id ->
        case Map.fetch(definitions, id) do
          {:ok, definition} -> [definition]
          :error -> []
        end
      end)

    layer
    |> Map.put(:defs, Enum.map(visible, & &1.content))
    |> Map.put(:def_ids, Enum.map(visible, & &1.id))
    |> Map.put(:definitions, definitions)
    |> Map.put(:definition_order, order)
  end

  defp definition_id(definition) do
    binary = definition |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

    case Regex.run(~r/<(?:svg|g|symbol)\s+[^>]*id="([^"]+)"/, binary, capture: :all_but_first) do
      [id] -> id
      _other -> nil
    end
  rescue
    _error -> nil
  end

  defp format_display_tile(%{z: z, x: x, y: y}), do: "#{z}/#{x}/#{y}"
  defp format_source_tile(%{z: z, x: x, y: y}), do: "#{z}/#{x}/#{y}"
  defp formatted_source_tile(tile) when is_binary(tile), do: tile
  defp formatted_source_tile(tile), do: format_source_tile(tile)

  defp format_number(number) when is_number(number) do
    (number * 1.0)
    |> :erlang.float_to_binary(decimals: 6)
    |> String.trim_trailing("0")
    |> String.trim_trailing(".")
    |> case do
      "-0" -> "0"
      "" -> "0"
      value -> value
    end
  end

  defp short_hash(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 10)
  end
end
