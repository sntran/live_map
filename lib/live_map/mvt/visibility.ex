defmodule LiveMap.MVT.Visibility do
  @moduledoc false
  # Tells if the CSS of a tile can draw an element, for the sources with
  # `drop_hidden`. The answer comes from the text of the CSS, so a new rule
  # in the CSS of LiveMap or in the styles of an app needs no change here.
  #
  # It knows the parts of a selector that LiveMap uses: the classes, `:not`,
  # `:is`, the descendants, and the attributes of the SVG of the tile. Each
  # other part can match each element. It does not know which rule wins, but
  # it knows `!important`. Thus an element that the browser hides can stay,
  # but an element that the browser draws does not go.

  @tile_class "live-map-tile-svg"
  # `@media` and an escape change how to read the rest of the CSS.
  @unknown_css ["@", "\\"]

  @opaque t :: %{rules: list() | :unknown, tile: map(), lines?: boolean()}

  @doc """
  The rules of the CSS that hide or draw an element. `classes` and
  `attributes` are those of the SVG of the tile.
  """
  @spec new(String.t(), [String.t()], %{String.t() => String.t()}) :: t()
  def new(css, classes, attributes) do
    tile = %{classes: classes, attributes: attributes}
    visibility = %{rules: rules(css), tile: tile, lines?: false}
    # The lines take the stroke of the SVG of the tile, but not its fill: the
    # CSS of LiveMap gives them `fill: none`.
    lines? = visibility.rules != :unknown and paint?(visibility, tile, ["stroke"])
    %{visibility | lines?: lines?}
  end

  @doc "True when the CSS can draw an element of the shape with the classes."
  @spec drawn?(t(), :point | :line | :polygon | :text, [String.t()]) :: boolean()
  def drawn?(%{rules: :unknown}, _shape, _classes), do: true

  def drawn?(visibility, shape, classes) do
    element = %{classes: classes, attributes: %{}}

    displayed?(visibility, element) and
      (shape != :line or visibility.lines? or paint?(visibility, element, ["fill", "stroke"]))
  end

  # An element goes only when a rule hides it for certain, and no rule that
  # can match shows it. A rule with `!important` wins over the others.
  defp displayed?(visibility, element) do
    hides = visibility |> values(element, ["display"], false) |> Enum.filter(&none?/1)
    shows = visibility |> values(element, ["display"], true) |> Enum.reject(&none?/1)

    cond do
      Enum.any?(hides, &important?/1) -> Enum.any?(shows, &important?/1)
      hides != [] -> shows != []
      true -> true
    end
  end

  # An SVG line has no fill and no stroke in the CSS of LiveMap until a rule
  # gives it one.
  defp paint?(visibility, element, properties) do
    visibility |> values(element, properties, true) |> Enum.any?(&(not none?(&1)))
  end

  defp important?(value), do: String.contains?(value, "!important")

  defp none?(value), do: value |> String.replace("!important", "") |> String.trim() == "none"

  defp values(%{rules: rules, tile: tile}, element, properties, unknown) do
    for {selectors, declarations} <- rules,
        {property, value} <- declarations,
        property in properties,
        # A browser ignores all of a rule with a selector that is not valid.
        unknown or not unknown?(selectors),
        matches?(selectors, element, tile, unknown),
        do: value
  end

  ## The rules

  defp rules(css) do
    css = String.replace(css, ~r{/\*.*?\*/}s, " ")
    rule = ~r/([^{}]+)\{([^{}]*)\}/

    if String.contains?(css, @unknown_css) or String.trim(String.replace(css, rule, "")) != "" do
      :unknown
    else
      for [selectors, declarations] <- Regex.scan(rule, css, capture: :all_but_first),
          declarations = declarations(declarations),
          declarations != [],
          do: {selectors(selectors), declarations}
    end
  end

  defp declarations(text) do
    for declaration <- String.split(text, ";"),
        [property, value] <- [String.split(declaration, ":", parts: 2)],
        property = property |> String.trim() |> String.downcase(),
        property in ["display", "fill", "stroke"],
        do: {property, value |> String.downcase() |> String.replace(~r/!\s+/, "!")}
  end

  ## The selectors
  #
  # A selector is a list of compounds, the last one first: `.a .b.c` is
  # `[[{:class, "c"}, {:class, "b"}], [{:class, "a"}]]`.

  defp selectors(text) do
    case text |> String.trim() |> selectors([[]], []) do
      {selectors, :end} -> selectors
      {_selectors, _rest} -> [[[:unknown]]]
    end
  end

  # The selectors, and the text after the `)` that closes them.
  defp selectors("", selector, done), do: {[trim(selector) | done], :end}
  defp selectors(")" <> rest, selector, done), do: {[trim(selector) | done], rest}
  defp selectors("," <> rest, selector, done), do: selectors(rest, [[]], [trim(selector) | done])
  defp selectors("*" <> rest, selector, done), do: selectors(rest, selector, done)

  defp selectors(<<space, rest::binary>>, selector, done) when space in ~c" \n\t\r\f",
    do: selectors(rest, trim(selector, [[]]), done)

  # With `>`, `+` and `~`, the element before can be any element.
  defp selectors(<<sign, rest::binary>>, selector, done) when sign in ~c">+~",
    do: selectors(rest, [[], [:unknown] | trim(selector)], done)

  defp selectors(":not(" <> rest, selector, done), do: nested(:not, rest, selector, done)
  defp selectors(":is(" <> rest, selector, done), do: nested(:is, rest, selector, done)

  defp selectors(text, [compound | before], done) do
    {part, rest} = part(text)
    selectors(rest, [[part | compound] | before], done)
  end

  defp nested(name, text, [compound | before], done) do
    case selectors(text, [[]], []) do
      {_inner, :end} -> {[[[:unknown]]], :end}
      {inner, rest} -> selectors(rest, [[{name, inner} | compound] | before], done)
    end
  end

  defp unknown?(selectors) do
    selectors
    |> Enum.concat()
    |> Enum.concat()
    |> Enum.any?(fn
      {name, inner} when name in [:is, :not] -> unknown?(inner)
      part -> part == :unknown
    end)
  end

  # The selector without an empty compound at its end.
  defp trim(selector, next \\ [])
  defp trim([[] | [_ | _] = before], next), do: next ++ before
  defp trim([[]], _next), do: [[]]
  defp trim(selector, next), do: next ++ selector

  defp part(text) do
    cond do
      match = Regex.run(~r/^\.([\w-]+)/, text) ->
        [all, class] = match
        {{:class, class}, rest(text, all)}

      match = Regex.run(~r/^\[([\w-]+)="([^"]*)"\]/, text) ->
        [all, name, value] = match
        {{:attribute, name, value}, rest(text, all)}

      match = Regex.run(~r/^(?:\[[^\]]*\]|::?[\w-]+(?:\([^()]*\))?|#?[\w-]+|.)/su, text) ->
        {:unknown, rest(text, hd(match))}
    end
  end

  defp rest(text, start),
    do: binary_part(text, byte_size(start), byte_size(text) - byte_size(start))

  ## The matches
  #
  # `unknown` is the answer of a part that is not known: true for "can this
  # match?", and false for "does this match for certain?". A `:not` asks the
  # other question of its selectors.

  defp matches?(selectors, element, tile, unknown) do
    Enum.any?(selectors, fn [compound | ancestors] ->
      compound?(compound, element, tile, unknown) and
        Enum.all?(ancestors, &ancestor?(&1, tile, unknown))
    end)
  end

  # Of the elements around an element, only the SVG of the tile is known.
  defp ancestor?(compound, tile, unknown) do
    if {:class, @tile_class} in compound,
      do: compound?(compound, tile, tile, unknown),
      else: unknown
  end

  defp compound?(compound, element, tile, unknown),
    do: Enum.all?(compound, &part?(&1, element, tile, unknown))

  defp part?({:class, class}, element, _tile, _unknown), do: class in element.classes

  defp part?({:is, selectors}, element, tile, unknown),
    do: matches?(selectors, element, tile, unknown)

  defp part?({:not, selectors}, element, tile, unknown),
    do: not matches?(selectors, element, tile, not unknown)

  defp part?({:attribute, name, value}, element, _tile, unknown) do
    case element.attributes do
      %{^name => known} -> known == value
      _attributes -> unknown
    end
  end

  defp part?(:unknown, _element, _tile, unknown), do: unknown
end
