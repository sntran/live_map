defmodule LiveMap.MVT do
  @moduledoc false

  import Bitwise

  alias LiveMap.MVT.Visibility

  @type decode_error :: term()

  @doc """
  Decodes a Mapbox Vector Tile into a tile-local SVG document.

  Options: `:id_prefix`, `:custom_css`, `:schema`, `:drop_hidden` (true to
  drop the elements that the CSS never draws), `:zoom` (the zoom of the
  display), and `:source_zoom` (the zoom of the data, the zoom of the
  display by default). The path data has relative commands with 3
  decimals of the tile (0.26 px of a tile of 256 px), and with 4 decimals
  when the display zoom is more than the zoom of the data: the tile is
  then larger on the screen.
  """
  @spec decode(binary(), keyword()) :: {:ok, Phoenix.HTML.safe()} | {:error, decode_error()}
  def decode(binary, opts \\ []) when is_binary(binary) do
    with {:ok, normalized_binary} <- gunzip(binary),
         {:ok, layers} <- parse_tile(normalized_binary),
         {:ok, svg} <- render_svg(layers, normalized_binary, opts) do
      {:ok, Phoenix.HTML.raw(svg)}
    end
  rescue
    error ->
      {:error,
       {:decode_exception, Exception.message(error), Exception.format_stacktrace(__STACKTRACE__)}}
  end

  @doc false
  # The data of a tile, with no gzip.
  @spec gunzip(binary()) :: {:ok, binary()} | {:error, :invalid_gzip}
  def gunzip(<<0x1F, 0x8B, 0x08, _rest::binary>> = compressed) do
    {:ok, :zlib.gunzip(compressed)}
  rescue
    _error -> {:error, :invalid_gzip}
  end

  def gunzip(binary), do: {:ok, binary}

  defp parse_tile(binary) do
    with {:ok, fields} <- parse_message(binary) do
      fields
      |> Enum.filter(fn {field_number, wire_type, _value} ->
        field_number == 3 and wire_type == 2
      end)
      |> Task.async_stream(
        fn {_field_number, _wire_type, layer_binary} -> parse_layer(layer_binary) end,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)
      |> collect_results()
    end
  end

  defp parse_layer(binary) do
    with {:ok, fields} <- parse_message(binary),
         {:ok, name} <- required_string(fields, 1, :missing_layer_name),
         {:ok, version} <- required_varint(fields, 15, :missing_layer_version),
         :ok <- validate_layer_version(version),
         {:ok, keys} <- parse_strings(fields, 3),
         {:ok, values} <- parse_values(fields, 4),
         extent <- optional_varint(fields, 5, 4096),
         {:ok, features} <-
           parse_features(fields, name, List.to_tuple(keys), List.to_tuple(values), extent) do
      {:ok, %{name: name, extent: extent, features: features}}
    end
  end

  defp parse_features(fields, layer_name, keys, values, extent) do
    fields
    |> Enum.filter(fn {field_number, wire_type, _value} ->
      field_number == 2 and wire_type == 2
    end)
    |> Enum.map(fn {_field_number, _wire_type, feature_binary} ->
      parse_feature(feature_binary, layer_name, keys, values, extent)
    end)
    |> collect_results()
  end

  defp parse_feature(binary, layer_name, keys, values, extent) do
    with {:ok, fields} <- parse_message(binary),
         {:ok, geometry_type} <- parse_geometry_type(optional_varint(fields, 3, nil)),
         {:ok, tags} <- packed_varints(fields, 2),
         {:ok, geometry_binary} <- extract_packed_binary(fields, 4),
         {:ok, properties} <- decode_tags(tags, keys, values),
         {:ok, geometry} <- decode_geometry(geometry_type, geometry_binary) do
      {:ok,
       %{
         id: optional_varint(fields, 1, nil),
         layer: layer_name,
         extent: extent,
         type: geometry_type,
         geometry: geometry,
         properties: properties
       }}
    end
  end

  defp decode_tags(tags, keys, values) do
    if rem(length(tags), 2) != 0,
      do: {:error, :odd_number_of_tags},
      else: decode_tags(tags, keys, values, %{})
  end

  defp decode_tags([], _keys, _values, properties), do: {:ok, properties}

  defp decode_tags([key_index, value_index | rest], keys, values, properties) do
    with {:ok, key} <- indexed_value(keys, key_index, :invalid_key_index),
         {:ok, value} <- indexed_value(values, value_index, :invalid_value_index) do
      decode_tags(rest, keys, values, Map.put(properties, key, value))
    end
  end

  defp extract_packed_binary(fields, field_number) do
    fields
    |> Enum.reduce_while({:ok, []}, fn
      {number, 2, packed_binary}, {:ok, acc} when number == field_number ->
        {:cont, {:ok, [packed_binary | acc]}}

      {number, 0, value}, {:ok, acc} when number == field_number ->
        {:cont, {:ok, [encode_varint(value) | acc]}}

      _other, acc ->
        {:cont, acc}
    end)
    |> case do
      {:ok, iodata} -> {:ok, iodata |> Enum.reverse() |> IO.iodata_to_binary()}
      {:error, _} = error -> error
    end
  end

  defp encode_varint(value) when value < 128, do: <<value>>
  defp encode_varint(value), do: <<band(value, 127) ||| 128, encode_varint(value >>> 7)::binary>>

  defp decode_geometry(:point, commands), do: decode_points(commands, 0, 0, [])
  defp decode_geometry(:line, commands), do: decode_line_parts(commands, 0, 0, [], [])
  defp decode_geometry(:polygon, commands), do: decode_polygon_rings(commands, 0, 0, [], [])

  defp decode_points(<<>>, _x, _y, points), do: {:ok, Enum.reverse(points)}

  defp decode_points(commands, x, y, points) do
    with {:ok, {command_id, count}, rest} <- next_command(commands),
         {:ok, next_x, next_y, next_points, remaining} <-
           read_coordinates(rest, count, x, y, points) do
      if command_id == 1 do
        decode_points(remaining, next_x, next_y, next_points)
      else
        {:error, {:illegal_command, command_id, :point}}
      end
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_point_geometry}
    end
  end

  defp decode_line_parts(<<>>, _x, _y, [], parts), do: {:ok, Enum.reverse(parts)}

  defp decode_line_parts(<<>>, _x, _y, current_part, parts) do
    finalize_line_part(current_part, parts)
  end

  defp decode_line_parts(commands, x, y, current_part, parts) do
    with {:ok, {command_id, count}, rest} <- next_command(commands) do
      case command_id do
        1 ->
          with {:ok, next_parts} <- finalize_open_line_part(current_part, parts),
               {:ok, next_x, next_y, next_points, remaining} <-
                 read_coordinates(rest, count, x, y, []) do
            if length(next_points) == 1 do
              decode_line_parts(remaining, next_x, next_y, Enum.reverse(next_points), next_parts)
            else
              {:error, :invalid_linestring_moveto_count}
            end
          end

        2 ->
          if current_part == [] do
            {:error, :lineto_without_moveto}
          else
            with {:ok, next_x, next_y, next_points, remaining} <-
                   read_coordinates(rest, count, x, y, Enum.reverse(current_part)) do
              decode_line_parts(remaining, next_x, next_y, Enum.reverse(next_points), parts)
            end
          end

        other ->
          {:error, {:illegal_command, other, :line}}
      end
    end
  end

  defp decode_polygon_rings(<<>>, _x, _y, [], rings), do: {:ok, Enum.reverse(rings)}

  defp decode_polygon_rings(<<>>, _x, _y, _current_ring, _rings),
    do: {:error, :unterminated_polygon_ring}

  defp decode_polygon_rings(commands, x, y, current_ring, rings) do
    with {:ok, {command_id, count}, rest} <- next_command(commands) do
      case command_id do
        1 ->
          if current_ring != [] do
            {:error, :moveto_before_closepath}
          else
            with {:ok, next_x, next_y, next_points, remaining} <-
                   read_coordinates(rest, count, x, y, []) do
              if length(next_points) == 1 do
                decode_polygon_rings(remaining, next_x, next_y, Enum.reverse(next_points), rings)
              else
                {:error, :invalid_polygon_moveto_count}
              end
            end
          end

        2 ->
          if current_ring == [] do
            {:error, :lineto_without_moveto}
          else
            with {:ok, next_x, next_y, next_points, remaining} <-
                   read_coordinates(rest, count, x, y, Enum.reverse(current_ring)) do
              decode_polygon_rings(remaining, next_x, next_y, Enum.reverse(next_points), rings)
            end
          end

        7 ->
          if count != 1 do
            {:error, :invalid_closepath_count}
          else
            finalize_polygon_ring(current_ring, rings, rest, x, y)
          end

        other ->
          {:error, {:illegal_command, other, :polygon}}
      end
    end
  end

  defp finalize_polygon_ring(current_ring, rings, rest, x, y) do
    cond do
      length(current_ring) < 3 ->
        {:error, :polygon_ring_too_short}

      ring_area(current_ring) == 0 ->
        {:error, :degenerate_polygon_ring}

      true ->
        decode_polygon_rings(rest, x, y, [], [current_ring | rings])
    end
  end

  defp finalize_open_line_part([], parts), do: {:ok, parts}

  defp finalize_open_line_part(current_part, parts) do
    finalize_line_part(current_part, parts)
  end

  defp finalize_line_part(current_part, _parts) when length(current_part) < 2 do
    {:error, :linestring_too_short}
  end

  defp finalize_line_part(current_part, parts) do
    {:ok, [current_part | parts]}
  end

  defp read_coordinates(commands, 0, x, y, points), do: {:ok, x, y, points, commands}

  defp read_coordinates(commands, count, x, y, points) when count > 0 do
    with {:ok, delta_x, rest} <- next_coordinate(commands),
         {:ok, delta_y, remaining} <- next_coordinate(rest) do
      next_x = x + delta_x
      next_y = y + delta_y
      read_coordinates(remaining, count - 1, next_x, next_y, [{next_x, next_y} | points])
    end
  end

  defp next_command(commands) do
    with {:ok, command_integer, rest} <- next_integer(commands) do
      command_id = band(command_integer, 0x7)
      count = command_integer >>> 3

      if count > 0 do
        {:ok, {command_id, count}, rest}
      else
        {:error, :invalid_command_count}
      end
    end
  end

  defp next_coordinate(commands) do
    with {:ok, value, rest} <- next_integer(commands) do
      {:ok, zigzag_decode(value), rest}
    end
  end

  defp next_integer(<<>>), do: {:error, :truncated_geometry}
  defp next_integer(binary), do: parse_varint(binary)

  defp parse_geometry_type(1), do: {:ok, :point}
  defp parse_geometry_type(2), do: {:ok, :line}
  defp parse_geometry_type(3), do: {:ok, :polygon}
  defp parse_geometry_type(nil), do: {:error, :missing_geometry_type}
  defp parse_geometry_type(type), do: {:error, {:unsupported_geometry_type, type}}

  defp parse_values(fields, field_number) do
    fields
    |> Enum.filter(fn {number, wire_type, _value} ->
      number == field_number and wire_type == 2
    end)
    |> Enum.map(fn {_number, _wire_type, value_binary} -> parse_value(value_binary) end)
    |> collect_results()
  end

  defp parse_value(binary) do
    with {:ok, fields} <- parse_message(binary) do
      case fields do
        [{1, 2, value}] -> {:ok, value}
        [{2, 5, value}] -> {:ok, value}
        [{3, 1, value}] -> {:ok, value}
        [{4, 0, value}] -> {:ok, value}
        [{5, 0, value}] -> {:ok, value}
        [{6, 0, value}] -> {:ok, zigzag_decode(value)}
        [{7, 0, value}] when value in [0, 1] -> {:ok, value == 1}
        [] -> {:error, :empty_value_message}
        _other -> {:error, :unsupported_value_encoding}
      end
    end
  end

  defp parse_strings(fields, field_number) do
    fields
    |> Enum.filter(fn {number, wire_type, _value} ->
      number == field_number and wire_type == 2
    end)
    |> Enum.reduce_while({:ok, []}, fn {_number, _wire_type, value}, {:ok, strings} ->
      if is_binary(value) do
        {:cont, {:ok, [value | strings]}}
      else
        {:halt, {:error, {:expected_string, field_number}}}
      end
    end)
    |> case do
      {:ok, strings} -> {:ok, Enum.reverse(strings)}
      {:error, _reason} = error -> error
    end
  end

  defp packed_varints(fields, field_number) do
    fields
    |> Enum.filter(fn {number, _wire_type, _value} -> number == field_number end)
    |> Enum.reduce_while({:ok, []}, fn
      {_number, 0, value}, {:ok, values} when is_integer(value) ->
        {:cont, {:ok, values ++ [value]}}

      {_number, 2, packed_binary}, {:ok, values} when is_binary(packed_binary) ->
        case decode_packed_varints(packed_binary) do
          {:ok, packed_values} -> {:cont, {:ok, values ++ packed_values}}
          {:error, _reason} = error -> {:halt, error}
        end

      {_number, _wire_type, _value}, _acc ->
        {:halt, {:error, {:unsupported_packed_field, field_number}}}
    end)
  end

  defp decode_packed_varints(binary), do: decode_packed_varints(binary, [])
  defp decode_packed_varints(<<>>, values), do: {:ok, Enum.reverse(values)}

  defp decode_packed_varints(binary, values) do
    with {:ok, value, rest} <- parse_varint(binary) do
      decode_packed_varints(rest, [value | values])
    end
  end

  defp required_string(fields, field_number, error_reason) do
    case Enum.find(fields, fn {number, wire_type, _value} ->
           number == field_number and wire_type == 2
         end) do
      {^field_number, 2, value} when is_binary(value) -> {:ok, value}
      nil -> {:error, error_reason}
      _other -> {:error, {:expected_string, field_number}}
    end
  end

  defp required_varint(fields, field_number, error_reason) do
    case Enum.find(fields, fn {number, wire_type, _value} ->
           number == field_number and wire_type == 0
         end) do
      {^field_number, 0, value} when is_integer(value) -> {:ok, value}
      nil -> {:error, error_reason}
      _other -> {:error, {:expected_varint, field_number}}
    end
  end

  defp optional_varint(fields, field_number, default) do
    case Enum.find(fields, fn {number, wire_type, _value} ->
           number == field_number and wire_type == 0
         end) do
      {^field_number, 0, value} when is_integer(value) -> value
      _other -> default
    end
  end

  defp validate_layer_version(2), do: :ok
  defp validate_layer_version(version), do: {:error, {:unsupported_layer_version, version}}

  defp indexed_value(values, index, _error_reason)
       when is_integer(index) and index >= 0 and index < tuple_size(values),
       do: {:ok, elem(values, index)}

  defp indexed_value(_values, _index, error_reason), do: {:error, error_reason}

  defp parse_message(binary), do: parse_message(binary, [])
  defp parse_message(<<>>, fields), do: {:ok, Enum.reverse(fields)}

  defp parse_message(binary, fields) do
    with {:ok, key, rest} <- parse_varint(binary),
         field_number when field_number > 0 <- key >>> 3,
         wire_type <- band(key, 0x7),
         {:ok, value, remaining} <- parse_field_value(wire_type, rest) do
      parse_message(remaining, [{field_number, wire_type, value} | fields])
    else
      0 -> {:error, :invalid_field_number}
      {:error, _reason} = error -> error
    end
  end

  defp parse_field_value(0, binary), do: parse_varint(binary)

  defp parse_field_value(1, <<value::little-float-size(64), rest::binary>>) do
    {:ok, value, rest}
  end

  defp parse_field_value(1, _binary), do: {:error, :truncated_fixed64}

  defp parse_field_value(2, binary) do
    with {:ok, length, rest} <- parse_varint(binary),
         true <- byte_size(rest) >= length || {:error, :truncated_length_delimited},
         <<value::binary-size(^length), remaining::binary>> <- rest do
      {:ok, value, remaining}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :truncated_length_delimited}
    end
  end

  defp parse_field_value(5, <<value::little-float-size(32), rest::binary>>) do
    {:ok, value, rest}
  end

  defp parse_field_value(5, _binary), do: {:error, :truncated_fixed32}
  defp parse_field_value(wire_type, _binary), do: {:error, {:unsupported_wire_type, wire_type}}

  defp parse_varint(<<0::1, v1::7, rest::binary>>), do: {:ok, v1, rest}

  defp parse_varint(<<1::1, v1::7, 0::1, v2::7, rest::binary>>) do
    {:ok, v1 ||| v2 <<< 7, rest}
  end

  defp parse_varint(<<1::1, v1::7, 1::1, v2::7, 0::1, v3::7, rest::binary>>) do
    {:ok, v1 ||| v2 <<< 7 ||| v3 <<< 14, rest}
  end

  defp parse_varint(<<1::1, v1::7, 1::1, v2::7, 1::1, v3::7, 0::1, v4::7, rest::binary>>) do
    {:ok, v1 ||| v2 <<< 7 ||| v3 <<< 14 ||| v4 <<< 21, rest}
  end

  defp parse_varint(
         <<1::1, v1::7, 1::1, v2::7, 1::1, v3::7, 1::1, v4::7, 0::1, v5::7, rest::binary>>
       ) do
    {:ok, v1 ||| v2 <<< 7 ||| v3 <<< 14 ||| v4 <<< 21 ||| v5 <<< 28, rest}
  end

  defp parse_varint(binary) do
    parse_varint_slow(binary, 0, 0)
  end

  defp parse_varint_slow(<<>>, _shift, _value), do: {:error, :truncated_varint}

  defp parse_varint_slow(_binary, shift, _value) when shift >= 70 do
    {:error, :varint_overflow}
  end

  defp parse_varint_slow(<<0::1, v::7, rest::binary>>, shift, value) do
    {:ok, value ||| v <<< shift, rest}
  end

  defp parse_varint_slow(<<1::1, v::7, rest::binary>>, shift, value) do
    parse_varint_slow(rest, shift + 7, value ||| v <<< shift)
  end

  defp collect_results(results) do
    Enum.reduce_while(results, {:ok, []}, fn
      {:ok, value}, {:ok, acc} -> {:cont, {:ok, [value | acc]}}
      {:error, _reason} = error, _acc -> {:halt, error}
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, _reason} = error -> error
    end
  end

  defp zigzag_decode(value) when is_integer(value) do
    bxor(value >>> 1, -(value &&& 1))
  end

  defp render_svg(layers, binary, opts) do
    hash = short_hash(binary)
    id_prefix = Keyword.get(opts, :id_prefix, hash)
    custom_css = Keyword.get(opts, :custom_css, "")
    zoom = Keyword.get(opts, :zoom, 0)
    decimals = if Keyword.get(opts, :source_zoom, zoom) < zoom, do: 4, else: 3
    label_density = label_density(zoom)
    clip_id = "live-map-mvt-clip-#{id_prefix}"
    css = Enum.join([tile_css(), default_label_css(zoom), custom_css], "\n")

    features = Enum.flat_map(layers, & &1.features)

    features =
      case Keyword.get(opts, :schema) do
        "openmaptiles" -> Enum.flat_map(features, &LiveMap.MVT.OpenMapTiles.normalize/1)
        "protomaps" -> Enum.flat_map(features, &LiveMap.MVT.Protomaps.normalize/1)
        _shortbread -> features
      end

    features =
      if Keyword.get(opts, :drop_hidden, false),
        do: drop_hidden(features, css, zoom),
        else: features

    groups =
      features
      |> Enum.reduce(%{}, &group_feature(&1, &2, decimals))
      |> Enum.sort_by(fn {key, _value} -> key end)

    rendered_paths =
      groups
      |> Enum.map(fn {key, group} -> render_group(key, group) end)
      |> Enum.reject(&is_nil/1)

    {:ok,
     [
       "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 1 1\" preserveAspectRatio=\"none\" overflow=\"hidden\" class=\"live-map-tile-svg live-map-zoom-",
       Integer.to_string(zoom),
       "\" data-live-map-tile-format=\"mvt\" data-live-map-zoom=\"",
       Integer.to_string(zoom),
       "\" data-live-map-label-density=\"",
       label_density,
       "\">",
       "<defs><clipPath id=\"",
       clip_id,
       "\"><rect x=\"0\" y=\"0\" width=\"1\" height=\"1\"/></clipPath></defs>",
       "<style>",
       css,
       "</style>",
       "<g clip-path=\"url(#",
       clip_id,
       ")\">",
       rendered_paths,
       "</g></svg>"
     ]}
  end

  # The features that the CSS can draw. The answer is the same for all the
  # features with the same classes, so `known` keeps it.
  defp drop_hidden(features, css, zoom) do
    visibility =
      Visibility.new(css, ["live-map-tile-svg", "live-map-zoom-#{zoom}"], %{
        "data-live-map-zoom" => Integer.to_string(zoom),
        "data-live-map-label-density" => label_density(zoom)
      })

    {drawn, _known} =
      Enum.flat_map_reduce(features, %{}, fn feature, known ->
        priority = if label(feature), do: label_priority(feature)
        element = {group_key(feature), priority}

        known =
          Map.put_new_lazy(known, element, fn ->
            shape = if priority, do: :text, else: feature.type
            classes = class_names(group_key(feature), shape)
            label_classes = if priority, do: [label_priority_class(priority)], else: []
            Visibility.drawn?(visibility, shape, label_classes ++ classes)
          end)

        if Map.fetch!(known, element), do: {[feature], known}, else: {[], known}
      end)

    drawn
  end

  defp group_key(feature) do
    role = feature_role(feature.layer, feature.properties)
    kind = feature_kind(feature.properties)
    bridge? = truthy?(Map.get(feature.properties, "bridge"))
    tunnel? = truthy?(Map.get(feature.properties, "tunnel"))
    admin_level = Map.get(feature.properties, "admin_level")
    {role, feature.type, kind, bridge?, tunnel?, feature.layer, admin_level}
  end

  # The text of the label of a point.
  defp label(%{type: :point, properties: properties}) do
    Map.get(properties, "name:en") || Map.get(properties, "name_en") ||
      Map.get(properties, "name")
  end

  defp label(_feature), do: nil

  defp group_feature(feature, groups, decimals) do
    {part, items} = geometry_contribution(feature, decimals)

    # Each part of a group is a list of the items of its features, the last
    # feature first: a new feature does not copy the features before it.
    Map.update(groups, group_key(feature), %{part => [items]}, fn group ->
      Map.update(group, part, [items], &[items | &1])
    end)
  end

  # The items of a part of a group, in the order of the features.
  defp group_items(group, part) do
    group |> Map.get(part, []) |> Enum.reverse() |> Enum.concat()
  end

  defp geometry_contribution(
         %{type: :point, geometry: points, extent: extent} = feature,
         _decimals
       ) do
    if name = label(feature) do
      priority = label_priority(feature)
      {:named_points, Enum.map(points, &{name, normalize_point(&1, extent), priority})}
    else
      {:points, Enum.map(points, &normalize_point(&1, extent))}
    end
  end

  defp geometry_contribution(%{type: :line, geometry: parts, extent: extent}, decimals) do
    {:paths, Enum.map(parts, &path_segment(&1, extent, false, decimals))}
  end

  defp geometry_contribution(%{type: :polygon, geometry: rings, extent: extent}, decimals) do
    {:paths, Enum.map(rings, &path_segment(&1, extent, true, decimals))}
  end

  defp normalize_point({x, y}, extent) do
    {normalize_coordinate(x, extent), normalize_coordinate(y, extent)}
  end

  # The path data of a line or a ring: its first point, then each point
  # from the point before it (relative commands), in steps of
  # 10^-decimals of the tile. A point that rounds to the point before it
  # goes. Each line and ring starts with an absolute "M", so the point
  # after a "z" does not matter.
  defp path_segment(points, extent, close?, decimals) do
    steps = Integer.pow(10, decimals)

    [{x, y} | rest] =
      Enum.map(points, fn {x, y} -> {round(x * steps / extent), round(y * steps / extent)} end)

    {moves, _last} =
      Enum.map_reduce(rest, {x, y}, fn
        point, point -> {[], point}
        {px, py}, {lx, ly} -> {["l", step_pair(px - lx, py - ly, decimals)], {px, py}}
      end)

    ["M", step_pair(x, y, decimals), moves, if(close?, do: "z", else: [])]
  end

  # Two numbers of a path, with no space where the second one cannot join
  # the first one: before a "-", and before a "." after a number with a
  # ".".
  defp step_pair(x, y, decimals) do
    first = steps_to_string(x, decimals)
    second = steps_to_string(y, decimals)
    [first, pair_separator(first, second), second]
  end

  defp pair_separator(_first, "-" <> _second), do: ""

  defp pair_separator(first, "." <> _second),
    do: if(:binary.match(first, ".") == :nomatch, do: " ", else: "")

  defp pair_separator(_first, _second), do: " "

  @doc false
  # A number of steps of 10^-decimals as the shortest decimal text: 0.25
  # is ".25", -0.5 is "-.5".
  def steps_to_string(steps, _decimals) when steps == 0, do: "0"

  def steps_to_string(steps, decimals) when steps < 0,
    do: "-" <> steps_to_string(-steps, decimals)

  def steps_to_string(steps, decimals) do
    scale = Integer.pow(10, decimals)
    whole = div(steps, scale)

    case rem(steps, scale) do
      0 ->
        Integer.to_string(whole)

      part ->
        digits = fraction_digits(part, decimals)
        if whole == 0, do: "." <> digits, else: Integer.to_string(whole) <> "." <> digits
    end
  end

  # The digits after the ".", with the zeros at the start and without the
  # zeros at the end: 50 steps of 10^-3 are "05".
  defp fraction_digits(part, count) when rem(part, 10) == 0,
    do: fraction_digits(div(part, 10), count - 1)

  defp fraction_digits(part, count), do: fraction_digits(part, count, <<>>)

  defp fraction_digits(_part, 0, digits), do: digits

  defp fraction_digits(part, count, digits),
    do: fraction_digits(div(part, 10), count - 1, <<?0 + rem(part, 10), digits::binary>>)

  defp render_group(
         {_role, geometry_type, _kind, _bridge?, _tunnel?, _layer, _admin_level} = key,
         group
       ) do
    points = group_items(group, :points)
    named_points = group_items(group, :named_points)
    paths = group_items(group, :paths)

    rendered_points =
      if points != [] do
        render_path(key, Enum.map(points, &point_path/1), :point)
      end

    rendered_named =
      if named_points != [] do
        render_texts(key, named_points)
      end

    rendered_paths =
      if paths != [] do
        render_path(key, paths, geometry_type)
      end

    [rendered_points, rendered_named, rendered_paths] |> Enum.reject(&is_nil/1)
  end

  # The classes of an element of a group.
  defp class_names({role, _type, kind, bridge?, tunnel?, layer, admin_level}, shape) do
    Enum.reject(
      [
        "live-map-shortbread-feature",
        "live-map-shortbread-role-#{css_token(role)}",
        "live-map-shortbread-shape-#{css_token(shape)}",
        "live-map-shortbread-layer-#{css_token(layer)}",
        "live-map-shortbread-kind-#{css_token(kind)}",
        admin_level_class(admin_level),
        if(bridge?, do: "live-map-shortbread-bridge"),
        if(tunnel?, do: "live-map-shortbread-tunnel")
      ],
      &is_nil/1
    )
  end

  defp label_priority_class(priority),
    do: "live-map-shortbread-label-priority-#{priority}"

  defp render_path(
         {_role, _type, _kind, bridge?, tunnel?, _layer, _level} = key,
         path_data,
         shape
       ) do
    [
      "<path class=\"",
      key |> class_names(shape) |> Enum.join(" "),
      "\" d=\"",
      path_data,
      "\"",
      if(shape == :polygon, do: " fill-rule=\"evenodd\"", else: []),
      # A standalone SVG tile is XML: an attribute needs a value.
      if(bridge?, do: " data-live-map-bridge=\"\"", else: ""),
      if(tunnel?, do: " data-live-map-tunnel=\"\"", else: ""),
      " />"
    ]
  end

  defp render_texts(key, named_points) do
    classes = key |> class_names(:text) |> Enum.join(" ")

    named_points
    |> deduplicate_named_points()
    |> Enum.map(fn {name, {x, y}, priority} ->
      [
        "<text class=\"",
        classes,
        " ",
        label_priority_class(priority),
        "\" x=\"",
        to_string(x),
        "\" y=\"",
        to_string(y),
        "\" data-live-map-label-priority=\"",
        Integer.to_string(priority),
        "\">",
        escape_text(name),
        "</text>"
      ]
    end)
  end

  # The labels without a label that has the name of a label before it, near
  # the same place. `places` has the places of each name, so a label is
  # compared only with the labels of its name.
  defp deduplicate_named_points(named_points) do
    {labels, _places} =
      Enum.flat_map_reduce(named_points, %{}, fn {name, {x, y}, _priority} = label, places ->
        same_name = Map.get(places, name, [])

        duplicate? =
          Enum.any?(same_name, fn {other_x, other_y} ->
            abs(x - other_x) <= 0.01 and abs(y - other_y) <= 0.01
          end)

        if duplicate?,
          do: {[], places},
          else: {[label], Map.put(places, name, [{x, y} | same_name])}
      end)

    labels
  end

  defp label_priority(feature) do
    properties = feature.properties
    kind = feature_kind(properties)
    admin_level = integer_property(Map.get(properties, "admin_level"))
    population = integer_property(Map.get(properties, "population")) || 0
    way_area = integer_property(Map.get(properties, "way_area")) || 0

    cond do
      feature.layer == "boundary_labels" and admin_level == 2 ->
        area_priority(way_area, 100_000_000_000, 25_000_000_000, 5_000_000_000)

      feature.layer == "boundary_labels" and admin_level == 4 ->
        area_priority(way_area, 100_000_000_000, 25_000_000_000, 5_000_000_000)

      kind == "capital" ->
        population_priority(population, 1_000_000, 500_000, 100_000)

      kind == "state_capital" ->
        population_priority(population, 500_000, 250_000, 100_000)

      population >= 1_000_000 ->
        1

      population >= 250_000 ->
        2

      population >= 50_000 ->
        3

      true ->
        4
    end
  end

  defp area_priority(area, priority_1, priority_2, priority_3) do
    cond do
      area >= priority_1 -> 1
      area >= priority_2 -> 2
      area >= priority_3 -> 3
      true -> 4
    end
  end

  defp population_priority(population, priority_1, priority_2, priority_3) do
    cond do
      population >= priority_1 -> 1
      population >= priority_2 -> 2
      population >= priority_3 -> 3
      true -> 4
    end
  end

  defp label_density(zoom) when zoom <= 5, do: "overview"
  defp label_density(6), do: "regional"
  defp label_density(_zoom), do: "standard"

  defp integer_property(value) when is_integer(value), do: value
  defp integer_property(value) when is_float(value), do: trunc(value)

  defp integer_property(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _other -> nil
    end
  end

  defp integer_property(_value), do: nil

  defp escape_text(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  # CSS rules embedded inside each tile SVG document so they apply within the
  # SVG <use> shadow DOM. Unlike the outer <style>, rules here resolve against
  # the tile's own document scope. CSS custom properties (--live-map-*) defined
  # on ancestor elements still inherit through, so user overrides still work.
  # Adapted from the Unlicense-licensed VersaTiles Colorful style for
  # Shortbread tiles. LiveMap keeps this as SVG CSS because it does not use a
  # MapLibre renderer and therefore cannot consume the source style directly.
  # https://github.com/versatiles-org/versatiles-style
  @tile_css_content """
  .live-map-shortbread-shape-line { fill: none; }
  .live-map-shortbread-shape-text {
    display: none;
    fill: var(--live-map-text-fill, #333344);
    font-family: var(--live-map-text-font-family, system-ui, sans-serif);
    font-size: var(--live-map-text-font-size, 0.04px);
    font-weight: var(--live-map-text-font-weight, 500);
    text-anchor: var(--live-map-text-anchor, middle);
    dominant-baseline: var(--live-map-text-dominant-baseline, central);
    paint-order: stroke;
    stroke: var(--live-map-text-stroke, #ffffff);
    stroke-width: var(--live-map-text-stroke-width, 0.008px);
    pointer-events: none;
  }
  .live-map-shortbread-feature { stroke-linecap: round; stroke-linejoin: round; }
  .live-map-shortbread-shape-polygon { stroke: none; }

  .live-map-shortbread-role-water.live-map-shortbread-shape-polygon { fill: var(--live-map-water-polygon-fill, var(--live-map-water-fill, #beddf3)); stroke: var(--live-map-water-polygon-stroke, var(--live-map-water-stroke, none)); }
  .live-map-shortbread-role-water.live-map-shortbread-shape-line { stroke: var(--live-map-water-line-stroke, var(--live-map-water-stroke, #beddf3)); stroke-width: var(--live-map-water-line-width, 0.0035); }
  .live-map-shortbread-role-water.live-map-shortbread-kind-river { stroke-width: var(--live-map-water-river-stroke-width, var(--live-map-water-line-width, 0.006)); }
  .live-map-shortbread-role-water.live-map-shortbread-kind-canal { stroke-width: var(--live-map-water-canal-stroke-width, var(--live-map-water-line-width, 0.0045)); }
  .live-map-shortbread-role-water.live-map-shortbread-kind-stream { stroke-width: var(--live-map-water-stream-stroke-width, var(--live-map-water-line-width, 0.003)); }

  .live-map-shortbread-role-land.live-map-shortbread-shape-polygon { fill: var(--live-map-land-fill, #f9f4ee); }
  .live-map-shortbread-role-land.live-map-shortbread-kind-forest { fill: var(--live-map-land-forest-fill, #66aa44); fill-opacity: var(--live-map-land-forest-fill-opacity, 0.1); }
  .live-map-shortbread-role-land.live-map-shortbread-kind-park { fill: var(--live-map-land-park-fill, var(--live-map-land-fill, #d9d9a5)); }
  .live-map-shortbread-role-land.live-map-shortbread-kind-grass { fill: var(--live-map-land-grass-fill, var(--live-map-land-fill, #d8e8c8)); }
  .live-map-shortbread-role-land.live-map-shortbread-kind-farmland { fill: var(--live-map-land-farmland-fill, var(--live-map-land-fill, #f0e7d1)); }
  .live-map-shortbread-role-land.live-map-shortbread-kind-sand { fill: var(--live-map-land-sand-fill, var(--live-map-land-fill, #fafaed)); }
  .live-map-shortbread-role-land.live-map-shortbread-kind-beach { fill: var(--live-map-land-beach-fill, var(--live-map-land-fill, #fafaed)); }

  .live-map-shortbread-role-site.live-map-shortbread-shape-polygon { fill: var(--live-map-site-polygon-fill, var(--live-map-site-fill, #f7deed)); fill-opacity: var(--live-map-site-polygon-opacity, 0.25); }
  .live-map-shortbread-role-site.live-map-shortbread-shape-point { fill: var(--live-map-site-point-fill, var(--live-map-site-fill, #66626a)); stroke: none; }

  .live-map-shortbread-role-building.live-map-shortbread-shape-polygon { fill: var(--live-map-building-fill, #f2eae2); stroke: var(--live-map-building-stroke, #dfdbd7); stroke-width: var(--live-map-building-stroke-width, 0.0015); }

  .live-map-shortbread-role-street.live-map-shortbread-shape-line { stroke: var(--live-map-street-stroke, #ffffff); stroke-width: var(--live-map-street-stroke-width, 0.0045); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-motorway { stroke: var(--live-map-street-motorway-stroke, var(--live-map-street-stroke, #ffcc88)); stroke-width: var(--live-map-street-motorway-stroke-width, 0.012); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-trunk { stroke: var(--live-map-street-trunk-stroke, var(--live-map-street-stroke, #ffeeaa)); stroke-width: var(--live-map-street-trunk-stroke-width, 0.011); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-primary { stroke: var(--live-map-street-primary-stroke, var(--live-map-street-stroke, #ffeeaa)); stroke-width: var(--live-map-street-primary-stroke-width, 0.009); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-secondary { stroke: var(--live-map-street-secondary-stroke, var(--live-map-street-stroke, #ffeeaa)); stroke-width: var(--live-map-street-secondary-stroke-width, 0.007); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-tertiary { stroke: var(--live-map-street-tertiary-stroke, var(--live-map-street-stroke, #ffffff)); stroke-width: var(--live-map-street-tertiary-stroke-width, 0.006); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-rail { stroke: var(--live-map-street-rail-stroke, var(--live-map-street-stroke, #b1bbc4)); stroke-width: var(--live-map-street-rail-stroke-width, 0.004); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-tram { stroke: var(--live-map-street-tram-stroke, var(--live-map-street-stroke, #b1bbc4)); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-subway { stroke: var(--live-map-street-subway-stroke, var(--live-map-street-stroke, #a6b8c7)); stroke-width: var(--live-map-street-subway-stroke-width, 0.003); }
  .live-map-shortbread-role-street.live-map-shortbread-shape-polygon { fill: var(--live-map-street-polygon-fill, var(--live-map-street-fill, #ffffff)); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-runway { fill: var(--live-map-street-runway-fill, var(--live-map-street-fill, #ffffff)); }
  .live-map-shortbread-role-street.live-map-shortbread-kind-taxiway { fill: var(--live-map-street-taxiway-fill, var(--live-map-street-fill, #ffffff)); }

  .live-map-shortbread-role-bridge.live-map-shortbread-shape-polygon { fill: var(--live-map-bridge-fill, #f9f4ee); stroke: var(--live-map-bridge-stroke, #cfcdca); stroke-width: var(--live-map-bridge-stroke-width, 0.0015); }

  .live-map-shortbread-role-boundary.live-map-shortbread-shape-line { stroke: var(--live-map-boundary-stroke, #a6a6c8); stroke-width: var(--live-map-boundary-stroke-width, 0.002); }
  .live-map-shortbread-role-boundary.live-map-shortbread-kind-disputed.live-map-shortbread-shape-line { stroke: var(--live-map-boundary-disputed-stroke, #bebccf); stroke-dasharray: var(--live-map-boundary-disputed-stroke-dasharray, 0.01 0.006); }

  .live-map-shortbread-layer-addresses.live-map-shortbread-shape-point,
  .live-map-shortbread-layer-pois.live-map-shortbread-shape-point,
  .live-map-shortbread-layer-public-transport.live-map-shortbread-shape-point { display: none; }

  .live-map-shortbread-role-pier.live-map-shortbread-shape-polygon { fill: var(--live-map-pier-polygon-fill, var(--live-map-pier-fill, #f9f4ee)); }
  .live-map-shortbread-role-pier.live-map-shortbread-shape-line { stroke: var(--live-map-pier-line-stroke, var(--live-map-pier-stroke, #f9f4ee)); stroke-width: var(--live-map-pier-line-width, 0.0035); }

  .live-map-shortbread-role-ferry.live-map-shortbread-shape-line { stroke: var(--live-map-ferry-stroke, #8fb9d5); stroke-width: var(--live-map-ferry-stroke-width, 0.0025); stroke-dasharray: var(--live-map-ferry-stroke-dasharray, 0.01 0.008); }

  .live-map-shortbread-role-aerialway.live-map-shortbread-shape-line { stroke: var(--live-map-aerialway-stroke, #66626a); stroke-width: var(--live-map-aerialway-stroke-width, 0.002); stroke-dasharray: var(--live-map-aerialway-stroke-dasharray, 0.006 0.004); }

  .live-map-shortbread-role-other.live-map-shortbread-shape-point { fill: var(--live-map-other-point-fill, var(--live-map-other-fill, #66626a)); stroke: none; }
  .live-map-shortbread-role-other.live-map-shortbread-shape-line { stroke: var(--live-map-other-line-stroke, var(--live-map-other-stroke, #b1bbc4)); stroke-width: var(--live-map-other-line-stroke-width, 0.0025); }
  .live-map-shortbread-role-other.live-map-shortbread-shape-polygon { fill: var(--live-map-other-polygon-fill, var(--live-map-other-fill, #eae6e1)); }

  .live-map-shortbread-tunnel { opacity: var(--live-map-tunnel-opacity, 0.7); }
  """

  @tile_css String.trim(@tile_css_content)

  defp tile_css, do: @tile_css

  # Shortbread intentionally includes label candidates and leaves collision and
  # zoom policy to the renderer. LiveMap cannot do browser-side collision
  # detection, so its default is deliberately conservative. User-supplied
  # Google style JSON is appended after these rules and can override them.
  defp default_label_css(zoom) do
    [
      label_rule(
        zoom >= 3,
        ".live-map-shortbread-layer-boundary-labels.live-map-shortbread-admin-level-2",
        "var(--live-map-country-label-font-size, 0.052px)",
        600
      ),
      label_rule(
        zoom >= 7,
        ".live-map-shortbread-layer-boundary-labels.live-map-shortbread-admin-level-4",
        "var(--live-map-state-label-font-size, 0.035px)",
        500
      ),
      label_rule(
        zoom >= 5,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-capital",
        "var(--live-map-capital-label-font-size, 0.047px)",
        600
      ),
      label_rule(
        zoom >= 6,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-state-capital",
        "var(--live-map-state-capital-label-font-size, 0.043px)",
        600
      ),
      label_rule(
        zoom >= 7,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-city",
        "var(--live-map-city-label-font-size, 0.043px)",
        600
      ),
      label_rule(
        zoom >= 9,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-town",
        "var(--live-map-town-label-font-size, 0.04px)",
        500
      ),
      label_rule(
        zoom >= 11,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-village",
        "var(--live-map-village-label-font-size, 0.038px)",
        500
      ),
      label_rule(
        zoom >= 13,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-hamlet",
        "var(--live-map-hamlet-label-font-size, 0.036px)",
        500
      ),
      label_rule(
        zoom >= 11,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-suburb",
        "var(--live-map-suburb-label-font-size, 0.038px)",
        500
      ),
      label_rule(
        zoom >= 13,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-quarter",
        "var(--live-map-quarter-label-font-size, 0.036px)",
        500
      ),
      label_rule(
        zoom >= 14,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-neighbourhood",
        "var(--live-map-neighbourhood-label-font-size, 0.034px)",
        500
      ),
      label_rule(
        zoom >= 11,
        ".live-map-shortbread-layer-place-labels.live-map-shortbread-kind-island, .live-map-shortbread-layer-place-labels.live-map-shortbread-kind-locality",
        "var(--live-map-locality-label-font-size, 0.036px)",
        500
      ),
      label_rule(
        zoom >= 12,
        ".live-map-shortbread-layer-street-labels-points",
        "var(--live-map-street-label-font-size, 0.034px)",
        500
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp label_rule(true, selector, font_size, font_weight) do
    "#{selector}.live-map-shortbread-shape-text { display: inline; font-size: #{font_size}; font-weight: #{font_weight}; }"
  end

  defp label_rule(false, _selector, _font_size, _font_weight), do: nil

  defp admin_level_class(nil), do: nil

  defp admin_level_class(admin_level) when is_integer(admin_level),
    do: "live-map-shortbread-admin-level-#{admin_level}"

  defp admin_level_class(admin_level) when is_binary(admin_level),
    do: "live-map-shortbread-admin-level-#{css_token(admin_level)}"

  defp admin_level_class(_admin_level), do: nil

  defp point_path({x, y}) do
    radius = 0.01

    [
      "M",
      format_number(x + radius),
      " ",
      format_number(y),
      "A",
      format_number(radius),
      " ",
      format_number(radius),
      " 0 1 0 ",
      format_number(x - radius),
      " ",
      format_number(y),
      "A",
      format_number(radius),
      " ",
      format_number(radius),
      " 0 1 0 ",
      format_number(x + radius),
      " ",
      format_number(y)
    ]
  end

  defp feature_role(layer_name, _properties)
       when layer_name in ["ocean", "water_polygons", "water_lines", "dam_lines", "dam_polygons"],
       do: "water"

  defp feature_role(layer_name, _properties) when layer_name == "land", do: "land"

  defp feature_role(layer_name, _properties)
       when layer_name in [
              "sites",
              "pois",
              "public_transport",
              "place_labels",
              "addresses",
              "water_polygons_labels",
              "water_lines_labels",
              "street_labels",
              "street_labels_points",
              "streets_polygons_labels"
            ],
       do: "site"

  defp feature_role(layer_name, _properties) when layer_name == "buildings", do: "building"

  defp feature_role(layer_name, _properties) when layer_name in ["streets", "street_polygons"],
    do: "street"

  defp feature_role(layer_name, _properties) when layer_name == "bridges", do: "bridge"

  defp feature_role(layer_name, _properties) when layer_name in ["boundaries", "boundary_labels"],
    do: "boundary"

  defp feature_role(layer_name, _properties) when layer_name in ["pier_lines", "pier_polygons"],
    do: "pier"

  defp feature_role(layer_name, _properties) when layer_name == "ferries", do: "ferry"
  defp feature_role(layer_name, _properties) when layer_name == "aerialways", do: "aerialway"
  defp feature_role(_layer_name, _properties), do: "other"

  defp feature_kind(properties) do
    properties
    |> Enum.find_value("default", fn {key, value} ->
      if key in [
           "kind",
           "amenity",
           "leisure",
           "tourism",
           "shop",
           "highway",
           "historic",
           "place",
           "man_made",
           "office"
         ] and is_binary(value) do
        value
      else
        nil
      end
    end)
  end

  defp normalize_coordinate(value, extent) do
    value / extent
  end

  defp format_number(number) when is_integer(number), do: Integer.to_string(number)

  defp format_number(number) when is_float(number) do
    if trunc(number) == number do
      Integer.to_string(trunc(number))
    else
      :erlang.float_to_binary(number, [{:decimals, 4}, :compact])
    end
  end

  defp ring_area(points) do
    points
    |> Enum.zip(Enum.drop(points, 1) ++ [hd(points)])
    |> Enum.reduce(0, fn {{x1, y1}, {x2, y2}}, area -> area + (x1 * y2 - x2 * y1) end)
  end

  defp truthy?(true), do: true
  defp truthy?(1), do: true
  defp truthy?("true"), do: true
  defp truthy?(_value), do: false

  defp css_token(value) when is_atom(value), do: css_token(Atom.to_string(value))

  defp css_token(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, "-")
    |> String.trim("-")
    |> case do
      "" -> "default"
      token -> token
    end
  end

  defp short_hash(binary) do
    :crypto.hash(:sha256, binary)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end
end
