# Tests for how the letters of a line of text are placed. Run them with
# `julia --project=. shaping_test.jl`. The fonts they use come with macOS.
@use Test: @test, @testset
@use "./skia" SkiaFont measure_width text text_bounds text_offsets make_textblob drawing
@use "./harfbuzz" => HarfBuzz
@use "./fallback" => Fallback
@use "./shaping" with_line glyph_runs caret_offsets asked_offsets glyph_starts
@use "github.com/jkroso/Font.jl/units" px
@use Skia

const helvetica = SkiaFont("Helvetica", 40px)
const menlo = SkiaFont("Menlo", 40px)

"""
Which pixels of a white picture `s` darkens or colours, as a matrix of true and
false. `scale` is how many pixels there are to a px each way, and a Retina screen has 2.
"""
ink(font, s; size=(400, 80), scale=1.0) = begin
  picture = drawing(size; scale=(scale, scale)) do canvas, _
    Skia.sk_canvas_clear(canvas, 0xffffffff)
    paint = Skia.sk_paint_new()
    Skia.sk_paint_set_antialias(paint, true)
    text(canvas, (20, 55), font, paint, s)
    Skia.sk_paint_delete(paint)
  end
  [c != picture[1, 1] for c in picture]
end
columns(shape) = (cols = findall(>(0), vec(sum(shape, dims=1))); (first(cols), last(cols)))
rows(shape) = columns(permutedims(shape))

"How wide Skia alone says that `s` is"
skia_width(font, s) = Skia.sk_font_measure_text(font.raw, pointer(s), UInt64(ncodeunits(s)), Skia.SK_TEXT_ENCODING_UTF8, C_NULL, C_NULL)

@testset "text that needs no moving is as wide as Skia says" begin
  for family in ("Helvetica", "Avenir Next", ".AppleSystemUIFont", "Menlo"), size in (11, 14, 28)
    font = SkiaFont(family, size * px)
    @test measure_width(font, "nnn mmm") ≈ skia_width(font, "nnn mmm") atol=0.05
  end
  @test measure_width(helvetica, "") == 0
  @test measure_width(helvetica, "ab ") > measure_width(helvetica, "ab")   # the space at the end counts
end

@testset "a tab and a new line are as wide as a space" begin
  @test measure_width(helvetica, "a\tb") == measure_width(helvetica, "a\nb") == measure_width(helvetica, "a b")
end

@testset "text that isn't valid still has a width" begin
  bad = String(UInt8[0x61, 0xff, 0x62])
  @test measure_width(helvetica, bad) > measure_width(helvetica, "ab")
  @test length(text_offsets(helvetica, bad)) == 4
end

@testset "code has no ligatures, and letters all of one width" begin
  @test menlo.mono && !helvetica.mono
  @test measure_width(menlo, "->") ≈ 2measure_width(menlo, "a")
  @test text_offsets(menlo, "a->b") ≈ (0:4) .* measure_width(menlo, "a")
end

if Sys.isapple()
  @testset "A and V go closer together" begin
    @test measure_width(helvetica, "AV") < measure_width(helvetica, "A") + measure_width(helvetica, "V") - 1
    @test text_offsets(helvetica, "AV")[end] == measure_width(helvetica, "AV")
  end

  @testset "a letter that the font hasn't got is drawn in one that has it" begin
    # Skia alone draws the same empty box for both of these
    @test ink(helvetica, "日") != ink(helvetica, "本")
    @test ink(helvetica, "😀") != ink(helvetica, "🎉")
    faces(s) = with_line(line -> length(glyph_runs(line)), helvetica.style, s)
    @test faces("Hi") == 1 && faces("Hi 日本") == 2
    # Its own letters need no font to stand in, and each one that does is made once
    for family in ("Arial", "Helvetica", "Avenir Next", ".AppleSystemUIFont", "Georgia", "Menlo")
      font = SkiaFont(family, 16px)
      Skia.sk_textblob_unref(make_textblob(font, "Hamburgefons é ü"))
      @test isempty(font.standins)
    end
    count(s) = (Skia.sk_textblob_unref(make_textblob(helvetica, s)); length(helvetica.standins))
    @test count("Hi 日本 1") == count("Hi 日本 2") == count("Ho 本日 3")
  end

  @testset "an emoji of many characters is one picture" begin
    family = "👨‍👩‍👧"
    @test measure_width(helvetica, family) ≈ measure_width(helvetica, "😀") atol=1
    @test measure_width(helvetica, "🇦🇺") ≈ measure_width(helvetica, "😀") atol=1
    @test text_offsets(helvetica, "a" * family * "b")[7] ≈ measure_width(helvetica, "a" * family) atol=0.1
  end

  @testset "Arabic goes from right to left, with its letters joined" begin
    gaps = text_offsets(helvetica, "سلام")
    @test issorted(gaps, rev=true) && gaps[end] == 0 && gaps[1] ≈ measure_width(helvetica, "سلام")
    @test measure_width(helvetica, "سلام") < sum(c -> measure_width(helvetica, string(c)), "سلام")
  end
end

Sys.isapple() && @testset "the caret goes where Core Text says" begin
  offsets(font, s) = with_line(line -> (caret_offsets(line, s), asked_offsets(line, s), glyph_starts(line, s) !== nothing), font.style, s)
  # The places that it reads off the glyphs are the ones that Core Text gives one at a time
  for s in ("AVATAR To. Yes", "Hi 日本 x", "é ü", "office", "a\tb", "한국어", "  spaces  ")
    quick, asked, read = offsets(helvetica, s)
    @test read
    @test quick ≈ asked atol=0.05
  end
  # An emoji of many characters, a letter with an accent after it, and Arabic are asked about
  for s in ("a👨‍👩‍👧b", "🇦🇺", "e\u0301a", "سلام abc")
    quick, asked, read = offsets(helvetica, s)
    @test !read && quick == asked
  end
  # The caret doesn't go inside an emoji of many characters
  @test text_offsets(helvetica, "👍🏽👨‍👩‍👧") ≈ [0; fill(measure_width(helvetica, "👍🏽"), 2); fill(measure_width(helvetica, "👍🏽👨‍👩‍👧"), 5)]
  # Core Text reads the line from its start for each place, which took 0.2 s for a line this long
  long = "word "^2000
  text_offsets(helvetica, long)
  @test minimum(@elapsed(text_offsets(helvetica, long)) for _ in 1:5) < 0.02
end

# HarfBuzz places the letters off a Mac. A project without the package HarfBuzz_jll gets them side by side.
const has_harfbuzz = !Sys.isapple() && HarfBuzz.open!()
Sys.isapple() || has_harfbuzz || @info "No HarfBuzz here, so its tests didn't run"
"The name of a font that has the letter `c`"
font_with(c) = SkiaFont(Sys.iswindows() ? "Segoe UI" : "DejaVu Sans", 40px)

has_harfbuzz && @testset "HarfBuzz moves letters together, and joins the ones that join" begin
  font = font_with('ا')
  alone(s) = sum(measure_width(font, string(c)) for c in s)
  @test measure_width(font, "AV") < alone("AV") - 1
  @test measure_width(font, "nnn mmm") ≈ skia_width(font, "nnn mmm") atol=0.05
  @test text_offsets(font, "AVA")[end] == measure_width(font, "AVA")
  @test issorted(text_offsets(font, "AVATAR Te fi ffl"))
  # No ligature, so a caret goes between f and i
  @test length(unique(text_offsets(font, "fi"))) == 3
  # Arabic letters join, so the word is narrower than they are alone, and the caret goes from right to left
  word = "سلام"
  @test measure_width(font, word) < alone(word) - 5
  offsets = text_offsets(font, word)
  @test offsets[1] == measure_width(font, word) && abs(offsets[end]) < 0.01 && issorted(offsets, rev=true) && allunique(offsets)
  # Between two ways of going, the line's own way decides where the caret is
  mixed = "ab سلام cd"
  offsets = text_offsets(font, mixed)
  @test offsets[1] == 0 && offsets[end] == measure_width(font, mixed)
  @test offsets[4] ≈ measure_width(font, "ab ") atol=0.5
  @test issorted(offsets[1:4]) && issorted(offsets[5:7], rev=true) && issorted(offsets[8:end]) && offsets[8] > offsets[5]
  # Hebrew and a number in it: the number goes from left to right
  offsets = text_offsets(font, "שלום 123")
  @test offsets[1] == measure_width(font, "שלום 123") && offsets[7] < offsets[8] < offsets[6] < offsets[5] && offsets[9] == 0
  # An accent that's a character of its own goes over its letter
  @test measure_width(font, "e\u0301") ≈ measure_width(font, "é") atol=0.05
  @test text_offsets(font, "e\u0301x")[2] == text_offsets(font, "e\u0301x")[3]
  bounds = text_bounds(font, "e\u0301")
  @test bounds.top < text_bounds(font, "e").top - 3
end

has_harfbuzz && @testset "an emoji of many characters is one picture" begin
  one = measure_width(helvetica, "👩")
  for s in ("👩‍🚀", "👨‍👩‍👧", "👍🏽", "❤\ufe0f", (Sys.iswindows() ? () : ("🇦🇺", "1\ufe0f\u20e3"))...)    # Windows has no pictures of flags
    @test measure_width(helvetica, s) ≈ one atol=6     # each of two pictures alone would be 50 px wide
    offsets = text_offsets(helvetica, s)
    @test length(offsets) == length(s) + 1 && offsets[1] == 0 && all(==(offsets[end]), offsets[2:end])
  end
  @test measure_width(helvetica, "a👩‍🚀b") ≈ measure_width(helvetica, "ab") + one atol=1
end

has_harfbuzz && @testset "a long line is laid out soon, and fonts come and go" begin
  font = font_with('a')
  long = "It was a bright cold day in April, and the clocks were striking thirteen. " ^ 20
  text_offsets(font, long)
  @test minimum(@elapsed(text_offsets(font, long)) for _ in 1:5) < 0.01
  for round in 1:5
    for size in 10:60; measure_width(SkiaFont("sans-serif", (size + round / 10) * px), "AVATAR سلام 😀") end
    GC.gc()
  end
  @test measure_width(font, "AVATAR") > 0
  # Other threads measure too
  words = ["word AV $i é 日本 سلام" for i in 1:200]
  widths = fetch.([Threads.@spawn(measure_width(font, w)) for w in words])
  @test widths == [measure_width(font, w) for w in words]
end

# Linux can have fonts of an old kind, Type 1, that HarfBuzz can't read. Their text was blank.
has_harfbuzz && Sys.islinux() && @testset "every font that's installed draws its letters" begin
  for i in 0:Int(Skia.sk_fontmgr_count_families(Skia.sk_fontmgr_ref_default()))-1
    said = Skia.sk_string_new_empty()
    Skia.sk_fontmgr_get_family_name(Skia.sk_fontmgr_ref_default(), Int32(i), said)
    name = unsafe_string(Skia.sk_string_get_c_str(said))
    Skia.sk_string_delete(said)
    font = SkiaFont(name, 30px)
    Fallback.glyph(font.raw, 'A') == 0 && continue
    @test any(ink(font, "AVA")) 
    @test measure_width(font, "AVA") > 10
  end
end

Sys.isapple() || @testset "a letter that the font hasn't got is drawn in one that has it" begin
  @test ink(helvetica, "😀") != ink(helvetica, "🎉")
  @test ink(helvetica, "⌘") != ink(helvetica, "\U10ffff")
  @test measure_width(helvetica, "a😀b") ≈ measure_width(helvetica, "a") + measure_width(helvetica, "😀") + measure_width(helvetica, "b") atol=0.05
  @test text_offsets(helvetica, "a😀b")[end] == measure_width(helvetica, "a😀b")
  @test measure_width(helvetica, "❤\ufe0f") > 0 && length(text_offsets(helvetica, "❤\ufe0f")) == 3
  before = length(helvetica.standins)
  foreach(_ -> measure_width(helvetica, "z😀"), 1:3)
  @test length(helvetica.standins) == before      # one font stands in for all the letters it has
end

@testset "the ink is where text_bounds says" begin
  for s in ("AVATAR", "Hi ⌘", "x 😀", "Hi 日本", "سلام")
    Sys.isapple() || !(s in ("Hi 日本", "سلام")) || continue   # a Linux computer can have no font for these
    left, right = columns(ink(helvetica, s))
    b = text_bounds(helvetica, s)
    @test 20 + b.left <= left <= right <= 20 + b.right + 1
    @test right - left > 0.8(b.right - b.left)
  end
  @test values(text_bounds(helvetica, " ")) == (0, 0, 0, 0) == values(text_bounds(helvetica, ""))
end

# macOS makes an emoji bigger than the letters beside it at small sizes. Skia
# asked for one of twice the size on a Retina screen, and got it with nothing added.
@testset "an emoji is as big on a Retina screen as on another" begin
  for size in (Sys.isapple() ? (12, 16, 20, 32) : ()), s in ("😀", "🇦🇺", "日😀")
    font = SkiaFont("Helvetica", size * px)
    small, big = ink(font, s), ink(font, s, scale=2.0)
    for edges in (columns, rows)
      (a, z), (a2, z2) = edges(small), edges(big)
      @test abs((a - 1) - (a2 - 1) / 2) <= 1.5 && abs(z - z2 / 2) <= 1.5   # a picture has faint pixels at its edges
    end
  end
end
