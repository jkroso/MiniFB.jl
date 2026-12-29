# End-to-end tests for native Metal windowing in MiniFB.jl (`main.jl` + `skia.jl`).
# Opens real macOS windows briefly without stealing focus.
# Run with `KIP_FROZEN=1 julia -O0 --project=/Users/jake/Desktop/JuliaLang/Ladder metal_window_test.jl`.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window Drawn set_opaque! is_metal_window
@use "./skia" => SK
@use "./skia" drawing rectangle metal_available metal_device metal_queue metal_window_context metal_offscreen_context with_metal_surface metal_offscreen_read!
@use "./metal_bridge" => MB
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGB, RGBA, N0f8
@use ModernGL: glReadPixels, GL_RGBA, GL_UNSIGNED_BYTE
@use GLFW

glfw_nsgl_context(win::GLFW.Window) = begin
  prev = ccall((:glfwSetErrorCallback, GLFW.libglfw), Ptr{Cvoid}, (Ptr{Cvoid},), C_NULL)
  try
    ccall((:glfwGetNSGLContext, GLFW.libglfw), Ptr{Cvoid}, (GLFW.Window,), win)
  finally
    ccall((:glfwSetErrorCallback, GLFW.libglfw), Ptr{Cvoid}, (Ptr{Cvoid},), prev)
  end
end

read_metal_px(w::Window, x::Real, y::Real) = begin
  fb_w, _ = MiniFB.framebuffer_size(w)
  s = fb_w / w.size[1].value
  MB.window_read_pixel(MiniFB.metal_windows[objectid(w)], round(Int, x * s), round(Int, y * s))
end

read_gl_px(w::Window, x::Real, y::Real) = begin
  fb_w, fb_h = MiniFB.framebuffer_size(w)
  s = fb_w / w.size[1].value
  p = zeros(UInt8, 4)
  glReadPixels(round(Int, x * s), round(Int, fb_h - y * s), 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, p)
  Tuple(Int.(p))
end

const ORANGE = (255, 128, 0, 255)
const BLUE = (32, 64, 224, 255)
const GREEN = (32, 200, 64, 255)
const MAGENTA = (210, 40, 180, 255)
const WHITE = (250, 250, 250, 255)
const RED = (230, 30, 40, 255)
const CYAN = (30, 210, 220, 255)
const PURPLE = (110, 40, 190, 255)
const YELLOW = (240, 220, 30, 255)

const w_metal = Window(title="metal window test", size=Vec2{px}(300px, 200px), position=Vec2{px}(60px, 60px))
const w_metal2 = Window(title="metal second window test", size=Vec2{px}(200px, 140px), position=Vec2{px}(120px, 120px))
const w_cpu = Window(title="metal cpu test", size=Vec2{px}(240px, 160px), position=Vec2{px}(100px, 100px))
const w_gl = Window(title="gl fallback test", size=Vec2{px}(240px, 160px), position=Vec2{px}(140px, 140px))

const CUSTOM_CACHE_LIMIT = 24 * 1024 * 1024
const metal_step = Ref(0)
const metal_results = Dict{Symbol,Any}()
const metal2_results = Dict{Symbol,Any}()
const cpu_step = Ref(0)
const cpu_results = Dict{Symbol,Any}()
const gl_results = Dict{Symbol,Any}()
const deadline = time() + 20

MiniFB.frame(w::Window) = begin
  time() > deadline && (close(w); return Drawn())

  if w === w_metal
    metal_step[] += 1
    step = metal_step[]
    w.wake = 0.05

    if step == 1
      out = drawing(w) do canvas, size
        SK.Skia.sk_canvas_clear(canvas, 0xffff8000)
        rectangle(canvas, 20, 20, 40, 40, background=RGB(BLUE[1:3] ./ 255...))
      end
      g = SK.gpus[objectid(w)]
      metal_results[:is_metal] = is_metal_window(w)
      metal_results[:backend] = g.backend
      metal_results[:glfw_empty] = isempty(w.glfw)
      if MiniFB.backend_name() === :glfw
        metal_results[:client_api] = GLFW.GetWindowAttrib(w.glfw[1], GLFW.CLIENT_API)
        metal_results[:nsgl_ctx] = glfw_nsgl_context(w.glfw[1])
      end
      metal_results[:size1] = g.size
      metal_results[:out1] = out
      metal_results[:px_bg1] = read_metal_px(w, 150, 100)
      metal_results[:px_sq1] = read_metal_px(w, 40, 40)
      metal_results[:opaque_false] = set_opaque!(w, false)
      metal_results[:opaque_true] = set_opaque!(w, true)
      metal_results[:orig_cache_limit] = SK.gpu_cache_limit(w)
      SK.set_gpu_cache_limit!(w, CUSTOM_CACHE_LIMIT)
      MiniFB.stale!(w)
      return out
    elseif step == 2
      # Partial dirty-rect update
      drawing(w; dirty=[(180.0, 20.0, 40.0, 40.0)]) do canvas, size
        rectangle(canvas, 180, 20, 40, 40, background=RGB(GREEN[1:3] ./ 255...))
      end
      metal_results[:dirty_blue] = read_metal_px(w, 40, 40)
      metal_results[:dirty_green] = read_metal_px(w, 200, 40)

      # GPU scroll-blit: shift (0, 0, 100, 160) down by dy = 40, repainting exposed top strip orange
      out = drawing(w; dirty=[(0.0, 0.0, 100.0, 40.0)], scroll_blit=(0.0, 0.0, 100.0, 160.0, 0.0, 40.0)) do canvas, size
        rectangle(canvas, 0, 0, 100, 40, background=RGB(ORANGE[1:3] ./ 255...))
      end
      metal_results[:blit_top] = read_metal_px(w, 40, 25)
      metal_results[:blit_shifted] = read_metal_px(w, 40, 80)
      metal_results[:blit_green] = read_metal_px(w, 200, 40)

      # Resize window for step 3+
      w.size = Vec2{px}(360px, 240px)
      MiniFB.stale!(w)
      return out
    else
      out = drawing(w) do canvas, size
        SK.Skia.sk_canvas_clear(canvas, 0xffd228b4) # MAGENTA (210, 40, 180)
        rectangle(canvas, 300, 180, 40, 40, background=RGB(WHITE[1:3] ./ 255...))
      end
      g = SK.gpus[objectid(w)]
      if round(Int, w.size[1].value) == 360 && round(Int, w.size[2].value) == 240
        metal_results[:size2] = g.size
        metal_results[:resized_bg] = read_metal_px(w, 100, 100)
        metal_results[:resized_sq] = read_metal_px(w, 320, 200)
        close(w)
      else
        MiniFB.stale!(w)
      end
      return out
    end
  elseif w === w_metal2
    out = drawing(w) do canvas, size
      SK.Skia.sk_canvas_clear(canvas, 0xffff8000)
    end
    metal2_results[:is_metal] = is_metal_window(w)
    metal2_results[:cache_limit] = SK.gpu_cache_limit(w)
    SK.set_gpu_cache_limit!(w, metal_results[:orig_cache_limit])
    close(w)
    return out
  elseif w === w_cpu
    cpu_step[] += 1
    step = cpu_step[]
    w.wake = 0.05

    if step == 1
      # Raw Matrix{RGBA{N0f8}} (column-major): top-left red, bottom-right cyan
      mat = fill(RGBA{N0f8}(CYAN[1] / 255, CYAN[2] / 255, CYAN[3] / 255, 1), 160, 240)
      mat[1:80, 1:120] .= RGBA{N0f8}(RED[1] / 255, RED[2] / 255, RED[3] / 255, 1)
      cpu_results[:is_metal] = is_metal_window(w)
      MiniFB.stale!(w)
      return mat
    elseif step == 2
      # Inspect what redraw() presented from step 1's Matrix{RGBA{N0f8}}
      cpu_results[:mat_tl] = read_metal_px(w, 40, 40)
      cpu_results[:mat_tr] = read_metal_px(w, 200, 40)
      cpu_results[:mat_bl] = read_metal_px(w, 40, 120)
      cpu_results[:mat_br] = read_metal_px(w, 200, 120)

      # Now present a CPU SkiaFrame
      SK.use_gpu[] = false
      out = drawing(w) do canvas, size
        SK.Skia.sk_canvas_clear(canvas, 0xff6e28be) # PURPLE (110, 40, 190)
        rectangle(canvas, 140, 60, 60, 60, background=RGB(YELLOW[1:3] ./ 255...))
      end
      SK.use_gpu[] = true
      cpu_results[:skia_is_frame] = out isa MiniFB.SkiaFrame
      MiniFB.stale!(w)
      return out
    else
      # Inspect what redraw() presented from step 2's SkiaFrame
      cpu_results[:skia_bg] = read_metal_px(w, 40, 40)
      cpu_results[:skia_sq] = read_metal_px(w, 170, 90)
      close(w)
      return Drawn()
    end
  elseif w === w_gl
    out = drawing(w) do canvas, size
      SK.Skia.sk_canvas_clear(canvas, 0xffff8000)
      rectangle(canvas, 20, 20, 40, 40, background=RGB(BLUE[1:3] ./ 255...))
    end
    g = SK.gpus[objectid(w)]
    gl_results[:is_metal] = is_metal_window(w)
    gl_results[:backend] = g.backend
    gl_results[:nsgl_ctx] = glfw_nsgl_context(w.glfw[1])
    gl_results[:opaque_ret] = set_opaque!(w, false)
    gl_results[:is_metal_ctx] = SK.is_metal_context(g.context)
    gl_results[:offscreen_ctx_after_check] = MB.cached_offscreen_ctx[]
    gl_results[:gl_cache_limit] = SK.gpu_cache_limit(g.context)
    gl_results[:offscreen_ctx_after_limit] = MB.cached_offscreen_ctx[]
    gl_results[:px_bg] = read_gl_px(w, 150, 100)
    gl_results[:px_sq] = read_gl_px(w, 40, 40)
    close(w)
    return out
  end
  Drawn()
end

if Sys.isapple() && metal_available()
  # Exercise Metal windows and GL fallback before calling metal_offscreen_context()
  # so we can assert is_metal_context(gl_ctx) never lazily initializes cached_offscreen_ctx.
  open(w_metal)
  open(w_metal2)

  @testset "Metal window creation, zero OpenGL context, opaque toggle" begin
    @test metal_results[:is_metal] === true
    @test metal_results[:backend] === :metal
    if MiniFB.backend_name() === :glfw
      @test metal_results[:client_api] == Int(GLFW.NO_API)
      @test metal_results[:nsgl_ctx] == C_NULL
    else
      @test metal_results[:glfw_empty] === true
    end
    @test metal_results[:out1] isa Drawn
    @test metal_results[:px_bg1] == ORANGE
    @test metal_results[:px_sq1] == BLUE
    @test metal_results[:opaque_false] === true
    @test metal_results[:opaque_true] === true
    @test isempty(MiniFB.metal_windows)
    @test isempty(SK.gpus)
  end

  @testset "Second Metal window preserves custom cache limit on shared context" begin
    @test metal2_results[:is_metal] === true
    @test metal2_results[:cache_limit] == CUSTOM_CACHE_LIMIT
  end

  @testset "Metal retained dirty-rect update and GPU scroll_blit" begin
    @test metal_results[:dirty_blue] == BLUE
    @test metal_results[:dirty_green] == GREEN
    @test metal_results[:blit_top] == ORANGE
    @test metal_results[:blit_shifted] == BLUE
    @test metal_results[:blit_green] == GREEN
  end

  @testset "Metal window resize updates GPU surface size and renders cleanly" begin
    @test haskey(metal_results, :size2)
    @test metal_results[:size2] != metal_results[:size1]
    @test metal_results[:size2][1] > metal_results[:size1][1]
    @test metal_results[:size2][2] > metal_results[:size1][2]
    @test metal_results[:resized_bg] == MAGENTA
    @test metal_results[:resized_sq] == WHITE
  end

  open(w_cpu)

  @testset "Metal window presents raw Matrix{RGBA{N0f8}} and CPU SkiaFrame" begin
    @test cpu_results[:is_metal] === true
    @test cpu_results[:mat_tl] == RED
    @test cpu_results[:mat_tr] == CYAN
    @test cpu_results[:mat_bl] == CYAN
    @test cpu_results[:mat_br] == CYAN
    @test cpu_results[:skia_is_frame] === true
    @test cpu_results[:skia_bg] == PURPLE
    @test cpu_results[:skia_sq] == YELLOW
    @test isempty(MiniFB.metal_windows)
    @test isempty(SK.gpus)
  end

  if MiniFB.backend_name() === :glfw
    MiniFB.use_metal[] = false
    try
      open(w_gl)
    finally
      MiniFB.use_metal[] = true
    end

    @testset "use_metal[] = false opens clean OpenGL fallback window" begin
      @test gl_results[:is_metal] === false
      @test gl_results[:backend] === :gl
      @test gl_results[:nsgl_ctx] != C_NULL
      @test gl_results[:opaque_ret] === false
      @test gl_results[:is_metal_ctx] === false
      @test gl_results[:offscreen_ctx_after_check] == C_NULL
      @test gl_results[:gl_cache_limit] > 0
      @test gl_results[:offscreen_ctx_after_limit] == C_NULL
      @test gl_results[:px_bg] == ORANGE
      @test gl_results[:px_sq] == BLUE
      @test isempty(MiniFB.metal_windows)
      @test isempty(SK.gpus)
    end
  end

  @testset "skia.jl Metal forwarding helpers" begin
    @test metal_available()
    @test metal_device() != C_NULL
    @test metal_queue() != C_NULL
    @test metal_window_context() != C_NULL
    @test metal_offscreen_context() != C_NULL
    buf = zeros(UInt8, 4 * 4 * 4)
    ok = with_metal_surface(4, 4; srgb=true) do off
      SK.Skia.sk_canvas_clear(off.canvas, 0xff2040e0)
      metal_offscreen_read!(off, buf; premul=false)
    end
    @test ok === true
    @test (Int(buf[1]), Int(buf[2]), Int(buf[3]), Int(buf[4])) == (32, 64, 224, 255)
  end
end
