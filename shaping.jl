# Places the letters of a line of text with Core Text, the Mac's own text system.
#
#     style = line_style(core_font(typeface, 14f0))
#     with_line(line_width, style, "AVATAR")            # 1 px less than its letters are alone: the font moves A and V together
#     with_line(glyph_runs, style, "Hi 日本 😀")         # which glyphs to draw, where, and in which fonts
#     with_line(l -> caret_offsets(l, "Hi"), style, "Hi")   # where a caret goes before, between and after them
#
# Skia alone puts letters side by side, and shows a box for a letter that the
# font doesn't have. Core Text moves pairs like AV together, joins Arabic
# letters, makes one picture of an emoji that's many characters, and picks
# another font for a script that the font doesn't have.
#
# There's no Core Text off the Mac. `core_font` gives C_NULL there, and text is
# drawn by Skia alone.
@use Skia

const CT = "/System/Library/Frameworks/CoreText.framework/CoreText"
const CF = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
const UTF8 = 0x08000100
const FLOAT64, INT32 = 13, 3   # the names that CFNumber has for them

const CFRef = Ptr{Cvoid}   # any Core Foundation object

release(p::CFRef) = p == C_NULL || ccall((:CFRelease, CF), Cvoid, (CFRef,), p)
retain(p::CFRef) = ccall((:CFRetain, CF), CFRef, (CFRef,), p)
number(x::Float64) = ccall((:CFNumberCreate, CF), CFRef, (CFRef, Clong, Ref{Float64}), C_NULL, FLOAT64, x)
number(x::Int32) = ccall((:CFNumberCreate, CF), CFRef, (CFRef, Clong, Ref{Int32}), C_NULL, INT32, x)
string_ref(s::String) = ccall((:CFStringCreateWithBytes, CF), CFRef, (CFRef, Ptr{UInt8}, Clong, UInt32, Bool), C_NULL, s, ncodeunits(s), UTF8, false)
dictionary(keys::Vector{CFRef}, values::Vector{CFRef}) =
  ccall((:CFDictionaryCreate, CF), CFRef, (CFRef, Ptr{CFRef}, Ptr{CFRef}, Clong, CFRef, CFRef), C_NULL, keys, values, length(keys),
        cglobal((:kCFTypeDictionaryKeyCallBacks, CF)), cglobal((:kCFTypeDictionaryValueCallBacks, CF)))

array(p::CFRef) = ccall((:CFArrayCreate, CF), CFRef, (CFRef, Ref{CFRef}, Clong, CFRef), C_NULL, p, 1, cglobal((:kCFTypeArrayCallBacks, CF)))

font_key() = unsafe_load(cglobal((:kCTFontAttributeName, CT), CFRef))
settings_key() = unsafe_load(cglobal((:kCTFontFeatureSettingsAttribute, CT), CFRef))
type_key() = unsafe_load(cglobal((:kCTFontFeatureTypeIdentifierKey, CT), CFRef))
selector_key() = unsafe_load(cglobal((:kCTFontFeatureSelectorIdentifierKey, CT), CFRef))

const LIGATURES, OFF = Int32(1), Int32(3)   # the names that a font's settings have for the ligatures a script can do without

"The font settings that turn off ligatures like fi, so that a caret fits between any two letters"
no_ligatures() = begin
  type, selector = number(LIGATURES), number(OFF)
  setting = dictionary(CFRef[type_key(), selector_key()], CFRef[type, selector])
  settings = array(setting)
  foreach(release, (type, selector, setting))
  settings
end

"""
Core Text's font for a Skia typeface at `size`, or C_NULL where there's none.
It's made the way Skia makes the one that it draws with, so that both give a
letter the same shape and the same width. Without the optical size, Core Text
would space the Mac's system font for `size`, and Skia wouldn't.

Its ligatures are off. Asking for that in `line_style` instead would have Core
Text lay out each line in a copy of the font, which isn't the same font to `samefont`.
"""
core_font(typeface::Ptr, size::Real)::CFRef = begin
  (Sys.isapple() && typeface != C_NULL && size > 0) || return C_NULL
  base = ccall((:_Z23SkTypeface_GetCTFontRefPK10SkTypeface, Skia.libskia), CFRef, (CFRef,), typeface)
  base == C_NULL && return C_NULL
  key, optical = string_ref("NSCTFontOpticalSizeAttribute"), number(ccall((:CTFontGetSize, CT), Float64, (CFRef,), base))
  settings = no_ligatures()
  attributes = dictionary(CFRef[key, settings_key()], CFRef[optical, settings])
  descriptor = ccall((:CTFontDescriptorCreateWithAttributes, CT), CFRef, (CFRef,), attributes)
  font = ccall((:CTFontCreateCopyWithAttributes, CT), CFRef, (CFRef, Float64, CFRef, CFRef), base, size, C_NULL, descriptor)
  foreach(release, (key, optical, settings, attributes, descriptor))
  font
end

"What Core Text needs to know to lay out text in `font`"
line_style(font::CFRef)::CFRef = font == C_NULL ? C_NULL : dictionary(CFRef[font_key()], CFRef[font])

"A tab or a new line inside a line of text is as wide as a space, as it is when Skia draws it"
onespace(c::Char) = c in ('\t', '\n', '\v', '\f', '\r', '\u2028', '\u2029')
flat(s::String) = any(onespace, s) ? map(c -> onespace(c) ? ' ' : c, s) : s

"Core Foundation's copy of `s`. It takes no text that isn't valid UTF-8, so what's wrong in it shows as �."
line_text(s::String) = begin
  s = flat(s)
  text = string_ref(s)
  text == C_NULL ? string_ref(map(c -> isvalid(c) ? c : '\ufffd', s)) : text
end

"Call `f` with Core Text's layout of `s` in `style`, which is a line that lasts until `f` returns"
with_line(f, style::CFRef, s::String) = begin
  text = line_text(s)
  styled = ccall((:CFAttributedStringCreate, CF), CFRef, (CFRef, CFRef, CFRef), C_NULL, text, style)
  line = ccall((:CTLineCreateWithAttributedString, CT), CFRef, (CFRef,), styled)
  try
    f(line)
  finally
    foreach(release, (line, styled, text))
  end
end

"How wide a line is, with the spaces at its end"
line_width(line::CFRef) = Float32(ccall((:CTLineGetTypographicBounds, CT), Float64, (CFRef, CFRef, CFRef, CFRef), line, C_NULL, C_NULL, C_NULL))

"""
How far from the left of the line the caret is before each letter of `s`, and
after the last. In text that reads from right to left, it goes from right to left.
"""
caret_offsets(line::CFRef, s::AbstractString) = begin
  # Core Text counts in the units of UTF-16, where a letter past the first 65536 is two
  at(i) = Float32(ccall((:CTLineGetOffsetForStringIndex, CT), Float64, (CFRef, Clong, CFRef), line, i, C_NULL))
  offsets, i = Float32[at(0)], 0
  for c in s
    i += codepoint_units(c)
    push!(offsets, at(i))
  end
  offsets
end
codepoint_units(c::Char) = isvalid(c) && UInt32(c) > 0xffff ? 2 : 1

"Glyphs that are side by side in one font, and where each goes. `font` is Core Text's, and it's the line's to keep."
struct GlyphRun
  font::CFRef
  glyphs::Vector{UInt16}
  places::Vector{NTuple{2,Float64}}   # from the left of the line, and up from where its letters stand
end

glyph_runs(line::CFRef) = begin
  runs = ccall((:CTLineGetGlyphRuns, CT), CFRef, (CFRef,), line)
  GlyphRun[glyph_run(ccall((:CFArrayGetValueAtIndex, CF), CFRef, (CFRef, Clong), runs, i - 1))
           for i in 1:ccall((:CFArrayGetCount, CF), Clong, (CFRef,), runs)]
end

const CFRange = NTuple{2,Clong}   # (0, 0) is all of a run
glyph_run(run::CFRef) = begin
  n = ccall((:CTRunGetGlyphCount, CT), Clong, (CFRef,), run)
  glyphs, places = Vector{UInt16}(undef, n), Vector{NTuple{2,Float64}}(undef, n)
  ccall((:CTRunGetGlyphs, CT), Cvoid, (CFRef, CFRange, Ptr{UInt16}), run, (0, 0), glyphs)
  ccall((:CTRunGetPositions, CT), Cvoid, (CFRef, CFRange, Ptr{NTuple{2,Float64}}), run, (0, 0), places)
  font = ccall((:CFDictionaryGetValue, CF), CFRef, (CFRef, CFRef), ccall((:CTRunGetAttributes, CT), CFRef, (CFRef,), run), font_key())
  GlyphRun(font, glyphs, places)
end

samefont(a::CFRef, b::CFRef) = a == b || ccall((:CFEqual, CF), Bool, (CFRef, CFRef), a, b)
fontsize(font::CFRef) = Float32(ccall((:CTFontGetSize, CT), Float64, (CFRef,), font))

"""
The Skia typeface that draws the glyphs of Core Text's `font`. The caller lets
go of it with `sk_typeface_unref`.
"""
typeface_of(font::CFRef) =
  # Skia hands back a counted pointer, a C++ object that it writes to memory the caller gives. A value of more
  # than 16 bytes is handed back that way too, so Julia gives the memory. The pointer is the first 8 bytes of it.
  Ptr{Skia.sk_typeface_t}(ccall((:_Z24SkMakeTypefaceFromCTFontPK8__CTFont, Skia.libskia), NTuple{3,UInt}, (CFRef,), font)[1])

export core_font, line_style, with_line, line_width, caret_offsets, glyph_runs, GlyphRun, samefont, fontsize, typeface_of
