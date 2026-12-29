# Tests for the native macOS AppKit window & events bridge (`macos_window.mm`).
# Run with `KIP_FROZEN=1 julia -O0 --threads=4 --project=/Users/jake/Desktop/JuliaLang/Ladder macos_bridge_test.jl`.
@use Test: @test, @testset
@use Libdl
@use Skia
@use "./metal_bridge" => MB

const MAC_EVT_KEY           = Int32(1)
const MAC_EVT_TYPED         = Int32(2)
const MAC_EVT_MOUSE_MOVE    = Int32(3)
const MAC_EVT_MOUSE_BUTTON  = Int32(4)
const MAC_EVT_MOUSE_LEAVE   = Int32(5)
const MAC_EVT_SCROLL        = Int32(6)
const MAC_EVT_PINCH         = Int32(7)
const MAC_EVT_SWIPE         = Int32(8)
const MAC_EVT_RESIZE        = Int32(9)
const MAC_EVT_MOVE          = Int32(10)
const MAC_EVT_SCALE         = Int32(11)
const MAC_EVT_FOCUS         = Int32(12)
const MAC_EVT_CLOSE_REQUEST = Int32(13)
const MAC_EVT_FILE_DROP     = Int32(14)
const MAC_EVT_DISPLAY_LINK  = Int32(15)
const MAC_EVT_QUIT_REQUEST  = Int32(16)

struct MacEvent
  kind::Int32
  mods::UInt32
  window::Ptr{Cvoid}
  a::Int32
  b::Int32
  x::Float64
  y::Float64
end

struct MacScreenInfo
  x::Float64
  y::Float64
  w::Float64
  h::Float64
  work_x::Float64
  work_y::Float64
  work_w::Float64
  work_h::Float64
  scale::Float32
end

struct NSRange
  location::Csize_t
  length::Csize_t
end

@assert sizeof(MacEvent) == 40
@assert sizeof(MacScreenInfo) == 72

if Sys.isapple()
  const LIB_PATH = MB.library()
  @assert LIB_PATH !== nothing && isfile(LIB_PATH)
  const LIB = Libdl.dlopen(LIB_PATH)
  sym(name::Symbol) = Libdl.dlsym(LIB, name)

  const fn_init = sym(:minifb_macos_init)
  const fn_terminate = sym(:minifb_macos_terminate)
  const fn_wait_events = sym(:minifb_macos_wait_events)
  const fn_poll_events = sym(:minifb_macos_poll_events)
  const fn_wake = sym(:minifb_macos_wake)
  const fn_next_event = sym(:minifb_macos_next_event)
  const fn_set_animating = sym(:minifb_macos_set_animating)

  const fn_win_create = sym(:minifb_macos_window_create)
  const fn_win_show = sym(:minifb_macos_window_show)
  const fn_win_destroy = sym(:minifb_macos_window_destroy)
  const fn_win_nswindow = sym(:minifb_macos_window_nswindow)
  const fn_win_set_title = sym(:minifb_macos_window_set_title)
  const fn_win_set_pos = sym(:minifb_macos_window_set_pos)
  const fn_win_get_pos = sym(:minifb_macos_window_get_pos)
  const fn_win_set_size = sym(:minifb_macos_window_set_size)
  const fn_win_get_size = sym(:minifb_macos_window_get_size)
  const fn_win_get_fb_size = sym(:minifb_macos_window_get_fb_size)
  const fn_win_get_scale = sym(:minifb_macos_window_get_scale)
  const fn_win_focus = sym(:minifb_macos_window_focus)
  const fn_win_is_focused = sym(:minifb_macos_window_is_focused)
  const fn_win_is_miniaturized = sym(:minifb_macos_window_is_miniaturized)
  const fn_win_restore = sym(:minifb_macos_window_restore)
  const fn_win_set_live_resize_cb = sym(:minifb_macos_window_set_live_resize_cb)
  const fn_win_set_ime_rect = sym(:minifb_macos_window_set_ime_rect)
  const fn_win_get_ime_screen_rect = sym(:minifb_macos_window_get_ime_screen_rect)
  const fn_win_get_cursor_pos = sym(:minifb_macos_window_get_cursor_pos)
  const fn_win_set_cursor_pos = sym(:minifb_macos_window_set_cursor_pos)
  const fn_win_lock_cursor = sym(:minifb_macos_window_lock_cursor)
  const fn_cmd_sides = sym(:minifb_macos_cmd_sides)
  const fn_win_register_drag_types = sym(:minifb_macos_window_register_drag_types)
  const fn_set_drag_callbacks = sym(:minifb_macos_set_drag_callbacks)

  const fn_clip_get = sym(:minifb_macos_clipboard_get)
  const fn_clip_set = sym(:minifb_macos_clipboard_set)

  const fn_cursor_standard = sym(:minifb_macos_cursor_standard)
  const fn_cursor_custom = sym(:minifb_macos_cursor_custom)
  const fn_cursor_destroy = sym(:minifb_macos_cursor_destroy)
  const fn_win_set_cursor = sym(:minifb_macos_window_set_cursor)

  const fn_screen_count = sym(:minifb_macos_screen_count)
  const fn_screen_info = sym(:minifb_macos_screen_info)

  sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
  objc_class(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)
  nsstring(s::AbstractString) = ccall(:objc_msgSend, Ptr{Cvoid},
    (Ptr{Cvoid}, Ptr{Cvoid}, Cstring), objc_class("NSString"), sel("stringWithUTF8String:"), s)

  function drain_events()
    evts = Tuple{MacEvent,String}[]
    evt = Ref{MacEvent}()
    buf = Vector{UInt8}(undef, 65536)
    len = Ref{Csize_t}(0)
    while GC.@preserve buf ccall(fn_next_event, Bool,
        (Ref{MacEvent}, Ptr{UInt8}, Csize_t, Ref{Csize_t}), evt, pointer(buf), Csize_t(length(buf)), len)
      n = min(Int(len[]), length(buf))
      txt = n > 0 ? String(buf[1:n]) : ""
      push!(evts, (evt[], txt))
    end
    evts
  end

  function get_clipboard()
    n = ccall(fn_clip_get, Int64, (Ptr{UInt8}, Csize_t), C_NULL, Csize_t(0))
    n <= 0 && return ""
    buf = Vector{UInt8}(undef, Int(n))
    n2 = GC.@preserve buf ccall(fn_clip_get, Int64, (Ptr{UInt8}, Csize_t), pointer(buf), Csize_t(length(buf)))
    String(buf[1:min(Int(n2), length(buf))])
  end

  set_clipboard(s::AbstractString) = ccall(fn_clip_set, Bool, (Cstring,), s)

  function get_size(mw)
    w, h = Ref{Cint}(0), Ref{Cint}(0)
    ccall(fn_win_get_size, Cvoid, (Ptr{Cvoid}, Ref{Cint}, Ref{Cint}), mw, w, h)
    (Int(w[]), Int(h[]))
  end

  function get_fb_size(mw)
    w, h = Ref{Cint}(0), Ref{Cint}(0)
    ccall(fn_win_get_fb_size, Cvoid, (Ptr{Cvoid}, Ref{Cint}, Ref{Cint}), mw, w, h)
    (Int(w[]), Int(h[]))
  end

  function get_pos(mw)
    x, y = Ref{Cint}(0), Ref{Cint}(0)
    ccall(fn_win_get_pos, Cvoid, (Ptr{Cvoid}, Ref{Cint}, Ref{Cint}), mw, x, y)
    (Int(x[]), Int(y[]))
  end

  function get_scale(mw)
    sx, sy = Ref{Cfloat}(0f0), Ref{Cfloat}(0f0)
    ccall(fn_win_get_scale, Cvoid, (Ptr{Cvoid}, Ref{Cfloat}, Ref{Cfloat}), mw, sx, sy)
    (Float32(sx[]), Float32(sy[]))
  end

  @testset "init and screen enumeration" begin
    @test ccall(fn_init, Bool, ()) === true
    # Idempotent init
    @test ccall(fn_init, Bool, ()) === true

    n = ccall(fn_screen_count, Cint, ())
    @test n >= 1

    info = Ref{MacScreenInfo}()
    name_buf = zeros(UInt8, 256)
    ok = GC.@preserve name_buf ccall(fn_screen_info, Bool,
      (Cint, Ref{MacScreenInfo}, Ptr{UInt8}, Csize_t), Cint(0), info, pointer(name_buf), Csize_t(length(name_buf)))
    @test ok === true
    s = info[]
    @test s.w > 0 && s.h > 0
    @test s.work_w > 0 && s.work_h > 0
    @test s.work_w <= s.w && s.work_h <= s.h
    @test s.scale >= 1f0
    name = GC.@preserve name_buf unsafe_string(pointer(name_buf))
    @test !isempty(name)

    # Out-of-bounds index returns false
    @test (ccall(fn_screen_info, Bool, (Cint, Ref{MacScreenInfo}, Ptr{UInt8}, Csize_t), Cint(-1), info, C_NULL, Csize_t(0)) === false)
    @test (ccall(fn_screen_info, Bool, (Cint, Ref{MacScreenInfo}, Ptr{UInt8}, Csize_t), Cint(n), info, C_NULL, Csize_t(0)) === false)
  end

  @testset "clipboard round-trip (preserving original contents)" begin
    orig = get_clipboard()
    try
      sample = "MiniFB native clipboard test — héllo 🚀 日本語"
      @test set_clipboard(sample) === true
      @test get_clipboard() == sample

      @test set_clipboard("") === true
      @test get_clipboard() == ""
    finally
      set_clipboard(orig)
    end
  end

  @testset "standard and custom cursors" begin
    mw = ccall(fn_win_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
               Cint(120), Cint(120), Cint(200), Cint(150), "cursor test", false)
    @test mw != C_NULL
    try
      for kind in 0:9
        c = ccall(fn_cursor_standard, Ptr{Cvoid}, (Cint,), Cint(kind))
        @test c != C_NULL
        ccall(fn_win_set_cursor, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), mw, c)
        ccall(fn_cursor_destroy, Cvoid, (Ptr{Cvoid},), c)
      end

      # Custom 16x16 RGBA cursor
      rgba = fill(UInt8(0xff), 16 * 16 * 4)
      cc = GC.@preserve rgba ccall(fn_cursor_custom, Ptr{Cvoid},
        (Ptr{UInt8}, Cint, Cint, Cint, Cint), pointer(rgba), Cint(16), Cint(16), Cint(4), Cint(4))
      @test cc != C_NULL
      ccall(fn_win_set_cursor, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), mw, cc)
      ccall(fn_win_set_cursor, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), mw, C_NULL)
      ccall(fn_cursor_destroy, Cvoid, (Ptr{Cvoid},), cc)
    finally
      ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw)
    end
  end

  @testset "window geometry, Metal integration, presentsWithTransaction, IME rect, and events" begin
    # Fetch primary screen height for exact IME coordinate check
    sinfo = Ref{MacScreenInfo}()
    ok_sinfo = ccall(fn_screen_info, Bool, (Cint, Ref{MacScreenInfo}, Ptr{UInt8}, Csize_t),
                     Cint(0), sinfo, C_NULL, Csize_t(0))
    @test ok_sinfo === true
    primary_h = sinfo[].h

    # Hidden window first
    mw_hidden = ccall(fn_win_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
                      Cint(120), Cint(120), Cint(220), Cint(160), "hidden test", false)
    @test mw_hidden != C_NULL
    @test ccall(fn_win_nswindow, Ptr{Cvoid}, (Ptr{Cvoid},), mw_hidden) != C_NULL
    @test get_size(mw_hidden) == (220, 160)
    ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw_hidden)

    # Visible window
    mw = ccall(fn_win_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
               Cint(140), Cint(120), Cint(300), Cint(200), "native macos test", true)
    @test mw != C_NULL
    try
      nswin = ccall(fn_win_nswindow, Ptr{Cvoid}, (Ptr{Cvoid},), mw)
      @test nswin != C_NULL

      ccall(fn_win_set_title, Cvoid, (Ptr{Cvoid}, Cstring), mw, "updated title")
      @test get_size(mw) == (300, 200)
      sx, sy = get_scale(mw)
      @test sx >= 1f0 && sy == sx
      fb_w, fb_h = get_fb_size(mw)
      @test fb_w == round(Int, 300 * sx)
      @test fb_h == round(Int, 200 * sy)

      # set_pos / get_pos
      drain_events()
      ccall(fn_win_set_pos, Cvoid, (Ptr{Cvoid}, Cint, Cint), mw, Cint(180), Cint(140))
      ccall(fn_poll_events, Cvoid, ())
      px_pos, py_pos = get_pos(mw)
      @test px_pos == 180 && py_pos == 140
      evts_move = drain_events()
      @test any(e -> e[1].kind == MAC_EVT_MOVE && e[1].window == mw && e[1].a == 180 && e[1].b == 140, evts_move)

      # set_size / get_size
      ccall(fn_win_set_size, Cvoid, (Ptr{Cvoid}, Cint, Cint), mw, Cint(340), Cint(240))
      ccall(fn_poll_events, Cvoid, ())
      @test get_size(mw) == (340, 240)
      evts_res = drain_events()
      @test any(e -> e[1].kind == MAC_EVT_RESIZE && e[1].window == mw && e[1].a == 340 && e[1].b == 240, evts_res)

      # Verify top-left stayed fixed across resize
      @test get_pos(mw) == (180, 140)

      # Miniaturized / focused / cursor pos / cmd sides queries don't crash
      @test ccall(fn_win_is_miniaturized, Bool, (Ptr{Cvoid},), mw) === false
      ccall(fn_win_restore, Cvoid, (Ptr{Cvoid},), mw)
      _ = ccall(fn_win_is_focused, Bool, (Ptr{Cvoid},), mw)
      cx, cy = Ref{Float64}(0.0), Ref{Float64}(0.0)
      ccall(fn_win_get_cursor_pos, Cvoid, (Ptr{Cvoid}, Ref{Float64}, Ref{Float64}), mw, cx, cy)
      @test isfinite(cx[]) && isfinite(cy[])
      lc, rc = Ref{Bool}(false), Ref{Bool}(false)
      ccall(fn_cmd_sides, Cvoid, (Ref{Bool}, Ref{Bool}), lc, rc)

      # IME caret rect -> AppKit screen coordinates via real firstRectForCharacterRange:
      wx, wy = get_pos(mw)
      ix, iy, iw, ih = 45.0, 62.0, 2.0, 18.0
      ccall(fn_win_set_ime_rect, Cvoid, (Ptr{Cvoid}, Float64, Float64, Float64, Float64), mw, ix, iy, iw, ih)
      rx, ry, rw, rh = Ref{Float64}(0.0), Ref{Float64}(0.0), Ref{Float64}(0.0), Ref{Float64}(0.0)
      @test ccall(fn_win_get_ime_screen_rect, Bool,
        (Ptr{Cvoid}, Ref{Float64}, Ref{Float64}, Ref{Float64}, Ref{Float64}), mw, rx, ry, rw, rh) === true
      @test isapprox(rx[], wx + ix; atol=1e-6)
      @test isapprox(ry[], primary_h - (wy + iy + ih); atol=1e-6)
      @test isapprox(rw[], iw; atol=1e-6)
      @test isapprox(rh[], ih; atol=1e-6)

      # Direct NSTextInputClient insertText: emits MAC_EVT_TYPED with UTF-8 text
      drain_events()
      view = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), nswin, sel("contentView"))
      @test view != C_NULL
      ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, NSRange),
            view, sel("insertText:replacementRange:"), nsstring("héllo 😀"), NSRange(typemax(Csize_t), 0))
      evts_typed = drain_events()
      @test any(e -> e[1].kind == MAC_EVT_TYPED && e[1].window == mw && e[2] == "héllo 😀", evts_typed)

      # Delegate windowShouldClose: returns NO and queues MAC_EVT_CLOSE_REQUEST
      del = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), nswin, sel("delegate"))
      @test del != C_NULL
      should_close = ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
                           del, sel("windowShouldClose:"), nswin)
      @test should_close === false
      evts_close = drain_events()
      @test any(e -> e[1].kind == MAC_EVT_CLOSE_REQUEST && e[1].window == mw, evts_close)

      # Metal integration directly on MiniFBView + presentsWithTransaction preserved across resize
      fb_w2, fb_h2 = get_fb_size(mw)
      metal_w = MB.window_create(nswin, fb_w2, fb_h2)
      @test metal_w != C_NULL
      try
        surf = MB.window_retained_surface(metal_w)
        @test surf != C_NULL
        canvas = Skia.sk_surface_get_canvas(surf)
        Skia.sk_canvas_clear(canvas, 0xff28a0e6) # ARGB: R=40, G=160, B=230, A=255
        @test MB.window_present(metal_w)
        @test MB.window_read_pixel(metal_w, 10, 10) == (40, 160, 230, 255)

        # Enable presentsWithTransaction, resize, verify layer keeps presentsWithTransaction == true
        MB.window_set_presents_with_transaction!(metal_w, true)
        layer = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), view, sel("layer"))
        @test layer != C_NULL
        @test ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}), layer, sel("presentsWithTransaction")) === true
        @test MB.window_resize(metal_w, fb_w2 + 20, fb_h2 + 20)
        @test ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}), layer, sel("presentsWithTransaction")) === true
        surf2 = MB.window_retained_surface(metal_w)
        Skia.sk_canvas_clear(Skia.sk_surface_get_canvas(surf2), 0xff10c030)
        @test MB.window_present(metal_w)
        @test MB.window_read_pixel(metal_w, 10, 10) == (16, 192, 48, 255)

        MB.window_set_presents_with_transaction!(metal_w, false)
        @test ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}), layer, sel("presentsWithTransaction")) === false
      finally
        MB.window_destroy(metal_w)
      end

      # Drag registration & callbacks API
      types = ["public.vcard"]
      ptrs = Base.unsafe_convert.(Cstring, types)
      GC.@preserve types ptrs ccall(fn_win_register_drag_types, Cvoid,
        (Ptr{Cvoid}, Ptr{Cstring}, Cint), mw, pointer(ptrs), Cint(length(ptrs)))
      ccall(fn_set_drag_callbacks, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), C_NULL, C_NULL)
      ccall(fn_win_set_live_resize_cb, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), mw, C_NULL)
    finally
      ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw)
    end
  end

  @testset "CADisplayLink emits MAC_EVT_DISPLAY_LINK, reattaches across destroy, and stops cleanly" begin
    mw1 = ccall(fn_win_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
                Cint(160), Cint(160), Cint(200), Cint(150), "display link test 1", true)
    mw2 = ccall(fn_win_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
                Cint(200), Cint(200), Cint(200), Cint(150), "display link test 2", true)
    @test mw1 != C_NULL && mw2 != C_NULL
    try
      ccall(fn_poll_events, Cvoid, ())
      drain_events()

      ccall(fn_set_animating, Cvoid, (Bool,), true)
      got_dl = false
      t0 = time()
      while time() - t0 < 0.1
        ccall(fn_wait_events, Cvoid, (Cdouble,), 0.05)
        evts = drain_events()
        if any(e -> e[1].kind == MAC_EVT_DISPLAY_LINK, evts)
          got_dl = true
          break
        end
      end
      @test got_dl === true

      # Destroy the hosting window (mw1) while animating; CADisplayLink must invalidate cleanly and reattach to mw2
      ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw1)
      mw1 = C_NULL
      ccall(fn_poll_events, Cvoid, ())
      drain_events()
      got_dl2 = false
      t1 = time()
      while time() - t1 < 0.1
        ccall(fn_wait_events, Cvoid, (Cdouble,), 0.05)
        evts = drain_events()
        if any(e -> e[1].kind == MAC_EVT_DISPLAY_LINK, evts)
          got_dl2 = true
          break
        end
      end
      @test got_dl2 === true

      # Disable animating and verify no further MAC_EVT_DISPLAY_LINK events arrive
      ccall(fn_set_animating, Cvoid, (Bool,), false)
      ccall(fn_poll_events, Cvoid, ())
      drain_events()
      ccall(fn_wait_events, Cvoid, (Cdouble,), 0.05)
      evts_after = drain_events()
      @test !any(e -> e[1].kind == MAC_EVT_DISPLAY_LINK, evts_after)
    finally
      ccall(fn_set_animating, Cvoid, (Bool,), false)
      mw1 != C_NULL && ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw1)
      mw2 != C_NULL && ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw2)
    end
  end

  @testset "wait_events takes input from macOS even when an event is queued already" begin
    # On macOS 12 and 13, the animation's clock queues a tick from its own thread while a
    # slow frame is drawn. Here a new size for the window is what's queued.
    mw = ccall(fn_win_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
               Cint(160), Cint(160), Cint(200), Cint(150), "queued event test", true)
    try
      ccall(fn_poll_events, Cvoid, ())
      drain_events()
      ccall(fn_win_set_size, Cvoid, (Ptr{Cvoid}, Cint, Cint), mw, Cint(220), Cint(170))
      nswin = ccall(fn_win_nswindow, Ptr{Cvoid}, (Ptr{Cvoid},), mw)
      app = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), objc_class("NSApplication"), sel("sharedApplication"))
      win_num = ccall(:objc_msgSend, Clong, (Ptr{Cvoid}, Ptr{Cvoid}), nswin, sel("windowNumber"))
      # NSEventTypeMouseMoved = 5
      ev = ccall(:objc_msgSend, Ptr{Cvoid},
        (Ptr{Cvoid}, Ptr{Cvoid}, Culong, NTuple{2,Float64}, Culong, Float64, Clong, Ptr{Cvoid}, Clong, Clong, Float32),
        objc_class("NSEvent"),
        sel("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:"),
        Culong(5), (51.0, 70.0), Culong(0), 0.0, win_num, C_NULL, 0, 0, 0f0)
      ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Bool), app, sel("postEvent:atStart:"), ev, false)
      t0 = time()
      ccall(fn_wait_events, Cvoid, (Cdouble,), 2.0)
      @test time() - t0 < 1   # it doesn't wait, since there's an event already
      evts = drain_events()
      @test any(e -> e[1].kind == MAC_EVT_RESIZE, evts)
      @test any(e -> e[1].kind == MAC_EVT_MOUSE_MOVE && (e[1].x, e[1].y) == (51.0, 100.0), evts)
    finally
      ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw)
    end
  end

  @testset "Cmd+<key> keyUp delivery and NaN timeout non-blocking wait_events" begin
    # NaN timeout must return immediately (non-blocking)
    ccall(fn_poll_events, Cvoid, ())
    drain_events()
    t_nan = time()
    ccall(fn_wait_events, Cvoid, (Cdouble,), NaN)
    @test time() - t_nan < 0.05

    # Synthetic Cmd+A keyUp posted to NSApp must be forwarded to keyWindow and emit MAC_EVT_KEY release
    mw = ccall(fn_win_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
               Cint(160), Cint(160), Cint(200), Cint(150), "cmd keyup test", true)
    @test mw != C_NULL
    try
      nswin = ccall(fn_win_nswindow, Ptr{Cvoid}, (Ptr{Cvoid},), mw)
      ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), nswin, sel("makeKeyWindow"))
      ccall(fn_poll_events, Cvoid, ())
      drain_events()
      app = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), objc_class("NSApplication"), sel("sharedApplication"))
      key_win = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), app, sel("keyWindow"))
      if key_win == nswin
        win_num = ccall(:objc_msgSend, Clong, (Ptr{Cvoid}, Ptr{Cvoid}), nswin, sel("windowNumber"))
        # NSEventTypeKeyUp = 11, NSEventModifierFlagCommand = 1 << 20, keyCode 0 = 'a'
        ev = ccall(:objc_msgSend, Ptr{Cvoid},
          (Ptr{Cvoid}, Ptr{Cvoid}, Culong, NTuple{2,Float64}, Culong, Float64, Clong, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Bool, Cushort),
          objc_class("NSEvent"),
          sel("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:"),
          Culong(11), (0.0, 0.0), Culong(1 << 20), 0.0, win_num, C_NULL, nsstring("a"), nsstring("a"), false, Cushort(0))
        @test ev != C_NULL
        ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Bool), app, sel("postEvent:atStart:"), ev, false)
        ccall(fn_poll_events, Cvoid, ())
        evts = drain_events()
        @test any(e -> e[1].kind == MAC_EVT_KEY && e[1].window == mw && e[1].a == 0 && e[1].b == 0 && (e[1].mods & UInt32(8)) != 0, evts)
      end
    finally
      ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw)
    end
  end

  @testset "the menu bar holds the keys that macOS looks for there" begin
    ask(obj, name) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name))
    number(obj, name) = ccall(:objc_msgSend, Int, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name))
    text(obj) = unsafe_string(Ptr{UInt8}(ask(obj, "UTF8String")))
    items(menu) = [ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Int), menu, sel("itemAtIndex:"), i)
                   for i in 0:number(menu, "numberOfItems")-1]
    # Each item with a key, as what it does => (its letter, the keys held with it)
    keys_of(menu) = Dict(unsafe_string(ccall(:sel_getName, Cstring, (Ptr{Cvoid},), ask(i, "action"))) =>
                         (text(ask(i, "keyEquivalent")), number(i, "keyEquivalentModifierMask"))
                         for i in items(menu) if text(ask(i, "keyEquivalent")) != "")
    ctrl, alt, cmd = 1 << 18, 1 << 19, 1 << 20

    # A window is up, since that's when macOS adds items of its own to the Window menu
    mw = ccall(fn_win_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
               Cint(160), Cint(160), Cint(200), Cint(150), "menu bar test", true)
    @test mw != C_NULL
    try
      ccall(fn_poll_events, Cvoid, ())
      app = ask(objc_class("NSApplication"), "sharedApplication")
      menus = map(i -> ask(i, "submenu"), items(ask(app, "mainMenu")))
      @test length(menus) == 2
      @test menus[2] == ask(app, "windowsMenu")
      in_app = keys_of(menus[1])
      @test in_app["terminate:"] == ("q", cmd)
      @test in_app["hide:"] == ("h", cmd)
      @test in_app["hideOtherApplications:"] == ("h", alt | cmd)
      in_window = keys_of(menus[2])
      @test in_window["performMiniaturize:"] == ("m", cmd)
      @test "toggleFullScreen:" in keys(in_window)
      # The items for window tabs would take ⌃Tab from the window
      @test !any(contains("Tab"), keys(in_window))
    finally
      ccall(fn_win_destroy, Cvoid, (Ptr{Cvoid},), mw)
      drain_events()
    end
  end

  @testset "cross-thread minifb_macos_wake() wakes GC-safe wait_events in <50ms" begin
    @assert Threads.nthreads() >= 2 "Run with --threads=4 to test cross-thread wake"
    ccall(fn_poll_events, Cvoid, ())
    drain_events()

    # Warm up worker thread task scheduling and GC.gc before timing
    fetch(Threads.@spawn (sleep(0.001); GC.gc(false); 1))

    t_wake = Ref(0.0)
    t_spawn = Threads.@spawn begin
      sleep(0.01)
      # Trigger a minor GC while main thread is blocked inside gc_safe wait_events
      GC.gc(false)
      t_wake[] = time()
      ccall(fn_wake, Cvoid, ())
    end

    t0 = time()
    @ccall gc_safe=true $fn_wait_events(5.0::Cdouble)::Cvoid
    t_done = time()
    wait(t_spawn)
    @test t_done - t_wake[] < 0.05
    @test t_done - t0 < 0.5
  end

  @testset "terminate cleans up cleanly" begin
    ccall(fn_terminate, Cvoid, ())
    @test isempty(drain_events())
  end
end
