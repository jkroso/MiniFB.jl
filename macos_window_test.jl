# Comprehensive end-to-end tests for the native macOS AppKit + Metal MiniFB backend.
# Run with `KIP_FROZEN=1 julia -O0 --threads=4 --project=/Users/jake/Desktop/JuliaLang/Ladder macos_window_test.jl`.
@use Test: @test, @testset, @test_logs
@use "./main" => MiniFB
@use "./main" Window AbstractWindow Drawn Keys KeyPress KeyRelease MouseMove Typed Cursor Screen
@use "./main" virtual_screen screens primary_screen native_handle is_focused front!
@use "./main" clipboard clipboard! lock_cursor! set_cursor_pos! cmd_sides scrolled_by_wheel
@use "./main" set_ime_rect! on_focus! on_closing! framebuffer_size set_opaque! is_metal_window backend_name
@use "./skia" => SK
@use "./skia" drawing rectangle
@use "./metal_bridge" => MB
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGB, RGBA, N0f8
@use GLFW

const ORANGE = (255, 128, 0, 255)
const BLUE   = (32, 64, 224, 255)
const GREEN  = (32, 200, 64, 255)
const RED    = (230, 30, 40, 255)
const CYAN   = (30, 210, 220, 255)
const PURPLE = (110, 40, 190, 255)
const YELLOW = (240, 220, 30, 255)

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)

read_metal_px(w::AbstractWindow, x::Real, y::Real) = begin
  fb_w, _ = framebuffer_size(w)
  s = fb_w / w.size[1].value
  MB.window_read_pixel(MiniFB.metal_windows[objectid(w)], round(Int, x * s), round(Int, y * s))
end

if Sys.isapple() && backend_name() === :macos
  @testset "backend selection and zero GLFW initialization" begin
    @test backend_name() === :macos
    @test MiniFB.GLFWBackend.GLFW.is_initialized() === false
    @test !isempty(screens())
    ps = primary_screen()
    @test ps.size[1].value > 0 && ps.size[2].value > 0
    @test ps.content_scale[1] >= 1f0

    vs = virtual_screen()
    @test vs.size == Vec2{px}(1920px, 1080px)
    @test vs.position == Vec2{px}(0px, 0px)
    @test vs.content_scale == Vec2{Float32}(2f0, 2f0)
    @test vs.name == "virtual"
    @test scrolled_by_wheel() === false
  end

  @testset "clipboard round-trip (preserving original contents)" begin
    w_clip = Window(title="clip", size=Vec2{px}(100px, 100px))
    orig = clipboard(w_clip)
    try
      sample = "MiniFB macos.jl clipboard — héllo 🚀 日本語"
      clipboard!(w_clip, sample)
      @test clipboard(w_clip) == sample
      clipboard!(w_clip, "")
      @test clipboard(w_clip) == ""
    finally
      clipboard!(w_clip, orig)
    end
  end

  @testset "symbol cursors, aliases, and custom RGBA cursor" begin
    for sym in (:arrow, :ibeam, :crosshair, :hand, :ew_resize, :ns_resize,
                :nwse_resize, :nesw_resize, :resize_all, :not_allowed,
                :pointer, :grab, :grabbing, :resize_x, :ew, :resize_y, :ns, :move)
      c = Cursor(sym)
      @test c.handle isa Ptr{Cvoid} && c.handle != C_NULL
      @test c.shape in MiniFB.STANDARD_CURSORS
    end
    @test Cursor(:pointer).shape === :hand
    @test Cursor(:resize_x).shape === :ew_resize
    @test Cursor(:resize_y).shape === :ns_resize
    @test Cursor(:move).shape === :resize_all

    img = fill(RGBA{N0f8}(1, 0, 0, 1), 16, 16)
    cc = Cursor(img, Vec2{px}(4px, 4px))
    @test cc.shape === nothing
    @test cc.handle isa Ptr{Cvoid} && cc.handle != C_NULL

    # A window takes a cursor, a symbol, or a shape from GLFW
    w = Window(title="cursors")
    for (cursor, shape) in ((Cursor(:hand), :hand), (:pointer, :hand), (GLFW.IBEAM_CURSOR, :ibeam), (GLFW.HAND_CURSOR, :hand))
      w.cursor = cursor
      @test w.cursor.shape === shape
    end
  end

  @testset "native macOS event dispatch (keymap, UTF-8 typed, scroll, pinch, swipe, file drop)" begin
    MacOS = MiniFB.MacOS
    mutable struct ProbeWin <: AbstractWindow
      handle::Ptr{Cvoid}
      glfw::Vector
      title::String
      size::Vec2{px}
      position::Vec2{px}
      mouse::Vec2{px}
      keys::Keys
      animating::Bool
      wake::Float64
      cursor::Cursor
      screen::Screen
      focus::Any
      ui::Any
      log::Vector{Any}
      ProbeWin() = new(Ptr{Cvoid}(UInt(0x1234)), [], "probe", Vec2{px}(200px, 150px), Vec2{px}(0px, 0px),
                       Vec2{px}(0px, 0px), Keys(0), false, 0.0, MiniFB.default_cursor[], virtual_screen(),
                       nothing, nothing, Any[])
    end
    MiniFB.onkey(w::ProbeWin, e) = push!(w.log, (:key, e))
    MiniFB.ontype(w::ProbeWin, e::Typed) = push!(w.log, (:typed, e.char))
    MiniFB.onscroll(w::ProbeWin, d) = push!(w.log, (:scroll, d, scrolled_by_wheel()))
    MiniFB.onpinch(w::ProbeWin, s) = push!(w.log, (:pinch, s))
    MiniFB.onfiledrop(w::ProbeWin, paths) = push!(w.log, (:drop, paths))

    pw = ProbeWin()
    MacOS.handle_to_window[pw.handle] = pw
    try
      # Key press, repeat, release + unmapped keycode (0xFF) with Shift mod
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_KEY, UInt32(0), pw.handle, Int32(0x00), Int32(1), 0.0, 0.0), "")
      @test Keys.a in pw.keys
      @test pw.log[end] == (:key, KeyPress{Keys.a}(0x00, false, pw))

      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_KEY, UInt32(0), pw.handle, Int32(0x00), Int32(2), 0.0, 0.0), "")
      @test pw.log[end] == (:key, KeyPress{Keys.a}(0x00, true, pw))

      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_KEY, UInt32(0), pw.handle, Int32(0x00), Int32(0), 0.0, 0.0), "")
      @test !(Keys.a in pw.keys)
      @test pw.log[end] == (:key, KeyRelease{Keys.a}(0x00, pw))

      # Backspace (0x33) vs ForwardDelete (0x75) vs End (0x77)
      @test MacOS.MAC_KEYMAP[Int32(0x33)] == Keys.backspace
      @test MacOS.MAC_KEYMAP[Int32(0x75)] == Keys.delete
      @test MacOS.MAC_KEYMAP[Int32(0x77)] == Keys._end

      # Unmapped key syncs modifiers without throwing
      n_before = length(pw.log)
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_KEY, MacOS.MAC_MOD_SHIFT, pw.handle, Int32(0xFF), Int32(1), 0.0, 0.0), "")
      @test Keys.shft in pw.keys
      @test length(pw.log) == n_before

      # Multi-char UTF-8 + emoji typed event splits cleanly per Char
      empty!(pw.log)
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_TYPED, UInt32(0), pw.handle, Int32(0), Int32(0), 0.0, 0.0), "é😀")
      @test pw.log == [(:typed, 'é'), (:typed, '😀')]

      # Scroll wheel (a=0) vs trackpad precise scroll (a=1)
      empty!(pw.log)
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_SCROLL, UInt32(0), pw.handle, Int32(0), Int32(0), 0.0, -3.0), "")
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_SCROLL, UInt32(0), pw.handle, Int32(1), Int32(0), 1.5, 2.5), "")
      @test pw.log == [(:scroll, Vec2{px}(0px, -3px), true), (:scroll, Vec2{px}(1.5px, 2.5px), false)]
      @test scrolled_by_wheel() === false

      # Pinch & swipe & file drop
      empty!(pw.log)
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_PINCH, UInt32(0), pw.handle, Int32(0), Int32(0), 1.25, 0.0), "")
      @test pw.log[1] == (:pinch, 1.25)

      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_SWIPE, UInt32(0), pw.handle, Int32(0), Int32(0), 1.0, 0.0), "")
      @test pw.log[2] == (:key, KeyPress{Keys.mouse_back}(0, pw))
      @test pw.log[3] == (:key, KeyRelease{Keys.mouse_back}(0, pw))

      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_SWIPE, UInt32(0), pw.handle, Int32(0), Int32(0), -1.0, 0.0), "")
      @test pw.log[4] == (:key, KeyPress{Keys.mouse_forward}(0, pw))
      @test pw.log[5] == (:key, KeyRelease{Keys.mouse_forward}(0, pw))

      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_FILE_DROP, UInt32(0), pw.handle, Int32(0), Int32(2), 0.0, 0.0), "/tmp/a.txt\0/tmp/b.md")
      @test pw.log[6] == (:drop, ["/tmp/a.txt", "/tmp/b.md"])

      # A window that loses the keyboard gets no key-up, so its keys come up then. A mouse button stays down
      empty!(pw.log)
      pw.keys = Keys.cmd|Keys.n|Keys.mouse_left
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_FOCUS, UInt32(0), pw.handle, Int32(0), Int32(0), 0.0, 0.0), "")
      @test pw.keys == Keys.mouse_left
      @test length(pw.log) == 2
      @test any(e -> e[2] isa KeyRelease{Keys.n}, pw.log) && any(e -> e[2] isa KeyRelease{Keys.cmd}, pw.log)
      # A window that gets the keyboard is drawn again, so what it shows for that can change
      delete!(MiniFB.stale, objectid(pw))
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_FOCUS, UInt32(0), pw.handle, Int32(1), Int32(0), 0.0, 0.0), "")
      @test objectid(pw) in MiniFB.stale
      delete!(MiniFB.stale, objectid(pw))
      @test pw.keys == Keys.mouse_left && length(pw.log) == 2
      pw.keys = Keys(0)

      # Closing window ignores subsequent events and does not fire on_closing! twice
      empty!(pw.log)
      close_calls = Ref(0)
      on_closing!(pw, () -> (close_calls[] += 1; true))
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_CLOSE_REQUEST, UInt32(0), pw.handle, Int32(0), Int32(0), 0.0, 0.0), "")
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_CLOSE_REQUEST, UInt32(0), pw.handle, Int32(0), Int32(0), 0.0, 0.0), "")
      MacOS.dispatch_event!(MacOS.MacEvent(MacOS.MAC_EVT_TYPED, UInt32(0), pw.handle, Int32(0), Int32(0), 0.0, 0.0), "x")
      @test close_calls[] == 1
      @test isempty(pw.log)
      delete!(MacOS.closing_windows, objectid(pw))
      MiniFB.clear_window_callbacks!(pw)

      # Drag handler accepts Julia functions and swallows errors safely via trampolines
      MiniFB.set_drag_handler!((win, sender) -> UInt64(1), (win, sender) -> true)
      @test MacOS.drag_enter_trampoline(C_NULL, C_NULL) == UInt64(1)
      @test MacOS.drag_drop_trampoline(C_NULL, C_NULL) === true
      MiniFB.set_drag_handler!((win, sender) -> error("boom"), (win, sender) -> error("boom"))
      @test (@test_logs (:error, r"drag enter") MacOS.drag_enter_trampoline(C_NULL, C_NULL)) == UInt64(0)
      @test (@test_logs (:error, r"drag drop") MacOS.drag_drop_trampoline(C_NULL, C_NULL)) === false
      MiniFB.set_drag_handler!(nothing, nothing)
      @test MacOS.drag_enter_fn[] === nothing && MacOS.drag_drop_fn[] === nothing
    finally
      delete!(MacOS.handle_to_window, pw.handle)
    end
  end

  # --- Live native macOS window tests ----------------------------------------
  objc(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)
  msg(obj, name) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name))
  msg(obj, name, arg) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name), arg)
  nsstring(s) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Cstring), objc("NSString"), sel("stringWithUTF8String:"), s)

  # A pasteboard of its own, so the test leaves the user's clipboard alone
  const board = msg(msg(objc("NSPasteboard"), "pasteboardWithUniqueName"), "retain")
  drag_board(::Ptr{Cvoid}, ::Ptr{Cvoid})::Ptr{Cvoid} = board
  drag_place(::Ptr{Cvoid}, ::Ptr{Cvoid})::NTuple{2,Float64} = (10.0, 10.0)

  "Drop `paths` on window `w`, by telling its view what macOS tells it"
  drop!(w, paths) = begin
    urls = msg(objc("NSMutableArray"), "array")
    foreach(p -> msg(urls, "addObject:", msg(objc("NSURL"), "fileURLWithPath:", nsstring(p))), paths)
    msg(board, "clearContents")
    msg(board, "writeObjects:", urls)
    class = objc("MiniFBTestDrag")
    if class == C_NULL
      class = ccall(:objc_allocateClassPair, Ptr{Cvoid}, (Ptr{Cvoid}, Cstring, Csize_t), objc("NSObject"), "MiniFBTestDrag", 0)
      ccall(:class_addMethod, Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel("draggingPasteboard"),
            @cfunction(drag_board, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid})), "@@:")
      ccall(:class_addMethod, Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel("draggingLocation"),
            @cfunction(drag_place, NTuple{2,Float64}, (Ptr{Cvoid}, Ptr{Cvoid})), "{CGPoint=dd}@:")
      ccall(:objc_registerClassPair, Cvoid, (Ptr{Cvoid},), class)
    end
    view = msg(native_handle(w), "contentView")
    ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), view, sel("performDragOperation:"), msg(msg(class, "alloc"), "init"))
  end

  const w_drop = Window(title="native macos drop", size=Vec2{px}(200px, 140px), position=Vec2{px}(220px, 220px))
  # About 140 KB of paths, and then one that follows them
  const PHOTOS = ["/tmp/photos/$(lpad(i, 5, '0'))-$('x'^70).jpg" for i in 1:1500]
  const drops = Vector{String}[]
  MiniFB.onfiledrop(::Window, paths) = push!(drops, paths)

  const w_main = Window(title="native macos main", size=Vec2{px}(300px, 200px), position=Vec2{px}(100px, 100px))
  const w_cpu  = Window(title="native macos cpu",  size=Vec2{px}(240px, 160px), position=Vec2{px}(140px, 140px))
  const w_anim = Window(title="native macos anim", size=Vec2{px}(200px, 140px), position=Vec2{px}(180px, 180px))

  const main_step = Ref(0)
  const main_res = Dict{Symbol,Any}()
  const close_veto_calls = Ref(0)
  const focus_events = Bool[]
  const cpu_step = Ref(0)
  const cpu_res = Dict{Symbol,Any}()
  const anim_frames = Ref(0)
  const anim_t0 = Ref(0.0)
  const anim_elapsed = Ref(0.0)
  const deadline = time() + 20.0

  on_focus!(w_main, front -> push!(focus_events, front))
  on_closing!(w_main, () -> begin
    close_veto_calls[] += 1
    close_veto_calls[] >= 2   # veto first close request, allow second
  end)

  trigger_user_close!(w::AbstractWindow) = begin
    ns = native_handle(w)
    del = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), ns, sel("delegate"))
    ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), del, sel("windowShouldClose:"), ns)
  end

  MiniFB.frame(w::Window) = begin
    time() > deadline && (close(w); return Drawn())

    if w === w_drop
      isempty(drops) && (drop!(w, PHOTOS); drop!(w, ["/tmp/last.txt"]); MiniFB.drain_events!())
      close(w)
      return Drawn()
    elseif w === w_main
      main_step[] += 1
      step = main_step[]
      w.wake = 0.05

      if step == 1
        out = drawing(w) do canvas, size
          SK.Skia.sk_canvas_clear(canvas, 0xffff8000)
          rectangle(canvas, 20, 20, 40, 40, background=RGB(BLUE[1:3] ./ 255...))
        end
        g = SK.gpus[objectid(w)]
        main_res[:isopen] = isopen(w)
        main_res[:native_handle] = native_handle(w)
        main_res[:glfw_empty] = isempty(w.glfw)
        main_res[:is_metal] = is_metal_window(w)
        main_res[:gpu_backend] = g.backend
        main_res[:fb1] = framebuffer_size(w)
        main_res[:size1] = g.size
        main_res[:px_bg1] = read_metal_px(w, 150, 100)
        main_res[:px_sq1] = read_metal_px(w, 40, 40)
        main_res[:opaque_false] = set_opaque!(w, false)
        main_res[:opaque_true] = set_opaque!(w, true)

        # Cursors, IME rect, cmd_sides, position & size setters, front! & is_focused
        w.cursor = :ibeam
        main_res[:cursor_shape] = w.cursor.shape
        w.cursor = Cursor(fill(RGBA{N0f8}(0, 1, 0, 1), 16, 16), Vec2{px}(2px, 2px))
        main_res[:custom_cursor_ok] = w.cursor.handle != C_NULL
        set_ime_rect!(w, 30, 40, 2, 18)
        main_res[:cmd_sides] = cmd_sides(w)
        front!(w)
        main_res[:focused_type] = is_focused(w) isa Bool

        # Dispatch synthetic focus event to verify on_focus! callback wiring
        MiniFB.MacOS.dispatch_event!(
          MiniFB.MacOS.MacEvent(MiniFB.MacOS.MAC_EVT_FOCUS, UInt32(0), w.handle, Int32(1), Int32(0), 0.0, 0.0), "")
        MiniFB.MacOS.dispatch_event!(
          MiniFB.MacOS.MacEvent(MiniFB.MacOS.MAC_EVT_FOCUS, UInt32(0), w.handle, Int32(0), Int32(0), 0.0, 0.0), "")

        w.position = Vec2{px}(160px, 130px)
        main_res[:pos_set] = MiniFB.MacOS.get_pos(w.handle)

        # Retained dirty-rect update + GPU scroll_blit
        drawing(w; dirty=[(180.0, 20.0, 40.0, 40.0)]) do canvas, size
          rectangle(canvas, 180, 20, 40, 40, background=RGB(GREEN[1:3] ./ 255...))
        end
        main_res[:dirty_blue] = read_metal_px(w, 40, 40)
        main_res[:dirty_green] = read_metal_px(w, 200, 40)

        out = drawing(w; dirty=[(0.0, 0.0, 100.0, 40.0)], scroll_blit=(0.0, 0.0, 100.0, 160.0, 0.0, 40.0)) do canvas, size
          rectangle(canvas, 0, 0, 100, 40, background=RGB(ORANGE[1:3] ./ 255...))
        end
        main_res[:blit_top] = read_metal_px(w, 40, 25)
        main_res[:blit_shifted] = read_metal_px(w, 40, 80)
        main_res[:blit_green] = read_metal_px(w, 200, 40)

        # Resize window and proceed to step 2
        w.size = Vec2{px}(360px, 240px)
        MiniFB.stale!(w)
        return out
      elseif step == 2
        out = drawing(w) do canvas, size
          SK.Skia.sk_canvas_clear(canvas, 0xffff8000)
        end
        g = SK.gpus[objectid(w)]
        main_res[:size2] = g.size
        main_res[:wsize2] = (round(Int, w.size[1].value), round(Int, w.size[2].value))
        # First close request -> vetoed by on_closing! callback; window MUST stay open!
        trigger_user_close!(w)
        MiniFB.stale!(w)
        return out
      else
        # Reached step 3 only because step 2's close request was vetoed!
        main_res[:stayed_open_after_veto] = isopen(w)
        main_res[:veto_calls_before_second] = close_veto_calls[]
        # Second close request -> allowed by on_closing!; loop shuts window cleanly!
        trigger_user_close!(w)
        return Drawn()
      end
    elseif w === w_cpu
      cpu_step[] += 1
      step = cpu_step[]
      w.wake = 0.05
      if step == 1
        mat = fill(RGBA{N0f8}(CYAN[1] / 255, CYAN[2] / 255, CYAN[3] / 255, 1), 160, 240)
        mat[1:80, 1:120] .= RGBA{N0f8}(RED[1] / 255, RED[2] / 255, RED[3] / 255, 1)
        MiniFB.stale!(w)
        return mat
      elseif step == 2
        cpu_res[:mat_tl] = read_metal_px(w, 40, 40)
        cpu_res[:mat_br] = read_metal_px(w, 200, 120)
        SK.use_gpu[] = false
        out = drawing(w) do canvas, size
          SK.Skia.sk_canvas_clear(canvas, 0xff6e28be)
          rectangle(canvas, 140, 60, 60, 60, background=RGB(YELLOW[1:3] ./ 255...))
        end
        SK.use_gpu[] = true
        cpu_res[:skia_is_frame] = out isa MiniFB.SkiaFrame
        MiniFB.stale!(w)
        return out
      else
        cpu_res[:skia_bg] = read_metal_px(w, 40, 40)
        cpu_res[:skia_sq] = read_metal_px(w, 170, 90)
        close(w)
        return Drawn()
      end
    elseif w === w_anim
      if anim_frames[] == 0
        w.animating = true
        anim_t0[] = time()
      end
      anim_frames[] += 1
      out = drawing(w) do canvas, size
        SK.Skia.sk_canvas_clear(canvas, 0xff2040e0)
      end
      if anim_frames[] >= 4
        anim_elapsed[] = time() - anim_t0[]
        w.animating = false
        close(w)
      end
      return out
    end
    Drawn()
  end

  open(w_main)

  @testset "native macOS window lifecycle, Metal rendering, geometry, focus, and on_closing! veto" begin
    @test !isopen(w_main)
    @test main_res[:isopen] === true
    @test main_res[:native_handle] != C_NULL
    @test main_res[:glfw_empty] === true
    @test main_res[:is_metal] === true
    @test main_res[:gpu_backend] === :metal
    @test main_res[:fb1][1] > 0 && main_res[:fb1][2] > 0
    @test main_res[:px_bg1] == ORANGE
    @test main_res[:px_sq1] == BLUE
    @test main_res[:opaque_false] === true
    @test main_res[:opaque_true] === true
    @test main_res[:cursor_shape] === :ibeam
    @test main_res[:custom_cursor_ok] === true
    @test main_res[:cmd_sides] isa Tuple{Bool,Bool}
    @test main_res[:focused_type] === true
    @test main_res[:pos_set] == (160, 130)

    # Retained dirty-rect & GPU scroll-blit
    @test main_res[:dirty_blue] == BLUE
    @test main_res[:dirty_green] == GREEN
    @test main_res[:blit_top] == ORANGE
    @test main_res[:blit_shifted] == BLUE
    @test main_res[:blit_green] == GREEN

    # Resize updated w.size and GPU surface
    @test main_res[:wsize2] == (360, 240)
    @test main_res[:size2][1] > main_res[:size1][1]
    @test main_res[:size2][2] > main_res[:size1][2]

    # Focus callbacks fired and cleaned up on close
    @test true in focus_events && false in focus_events
    @test isempty(MiniFB.focus_callbacks)
    @test isempty(MiniFB.closing_callbacks)

    # on_closing! vetoed first close request and allowed second
    @test main_res[:stayed_open_after_veto] === true
    @test main_res[:veto_calls_before_second] == 1
    @test close_veto_calls[] == 2

    # Clean GPU/Metal teardown and still zero GLFW init
    @test isempty(MiniFB.metal_windows)
    @test isempty(SK.gpus)
    @test MiniFB.GLFWBackend.GLFW.is_initialized() === false
  end

  open(w_cpu)

  @testset "native macOS window presents raw Matrix{RGBA{N0f8}} and CPU SkiaFrame" begin
    @test cpu_res[:mat_tl] == RED
    @test cpu_res[:mat_br] == CYAN
    @test cpu_res[:skia_is_frame] === true
    @test cpu_res[:skia_bg] == PURPLE
    @test cpu_res[:skia_sq] == YELLOW
    @test isempty(MiniFB.metal_windows)
    @test isempty(SK.gpus)
  end

  open(w_anim)

  @testset "CADisplayLink animation renders >=3 frames in <150ms without busy-spinning" begin
    @test anim_frames[] >= 4
    @test anim_elapsed[] < 0.15
    @test MiniFB.MacOS.animating_active[] === false
  end

  open(w_drop)

  @testset "a drop of many files keeps every path" begin
    @test length(drops) == 2
    @test drops[1] == PHOTOS
    @test drops[2] == ["/tmp/last.txt"]
  end
end
