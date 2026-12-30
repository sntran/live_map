defmodule LiveMap.MVT.VisibilityTest do
  use ExUnit.Case, async: true

  alias LiveMap.MVT.Visibility

  @tile_classes ["live-map-tile-svg", "live-map-zoom-4"]
  @tile_attributes %{"data-live-map-label-density" => "overview"}

  defp drawn?(css, shape \\ :text, classes) do
    css |> Visibility.new(@tile_classes, @tile_attributes) |> Visibility.drawn?(shape, classes)
  end

  test "an element with no rule is drawn, but a line needs a fill or a stroke" do
    for shape <- [:text, :point, :polygon], do: assert(drawn?("", shape, ["a"]))
    refute drawn?("", :line, ["a"])

    refute drawn?(".a { stroke: none; stroke-width: 2; }", :line, ["a"])
    assert drawn?(".a { stroke: var(--a, none) }", :line, ["a"])
    assert drawn?(".a.b { fill: red; }", :line, ["a", "b"])
    refute drawn?(".a.b { fill: red; }", :line, ["a"])
  end

  test "the lines take the stroke of the SVG of the tile, but not its fill" do
    assert drawn?(".live-map-tile-svg { stroke: red; }", :line, ["a"])
    refute drawn?(".live-map-tile-svg { fill: red; }", :line, ["a"])
  end

  test "a rule that hides an element, and a rule that shows it" do
    refute drawn?(".a { display: none; }", ["a"])
    assert drawn?(".a { display: none; }", ["b"])
    assert drawn?(".a { display: none; } .b { display: inline; }", ["a", "b"])
    # It does not know which rule wins, so the element stays.
    assert drawn?(".b { display: inline; } .a.b { display: none; }", ["a", "b"])
  end

  test "a rule with !important wins" do
    refute drawn?(".a { display: none ! important } .a.b { display: inline }", ["a", "b"])
    assert drawn?(".a { display: none } .a { display: block !important; }", ["a"])
    assert drawn?(".a{display:none!important}.b{display:block!important}", ["a", "b"])
  end

  test "lists, :not, :is, descendants, and the attributes of the tile" do
    show = fn selector -> ".t { display: none; } #{selector} { display: inline; }" end

    assert drawn?(show.(".x, .a"), ["t", "a"])
    refute drawn?(show.(".x, .y"), ["t", "a"])
    assert drawn?(show.(".t:not(.a):not(.b)"), ["t"])
    refute drawn?(show.(".t:not(.a, .b)"), ["t", "b"])
    assert drawn?(show.(".t:is(.x, .a.b)"), ["t", "a", "b"])
    refute drawn?(show.(".t:is(.x, .a.b)"), ["t", "a"])
    assert drawn?(show.(".live-map-tile-svg:is(.live-map-zoom-4)  .a"), ["t", "a"])
    refute drawn?(show.(".live-map-tile-svg:is(\n .live-map-zoom-5\n) .a"), ["t", "a"])

    density = &~s(.live-map-tile-svg[data-live-map-label-density="#{&1}"] .t)
    assert drawn?(show.(density.("overview")), ["t"])
    refute drawn?(show.(density.("regional")), ["t"])
  end

  test "a part that is not known can show an element, but cannot hide it" do
    for selector <- [
          "text.a",
          "#map .a",
          ".dark .a",
          ".x > .a",
          ".x + .a",
          ".x~.a",
          "* .a",
          ".a:hover",
          ".a:nth-child(2n + 1)",
          ".a[data-x]",
          ~s(.a[data-x="1"]),
          ".a:not(:hover)",
          ".a)",
          ".a:is(.a",
          ".a, .b:hover"
        ] do
      assert drawn?(".t { display: none; } #{selector} { display: inline; }", ["t", "a"]),
             selector

      unless selector == "* .a",
        do: assert(drawn?("#{selector} { display: none; }", ["t", "a"]), selector)
    end

    # A class of the selector that the element does not have is sufficient.
    refute drawn?(".t { display: none; } .dark text.b { display: inline; }", ["t", "a"])
  end

  test "all the elements stay when the CSS has a part that it cannot read" do
    hide = ".a { display: none; }"

    assert drawn?(hide <> " @media print { .b { display: none; } }", ["a"])
    assert drawn?(hide <> " .b\\:c { display: none; }", ["a"])
    assert drawn?(hide <> " .b { display: inline;", ["a"])
    refute drawn?(hide <> " /* @media { */", ["a"])
  end
end
