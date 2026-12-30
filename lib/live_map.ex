defmodule LiveMap do
  @external_resource "./README.md"
  @moduledoc """
  #{File.read!(@external_resource)}
  """

  use Phoenix.LiveComponent
  embed_templates("live_map/*")

  alias LiveMap.Coordinate
  alias LiveMap.Marker
  alias LiveMap.Tile

  # The size of the cells of the origin of the layers, in pixels. Inside
  # a cell, the numbers of the layers stay small enough for the floats of
  # a browser (less than 0.1 px of error).
  @origin_size 1_048_576

  @map_control_actions ~w(pan-up pan-left pan-right pan-down zoom-in zoom-out fullscreen)
  @pan_control_actions ~w(pan-up pan-left pan-right pan-down)
  @zoom_control_actions ~w(zoom-in zoom-out)

  @doc deletegate_to: {Tile, :map, 5}
  defdelegate tiles(latitude, longitude, zoom, width, height), to: Tile, as: :map

  @impl Phoenix.LiveComponent
  @spec mount(Phoenix.LiveView.Socket.t()) :: {:ok, Phoenix.LiveView.Socket.t()}
  def mount(socket) do
    {:ok,
     socket
     |> assign_new(:width, fn -> 300 end)
     |> assign_new(:height, fn -> 150 end)
     |> assign_new(:title, fn -> "" end)
     |> assign_new(:script_csp_nonce, fn -> nil end)
     # The first render of a page is for a browser with no JavaScript yet.
     |> assign(:connected?, connected?(socket))
     |> assign_new(:style, fn -> [] end)
     |> assign_new(:"base-style", fn -> "colorful" end)
     |> assign_new(:"background-tile-source", fn -> nil end)
     |> assign_new(:attribution, fn -> nil end)
     |> assign_new(:"attribution-url", fn -> nil end)
     |> assign_new(:zoom, fn -> 0 end)
     |> assign_new(:on_bounds_changed, fn -> nil end)
     |> assign_new(:map_controls_expanded?, fn -> false end)
     |> assign_new(:fullscreen?, fn -> false end)
     |> assign_new(:map_control, fn -> [] end)
     |> assign_new(:zoom_in, fn -> [] end)
     |> assign_new(:zoom_out, fn -> [] end)
     |> assign_new(:polyline, fn -> [] end)
     |> assign_new(:polygon, fn -> [] end)
     |> assign_new(:marker, fn -> [] end)}
  end

  @impl Phoenix.LiveComponent
  @spec update(Phoenix.LiveView.Socket.assigns(), Phoenix.LiveView.Socket.t()) ::
          {:ok, Phoenix.LiveView.Socket.t()}
  def update(%{tile_layer_result: tile_layer, async_ref: ref}, socket) do
    if socket.assigns[:async_ref] == ref do
      {:ok, assign(socket, :tile_layer, tile_layer)}
    else
      {:ok, socket}
    end
  end

  def update(
        %{tile_layer_delta: delta, async_ref: ref, tile_cache_context: cache_context},
        socket
      ) do
    same_request? = socket.assigns[:async_ref] == ref
    same_cache? = socket.assigns[:tile_cache_context] == cache_context

    if same_request? or same_cache? do
      tile_layer = Tile.merge_vector_delta(socket.assigns.tile_layer, delta)
      requests = Map.delete(socket.assigns[:tile_requests] || %{}, delta[:def_id])
      {:ok, assign(socket, tile_layer: tile_layer, tile_requests: requests)}
    else
      {:ok, socket}
    end
  end

  def update(%{tile_layer_delta: delta, async_ref: ref}, socket) do
    if socket.assigns[:async_ref] == ref do
      tile_layer = Tile.merge_vector_delta(socket.assigns.tile_layer, delta)
      {:ok, assign(socket, :tile_layer, tile_layer)}
    else
      {:ok, socket}
    end
  end

  # The requests of a render end. A later render can wait for a tile of these
  # requests too, and has its own requests for the other tiles.
  def update(%{tile_layer_complete: true, async_ref: ref}, socket) do
    requests = socket.assigns[:tile_requests] || %{}
    others = Map.reject(requests, fn {_def_id, owner} -> owner == ref end)

    if socket.assigns[:async_ref] == ref or map_size(others) < map_size(requests) do
      tile_layer = Tile.complete_vector_layer(socket.assigns.tile_layer, others)
      {:ok, assign(socket, tile_layer: tile_layer, tile_requests: others)}
    else
      {:ok, socket}
    end
  end

  def update(assigns, socket) do
    merged_assigns =
      socket.assigns
      |> Map.merge(Map.new(assigns))
      |> Map.delete(:live_map_prepared)

    prepared_assigns = prepare_render_assigns(merged_assigns)

    {:ok, assign(socket, Map.drop(prepared_assigns, [:__changed__, :flash, :myself]))}
  end

  attr(:id, :string, required: true)
  attr(:class, :string, default: nil)
  attr(:width, :any, default: 300)
  attr(:height, :any, default: 150)
  attr(:title, :string, default: "")

  attr(:script_csp_nonce, :string,
    default: nil,
    doc: "Optional CSP nonce for the built-in runtime SVG tile hook"
  )

  attr(:center, :any,
    default: nil,
    doc: ~s(Map center as "latitude,longitude", a tuple, or a map with :lat and :lng)
  )

  attr(:latitude, :any, default: nil, doc: "Deprecated; use center instead")
  attr(:longitude, :any, default: nil, doc: "Deprecated; use center instead")
  attr(:zoom, :any, default: 0)

  attr(:on_bounds_changed, :any,
    default: nil,
    doc: "Server callback for control-driven map bounds changes"
  )

  attr(:styles, :list, default: [])

  attr(:"base-style", :string,
    default: "colorful",
    values: ["colorful", "detailed", "physical"],
    doc: ~s(Vector SVG base-style preset: "colorful", "detailed", or hybrid "physical")
  )

  attr(:"rendering-type", :string,
    default: nil,
    doc: ~s(Rendering type enum: "raster" or "vector")
  )

  attr(:tile_source, :map,
    default: nil,
    doc: "Custom raster, standalone SVG, or MVT tile source"
  )

  attr(:"background-tile-source", :map,
    default: nil,
    doc: "Optional raster tile source rendered beneath the primary tile layer"
  )

  attr(:attribution, :string, default: nil, doc: "Optional visible map attribution")
  attr(:"attribution-url", :string, default: nil, doc: "Optional map attribution link")
  attr(:tiles, :list, default: [])
  attr(:background_tiles, :list, default: [])
  attr(:background_opacity, :any, default: 0)
  attr(:attribution_url, :string, default: nil)
  attr(:tile_layer, :map, default: %{defs: [], tiles: []})
  attr(:shape_overlays, :list, default: [])
  attr(:marker_overlays, :list, default: [])
  slot(:style)

  slot :map_control do
    attr(:action, :string, required: true, values: @map_control_actions)
    attr(:step, :integer)
  end

  slot(:zoom_in, doc: "Deprecated; use map_control with action=\"zoom-in\"")
  slot(:zoom_out, doc: "Deprecated; use map_control with action=\"zoom-out\"")

  slot :polyline do
    attr(:id, :any)
    attr(:points, :list, required: true)
    attr(:label, :string)
    attr(:group, :any, doc: "Shapes with the same group are in one <g> (see the README)")
    attr(:class, :any)
    attr(:style, :any)
    attr(:fill, :any)
    attr(:stroke, :any)
    attr(:"stroke-width", :any)
  end

  slot :polygon do
    attr(:id, :any)
    attr(:points, :list, required: true)
    attr(:holes, :list, doc: "The rings of the holes: lists of points, as `points`")
    attr(:label, :string)
    attr(:group, :any, doc: "Shapes with the same group are in one <g> (see the README)")
    attr(:class, :any)
    attr(:style, :any)
    attr(:fill, :any)
    attr(:stroke, :any)
    attr(:"stroke-width", :any)
  end

  slot :marker do
    attr(:id, :any)
    attr(:position, :any, doc: ~s(Marker position in the same formats accepted by center))
    attr(:title, :string, doc: "Marker rollover and accessibility text")
    attr(:latitude, :any, doc: "Deprecated; use position instead")
    attr(:longitude, :any, doc: "Deprecated; use position instead")
    attr(:label, :string, doc: "Deprecated; use title instead")
  end

  @impl Phoenix.LiveComponent
  def render(assigns), do: live_map(prepare_render_assigns(assigns))

  # The shapes in runs of the same group, in their order: the shapes of a
  # run with a group are in one <g>.
  defp shape_runs(shapes) do
    shapes
    |> Enum.chunk_by(& &1.group)
    |> Enum.map(fn [first | _] = run -> {first.group, run} end)
  end

  attr(:shape, :map, required: true)

  # A shape: a polygon, a polygon with holes (a path with the rule
  # evenodd), or a polyline.
  defp shape(%{shape: %{type: :polygon, holes: [_ | _]}} = assigns) do
    ~H"""
    <path
      id={@shape.dom_id}
      class={["live-map-polygon", @shape.class]}
      style={@shape.style}
      data-live-map-shape="true"
      data-live-map-shape-type="polygon"
      data-live-map-shape-id={@shape.id}
      d={@shape.path}
      fill-rule="evenodd"
      fill={@shape.fill || "rgba(2,132,199,0.18)"}
      stroke={@shape.stroke || "#0284c7"}
      stroke-width={@shape.stroke_width || "2"}
    >
      <title :if={@shape.label}>{@shape.label}</title>
    </path>
    """
  end

  defp shape(%{shape: %{type: :polygon}} = assigns) do
    ~H"""
    <polygon
      id={@shape.dom_id}
      class={["live-map-polygon", @shape.class]}
      style={@shape.style}
      data-live-map-shape="true"
      data-live-map-shape-type="polygon"
      data-live-map-shape-id={@shape.id}
      points={@shape.points_attribute}
      fill={@shape.fill || "rgba(2,132,199,0.18)"}
      stroke={@shape.stroke || "#0284c7"}
      stroke-width={@shape.stroke_width || "2"}
    >
      <title :if={@shape.label}>{@shape.label}</title>
    </polygon>
    """
  end

  defp shape(assigns) do
    ~H"""
    <polyline
      id={@shape.dom_id}
      class={["live-map-polyline", @shape.class]}
      style={@shape.style}
      data-live-map-shape="true"
      data-live-map-shape-type="polyline"
      data-live-map-shape-id={@shape.id}
      points={@shape.points_attribute}
      fill={@shape.fill || "none"}
      stroke={@shape.stroke || "#0284c7"}
      stroke-width={@shape.stroke_width || "2"}
      stroke-linecap="round"
      stroke-linejoin="round"
    >
      <title :if={@shape.label}>{@shape.label}</title>
    </polyline>
    """
  end

  # The definitions of the vector tiles, each with its key. With the ID as
  # the key, a definition that goes does not move the others in the list,
  # so LiveView does not send them again.
  defp tile_definitions(%{def_ids: ids, defs: defs}), do: Enum.zip(ids, defs)
  defp tile_definitions(%{defs: defs}), do: Enum.with_index(defs, &{&2, &1})

  attr(:content, :any, required: true)

  defp tile_definition(assigns), do: ~H"{@content}"

  # An SVG tile: the hook puts its SVG into the page. A tile of the first
  # render of the page (for a browser with no JavaScript yet) also has
  # the tile as an image; the hook waits for that image, and takes the
  # same response from the HTTP cache. A tile of a later render has no
  # image, so the browser downloads it one time.
  defp svg_tile_content(assigns) do
    ~H"""
    <g
      id={"#{@map_id}-svg-tile-content-#{String.replace(@tile.display_tile, "/", "-")}"}
      phx-hook=".SVGTile"
      phx-update="ignore"
      data-svg-href={@tile.href}
    >
      <image :if={@fallback} href={@tile.href} x="0" y="0" width="256" height="256" />
    </g>
    """
  end

  @impl Phoenix.LiveComponent
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  # Only handles <kbd>Enter</kbd> and <kbd>Space Bar</kbd> on map controls.
  # Notes that we accept both `" "` and `"Spacebar"` since older browsers send that,
  # including Firefox < 37 and Internet Explorer 9, 10, and 11.
  def handle_event("map_control", %{"key" => key}, socket)
      when key not in ["Enter", " ", "Spacebar"] do
    {:noreply, socket}
  end

  def handle_event("map_control", %{"action" => action}, socket) do
    controls = [socket.assigns[:fullscreen_control] | socket.assigns[:map_controls] || []]

    case Enum.find(controls, &(&1 && &1.action == action)) do
      nil -> {:noreply, socket}
      control -> apply_map_control(socket, control)
    end
  end

  def handle_event("map_control", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_map_controls", %{"key" => key}, socket)
      when key not in ["Enter", " ", "Spacebar"] do
    {:noreply, socket}
  end

  def handle_event("toggle_map_controls", _params, socket) do
    if socket.assigns[:map_controls_collapsible?] do
      expanded? = not socket.assigns[:map_controls_expanded?]
      {:noreply, assign(socket, map_control_frame(true, expanded?, socket.assigns.map_controls))}
    else
      {:noreply, socket}
    end
  end

  defp apply_map_control(socket, %{action: "fullscreen"}) do
    {:noreply, assign(socket, :fullscreen?, not socket.assigns[:fullscreen?])}
  end

  defp apply_map_control(socket, %{action: action, step: step})
       when action in @zoom_control_actions do
    zoom = parse(socket.assigns[:zoom] || 0, :integer)
    change = if action == "zoom-in", do: step, else: -step
    next_zoom = max(zoom + change, 0)

    if next_zoom == zoom do
      {:noreply, socket}
    else
      updated_socket =
        socket
        |> assign(:zoom, next_zoom)
        |> assign_prepared_layers()

      notify_bounds_changed(updated_socket, action)
      {:noreply, updated_socket}
    end
  end

  defp apply_map_control(socket, %{action: action, step: step})
       when action in @pan_control_actions do
    assigns = socket.assigns
    zoom = parse(assigns[:zoom] || 0, :integer)
    width = parse(assigns[:width], :integer)
    height = parse(assigns[:height], :integer)
    {latitude, longitude} = center(assigns)
    center_x = Tile.x(longitude, zoom)
    center_y = Tile.y(latitude, zoom)

    pixel_distance =
      if action in ["pan-left", "pan-right"], do: width / 2.0, else: height / 2.0

    world_distance = step * pixel_distance / 256.0

    {next_x, next_y} =
      case action do
        "pan-up" -> {center_x, center_y - world_distance}
        "pan-right" -> {center_x + world_distance, center_y}
        "pan-down" -> {center_x, center_y + world_distance}
        "pan-left" -> {center_x - world_distance, center_y}
      end

    world_size = Integer.pow(2, zoom)
    next_y = next_y |> max(0.0) |> min(world_size * 1.0)
    next_center = {Tile.latitude(next_y, zoom), Tile.longitude(next_x, zoom)}

    if next_center == {latitude, longitude} do
      {:noreply, socket}
    else
      updated_socket =
        socket
        |> assign(:center, next_center)
        |> assign_prepared_layers()

      notify_bounds_changed(updated_socket, action)
      {:noreply, updated_socket}
    end
  end

  defp notify_bounds_changed(socket, action) do
    case socket.assigns[:on_bounds_changed] do
      callback when is_function(callback, 1) ->
        callback.(%{
          action: action,
          center: {socket.assigns.latitude, socket.assigns.longitude},
          id: socket.assigns.id,
          zoom: socket.assigns.zoom
        })

      nil ->
        :ok

      callback ->
        raise ArgumentError,
              "on_bounds_changed must be a function accepting one argument; got: #{inspect(callback)}"
    end
  end

  @doc """
  Generates tiles from data map. Delegates to `tiles/5`
  """
  def tiles(%{
        latitude: latitude,
        longitude: longitude,
        zoom: zoom,
        width: width,
        height: height
      }),
      do: Tile.map(latitude, longitude, zoom, width, height)

  defp assign_map_controls(assigns) do
    controls_by_action =
      assigns
      |> Map.get(:map_control, [])
      |> List.wrap()
      |> Enum.reduce(%{}, fn control, controls ->
        action = Map.get(control, :action)
        step = Map.get(control, :step, 1)
        validate_map_control!(action, step, controls)

        Map.put(controls, action, %{
          action: action,
          label: map_control_label(action),
          slot: control,
          step: step
        })
      end)
      |> put_legacy_control("zoom-in", Map.get(assigns, :zoom_in, []))
      |> put_legacy_control("zoom-out", Map.get(assigns, :zoom_out, []))

    pan_controls =
      @pan_control_actions
      |> Enum.flat_map(fn action ->
        case Map.get(controls_by_action, action) do
          nil -> []
          control -> [Map.merge(control, pan_control_position(action))]
        end
      end)

    pan_controls? = pan_controls != []

    zoom_controls =
      @zoom_control_actions
      |> Enum.flat_map(fn action ->
        case Map.get(controls_by_action, action) do
          nil -> []
          control -> [control]
        end
      end)
      |> Enum.with_index()
      |> Enum.map(fn {control, index} ->
        if pan_controls? do
          Map.merge(control, zoom_control_position(control.action))
        else
          Map.merge(control, %{x: 0, y: index * 44})
        end
      end)

    controls = pan_controls ++ zoom_controls
    expanded? = pan_controls? and Map.get(assigns, :map_controls_expanded?, false)

    assigns
    |> Map.put(:map_controls, controls)
    |> Map.put(:fullscreen_control, Map.get(controls_by_action, "fullscreen"))
    |> Map.merge(map_control_frame(pan_controls?, expanded?, controls))
  end

  defp validate_map_control!(action, step, controls) do
    unless action in @map_control_actions do
      raise ArgumentError,
            "map_control action must be one of #{Enum.join(@map_control_actions, ", ")}; " <>
              "got: #{inspect(action)}"
    end

    unless is_integer(step) and step > 0 do
      raise ArgumentError,
            "map_control step must be a positive integer; got: #{inspect(step)}"
    end

    if Map.has_key?(controls, action) do
      raise ArgumentError, "duplicate map_control action: #{inspect(action)}"
    end
  end

  defp put_legacy_control(controls, action, slots) do
    slots = List.wrap(slots)

    if slots == [] or Map.has_key?(controls, action) do
      controls
    else
      Map.put(controls, action, %{
        action: action,
        label: map_control_label(action),
        slot: slots,
        step: 1
      })
    end
  end

  defp map_control_label(action) do
    action
    |> String.split("-")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp pan_control_position("pan-up"), do: %{x: 44, y: 0}
  defp pan_control_position("pan-left"), do: %{x: 0, y: 44}
  defp pan_control_position("pan-right"), do: %{x: 88, y: 44}
  defp pan_control_position("pan-down"), do: %{x: 44, y: 88}

  defp zoom_control_position("zoom-in"), do: %{x: 88, y: 0}
  defp zoom_control_position("zoom-out"), do: %{x: 88, y: 88}

  defp map_control_frame(true, true, _controls) do
    %{
      map_controls_collapsible?: true,
      map_controls_expanded?: true,
      map_control_toggle_position: %{x: 132, y: 44},
      map_control_width: 168,
      map_control_height: 124
    }
  end

  defp map_control_frame(true, false, _controls) do
    %{
      map_controls_collapsible?: true,
      map_controls_expanded?: false,
      map_control_toggle_position: %{x: 0, y: 0},
      map_control_width: 36,
      map_control_height: 36
    }
  end

  defp map_control_frame(false, _expanded?, controls) do
    control_height =
      case controls do
        [] -> 0
        controls -> controls |> Enum.max_by(& &1.y) |> then(&(&1.y + 36))
      end

    %{
      map_controls_collapsible?: false,
      map_controls_expanded?: false,
      map_control_toggle_position: nil,
      map_control_width: if(controls == [], do: 0, else: 36),
      map_control_height: control_height
    }
  end

  defp prepare_render_assigns(%{live_map_prepared: true} = assigns), do: assigns

  defp prepare_render_assigns(assigns) do
    assigns
    |> Map.new()
    |> Map.put_new(:id, "live-map")
    |> Map.put_new(:width, 300)
    |> Map.put_new(:height, 150)
    |> Map.put_new(:title, "")
    |> Map.put_new(:script_csp_nonce, nil)
    |> Map.put_new(:style, [])
    |> Map.put_new(:zoom, 0)
    |> Map.put_new(:on_bounds_changed, nil)
    |> Map.put_new(:map_controls_expanded?, false)
    |> Map.put_new(:fullscreen?, false)
    |> Map.put_new(:map_control, [])
    |> Map.put_new(:zoom_in, [])
    |> Map.put_new(:zoom_out, [])
    |> Map.put_new(:polyline, [])
    |> Map.put_new(:polygon, [])
    |> Map.put_new(:marker, [])
    |> Map.put_new(:center, nil)
    |> Map.put_new(:latitude, nil)
    |> Map.put_new(:longitude, nil)
    |> Map.put_new(:"base-style", "colorful")
    |> Map.put_new(:"rendering-type", nil)
    |> Map.put_new(:tile_source, nil)
    |> Map.put_new(:"background-tile-source", nil)
    |> Map.put_new(:attribution, nil)
    |> Map.put_new(:"attribution-url", nil)
    |> assign_map_controls()
    |> assign_prepared_layers()
  end

  defp assign_prepared_layers(socket_or_assigns) do
    assigns = extract_assigns(socket_or_assigns)
    width = parse(assigns[:width], :integer)
    height = parse(assigns[:height], :integer)
    {latitude, longitude} = center(assigns)
    zoom = parse(assigns[:zoom] || 0, :integer)
    styles = assigns[:styles] || []
    base_style = assigns[:"base-style"] || "colorful"
    tiles = Tile.map(latitude, longitude, zoom, width, height)
    css = LiveMap.Style.to_css(styles, base_style)
    {rendering_type, tile_source} = tile_source(assigns)
    tile_cache_context = {tile_source, css}

    {background_tiles, background_opacity, background_tile_source, attribution, attribution_url} =
      prepare_background_layer(assigns, tiles, base_style, zoom)

    needs_new_layer? =
      assigns[:tile_layer] == nil or
        assigns[:tiles] != tiles or
        assigns[:rendered_tile_source] != tile_source or
        assigns[:computed_css] != css

    {tile_layer, ref, tile_requests} =
      if needs_new_layer? do
        existing_layer = assigns[:tile_layer]

        can_reuse_layer? =
          existing_layer != nil and assigns[:rendered_tile_source] == tile_source and
            assigns[:computed_css] == css

        layer_to_diff = if can_reuse_layer?, do: existing_layer, else: %{defs: [], tiles: []}

        layer = Tile.prepare_layer(tiles, tile_source, layer_to_diff)
        new_ref = make_ref()

        # The definitions of the tiles in progress, each with the reference of
        # its request: a quick move of the map asks for them only one time.
        requests = if can_reuse_layer?, do: assigns[:tile_requests] || %{}, else: %{}

        {layer_result, requests} =
          cond do
            layer.source.type != :mvt ->
              {layer, %{}}

            assigns[:sync] ->
              {Tile.fetch_vector_layer(tiles, tile_source, css, layer_to_diff), %{}}

            # The process of the first render of a page ends before a tile
            # is ready: the render over the socket gets the tiles.
            assigns[:connected?] == false ->
              {layer, %{}}

            true ->
              new_tiles = Tile.tiles_to_request(layer, requests)
              map_id = assigns[:id] || "live-map"

              if new_tiles != [],
                do: stream_tiles(map_id, new_ref, tiles, tile_cache_context, new_tiles)

              {layer, Map.merge(requests, Map.new(new_tiles, &{&1.request.def_id, new_ref}))}
          end

        {Map.take(layer_result, [
           :defs,
           :def_ids,
           :definitions,
           :definition_order,
           :cached_tiles,
           :cache_order,
           :tiles
         ]), new_ref, requests}
      else
        {assigns[:tile_layer], assigns[:async_ref], assigns[:tile_requests] || %{}}
      end

    center_x = Tile.x(longitude, zoom) * 256.0
    center_y = Tile.y(latitude, zoom) * 256.0
    min_x = center_x - width / 2.0
    min_y = center_y - height / 2.0

    # The layers draw the tiles, the shapes and the markers from a fixed
    # origin, and a transform moves each layer to the view. A move of the
    # map in the same cell of the origin changes only the transform: the
    # tiles, the points and the markers stay the same, so LiveView sends
    # only the new transform.
    origin_x = origin(center_x)
    origin_y = origin(center_y)

    {shape_overlays, shape_projections} =
      shape_overlays(
        assigns |> Map.put(:zoom, zoom) |> Map.put(:longitude, longitude),
        origin_x,
        origin_y
      )

    base_assigns =
      assigns
      |> Map.put(:width, width)
      |> Map.put(:height, height)
      |> Map.put(:latitude, latitude)
      |> Map.put(:longitude, longitude)
      |> Map.put(:"base-style", base_style)
      |> Map.put(:"rendering-type", rendering_type)
      |> Map.put(:zoom, zoom)
      |> Map.put(:min_x, min_x)
      |> Map.put(:min_y, min_y)
      |> Map.put(:origin_x, origin_x)
      |> Map.put(:origin_y, origin_y)
      |> Map.put(
        :layer_key,
        "#{zoom}-#{div(origin_x, @origin_size)}-#{div(origin_y, @origin_size)}"
      )
      |> Map.put(
        :layer_style,
        "transform: translate(#{Float.round(origin_x - min_x, 2)}px, #{Float.round(origin_y - min_y, 2)}px);"
      )
      |> Map.put(:tile_source, tile_source)
      |> Map.put(:svg_tile_source?, tile_source.type == :svg)
      |> Map.put(:"background-tile-source", background_tile_source)
      |> Map.put(:background_tiles, background_tiles)
      |> Map.put(:background_opacity, background_opacity)
      |> Map.put(:attribution, attribution)
      |> Map.put(:"attribution-url", attribution_url)
      |> Map.put(:attribution_url, attribution_url)
      |> Map.put(:tiles, tiles)
      |> Map.put(:computed_css, css)
      |> Map.put(:rendered_tile_source, tile_source)
      |> Map.put(:rendered_zoom, zoom)
      |> Map.put(:tile_cache_context, tile_cache_context)
      |> Map.put(:tile_layer, tile_layer)
      |> Map.put(:async_ref, ref)
      |> Map.put(:tile_requests, tile_requests)
      |> Map.put(:shape_overlays, shape_overlays)
      |> Map.put(:shape_projections, shape_projections)
      |> Map.put(
        :marker_overlays,
        marker_overlays(
          assigns |> Map.put(:zoom, zoom) |> Map.put(:longitude, longitude),
          origin_x,
          origin_y
        )
      )
      |> Map.put(:live_map_prepared, true)

    put_assigns(socket_or_assigns, base_assigns)
  end

  # Gets the new tiles of a render in a process of its own, and sends each one
  # to the map when it is ready. The message of the end always goes out: with
  # no such message, a lost tile stays in progress.
  defp stream_tiles(map_id, ref, tiles, {tile_source, css} = context, new_tiles) do
    pid = self()
    update = &Phoenix.LiveView.send_update(pid, LiveMap, [id: map_id, async_ref: ref] ++ &1)

    Task.start(fn ->
      try do
        Tile.stream_vector_layer(tiles, tile_source, css, %{tiles: new_tiles}, fn delta ->
          update.(tile_cache_context: context, tile_layer_delta: delta)
        end)
      after
        update.(tile_layer_complete: true)
      end
    end)
  end

  defp prepare_background_layer(assigns, tiles, base_style, zoom) do
    source =
      assigns[:"background-tile-source"] ||
        if(base_style == "physical", do: Tile.default_physical_source())

    opacity = background_opacity(source, base_style, zoom)

    case source do
      nil ->
        {[], 0, nil, assigns[:attribution], assigns[:"attribution-url"]}

      source ->
        layer = Tile.prepare_layer(if(opacity > 0, do: tiles, else: []), source)

        if layer.source.type != :raster do
          raise ArgumentError, "background-tile-source must be a raster tile source"
        end

        attribution = assigns[:attribution] || layer.source[:attribution]
        attribution_url = assigns[:"attribution-url"] || layer.source[:attribution_url]

        {layer.tiles, opacity, layer.source, attribution, attribution_url}
    end
  end

  defp background_opacity(nil, _base_style, _zoom), do: 0
  defp background_opacity(_source, base_style, _zoom) when base_style != "physical", do: 1
  defp background_opacity(_source, _base_style, zoom) when zoom <= 6, do: 1
  defp background_opacity(_source, _base_style, 7), do: 0.88
  defp background_opacity(_source, _base_style, 8), do: 0.72
  defp background_opacity(_source, _base_style, 9), do: 0.42
  defp background_opacity(_source, _base_style, _zoom), do: 0

  # The corner of the cell of the origin that holds a pixel.
  defp origin(pixel), do: floor(pixel / @origin_size) * @origin_size

  defp shape_overlays(
         %{id: map_id, polyline: polylines, polygon: polygons, zoom: zoom} = assigns,
         origin_x,
         origin_y
       ) do
    map_longitude = parse(Map.get(assigns, :longitude, 0.0), :float)
    previous = assigns[:shape_projections] || %{}

    shapes =
      for {type, slots} <- [polygon: polygons, polyline: polylines],
          {slot, index} <- Enum.with_index(slots) do
        Marker.project_shape(
          type,
          slot,
          map_id,
          zoom,
          origin_x,
          origin_y,
          index,
          map_longitude,
          previous
        )
      end

    # The projections are for the next update, not for the template: LiveView
    # compares only what it draws.
    {Enum.map(shapes, &Map.delete(&1, :projection)), Map.new(shapes, &{&1.dom_id, &1.projection})}
  end

  defp marker_overlays(%{id: map_id, marker: markers, zoom: zoom} = assigns, origin_x, origin_y) do
    map_longitude = parse(Map.get(assigns, :longitude, 0.0), :float)

    markers
    |> Enum.with_index()
    |> Enum.map(fn {marker, index} ->
      Marker.project(marker, map_id, zoom, origin_x, origin_y, index, map_longitude)
    end)
  end

  defp center(%{center: value}) when not is_nil(value) do
    Coordinate.parse_pair(value, :center)
  end

  defp center(assigns) do
    {
      Coordinate.parse_number(Map.get(assigns, :latitude) || 0.0, :center),
      Coordinate.parse_number(Map.get(assigns, :longitude) || 0.0, :center)
    }
  end

  defp tile_source(%{"rendering-type": "raster"}), do: {"raster", Tile.default_source()}

  defp tile_source(%{"rendering-type": "vector"}),
    do: {"vector", Tile.default_vector_source()}

  defp tile_source(%{"rendering-type": nil} = assigns) do
    {nil, assigns |> Map.get(:tile_source) |> Tile.normalize_source()}
  end

  defp tile_source(assigns) do
    raise ArgumentError,
          "rendering-type must be \"raster\" or \"vector\", got: " <>
            inspect(Map.get(assigns, :"rendering-type"))
  end

  defp parse(value, :integer) when is_binary(value) do
    {result, _} = Integer.parse(value)
    result
  end

  defp parse(value, :float) when is_binary(value) do
    {result, _} = Float.parse(value)
    result
  end

  defp parse(value, type), do: parse("#{value}", type)

  defp extract_assigns(%Phoenix.LiveView.Socket{assigns: assigns}), do: assigns
  defp extract_assigns(assigns) when is_map(assigns), do: assigns

  defp put_assigns(%Phoenix.LiveView.Socket{} = socket, assigns) do
    assign(socket, Map.drop(assigns, [:__changed__, :flash, :myself]))
  end

  defp put_assigns(_assigns, prepared_assigns), do: prepared_assigns

  @doc """
  Returns the viewbox that covers the tiles.

  This essentially starts from the top left tile, and ends at the bottom right tile.

  Examples:

      iex> LiveMap.viewbox([])
      "0 0 0 0"

      iex> LiveMap.viewbox([%{x: 0, y: 0}])
      "0 0 256 256"

      iex> LiveMap.viewbox([
      ...>   %{x: 0, y: 0},
      ...>   %{x: 0, y: 1},
      ...>   %{x: 1, y: 0},
      ...>   %{x: 1, y: 1}
      ...> ])
      "0 0 512 512"

  """
  @spec viewbox(list(Tile.t())) :: String.t()
  def viewbox([]), do: "0 0 0 0"

  def viewbox(tiles) do
    %{x: min_x, y: min_y} = List.first(tiles)
    %{x: max_x, y: max_y} = List.last(tiles)
    "#{min_x * 256} #{min_y * 256} #{(max_x + 1 - min_x) * 256} #{(max_y + 1 - min_y) * 256}"
  end

  @doc false
  def viewbox(latitude, longitude, zoom, width, height) do
    center_x = Tile.x(longitude, zoom) * 256.0
    center_y = Tile.y(latitude, zoom) * 256.0
    w = width
    h = height
    min_x = center_x - w / 2.0
    min_y = center_y - h / 2.0
    "#{min_x} #{min_y} #{w} #{h}"
  end

  defp slot_content_present?(nil), do: false

  defp slot_content_present?(slot_content) do
    slot_content
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
    |> String.trim()
    |> Kernel.!=("")
  end
end
