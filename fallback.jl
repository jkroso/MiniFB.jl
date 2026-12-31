# The letters that a font hasn't got, on Windows and on Linux.
#
#     p = pieces(raw, find, s)     # nothing when the font has every letter of `s`, which is nearly always
#     p.runs                       # the glyphs side by side in one font, and how far from the left each goes
#     p.ends                       # how far from the left the line is after each character
#
# On a Mac, Core Text finds another font for a letter like 日 or 😀: see
# shaping.jl. Skia alone draws a box for it. Here each letter that's missing
# goes to a font that has it. Letters aren't joined or moved together.
@use Skia

const Raw = Ptr{Skia.sk_font_t}

"Glyphs in one font, and how far from the left of the line each one starts"
struct Piece
  raw::Raw
  glyphs::Vector{UInt16}
  places::Vector{Float32}
end

struct Pieces
  runs::Vector{Piece}
  ends::Vector{Float32}
end

line_width(p::Pieces) = isempty(p.ends) ? 0f0 : p.ends[end]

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
Lay out `s` in the font `raw` and in the fonts that `find(c, picture)` gives for
the characters that it hasn't got. It's nothing when `raw` has them all.
"""
pieces(raw::Raw, find, s::AbstractString) = begin
  isascii(s) && return nothing
  letters = [isvalid(c) ? c : '\ufffd' for c in s]
  all(c -> !joins(c) && glyph(raw, c) != 0, letters) && return nothing
  fonts, glyphs = fill(raw, length(letters)), zeros(UInt16, length(letters))
  for (i, c) in enumerate(letters)
    joins(c) && continue
    asked = i < length(letters) && letters[i+1] == '\ufe0f'
    glyphs[i] = asked || picture(c) ? 0x0000 : glyph(raw, c)
    glyphs[i] == 0 || continue
    fonts[i] = find(c, asked || picture(c))
    glyphs[i] = glyph(fonts[i], c)
    glyphs[i] == 0 && (fonts[i] = raw; glyphs[i] = glyph(raw, c))
  end
  runs, ends, x, i = Piece[], Float32[], 0f0, 1
  while i <= length(letters)
    joins(letters[i]) && (push!(ends, x); i += 1; continue)
    j = i
    while j < length(letters) && !joins(letters[j+1]) && fonts[j+1] == fonts[i]; j += 1 end
    places = Float32[]
    for w in widths(fonts[i], glyphs[i:j])
      push!(places, x)
      push!(ends, x += w)
    end
    push!(runs, Piece(fonts[i], glyphs[i:j], places))
    i = j + 1
  end
  Pieces(runs, ends)
end

export Piece, Pieces, pieces
