# Tests for the macOS Metal-Skia bridge (`metal_bridge.jl` / `metal_bridge.mm`).
# Run with `KIP_FROZEN=1 julia -O0 --project=/Users/jake/Desktop/JuliaLang/Ladder metal_bridge_test.jl`.
@use Test: @test, @testset
@use "./metal_bridge" => MB
@use Skia

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
objc_class(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)

struct MTLOrigin
  x::Csize_t
  y::Csize_t
  z::Csize_t
end

struct MTLSize
  width::Csize_t
  height::Csize_t
  depth::Csize_t
end

struct MTLRegion
  origin::MTLOrigin
  size::MTLSize
end

# Create a 2D MTLTexture filled with `bytes` (`pixel_format`: 80=BGRA8Unorm, 70=RGBA8Unorm).
function make_mtl_texture(device::Ptr{Cvoid}, w::Int, h::Int, pixel_format::UInt, bytes::Vector{UInt8})
  desc_cls = objc_class("MTLTextureDescriptor")
  desc = ccall(:objc_msgSend, Ptr{Cvoid},
               (Ptr{Cvoid}, Ptr{Cvoid}, Csize_t, Csize_t, Csize_t, Bool),
               desc_cls, sel("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"),
               Csize_t(pixel_format), Csize_t(w), Csize_t(h), false)
  @assert desc != C_NULL
  # MTLTextureUsageShaderRead = 1, MTLStorageModeShared = 0
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Csize_t), desc, sel("setUsage:"), Csize_t(1))
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Csize_t), desc, sel("setStorageMode:"), Csize_t(0))
  tex = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
              device, sel("newTextureWithDescriptor:"), desc)
  @assert tex != C_NULL
  region = MTLRegion(MTLOrigin(0, 0, 0), MTLSize(Csize_t(w), Csize_t(h), 1))
  GC.@preserve bytes ccall(:objc_msgSend, Cvoid,
                           (Ptr{Cvoid}, Ptr{Cvoid}, MTLRegion, Csize_t, Ptr{Cvoid}, Csize_t),
                           tex, sel("replaceRegion:mipmapLevel:withBytes:bytesPerRow:"),
                           region, Csize_t(0), pointer(bytes), Csize_t(w * 4))
  tex
end

release_objc(obj::Ptr{Cvoid}) =
  obj == C_NULL || ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel("release"))

@testset "unavailable handling when path=nothing or missing" begin
  @test !MB.available(path=nothing)
  @test !MB.available(path="/nonexistent/path/libminifb_skia_metal.dylib")
  @test MB.device(path=nothing) == C_NULL
  @test MB.queue(path=nothing) == C_NULL
  @test MB.window_context(path=nothing) == C_NULL
  @test MB.offscreen_context(path=nothing) == C_NULL
  @test MB.window_create(C_NULL, 10, 10; path=nothing) == C_NULL
  @test !MB.window_resize(C_NULL, 10, 10; path=nothing)
  @test MB.window_retained_surface(C_NULL; path=nothing) == C_NULL
  @test !MB.window_present(C_NULL; path=nothing)
  @test !MB.window_present_pixels(C_NULL, zeros(UInt32, 4), 2, 2; path=nothing)
  @test MB.window_read_pixel(C_NULL, 0, 0; path=nothing) === nothing
  @test MB.wrap_texture(C_NULL, C_NULL, 4, 4; path=nothing) == C_NULL
  @test MB.cache_limit(C_NULL; path=nothing) == -1
  @test MB.cache_usage(C_NULL; path=nothing) == (count=0, bytes=0, purgeable=0)
  called = Ref(false)
  res = MB.with_offscreen(16, 16; path=nothing) do _
    called[] = true
  end
  @test res === nothing
  @test !called[]
end

if Sys.isapple()
  @testset "library discovery, device, queue, and context caching" begin
    @test MB.LIBRARY == "libminifb_skia_metal.dylib"
    @test MB.library() !== nothing
    @test MB.available()

    dev1 = MB.device()
    dev2 = MB.device()
    @test dev1 != C_NULL
    @test dev1 == dev2

    q1 = MB.queue()
    q2 = MB.queue()
    @test q1 != C_NULL
    @test q1 == q2

    wctx1 = MB.window_context()
    wctx2 = MB.window_context()
    @test wctx1 != C_NULL
    @test wctx1 == wctx2

    octx1 = MB.offscreen_context()
    octx2 = MB.offscreen_context()
    @test octx1 != C_NULL
    @test octx1 == octx2
    @test octx1 != wctx1

    # MINIFB_METAL_LIB overrides library() discovery
    withenv("MINIFB_METAL_LIB" => "/custom/override/libminifb_skia_metal.dylib") do
      @test MB.library() == "/custom/override/libminifb_skia_metal.dylib"
    end

    # Each version of the native code has a library of its own, so an old one is never loaded
    # A built app uses its own library, whatever the settings say. A system image with Skia in
    # it doesn't come with one, so it uses the same library as when there's no image.
    mktempdir() do dir
      app = joinpath(dir, MB.LIBRARY)
      @test MB.library(bundled=app) == MB.library()
      withenv("MINIFB_METAL_LIB" => "/nowhere/$(MB.LIBRARY)") do
        @test MB.library(bundled=app) == "/nowhere/$(MB.LIBRARY)"
        touch(app)
        @test MB.library(bundled=app) == app
      end
    end
    @test !MB.has_sources("/nowhere")   # a built app on another Mac

    @test basename(dirname(MB.built_library())) == MB.source_id()
    mktempdir() do dir
      foreach(file -> cp(joinpath(@__DIR__, file), joinpath(dir, file)), MB.SOURCES)
      @test MB.source_id(dir) == MB.source_id()
      open(io -> write(io, "// new\n"), joinpath(dir, last(MB.SOURCES)), "a")
      @test MB.source_id(dir) != MB.source_id()
    end

    # When there's no library, the user hears why, and what to do about it
    withenv("MINIFB_METAL_LIB" => "/nowhere/$(MB.LIBRARY)") do
      @test occursin("isn't at /nowhere", MB.problem())
    end
    withenv("MINIFB_METAL_LIB" => nothing) do
      MB.built[] = "/nowhere/$(MB.LIBRARY)"
      @test occursin("build_metal.jl", MB.problem())
      MB.built[] = ""
    end

    # reset! clears cached function pointers; subsequent calls transparently re-resolve
    MB.reset!()
    @test MB.device() == dev1
    @test MB.queue() == q1
    @test MB.window_context() == wctx1
    @test MB.offscreen_context() == octx1
  end

  @testset "offscreen draw and RGBA readback" begin
    w, h = 16, 12
    buf_premul = zeros(UInt8, w * h * 4)
    buf_unpremul = zeros(UInt8, w * h * 4)
    ok = MB.with_offscreen(w, h; srgb=true) do off
      @test off.surface != C_NULL
      @test off.canvas != C_NULL
      # Clear to semi-transparent orange: ARGB = 0x80ff8020 -> RGBA unpremul (255, 128, 32, 128)
      Skia.sk_canvas_clear(off.canvas, 0x80ff8020)
      @test MB.offscreen_read!(off, buf_premul; premul=true)
      @test MB.offscreen_read!(off, buf_unpremul; premul=false)
      # Buffer too small returns false
      @test !MB.offscreen_read!(off, zeros(UInt8, 4); premul=true)
      true
    end
    @test ok === true
    # Check premul pixel: (128, 64, 16, 128) within +/- 2
    @test abs(Int(buf_premul[1]) - 128) <= 2
    @test abs(Int(buf_premul[2]) - 64) <= 2
    @test abs(Int(buf_premul[3]) - 16) <= 2
    @test Int(buf_premul[4]) == 128
    # Check unpremul pixel: (255, 128, 32, 128) within +/- 2
    @test abs(Int(buf_unpremul[1]) - 255) <= 2
    @test abs(Int(buf_unpremul[2]) - 128) <= 2
    @test abs(Int(buf_unpremul[3]) - 32) <= 2
    @test Int(buf_unpremul[4]) == 128

    # Also test use_window_ctx=true path
    buf_win = zeros(UInt8, 8 * 8 * 4)
    ok2 = MB.with_offscreen(8, 8; srgb=false, use_window_ctx=true) do off
      Skia.sk_canvas_clear(off.canvas, 0xff2040e0) # ARGB: R=32, G=64, B=224, A=255
      MB.offscreen_read!(off, buf_win; premul=false)
    end
    @test ok2 === true
    @test (Int(buf_win[1]), Int(buf_win[2]), Int(buf_win[3]), Int(buf_win[4])) == (32, 64, 224, 255)
  end

  @testset "offscreen re-entrancy, synchronized offscreen_ctx ops, and multithreaded contention" begin
    # Calling offscreen_context(), cache controls, wrap_texture, and nested with_offscreen
    # from inside with_offscreen must not deadlock.
    nested_result = MB.with_offscreen(8, 8; srgb=true) do outer
      octx = MB.offscreen_context()
      @test octx != C_NULL
      usage = MB.cache_usage(octx)
      @test usage.count >= 0 && usage.bytes >= 0
      lim = MB.cache_limit(octx)
      @test lim > 0
      MB.set_cache_limit!(octx, lim)
      MB.deferred_cleanup!(octx, 0; scratch_only=true)
      MB.purge_cache!(octx; scratch_only=true)

      # Nested with_offscreen on the same thread
      inner_buf = zeros(UInt8, 4 * 4 * 4)
      inner_ok = MB.with_offscreen(4, 4; srgb=true) do inner
        Skia.sk_canvas_clear(inner.canvas, 0xff1090d0) # ARGB: R=16, G=144, B=208, A=255
        MB.offscreen_read!(inner, inner_buf; premul=false)
      end
      @test inner_ok === true
      @test (Int(inner_buf[1]), Int(inner_buf[2]), Int(inner_buf[3]), Int(inner_buf[4])) == (16, 144, 208, 255)

      # Outer surface remains intact after inner surface is destroyed
      outer_buf = zeros(UInt8, 8 * 8 * 4)
      Skia.sk_canvas_clear(outer.canvas, 0xffe05010) # ARGB: R=224, G=80, B=16, A=255
      @test MB.offscreen_read!(outer, outer_buf; premul=false)
      (Int(outer_buf[1]), Int(outer_buf[2]), Int(outer_buf[3]), Int(outer_buf[4]))
    end
    @test nested_result == (224, 80, 16, 255)

    # Concurrent multithreaded with_offscreen + GC allocations (tests GC safepoint safety)
    tasks = map(1:8) do i
      Threads.@spawn begin
        color = UInt32(0xff000000) | (UInt32(i * 25) << 16) | (UInt32(255 - i * 20) << 8) | UInt32(i * 15)
        expected = (i * 25, 255 - i * 20, i * 15, 255)
        buf = zeros(UInt8, 8 * 8 * 4)
        ok = MB.with_offscreen(8, 8; srgb=true) do off
          # Trigger Julia heap allocations and GC while holding offscreen lock
          tmp = [fill(UInt8(i), 256) for _ in 1:64]
          i == 4 && GC.gc(false)
          Skia.sk_canvas_clear(off.canvas, color)
          MB.offscreen_read!(off, buf; premul=false) && length(tmp) == 64
        end
        ok && (Int(buf[1]), Int(buf[2]), Int(buf[3]), Int(buf[4])) == expected
      end
    end
    @test all(fetch, tasks)
  end

  @testset "wrap_texture zero-copy MTLTexture draw and readback" begin
    dev = MB.device()
    w, h = 8, 8
    # BGRA8Unorm (pixelFormat = 80): fill with B=40, G=160, R=230, A=255
    bgra = UInt8[]
    for _ in 1:(w * h)
      append!(bgra, (0x28, 0xa0, 0xe6, 0xff))
    end
    tex = make_mtl_texture(dev, w, h, UInt(80), bgra)
    try
      out = zeros(UInt8, w * h * 4)
      ctx = MB.offscreen_context()
      img = MB.wrap_texture(ctx, tex, w, h; srgb=true, is_bgra=true)
      @test img != C_NULL
      try
        ok = MB.with_offscreen(w, h; srgb=true) do off
          Skia.sk_canvas_clear(off.canvas, 0xff000000)
          whole = Ref(Skia.sk_rect_t(0f0, 0f0, Float32(w), Float32(h)))
          sampling = Ref(Skia.sk_sampling_options_t(0, false, Skia.sk_cubic_resampler_t(0f0, 0f0),
                                                    Skia.SK_FILTER_MODE_NEAREST, Skia.SK_MIPMAP_MODE_NONE))
          paint = Skia.sk_paint_new()
          GC.@preserve whole sampling Skia.sk_canvas_draw_image_rect(
            off.canvas, img, whole, whole, sampling, paint, Skia.SRC_RECT_CONSTRAINT_FAST)
          Skia.sk_paint_delete(paint)
          MB.offscreen_read!(off, out; premul=false)
        end
        @test ok === true
        # Expect RGBA = (230, 160, 40, 255)
        @test (Int(out[1]), Int(out[2]), Int(out[3]), Int(out[4])) == (230, 160, 40, 255)
      finally
        Skia.sk_image_unref(img)
      end
    finally
      release_objc(tex)
    end

    # Also test RGBA8Unorm (pixelFormat = 70) with is_bgra=false
    rgba = UInt8[]
    for _ in 1:(w * h)
      append!(rgba, (0x18, 0xc8, 0x70, 0xff))
    end
    tex2 = make_mtl_texture(dev, w, h, UInt(70), rgba)
    try
      out2 = zeros(UInt8, w * h * 4)
      ctx = MB.window_context()
      img2 = MB.wrap_texture(ctx, tex2, w, h; srgb=true, is_bgra=false)
      @test img2 != C_NULL
      try
        ok = MB.with_offscreen(w, h; srgb=true, use_window_ctx=true) do off
          Skia.sk_canvas_clear(off.canvas, 0xff000000)
          whole = Ref(Skia.sk_rect_t(0f0, 0f0, Float32(w), Float32(h)))
          sampling = Ref(Skia.sk_sampling_options_t(0, false, Skia.sk_cubic_resampler_t(0f0, 0f0),
                                                    Skia.SK_FILTER_MODE_NEAREST, Skia.SK_MIPMAP_MODE_NONE))
          paint = Skia.sk_paint_new()
          GC.@preserve whole sampling Skia.sk_canvas_draw_image_rect(
            off.canvas, img2, whole, whole, sampling, paint, Skia.SRC_RECT_CONSTRAINT_FAST)
          Skia.sk_paint_delete(paint)
          MB.offscreen_read!(off, out2; premul=false)
        end
        @test ok === true
        @test (Int(out2[1]), Int(out2[2]), Int(out2[3]), Int(out2[4])) == (24, 200, 112, 255)
      finally
        Skia.sk_image_unref(img2)
      end
    finally
      release_objc(tex2)
    end
  end

  @testset "GPU resource cache controls" begin
    ctx = MB.window_context()
    orig_limit = MB.cache_limit(ctx)
    @test orig_limit > 0

    MB.set_cache_limit!(ctx, 16 * 1024 * 1024)
    @test MB.cache_limit(ctx) == 16 * 1024 * 1024
    MB.set_cache_limit!(ctx, orig_limit)
    @test MB.cache_limit(ctx) == orig_limit

    before = MB.cache_usage(ctx)
    @test before.count >= 0
    @test before.bytes >= 0
    @test before.purgeable >= 0

    MB.deferred_cleanup!(ctx, 0; scratch_only=true)
    MB.purge_cache!(ctx; scratch_only=false)
    after = MB.cache_usage(ctx)
    @test after.bytes <= before.bytes
    @test after.purgeable == 0
  end

  @testset "MetalWindow lifecycle, retained surface, present_pixels, and read_pixel" begin
    # Ensure NSApplication is initialized so NSWindow can be constructed offscreen
    ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}),
          objc_class("NSApplication"), sel("sharedApplication"))
    rect = (0.0, 0.0, 32.0, 24.0)  # NSRect = (CGRect: x, y, w, h)
    nswin_alloc = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}),
                        objc_class("NSWindow"), sel("alloc"))
    # styleMask=0 (borderless), backing=2 (NSBackingStoreBuffered), defer=false
    nswin = ccall(:objc_msgSend, Ptr{Cvoid},
                  (Ptr{Cvoid}, Ptr{Cvoid}, NTuple{4,Float64}, Culong, Culong, Bool),
                  nswin_alloc, sel("initWithContentRect:styleMask:backing:defer:"),
                  rect, Culong(0), Culong(2), false)
    @test nswin != C_NULL
    mw = MB.window_create(nswin, 32, 24)
    @test mw != C_NULL
    try
      surf = MB.window_retained_surface(mw)
      @test surf != C_NULL
      canvas = Skia.sk_surface_get_canvas(surf)
      Skia.sk_canvas_clear(canvas, 0xffff8000) # orange ARGB
      @test MB.window_present(mw)
      @test MB.window_read_pixel(mw, 10, 10) == (255, 128, 0, 255)
      @test MB.window_read_pixel(mw, -1, 0) === nothing
      @test MB.window_read_pixel(mw, 32, 0) === nothing

      # Toggle opaque
      MB.window_set_opaque!(mw, false)
      MB.window_set_opaque!(mw, true)

      # Resize updates retained surface and dimensions
      @test MB.window_resize(mw, 16, 12)
      surf2 = MB.window_retained_surface(mw)
      @test surf2 != C_NULL && surf2 != surf
      @test MB.window_read_pixel(mw, 20, 10) === nothing

      # present_pixels: row-major BGRA same size (0xAARRGGBB as UInt32 on little-endian)
      bgra_same = fill(UInt32(0xff10c030), 16 * 12) # R=16, G=192, B=48, A=255
      @test MB.window_present_pixels(mw, bgra_same, 16, 12; is_bgra=true, by_column=false)
      @test MB.window_read_pixel(mw, 8, 6) == (16, 192, 48, 255)

      # present_pixels: undersized buffer or non-positive dims return false safely
      @test !MB.window_present_pixels(mw, zeros(UInt32, 3), 16, 12; is_bgra=true, by_column=false)
      @test !MB.window_present_pixels(mw, bgra_same, 0, 12; is_bgra=true, by_column=false)
      @test !MB.window_present_pixels(mw, bgra_same, 16, -1; is_bgra=true, by_column=false)

      # present_pixels: non-square column-major RGBA with scaling (src_w=3, src_h=2 -> 16x12)
      # Julia stores Matrix(src_h=2, src_w=3) column-by-column; distinct color per cell catches stride/transpose bugs.
      # RGBA bytes: (R, G, B, A) as UInt32 little-endian = A<<24 | B<<16 | G<<8 | R
      rgba_px(r, g, b, a) = UInt32(a) << 24 | UInt32(b) << 16 | UInt32(g) << 8 | UInt32(r)
      col_mat = Matrix{UInt32}(undef, 2, 3) # height=2 rows, width=3 cols
      col_mat[1, 1] = rgba_px(250, 10, 20, 255)   # (x=0, y=0) top-left
      col_mat[2, 1] = rgba_px(10, 250, 20, 255)   # (x=0, y=1) bottom-left
      col_mat[1, 2] = rgba_px(10, 20, 250, 255)   # (x=1, y=0) top-middle
      col_mat[2, 2] = rgba_px(240, 240, 10, 255)  # (x=1, y=1) bottom-middle
      col_mat[1, 3] = rgba_px(220, 40, 200, 255)  # (x=2, y=0) top-right
      col_mat[2, 3] = rgba_px(40, 210, 220, 255)  # (x=2, y=1) bottom-right
      @test MB.window_present_pixels(mw, col_mat, 3, 2; is_bgra=false, by_column=true)
      @test MB.window_read_pixel(mw, 2, 2) == (250, 10, 20, 255)
      @test MB.window_read_pixel(mw, 2, 9) == (10, 250, 20, 255)
      @test MB.window_read_pixel(mw, 8, 2) == (10, 20, 250, 255)
      @test MB.window_read_pixel(mw, 8, 9) == (240, 240, 10, 255)
      @test MB.window_read_pixel(mw, 14, 2) == (220, 40, 200, 255)
      @test MB.window_read_pixel(mw, 14, 9) == (40, 210, 220, 255)

      # Each pixel of a matrix lands in its own place, and it's read before the call returns
      mat = [rgba_px(x * 15, y * 20, (x * y) % 256, 255) for y in 1:12, x in 1:16]
      want = [(x * 15, y * 20, (x * y) % 256, 255) for y in 1:12, x in 1:16]
      @test MB.window_present_pixels(mw, mat, 16, 12; is_bgra=false, by_column=true)
      fill!(mat, 0)
      @test [MB.window_read_pixel(mw, x - 1, y - 1) for y in 1:12, x in 1:16] == want

      # An opaque window shows a see-through RGBA colour as it is, not darker, whether or not it's scaled
      for (w, h) in ((16, 12), (3, 2)), alpha in (0, 128)
        @test MB.window_present_pixels(mw, fill(rgba_px(200, 100, 40, alpha), h, w), w, h; is_bgra=false, by_column=true)
        @test MB.window_read_pixel(mw, 8, 6) == (200, 100, 40, 255)
      end
      # A window that isn't opaque keeps the alpha, so what's behind the window shows through
      MB.window_set_opaque!(mw, false)
      for (w, h) in ((16, 12), (3, 2))
        @test MB.window_present_pixels(mw, fill(rgba_px(200, 100, 40, 128), h, w), w, h; is_bgra=false, by_column=true)
        @test all(abs.(MB.window_read_pixel(mw, 8, 6) .- (200, 100, 40, 128)) .<= 2)
      end
      MB.window_set_opaque!(mw, true)
    finally
      MB.window_destroy(mw)
      ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), nswin, sel("close"))
    end
  end
end
