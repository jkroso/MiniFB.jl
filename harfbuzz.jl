# The functions of HarfBuzz and FriBidi that place letters on Windows and on
# Linux, where there's no Core Text: see fallback.jl. HarfBuzz reads what a font
# says about its letters: which go closer together, which join, and which make one
# picture. FriBidi says which parts of a line go from right to left.
#
#     open!() || return                    # false when this computer hasn't got them
#     font = shaper(typeface, 14f0)        # HarfBuzz's font for a Skia typeface at a size. `release` lets go of it.
#     shape(font, letters, 1:5, script, rightward)   # the glyphs of some of the letters, from left to right
#     advances(raw, font, "AV")           # how wide each letter is beside the next
#     axes(typeface)                      # what a font with every weight in one file can change, and how far
#     with_axes(typeface, axis => 650.0)  # that font with one of them set
#
# They come with the packages HarfBuzz_jll and FriBidi_jll. The libraries are
# looked for the first time that something asks, so a Mac never loads them, and
# a project without them gets its letters side by side.
@use Skia

const Libdl = Base.Libc.Libdl
"The number that a font has for a name of four letters"
tag(s) = foldl((n, c) -> n << 8 | UInt32(c), s; init=UInt32(0))
const CMAP = tag("cmap")
const Handle = Ptr{Cvoid}

const HARFBUZZ = (Base.PkgId(Base.UUID("2e76f6c2-a576-52d4-95c1-20adfe4de566"), "HarfBuzz_jll"), :libharfbuzz,
  (:hb_blob_create, :hb_blob_get_empty, :hb_face_create_for_tables, :hb_face_destroy, :hb_face_set_upem, :hb_font_create, :hb_font_destroy,
   :hb_font_set_scale, :hb_font_set_variations, :hb_font_make_immutable, :hb_face_make_immutable, :hb_buffer_create, :hb_buffer_destroy,
   :hb_buffer_add_utf32, :hb_buffer_set_direction, :hb_buffer_set_script, :hb_buffer_set_language, :hb_language_get_default, :hb_buffer_set_cluster_level, :hb_shape,
   :hb_buffer_get_glyph_infos, :hb_buffer_get_glyph_positions, :hb_unicode_funcs_get_default, :hb_unicode_script))
const FRIBIDI = (Base.PkgId(Base.UUID("559328eb-81f9-559d-9380-de523a88c83c"), "FriBidi_jll"), :libfribidi,
  (:fribidi_get_bidi_types, :fribidi_get_bracket_types, :fribidi_get_par_embedding_levels_ex))

const NAMES = Symbol[HARFBUZZ[3]..., FRIBIDI[3]...]
const ADDRESS = fill(C_NULL, length(NAMES))
const SKIA = fill(C_NULL, 5)   # what Skia knows of a typeface that its C functions don't say
const found = Ref{Union{Nothing,Bool}}(nothing)
const guard = ReentrantLock()

# The addresses are of this process. A built app is a saved image of another.
__init__() = (fill!(ADDRESS, C_NULL); fill!(SKIA, C_NULL); found[] = nothing; empty!(faces); nothing)

"Call a function of one of the two libraries: `@hb hb_font_destroy(f::Handle)::Cvoid`"
macro hb(call)
  f, T = call.args
  i = findfirst(==(f.args[1]), NAMES)
  i === nothing && error("$(f.args[1]) isn't in the lists of functions in harfbuzz.jl")
  esc(:(@ccall $(Expr(:(::), Expr(:call, Expr(:$, :($(GlobalRef(@__MODULE__, :ADDRESS))[$i])), f.args[2:end]...), T))))
end

# C++ functions of SkTypeface: read a part of a table of the font, and say where a font with many weights is set,
# what it can be set to, and make one that's set. A compiler writes what a function takes into its name, each in its
# own way.
const SKIA_NAMES = Sys.iswindows() ?
  ("?getTableData@SkTypeface@@QEBA_KI_K0PEAX@Z", "?getTableSize@SkTypeface@@QEBA_KI@Z", "?getVariationDesignPosition@SkTypeface@@QEBAHQEAUCoordinate@VariationPosition@SkFontArguments@@H@Z",
   "?getVariationDesignParameters@SkTypeface@@QEBAHQEAUAxis@Variation@SkFontParameters@@H@Z", raw"?makeClone@SkTypeface@@QEBA?AV?$sk_sp@VSkTypeface@@@@AEBUSkFontArguments@@@Z") :
  ("_ZNK10SkTypeface12getTableDataEjmmPv", "_ZNK10SkTypeface12getTableSizeEj", "_ZNK10SkTypeface26getVariationDesignPositionEPN15SkFontArguments17VariationPosition10CoordinateEi",
   "_ZNK10SkTypeface28getVariationDesignParametersEPN16SkFontParameters9Variation4AxisEi", "_ZNK10SkTypeface9makeCloneERK15SkFontArguments")

"Find the libraries, the first time it's called. It's false when this computer hasn't got them."
open!()::Bool = begin
  known = found[]
  known === nothing || return known
  lock(guard) do
    found[] === nothing || return found[]
    found[] = look!()
  end
end

look!() = begin
  i = 0
  for (package, name, functions) in (HARFBUZZ, FRIBIDI)
    lib = try
      m = Base.require(package)
      Libdl.dlopen(Base.invokelatest(() -> string(getglobal(m, name))))
    catch
      return false
    end
    for f in functions
      at = Libdl.dlsym(lib, f; throw_error=false)
      at === nothing && return false
      ADDRESS[i += 1] = at
    end
  end
  skia = Libdl.dlopen(Skia.libskia)
  for (i, name) in enumerate(SKIA_NAMES)
    at = Libdl.dlsym(skia, name; throw_error=false)
    at === nothing && return false
    SKIA[i] = at
  end
  true
end

# --- fonts --------------------------------------------------------------------------------

"""
Give HarfBuzz a table of a font. HarfBuzz asks for each table that it needs
once. `kept` has Skia's typeface, and a Skia font that keeps it: Skia's C
functions have none that says a typeface is in use.
"""
table(_::Handle, tag::UInt32, kept::Ptr{Handle})::Handle = begin
  typeface = unsafe_load(kept)
  size = ccall(SKIA[2], Csize_t, (Handle, UInt32), typeface, tag)
  size == 0 && return @hb hb_blob_get_empty()::Handle
  bytes = Vector{UInt8}(undef, size)
  got = GC.@preserve bytes ccall(SKIA[1], Csize_t, (Handle, UInt32, Csize_t, Csize_t, Ptr{UInt8}), typeface, tag, 0, size, bytes)
  @hb hb_blob_create(bytes::Ptr{UInt8}, UInt32(got)::UInt32, 0::Cint, C_NULL::Handle, C_NULL::Handle)::Handle   # 0 has HarfBuzz copy them
end

"HarfBuzz has let go of a face, and nothing asks for its tables again"
let_go(kept::Ptr{Handle})::Cvoid = begin
  Skia.sk_font_delete(Ptr{Skia.sk_font_t}(unsafe_load(kept, 2)))
  Libc.free(kept)
end

# HarfBuzz's faces, by the typeface that each was made from. A face keeps its typeface, so no other gets the same address. The font
# of each size holds on to its face too, so one that leaves this list lasts as long as they do.
const faces = Dict{Handle,Handle}()
const FACES_MAX = 256

face(typeface::Handle)::Handle = lock(guard) do
  get!(faces, typeface) do
    if length(faces) >= FACES_MAX
      foreach(f -> @hb(hb_face_destroy(f::Handle)::Cvoid), values(faces))
      empty!(faces)
    end
    kept = Ptr{Handle}(Libc.malloc(2sizeof(Handle)))
    unsafe_store!(kept, typeface, 1)
    unsafe_store!(kept, Handle(Skia.sk_font_new_with_values(Ptr{Skia.sk_typeface_t}(typeface), 1f0, 1f0, 0f0)), 2)
    @hb hb_face_create_for_tables(@cfunction(table, Handle, (Handle, UInt32, Ptr{Handle}))::Handle, kept::Ptr{Handle},
                                  @cfunction(let_go, Cvoid, (Ptr{Handle},))::Handle)::Handle
  end
end

const UNIT = 1024f0   # HarfBuzz counts in whole numbers, and this many of them are one px

"""
HarfBuzz's font for the Skia typeface `typeface` at `size`, or C_NULL where
there's no HarfBuzz. It's C_NULL too for a font with no table of its letters, as
one of the old kind called Type 1, which Linux still has. Skia reads those alone.
"""
shaper(typeface::Ptr, size::Real)::Handle = begin
  (typeface != C_NULL && size > 0 && open!()) || return C_NULL
  ccall(SKIA[2], Csize_t, (Handle, UInt32), typeface, CMAP) == 0 && return C_NULL
  font = @hb hb_font_create(face(Handle(typeface))::Handle)::Handle
  scale = round(Cint, size * UNIT)
  @hb hb_font_set_scale(font::Handle, scale::Cint, scale::Cint)::Cvoid
  at = position(Handle(typeface))
  isempty(at) || @hb hb_font_set_variations(font::Handle, at::Ptr{Tuple{UInt32,Float32}}, UInt32(length(at))::UInt32)::Cvoid
  @hb hb_font_make_immutable(font::Handle)::Cvoid   # so that any thread can use it
  font
end

# A font can have every weight in one file. Such a font has axes, each with a name of four letters, like wght for its weight.

"Where the axes of the typeface are set, which is what Skia draws. It's empty for a font without axes."
position(typeface::Handle)::Vector{Tuple{UInt32,Float32}} = begin
  n = ccall(SKIA[3], Cint, (Handle, Handle, Cint), typeface, C_NULL, 0)
  n > 0 || return Tuple{UInt32,Float32}[]
  at = Vector{Tuple{UInt32,Float32}}(undef, n)
  ccall(SKIA[3], Cint, (Handle, Ptr{Tuple{UInt32,Float32}}, Cint), typeface, at, n)
  at
end

struct Axis tag::UInt32; least::Float32; usual::Float32; most::Float32; flags::UInt16 end

"The axes of a Skia typeface: the tag of each, with its least, its usual and its most"
axes(typeface::Ptr)::Dict{UInt32,NTuple{3,Float64}} = begin
  out = Dict{UInt32,NTuple{3,Float64}}()
  (typeface != C_NULL && open!()) || return out
  n = ccall(SKIA[4], Cint, (Handle, Handle, Cint), typeface, C_NULL, 0)
  n > 0 || return out
  found = Vector{Axis}(undef, n)
  ccall(SKIA[4], Cint, (Handle, Ptr{Axis}, Cint), typeface, found, n)
  foreach(a -> out[a.tag] = (a.least, a.usual, a.most), found)
  out
end

"""
A typeface like `typeface` with some of its axes set, or C_NULL when Skia can't
make one. The others stay as they are. The caller lets go of it with
`sk_typeface_unref`.
"""
with_axes(typeface::Ptr, set::Pair...)::Ptr{Skia.sk_typeface_t} = begin
  (typeface != C_NULL && open!()) || return C_NULL
  at = Dict(position(Handle(typeface)))
  foreach(((tag, x),) -> at[tag] = Float32(x), set)
  places = Tuple{UInt32,Float32}[(tag, x) for (tag, x) in at]
  # Skia's SkFontArguments: which font of the file, then the places and how many there are. What's after that, about
  # the colours of a font of emoji, stays 0. There's more room here than it takes.
  arguments = zeros(UInt64, 16)
  GC.@preserve places begin
    arguments[2], arguments[3] = UInt64(pointer(places)), length(places)
    # It hands back a counted pointer, a C++ object, in memory that the caller gives
    @static if Sys.iswindows()
      made = Ref{Handle}(C_NULL)
      ccall(SKIA[5], Handle, (Handle, Ptr{Handle}, Ptr{UInt64}), typeface, made, arguments)
      Ptr{Skia.sk_typeface_t}(made[])
    else
      # A value of more than 16 bytes is handed back that way too, so Julia gives the memory. The pointer is the first 8 bytes.
      Ptr{Skia.sk_typeface_t}(ccall(SKIA[5], NTuple{3,UInt}, (Handle, Ptr{UInt64}), typeface, arguments)[1])
    end
  end
end

release(font::Handle) = font == C_NULL || ADDRESS[1] == C_NULL || @hb hb_font_destroy(font::Handle)::Cvoid

# --- letters ---------------------------------------------------------------------------------

"A glyph, the letter that it starts at, how far the next one is, and how far from its place it's drawn"
struct Shape
  glyph::UInt16
  letter::Int
  advance::Float32
  right::Float32
  up::Float32
end

struct Info glyph::UInt32; mask::UInt32; cluster::UInt32; a::UInt32; b::UInt32 end
struct Position x::Int32; y::Int32; right::Int32; up::Int32; a::UInt32 end
struct Feature tag::UInt32; value::UInt32; from::UInt32; to::UInt32 end

off(s) = Feature(tag(s), 0, 0, typemax(UInt32))
# The ligatures a script can do without, like fi, so that a caret fits between any two letters
const NO_LIGATURES = [off("liga"), off("clig")]
# In code they include the arrow that some fonts make of ->
const NO_ARROWS = [NO_LIGATURES; off("calt")]

"""
The glyphs of the letters `part` of `text`, from left to right. HarfBuzz looks
at the letters around them too, since an Arabic letter joins what's beside it.
"""
shape(font::Handle, text::Vector{UInt32}, part::UnitRange{Int}, script::UInt32, leftward::Bool, features::Vector{Feature})::Vector{Shape} = begin
  buffer = @hb hb_buffer_create()::Handle
  @hb hb_buffer_add_utf32(buffer::Handle, text::Ptr{UInt32}, Cint(length(text))::Cint, UInt32(first(part) - 1)::UInt32, Cint(length(part))::Cint)::Cvoid
  @hb hb_buffer_set_direction(buffer::Handle, (leftward ? 5 : 4)::Cint)::Cvoid
  @hb hb_buffer_set_script(buffer::Handle, script::UInt32)::Cvoid
  language = @hb hb_language_get_default()::Handle
  @hb hb_buffer_set_language(buffer::Handle, language::Handle)::Cvoid
  @hb hb_shape(font::Handle, buffer::Handle, features::Ptr{Feature}, UInt32(length(features))::UInt32)::Cvoid
  n = Ref(UInt32(0))
  infos = @hb hb_buffer_get_glyph_infos(buffer::Handle, n::Ref{UInt32})::Ptr{Info}
  places = @hb hb_buffer_get_glyph_positions(buffer::Handle, n::Ref{UInt32})::Ptr{Position}
  out = map(1:Int(n[])) do i
    info, place = unsafe_load(infos, i), unsafe_load(places, i)
    Shape(UInt16(info.glyph & 0xffff), Int(info.cluster) + 1, place.x / UNIT, place.right / UNIT, place.up / UNIT)
  end
  @hb hb_buffer_destroy(buffer::Handle)::Cvoid
  out
end

const COMMON, INHERITED, UNKNOWN = tag("Zyyy"), tag("Zinh"), tag("Zzzz")
const LATIN = tag("Latn")

"The script of each letter. A space or a full stop is of the script before it."
scripts(text::Vector{UInt32}) = begin
  all(<(0x2b0), text) && return fill(LATIN, length(text))
  funcs = @hb hb_unicode_funcs_get_default()::Handle
  out = [@hb(hb_unicode_script(funcs::Handle, c::UInt32)::UInt32) for c in text]
  neutral(s) = s in (COMMON, INHERITED, UNKNOWN)
  i = findfirst(!neutral, out)
  last = i === nothing ? COMMON : out[i]
  for i in eachindex(out)
    neutral(out[i]) ? (out[i] = last) : (last = out[i])
  end
  out
end

"True for a letter that goes from right to left, or a mark that says so"
leftward(c::UInt32) = 0x590 <= c <= 0x8ff || 0xfb1d <= c <= 0xfdff || 0xfe70 <= c <= 0xfeff || 0x10800 <= c <= 0x10fff || 0x1e800 <= c <= 0x1efff ||
                      c == 0x200f || 0x202a <= c <= 0x202e || 0x2066 <= c <= 0x2069

"""
How deep each letter is in text of the other direction. An even number goes from
left to right, and an odd one from right to left. The first answer is the number
of the line, which its first letter with a direction decides.
"""
levels(text::Vector{UInt32}) = begin
  any(leftward, text) || return (0, zeros(Int8, length(text)))
  n = Cint(length(text))
  types, brackets, out = Vector{UInt32}(undef, n), Vector{UInt32}(undef, n), zeros(Int8, n)
  @hb fribidi_get_bidi_types(text::Ptr{UInt32}, n::Cint, types::Ptr{UInt32})::Cvoid
  @hb fribidi_get_bracket_types(text::Ptr{UInt32}, n::Cint, types::Ptr{UInt32}, brackets::Ptr{UInt32})::Cvoid
  line = Ref(UInt32(0x40))   # FRIBIDI_PAR_ON: the text decides
  @hb fribidi_get_par_embedding_levels_ex(types::Ptr{UInt32}, brackets::Ptr{UInt32}, n::Cint, line::Ref{UInt32}, out::Ptr{Int8})::Int8
  (Int(line[] & 1), out)
end

"""
How wide each letter of `text` is beside the next, in the font `font`, when each
is drawn alone with the glyph that `glyphs` names. It's nothing when HarfBuzz would
draw other glyphs, as in Arabic.
"""
advances(font::Handle, text::Vector{UInt32}, glyphs::Vector{UInt16}) = begin
  any(c -> leftward(c), text) && return nothing
  script = scripts(text)
  all(==(script[1]), script) || return nothing
  found = shape(font, text, 1:length(text), script[1], false, NO_LIGATURES)
  length(found) == length(text) && all(i -> found[i].letter == i && found[i].glyph == glyphs[i], eachindex(found)) || return nothing
  Float64[g.advance for g in found]
end

export open!, shaper, release, shape, Shape, scripts, levels, advances, axes, with_axes, NO_LIGATURES, NO_ARROWS
