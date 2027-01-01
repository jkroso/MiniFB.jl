# Julia wrapper around libminifb_skia_metal.dylib (macOS Metal-Skia bridge).
# Native library handle and function pointers are cached at runtime and cleared in __init__().
@use Libdl
@use SHA: sha256
@use Skia

const LIBRARY = "libminifb_skia_metal.dylib"
const SKIA_VERSION = v"0.40.1+0"
const SOURCES = ("metal_bridge.mm", "macos_window.mm")

struct Symbols
  device::Ptr{Cvoid}
  queue::Ptr{Cvoid}
  window_context::Ptr{Cvoid}
  offscreen_context::Ptr{Cvoid}
  window_create::Ptr{Cvoid}
  window_resize::Ptr{Cvoid}
  window_set_opaque::Ptr{Cvoid}
  window_fill_rest::Ptr{Cvoid}
  window_set_presents_with_transaction::Ptr{Cvoid}
  window_retained_surface::Ptr{Cvoid}
  window_present::Ptr{Cvoid}
  window_present_pixels::Ptr{Cvoid}
  window_read_pixel::Ptr{Cvoid}
  window_destroy::Ptr{Cvoid}
  wrap_texture::Ptr{Cvoid}
  offscreen_create::Ptr{Cvoid}
  offscreen_surface::Ptr{Cvoid}
  offscreen_canvas::Ptr{Cvoid}
  offscreen_read::Ptr{Cvoid}
  offscreen_destroy::Ptr{Cvoid}
  set_cache_limit::Ptr{Cvoid}
  get_cache_limit::Ptr{Cvoid}
  get_cache_usage::Ptr{Cvoid}
  purge_unlocked::Ptr{Cvoid}
  deferred_cleanup::Ptr{Cvoid}
end

struct Offscreen
  handle::Ptr{Cvoid}
  surface::Ptr{Skia.sk_surface_t}
  canvas::Ptr{Skia.sk_canvas_t}
  width::Int
  height::Int
  read_fn::Ptr{Cvoid}
end

const SYMBOL_NAMES = (
  :minifb_metal_device,
  :minifb_metal_queue,
  :minifb_metal_window_context,
  :minifb_metal_offscreen_context,
  :minifb_metal_window_create,
  :minifb_metal_window_resize,
  :minifb_metal_window_set_opaque,
  :minifb_metal_window_fill_rest,
  :minifb_metal_window_set_presents_with_transaction,
  :minifb_metal_window_retained_surface,
  :minifb_metal_window_present,
  :minifb_metal_window_present_pixels,
  :minifb_metal_window_read_pixel,
  :minifb_metal_window_destroy,
  :minifb_metal_wrap_texture,
  :minifb_metal_offscreen_create,
  :minifb_metal_offscreen_surface,
  :minifb_metal_offscreen_canvas,
  :minifb_metal_offscreen_read,
  :minifb_metal_offscreen_destroy,
  :minifb_metal_set_cache_limit,
  :minifb_metal_get_cache_limit,
  :minifb_metal_get_cache_usage,
  :minifb_metal_purge_unlocked,
  :minifb_metal_deferred_cleanup,
)

const cached = Ref{Union{Nothing,Tuple{String,Ptr{Cvoid},Symbols}}}(nothing)
const built = Ref("")
const cached_window_ctx = Ref{Ptr{Skia.gr_direct_context_t}}(C_NULL)
const cached_offscreen_ctx = Ref{Ptr{Skia.gr_direct_context_t}}(C_NULL)
const RESOLVE_LOCK = ReentrantLock()
const OFFSCREEN_LOCK = ReentrantLock()

function reset!()
  lock(RESOLVE_LOCK) do
    cached[] = nothing
    built[] = ""
    cached_window_ctx[] = Ptr{Skia.gr_direct_context_t}(C_NULL)
    cached_offscreen_ctx[] = Ptr{Skia.gr_direct_context_t}(C_NULL)
  end
  nothing
end

__init__() = begin
  cached[] = nothing
  built[] = ""
  cached_window_ctx[] = Ptr{Skia.gr_direct_context_t}(C_NULL)
  cached_offscreen_ctx[] = Ptr{Skia.gr_direct_context_t}(C_NULL)
  nothing
end

"The folder of the Skia that `build_skia.jl` built, with its headers in it, or nothing for the Skia that comes with the package"
own_skia(lib=Skia.libskia) = begin
  home = dirname(dirname(lib))
  isfile(joinpath(home, "include", "core", "SkMilestone.h")) ? home : nothing
end

# Which Skia the project uses. It's kept from when this file was compiled, because a built app has only the
# library's name in `Skia.libskia`. Julia compiles the file again when the project changes to another Skia.
const OWN_SKIA = own_skia()

"A name for the native code in `dir`, which changes when the code or its version of Skia does"
source_id(dir=@__DIR__) =
  bytes2hex(sha256(join([OWN_SKIA === nothing ? string(SKIA_VERSION) : basename(OWN_SKIA); (read(joinpath(dir, file), String) for file in SOURCES)...], '\0')))[1:16]

"False in a built app that runs on another Mac, where there's no source code to build the library from"
has_sources(dir=@__DIR__) = all(file -> isfile(joinpath(dir, file)), SOURCES)

"""
Where `build_metal.jl` puts the library for this version of MiniFB. Each version
has a folder of its own, so MiniFB never loads a library that was built from
other code.
"""
built_library() = begin
  isempty(built[]) && (built[] = joinpath(homedir(), ".cache", "minifb", "skia-metal", source_id(), LIBRARY))
  built[]
end

"""
The library that MiniFB loads. A built app has it in its own `MacOS` folder. A
Julia system image can have Skia in it too, only to start faster. It has no such
folder, so it uses the same library as when there's no image.
"""
function library(; bundled=Base.in_sysimage(Base.PkgId(Skia)) ? normpath(Sys.BINDIR, "../MacOS", LIBRARY) : nothing)
  Sys.isapple() || return nothing
  bundled !== nothing && (isfile(bundled) || !has_sources()) && return bundled
  OWN_SKIA === nothing && Base.pkgversion(Skia.Skia_jll) != SKIA_VERSION && return nothing
  env = get(ENV, "MINIFB_METAL_LIB", "")
  isempty(env) ? built_library() : env
end

"Why MiniFB can't use `library()`, to follow \"because\" in a message to the user"
problem() = begin
  path = library()
  path === nothing && return "its Mac windows need version $SKIA_VERSION of Skia_jll, and this project has $(Base.pkgversion(Skia.Skia_jll)). Update Skia in this project to get them."
  isfile(path) && return "it can't use the library for its Mac windows, $path."
  path == built[] || return "the library for its Mac windows isn't at $path."
  """
  the library for its Mac windows isn't built for this version of MiniFB. To build it, run this in your project's folder:
  julia --project=. $(joinpath(@__DIR__, "build_metal.jl"))"""
end

function resolve(path)
  path === nothing && return nothing
  p = String(path)
  entry = cached[]
  if entry !== nothing && entry[1] == p
    return entry[3]
  end
  lock(RESOLVE_LOCK) do
    entry = cached[]
    if entry !== nothing && entry[1] == p
      return entry[3]
    end
    lib = Libdl.dlopen_e(p)
    lib == C_NULL && return nothing
    ptrs = map(name -> Libdl.dlsym_e(lib, name), SYMBOL_NAMES)
    if C_NULL in ptrs
      Libdl.dlclose(lib)
      return nothing
    end
    s = Symbols(ptrs...)
    cached[] = (p, lib, s)
    s
  end
end

function available(; path=library())
  s = resolve(path)
  s !== nothing && ccall(s.device, Ptr{Cvoid}, ()) != C_NULL
end

function device(; path=library())
  s = resolve(path)
  s === nothing ? C_NULL : ccall(s.device, Ptr{Cvoid}, ())
end

function queue(; path=library())
  s = resolve(path)
  s === nothing ? C_NULL : ccall(s.queue, Ptr{Cvoid}, ())
end

function window_context(; path=library())
  s = resolve(path)
  s === nothing && return Ptr{Skia.gr_direct_context_t}(C_NULL)
  ctx = ccall(s.window_context, Ptr{Skia.gr_direct_context_t}, ())
  cached_window_ctx[] = ctx
  ctx
end

function offscreen_context(; path=library())
  s = resolve(path)
  s === nothing && return Ptr{Skia.gr_direct_context_t}(C_NULL)
  lock(OFFSCREEN_LOCK) do
    ctx = ccall(s.offscreen_context, Ptr{Skia.gr_direct_context_t}, ())
    cached_offscreen_ctx[] = ctx
    ctx
  end
end

with_ctx_lock(f, ctx::Ptr) =
  Ptr{Skia.gr_direct_context_t}(ctx) == cached_offscreen_ctx[] && cached_offscreen_ctx[] != C_NULL ?
    lock(f, OFFSCREEN_LOCK) : f()

function window_create(nswindow::Ptr, w::Integer, h::Integer; path=library())
  s = resolve(path)
  (s === nothing || nswindow == C_NULL) && return C_NULL
  ccall(s.window_create, Ptr{Cvoid}, (Ptr{Cvoid}, Cint, Cint), Ptr{Cvoid}(nswindow), Cint(w), Cint(h))
end

function window_resize(mw::Ptr, w::Integer, h::Integer; path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL) && return false
  ccall(s.window_resize, Bool, (Ptr{Cvoid}, Cint, Cint), Ptr{Cvoid}(mw), Cint(w), Cint(h))
end

function window_set_opaque!(mw::Ptr, opaque::Bool; path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL) && return nothing
  ccall(s.window_set_opaque, Cvoid, (Ptr{Cvoid}, Bool), Ptr{Cvoid}(mw), opaque)
  nothing
end

"""
Give the part of a window that its last frame doesn't cover the colour of that
frame's bottom right corner. Call it between two frames.
"""
function window_fill_rest!(mw::Ptr; path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL) && return nothing
  ccall(s.window_fill_rest, Cvoid, (Ptr{Cvoid},), Ptr{Cvoid}(mw))
  nothing
end

function window_set_presents_with_transaction!(mw::Ptr, on::Bool; path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL) && return nothing
  ccall(s.window_set_presents_with_transaction, Cvoid, (Ptr{Cvoid}, Bool), Ptr{Cvoid}(mw), on)
  nothing
end

function window_retained_surface(mw::Ptr; path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL) && return Ptr{Skia.sk_surface_t}(C_NULL)
  ccall(s.window_retained_surface, Ptr{Skia.sk_surface_t}, (Ptr{Cvoid},), Ptr{Cvoid}(mw))
end

function window_present(mw::Ptr; path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL) && return false
  ccall(s.window_present, Bool, (Ptr{Cvoid},), Ptr{Cvoid}(mw))
end

function window_present_pixels(mw::Ptr, pixels, src_w::Integer, src_h::Integer;
                               is_bgra::Bool=true, by_column::Bool=false, path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL || src_w <= 0 || src_h <= 0) && return false
  if !(pixels isa Ptr)
    nbytes = pixels isa AbstractArray ? length(pixels) * sizeof(eltype(pixels)) : sizeof(pixels)
    nbytes >= Int(src_w) * Int(src_h) * 4 || return false
  end
  GC.@preserve pixels begin
    ptr = pixels isa Ptr ? Ptr{Cvoid}(pixels) : Ptr{Cvoid}(pointer(pixels))
    ptr == C_NULL && return false
    ccall(s.window_present_pixels, Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Cint, Cint, Bool, Bool),
          Ptr{Cvoid}(mw), ptr, Cint(src_w), Cint(src_h), is_bgra, by_column)
  end
end

function window_read_pixel(mw::Ptr, x::Integer, y::Integer; path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL) && return nothing
  out = Ref{NTuple{4,UInt8}}((0x00, 0x00, 0x00, 0x00))
  ok = GC.@preserve out ccall(s.window_read_pixel, Bool, (Ptr{Cvoid}, Cint, Cint, Ptr{UInt8}),
                              Ptr{Cvoid}(mw), Cint(x), Cint(y),
                              Base.unsafe_convert(Ptr{UInt8}, pointer_from_objref(out)))
  ok ? Int.(out[]) : nothing
end

function window_destroy(mw::Ptr; path=library())
  s = resolve(path)
  (s === nothing || mw == C_NULL) && return nothing
  ccall(s.window_destroy, Cvoid, (Ptr{Cvoid},), Ptr{Cvoid}(mw))
  nothing
end

function wrap_texture(ctx::Ptr, mtl_texture::Ptr,
                      w::Integer, h::Integer; srgb::Bool=true, is_bgra::Bool=true, path=library())
  s = resolve(path)
  (s === nothing || ctx == C_NULL || mtl_texture == C_NULL) && return Ptr{Skia.sk_image_t}(C_NULL)
  with_ctx_lock(ctx) do
    ccall(s.wrap_texture, Ptr{Skia.sk_image_t},
          (Ptr{Skia.gr_direct_context_t}, Ptr{Cvoid}, Cint, Cint, Bool, Bool),
          Ptr{Skia.gr_direct_context_t}(ctx), Ptr{Cvoid}(mtl_texture), Cint(w), Cint(h), srgb, is_bgra)
  end
end

function run_offscreen(f, s::Symbols, w::Integer, h::Integer, srgb::Bool, use_window_ctx::Bool)
  handle = ccall(s.offscreen_create, Ptr{Cvoid}, (Cint, Cint, Bool, Bool),
                 Cint(w), Cint(h), srgb, use_window_ctx)
  handle == C_NULL && return nothing
  try
    surf = ccall(s.offscreen_surface, Ptr{Skia.sk_surface_t}, (Ptr{Cvoid},), handle)
    canvas = ccall(s.offscreen_canvas, Ptr{Skia.sk_canvas_t}, (Ptr{Cvoid},), handle)
    f(Offscreen(handle, surf, canvas, Int(w), Int(h), s.offscreen_read))
  finally
    ccall(s.offscreen_destroy, Cvoid, (Ptr{Cvoid},), handle)
  end
end

function with_offscreen(f, w::Integer, h::Integer;
                        srgb::Bool=false, use_window_ctx::Bool=false, path=library())
  s = resolve(path)
  s === nothing && return nothing
  if use_window_ctx
    run_offscreen(f, s, w, h, srgb, true)
  else
    # Park contending Julia threads in a GC-safe scheduler lock before entering C++.
    lock(OFFSCREEN_LOCK) do
      cached_offscreen_ctx[] == C_NULL &&
        (cached_offscreen_ctx[] = ccall(s.offscreen_context, Ptr{Skia.gr_direct_context_t}, ()))
      run_offscreen(f, s, w, h, srgb, false)
    end
  end
end

function offscreen_read!(off::Offscreen, buf::DenseArray{UInt8}; premul::Bool=true)
  GC.@preserve buf ccall(off.read_fn, Bool, (Ptr{Cvoid}, Ptr{UInt8}, Csize_t, Bool),
                         off.handle, pointer(buf), Csize_t(sizeof(buf)), premul)
end

function set_cache_limit!(ctx::Ptr, bytes::Integer; path=library())
  s = resolve(path)
  (s === nothing || ctx == C_NULL) && return nothing
  with_ctx_lock(ctx) do
    ccall(s.set_cache_limit, Cvoid, (Ptr{Skia.gr_direct_context_t}, Csize_t),
          Ptr{Skia.gr_direct_context_t}(ctx), Csize_t(max(0, bytes)))
  end
  nothing
end

function cache_limit(ctx::Ptr; path=library())
  s = resolve(path)
  (s === nothing || ctx == C_NULL) && return -1
  with_ctx_lock(ctx) do
    Int(ccall(s.get_cache_limit, Csize_t, (Ptr{Skia.gr_direct_context_t},),
              Ptr{Skia.gr_direct_context_t}(ctx)))
  end
end

function cache_usage(ctx::Ptr; path=library())
  s = resolve(path)
  (s === nothing || ctx == C_NULL) && return (count=0, bytes=0, purgeable=0)
  with_ctx_lock(ctx) do
    count = Ref{Cint}(0)
    bytes = Ref{Csize_t}(0)
    purgeable = Ref{Csize_t}(0)
    ccall(s.get_cache_usage, Cvoid,
          (Ptr{Skia.gr_direct_context_t}, Ref{Cint}, Ref{Csize_t}, Ref{Csize_t}),
          Ptr{Skia.gr_direct_context_t}(ctx), count, bytes, purgeable)
    (count=Int(count[]), bytes=Int(bytes[]), purgeable=Int(purgeable[]))
  end
end

function purge_cache!(ctx::Ptr; scratch_only::Bool=false, path=library())
  s = resolve(path)
  (s === nothing || ctx == C_NULL) && return nothing
  with_ctx_lock(ctx) do
    ccall(s.purge_unlocked, Cvoid, (Ptr{Skia.gr_direct_context_t}, Bool),
          Ptr{Skia.gr_direct_context_t}(ctx), scratch_only)
  end
  nothing
end

function deferred_cleanup!(ctx::Ptr, unused_ms::Integer=15_000;
                           scratch_only::Bool=false, path=library())
  s = resolve(path)
  (s === nothing || ctx == C_NULL) && return nothing
  with_ctx_lock(ctx) do
    ccall(s.deferred_cleanup, Cvoid, (Ptr{Skia.gr_direct_context_t}, Int64, Bool),
          Ptr{Skia.gr_direct_context_t}(ctx), Int64(unused_ms), scratch_only)
  end
  nothing
end
