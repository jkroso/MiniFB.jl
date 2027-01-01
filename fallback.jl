# The letters that a font hasn't got, on Windows and on Linux.
#
#     p = pieces(font, find, s)    # nothing when Skia alone draws `s` well
#     p.runs                       # the glyphs side by side in one font, and where each goes
#     p.ends                       # how far from the left the caret is after each character
#
# On a Mac, Core Text finds another font for a letter like 日 or 😀: see
# shaping.jl. Skia alone draws a box for it. Here each letter that's missing
# goes to a font that has it. HarfBuzz then places the letters of each font, as
# Core Text does: see harfbuzz.jl. Without HarfBuzz they aren't joined or moved
# together.
@use Skia
@use "./harfbuzz" shape Shape scripts levels NO_LIGATURES NO_ARROWS
import Base.Unicode: graphemes, normalize

const Raw = Ptr{Skia.sk_font_t}

"A font as Skia draws it, as HarfBuzz reads it, or C_NULL without HarfBuzz, and whether its letters are pictures"
struct Face
  raw::Raw
  shaper::Ptr{Cvoid}
  pictures::Bool
end

"Glyphs in one font, and where each one starts: from the left of the line, and up from where its letters stand"
struct Piece
  raw::Raw
  glyphs::Vector{UInt16}
  places::Vector{NTuple{2,Float64}}
end

"A line of text. `start` is where the caret goes before its first letter, which isn't 0 when that's Arabic."
struct Pieces
  runs::Vector{Piece}
  start::Float32
  ends::Vector{Float32}
  width::Float32
end

line_width(p::Pieces) = p.width

# Marks with no look of their own: the ones that join two characters, or that choose between a letter and its picture
joins(c::Char) = c in ('\u200b', '\u200c', '\u200d', '\u2060', '\ufeff') || '\ufe00' <= c <= '\ufe0f' || '\U1f3fb' <= c <= '\U1f3ff' || '\Ue0000' <= c <= '\Ue007f'
"True for a character that's a picture unless something says otherwise"
picture(c::Char) = '\U1f000' <= c <= '\U1faff' || c in ('⌚', '⌛', '⏩', '⏰', '⏳', '⚡', '⛔', '✅', '✨', '❌', '❓', '❗', '➕', '➖', '⭐', '⭕')

"The number of the glyph of `c` in the font `raw`, or 0 when it has none"
glyph(raw::Raw, c::Char) = isvalid(c) ? UInt16(Skia.sk_font_unichar_to_glyph(raw, reinterpret(Int32, UInt32(c)))) : 0x0000

widths(raw::Raw, glyphs::Vector{UInt16}) = begin
  out = Vector{Float32}(undef, length(glyphs))
  isempty(glyphs) || Skia.sk_font_glyph_widths(raw, glyphs, Cint(length(glyphs)), out)
  out
end

"""
Lay out `s` in the font `font` and in the fonts that `find(c, picture)` gives
for the characters that it hasn't got. It's nothing when Skia alone draws `s` as
well. That's so for plain text in a font whose letters are all of one width,
as `mono` says.
"""
pieces(font::Face, find, s::AbstractString, mono::Bool) = begin
  isempty(s) || (mono && isascii(s)) ? nothing : font.shaper == C_NULL ? side_by_side(font.raw, find, s) : placed(font, find, s, mono)
end

"Every letter of `s` has the next one at its side, where there's no HarfBuzz"
side_by_side(raw::Raw, find, s::AbstractString) = begin
  isascii(s) && return nothing
  letters = [isvalid(c) ? c : '\ufffd' for c in s]
  all(c -> !joins(c) && glyph(raw, c) != 0, letters) && return nothing
  fonts, glyphs = fill(raw, length(letters)), zeros(UInt16, length(letters))
  for (i, c) in enumerate(letters)
    joins(c) && continue
    asked = i < length(letters) && letters[i+1] == '\ufe0f'
    glyphs[i] = asked || picture(c) ? 0x0000 : glyph(raw, c)
    glyphs[i] == 0 || continue
    fonts[i] = find(c, asked || picture(c)).raw
    glyphs[i] = glyph(fonts[i], c)
    glyphs[i] == 0 && (fonts[i] = raw; glyphs[i] = glyph(raw, c))
  end
  runs, ends, x, i = Piece[], Float32[], 0f0, 1
  while i <= length(letters)
    joins(letters[i]) && (push!(ends, x); i += 1; continue)
    j = i
    while j < length(letters) && !joins(letters[j+1]) && fonts[j+1] == fonts[i]; j += 1 end
    places = NTuple{2,Float64}[]
    for w in widths(fonts[i], glyphs[i:j])
      push!(places, (x, 0.0))
      push!(ends, x += w)
    end
    push!(runs, Piece(fonts[i], glyphs[i:j], places))
    i = j + 1
  end
  Pieces(runs, 0f0, ends, x)
end

"""
The font for each letter of `s`. All of an emoji of many characters goes to
one font, and so does a letter with its accent.
"""
faces_of(font::Face, find, letters::Vector{Char}, s::AbstractString) = begin
  out = fill(font, length(letters))
  all(c -> c < '\u2000' && !joins(c) && glyph(font.raw, c) != 0, letters) && return out
  i = 1
  for g in graphemes(s)
    whole = i:i+length(g)-1
    i = last(whole) + 1
    seen = filter(!joins, letters[whole])
    isempty(seen) && (out[whole] .= Ref(first(whole) == 1 ? font : out[first(whole)-1]); continue)
    drawn = '\ufe0f' in letters[whole] || (picture(seen[1]) && !('\ufe0e' in letters[whole]))
    has(f, c) = glyph(f.raw, c) != 0
    if !drawn
      all(c -> has(font, c), seen) && continue
      # é can be one letter in the font when it's two in the text, and HarfBuzz looks for that
      length(seen) > 1 && all(c -> has(font, c), normalize(String(seen), :NFC)) && continue
    end
    c = drawn ? seen[1] : seen[something(findfirst(c -> !has(font, c), seen), 1)]
    found = find(c, drawn)
    found.shaper == C_NULL || !has(found, seen[1]) || (out[whole] .= Ref(found))
  end
  out
end

"Lay out `s` with HarfBuzz"
placed(font::Face, find, s::AbstractString, mono::Bool) = begin
  letters = [isvalid(c) ? c : '\ufffd' for c in s]
  n = length(letters)
  text = UInt32[UInt32(c) for c in letters]
  fonts = all(isvalid, s) ? faces_of(font, find, letters, s) : faces_of(font, find, letters, String(letters))
  script, (line, level) = scripts(text), levels(text)
  # The parts that HarfBuzz lays out on their own: each in one font, one script and one direction
  parts, i = UnitRange{Int}[], 1
  while i <= n
    j = i
    while j < n && fonts[j+1] === fonts[i] && level[j+1] == level[i] && script[j+1] == script[i]; j += 1 end
    push!(parts, i:j)
    i = j + 1
  end
  # Where each letter starts and ends. In text that goes from right to left, the start is at its right.
  from, to, runs, x = zeros(Float32, n), zeros(Float32, n), Piece[], 0f0
  for part in in_sight(parts, level)
    f, leftward = fonts[first(part)], isodd(level[first(part)])
    shapes = shape(f.shaper, text, part, script[first(part)], leftward, f.pictures ? NO_FEATURES : mono ? NO_ARROWS : NO_LIGATURES)
    places, left = NTuple{2,Float64}[], x
    edges = Dict{Int,NTuple{2,Float32}}()     # the left and the right of the glyphs that start at a letter
    for g in shapes
      push!(places, (x + g.right, g.up))
      l, r = get(edges, g.letter, (x, x))
      edges[g.letter] = (min(l, x), max(r, x + g.advance))
      x += g.advance
    end
    push!(runs, Piece(f.raw, [g.glyph for g in shapes], places))
    carets!(from, to, edges, part, leftward, s, left, x)
  end
  Pieces(runs, caret(0, from, to, level, line, x), [caret(i, from, to, level, line, x) for i in 1:n], x)
end
const NO_FEATURES = empty(NO_LIGATURES)

"`parts` in the order that they're seen from left to right"
in_sight(parts, level) = begin
  deep(part) = level[first(part)]
  out = copy(parts)
  all(p -> deep(p) == 0, parts) && return out
  for depth in maximum(deep, parts):-1:1
    i = 1
    while i <= length(out)
      j = i
      while j <= length(out) && deep(out[j]) >= depth; j += 1 end
      j > i && reverse!(out, i, j - 1)
      i = j + 1
    end
  end
  out
end

"""
Set where the letters of `part` start and end. Letters that make one glyph share
its width, as the two of لا do. The characters of one letter, like a flag's,
all end where it does.
"""
carets!(from, to, edges, part, leftward, s, left, right) = begin
  starts = sort!(collect(keys(edges)))
  isempty(starts) && return (from[part] .= leftward ? right : left; to[part] .= leftward ? right : left; nothing)
  for (k, a) in enumerate(starts)
    b = k == length(starts) ? last(part) : starts[k+1] - 1
    l, r = edges[a]
    # Most glyphs are of one character, and then there's nothing to share
    wholes = a == b ? [1] : [length(g) for g in graphemes(SubString(s, nextind(s, 0, a), nextind(s, 0, b)))]
    i = a
    for (k, len) in enumerate(wholes)
      w = (r - l) / length(wholes)
      start, stop = leftward ? (r - (k - 1) * w, r - k * w) : (l + (k - 1) * w, l + k * w)
      for j in i:min(i + len - 1, b)
        from[j], to[j] = j == i ? start : stop, stop
      end
      i += len
    end
  end
end

"""
Where the caret goes after letter `i`, or before the first when it's 0. Between
a letter that goes one way and one that goes the other there are two places,
and it goes to the one of the line's own direction.
"""
caret(i, from, to, level, line, width) = begin
  ends = line == 1 ? (width, 0f0) : (0f0, width)
  i == 0 && return level[1] == line ? from[1] : ends[1]
  i == length(level) && return level[i] == line ? to[i] : ends[2]
  level[i] <= level[i+1] ? to[i] : from[i+1]
end

export Face, Piece, Pieces, pieces
