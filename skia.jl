@use "github.com/jkroso/Units.jl" Angle Radian
@use "." AbstractWindow int flt Drawn drop_gpu! metal_windows is_metal_window framebuffer_size make_context_current
@use "./metal_bridge" => MetalBridge
@use "./shaping" core_font line_style with_line line_width caret_offsets glyph_runs GlyphRun samefont fontsize typeface_of has_pictures picture_fit release retain flat onespace
@use "./fallback" => Fallback
@use Colors...
@use Skia
@use ModernGL: GLint, glBindFramebuffer, GL_FRAMEBUFFER, glGetFramebufferAttachmentParameteriv, GL_STENCIL,
               GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE, glGetError, GL_NO_ERROR

const Libdl = Base.Libc.Libdl

radians(a::Angle) = radians(convert(Radian, a))
radians(a::Radian) = a.value
radians(x) = x

# Helper to convert color to sk_color_t, which Skia reads as 0xAARRGGBB
function sk_color(c::Colorant)
  (;r, g, b, alpha) = convert(RGBA{Colors.N0f8}, c)
  UInt32(reinterpret(UInt8, alpha)) << 24 | UInt32(reinterpret(UInt8, r)) << 16 | UInt32(reinterpret(UInt8, g)) << 8 | UInt32(reinterpret(UInt8, b))
end

sk_color(s::String) = sk_color(parse(RGBA{Colors.N0f8}, s))

const copy_sampling = Ref(Skia.sk_sampling_options_t(0, false, Skia.sk_cubic_resampler_t(0f0, 0f0),
                                                     Skia.SK_FILTER_MODE_NEAREST, Skia.SK_MIPMAP_MODE_NONE))
const src_paint = Ref{Ptr{Skia.sk_paint_t}}(C_NULL)
const current_gpu_ctx = Ref{Ptr{Skia.gr_direct_context_t}}(C_NULL)

copy_paint() = begin
  p = src_paint[]
  if p == C_NULL
    p = Skia.sk_paint_new()
    Skia.sk_paint_set_blend_mode(p, Skia.SK_BLEND_MODE_SRC)
    src_paint[] = p
  end
  p
end

"Shift a device-pixel rectangle `(x0, y0, w, h)` by `(dx, dy)` in-place inside a row-major BGRA `buffer`."
function blit_cpu_rect!(buffer::Vector{UInt32}, stride::Int, height::Int, x0::Int, y0::Int, w::Int, h::Int, dx::Int, dy::Int)
  (dx == 0 && dy == 0) && return
  rx0 = max(0, x0)
  ry0 = max(0, y0)
  rx1 = min(stride, x0 + w)
  ry1 = min(height, y0 + h)
  rw, rh = rx1 - rx0, ry1 - ry0
  cw, ch = rw - abs(dx), rh - abs(dy)
  (cw <= 0 || ch <= 0) && return
  sx = dx >= 0 ? rx0 : rx0 - dx
  sy = dy >= 0 ? ry0 : ry0 - dy
  tx = dx >= 0 ? rx0 + dx : rx0
  ty = dy >= 0 ? ry0 + dy : ry0
  nbytes = Csize_t(cw * 4)
  GC.@preserve buffer begin
    base = pointer(buffer)
    if dy <= 0
      for r in 0:(ch - 1)
        src = base + ((sy + r) * stride + sx) * 4
        dst = base + ((ty + r) * stride + tx) * 4
        ccall(:memmove, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Csize_t), dst, src, nbytes)
      end
    else
      for r in (ch - 1):-1:0
        src = base + ((sy + r) * stride + sx) * 4
        dst = base + ((ty + r) * stride + tx) * 4
        ccall(:memmove, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Csize_t), dst, src, nbytes)
      end
    end
  end
  nothing
end

"Shift a device-pixel rectangle inside a GPU Skia surface using a GPU-to-GPU snapshot copy."
function blit_gpu_rect!(surface::Ptr{Skia.sk_surface_t}, canvas::Ptr{Skia.sk_canvas_t}, fb_w::Int, fb_h::Int,
                        x0::Int, y0::Int, w::Int, h::Int, dx::Int, dy::Int)
  (dx == 0 && dy == 0) && return false
  rx0, ry0 = max(0, x0), max(0, y0)
  rx1, ry1 = min(fb_w, x0 + w), min(fb_h, y0 + h)
  cw, ch = (rx1 - rx0) - abs(dx), (ry1 - ry0) - abs(dy)
  (cw <= 0 || ch <= 0) && return true
  snap = Skia.sk_surface_make_image_snapshot(surface)
  snap == C_NULL && return false
  sx = dx >= 0 ? rx0 : rx0 - dx
  sy = dy >= 0 ? ry0 : ry0 - dy
  tx = dx >= 0 ? rx0 + dx : rx0
  ty = dy >= 0 ? ry0 + dy : ry0
  src = Ref(Skia.sk_rect_t(Float32(sx), Float32(sy), Float32(sx + cw), Float32(sy + ch)))
  dst = Ref(Skia.sk_rect_t(Float32(tx), Float32(ty), Float32(tx + cw), Float32(ty + ch)))
  Skia.sk_canvas_draw_image_rect(canvas, snap, src, dst, copy_sampling, copy_paint(), Skia.SRC_RECT_CONSTRAINT_FAST)
  Skia.sk_image_unref(snap)
  true
end

"Clip `canvas` (in device pixels) to the outward-snapped union of logical `dirty` rects. Returns false if all rects are empty."
function clip_dirty!(canvas::Ptr{Skia.sk_canvas_t}, dirty::Vector{NTuple{4,Float64}}, scalex::Float64, scaley::Float64, fb_w::Int, fb_h::Int)
  n = length(dirty)
  n == 0 && return false
  if n == 1
    rx, ry, rw, rh = @inbounds dirty[1]
    px0 = max(0, floor(Int, rx * scalex))
    py0 = max(0, floor(Int, ry * scaley))
    px1 = min(fb_w, ceil(Int, (rx + rw) * scalex))
    py1 = min(fb_h, ceil(Int, (ry + rh) * scaley))
    (px1 > px0 && py1 > py0) || return false
    r = Ref(Skia.sk_rect_t(Float32(px0), Float32(py0), Float32(px1), Float32(py1)))
    Skia.sk_canvas_clip_rect_with_operation(canvas, r, Skia.SK_CLIP_OP_INTERSECT, false)
    return true
  end
  p = Skia.sk_path_new()
  any_nonempty = false
  for (rx, ry, rw, rh) in dirty
    px0 = max(0, floor(Int, rx * scalex))
    py0 = max(0, floor(Int, ry * scaley))
    px1 = min(fb_w, ceil(Int, (rx + rw) * scalex))
    py1 = min(fb_h, ceil(Int, (ry + rh) * scaley))
    (px1 > px0 && py1 > py0) || continue
    r = Ref(Skia.sk_rect_t(Float32(px0), Float32(py0), Float32(px1), Float32(py1)))
    Skia.sk_path_add_rect(p, r, Skia.SK_PATH_DIRECTION_CW)
    any_nonempty = true
  end
  any_nonempty && Skia.sk_canvas_clip_path_with_operation(canvas, p, Skia.SK_CLIP_OP_INTERSECT, false)
  Skia.sk_path_delete(p)
  any_nonempty
end

"Parse logical `scroll_blit = (vx, vy, vw, vh, dx, dy)` into exact device pixels, or nothing if non-integer shift."
function device_scroll_blit(scroll_blit, scalex::Float64, scaley::Float64)
  scroll_blit === nothing && return nothing
  vx, vy, vw, vh, dx, dy = scroll_blit
  fdx, fdy = dx * scalex, dy * scaley
  (abs(fdx - round(fdx)) > 1e-3 || abs(fdy - round(fdy)) > 1e-3) && return nothing
  # Also require viewport edges to land cleanly on device pixels
  fx0, fy0 = vx * scalex, vy * scaley
  fx1, fy1 = (vx + vw) * scalex, (vy + vh) * scaley
  (abs(fx0 - round(fx0)) > 1e-3 || abs(fy0 - round(fy0)) > 1e-3 ||
   abs(fx1 - round(fx1)) > 1e-3 || abs(fy1 - round(fy1)) > 1e-3) && return nothing
  px0, py0, px1, py1 = round(Int, fx0), round(Int, fy0), round(Int, fx1), round(Int, fy1)
  (px0, py0, px1 - px0, py1 - py0, round(Int, fdx), round(Int, fdy))
end

"""
Draw with Skia and return the pixels. `f(canvas, size, args...)` does the
drawing. Give it `pixels`, a buffer of the right length from an earlier call,
and it draws into that rather than making a new one. With `dirty` and
`retained=true`, only the dirty rectangles are cleared and redrawn on top of
the retained pixels (after an optional `scroll_blit` shift).
"""
function drawing(f::Function, size, args...; scale=(2.0, 2.0), pixels=nothing,
                 dirty=nothing, scroll_blit=nothing, retained::Bool=false)
  (scalex, scaley) = scale
  x,y = int.(size)
  scaledx = round(Int, x*scalex)
  scaledy = round(Int, y*scaley)
  reuse = pixels !== nothing && length(pixels) == scaledx * scaledy
  buffer = reuse ? pixels : zeros(UInt32, scaledx * scaledy)
  partial = reuse && retained && dirty !== nothing

  if partial
    sb = device_scroll_blit(scroll_blit, Float64(scalex), Float64(scaley))
    if scroll_blit !== nothing && sb === nothing
      partial = false
    elseif sb !== nothing
      blit_cpu_rect!(buffer, scaledx, scaledy, sb...)
    end
  end

  if !(partial && isempty(dirty))
    # Create image info. BGRA bytes read as a little-endian UInt32 are 0xAARRGGBB,
    # which is the layout of ARGB32
    info = Ref(Skia.sk_image_info_t(srgb[], Skia.SK_COLOR_TYPE_BGRA_8888, Skia.sk_alpha_type_t(1), scaledx, scaledy))

    # `pointer_from_objref` doesn't keep `info` alive, and newer Julia versions
    # elide the Ref entirely, so Skia would read garbage without the preserve
    GC.@preserve info buffer begin
      # Skia draws straight into `buffer`, so there's nothing to copy out afterwards
      surface = Skia.sk_surface_make_raster_direct(pointer_from_objref(info), pointer(buffer), Csize_t(scaledx * 4), C_NULL)
      surface == C_NULL && error("Skia could not create a $(scaledx)×$(scaledy) surface")
      canvas = Skia.sk_surface_get_canvas(surface)
      if partial
        if clip_dirty!(canvas, dirty, Float64(scalex), Float64(scaley), scaledx, scaledy)
          Skia.sk_canvas_clear(canvas, 0x00000000)
          Skia.sk_canvas_scale(canvas, Float32(scalex), Float32(scaley))
          invokelatest(f, canvas, size, args...)
        end
      else
        reuse && Skia.sk_canvas_clear(canvas, 0x00000000)
        Skia.sk_canvas_scale(canvas, Float32(scalex), Float32(scaley))
        invokelatest(f, canvas, size, args...)
      end
      Skia.sk_surface_unref(surface)
    end
  end

  # Convert to ARGB32 format compatible with MiniFB
  result = reinterpret(ARGB32, buffer)
  reshape(result, (scaledx, scaledy))' # skia is row major while MiniFB is column major
end

# The buffer each window was last drawn into. A window is drawn many times a
# second, and a new 14MB buffer each time keeps the garbage collector busy.
const buffers = Dict{UInt,Vector{UInt32}}()
# How many pixels each window's buffer has room for. A drag of a window's edge
# changes its size many times a second. A new buffer for each size made the
# garbage collector stop the window for 10 to 60 ms many times in a drag.
# So a buffer has room for a window a quarter bigger. It changes size within
# that room without new memory.
const room = Dict{UInt,Int}()
# Device-pixel dimensions of each window's retained CPU buffer that holds a valid last frame.
const cpu_valid = Dict{UInt,Tuple{Int,Int}}()

"Draw window `w` with the CPU, into a buffer that it keeps from frame to frame, and return the pixels"
draw_with_cpu(f::Function, w::AbstractWindow, args...; dirty=nothing, scroll_blit=nothing) = begin
  scale = w.screen.content_scale
  x, y = int.(w.size)
  (x <= 0 || y <= 0) && return Drawn()
  scaledx = round(Int, x * scale[1])
  scaledy = round(Int, y * scale[2])
  n = scaledx * scaledy
  id = objectid(w)
  # A window that becomes much smaller gives the memory back
  if n > get(room, id, 0) || n < room[id] ÷ 2
    room[id] = n + n ÷ 4
    buffers[id] = sizehint!(UInt32[], room[id])
    delete!(cpu_valid, id)
  end
  buffer = resize!(buffers[id], n)
  retained = get(cpu_valid, id, (0, 0)) == (scaledx, scaledy)
  out = drawing(f, w.size, args...; scale=scale, pixels=buffer, dirty=dirty, scroll_blit=scroll_blit, retained=retained)
  cpu_valid[id] = (scaledx, scaledy)
  out
end

"Give back the buffer that window `w` was drawn into. A window that has closed doesn't need it."
drop_buffer!(w::AbstractWindow) = (delete!(buffers, objectid(w)); delete!(room, objectid(w)); delete!(cpu_valid, objectid(w)); nothing)

"Mark window `w`'s retained CPU/GPU backing surface invalid so the next frame repaints in full."
invalidate_surface!(w::AbstractWindow) = begin
  id = objectid(w)
  delete!(cpu_valid, id)
  g = get(gpus, id, nothing)
  g === nothing || (g.retained_valid = false)
  nothing
end

# --- drawing with the graphics card ------------------------------------------
#
# A window that's on the screen has an OpenGL context. Skia draws into the
# window's own framebuffer with it, so there are no pixels to copy to the
# graphics card. A window that isn't on the screen, like a test's, draws with
# the CPU into a buffer, as before.

"What Skia draws a window with on the graphics card"
mutable struct GPU
  context::Ptr{Skia.gr_direct_context_t}
  target::Ptr{Skia.gr_backendrendertarget_t}
  surface::Ptr{Skia.sk_surface_t}
  retained::Ptr{Skia.sk_surface_t}   # GPU-resident retained backing surface for dirty-rect & scroll-blit compositing
  retained_valid::Bool
  size::Tuple{Int,Int}               # of the window's framebuffer, in the screen's pixels
  last_cleanup::Float64              # time() of the last deferred GPU cache sweep
  backend::Symbol                    # :metal or :gl
  metal_win::Ptr{Cvoid}
end

# Skia's C wrapper doesn't expose GrDirectContext's resource cache controls, so
# look up the exported C++ methods from libskia at init time. Going through
# `dlopen(Skia.libskia)` stays compatible with `relocate!()` in built apps and
# degrades cleanly to a no-op if a symbol is absent on another platform.
mutable struct GPUCacheFns
  set_limit::Ptr{Cvoid}
  get_limit::Ptr{Cvoid}
  get_usage::Ptr{Cvoid}
  get_purgeable::Ptr{Cvoid}
  purge_unlocked::Ptr{Cvoid}
  deferred_cleanup::Ptr{Cvoid}
end

const gpu_cache_fns = GPUCacheFns(C_NULL, C_NULL, C_NULL, C_NULL, C_NULL, C_NULL)
const DEFAULT_GPU_CACHE_MB = 64
const GPU_CLEANUP_INTERVAL = 5.0      # seconds between deferred GPU cache sweeps
const GPU_CLEANUP_UNUSED_MS = 10_000  # purge unlocked resources unused for 10s
const gpu_cache_bytes = Ref{Int}(DEFAULT_GPU_CACHE_MB * 1024 * 1024)

parse_gpu_cache_bytes() = begin
  raw = get(ENV, "MINIFB_GPU_CACHE_MB", "")
  mb = something(tryparse(Float64, raw), Float64(DEFAULT_GPU_CACHE_MB))
  max(0, round(Int, mb * 1024 * 1024))
end

clear_gpu_cache_fns!() = begin
  gpu_cache_fns.set_limit = C_NULL
  gpu_cache_fns.get_limit = C_NULL
  gpu_cache_fns.get_usage = C_NULL
  gpu_cache_fns.get_purgeable = C_NULL
  gpu_cache_fns.purge_unlocked = C_NULL
  gpu_cache_fns.deferred_cleanup = C_NULL
  nothing
end

"Look up Skia's GrDirectContext resource cache methods in the loaded libskia"
init_gpu_cache_fns!() = begin
  clear_gpu_cache_fns!()
  h = try Libdl.dlopen(Skia.libskia) catch; C_NULL end
  h == C_NULL && return nothing
  sym(names...) = begin
    for n in names
      p = Libdl.dlsym(h, n; throw_error=false)
      p !== nothing && p != C_NULL && return p
    end
    C_NULL
  end
  gpu_cache_fns.set_limit = sym(:_ZN15GrDirectContext21setResourceCacheLimitEm)
  gpu_cache_fns.get_limit = sym(:_ZNK15GrDirectContext21getResourceCacheLimitEv)
  gpu_cache_fns.get_usage = sym(:_ZNK15GrDirectContext21getResourceCacheUsageEPiPm)
  gpu_cache_fns.get_purgeable = sym(:_ZNK15GrDirectContext30getResourceCachePurgeableBytesEv)
  gpu_cache_fns.purge_unlocked = sym(:_ZN15GrDirectContext22purgeUnlockedResourcesE22GrPurgeResourceOptions)
  gpu_cache_fns.deferred_cleanup = sym(
    :_ZN15GrDirectContext22performDeferredCleanupENSt3__16chrono8durationIxNS0_5ratioILl1ELl1000EEEEE22GrPurgeResourceOptions,
    :_ZN15GrDirectContext22performDeferredCleanupENSt6chrono8durationIxSt5ratioILl1ELl1000EEEE22GrPurgeResourceOptions,
  )
  nothing
end

const metal_cache_initialized = Ref(false)

is_metal_context(context::Ptr{Skia.gr_direct_context_t}) = begin
  (context == C_NULL || MetalBridge.cached[] === nothing) && return false
  context == MetalBridge.cached_window_ctx[] && return true
  context == MetalBridge.cached_offscreen_ctx[] && return true
  any(g -> g.backend === :metal && g.context == context, values(gpus))
end

"Set the maximum bytes of GPU resources Skia may cache for `context`."
set_gpu_cache_limit!(context::Ptr{Skia.gr_direct_context_t}, bytes::Integer) = begin
  if is_metal_context(context)
    context == MetalBridge.cached_window_ctx[] && (metal_cache_initialized[] = true)
    return MetalBridge.set_cache_limit!(context, bytes)
  end
  fn = gpu_cache_fns.set_limit
  (context == C_NULL || fn == C_NULL) && return nothing
  ccall(fn, Cvoid, (Ptr{Skia.gr_direct_context_t}, Csize_t), context, Csize_t(max(0, bytes)))
  nothing
end

"Maximum bytes of GPU resources Skia may cache for `context`, or -1 when unavailable."
gpu_cache_limit(context::Ptr{Skia.gr_direct_context_t}) = begin
  is_metal_context(context) && return MetalBridge.cache_limit(context)
  fn = gpu_cache_fns.get_limit
  (context == C_NULL || fn == C_NULL) && return -1
  Int(ccall(fn, Csize_t, (Ptr{Skia.gr_direct_context_t},), context))
end

"Current `(count, bytes, purgeable)` of Skia's GPU resource cache for `context`."
gpu_cache_usage(context::Ptr{Skia.gr_direct_context_t}) = begin
  is_metal_context(context) && return MetalBridge.cache_usage(context)
  fn = gpu_cache_fns.get_usage
  (context == C_NULL || fn == C_NULL) && return (count=0, bytes=0, purgeable=0)
  cnt = Ref{Cint}(0)
  bytes = Ref{Csize_t}(0)
  ccall(fn, Cvoid, (Ptr{Skia.gr_direct_context_t}, Ref{Cint}, Ref{Csize_t}), context, cnt, bytes)
  pfn = gpu_cache_fns.get_purgeable
  purgeable = pfn == C_NULL ? 0 : Int(ccall(pfn, Csize_t, (Ptr{Skia.gr_direct_context_t},), context))
  (count=Int(cnt[]), bytes=Int(bytes[]), purgeable=purgeable)
end

"Purge unlocked GPU resources and stale GPU text blobs from `context`."
purge_gpu_cache!(context::Ptr{Skia.gr_direct_context_t}; scratch_only::Bool=false) = begin
  is_metal_context(context) && return MetalBridge.purge_cache!(context; scratch_only)
  fn = gpu_cache_fns.purge_unlocked
  (context == C_NULL || fn == C_NULL) && return nothing
  # GrPurgeResourceOptions: 0 = kAllResources, 1 = kScratchResourcesOnly
  ccall(fn, Cvoid, (Ptr{Skia.gr_direct_context_t}, Cint), context, Cint(scratch_only ? 1 : 0))
  nothing
end

"Purge unlocked GPU resources in `context` unused for at least `unused_ms` ms, plus stale GPU text blobs."
deferred_gpu_cleanup!(context::Ptr{Skia.gr_direct_context_t}, unused_ms::Integer=GPU_CLEANUP_UNUSED_MS; scratch_only::Bool=false) = begin
  is_metal_context(context) && return MetalBridge.deferred_cleanup!(context, unused_ms; scratch_only)
  fn = gpu_cache_fns.deferred_cleanup
  (context == C_NULL || fn == C_NULL) && return nothing
  ccall(fn, Cvoid, (Ptr{Skia.gr_direct_context_t}, Int64, Cint), context, Int64(unused_ms), Cint(scratch_only ? 1 : 0))
  nothing
end

deferred_gpu_cleanup!(g::GPU, unused_ms::Integer=GPU_CLEANUP_UNUSED_MS; scratch_only::Bool=false) =
  g.backend === :metal ? MetalBridge.deferred_cleanup!(g.context, unused_ms; scratch_only) :
                         deferred_gpu_cleanup!(g.context, unused_ms; scratch_only)

set_gpu_cache_limit!(w::AbstractWindow, bytes::Integer) = begin
  g = get(gpus, objectid(w), nothing)
  g === nothing && return nothing
  g.backend === :metal ? MetalBridge.set_cache_limit!(g.context, bytes) : set_gpu_cache_limit!(g.context, bytes)
end
gpu_cache_limit(w::AbstractWindow) = begin
  g = get(gpus, objectid(w), nothing)
  g === nothing ? -1 : g.backend === :metal ? MetalBridge.cache_limit(g.context) : gpu_cache_limit(g.context)
end
gpu_cache_usage(w::AbstractWindow) = begin
  g = get(gpus, objectid(w), nothing)
  g === nothing ? (count=0, bytes=0, purgeable=0) : g.backend === :metal ? MetalBridge.cache_usage(g.context) : gpu_cache_usage(g.context)
end
purge_gpu_cache!(w::AbstractWindow; scratch_only::Bool=false) = begin
  g = get(gpus, objectid(w), nothing)
  g === nothing && return nothing
  g.backend === :metal ? MetalBridge.purge_cache!(g.context; scratch_only) : purge_gpu_cache!(g.context; scratch_only)
end

metal_available() = MetalBridge.available()
metal_device() = MetalBridge.device()
metal_queue() = MetalBridge.queue()
metal_window_context() = MetalBridge.window_context()
metal_offscreen_context() = MetalBridge.offscreen_context()
wrap_metal_texture(ctx, tex, w, h; srgb=true, is_bgra=true) = MetalBridge.wrap_texture(ctx, tex, w, h; srgb, is_bgra)
with_metal_surface(f, w, h; srgb=true, use_window_ctx=false) = MetalBridge.with_offscreen(f, w, h; srgb, use_window_ctx)
metal_offscreen_read!(off, bytes; premul=false) = MetalBridge.offscreen_read!(off, bytes; premul)

"What Skia draws each window with on the graphics card, by `objectid`"
const gpus = Dict{UInt,GPU}()
"False to draw every window with the CPU. `MINIFB_GPU=0` sets it false when MiniFB loads."
const use_gpu = Ref(true)
"The windows that Skia couldn't draw with the graphics card, by `objectid`. They draw with the CPU."
const no_gpu = Set{UInt}()
"Why Skia couldn't draw each window in `no_gpu` with the graphics card, by `objectid`."
const no_gpu_reason = Dict{UInt,String}()

"How many bits of stencil the current window's framebuffer has"
stencil_bits() = begin
  bits = Ref{GLint}(0)
  glBindFramebuffer(GL_FRAMEBUFFER, 0)
  glGetFramebufferAttachmentParameteriv(GL_FRAMEBUFFER, GL_STENCIL, GL_FRAMEBUFFER_ATTACHMENT_STENCIL_SIZE, bits)
  glGetError() == GL_NO_ERROR ? Int(bits[]) : 0
end

"Let go of the surface that Skia draws window `g` on, so it can make one for a new size"
free_surface!(g::GPU) = begin
  g.retained == C_NULL || Skia.sk_surface_unref(g.retained)
  g.surface == C_NULL || Skia.sk_surface_unref(g.surface)
  g.target == C_NULL || Skia.gr_backendrendertarget_delete(g.target)
  g.retained, g.retained_valid, g.surface, g.target, g.size = C_NULL, false, C_NULL, C_NULL, (0, 0)
  nothing
end

"Try to wrap framebuffer 0 in a Skia backend render target and surface, falling back across color space and stencil counts."
make_gpu_surface!(g::GPU, size::Tuple{Int,Int}) = begin
  info = Ref(Skia.gr_gl_framebufferinfo_t(0, 0x8058, false))   # framebuffer 0 is the window's own. 0x8058 is GL_RGBA8.
  stencils = stencil_bits()
  attempts = stencils > 0 ? ((stencils, srgb[]), (stencils, C_NULL), (0, C_NULL)) : ((0, srgb[]), (0, C_NULL))
  for (sbits, cs) in attempts
    free_surface!(g)
    g.target = Skia.gr_backendrendertarget_new_gl(Cint(size[1]), Cint(size[2]), Cint(0), Cint(sbits), info)
    g.target == C_NULL && continue
    g.surface = Skia.sk_surface_new_backend_render_target(g.context, g.target, Skia.GR_SURFACE_ORIGIN_BOTTOM_LEFT,
                                                           Skia.SK_COLOR_TYPE_RGBA_8888, cs, C_NULL)
    if g.surface != C_NULL
      g.retained = Skia.sk_surface_make_surface(g.surface, Int32(size[1]), Int32(size[2]))
      g.retained_valid = false
      g.size = size
      return true
    end
  end
  free_surface!(g)
  false
end

"""
What Skia draws window `w` with on the graphics card, at the size it has now.
Returns `:empty` when the framebuffer is 0×0 (e.g. minimized on Windows), or
`nothing` when Skia can't use the graphics card. The window's OpenGL context
must be the current one.
"""
gpu!(w::AbstractWindow) = begin
  id = objectid(w)
  size = framebuffer_size(w)
  (size[1] <= 0 || size[2] <= 0) && return :empty
  g = get(gpus, id, nothing)
  if is_metal_window(w)
    mw = metal_windows[id]
    ctx = MetalBridge.window_context()
    if ctx == C_NULL
      no_gpu_reason[id] = "MetalBridge.window_context returned NULL"
      return nothing
    end
    if g === nothing
      if !metal_cache_initialized[]
        MetalBridge.set_cache_limit!(ctx, gpu_cache_bytes[])
        metal_cache_initialized[] = true
      end
      g = gpus[id] = GPU(ctx, C_NULL, C_NULL, C_NULL, false, (0, 0), time(), :metal, mw)
    end
    if g.size != size || g.retained != MetalBridge.window_retained_surface(mw)
      was_sized = g.size != (0, 0)
      was_sized && MetalBridge.purge_cache!(ctx; scratch_only=true)
      if !MetalBridge.window_resize(mw, size...)
        no_gpu_reason[id] = "MetalBridge.window_resize failed for $(size)"
        return nothing
      end
      surf = MetalBridge.window_retained_surface(mw)
      if surf == C_NULL
        no_gpu_reason[id] = "MetalBridge.window_retained_surface returned NULL for $(size)"
        return nothing
      end
      g.retained = surf
      g.surface = surf
      g.retained_valid = false
      g.size = size
    end
    return g
  end
  if g === nothing
    interface = Skia.gr_glinterface_create_native_interface()
    if interface == C_NULL
      no_gpu_reason[id] = "gr_glinterface_create_native_interface returned NULL"
      return nothing
    end
    context = Skia.gr_direct_context_make_gl(interface)
    Skia.gr_glinterface_unref(interface)   # the context keeps its own reference
    if context == C_NULL
      no_gpu_reason[id] = "gr_direct_context_make_gl returned NULL"
      return nothing
    end
    set_gpu_cache_limit!(context, gpu_cache_bytes[])
    g = gpus[id] = GPU(context, C_NULL, C_NULL, C_NULL, false, (0, 0), time(), :gl, C_NULL)
  end
  if g.size != size
    was_sized = g.size != (0, 0)
    free_surface!(g)
    was_sized && purge_gpu_cache!(g.context; scratch_only=true)
    if !make_gpu_surface!(g, size)
      no_gpu_reason[id] = "sk_surface_new_backend_render_target returned NULL for $(size)"
      return nothing
    end
  end
  g
end

"Draw window `w` with Skia on the graphics card, with `f(canvas, size, args...)`"
draw_with_gpu(f::Function, g::GPU, w::AbstractWindow, args...; dirty=nothing, scroll_blit=nothing) = begin
  # MiniFB used OpenGL since Skia last drew, so Skia can't trust what it thinks is set
  g.backend === :gl && Skia.gr_direct_context_reset(g.context)
  use_retained = g.retained != C_NULL
  target = use_retained ? g.retained : g.surface
  canvas = Skia.sk_surface_get_canvas(target)
  scale = w.screen.content_scale
  scalex, scaley = Float64(scale[1]), Float64(scale[2])
  fb_w, fb_h = g.size
  partial = use_retained && g.retained_valid && dirty !== nothing
  saves = Skia.sk_canvas_get_save_count(canvas)
  Skia.sk_canvas_save(canvas)
  prev_ctx = current_gpu_ctx[]
  current_gpu_ctx[] = g.context
  try
    if partial
      sb = device_scroll_blit(scroll_blit, scalex, scaley)
      if scroll_blit !== nothing && (sb === nothing || !blit_gpu_rect!(target, canvas, fb_w, fb_h, sb...))
        partial = false
      end
    end
    if partial
      if !isempty(dirty) && clip_dirty!(canvas, dirty, scalex, scaley, fb_w, fb_h)
        Skia.sk_canvas_clear(canvas, 0x00000000)
        Skia.sk_canvas_scale(canvas, Float32(scalex), Float32(scaley))
        invokelatest(f, canvas, w.size, args...)
      end
    else
      Skia.sk_canvas_clear(canvas, 0x00000000)
      Skia.sk_canvas_scale(canvas, Float32(scalex), Float32(scaley))
      invokelatest(f, canvas, w.size, args...)
      use_retained && (g.retained_valid = true)
    end
  finally
    current_gpu_ctx[] = prev_ctx
    # The canvas lasts from frame to frame, so it mustn't keep this frame's scale or clip
    Skia.sk_canvas_restore_to_count(canvas, saves)
    if g.backend === :gl
      if use_retained
        snap = Skia.sk_surface_make_image_snapshot(g.retained)
        if snap != C_NULL
          fb_canvas = Skia.sk_surface_get_canvas(g.surface)
          r = Ref(Skia.sk_rect_t(0f0, 0f0, Float32(fb_w), Float32(fb_h)))
          Skia.sk_canvas_draw_image_rect(fb_canvas, snap, r, r, copy_sampling, copy_paint(), Skia.SRC_RECT_CONSTRAINT_FAST)
          Skia.sk_image_unref(snap)
        end
      end
      Skia.gr_direct_context_flush_and_submit(g.context, false)
    end
    now = time()
    if now - g.last_cleanup >= GPU_CLEANUP_INTERVAL
      deferred_gpu_cleanup!(g, GPU_CLEANUP_UNUSED_MS)
      g.last_cleanup = now
    end
  end
  Drawn()
end

drop_gpu!(w::AbstractWindow) = begin
  drop_buffer!(w)
  delete!(no_gpu, objectid(w))
  delete!(no_gpu_reason, objectid(w))
  g = pop!(gpus, objectid(w), nothing)
  g === nothing && return
  if g.backend === :metal
    MetalBridge.purge_cache!(g.context; scratch_only=true)
  else
    free_surface!(g)
    Skia.gr_direct_context_release_resources_and_abandon_context(g.context)
    Skia.gr_direct_context_unref(g.context)
  end
  nothing
end

"""
Draw window `w` with `f(canvas, size, args...)`. A window that's on the screen
draws with the graphics card, and this returns `Drawn()`. Otherwise it draws
with the CPU and returns the pixels.
"""
drawing(f::Function, w::AbstractWindow, args...; dirty=nothing, scroll_blit=nothing) = begin
  id = objectid(w)
  if use_gpu[] && isopen(w) && !(id in no_gpu)
    make_context_current(w)
    g = try
      gpu!(w)
    catch e
      no_gpu_reason[id] = sprint(showerror, e)
      @warn "Skia couldn't draw the window with the graphics card, so it draws it with the CPU" exception=(e, catch_backtrace())
      nothing
    end
    g === :empty && return Drawn()
    if g === nothing
      reason = get(no_gpu_reason, id, "unknown reason")
      @warn "Skia couldn't draw the window with the graphics card ($reason), so it draws it with the CPU"
      push!(no_gpu, id)
    else
      return draw_with_gpu(f, g, w, args...; dirty=dirty, scroll_blit=scroll_blit)
    end
  end
  draw_with_cpu(f, w, args...; dirty=dirty, scroll_blit=scroll_blit)
end

const _fill_paint = Ref{Ptr{Skia.sk_paint_t}}(C_NULL)
const _stroke_paint = Ref{Ptr{Skia.sk_paint_t}}(C_NULL)

@inline function with_fill_paint(f, color, aa::Bool=true)
  if Threads.threadid() == 1
    p = _fill_paint[]
    if p == C_NULL
      p = Skia.sk_paint_new()
      Skia.sk_paint_set_style(p, Skia.SK_PAINT_STYLE_FILL)
      _fill_paint[] = p
    end
    Skia.sk_paint_set_antialias(p, aa)
    Skia.sk_paint_set_color(p, sk_color(color))
    return f(p)
  end
  p = Skia.sk_paint_new()
  Skia.sk_paint_set_style(p, Skia.SK_PAINT_STYLE_FILL)
  Skia.sk_paint_set_antialias(p, aa)
  Skia.sk_paint_set_color(p, sk_color(color))
  try
    return f(p)
  finally
    Skia.sk_paint_delete(p)
  end
end

@inline function with_stroke_paint(f, color, width, aa::Bool=true)
  if Threads.threadid() == 1
    p = _stroke_paint[]
    if p == C_NULL
      p = Skia.sk_paint_new()
      Skia.sk_paint_set_style(p, Skia.SK_PAINT_STYLE_STROKE)
      _stroke_paint[] = p
    end
    Skia.sk_paint_set_antialias(p, aa)
    Skia.sk_paint_set_color(p, sk_color(color))
    Skia.sk_paint_set_stroke_width(p, flt(width))
    return f(p)
  end
  p = Skia.sk_paint_new()
  Skia.sk_paint_set_style(p, Skia.SK_PAINT_STYLE_STROKE)
  Skia.sk_paint_set_antialias(p, aa)
  Skia.sk_paint_set_color(p, sk_color(color))
  Skia.sk_paint_set_stroke_width(p, flt(width))
  try
    return f(p)
  finally
    Skia.sk_paint_delete(p)
  end
end

function rectangle(canvas, left, top, w, h; background=nothing, stroke=nothing, border=0)
  rectref = Ref(Skia.sk_rect_t(flt(left), flt(top), flt(left + w), flt(top + h)))

  if !isnothing(background)
    with_fill_paint(background, false) do paint
      Skia.sk_canvas_draw_rect(canvas, rectref, paint)
    end
  end

  if !isnothing(stroke)
    with_stroke_paint(stroke, border, false) do paint
      Skia.sk_canvas_draw_rect(canvas, rectref, paint)
    end
  end
end

function arc(canvas, center, size, start, stop)
  global current_path
  if current_path === nothing
    # Standalone arc
    path = Skia.sk_path_new()
    cx, cy = int(center[1]), int(center[2])
    radius = int(size)
    rectref = Ref(Skia.sk_rect_t(Float32(cx - radius), Float32(cy - radius), Float32(cx + radius), Float32(cy + radius)))

    start_angle = Float32(radians(start) * 180 / π)
    sweep_angle = Float32(radians(stop - start) * 180 / π)

    Skia.sk_path_arc_to_with_oval(path, rectref, start_angle, sweep_angle, true)

    paint = Skia.sk_paint_new()
    Skia.sk_paint_set_antialias(paint, true)  # a curve shows steps unless its edge pixels are blended
    Skia.sk_paint_set_style(paint, Skia.sk_paint_style_t(1)) # Stroke
    Skia.sk_canvas_draw_path(canvas, path, paint)

    Skia.sk_paint_delete(paint)
    Skia.sk_path_delete(path)
  else
    # Arc as part of a path
    cx, cy = int(center[1]), int(center[2])
    radius = int(size)
    rectref = Ref(Skia.sk_rect_t(Float32(cx - radius), Float32(cy - radius), Float32(cx + radius), Float32(cy + radius)))

    start_angle = Float32(radians(start) * 180 / π)
    sweep_angle = Float32(radians(stop - start) * 180 / π)

    # A new piece of the path, not joined to the end of the last one
    Skia.sk_path_arc_to_with_oval(current_path, rectref, start_angle, sweep_angle, true)
  end
end

arc(canvas, center, size, range) = arc(canvas, center, size, first(range), last(range))

# Global path for use within drawing functions
current_path = nothing

"""
Fill or stroke the path that `f` draws. `smooth` blends the pixels along its
edges, so that a slant or a curve doesn't show steps.
"""
function path(f::Function, canvas; close=false, background=nothing, color=nothing, width=0, smooth=true)
  path = Skia.sk_path_new()
  f(path) # Call the drawing function
  close && Skia.sk_path_close(path)

  if !isnothing(background)
    with_fill_paint(background, smooth) do paint
      Skia.sk_canvas_draw_path(canvas, path, paint)
    end
  end

  if !isnothing(color)
    with_stroke_paint(color, width, smooth) do paint
      Skia.sk_canvas_draw_path(canvas, path, paint)
    end
  end

  Skia.sk_path_delete(path)
end

const fontmgr = Ref{Ptr{Skia.sk_font_mgr_t}}()

"""
Skia's sRGB colour space. A surface made with it says its pixels are sRGB, as
the window's are (see `srgb!` in main.jl). Skia then converts a picture with a
colour profile of its own, such as a Display P3 photo from an iPhone, as it
draws it. On a surface with no colour space Skia copies the picture's numbers
as they are, and the photo looks dull. Colours given as numbers are sRGB
already, so they're drawn the same either way. Skia can't release one, so this
process makes one and keeps it.
"""
const srgb = Ref{Ptr{Skia.sk_color_space_t}}(C_NULL)

function __init__()
  empty!(gpus)
  empty!(no_gpu)
  empty!(no_gpu_reason)
  empty!(buffers)
  empty!(room)
  empty!(cpu_valid)
  metal_cache_initialized[] = false
  src_paint[] = C_NULL
  _fill_paint[] = C_NULL
  _stroke_paint[] = C_NULL
  empty!(_textblob_cache)
  empty!(_textwidth_cache)
  empty!(real_families)   # another computer has other fonts
  empty!(no_font)
  current_gpu_ctx[] = C_NULL
  fontmgr[] = Skia.sk_fontmgr_ref_default()
  srgb[] = Skia.sk_colorspace_new_srgb()
  use_gpu[] = get(ENV, "MINIFB_GPU", "1") != "0"
  gpu_cache_bytes[] = parse_gpu_cache_bytes()
  init_gpu_cache_fns!()
end

"A Skia font that stands in for one that hasn't got some letter, and Core Text's font that it was made from, or HarfBuzz's of the same letters"
struct StandIn
  core::Ptr{Cvoid}
  raw::Ptr{Skia.sk_font_t}
  pictures::Bool               # it was asked for as a font of emoji, which only matters off a Mac
end

mutable struct SkiaFont
  family::String
  weight::Skia.sk_font_style_weight_t
  slant::Skia.sk_font_style_slant_t
  size::Float32
  raw::Ptr{Skia.sk_font_t}
  metrics::NamedTuple{(:ascent,:descent,:capHeight,:xHeight),NTuple{4,Float64}}
  core::Ptr{Cvoid}             # Core Text's font of the same letters, or HarfBuzz's off the Mac
  style::Ptr{Cvoid}            # what `with_line` takes to lay out text in it, or C_NULL
  mono::Bool                   # every letter is as wide as the next
  hinting::Union{Nothing,Skia.sk_font_hinting_t}   # what `font_hinting` was when it was made
  standins::Vector{StandIn}    # the fonts of the letters that this one hasn't got, as they come up
end

cleanup(f::SkiaFont) = begin
  foreach(f.standins) do s
    release(s.core)
    Skia.sk_font_delete(s.raw)
  end
  release(f.style)
  release(f.core)
  Skia.sk_font_delete(f.raw)
end

function _font_metrics(raw::Ptr{Skia.sk_font_t})
  m = Ref{Skia.sk_font_metrics_t}()
  Skia.sk_font_get_metrics(raw, m)
  mm_val = m[]
  (ascent=Float64(mm_val.ascent), descent=Float64(mm_val.descent),
   capHeight=Float64(mm_val.capHeight), xHeight=Float64(mm_val.xHeight))
end

"""
How fonts made from now on are hinted: one of Skia's `SK_FONT_HINTING_*`, or
nothing for Skia's own choice. On a Mac, Skia draws letters thicker than a
browser does, and `SK_FONT_HINTING_NONE` draws them as a browser does. An app
sets it before it makes its first font.
"""
const font_hinting = Ref{Union{Nothing,Skia.sk_font_hinting_t}}(nothing)

# `typeface` is the one that `raw` was made from. Without it, Skia places the letters alone.
SkiaFont(family::String, weight::Skia.sk_font_style_weight_t, slant::Skia.sk_font_style_slant_t, size::Float32,
         raw::Ptr{Skia.sk_font_t}, typeface::Ptr{Skia.sk_typeface_t}=Ptr{Skia.sk_typeface_t}(C_NULL)) = begin
  hinting = font_hinting[]
  hint!(raw, hinting)
  # Letters go where they belong, and not to the nearest whole pixel, as Core Text puts them on a Mac
  Sys.isapple() || Skia.sk_font_set_subpixel(raw, true)
  Sys.islinux() && hinting === nothing && Skia.sk_font_set_hinting(raw, Skia.SK_FONT_HINTING_SLIGHT)
  core = core_font(typeface, size)
  mono = typeface != C_NULL && Skia.sk_typeface_is_fixed_pitch(typeface)
  SkiaFont(family, weight, slant, size, raw, _font_metrics(raw), core, line_style(core), mono, hinting, StandIn[])
end

hint!(raw::Ptr{Skia.sk_font_t}, hinting) = (hinting === nothing || Skia.sk_font_set_hinting(raw, hinting); raw)

# What a font of a Mac or of the web is on Windows and on Linux. A Linux desktop
# gives the three plain names to the fonts that the person chose.
const LIKE = Dict{String,String}(lowercase(name) => like for (like, names) in
  ((Sys.iswindows() ? "Segoe UI" : "sans-serif") => ["system-ui", ".AppleSystemUIFont", ".SF NS", "SF Pro", "SF Pro Text", "San Francisco", "BlinkMacSystemFont", "-apple-system", "Segoe UI", "Lucida Grande"],
   (Sys.iswindows() ? "Arial" : "sans-serif") => ["sans-serif", "Helvetica", "Helvetica Neue", "Arial", "Avenir", "Avenir Next", "Gill Sans", "Optima", "Futura"],
   (Sys.iswindows() ? "Times New Roman" : "serif") => ["serif", "Times", "Times New Roman"],
   (Sys.iswindows() ? "Georgia" : "serif") => ["Charter", "Georgia", "New York", "Palatino", "Baskerville", "Iowan Old Style"],
   (Sys.iswindows() ? "Consolas" : "monospace") => ["monospace", "Menlo", "Monaco", "Courier", "Courier New", "SF Mono", ".SF NS Mono", "Consolas"],
   (Sys.iswindows() ? "Segoe UI Emoji" : "emoji") => ["emoji", "Apple Color Emoji", "Segoe UI Emoji"],
   (Sys.iswindows() ? "Segoe UI Symbol" : "sans-serif") => ["Apple Symbols", "Segoe UI Symbol"]) for name in names)

"The name of the family that the typeface `t` is of"
family_name(t) = begin
  name = Skia.sk_typeface_get_family_name(t)
  out = unsafe_string(Skia.sk_string_get_c_str(name))
  Skia.sk_string_delete(name)
  out
end

# The fonts to look for on Linux, the best first, when Fontconfig's answer for a plain name is only DejaVu, its last
# resort. Helvetica and Arial have fonts of the same widths there, so those two come first for them.
const LINUX_SANS = ["Inter", "Adwaita Sans", "Ubuntu Sans", "Ubuntu", "Cantarell", "Noto Sans", "Open Sans", "Roboto", "Liberation Sans", "Nimbus Sans", "DejaVu Sans"]
const LINUX_LIKE = Dict("sans-serif" => LINUX_SANS, "helvetica" => ["Liberation Sans", "Nimbus Sans", "Arimo", LINUX_SANS...],
                        "serif" => ["Charter", "Bitstream Charter", "XCharter", "Source Serif 4", "Noto Serif", "Liberation Serif", "Nimbus Roman", "DejaVu Serif"],
                        "monospace" => ["Adwaita Mono", "Ubuntu Sans Mono", "Ubuntu Mono", "Source Code Pro", "Noto Sans Mono", "Liberation Mono", "DejaVu Sans Mono"])
const real_families = Dict{String,String}()
const real_families_lock = ReentrantLock()

"""
The family that Linux has for `family`. Its font system, Fontconfig, answers
nearly any name with some font, and it can take the regular letters of a name
like sans-serif from one family and the bold ones from another. So the family is
chosen once, by its regular letters, and each other style is asked of that one.
"""
real_family(manager, family::AbstractString) = @lock real_families_lock get!(real_families, lowercase(family)) do
  regular = Skia.sk_fontstyle_new(Int32(400), Int32(Skia.SK_FONT_STYLE_WIDTH_NORMAL), Skia.SK_FONT_STYLE_SLANT_UPRIGHT)
  named(name) = begin
    t = Skia.sk_fontmgr_match_family_style(manager, String(name), regular)
    t == C_NULL && return ""
    found = family_name(t)
    Skia.sk_typeface_unref(t)
    found
  end
  found = named(family)
  # Another family stands in for one that isn't installed, and `LIKE` knows better which it should be
  if lowercase(found) != lowercase(family)
    plain = get(LIKE, lowercase(family), "sans-serif")
    like = lowercase(family) in ("helvetica", "helvetica neue", "arial") ? "DejaVu" : named(plain)
    if isempty(like) || startswith(like, "DejaVu")     # Skia finds none for a plain name that no font has as its other name
      better = get(LINUX_LIKE, plain == "sans-serif" && lowercase(family) in ("helvetica", "helvetica neue", "arial") ? "helvetica" : plain, String[])
      i = findfirst(name -> lowercase(named(name)) == lowercase(name), better)
      like = i === nothing ? named(plain) : better[i]
    end
    isempty(like) || (found = like)
  end
  Skia.sk_fontstyle_delete(regular)
  isempty(found) ? String(family) : found
end

"""
The installed typeface nearest to `family` in the style `st`. A Mac has a font
for nearly every name that's asked for here. On Windows and Linux a font
that's missing gets one like it, and at last the font of the system's own
labels: Skia draws nothing at all without a typeface.
"""
find_typeface(manager, family::AbstractString, st) = begin
  Sys.islinux() && (family = real_family(manager, family))
  found = Skia.sk_fontmgr_match_family_style(manager, String(family), st)
  (Sys.isapple() || found != C_NULL) && return found
  for like in (get(LIKE, lowercase(family), ""), Sys.iswindows() ? "Segoe UI" : "sans-serif", Sys.iswindows() ? "Arial" : "DejaVu Sans")
    isempty(like) && continue
    found = Skia.sk_fontmgr_match_family_style(manager, like, st)
    found == C_NULL || return found
  end
  # No font by any name we know: the first that's installed
  for i in 0:Int(Skia.sk_fontmgr_count_families(manager))-1
    said = Skia.sk_string_new_empty()
    Skia.sk_fontmgr_get_family_name(manager, Int32(i), said)
    name = unsafe_string(Skia.sk_string_get_c_str(said))
    Skia.sk_string_delete(said)
    found = Skia.sk_fontmgr_match_family_style(manager, name, st)
    found == C_NULL || return found
  end
  found
end

function SkiaFont(family=Skia.getDefaultFont(), size=14, weight=Skia.SK_FONT_STYLE_WEIGHT_NORMAL, slant=Skia.SK_FONT_STYLE_SLANT_UPRIGHT)
  fontStyle = Skia.sk_fontstyle_new(Int32(weight), Int32(Skia.SK_FONT_STYLE_WIDTH_NORMAL), slant)
  typeface = find_typeface(fontmgr[], family, fontStyle)
  Skia.sk_fontstyle_delete(fontStyle)
  size = flt(size)
  skfont = Skia.sk_font_new_with_values(typeface, size, 1.0f0, 0.0f0)
  f = SkiaFont(family, weight, slant, size, skfont, typeface)
  typeface == C_NULL || Skia.sk_typeface_unref(typeface)
  finalizer(cleanup, f)
  f
end

# --- text --------------------------------------------------------------------
#
# Core Text places the letters on a Mac: see shaping.jl. Elsewhere HarfBuzz
# does: see fallback.jl. `measure_width`, `text`, `text_bounds` and
# `text_offsets` all ask it, so what's measured is what's drawn. A blob that's made by hand with `sk_textblob_make_from_text`
# has its letters side by side, so make it with `make_textblob` or draw it with `text`.

"""
True when Core Text places the letters of `s`. A font whose letters are all of
one width has no pairs to move, so its plain text is left to Skia, which is
quicker. That also keeps the arrows that some of them make of `->` out of code.
"""
shaped(font::SkiaFont, s::Union{String,SubString{String}}) = font.style != C_NULL && !(font.mono && isascii(s))

# A tab and a new line have no letter in most fonts, and off a Mac Skia draws a box for each
@static if Sys.isapple()
  plain(s) = s
else
  plain(s::String) = flat(s)
  plain(s::SubString{String}) = any(onespace, s) ? flat(String(s)) : s
end

const standin_lock = ReentrantLock()

own_face(font::SkiaFont) = Fallback.Face(font.raw, font.core, false)
own_face(s::StandIn) = Fallback.Face(s.raw, s.core, s.pictures)

"""
The font for the letter `c`, which `font` hasn't got: one that already stands
in for it, or another that has the letter. `picture` asks for an emoji. It's
only for Windows and Linux.
"""
standin(font::SkiaFont, c::Char, picture::Bool) = @lock standin_lock begin
  for s in font.standins
    s.pictures == picture && Fallback.glyph(s.raw, c) != 0 && return own_face(s)
  end
  # Not a letter that nothing has, each time that it's drawn
  key = (c, picture)
  key in no_font && return own_face(font)
  style = Skia.sk_fontstyle_new(Int32(font.weight), Int32(Skia.SK_FONT_STYLE_WIDTH_NORMAL), font.slant)
  emoji = Sys.iswindows() ? "Segoe UI Emoji" : "Noto Color Emoji"
  typeface = picture ? Skia.sk_fontmgr_match_family_style(fontmgr[], emoji, style) : Ptr{Skia.sk_typeface_t}(C_NULL)
  typeface == C_NULL && (typeface = Skia.sk_fontmgr_match_family_style_character(fontmgr[], font.family, style, C_NULL, Cint(0), reinterpret(Int32, UInt32(c))))
  Skia.sk_fontstyle_delete(style)
  typeface == C_NULL && (push!(no_font, key); return own_face(font))
  raw = hint!(Skia.sk_font_new_with_values(typeface, font.size, 1f0, 0f0), font.hinting)
  Skia.sk_font_set_subpixel(raw, true)
  core = Fallback.glyph(raw, c) == 0 ? C_NULL : core_font(typeface, font.size)
  Skia.sk_typeface_unref(typeface)
  if Fallback.glyph(raw, c) == 0
    Skia.sk_font_delete(raw)
    push!(no_font, key)
    return own_face(font)
  end
  push!(font.standins, StandIn(core, raw, picture))
  own_face(font.standins[end])
end
const no_font = Set{Tuple{Char,Bool}}()

"The layout of `s` in `font` and the fonts that stand in for it, or nothing when Skia alone draws it as well"
pieces(font::SkiaFont, s) = Sys.isapple() ? nothing : Fallback.pieces(own_face(font), (c, picture) -> standin(font, c, picture), s, font.mono)

"The Skia font that draws the glyphs of Core Text's font `core`, in a line of text in `font`"
drawn_with(font::SkiaFont, core::Ptr{Cvoid}) = begin
  samefont(core, font.core) && return font.raw
  @lock standin_lock begin
    i = findfirst(s -> samefont(s.core, core), font.standins)
    i === nothing || return font.standins[i].raw
    typeface = typeface_of(core)
    raw = hint!(Skia.sk_font_new_with_values(typeface, fontsize(core), 1f0, 0f0), font.hinting)
    typeface == C_NULL || Skia.sk_typeface_unref(typeface)
    push!(font.standins, StandIn(retain(core), raw, false))
    raw
  end
end

"""
A Skia text blob of `s`, or C_NULL when there's nothing to draw. The caller lets
go of it with `sk_textblob_unref`. `scale` is how much bigger the canvas makes
what's drawn on it, which only matters to emoji: see `picture_fit`.
"""
make_textblob(font::SkiaFont, s::String, scale::Real=1)::Ptr{Skia.sk_text_blob_t} = begin
  s = plain(s)
  if !shaped(font, s)
    p = pieces(font, s)
    p === nothing && return GC.@preserve s Skia.sk_textblob_make_from_text(pointer(s), Csize_t(ncodeunits(s)), font.raw, Skia.SK_TEXT_ENCODING_UTF8)
    builder = Skia.sk_textblob_builder_new()
    foreach(r -> add_run!(builder, r.raw, GlyphRun(C_NULL, r.glyphs, r.places)), p.runs)
    blob = Skia.sk_textblob_builder_make(builder)
    Skia.sk_textblob_builder_delete(builder)
    return blob
  end
  with_line(font.style, s) do line
    builder = Skia.sk_textblob_builder_new()
    for run in glyph_runs(line)
      scale != 1 && !isempty(run.glyphs) && has_pictures(run.font) ? add_pictures!(builder, run, scale) :
        add_run!(builder, drawn_with(font, run.font), run)
    end
    blob = Skia.sk_textblob_builder_make(builder)
    Skia.sk_textblob_builder_delete(builder)
    blob
  end
end

add_run!(builder, raw::Ptr{Skia.sk_font_t}, run::GlyphRun) = begin
  n = length(run.glyphs)
  n == 0 && return
  room = unsafe_load(Skia.sk_textblob_builder_alloc_run_pos(builder, raw, Cint(n), C_NULL))
  GC.@preserve run unsafe_copyto!(room.glyphs, pointer(run.glyphs), n)
  for (i, (x, y)) in enumerate(run.places)
    unsafe_store!(room.pos, Float32(x), 2i - 1)
    unsafe_store!(room.pos, Float32(-y), 2i)   # Core Text measures up, and Skia down
  end
end

"Add a run of emoji that look the same on a canvas that's `scale` times as big"
add_pictures!(builder, run::GlyphRun, scale::Real) = begin
  size, right, up = picture_fit(run, scale)
  typeface = typeface_of(run.font)
  raw = Skia.sk_font_new_with_values(typeface, size, 1f0, 0f0)
  add_run!(builder, raw, GlyphRun(run.font, run.glyphs, [(x + right, y + up) for (x, y) in run.places]))
  Skia.sk_font_delete(raw)   # the blob keeps what it needs of these two
  Skia.sk_typeface_unref(typeface)
end

"How much bigger `canvas` makes what's drawn on it"
canvas_scale(canvas)::Float32 = begin
  m = Ref{Skia.sk_matrix_t}()
  Skia.sk_canvas_get_total_matrix(canvas, m)
  (; scaleX, scaleY, skewX, skewY) = m[]
  scale = sqrt(abs(scaleX * scaleY - skewX * skewY))
  0 < scale < Inf ? scale : 1f0
end

"True when `s` could have an emoji in it. One is past ‼, or is a letter like © with a mark after it that's past ‼."
may_have_pictures(s::String) = !isascii(s) && any(>=('‼'), s)

mutable struct TextBlobHandle
  raw::Ptr{Skia.sk_text_blob_t}
  font::SkiaFont   # keep SkiaFont alive so `UInt(font.raw)` cannot be recycled while cached
  bounds::Union{Nothing,Skia.sk_rect_t}   # the edges of its ink, once `text_bounds` has asked
end

TextBlobHandle(font::SkiaFont, s::String, scale::Float32) = begin
  h = TextBlobHandle(make_textblob(font, s, scale), font, nothing)
  finalizer(x -> (x.raw == C_NULL || (Skia.sk_textblob_unref(x.raw); x.raw = C_NULL)), h)
end

const _textblob_cache = Dict{Tuple{UInt,String,Float32},TextBlobHandle}()
const TEXTBLOB_CACHE_MAX = 4096

function cached_textblob(font::SkiaFont, s::String, scale::Float32=1f0)
  Threads.threadid() == 1 || return TextBlobHandle(font, s, scale)
  key = (UInt(font.raw), s, scale)
  hit = get(_textblob_cache, key, nothing)
  hit !== nothing && return hit
  length(_textblob_cache) >= TEXTBLOB_CACHE_MAX && empty!(_textblob_cache)
  _textblob_cache[key] = TextBlobHandle(font, s, scale)
end

"""
Draw `str` with the start of its first letter at `pos`, which is on the line
that the letters stand on. Give it a Skia paint in place of a colour to draw
with an outline, a shader or a blend mode of your own.
"""
text(canvas, pos, font, color, str) =
  with_fill_paint(paint -> text(canvas, pos, font, paint, str), color, true)
text(canvas, pos, font, paint::Ptr{Skia.sk_paint_t}, str) = begin
  s = str isa String ? str : String(str)
  isempty(s) && return nothing
  h = cached_textblob(font, s, shaped(font, s) && may_have_pictures(s) ? canvas_scale(canvas) : 1f0)
  # A blob with no glyphs in it is C_NULL, as one of nothing but spaces can be
  h.raw == C_NULL || GC.@preserve h Skia.sk_canvas_draw_text_blob(canvas, h.raw, flt(pos[1]), flt(pos[2]), paint)
  nothing
end

const _textwidth_cache = Dict{Tuple{UInt,String},Tuple{Float32,SkiaFont}}()
# Core Text takes about 10 µs to measure a text, so a list of many thousands of rows has to fit in here
const TEXTWIDTH_CACHE_MAX = 65_536

function width_of(font::SkiaFont, s::Union{String,SubString{String}})::Float32
  s = plain(s)
  shaped(font, s) && return with_line(line_width, font.style, String(s))
  p = pieces(font, s)
  p === nothing || return Fallback.line_width(p)
  GC.@preserve s Skia.sk_font_measure_text(font.raw, pointer(s), UInt64(ncodeunits(s)), Skia.SK_TEXT_ENCODING_UTF8, C_NULL, C_NULL)
end

function measure_width(font::SkiaFont, str::Union{String,SubString{String}})::Float32
  isempty(str) && return 0f0
  Threads.threadid() == 1 || return width_of(font, str)
  s = str isa String ? str : String(str)
  key = (UInt(font.raw), s)
  hit = get(_textwidth_cache, key, nothing)
  hit !== nothing && return hit[1]
  length(_textwidth_cache) >= TEXTWIDTH_CACHE_MAX && empty!(_textwidth_cache)
  w = width_of(font, s)
  _textwidth_cache[key] = (w, font)
  w
end

measure_width(font::SkiaFont, str::AbstractString)::Float32 = measure_width(font, String(str))

function measure_text(font::SkiaFont, str::AbstractString)
  text_width = measure_width(font, str)
  (;descent, ascent) = font.metrics
  return (text_width, descent - ascent)
end

"""
Where a caret goes in `str`: how far from its left it is before the first
letter, after the first, and so on to after the last. It isn't the same as the
width of the letters before it. The `A` of `AV` is wider when it's alone, and
Arabic goes from right to left.
"""
text_offsets(font::SkiaFont, str::AbstractString)::Vector{Float32} = begin
  s = String(str)
  isempty(s) && return Float32[0]
  shaped(font, s) && return with_line(line -> caret_offsets(line, s), font.style, s)
  font.mono && isascii(s) && return width_of(font, "x") .* (0:length(s))
  p = pieces(font, plain(s))
  p === nothing || return Float32[p.start; p.ends]
  Float32[0; cumsum(width_of(font, string(c)) for c in s)]
end

"Vertical font metrics from Skia, in the same units as `font.size`. `ascent` is
negative (above baseline), `descent` is positive (below baseline)."
font_metrics(font::SkiaFont) = font.metrics

"Tight visual bounds of `str` rendered with `font`. Coordinates are relative
to the draw position passed to `text()` — i.e. baseline at y=0, glyph origin at
x=0. Side bearings show up as nonzero `left`/right whitespace inside the box."
function text_bounds(font::SkiaFont, str::AbstractString)
  s = String(str)
  h = cached_textblob(font, s)
  h.bounds === nothing && (h.bounds = ink_bounds(font, s))
  r = h.bounds::Skia.sk_rect_t
  (left=Float64(r.left), top=Float64(r.top), right=Float64(r.right), bottom=Float64(r.bottom))
end

ink_bounds(font::SkiaFont, s::String)::Skia.sk_rect_t = begin
  s = plain(s)
  if !shaped(font, s)
    p = pieces(font, s)
    p === nothing && return skia_bounds(font.raw, pointer(s), ncodeunits(s), Skia.SK_TEXT_ENCODING_UTF8, s)
    return ink_of([(r.raw, r.glyphs, r.places) for r in p.runs])
  end
  with_line(line -> ink_of([(drawn_with(font, r.font), r.glyphs, r.places) for r in glyph_runs(line)]), font.style, s)
end

"The edges of the ink of `runs`, each a Skia font, its glyphs and their places"
ink_of(runs)::Skia.sk_rect_t = begin
  ink = nothing
  for (raw, glyphs, places) in runs, (glyph, (x, y)) in zip(glyphs, places)
    id = Ref(glyph)
    r = GC.@preserve id skia_bounds(raw, pointer_from_objref(id), 2, Skia.SK_TEXT_ENCODING_GLYPH_ID, id)
    r.right > r.left && r.bottom > r.top || continue   # a space has no ink
    moved = Skia.sk_rect_t(r.left + Float32(x), r.top - Float32(y), r.right + Float32(x), r.bottom - Float32(y))
    ink = ink === nothing ? moved : around(ink, moved)
  end
  something(ink, Skia.sk_rect_t(0f0, 0f0, 0f0, 0f0))
end

around(a::Skia.sk_rect_t, b::Skia.sk_rect_t) = Skia.sk_rect_t(min(a.left, b.left), min(a.top, b.top), max(a.right, b.right), max(a.bottom, b.bottom))

"The edges of the ink of the text at `p`, which `owner` keeps in memory"
skia_bounds(raw, p, bytes, encoding, owner) = begin
  bounds = Ref(Skia.sk_rect_t(0f0, 0f0, 0f0, 0f0))
  GC.@preserve owner bounds Skia.sk_font_measure_text(raw, p, UInt64(bytes), encoding, bounds, C_NULL)
  bounds[]
end

move_to(path, pt) = Skia.sk_path_move_to(path, flt(pt[1]), flt(pt[2]))
line_to(path, pt) = Skia.sk_path_line_to(path, flt(pt[1]), flt(pt[2]))
# A line that goes straight across or straight down stays sharp, like a caret. Blended,
# it would go soft where it starts part way through a pixel. A slanted line is blended.
line(canvas, from, to, width, color) = begin
  slanted = from[1] != to[1] && from[2] != to[2]
  path(canvas, width=width, color=color, smooth=slanted) do path
    move_to(path, from)
    line_to(path, to)
  end
end

function rounded_rectangle(canvas, x, y, width, height, radius; background=nothing, color=nothing, stroke_width=0)
  rectref = Ref(Skia.sk_rect_t(flt(x), flt(y), flt(x + width), flt(y + height)))
  r = flt(radius)
  # A curve needs its edge pixels blended, or it shows steps. A square box stays sharp: two
  # that meet part way through a pixel would each blend it, and leave a faint line between them.
  smooth = r > 0

  if !isnothing(background)
    with_fill_paint(background, smooth) do paint
      smooth ? Skia.sk_canvas_draw_round_rect(canvas, rectref, r, r, paint) : Skia.sk_canvas_draw_rect(canvas, rectref, paint)
    end
  end

  if !isnothing(color)
    with_stroke_paint(color, stroke_width, smooth) do paint
      smooth ? Skia.sk_canvas_draw_round_rect(canvas, rectref, r, r, paint) : Skia.sk_canvas_draw_rect(canvas, rectref, paint)
    end
  end
end

rounded_rectangle(canvas, origin, size, radius; kwargs...) = rounded_rectangle(canvas, origin[1], origin[2], size[1], size[2], radius; kwargs...)

"""
The name to ask Skia for when it's to say which faces a family has. Linux gives
a plain name like serif the faces of many families at once, so there it's the one
that `real_family` chooses. Another name stays as it is.
"""
one_family(manager, family::AbstractString) = Sys.islinux() && haskey(LIKE, lowercase(family)) ? real_family(manager, family) : String(family)

export one_family, find_typeface, arc, drawing, path, rectangle, line, line_to, move_to, rounded_rectangle, text, measure_text, measure_width, text_bounds, text_offsets, make_textblob, font_metrics, drop_buffer!, invalidate_surface!,
       with_fill_paint, with_stroke_paint, current_gpu_ctx, gpu_cache_limit, set_gpu_cache_limit!, gpu_cache_usage, purge_gpu_cache!, deferred_gpu_cleanup!,
       metal_available, metal_device, metal_queue, metal_window_context, metal_offscreen_context, wrap_metal_texture, with_metal_surface, metal_offscreen_read!
