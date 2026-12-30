defmodule LiveMapTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  doctest LiveMap

  import Phoenix.ConnTest
  import Phoenix.Component
  import Phoenix.LiveViewTest
  @endpoint LiveMapTestApp.Endpoint

  alias LiveMap.Tile

  describe "component" do
    test "renders component as an SVG" do
      assert component() =~ "</svg>"
    end

    test "use the component ID as DOM ID" do
      assert component(id: "my-awesome-map") =~ "<svg id=\"my-awesome-map\""
    end

    test "supports setting class on the root svg" do
      assert component(class: "aspect-video") =~ "class=\"aspect-video\""
    end

    test "contains a <style> descendant" do
      assert component() =~ "</style>"
    end

    test "supports setting width" do
      assert component(width: 300) =~ "width=\"300\""
    end

    test "supports setting width as string" do
      assert component(width: "300") =~ "width=\"300\""
    end

    test "supports setting height" do
      assert component(height: 150) =~ "height=\"150\""
    end

    test "supports setting height as string" do
      assert component(height: "150") =~ "height=\"150\""
    end

    test "supports setting title as <title>" do
      assert component(title: "Awesome Live Map") =~ "<title>Awesome Live Map</title>"
    end

    test "renders custom HTML through unified map control slots" do
      rendered = component_with_map_controls(%{map_controls_expanded?: true})

      {:ok, document} = Floki.parse_document(rendered)

      for action <- ~w(pan-up pan-left pan-right pan-down zoom-in zoom-out) do
        assert [control] = Floki.find(document, "[data-live-map-control='#{action}']")
        assert [_body] = Floki.find(document, "[data-map-control-body='#{action}']")
        assert Floki.attribute(control, "aria-label") === [map_control_label(action)]
      end

      [pan_right] = Floki.find(document, "[data-live-map-control='pan-right']")
      assert Floki.attribute(pan_right, "data-live-map-control-step") === ["2"]

      assert [_fullscreen] = Floki.find(document, "[data-live-map-control='fullscreen']")
      assert [_fullscreen_body] = Floki.find(document, "[data-map-control-body='fullscreen']")
    end

    test "collapses pan controls behind a compact D-pad launcher" do
      {:ok, document} = component_with_map_controls() |> Floki.parse_document()
      [group] = Floki.find(document, "g.live-map-controls")

      assert Floki.attribute(group, "transform") === ["translate(248,98)"]
      assert Floki.attribute(group, "data-live-map-controls-expanded") === ["false"]
      assert Floki.find(group, "[data-live-map-control]") === []

      [toggle] = Floki.find(group, "[data-live-map-control-toggle='true']")
      assert Floki.attribute(toggle, "transform") === ["translate(0,0)"]
      assert Floki.attribute(toggle, "aria-label") === ["Expand Map Controls"]
      assert Floki.attribute(toggle, "aria-expanded") === ["false"]
    end

    test "lays out expanded pan and zoom controls like Google Maps" do
      {:ok, document} =
        component_with_map_controls(%{map_controls_expanded?: true})
        |> Floki.parse_document()

      [group] = Floki.find(document, "g.live-map-controls")
      assert Floki.attribute(group, "transform") === ["translate(116,10)"]
      assert Floki.attribute(group, "data-live-map-controls-expanded") === ["true"]

      expected_positions = %{
        "pan-up" => "translate(44,0)",
        "pan-left" => "translate(0,44)",
        "pan-right" => "translate(88,44)",
        "pan-down" => "translate(44,88)",
        "zoom-in" => "translate(88,0)",
        "zoom-out" => "translate(88,88)"
      }

      for {action, transform} <- expected_positions do
        [control] = Floki.find(group, "[data-live-map-control='#{action}']")
        assert Floki.attribute(control, "transform") === [transform]
      end

      [toggle] = Floki.find(group, "[data-live-map-control-toggle='true']")
      assert Floki.attribute(toggle, "transform") === ["translate(132,44)"]
      assert Floki.attribute(toggle, "aria-label") === ["Collapse Map Controls"]
      assert Floki.attribute(toggle, "aria-expanded") === ["true"]
    end

    test "keeps zoom-only controls in the existing narrow bottom-right position" do
      {:ok, document} = component_with_zoom_only_controls() |> Floki.parse_document()
      [group] = Floki.find(document, "g.live-map-controls")

      assert Floki.attribute(group, "transform") === ["translate(248,54)"]
      assert Floki.find(group, "[data-live-map-control-toggle]") === []

      assert Floki.attribute(
               hd(Floki.find(group, "[data-live-map-control='zoom-in']")),
               "transform"
             ) === [
               "translate(0,0)"
             ]

      assert Floki.attribute(
               hd(Floki.find(group, "[data-live-map-control='zoom-out']")),
               "transform"
             ) === [
               "translate(0,44)"
             ]
    end

    test "supports deprecated zoom slots and lets matching map controls take precedence" do
      rendered = component_with_legacy_zoom_controls()
      {:ok, document} = Floki.parse_document(rendered)

      assert [_new_zoom_in] = Floki.find(document, "[data-map-control-body='new-zoom-in']")

      assert [_legacy_zoom_out] =
               Floki.find(document, "[data-map-control-body='legacy-zoom-out']")

      assert Floki.find(document, "[data-map-control-body='legacy-zoom-in']") === []
    end

    test "rejects invalid and duplicate map control declarations" do
      assert_raise ArgumentError, ~r/map_control action must be one of/, fn ->
        LiveMap.render(%{id: "map", map_control: [%{action: "rotate-left", step: 1}]})
      end

      assert_raise ArgumentError, ~r/map_control step must be a positive integer/, fn ->
        LiveMap.render(%{id: "map", map_control: [%{action: "zoom-in", step: 0}]})
      end

      assert_raise ArgumentError, ~r/duplicate map_control action: "zoom-in"/, fn ->
        LiveMap.render(%{
          id: "map",
          map_control: [
            %{action: "zoom-in", step: 1},
            %{action: "zoom-in", step: 2}
          ]
        })
      end
    end

    test "renders markers inside a dedicated marker layer" do
      rendered =
        component_with_markers([
          %{id: "center", latitude: 0, longitude: 0, label: "Center"},
          %{id: "east", latitude: 0, longitude: 10, label: "East"}
        ])

      {:ok, document} = Floki.parse_document(rendered)
      assert [_marker_layer] = Floki.find(document, "svg.live-map-markers")
      markers = Floki.find(document, "g.live-map-marker")

      assert length(markers) === 2
    end

    test "projects marker slots into map coordinates" do
      rendered =
        component_with_markers([
          %{id: "center", latitude: 0, longitude: 0, label: "Center marker"}
        ])

      {:ok, document} = Floki.parse_document(rendered)
      [marker] = Floki.find(document, "#live-map-marker-center")

      # From the origin of the layer, and the layer moves to the view: the
      # marker is at 150, 75 on the screen.
      assert Floki.attribute(marker, "style") === [
               "transform: translate(128.0px, 128.0px) scale(1.0);"
             ]

      assert layer_style(document, "marker") === "transform: translate(22.0px, -53.0px);"
    end

    test "uses marker labels for accessibility and custom HTML slot bodies without :let" do
      rendered =
        component_with_markers(
          [
            %{id: "center", latitude: 0, longitude: 0, label: "Center marker"}
          ],
          marker_body: :html
        )

      {:ok, document} = Floki.parse_document(rendered)
      [marker] = Floki.find(document, "#live-map-marker-center")
      [html_marker] = Floki.find(marker, "div[data-html-marker='center']")

      assert Floki.attribute(marker, "data-live-map-marker-label") === ["Center marker"]
      assert Floki.attribute(marker, "data-live-map-marker-title") === ["Center marker"]
      assert Floki.find(marker, "title") |> Floki.text() === "Center marker"
      assert Floki.text(html_marker) |> String.trim() === "Center marker"
    end

    test "wraps HTML marker bodies in a foreignObject" do
      rendered =
        component_with_markers(
          [
            %{id: "center", latitude: 0, longitude: 0, label: "Center marker"}
          ],
          marker_body: :html
        )

      {:ok, document} = Floki.parse_document(rendered)
      [marker] = Floki.find(document, "#live-map-marker-center")

      assert [_foreign_object] = Floki.find(marker, "foreignobject")
      assert [_html_marker] = Floki.find(marker, "div[data-html-marker='center']")
    end

    test "only the custom marker content participates in pointer hit testing" do
      rendered =
        component_with_markers(
          [
            %{id: "center", latitude: 0, longitude: 0, label: "Center marker"}
          ],
          marker_body: :html
        )

      {:ok, document} = Floki.parse_document(rendered)
      [marker] = Floki.find(document, "#live-map-marker-center")
      [html_wrapper] = Floki.find(marker, ".live-map-marker-html")
      [html_content] = Floki.find(marker, ".live-map-marker-html-content")

      assert Floki.attribute(html_wrapper, "style") |> hd() =~ "pointer-events: none"
      assert Floki.attribute(html_content, "style") |> hd() =~ "pointer-events: auto"
    end

    test "falls back to a default marker pin with an accessible label when the slot body is empty" do
      rendered =
        component_with_markers(
          [
            %{id: "center", latitude: 0, longitude: 0, label: "Center marker"}
          ],
          marker_body: :none
        )

      {:ok, document} = Floki.parse_document(rendered)
      [marker] = Floki.find(document, "#live-map-marker-center")

      assert [_pin] = Floki.find(marker, "path.live-map-marker-pin")
      assert [_pin_center] = Floki.find(marker, "circle.live-map-marker-pin-center")
      assert Floki.find(marker, "title") |> Floki.text() === "Center marker"
    end

    test "falls back to the default marker pin when the slot body is blank" do
      rendered =
        component_with_markers(
          [
            %{id: "center", latitude: 0, longitude: 0, label: "Center marker"}
          ],
          marker_body: :blank
        )

      {:ok, document} = Floki.parse_document(rendered)
      [marker] = Floki.find(document, "#live-map-marker-center")

      assert [_pin] = Floki.find(marker, "path.live-map-marker-pin")
      refute Floki.find(marker, "foreignobject") |> Enum.any?()
    end

    test "renders projected polylines inside a dedicated shape layer" do
      rendered =
        component_with_shapes([
          %{id: "route", points: [%{latitude: 0, longitude: 0}, %{latitude: 0, longitude: 10}]}
        ])

      {:ok, document} = Floki.parse_document(rendered)

      assert [_shape_layer] = Floki.find(document, "svg.live-map-shapes")
      [polyline] = Floki.find(document, "polyline#live-map-polyline-route")
      assert Floki.attribute(polyline, "points") === ["128.0,128.0 135.11,128.0"]
      # On the screen: 150,75 157.11,75.
      assert layer_style(document, "shape") === "transform: translate(22.0px, -53.0px);"
    end

    test "renders projected polygons inside a dedicated shape layer" do
      rendered =
        component_with_shapes([],
          polygons: [
            %{
              id: "district",
              points: [
                %{latitude: 0, longitude: 0},
                %{latitude: 0, longitude: 10},
                %{latitude: 10, longitude: 10}
              ]
            }
          ]
        )

      {:ok, document} = Floki.parse_document(rendered)

      [polygon] = Floki.find(document, "polygon#live-map-polygon-district")

      assert Floki.attribute(polygon, "points") === [
               "128.0,128.0 135.11,128.0 135.11,120.85"
             ]

      assert layer_style(document, "shape") === "transform: translate(22.0px, -53.0px);"
    end
  end

  describe "holes and groups" do
    test "a polygon with holes is a path with the rule evenodd" do
      rendered =
        component_with_shapes([],
          polygons: [
            %{
              id: "fog",
              points: [
                %{latitude: -10, longitude: -10},
                %{latitude: -10, longitude: 10},
                %{latitude: 10, longitude: 10}
              ],
              holes: [
                [
                  %{latitude: -5, longitude: -5},
                  %{latitude: -5, longitude: 5},
                  %{latitude: 5, longitude: 5}
                ]
              ]
            }
          ]
        )

      {:ok, document} = Floki.parse_document(rendered)
      assert Floki.find(document, "polygon") === []
      [path] = Floki.find(document, "path#live-map-polygon-fog")
      assert Floki.attribute(path, "fill-rule") === ["evenodd"]
      assert Floki.attribute(path, "data-live-map-shape-type") === ["polygon"]
      assert [d] = Floki.attribute(path, "d")
      assert length(String.split(d, "M", trim: true)) == 2
    end

    test "the shapes of a group are in one <g>, in their order" do
      square = fn lng ->
        [
          %{latitude: 0, longitude: lng},
          %{latitude: 0, longitude: lng + 5},
          %{latitude: 5, longitude: lng + 5}
        ]
      end

      rendered =
        component_with_shapes(
          [%{id: "route", points: [%{latitude: 0, longitude: 0}, %{latitude: 0, longitude: 10}]}],
          polygons: [
            %{id: "a", points: square.(0), group: "fog"},
            %{id: "b", points: square.(10), group: "fog"},
            %{id: "c", points: square.(20)}
          ]
        )

      {:ok, document} = Floki.parse_document(rendered)
      [group] = Floki.find(document, "g.live-map-group")
      assert Floki.attribute(group, "data-live-map-group") === ["fog"]

      assert group |> Floki.find("polygon") |> Floki.attribute("id") ===
               ["live-map-polygon-a", "live-map-polygon-b"]

      # The polygon with no group and the polyline are not in it.
      assert [_] = Floki.find(document, "polygon#live-map-polygon-c")
      assert Floki.find(group, "polyline") === []
    end
  end

  describe "tiles" do
    test "uses the raster rendering type by default" do
      rendered = component(zoom: 0)

      assert rendered =~ "https://tile.openstreetmap.org/0/0/0.png"
    end

    test "selects the built-in sources with rendering-type" do
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

      assert {:ok, raster_socket} =
               LiveMap.update(
                 %{
                   id: "raster-map",
                   width: 0,
                   height: 0,
                   zoom: 0,
                   "rendering-type": "raster"
                 },
                 socket
               )

      assert raster_socket.assigns.tile_source === LiveMap.Tile.default_source()

      assert {:ok, vector_socket} =
               LiveMap.update(
                 %{
                   id: "vector-map",
                   width: 0,
                   height: 0,
                   zoom: 0,
                   "rendering-type": "vector"
                 },
                 socket
               )

      assert vector_socket.assigns.tile_source === LiveMap.Tile.default_vector_source()
    end

    test "selects the detailed SVG base style without changing the default" do
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

      assert {:ok, default_socket} =
               LiveMap.update(
                 %{id: "default-map", width: 0, height: 0, zoom: 0, "rendering-type": "vector"},
                 socket
               )

      assert default_socket.assigns[:"base-style"] == "colorful"
      assert default_socket.assigns.computed_css == ""

      assert {:ok, detailed_socket} =
               LiveMap.update(
                 %{
                   id: "detailed-map",
                   width: 0,
                   height: 0,
                   zoom: 0,
                   "rendering-type": "vector",
                   "base-style": "detailed"
                 },
                 socket
               )

      assert detailed_socket.assigns[:"base-style"] == "detailed"
      assert detailed_socket.assigns.computed_css =~ "/* LiveMap detailed SVG preset */"
    end

    test "selects the physical preset with its raster underlay and attribution" do
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

      assert {:ok, physical_socket} =
               LiveMap.update(
                 %{
                   id: "physical-map",
                   width: 256,
                   height: 256,
                   center: {29.7604, -95.3698},
                   zoom: 5,
                   "base-style": "physical"
                 },
                 socket
               )

      assert physical_socket.assigns[:"base-style"] == "physical"
      assert physical_socket.assigns.background_opacity == 1

      assert physical_socket.assigns[:"background-tile-source"] ===
               LiveMap.Tile.default_physical_source()

      assert physical_socket.assigns.computed_css =~
               "/* LiveMap physical SVG overlay preset */"

      assert physical_socket.assigns.attribution =~ "U.S. National Park Service"
      assert physical_socket.assigns.attribution_url =~ "World_Physical_Map"
      assert physical_socket.assigns.background_tiles != []

      assert Enum.all?(physical_socket.assigns.background_tiles, fn tile ->
               tile.href =~ "/World_Physical_Map/MapServer/tile/5/"
             end)
    end

    test "fades and crops the physical underlay before detailed vectors take over" do
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

      assert {:ok, zoomed_socket} =
               LiveMap.update(
                 %{
                   id: "physical-map",
                   width: 256,
                   height: 256,
                   center: {29.7604, -95.3698},
                   zoom: 9,
                   "base-style": "physical"
                 },
                 socket
               )

      assert zoomed_socket.assigns.background_opacity == 0.42
      assert Enum.all?(zoomed_socket.assigns.background_tiles, &Map.has_key?(&1, :view_box))

      assert Enum.all?(zoomed_socket.assigns.background_tiles, fn tile ->
               tile.href =~ "/World_Physical_Map/MapServer/tile/8/"
             end)

      assert {:ok, detailed_socket} =
               LiveMap.update(%{zoom: 10}, zoomed_socket)

      assert detailed_socket.assigns.background_opacity == 0
      assert detailed_socket.assigns.background_tiles == []
    end

    test "renders a custom raster background before the primary tile layer" do
      html =
        component(
          width: 256,
          height: 256,
          zoom: 0,
          attribution: "Example physical tiles",
          "attribution-url": "https://tiles.example.com/terms",
          "background-tile-source": %{
            url: "https://tiles.example.com/physical/{z}/{x}/{y}.jpg"
          }
        )

      assert html =~ ~s(id="live-map-background-tiles")
      assert html =~ "https://tiles.example.com/physical/0/0/0.jpg"
      assert html =~ ~s(class="live-map-attribution")
      assert html =~ ~s(href="https://tiles.example.com/terms")
      assert html =~ "Example physical tiles"

      assert :binary.match(html, ~s(id="live-map-background-tiles")) <
               :binary.match(html, ~s(id="live-map-tiles"))
    end

    test "rejects vector background tile sources" do
      assert_raise ArgumentError, ~r/background-tile-source must be a raster/, fn ->
        component(
          "background-tile-source": %{
            type: :mvt,
            url: "https://tiles.example.com/{z}/{x}/{y}.mvt"
          }
        )
      end
    end

    test "rendering-type takes precedence over tile_source" do
      custom_source = %{url: "https://tiles.example.com/{z}/{x}/{y}.png"}
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

      assert {:ok, updated} =
               LiveMap.update(
                 %{
                   id: "raster-map",
                   width: 0,
                   height: 0,
                   zoom: 0,
                   tile_source: custom_source,
                   "rendering-type": "raster"
                 },
                 socket
               )

      assert updated.assigns.tile_source === LiveMap.Tile.default_source()
    end

    test "renders SVG tile fallbacks with the built-in runtime hook and nonce" do
      rendered =
        component(
          width: 256,
          height: 256,
          zoom: 0,
          styles: [%{"featureType" => "water", "stylers" => [%{"color" => "#123456"}]}],
          script_csp_nonce: "nonce-value",
          tile_source: %{url: "/vector/{zoom}/{x}/{y}.svg"}
        )

      {:ok, document} = Floki.parse_document(rendered)

      assert [tile] = Floki.find(document, "svg[data-live-map-display-tile='0/0/0']")
      assert Floki.attribute(tile, "id") === ["live-map-svg-tile-0-0-0"]

      assert [content] = Floki.find(tile, "g[data-svg-href='/vector/0/0/0.svg']")
      assert Floki.attribute(content, "phx-update") === ["ignore"]
      assert Floki.attribute(content, "phx-hook") === ["LiveMap.SVGTile"]
      assert [_fallback] = Floki.find(content, "image[href='/vector/0/0/0.svg']")

      assert [hook] = Floki.find(document, "script[data-phx-runtime-hook='LiveMap.SVGTile']")
      assert Floki.attribute(hook, "nonce") === ["nonce-value"]

      # The client of LiveView does not run a script that it adds directly to an
      # SVG element. The first page has no tiles, so LiveView always adds it.
      assert rendered =~
               ~r/<foreignObject [^>]*>\s*<script data-phx-runtime-hook="LiveMap.SVGTile"/

      assert rendered =~ "live-map-svg-tiles-v1"
      assert rendered =~ "AbortController"

      # The hook gives new names to the IDs of a tile. An ARIA attribute can
      # have more than one ID, with spaces between them: in a regex literal,
      # `\\s` is a backslash and an "s", not a space.
      assert rendered =~ ~S{attribute.value.split(/\s+/)}

      assert :binary.match(rendered, ~s(id="live-map-tiles")) <
               :binary.match(rendered, ~s(data-live-map-tile-overrides="true"))

      assert rendered =~ "#123456"
    end

    test "has no script when the tiles are not SVG tiles" do
      rendered = component(width: 256, height: 256, zoom: 0)
      refute rendered =~ "<script"
      refute rendered =~ ~s(:if)
    end

    test "rejects unsupported rendering types" do
      assert_raise ArgumentError, ~r/rendering-type must be/, fn ->
        component([{:"rendering-type", "terrain"}])
      end
    end

    test "should throw at negative zoom level" do
      assert_raise FunctionClauseError, fn ->
        component(zoom: -1)
      end
    end

    test "should have 1 tile covering the whole wold at zoom 0" do
      rendered = component(zoom: 0)
      {:ok, document} = Floki.parse_document(rendered)
      assert [_, tile | _] = Floki.find(document, "image")
      assert Floki.attribute(tile, "href") === ["https://tile.openstreetmap.org/0/0/0.png"]
      assert Floki.attribute(tile, "x") === ["0"]
      assert Floki.attribute(tile, "y") === ["0"]
      # On the screen: 22, -53.
      assert layer_style(document, "tile") === "transform: translate(22.0px, -53.0px);"
      assert Floki.attribute(tile, "width") === ["256"]
      assert Floki.attribute(tile, "height") === ["256"]
    end

    test "expands a custom raster tile source" do
      rendered =
        component(
          zoom: 1,
          tile_source: %{
            type: :raster,
            url: "https://tiles.example.com/{zoom}/{x}/{y}.png?level={z}"
          }
        )

      {:ok, document} = Floki.parse_document(rendered)
      tiles = Floki.find(document, "image")

      assert Enum.map(tiles, &Floki.attribute(&1, "href")) === [
               ["https://tiles.example.com/1/0/0.png?level=1"],
               ["https://tiles.example.com/1/0/1.png?level=1"],
               ["https://tiles.example.com/1/1/0.png?level=1"],
               ["https://tiles.example.com/1/1/1.png?level=1"]
             ]
    end

    test "each image tile has an id from its zoom and its place, so a pan keeps it" do
      ids = fn center ->
        component(zoom: 3, width: 300, height: 150, center: center)
        |> Floki.parse_document!()
        |> Floki.find("image")
        |> Enum.flat_map(&Floki.attribute(&1, "id"))
      end

      before = ids.({0, 0})
      later = ids.({0, 30})

      assert "live-map-image-tile-3-3-3" in before
      assert length(Enum.uniq(before)) == length(before)
      # The tiles in both views keep their ids.
      assert [_ | _] = shared = before -- (before -- later)
      assert Enum.all?(shared, &String.starts_with?(&1, "live-map-image-tile-3-"))
      refute before == later
    end

    test "should have 4 tiles at zoom 1" do
      rendered = component(zoom: 1)
      {:ok, document} = Floki.parse_document(rendered)
      tiles = Floki.find(document, "image")
      assert length(tiles) === 4
      {offset_x, offset_y} = layer_offset(document, "tile")

      tiles
      |> Enum.with_index()
      |> Enum.each(fn {tile, index} ->
        [x] = Floki.attribute(tile, "x") |> Enum.map(&String.to_integer/1)
        [y] = Floki.attribute(tile, "y") |> Enum.map(&String.to_integer/1)

        assert x + offset_x === div(index, 2) * 256 - 106.0,
               "tile's x should be relative to min_x"

        assert y + offset_y === rem(index, 2) * 256 - 181.0,
               "tile's y should be relative to min_y"

        assert Floki.attribute(tile, "width") === ["256"], "tile width should always be 256"
        assert Floki.attribute(tile, "height") === ["256"], "tile height should always be 256"
      end)
    end

    property "tile layer" do
      check all(
              latitude <- StreamData.float(min: -89.9999, max: 89.9999),
              longitude <- StreamData.float(min: -179.9999, max: 179.9999),
              zoom <- StreamData.integer(1..18),
              width <- StreamData.integer(1..2000),
              height <- StreamData.integer(1..2000)
            ) do
        tiles = LiveMap.tiles(latitude, longitude, zoom, width, height)

        rendered =
          component(
            latitude: latitude,
            longitude: longitude,
            zoom: zoom,
            width: width,
            height: height
          )

        {:ok, document} = Floki.parse_document(rendered)

        layer_viewboxes = Floki.attribute(document, "svg > svg", "viewbox")

        assert Enum.uniq(layer_viewboxes) === [
                 "0 0 #{width} #{height}"
               ]

        images = Floki.find(document, "image")
        assert length(images) === length(tiles)
        {offset_x, offset_y} = layer_offset(document, "tile")

        images
        |> Enum.with_index()
        |> Enum.each(fn {image, index} ->
          tile = Enum.at(tiles, index)
          [x] = Floki.attribute(image, "x") |> Enum.map(&String.to_integer/1)
          [y] = Floki.attribute(image, "y") |> Enum.map(&String.to_integer/1)

          center_x = LiveMap.Tile.x(longitude, zoom) * 256.0
          center_y = LiveMap.Tile.y(latitude, zoom) * 256.0
          min_x = center_x - width / 2.0
          min_y = center_y - height / 2.0

          # The place on the screen: the place in the layer, and the move
          # of the layer (rounded to 0.01 px).
          assert_in_delta x + offset_x, tile.x * 256 - min_x, 0.006
          assert_in_delta y + offset_y, tile.y * 256 - min_y, 0.006
          assert Floki.attribute(image, "width") === ["256"], "image width should always be 256"
          assert Floki.attribute(image, "height") === ["256"], "image height should always be 256"
        end)
      end
    end
  end

  describe "SVG tiles" do
    test "only the first render of a page has the tiles as images" do
      conn = Phoenix.ConnTest.build_conn()

      # The first render, for a browser with no JavaScript yet.
      html = conn |> get("/svg") |> html_response(200)
      {:ok, document} = Floki.parse_document(html)
      assert [content] = Floki.find(document, "g[data-svg-href='/vector/0/0/0.svg']")
      assert [_image] = Floki.find(content, "image[href='/vector/0/0/0.svg']")

      # The render over the socket keeps the image of a tile of the first
      # render (phx-update="ignore"). A new tile of a later render has no
      # image: the hook downloads it one time.
      {:ok, view, _html} = live(conn, "/svg")
      html = render_hook(view, "zoom", %{"zoom" => 1})

      {:ok, document} = Floki.parse_document(html)
      assert [content] = Floki.find(document, "g[data-svg-href='/vector/1/0/0.svg']")
      assert Floki.find(content, "image") == []
    end
  end

  describe "vector tiles" do
    setup do
      server = LiveMap.TestTileServer.start_link()
      on_exit(fn -> LiveMap.TestTileServer.stop(server) end)

      tile =
        "fixtures/shortbread_fixture.mvt.base64"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> String.trim()
        |> Base.decode64!()

      paths = for x <- 3..5, y <- 3..4, do: "/3/#{x}/#{y}.mvt"

      for path <- paths,
          do:
            LiveMap.TestTileServer.put_responses(server, path, [{200, [], tile}, {200, [], tile}])

      {:ok, view, _html} =
        live_isolated(build_conn(), LiveMapTestApp.VectorMap,
          session: %{"url" => server.base_url <> "/{z}/{x}/{y}.mvt"}
        )

      :erlang.trace(view.pid, true, [:send])
      await_tiles(view)

      %{server: server, view: view, tile: tile}
    end

    test "the first render of a page downloads no tiles", %{server: server} do
      for x <- 3..4, y <- 3..4 do
        assert LiveMap.TestTileServer.request_count(server, "/3/#{x}/#{y}.mvt") == 1
      end
    end

    test "a pan sends only the tiles that come into the view", %{view: view} do
      sent_tiles(view)

      # One tile to the east: the tiles of column 3 go, column 4 stays.
      render_hook(view, "center", %{"longitude" => 45})
      await_tiles(view)
      assert sent_tiles(view) == ["3/5/3", "3/5/4"]

      render_hook(view, "center", %{"longitude" => 0})
      await_tiles(view)
      assert sent_tiles(view) == ["3/3/3", "3/3/4"]
    end

    test "quick pans get each tile one time", %{server: server, view: view, tile: tile} do
      # The tiles of the east are slow: the pans end before the tiles are ready.
      for x <- 6..7, y <- 3..4 do
        slow = {200, [], tile, 200}
        LiveMap.TestTileServer.put_responses(server, "/3/#{x}/#{y}.mvt", [slow, slow, slow])
      end

      # The columns 6 and 7, then 7 and 8 (the column 0 of the next world),
      # then 6 and 7 again.
      for y <- 3..4,
          do:
            LiveMap.TestTileServer.put_responses(server, "/3/0/#{y}.mvt", [{200, [], tile, 200}])

      for longitude <- [135, 180, 135],
          do: render_hook(view, "center", %{"longitude" => longitude})

      assert render(view) =~ ~s(data-live-map-tile-state="loading")
      await_tiles(view)

      for x <- [6, 7, 0], y <- 3..4 do
        assert {x, y, LiveMap.TestTileServer.request_count(server, "/3/#{x}/#{y}.mvt")} ==
                 {x, y, 1}
      end

      # The tiles of the pan in the middle are in the cache, also the ones that
      # came when they were not in the view.
      render_hook(view, "center", %{"longitude" => 180})
      await_tiles(view)
      assert LiveMap.TestTileServer.request_count(server, "/3/0/3.mvt") == 1
    end

    test "a tile that fails is in progress no more: the next pan asks for it again", %{
      server: server,
      view: view,
      tile: tile
    } do
      for y <- 3..4 do
        LiveMap.TestTileServer.put_responses(server, "/3/6/#{y}.mvt", [
          {500, [], "failure", 100},
          {200, [], tile}
        ])
      end

      for y <- 3..4,
          do: LiveMap.TestTileServer.put_responses(server, "/3/7/#{y}.mvt", [{200, [], tile}])

      # Two renders wait for the same tiles, and both get the error.
      render_hook(view, "center", %{"longitude" => 90})
      render_hook(view, "center", %{"longitude" => 90.01})
      wait_until(fn -> render(view) =~ ~s(data-live-map-tile-state="error") end)
      wait_until(fn -> not (render(view) =~ ~s(data-live-map-tile-state="loading")) end)

      render_hook(view, "center", %{"longitude" => 0})
      render_hook(view, "center", %{"longitude" => 90})
      await_tiles(view)

      for y <- 3..4,
          do: assert(LiveMap.TestTileServer.request_count(server, "/3/6/#{y}.mvt") == 2)
    end

    defp wait_until(condition, tries \\ 200) do
      unless condition.() do
        assert tries > 0, "the condition is never true"
        Process.sleep(10)
        wait_until(condition, tries - 1)
      end
    end

    # Waits until no tile of the map is in progress.
    defp await_tiles(view, tries \\ 200) do
      html = render(view)
      refute html =~ ~s(data-live-map-tile-state="error")

      if html =~ ~s(data-live-map-tile-state="loading") do
        assert tries > 0, "the tiles are not ready"
        Process.sleep(10)
        await_tiles(view, tries - 1)
      end
    end

    # The tiles with their SVG in the diffs of the view since the last call.
    defp sent_tiles(view) do
      reference = :erlang.trace_delivered(view.pid)
      view |> sent_payloads(reference) |> Enum.flat_map(&svg_tiles/1) |> Enum.sort()
    end

    defp sent_payloads(view, reference) do
      pid = view.pid

      receive do
        {:trace, ^pid, :send, %{payload: payload}, _to} ->
          [payload | sent_payloads(view, reference)]

        {:trace_delivered, ^pid, ^reference} ->
          []
      end
    end

    defp svg_tiles(%{} = diff), do: diff |> Map.to_list() |> svg_tiles()
    defp svg_tiles(items) when is_list(items), do: Enum.flat_map(items, &svg_tiles/1)
    defp svg_tiles(item) when is_tuple(item), do: item |> Tuple.to_list() |> svg_tiles()

    defp svg_tiles(text) when is_binary(text) do
      ~r/<svg id="live-map-vector-source-[^"]*" data-live-map-source-tile="([^"]*)"/
      |> Regex.scan(text, capture: :all_but_first)
      |> List.flatten()
    end

    defp svg_tiles(_other), do: []
  end

  describe "map controls" do
    setup do
      [conn: Phoenix.ConnTest.build_conn()]
    end

    test "expands and collapses the D-pad launcher", %{conn: conn} do
      {:ok, view, rendered} = live(conn, "/")
      assert rendered =~ ~s(aria-label="Expand Map Controls")
      refute rendered =~ ~s(aria-label="Pan Right")

      rendered = expand_map_controls(view)
      assert rendered =~ ~s(aria-label="Collapse Map Controls")
      assert rendered =~ ~s(aria-label="Pan Right")
      assert rendered =~ ~s(aria-label="Zoom In")

      rendered =
        view
        |> element("#live-map [aria-label=\"Collapse Map Controls\"]")
        |> render_click()

      assert rendered =~ ~s(aria-label="Expand Map Controls")
      refute rendered =~ ~s(aria-label="Pan Right")
    end

    test "in by clicking Zoom In button", %{conn: conn} do
      {:ok, view, rendered} = live(conn, "/")
      {:ok, document} = Floki.parse_document(rendered)
      # There is only 1 tile at zoom level 0
      assert [_, _tile | _] = Floki.find(document, "image")
      expand_map_controls(view)

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom In\"]")
        |> render_click()

      {:ok, document} = Floki.parse_document(rendered)
      # There are now 4 tiles at zoom level 1
      tiles = Floki.find(document, "image")
      assert length(tiles) === 4
    end

    test "out by clicking Zoom Out button", %{conn: conn} do
      {:ok, view, _rendered} = live(conn, "/")
      expand_map_controls(view)

      # Zoom in first to go to level 1.
      view
      |> element("#live-map [role=\"button\"][aria-label=\"Zoom In\"]")
      |> render_click()

      # Clicks zoom out button to go back to level 0
      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom Out\"]")
        |> render_click()

      {:ok, document} = Floki.parse_document(rendered)
      # There is now only 1 tile.
      assert [_, _tile | _] = Floki.find(document, "image")
    end

    test "pans by clicking a directional control", %{conn: conn} do
      {:ok, view, rendered} = live(conn, "/")
      {:ok, initial_document} = Floki.parse_document(rendered)

      initial_x =
        initial_document
        |> Floki.find("image")
        |> hd()
        |> Floki.attribute("x")

      expand_map_controls(view)

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Pan Right\"]")
        |> render_click()

      {:ok, updated_document} = Floki.parse_document(rendered)

      updated_x =
        updated_document
        |> Floki.find("image")
        |> hd()
        |> Floki.attribute("x")

      refute updated_x === initial_x
    end

    test "by pressing Enter", %{conn: conn} do
      {:ok, view, rendered} = live(conn, "/")
      {:ok, document} = Floki.parse_document(rendered)
      # There is only 1 tile at zoom level 0
      assert [_, _tile | _] = Floki.find(document, "image")

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Expand Map Controls\"]")
        |> render_keyup(%{"key" => "Enter"})

      assert rendered =~ ~s(aria-label="Zoom In")

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom In\"]")
        |> render_keyup(%{"key" => "Enter"})

      {:ok, document} = Floki.parse_document(rendered)
      # There are now 4 tiles at zoom level 1
      tiles = Floki.find(document, "image")
      assert length(tiles) === 4

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom Out\"]")
        |> render_keyup(%{"key" => "Enter"})

      {:ok, document} = Floki.parse_document(rendered)
      # There is only 1 tile at zoom level 0
      assert [_, _tile | _] = Floki.find(document, "image")
    end

    test "by pressing Space", %{conn: conn} do
      {:ok, view, rendered} = live(conn, "/")
      {:ok, document} = Floki.parse_document(rendered)
      # There is only 1 tile at zoom level 0
      assert [_, _tile | _] = Floki.find(document, "image")

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Expand Map Controls\"]")
        |> render_keyup(%{"key" => " "})

      assert rendered =~ ~s(aria-label="Zoom In")

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom In\"]")
        |> render_keyup(%{"key" => " "})

      {:ok, document} = Floki.parse_document(rendered)
      # There are now 4 tiles at zoom level 1
      tiles = Floki.find(document, "image")
      assert length(tiles) === 4

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom Out\"]")
        |> render_keyup(%{"key" => " "})

      {:ok, document} = Floki.parse_document(rendered)
      # There is only 1 tile at zoom level 0
      assert [_, _tile | _] = Floki.find(document, "image")
    end

    test "ignores all other keys", %{conn: conn} do
      {:ok, view, _rendered} = live(conn, "/")

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Expand Map Controls\"]")
        |> render_keyup(%{"key" => "ArrowUp"})

      assert rendered =~ ~s(aria-label="Expand Map Controls")
      refute rendered =~ ~s(aria-label="Zoom In")

      expand_map_controls(view)

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom In\"]")
        |> render_keyup(%{"key" => " "})

      {:ok, document} = Floki.parse_document(rendered)
      # There are 4 tiles at zoom level 1
      assert [_, _, _, _] = Floki.find(document, "image")

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom In\"]")
        |> render_keyup(%{"key" => "ArrowUp"})

      {:ok, document} = Floki.parse_document(rendered)
      # There are still 4 tiles at zoom level 1
      assert [_, _, _, _] = Floki.find(document, "image")

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom Out\"]")
        |> render_keyup(%{"key" => "ArrowUp"})

      {:ok, document} = Floki.parse_document(rendered)
      # There are still 4 tiles at zoom level 1
      assert [_, _, _, _] = Floki.find(document, "image")

      rendered =
        view
        |> element("#live-map [role=\"button\"][aria-label=\"Zoom Out\"]")
        |> render_keyup(%{"key" => "Enter"})

      {:ok, document} = Floki.parse_document(rendered)
      # There is now 1 tile at zoom level 0
      assert [_, _ | _] = Floki.find(document, "image")
    end

    test "toggles the server-rendered viewport-filling mode", %{conn: conn} do
      {:ok, view, rendered} = live(conn, "/")
      {:ok, document} = Floki.parse_document(rendered)
      [map] = Floki.find(document, "#live-map")

      assert Floki.attribute(map, "data-live-map-fullscreen") === ["false"]
      assert Floki.attribute(map, "width") === ["300"]
      assert Floki.attribute(map, "height") === ["150"]

      rendered =
        view
        |> element("#live-map [aria-label=\"Enter Fullscreen\"]")
        |> render_click()

      {:ok, document} = Floki.parse_document(rendered)
      [map] = Floki.find(document, "#live-map")
      assert Floki.attribute(map, "data-live-map-fullscreen") === ["true"]
      assert Floki.attribute(map, "width") === ["100%"]
      assert Floki.attribute(map, "height") === ["100%"]
      assert Floki.attribute(map, "class") === ["live-map-fullscreen"]
      assert Floki.attribute(map, "style") |> hd() =~ "position: fixed"
      assert [_exit] = Floki.find(map, "[aria-label='Exit Fullscreen']")

      rendered =
        view
        |> element("#live-map [aria-label=\"Exit Fullscreen\"]")
        |> render_click()

      assert rendered =~ ~s(data-live-map-fullscreen="false")
      assert rendered =~ ~s(aria-label="Enter Fullscreen")
    end

    test "uses the server-owned step for zoom and clamps at zero" do
      socket = prepared_map_socket(zoom: 1, map_control: [%{action: "zoom-in", step: 2}])

      assert {:noreply, zoomed_in} =
               LiveMap.handle_event("map_control", %{"action" => "zoom-in"}, socket)

      assert zoomed_in.assigns.zoom === 3

      socket = prepared_map_socket(zoom: 1, map_control: [%{action: "zoom-out", step: 2}])

      assert {:noreply, zoomed_out} =
               LiveMap.handle_event("map_control", %{"action" => "zoom-out"}, socket)

      assert zoomed_out.assigns.zoom === 0
    end

    test "defaults step to one and ignores unknown or tampered actions" do
      socket = prepared_map_socket(zoom: 1, map_control: [%{action: "zoom-in"}])

      assert {:noreply, zoomed} =
               LiveMap.handle_event("map_control", %{"action" => "zoom-in"}, socket)

      assert zoomed.assigns.zoom === 2

      assert {:noreply, unchanged} =
               LiveMap.handle_event("map_control", %{"action" => "pan-right"}, socket)

      assert unchanged === socket

      assert {:noreply, unchanged} = LiveMap.handle_event("map_control", %{}, socket)
      assert unchanged === socket
    end

    test "reports control-driven bounds changes through the server callback" do
      test_pid = self()

      socket =
        prepared_map_socket(
          width: 512,
          zoom: 2,
          map_control: [%{action: "pan-right"}],
          on_bounds_changed: fn view -> send(test_pid, {:bounds_changed, view}) end
        )

      assert {:noreply, _updated} =
               LiveMap.handle_event("map_control", %{"action" => "pan-right"}, socket)

      assert_receive {:bounds_changed,
                      %{
                        action: "pan-right",
                        center: {latitude, longitude},
                        id: "live-map",
                        zoom: 2
                      }}

      assert_in_delta latitude, 0.0, 1.0e-10
      assert_in_delta longitude, 90.0, 1.0e-10
    end

    test "does not report unchanged views and rejects an invalid callback" do
      test_pid = self()

      socket =
        prepared_map_socket(
          zoom: 0,
          map_control: [%{action: "zoom-out"}],
          on_bounds_changed: fn view -> send(test_pid, {:bounds_changed, view}) end
        )

      assert {:noreply, unchanged} =
               LiveMap.handle_event("map_control", %{"action" => "zoom-out"}, socket)

      assert unchanged === socket
      refute_receive {:bounds_changed, _view}

      invalid =
        prepared_map_socket(
          map_control: [%{action: "zoom-in"}],
          on_bounds_changed: :invalid
        )

      assert_raise ArgumentError, ~r/on_bounds_changed must be a function/, fn ->
        LiveMap.handle_event("map_control", %{"action" => "zoom-in"}, invalid)
      end
    end

    test "accepts legacy Spacebar and ignores non-activation keys before dispatch" do
      socket = prepared_map_socket(zoom: 1, map_control: [%{action: "zoom-in", step: 2}])

      assert {:noreply, zoomed} =
               LiveMap.handle_event(
                 "map_control",
                 %{"action" => "zoom-in", "key" => "Spacebar"},
                 socket
               )

      assert zoomed.assigns.zoom === 3

      assert {:noreply, unchanged} =
               LiveMap.handle_event(
                 "map_control",
                 %{"action" => "zoom-in", "key" => "ArrowUp"},
                 socket
               )

      assert unchanged === socket
    end

    test "pans one half-viewport step in every direction" do
      expected = %{
        "pan-up" => {Tile.latitude(1.5, 2), 0.0},
        "pan-right" => {0.0, 90.0},
        "pan-down" => {Tile.latitude(2.5, 2), 0.0},
        "pan-left" => {0.0, -90.0}
      }

      for {action, {expected_latitude, expected_longitude}} <- expected do
        socket =
          prepared_map_socket(
            width: 512,
            height: 256,
            zoom: 2,
            map_control: [%{action: action}]
          )

        assert {:noreply, updated} =
                 LiveMap.handle_event("map_control", %{"action" => action}, socket)

        assert_in_delta updated.assigns.latitude, expected_latitude, 1.0e-10
        assert_in_delta updated.assigns.longitude, expected_longitude, 1.0e-10
      end
    end

    test "multiplies pan distance by step at the current viewport and zoom" do
      socket =
        prepared_map_socket(
          width: 300,
          height: 200,
          zoom: 3,
          map_control: [%{action: "pan-right", step: 2}]
        )

      assert {:noreply, updated} =
               LiveMap.handle_event("map_control", %{"action" => "pan-right"}, socket)

      expected_x = Tile.x(0.0, 3) + 2 * (300 / 2.0) / 256.0
      assert_in_delta updated.assigns.longitude, Tile.longitude(expected_x, 3), 1.0e-10
    end

    test "wraps horizontally and clamps vertical panning to Web Mercator" do
      horizontal =
        prepared_map_socket(
          center: {0, 170},
          width: 512,
          zoom: 2,
          map_control: [%{action: "pan-right"}]
        )

      assert {:noreply, wrapped} =
               LiveMap.handle_event("map_control", %{"action" => "pan-right"}, horizontal)

      assert_in_delta wrapped.assigns.longitude, 260.0, 1.0e-10

      for {action, expected_latitude} <- [
            {"pan-up", Tile.latitude(0, 0)},
            {"pan-down", Tile.latitude(1, 0)}
          ] do
        vertical =
          prepared_map_socket(
            height: 1024,
            zoom: 0,
            map_control: [%{action: action, step: 2}]
          )

        assert {:noreply, clamped} =
                 LiveMap.handle_event("map_control", %{"action" => action}, vertical)

        assert_in_delta clamped.assigns.latitude, expected_latitude, 1.0e-10
      end
    end

    test "a pan moves the layers, and keeps the markers, the shapes and the tiles" do
      socket =
        prepared_map_socket(
          width: 512,
          height: 256,
          zoom: 2,
          map_control: [%{action: "pan-right"}],
          marker: [%{id: "center", position: {0, 0}, title: "Center"}],
          polyline: [%{id: "line", points: [%{latitude: 0, longitude: 0}]}],
          polygon: [%{id: "area", points: [%{latitude: 0, longitude: 0}]}]
        )

      # The point 0,0 is at 512, 512 of the world at zoom 2, and the layers
      # move by -256, -384: on the screen, at 256, 128.
      assert [%{x: 512.0, y: 512.0}] = socket.assigns.marker_overlays

      assert Enum.all?(socket.assigns.shape_overlays, fn shape ->
               shape.points == [{512.0, 512.0}]
             end)

      assert socket.assigns.layer_style === "transform: translate(-256.0px, -384.0px);"

      # The socket after its render: nothing changed yet.
      socket = %{socket | assigns: %{socket.assigns | __changed__: %{}}}

      assert {:noreply, updated} =
               LiveMap.handle_event("map_control", %{"action" => "pan-right"}, socket)

      # So LiveView sends no new marker and no new point.
      changed = updated.assigns.__changed__
      assert Map.has_key?(changed, :layer_style)
      refute Map.has_key?(changed, :marker_overlays)
      refute Map.has_key?(changed, :shape_overlays)
      refute Map.has_key?(changed, :layer_key)

      # Only the move of the layers changes: on the screen, the point is
      # at 0, 128.
      assert updated.assigns.marker_overlays === socket.assigns.marker_overlays
      assert updated.assigns.shape_overlays === socket.assigns.shape_overlays
      assert updated.assigns.layer_key === socket.assigns.layer_key
      assert updated.assigns.layer_style === "transform: translate(-512.0px, -384.0px);"
      refute updated.assigns.tiles === socket.assigns.tiles
    end

    test "an update of the parent keeps the geometry of the shapes that did not change" do
      points = for i <- 0..20, do: %{latitude: i, longitude: i * 2}
      line = &%{id: &1, points: &2, class: &3}

      update = fn socket, assigns ->
        {:ok, socket} =
          LiveMap.update(assigns, %{socket | assigns: %{socket.assigns | __changed__: %{}}})

        socket
      end

      text = fn socket, id ->
        Enum.find(socket.assigns.shape_overlays, &(&1.id == id)).points_attribute
      end

      socket =
        prepared_map_socket(
          zoom: 3,
          polyline: [line.("a", points, "old"), line.("b", points, "old")]
        )

      # A new marker, and the same points in new lists: no shape changes.
      same = Enum.map(points, &Map.new/1)

      updated =
        update.(socket, %{
          marker: [%{id: "m", position: {1, 1}, title: "M"}],
          polyline: [line.("a", same, "old"), line.("b", same, "old")]
        })

      assert Map.has_key?(updated.assigns.__changed__, :marker_overlays)
      refute Map.has_key?(updated.assigns.__changed__, :shape_overlays)
      refute Map.has_key?(updated.assigns.__changed__, :shape_projections)

      # A new class and a new shape before the others: the text of the points
      # is the same text, not an equal one.
      restyled =
        update.(updated, %{
          polyline: [
            line.("c", points, "new"),
            line.("a", points, "new"),
            line.("b", points, "new")
          ]
        })

      assert Enum.map(restyled.assigns.shape_overlays, & &1.class) == ["new", "new", "new"]

      for id <- ["a", "b"],
          do: assert(:erts_debug.same(text.(restyled, id), text.(socket, id)))

      # One more point in one of the lines changes only that line.
      longer =
        update.(restyled, %{
          polyline: [
            line.("a", points ++ [%{latitude: 30, longitude: 60}], "new"),
            line.("b", points, "new")
          ]
        })

      assert String.starts_with?(text.(longer, "a"), text.(socket, "a") <> " ")
      assert :erts_debug.same(text.(longer, "b"), text.(socket, "b"))

      # A shape that goes leaves nothing.
      assert Map.keys(longer.assigns.shape_projections) == [
               "live-map-polyline-a",
               "live-map-polyline-b"
             ]

      assert update.(longer, %{polyline: []}).assigns.shape_projections == %{}
    end

    test "a new zoom gives the layers new ids" do
      socket = prepared_map_socket(zoom: 2, map_control: [%{action: "zoom-in"}])
      assert socket.assigns.layer_key === "2-0-0"

      assert {:noreply, updated} =
               LiveMap.handle_event("map_control", %{"action" => "zoom-in"}, socket)

      assert updated.assigns.layer_key === "3-0-0"

      html =
        render_component(
          LiveMap,
          Map.take(updated.assigns, [:id, :width, :height, :center, :zoom])
        )

      assert html =~ ~s(id="live-map-tile-layer-3-0-0")
      assert html =~ ~s(id="live-map-marker-layer-3-0-0")
    end

    test "far from the corner of the world, the layers draw from the corner of a cell" do
      # At zoom 18, the world has 2^26 pixels: the layers draw from the
      # corner of the cell of 2^20 pixels that holds the center.
      socket =
        prepared_map_socket(
          width: 200,
          height: 100,
          zoom: 18,
          center: {21.0285, 105.8542},
          marker: [%{id: "hanoi", position: {21.0285, 105.8542}, title: "Hà Nội"}]
        )

      center_x = LiveMap.Tile.x(105.8542, 18) * 256
      center_y = LiveMap.Tile.y(21.0285, 18) * 256
      origin_x = floor(center_x / 1_048_576) * 1_048_576
      origin_y = floor(center_y / 1_048_576) * 1_048_576

      assert socket.assigns.layer_key ===
               "18-#{div(origin_x, 1_048_576)}-#{div(origin_y, 1_048_576)}"

      assert [%{x: x, y: y}] = socket.assigns.marker_overlays
      assert x >= 0 and x < 1_048_576 and y >= 0 and y < 1_048_576

      {offset_x, offset_y} = parse_offset(socket.assigns.layer_style)
      assert_in_delta x + offset_x, 100.0, 0.02
      assert_in_delta y + offset_y, 50.0, 0.02
    end
  end

  describe "coordinate updates propagate to LiveMap component" do
    test "accepts a Google-style center and gives it precedence over legacy coordinates" do
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

      assert {:ok, updated} =
               LiveMap.update(
                 %{
                   id: "test-map",
                   width: 0,
                   height: 0,
                   center: "10.3458, 107.0705",
                   latitude: 1,
                   longitude: 2,
                   zoom: 1
                 },
                 socket
               )

      assert updated.assigns.latitude === 10.3458
      assert updated.assigns.longitude === 107.0705
    end

    test "accepts center tuples and LatLng-style maps" do
      for center <- [{10, 20}, %{lat: 10, lng: 20}, %{"lat" => 10, "lng" => 20}] do
        rendered = component(center: center, zoom: 1)
        assert rendered =~ "<svg"
      end
    end

    test "rejects an invalid center" do
      assert_raise ArgumentError, ~r/invalid center/, fn ->
        component(center: "north,west")
      end
    end

    test "viewBox updates when coordinates change" do
      # Render the component at initial coordinates (0, 0)
      initial_html =
        render_component(LiveMap,
          id: "test-map",
          width: 300,
          height: 150,
          latitude: 0.0,
          longitude: 0.0,
          zoom: 1
        )

      {:ok, initial_doc} = Floki.parse_document(initial_html)
      initial_viewboxes = get_layer_viewboxes(initial_doc)

      # Render the component at updated coordinates
      updated_html =
        render_component(LiveMap,
          id: "test-map",
          width: 300,
          height: 150,
          latitude: 10.3458,
          longitude: 107.0705,
          zoom: 1
        )

      {:ok, updated_doc} = Floki.parse_document(updated_html)
      updated_viewboxes = get_layer_viewboxes(updated_doc)

      # The viewBox should reflect the new coordinates
      # The viewBox should be static, but tile coordinates should change
      assert initial_viewboxes == updated_viewboxes,
             "viewBox should remain static."

      initial_tiles = Floki.find(initial_doc, "image") |> Enum.map(&Floki.attribute(&1, "x"))
      updated_tiles = Floki.find(updated_doc, "image") |> Enum.map(&Floki.attribute(&1, "x"))
      assert initial_tiles != updated_tiles, "Tiles should move when coordinates change"
    end

    test "viewBox reflects correct center for given coordinates" do
      rendered =
        render_component(LiveMap,
          id: "test-map",
          width: 300,
          height: 150,
          latitude: 10.3458,
          longitude: 107.0705,
          zoom: 14
        )

      {:ok, document} = Floki.parse_document(rendered)
      viewboxes = get_layer_viewboxes(document)

      # All layer viewboxes should use the same viewbox
      assert length(Enum.uniq(viewboxes)) == 1,
             "All layers should share the same viewBox, got: #{inspect(viewboxes)}"

      # The viewBox should correspond to the given coordinates
      expected_viewbox = "0 0 300 150"
      assert hd(viewboxes) == expected_viewbox
    end

    test "update/2 properly marks assigns as changed when coordinates change" do
      # This test directly exercises the update/2 path to verify that
      # __changed__ tracking is correct after coordinate updates.

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          flash: %{}
        },
        endpoint: @endpoint
      }

      # First update with initial coordinates
      {:ok, socket1} =
        LiveMap.update(
          %{
            id: "test-map",
            width: 300,
            height: 150,
            latitude: 0.0,
            longitude: 0.0,
            zoom: 1
          },
          socket
        )

      # Clear __changed__ to simulate the end of a render cycle
      socket1 = %{socket1 | assigns: Map.put(socket1.assigns, :__changed__, %{})}

      # Second update with changed coordinates
      {:ok, socket2} =
        LiveMap.update(
          %{
            id: "test-map",
            width: 300,
            height: 150,
            latitude: 10.3458,
            longitude: 107.0705,
            zoom: 1
          },
          socket1
        )

      # Verify coordinates were actually updated
      assert socket2.assigns[:latitude] == 10.3458, "latitude should be updated"
      assert socket2.assigns[:longitude] == 107.0705, "longitude should be updated"

      # Verify __changed__ includes the changed keys
      changed = socket2.assigns[:__changed__]
      assert changed != nil, "__changed__ should be present"

      assert Map.has_key?(changed, :latitude),
             "latitude should be marked as changed, __changed__ = #{inspect(changed)}"

      assert Map.has_key?(changed, :longitude),
             "longitude should be marked as changed, __changed__ = #{inspect(changed)}"
    end
  end

  # The style of a layer of a map (its move to the view).
  defp layer_style(document, layer) do
    [group] = Floki.find(document, "g.live-map-layer[id^='live-map-#{layer}-layer-']")
    [style] = Floki.attribute(group, "style")
    style
  end

  defp layer_offset(document, layer), do: parse_offset(layer_style(document, layer))

  # A number of the move can have an exponent: -17600.0 is "-1.76e4".
  defp parse_offset(style) do
    [x, y] =
      Regex.run(~r/translate\((-?[\d.]+(?:e-?\d+)?)px, (-?[\d.]+(?:e-?\d+)?)px\)/, style,
        capture: :all_but_first
      )

    {String.to_float(x), String.to_float(y)}
  end

  defp component(assigns \\ []) do
    assigns = Keyword.merge([id: "live-map"], assigns)
    render_component(LiveMap, assigns)
  end

  defp map_control_label(action) do
    action
    |> String.split("-")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp expand_map_controls(view) do
    view
    |> element("#live-map [role=\"button\"][aria-label=\"Expand Map Controls\"]")
    |> render_click()
  end

  defp component_with_markers(markers, assigns \\ []) do
    defaults = %{
      id: "live-map",
      width: 300,
      height: 150,
      latitude: 0,
      longitude: 0,
      zoom: 0,
      markers: markers,
      marker_body: :html
    }

    assigns = Map.merge(defaults, Enum.into(assigns, %{}))

    render_component(
      fn assigns ->
        ~H"""
        <.live_component
          module={LiveMap}
          id={@id}
          width={@width}
          height={@height}
          center={{@latitude, @longitude}}
          zoom={@zoom}
        >
          <:marker
            :if={@marker_body == :html}
            :for={marker <- @markers}
            id={marker.id}
            position={{marker.latitude, marker.longitude}}
            title={marker.label}
          >
            <div data-html-marker={marker.id} class="rounded-full bg-sky-600 px-3 py-1 text-white">
              {marker.label}
            </div>
          </:marker>

          <:marker
            :if={@marker_body == :none}
            :for={marker <- @markers}
            id={marker.id}
            position={{marker.latitude, marker.longitude}}
            title={marker.label}
          />

          <:marker
            :if={@marker_body == :blank}
            :for={marker <- @markers}
            id={marker.id}
            position={{marker.latitude, marker.longitude}}
            title={marker.label}
          >
          </:marker>
        </.live_component>
        """
      end,
      assigns
    )
  end

  defp component_with_map_controls(assigns \\ %{}) do
    assigns = Map.put_new(assigns, :map_controls_expanded?, false)

    render_component(
      fn assigns ->
        ~H"""
        <.live_component
          module={LiveMap}
          id="live-map"
          width={300}
          height={150}
          zoom={0}
          map_controls_expanded?={@map_controls_expanded?}
        >
          <:map_control action="pan-up">
            <span data-map-control-body="pan-up">↑</span>
          </:map_control>

          <:map_control action="pan-left">
            <span data-map-control-body="pan-left">←</span>
          </:map_control>

          <:map_control action="pan-right" step={2}>
            <span data-map-control-body="pan-right">→</span>
          </:map_control>

          <:map_control action="pan-down">
            <span data-map-control-body="pan-down">↓</span>
          </:map_control>

          <:map_control action="zoom-in">
            <span data-map-control-body="zoom-in">+</span>
          </:map_control>

          <:map_control action="zoom-out">
            <span data-map-control-body="zoom-out">-</span>
          </:map_control>

          <:map_control action="fullscreen">
            <span data-map-control-body="fullscreen">⛶</span>
          </:map_control>
        </.live_component>
        """
      end,
      assigns
    )
  end

  defp component_with_zoom_only_controls(assigns \\ %{}) do
    render_component(
      fn assigns ->
        ~H"""
        <.live_component module={LiveMap} id="live-map" width={300} height={150} zoom={0}>
          <:map_control action="zoom-in">+</:map_control>
          <:map_control action="zoom-out">-</:map_control>
        </.live_component>
        """
      end,
      assigns
    )
  end

  defp component_with_legacy_zoom_controls(assigns \\ %{}) do
    render_component(
      fn assigns ->
        ~H"""
        <.live_component module={LiveMap} id="live-map" width={300} height={150} zoom={0}>
          <:zoom_in>
            <span data-map-control-body="legacy-zoom-in">+</span>
          </:zoom_in>

          <:zoom_out>
            <span data-map-control-body="legacy-zoom-out">-</span>
          </:zoom_out>

          <:map_control action="zoom-in">
            <span data-map-control-body="new-zoom-in">New +</span>
          </:map_control>
        </.live_component>
        """
      end,
      assigns
    )
  end

  defp prepared_map_socket(assigns) do
    defaults = %{
      id: "live-map",
      width: 300,
      height: 150,
      center: {0, 0},
      zoom: 0,
      map_control: [],
      marker: [],
      polyline: [],
      polygon: []
    }

    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
    {:ok, socket} = LiveMap.update(Map.merge(defaults, Map.new(assigns)), socket)
    socket
  end

  defp component_with_shapes(polylines, assigns \\ []) do
    defaults = %{
      id: "live-map",
      width: 300,
      height: 150,
      latitude: 0,
      longitude: 0,
      zoom: 0,
      polylines: polylines,
      polygons: []
    }

    assigns = Map.merge(defaults, Enum.into(assigns, %{}))

    render_component(
      fn assigns ->
        ~H"""
        <.live_component
          module={LiveMap}
          id={@id}
          width={@width}
          height={@height}
          latitude={@latitude}
          longitude={@longitude}
          zoom={@zoom}
        >
          <:polyline
            :for={polyline <- @polylines}
            id={polyline.id}
            points={polyline.points}
          />

          <:polygon
            :for={polygon <- @polygons}
            id={polygon.id}
            points={polygon.points}
            holes={polygon[:holes]}
            group={polygon[:group]}
          />
        </.live_component>
        """
      end,
      assigns
    )
  end

  defp get_layer_viewboxes(document) do
    Floki.find(document, "svg > svg")
    |> Enum.flat_map(&Floki.attribute(&1, "viewbox"))
  end

  test "viewbox/1 returns the correct viewbox for a list of tiles" do
    assert LiveMap.viewbox([]) == "0 0 0 0"
    assert LiveMap.viewbox([%{x: 0, y: 0}]) == "0 0 256 256"

    assert LiveMap.viewbox([
             %{x: 0, y: 0},
             %{x: 0, y: 1},
             %{x: 1, y: 0},
             %{x: 1, y: 1}
           ]) == "0 0 512 512"
  end

  test "viewbox/5 returns the correct viewbox for latitude, longitude, zoom, width, height" do
    assert LiveMap.viewbox(0.0, 0.0, 0, 800, 600) == "-272.0 -172.0 800 600"
  end

  test "update handles async_ref tile layer result properly" do
    socket = %Phoenix.LiveView.Socket{assigns: %{async_ref: :ref, __changed__: %{}}}

    assert {:ok, new_socket} =
             LiveMap.update(
               %{tile_layer_result: %{defs: [], tiles: []}, async_ref: :ref},
               socket
             )

    assert new_socket.assigns.tile_layer == %{defs: [], tiles: []}

    assert {:ok, socket2} =
             LiveMap.update(
               %{tile_layer_result: %{defs: [], tiles: []}, async_ref: :old_ref},
               socket
             )

    assert socket2 == socket
  end

  test "update merges matching vector tile deltas and ignores stale deltas" do
    loading_tile = %{
      type: :svg_use,
      state: "loading",
      display_tile: "2/1/1",
      z: 2,
      x: 256,
      y: 256,
      width: 256,
      height: 256,
      view_box: "0 0 256 256",
      def_id: "loading-2/1/1",
      source_tile: "2/1/1"
    }

    ready_tile = %{
      loading_tile
      | state: "ready",
        view_box: "0 0 1 1",
        def_id: "vector-2-1-1"
    }

    delta = %{
      definition: %{
        id: "vector-2-1-1",
        content: Phoenix.HTML.raw("<svg id=\"vector-2-1-1\"></svg>")
      },
      tiles: [ready_tile]
    }

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        async_ref: :current,
        tile_layer: %{defs: [], tiles: [loading_tile]},
        __changed__: %{}
      }
    }

    assert {:ok, updated} =
             LiveMap.update(%{tile_layer_delta: delta, async_ref: :current}, socket)

    assert [%{state: "ready", display_tile: "2/1/1"}] = updated.assigns.tile_layer.tiles
    assert updated.assigns.tile_layer.cached_tiles["2/1/1"].state == "ready"

    assert [definition] = updated.assigns.tile_layer.defs
    assert definition |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary() =~ "vector-2-1-1"

    assert {:ok, unchanged} =
             LiveMap.update(%{tile_layer_delta: delta, async_ref: :stale}, socket)

    assert unchanged == socket
  end

  test "update retains late vector tiles from the same source and style after panning" do
    loading_tile = %{
      type: :svg_use,
      state: "loading",
      display_tile: "2/2/1",
      z: 2,
      x: 512,
      y: 256,
      width: 256,
      height: 256,
      view_box: "0 0 256 256",
      def_id: "loading-2/2/1",
      source_tile: "2/2/1"
    }

    late_tile = %{
      loading_tile
      | state: "ready",
        display_tile: "2/1/1",
        x: 256,
        view_box: "0 0 1 1",
        def_id: "vector-2-1-1"
    }

    delta = %{
      definition: %{
        id: "vector-2-1-1",
        content: Phoenix.HTML.raw("<svg id=\"vector-2-1-1\"></svg>")
      },
      tiles: [late_tile]
    }

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        async_ref: :current_pan,
        tile_cache_context: {:source, "css"},
        tile_layer: %{defs: [], tiles: [loading_tile]},
        __changed__: %{}
      }
    }

    assert {:ok, updated} =
             LiveMap.update(
               %{
                 tile_layer_delta: delta,
                 async_ref: :previous_pan,
                 tile_cache_context: {:source, "css"}
               },
               socket
             )

    assert updated.assigns.tile_layer.tiles == [loading_tile]
    assert updated.assigns.tile_layer.cached_tiles["2/1/1"].state == "ready"
  end

  test "renders cached parent content instead of a spinner for loading child tiles" do
    placeholder_tile = %{
      type: :svg_use,
      state: "loading",
      placeholder: true,
      fallback_tile: "1/0/0",
      display_tile: "2/1/1",
      z: 2,
      x: 256,
      y: 256,
      width: 256,
      height: 256,
      view_box: "0.5 0.5 0.5 0.5",
      def_id: "parent-definition",
      source_tile: "2/1/1"
    }

    html =
      LiveMap.live_map(%{
        id: "cached-map",
        class: nil,
        title: "",
        width: 256,
        height: 256,
        zoom: 2,
        origin_x: 256,
        origin_y: 256,
        layer_key: "2-0-0",
        layer_style: "transform: translate(0.0px, 0.0px);",
        style: [],
        fullscreen?: false,
        fullscreen_control: nil,
        map_controls: [],
        zoom_in: [],
        zoom_out: [],
        myself: nil,
        shape_overlays: [],
        marker_overlays: [],
        background_tiles: [],
        background_opacity: 0,
        attribution: nil,
        attribution_url: nil,
        tile_layer: %{
          defs: [Phoenix.HTML.raw("<svg id=\"parent-definition\"></svg>")],
          tiles: [placeholder_tile]
        }
      })
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()

    assert html =~ ~s(data-live-map-tile-placeholder="parent")
    assert html =~ ~s(data-live-map-fallback-tile="1/0/0")
    assert html =~ ~s(<use href="#parent-definition")
    refute html =~ "animateTransform"
  end

  test "update turns unfinished tiles into errors when vector streaming completes" do
    tile = %{
      type: :svg_use,
      state: "loading",
      display_tile: "0/0/0",
      z: 0,
      x: 0,
      y: 0,
      width: 256,
      height: 256,
      view_box: "0 0 256 256",
      def_id: "loading-0/0/0",
      source_tile: "0/0/0"
    }

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        async_ref: :current,
        tile_layer: %{defs: [], tiles: [tile]},
        __changed__: %{}
      }
    }

    assert {:ok, updated} =
             LiveMap.update(%{tile_layer_complete: true, async_ref: :current}, socket)

    assert [%{state: "error", error_reason: "task-exit"}] = updated.assigns.tile_layer.tiles
  end

  test "the end of the requests of a render touches only the tiles of these requests" do
    loading = fn id ->
      %{
        type: :svg_use,
        state: "loading",
        display_tile: id,
        z: 0,
        x: 0,
        y: 0,
        width: 256,
        height: 256,
        view_box: "0 0 256 256",
        def_id: "loading-#{id}",
        source_tile: id,
        request: %{def_id: "def-#{id}"}
      }
    end

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        async_ref: :second,
        tile_requests: %{"def-1/0/0" => :first, "def-1/1/0" => :second},
        tile_layer: %{defs: [], tiles: [loading.("1/0/0"), loading.("1/1/0")]},
        __changed__: %{}
      }
    }

    states = fn socket -> Enum.map(socket.assigns.tile_layer.tiles, & &1.state) end

    assert {:ok, first} = LiveMap.update(%{tile_layer_complete: true, async_ref: :first}, socket)
    assert states.(first) == ["error", "loading"]
    assert first.assigns.tile_requests == %{"def-1/1/0" => :second}

    assert {:ok, second} = LiveMap.update(%{tile_layer_complete: true, async_ref: :second}, first)
    assert states.(second) == ["error", "error"]
    assert second.assigns.tile_requests == %{}

    # A reference that has no requests changes nothing.
    assert {:ok, ^socket} = LiveMap.update(%{tile_layer_complete: true, async_ref: :old}, socket)
  end

  test "renders MVT source async" do
    html =
      render_component(LiveMap,
        id: "mvt-map",
        tile_source: %{type: :mvt, url: "http://localhost/{z}/{x}/{y}.mvt"}
      )

    assert html =~ "data-live-map-tile-state=\"loading\""
  end
end
