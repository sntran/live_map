defmodule LiveMap.MarkerTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias LiveMap.Marker

  test "projects slot data into renderable marker overlay data" do
    marker =
      Marker.project(
        %{id: 42, position: "0,0", title: "Center marker"},
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    assert marker.id === "42"
    assert marker.dom_id === "live-map-marker-42"
    assert marker.title === "Center marker"
    assert marker.label === "Center marker"
    assert_in_delta marker.x, 128.0, 1.0e-6
    assert_in_delta marker.y, 128.0, 1.0e-6
    assert marker.has_body === false
  end

  test "projects polyline points into SVG point coordinates" do
    polyline =
      Marker.project_shape(
        :polyline,
        %{id: "route", points: [%{latitude: 0, longitude: 0}, %{latitude: 0, longitude: 10}]},
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    assert polyline.id === "route"
    assert polyline.dom_id === "live-map-polyline-route"
    assert polyline.points === [{128.0, 128.0}, {135.11, 128.0}]
    assert polyline.points_attribute === "128.0,128.0 135.11,128.0"
    assert polyline.type === :polyline
  end

  test "drops the points of a shape that are nearer than half a pixel to the point before" do
    # At zoom 0, 0.001 degree is less than 0.001 pixel.
    points =
      for i <- 0..100, do: %{latitude: 0, longitude: i * 0.001}

    polyline =
      Marker.project_shape(
        :polyline,
        %{points: points ++ [%{latitude: 0, longitude: 10}, %{latitude: 0, longitude: 10.001}]},
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    # The first point, the point 7.11 pixels to the east, and the last
    # point, so the line ends at its end.
    assert polyline.points === [{128.0, 128.0}, {135.11, 128.0}, {135.11, 128.0}]

    single =
      Marker.project_shape(
        :polygon,
        %{points: [%{latitude: 0, longitude: 0}]},
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    assert single.points === [{128.0, 128.0}]
  end

  test "uses fallback DOM ids and preserves float coordinates" do
    marker =
      Marker.project(
        %{position: %{lat: 1.5, lng: 2.5}, title: "Float marker", inner_block: fn -> nil end},
        "live-map",
        1,
        0,
        0,
        3,
        0.0
      )

    polygon =
      Marker.project_shape(
        :polygon,
        %{
          points: [
            %{latitude: 0.0, longitude: 0.0},
            %{latitude: 0.0, longitude: 1.0},
            %{latitude: 1.0, longitude: 1.0}
          ]
        },
        "live-map",
        0,
        0,
        0,
        2,
        0.0
      )

    assert marker.id === nil
    assert marker.dom_id === "live-map-marker-3"
    assert marker.has_body === true
    assert marker.latitude === 1.5
    assert marker.longitude === 2.5
    assert polygon.dom_id === "live-map-polygon-2"
  end

  test "raises on invalid marker coordinates" do
    assert_raise ArgumentError, ~r/invalid position/, fn ->
      Marker.project(%{position: "north,0", title: "Bad marker"}, "live-map", 0, 0, 0, 0, 0.0)
    end
  end

  test "keeps latitude, longitude, and label as deprecated fallbacks" do
    marker =
      Marker.project(
        %{latitude: "1.5", longitude: "2.5", label: "Legacy marker"},
        "live-map",
        1,
        0,
        0,
        0,
        0.0
      )

    assert marker.latitude === 1.5
    assert marker.longitude === 2.5
    assert marker.title === "Legacy marker"
  end

  test "prefers position and title over deprecated marker attributes" do
    marker =
      Marker.project(
        %{
          position: {1, 2},
          title: "Current marker",
          latitude: 30,
          longitude: 40,
          label: "Legacy marker"
        },
        "live-map",
        1,
        0,
        0,
        0,
        0.0
      )

    assert marker.latitude === 1.0
    assert marker.longitude === 2.0
    assert marker.title === "Current marker"
  end

  test "requires a complete position and a title" do
    assert_raise ArgumentError, ~r/marker requires position/, fn ->
      Marker.project(%{title: "Missing"}, "live-map", 0, 0, 0, 0, 0.0)
    end

    assert_raise ArgumentError, ~r/must both be provided/, fn ->
      Marker.project(%{latitude: 1, title: "Partial"}, "live-map", 0, 0, 0, 0, 0.0)
    end

    assert_raise ArgumentError, ~r/marker requires title/, fn ->
      Marker.project(%{position: {1, 2}}, "live-map", 0, 0, 0, 0, 0.0)
    end
  end

  test "projects polygon points into SVG point coordinates" do
    polygon =
      Marker.project_shape(
        :polygon,
        %{
          id: "district",
          points: [
            %{latitude: 0, longitude: 0},
            %{latitude: 0, longitude: 10},
            %{latitude: 10, longitude: 10}
          ]
        },
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    assert polygon.dom_id === "live-map-polygon-district"

    assert polygon.points_attribute ===
             "128.0,128.0 135.11,128.0 135.11,120.85"

    assert polygon.type === :polygon
  end

  defp ring(points), do: Enum.map(points, fn {lat, lng} -> %{latitude: lat, longitude: lng} end)

  test "projects the holes of a polygon, in the copy of the world of its points" do
    polygon =
      Marker.project_shape(
        :polygon,
        %{
          id: "fog",
          group: :fog,
          points: ring([{-10, -10}, {-10, 10}, {10, 10}, {10, -10}]),
          holes: [
            ring([{-5, -5}, {-5, 5}, {5, 5}]),
            # The same hole, in the copy of the world on the right.
            ring([{-5, 355}, {-5, 365}, {5, 365}]),
            # A hole of less than half a pixel has no area.
            ring([{0, 0}, {0, 0.001}, {0.001, 0.001}])
          ]
        },
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    assert polygon.group === "fog"
    assert [hole, hole] = polygon.holes
    assert hole === [{124.44, 131.56}, {131.56, 131.56}, {131.56, 124.44}]

    assert polygon.path ===
             "M120.89,135.15 135.11,135.15 135.11,120.85 120.89,120.85Z " <>
               "M124.44,131.56 131.56,131.56 131.56,124.44Z " <>
               "M124.44,131.56 131.56,131.56 131.56,124.44Z"
  end

  test "a polyline has no holes, and a shape with no group has none" do
    polyline =
      Marker.project_shape(
        :polyline,
        %{points: ring([{0, 0}, {0, 10}]), holes: [ring([{0, 0}, {0, 1}, {1, 1}])]},
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    assert polyline.holes === []
    assert polyline.group === nil
  end

  test "a shape with no points, and a line over the line of 180° to the west" do
    empty =
      Marker.project_shape(
        :polygon,
        %{points: [], holes: [ring([{-5, -5}, {-5, 5}, {5, 5}])]},
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    assert empty.points === []
    assert empty.points_attribute === ""
    assert [[_, _, _]] = empty.holes

    # From -170° to 170°: one step of 20° to the west, not 340° to the east.
    line =
      Marker.project_shape(
        :polyline,
        %{points: ring([{0, -170}, {0, 170}])},
        "live-map",
        0,
        0,
        0,
        0,
        0.0
      )

    assert [{x1, _}, {x2, _}] = line.points
    assert_in_delta x1 - x2, 20 / 360 * 256, 0.1
  end

  describe "the projection of the update before" do
    @line [{48.0, 2.0}, {48.1, 2.1}, {48.2, 2.3}]
    @hole [{48.05, 2.05}, {48.15, 2.15}, {48.1, 2.25}]

    defp area(attributes \\ %{}),
      do: Map.merge(%{id: "area", points: ring(@line), holes: [ring(@hole)]}, attributes)

    defp project(slot, view \\ [], previous \\ nil) do
      Marker.project_shape(
        :polygon,
        slot,
        "live-map",
        Keyword.get(view, :zoom, 10),
        Keyword.get(view, :origin_x, 0),
        Keyword.get(view, :origin_y, 0),
        0,
        Keyword.get(view, :longitude, 2.0),
        if(previous, do: %{previous.dom_id => previous.projection}, else: %{})
      )
    end

    # The geometry is the one of the shape before, not an equal one.
    defp kept?(shape, before),
      do: :erts_debug.same(shape.projection.geometry, before.projection.geometry)

    test "stays when the points, the holes and the view are the same" do
      before = project(area())

      # The same points in a new list, a different longitude in the same copy
      # of the world, and different attributes.
      for {slot, view} <- [{area(), []}, {area(), [longitude: 100.0]}, {area(%{class: "a"}), []}] do
        shape = project(slot, view, before)
        assert kept?(shape, before)
        assert shape == project(slot, view)
      end

      assert project(area(%{class: "a"}), [], before).class == "a"
    end

    test "changes with the points, the holes, the zoom, the origin and the copy of the world" do
      before = project(area())

      for {slot, view} <- [
            {area(%{points: ring(@line ++ [{48.3, 2.0}])}), []},
            {area(%{holes: []}), []},
            {area(%{holes: [ring(@line)]}), []},
            {area(), [zoom: 11]},
            {area(), [origin_x: 256]},
            {area(), [origin_y: 256]},
            {area(), [longitude: 362.0]}
          ] do
        shape = project(slot, view, before)
        refute kept?(shape, before)
        assert shape == project(slot, view)
        refute shape.path == before.path
      end
    end

    test "is not for points that are not a list: they can be different each time" do
      {:ok, agent} = Agent.start_link(fn -> 1 end)

      points =
        Stream.map(ring(@line), fn point ->
          %{point | latitude: point.latitude * Agent.get_and_update(agent, &{&1, &1 / 2})}
        end)

      for slot <- [area(%{points: points}), area(%{holes: [points]})] do
        before = project(slot)
        refute project(slot, [], before).path == before.path
      end
    end

    test "is the one of the same shape, also for a shape with no points" do
      empty = project(area(%{points: []}))
      assert kept?(project(area(%{points: []}), [longitude: 362.0], empty), empty)

      other = project(area(%{id: "other"}))
      refute kept?(project(area(), [], other), other)
    end
  end

  property "the points of a shape have the numbers of Float.round/2" do
    check all(
            points <-
              list_of(
                {float(min: -85.0, max: 85.0), float(min: -179.0, max: 179.0)},
                min_length: 1,
                max_length: 20
              ),
            zoom <- integer(12..22),
            origin <- integer(0..(256 * 2 ** zoom))
          ) do
      # One shape for each point: a shape has no jump of more than 180°.
      for {latitude, longitude} <- points do
        shape =
          Marker.project_shape(
            :polyline,
            %{points: ring([{latitude, longitude}])},
            "live-map",
            zoom,
            origin,
            origin,
            0,
            longitude
          )

        x = Float.round(LiveMap.Tile.x(longitude, zoom) * 256 - origin, 2)
        y = Float.round(LiveMap.Tile.y(latitude, zoom) * 256 - origin, 2)
        assert shape.points === [{x, y}]
      end
    end
  end

  test "rounds a number near the middle of two hundredths, and near zero, as Float.round/2" do
    # At zoom 0, a longitude of 0 is at 128 pixels: the origin gives the rest.
    for number <- [0.005, 0.015, 1.005, 2.675, 0.004, -0.004, -0.005, 1.0e11],
        near <- [0.0, 1.0e-9, -1.0e-9, 2.0e-5] do
      origin = 128.0 - (number + near)

      shape =
        Marker.project_shape(
          :polyline,
          %{points: ring([{0, 0}])},
          "live-map",
          0,
          origin,
          0,
          0,
          0.0
        )

      expected = Float.round(128.0 - origin, 2)
      assert [{x, 128.0}] = shape.points
      assert x === expected
      assert shape.points_attribute === "#{expected},128.0"
    end
  end
end
