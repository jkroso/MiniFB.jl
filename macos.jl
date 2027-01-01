# Native macOS AppKit + Metal backend for MiniFB.jl.
# Backed by `macos_window.mm` + `metal_bridge.mm` inside `libminifb_skia_metal.dylib`.
# No GLFW, and OpenGL only for a window that was made with `opengl=true`.
@use Libdl
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8
@use "./types"...
@use "./metal_bridge" => MetalBridge
@use "./gl" => GL
@use ModernGL: glViewport

# --- Plain-C ABI types (must match macos_window.mm byte-for-byte) ------------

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

const MAC_MOD_SHIFT    = UInt32(1) << 0
const MAC_MOD_CTRL     = UInt32(1) << 1
const MAC_MOD_OPT      = UInt32(1) << 2
const MAC_MOD_CMD      = UInt32(1) << 3
const MAC_MOD_CAPSLOCK = UInt32(1) << 4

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

struct MacSymbols
  init::Ptr{Cvoid}
  terminate::Ptr{Cvoid}
  wait_events::Ptr{Cvoid}
  poll_events::Ptr{Cvoid}
  wake::Ptr{Cvoid}
  next_event::Ptr{Cvoid}
  set_animating::Ptr{Cvoid}
  window_create::Ptr{Cvoid}
  window_show::Ptr{Cvoid}
  window_destroy::Ptr{Cvoid}
  window_nswindow::Ptr{Cvoid}
  window_gl_create::Ptr{Cvoid}
  window_gl_make_current::Ptr{Cvoid}
  window_gl_show::Ptr{Cvoid}
  window_set_title::Ptr{Cvoid}
  window_set_pos::Ptr{Cvoid}
  window_get_pos::Ptr{Cvoid}
  window_set_size::Ptr{Cvoid}
  window_get_size::Ptr{Cvoid}
  window_get_fb_size::Ptr{Cvoid}
  window_get_scale::Ptr{Cvoid}
  window_focus::Ptr{Cvoid}
  window_is_focused::Ptr{Cvoid}
  window_is_miniaturized::Ptr{Cvoid}
  window_restore::Ptr{Cvoid}
  window_set_resize_cb::Ptr{Cvoid}
  window_set_ime_rect::Ptr{Cvoid}
  window_get_ime_screen_rect::Ptr{Cvoid}
  window_get_cursor_pos::Ptr{Cvoid}
  window_set_cursor_pos::Ptr{Cvoid}
  window_lock_cursor::Ptr{Cvoid}
  cmd_sides::Ptr{Cvoid}
  window_register_drag_types::Ptr{Cvoid}
  set_drag_callbacks::Ptr{Cvoid}
  clipboard_get::Ptr{Cvoid}
  clipboard_set::Ptr{Cvoid}
  cursor_standard::Ptr{Cvoid}
  cursor_custom::Ptr{Cvoid}
  cursor_destroy::Ptr{Cvoid}
  window_set_cursor::Ptr{Cvoid}
  screen_count::Ptr{Cvoid}
  screen_info::Ptr{Cvoid}
end

const MAC_SYMBOL_NAMES = (
  :minifb_macos_init,
  :minifb_macos_terminate,
  :minifb_macos_wait_events,
  :minifb_macos_poll_events,
  :minifb_macos_wake,
  :minifb_macos_next_event,
  :minifb_macos_set_animating,
  :minifb_macos_window_create,
  :minifb_macos_window_show,
  :minifb_macos_window_destroy,
  :minifb_macos_window_nswindow,
  :minifb_macos_window_gl_create,
  :minifb_macos_window_gl_make_current,
  :minifb_macos_window_gl_show,
  :minifb_macos_window_set_title,
  :minifb_macos_window_set_pos,
  :minifb_macos_window_get_pos,
  :minifb_macos_window_set_size,
  :minifb_macos_window_get_size,
  :minifb_macos_window_get_fb_size,
  :minifb_macos_window_get_scale,
  :minifb_macos_window_focus,
  :minifb_macos_window_is_focused,
  :minifb_macos_window_is_miniaturized,
  :minifb_macos_window_restore,
  :minifb_macos_window_set_resize_cb,
  :minifb_macos_window_set_ime_rect,
  :minifb_macos_window_get_ime_screen_rect,
  :minifb_macos_window_get_cursor_pos,
  :minifb_macos_window_set_cursor_pos,
  :minifb_macos_window_lock_cursor,
  :minifb_macos_cmd_sides,
  :minifb_macos_window_register_drag_types,
  :minifb_macos_set_drag_callbacks,
  :minifb_macos_clipboard_get,
  :minifb_macos_clipboard_set,
  :minifb_macos_cursor_standard,
  :minifb_macos_cursor_custom,
  :minifb_macos_cursor_destroy,
  :minifb_macos_window_set_cursor,
  :minifb_macos_screen_count,
  :minifb_macos_screen_info,
)

# Verified against HIToolbox/Events.h (kVK_* virtual keycodes)
const MAC_KEYMAP = Dict{Int32,Keys}(
  # ANSI letters
  0x00 => Keys.a,
  0x01 => Keys.s,
  0x02 => Keys.d,
  0x03 => Keys.f,
  0x04 => Keys.h,
  0x05 => Keys.g,
  0x06 => Keys.z,
  0x07 => Keys.x,
  0x08 => Keys.c,
  0x09 => Keys.v,
  0x0B => Keys.b,
  0x0C => Keys.q,
  0x0D => Keys.w,
  0x0E => Keys.e,
  0x0F => Keys.r,
  0x10 => Keys.y,
  0x11 => Keys.t,
  0x1F => Keys.o,
  0x20 => Keys.u,
  0x22 => Keys.i,
  0x23 => Keys.p,
  0x25 => Keys.l,
  0x26 => Keys.j,
  0x28 => Keys.k,
  0x2D => Keys.n,
  0x2E => Keys.m,
  # ANSI digits & punctuation
  0x12 => getproperty(Keys, Symbol("1")),
  0x13 => getproperty(Keys, Symbol("2")),
  0x14 => getproperty(Keys, Symbol("3")),
  0x15 => getproperty(Keys, Symbol("4")),
  0x16 => getproperty(Keys, Symbol("6")),
  0x17 => getproperty(Keys, Symbol("5")),
  0x18 => Keys.equal,
  0x19 => getproperty(Keys, Symbol("9")),
  0x1A => getproperty(Keys, Symbol("7")),
  0x1B => Keys.minus,
  0x1C => getproperty(Keys, Symbol("8")),
  0x1D => getproperty(Keys, Symbol("0")),
  0x1E => Keys.right_bracket,
  0x21 => Keys.left_bracket,
  0x27 => Keys.apostrophe,
  0x29 => Keys.semicolon,
  0x2A => Keys.backslash,
  0x2B => Keys.comma,
  0x2C => Keys.slash,
  0x2F => Keys.period,
  0x32 => Keys.tilde,
  # ANSI keypad
  0x41 => Keys.period,
  0x43 => Keys.times,
  0x45 => Keys.plus,
  0x47 => Keys.clear,
  0x4B => Keys.slash,
  0x4C => Keys.enter,
  0x4E => Keys.minus,
  0x51 => Keys.equal,
  0x52 => Keys.num0,
  0x53 => Keys.num1,
  0x54 => Keys.num2,
  0x55 => Keys.num3,
  0x56 => Keys.num4,
  0x57 => Keys.num5,
  0x58 => Keys.num6,
  0x59 => Keys.num7,
  0x5B => Keys.num8,
  0x5C => Keys.num9,
  # Layout-independent keys
  0x24 => Keys.enter,
  0x30 => Keys.tab,
  0x31 => Keys.space,
  0x33 => Keys.backspace,      # kVK_Delete is Backspace on macOS
  0x35 => Keys.escape,
  0x36 => Keys.cmd,            # kVK_RightCommand
  0x37 => Keys.cmd,            # kVK_Command
  0x38 => Keys.shft,           # kVK_Shift
  0x39 => Keys.capslock,       # kVK_CapsLock
  0x3A => Keys.opt,            # kVK_Option
  0x3B => Keys.ctrl,           # kVK_Control
  0x3C => Keys.shft,           # kVK_RightShift
  0x3D => Keys.opt,            # kVK_RightOption
  0x3E => Keys.ctrl,           # kVK_RightControl
  0x3F => Keys.fn,             # kVK_Function
  0x40 => Keys.f17,
  0x4F => Keys.f18,
  0x50 => Keys.f19,
  0x5A => Keys.f20,
  0x60 => Keys.f5,
  0x61 => Keys.f6,
  0x62 => Keys.f7,
  0x63 => Keys.f3,
  0x64 => Keys.f8,
  0x65 => Keys.f9,
  0x67 => Keys.f11,
  0x69 => Keys.f13,
  0x6A => Keys.f16,
  0x6B => Keys.f14,
  0x6D => Keys.f10,
  0x6F => Keys.f12,
  0x71 => Keys.f15,
  0x72 => Keys.insert,         # kVK_Help
  0x73 => Keys.home,
  0x74 => Keys.pageup,
  0x75 => Keys.delete,         # kVK_ForwardDelete
  0x76 => Keys.f4,
  0x77 => Keys._end,
  0x78 => Keys.f2,
  0x79 => Keys.pagedown,
  0x7A => Keys.f1,
  0x7B => Keys.left,
  0x7C => Keys.right,
  0x7D => Keys.down,
  0x7E => Keys.up,
)

const MAC_MODIFIERS = (
  (MAC_MOD_SHIFT, Keys.shft),
  (MAC_MOD_CTRL, Keys.ctrl),
  (MAC_MOD_OPT, Keys.opt),
  (MAC_MOD_CMD, Keys.cmd),
)

const CURSOR_KIND = Dict{Symbol,Cint}(
  :arrow => Cint(0),
  :ibeam => Cint(1),
  :crosshair => Cint(2),
  :hand => Cint(3),
  :ew_resize => Cint(4),
  :ns_resize => Cint(5),
  :nwse_resize => Cint(6),
  :nesw_resize => Cint(7),
  :resize_all => Cint(8),
  :not_allowed => Cint(9),
)

# --- Runtime state (cleared in __init__) -------------------------------------

const cached = Ref{Union{Nothing,Tuple{String,Ptr{Cvoid},MacSymbols}}}(nothing)
const RESOLVE_LOCK = ReentrantLock()
const handle_to_window = Dict{Ptr{Cvoid},AbstractWindow}()
const closing_windows = Set{UInt}()
const last_scroll_by_wheel = Ref(false)
const quit_requested = Threads.Atomic{Bool}(false)
const animating_active = Ref(false)
const in_resize_cb = Ref(false)
const drag_enter_fn = Ref{Any}(nothing)
const drag_drop_fn = Ref{Any}(nothing)
const event_text_buf = Vector{UInt8}(undef, 65536)

function __init__()
  cached[] = nothing
  empty!(handle_to_window)
  empty!(closing_windows)
  last_scroll_by_wheel[] = false
  quit_requested[] = false
  animating_active[] = false
  in_resize_cb[] = false
  drag_enter_fn[] = nothing
  drag_drop_fn[] = nothing
  nothing
end

function resolve(path=MetalBridge.library())
  path === nothing && return nothing
  p = String(path)
  entry = cached[]
  entry !== nothing && entry[1] == p && return entry[3]
  lock(RESOLVE_LOCK) do
    entry = cached[]
    entry !== nothing && entry[1] == p && return entry[3]
    # Reuse MetalBridge's loaded handle if available, otherwise dlopen directly.
    mb = MetalBridge.cached[]
    lib = if mb !== nothing && mb[1] == p
      mb[2]
    else
      Libdl.dlopen_e(p)
    end
    lib == C_NULL && return nothing
    ptrs = map(name -> Libdl.dlsym_e(lib, name), MAC_SYMBOL_NAMES)
    if C_NULL in ptrs
      (mb === nothing || mb[2] != lib) && Libdl.dlclose(lib)
      return nothing
    end
    s = MacSymbols(ptrs...)
    cached[] = (p, lib, s)
    s
  end
end

available() = Sys.isapple() && MetalBridge.available() && resolve() !== nothing

# --- AppKit quit delegate (handles menu Quit / ⌘Q cleanly) -------------------

"GLFW's own answer to ⌘Q, once `answer_quit!` has taken its place. It asks GLFW's windows to close."
const glfw_should_terminate = Ref{Ptr{Cvoid}}(C_NULL)

app_should_terminate(delegate::Ptr{Cvoid}, cmd::Ptr{Cvoid}, app::Ptr{Cvoid})::UInt = begin
  try
    quit_requested[] = true
    wake!()
  catch e
    @error "MiniFB app_should_terminate failed" exception=(e, catch_backtrace())
  end
  glfw = glfw_should_terminate[]
  glfw == C_NULL || ccall(glfw, UInt, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), delegate, cmd, app)
  UInt(0)   # NSTerminateCancel: let MiniFB run onclosing checks and close windows cleanly
end

app_quit_apple_event(::Ptr{Cvoid}, ::Ptr{Cvoid}, ::Ptr{Cvoid}, ::Ptr{Cvoid})::Cvoid = begin
  try
    quit_requested[] = true
    wake!()
  catch e
    @error "MiniFB app_quit_apple_event failed" exception=(e, catch_backtrace())
  end
  nothing
end

"""
Have macOS ask MiniFB when the user presses ⌘Q. macOS asks the app's delegate.
GLFW sets its own when it starts, and version 3 of GLFW.jl starts GLFW as soon
as it loads. That delegate asks only GLFW's windows to close, so MiniFB answers
for it, and then lets it ask them. A delegate that the app itself set is left alone.
"""
answer_quit!(delegate::Ptr{Cvoid}=C_NULL) = begin
  sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
  app = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}),
              ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), "NSApplication"), sel("sharedApplication"))
  app == C_NULL && return nothing
  existing = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), app, sel("delegate"))
  if existing == C_NULL
    delegate == C_NULL || ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), app, sel("setDelegate:"), delegate)
  elseif startswith(unsafe_string(ccall(:object_getClassName, Cstring, (Ptr{Cvoid},), existing)), "GLFW")
    ours = @cfunction(app_should_terminate, UInt, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}))
    old = ccall(:class_replaceMethod, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring),
                ccall(:object_getClass, Ptr{Cvoid}, (Ptr{Cvoid},), existing), sel("applicationShouldTerminate:"), ours, "Q@:@")
    old == ours || (glfw_should_terminate[] = old)
  end
  nothing
end

install_quit_delegate!() = begin
  Sys.isapple() || return nothing
  sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
  cls(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)
  msg(obj, name) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name))
  app = msg(cls("NSApplication"), "sharedApplication")
  app == C_NULL && return nothing
  class = cls("MiniFBMacAppDelegate")
  if class == C_NULL
    class = ccall(:objc_allocateClassPair, Ptr{Cvoid}, (Ptr{Cvoid}, Cstring, Csize_t),
                  cls("NSObject"), "MiniFBMacAppDelegate", 0)
    ccall(:objc_registerClassPair, Cvoid, (Ptr{Cvoid},), class)
  end
  ccall(:class_replaceMethod, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring),
        class, sel("applicationShouldTerminate:"),
        @cfunction(app_should_terminate, UInt, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})), "Q@:@")
  ccall(:class_replaceMethod, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring),
        class, sel("handleQuit:reply:"),
        @cfunction(app_quit_apple_event, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})), "v@:@@")
  delegate = msg(msg(class, "alloc"), "init")
  answer_quit!(delegate)
  # Register AFTER `[NSApp finishLaunching]` so AppKit's default 'aevt'/'quit' handler
  # (which replies -128 when applicationShouldTerminate: returns NSTerminateCancel) does not override it.
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, UInt32, UInt32),
        msg(cls("NSAppleEventManager"), "sharedAppleEventManager"),
        sel("setEventHandler:andSelector:forEventClass:andEventID:"),
        delegate, sel("handleQuit:reply:"), 0x61657674, 0x71756974)
  nothing
end

# --- Initialization & cursors ------------------------------------------------

function init!()
  s = resolve()
  s === nothing && error("Native macOS MiniFB backend unavailable (libminifb_skia_metal.dylib missing macOS symbols)")
  ccall(s.init, Bool, ())
  install_quit_delegate!()
  cursor_standard_fn[] = create_standard_cursor
  cursor_custom_fn[] = create_custom_cursor
  apply_cursor_fn[] = apply_cursor!
  apply_position_fn[] = apply_position!
  apply_size_fn[] = apply_size!
  apply_title_fn[] = apply_title!
  default_screen_fn[] = primary_screen
  getscreen_fn[] = getscreen
  default_cursor[] = Cursor(:arrow)
  nothing
end

create_standard_cursor(shape::Symbol) = begin
  s = resolve()
  s === nothing && return C_NULL
  kind = get(CURSOR_KIND, normalize_cursor_shape(shape), Cint(0))
  ccall(s.cursor_standard, Ptr{Cvoid}, (Cint,), kind)
end

create_custom_cursor(image::AbstractMatrix, hotspot::Vec2{px}) = begin
  s = resolve()
  s === nothing && return C_NULL
  h, w = size(image)
  (w <= 0 || h <= 0) && return C_NULL
  # Convert Julia column-major (h × w) image to contiguous row-major RGBA bytes
  rowmajor = Matrix{NTuple{4,UInt8}}(undef, w, h)
  @inbounds for r in 1:h, c in 1:w
    rowmajor[c, r] = unpack(image[r, c])
  end
  GC.@preserve rowmajor ccall(
    s.cursor_custom, Ptr{Cvoid}, (Ptr{UInt8}, Cint, Cint, Cint, Cint),
    Ptr{UInt8}(pointer(rowmajor)), Cint(w), Cint(h), Cint(int(hotspot[1])), Cint(int(hotspot[2])))
end

destroy_unused_cursors!() = begin
  gone = take_unused_cursors!()
  isempty(gone) && return nothing
  s = resolve()
  s === nothing && return nothing
  for h in gone
    h isa Ptr{Cvoid} && h != C_NULL && ccall(s.cursor_destroy, Cvoid, (Ptr{Cvoid},), h)
  end
  nothing
end

# --- Low-level window queries ------------------------------------------------

get_pos(mac_win::Ptr{Cvoid}) = begin
  s = resolve()
  (s === nothing || mac_win == C_NULL) && return (0, 0)
  x, y = Ref{Cint}(0), Ref{Cint}(0)
  ccall(s.window_get_pos, Cvoid, (Ptr{Cvoid}, Ref{Cint}, Ref{Cint}), mac_win, x, y)
  (Int(x[]), Int(y[]))
end

get_size(mac_win::Ptr{Cvoid}) = begin
  s = resolve()
  (s === nothing || mac_win == C_NULL) && return (0, 0)
  w, h = Ref{Cint}(0), Ref{Cint}(0)
  ccall(s.window_get_size, Cvoid, (Ptr{Cvoid}, Ref{Cint}, Ref{Cint}), mac_win, w, h)
  (Int(w[]), Int(h[]))
end

get_fb_size(mac_win::Ptr{Cvoid}) = begin
  s = resolve()
  (s === nothing || mac_win == C_NULL) && return (0, 0)
  w, h = Ref{Cint}(0), Ref{Cint}(0)
  ccall(s.window_get_fb_size, Cvoid, (Ptr{Cvoid}, Ref{Cint}, Ref{Cint}), mac_win, w, h)
  (Int(w[]), Int(h[]))
end

get_scale(mac_win::Ptr{Cvoid}) = begin
  s = resolve()
  (s === nothing || mac_win == C_NULL) && return (1f0, 1f0)
  sx, sy = Ref{Cfloat}(1f0), Ref{Cfloat}(1f0)
  ccall(s.window_get_scale, Cvoid, (Ptr{Cvoid}, Ref{Cfloat}, Ref{Cfloat}), mac_win, sx, sy)
  (Float32(sx[]), Float32(sy[]))
end

# --- Property setters --------------------------------------------------------

apply_cursor!(w::AbstractWindow, c::Cursor) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return nothing
  h = c.handle isa Ptr{Cvoid} ? c.handle : C_NULL
  ccall(s.window_set_cursor, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), w.handle, h)
  nothing
end

apply_position!(w::AbstractWindow, pos::Vec2{px}) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return nothing
  ccall(s.window_set_pos, Cvoid, (Ptr{Cvoid}, Cint, Cint),
        w.handle, Cint(round(Int, flt(pos[1]))), Cint(round(Int, flt(pos[2]))))
  nothing
end

apply_size!(w::AbstractWindow, sz::Vec2{px}) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return nothing
  ccall(s.window_set_size, Cvoid, (Ptr{Cvoid}, Cint, Cint),
        w.handle, Cint(round(Int, flt(sz[1]))), Cint(round(Int, flt(sz[2]))))
  nothing
end

apply_title!(w::AbstractWindow, title::String) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return nothing
  ccall(s.window_set_title, Cvoid, (Ptr{Cvoid}, Cstring), w.handle, title)
  nothing
end

# --- Screens -----------------------------------------------------------------

function screens()
  s = resolve()
  s === nothing && return Screen[]
  n = Int(ccall(s.screen_count, Cint, ()))
  out = Vector{Screen}(undef, n)
  info = Ref{MacScreenInfo}()
  name_buf = zeros(UInt8, 256)
  for i in 0:(n - 1)
    ok = GC.@preserve name_buf ccall(
      s.screen_info, Bool, (Cint, Ref{MacScreenInfo}, Ptr{UInt8}, Csize_t),
      Cint(i), info, pointer(name_buf), Csize_t(length(name_buf)))
    if ok
      sc = info[]
      name = GC.@preserve name_buf unsafe_string(pointer(name_buf))
      out[i + 1] = Screen(i, Vec2{px}(px(sc.w), px(sc.h)), Vec2{px}(px(sc.x), px(sc.y)),
                          Vec2{Float32}(sc.scale, sc.scale), name)
    else
      out[i + 1] = virtual_screen()
    end
  end
  out
end

function primary_screen()
  scrs = screens()
  isempty(scrs) ? virtual_screen() : scrs[1]
end

function getscreen(w::AbstractWindow)
  scrs = screens()
  isempty(scrs) && return w.screen
  w.handle == C_NULL && return scrs[1]
  win_pos = w.position
  win_size = w.size
  cur = w.screen
  if cur.monitor isa Int && 0 <= cur.monitor < length(scrs)
    s = scrs[cur.monitor + 1]
    if win_pos[1] >= s.position[1] && win_pos[2] >= s.position[2] &&
       win_pos[1] + win_size[1] <= s.position[1] + s.size[1] &&
       win_pos[2] + win_size[2] <= s.position[2] + s.size[2]
      return s
    end
  end
  _, i = findmax(scrs) do scr
    left = max(win_pos[1], scr.position[1])
    right = min(win_pos[1] + win_size[1], scr.position[1] + scr.size[1])
    top = max(win_pos[2], scr.position[2])
    bottom = min(win_pos[2] + win_size[2], scr.position[2] + scr.size[2])
    max(0px, right - left) * max(0px, bottom - top)
  end
  scrs[i]
end

# --- A new size --------------------------------------------------------------

"""
Draw a window at its new size while the loop waits for input. macOS calls this
before it shows the new size, and shows both together. When the loop isn't
waiting, it hears about the size on its next turn. `dragged` is true while the
user drags an edge of the window.
"""
function resize_cb(mac_win::Ptr{Cvoid}, dragged::Bool)::Cvoid
  (in_resize_cb[] || !idle[]) && return nothing
  in_resize_cb[] = true
  try
    w = get(handle_to_window, mac_win, nothing)
    (w === nothing || w.handle != mac_win || !isopen(w) || should_close(w)) && return nothing
    stale!(w)
    lw, lh = get_size(mac_win)
    fbw, fbh = get_fb_size(mac_win)
    sync_size!(w, Vec2{px}(px(lw), px(lh)))
    (w.handle != mac_win || !isopen(w) || should_close(w)) && return nothing
    invokelatest(onbuffer_resize, w, (fbw, fbh))
    (w.handle != mac_win || !isopen(w) || should_close(w)) && return nothing
    draw_now_fn[](w; dragged)
  catch e
    @error "MiniFB resize_cb failed" exception=(e, catch_backtrace())
  finally
    in_resize_cb[] = false
  end
  nothing
end

"Give `w` a size as a drag of its edge does (used by resize tests)."
trigger_live_resize!(w::AbstractWindow, width::Integer, height::Integer) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return nothing
  sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
  delegate = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), native_handle(w), sel("delegate"))
  tell(name) = ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), delegate, sel(name), C_NULL)
  tell("windowWillStartLiveResize:")
  ccall(s.window_set_size, Cvoid, (Ptr{Cvoid}, Cint, Cint), w.handle, Cint(width), Cint(height))
  tell("windowDidEndLiveResize:")
  nothing
end

# --- Windows that OpenGL draws -----------------------------------------------

"What `gl.jl` shows pixels with, for each open window that was made with `opengl=true`, by `objectid`"
const painters = Dict{UInt,Any}()

"Make the window's OpenGL context the current one. A window that Metal draws has none."
make_context_current(w::AbstractWindow) = begin
  s = resolve()
  s === nothing || !haskey(painters, objectid(w)) || ccall(s.window_gl_make_current, Cvoid, (Ptr{Cvoid},), w.handle)
  nothing
end

redraw_gl(w::AbstractWindow) = begin
  make_context_current(w)
  glViewport(0, 0, framebuffer_size(w)...)
  image = invokelatest(frame, w)
  image === nothing || image isa Drawn || GL.paint(painters[objectid(w)], image)
  ccall(resolve().window_gl_show, Cvoid, (Ptr{Cvoid},), w.handle)
  nothing
end

# --- Window lifecycle --------------------------------------------------------

function show!(w::AbstractWindow)
  s = resolve()
  s === nothing && error("Native macOS MiniFB backend unavailable")
  answer_quit!()   # GLFW can have started since MiniFB loaded
  x = round(Int, flt(w.position[1]))
  y = round(Int, flt(w.position[2]))
  width = round(Int, flt(w.size[1]))
  height = round(Int, flt(w.size[2]))

  mac_win = ccall(s.window_create, Ptr{Cvoid}, (Cint, Cint, Cint, Cint, Cstring, Bool),
                  Cint(x), Cint(y), Cint(width), Cint(height), w.title, false)
  mac_win == C_NULL && error("minifb_macos_window_create failed")

  nswin = ccall(s.window_nswindow, Ptr{Cvoid}, (Ptr{Cvoid},), mac_win)
  fbw, fbh = get_fb_size(mac_win)
  if w.opengl
    if !ccall(s.window_gl_create, Bool, (Ptr{Cvoid},), mac_win)
      ccall(s.window_destroy, Cvoid, (Ptr{Cvoid},), mac_win)
      error("macOS couldn't make an OpenGL context for the window")
    end
    painters[objectid(w)] = GL.painter()
    glViewport(0, 0, fbw, fbh)
  else
    mw = MetalBridge.window_create(nswin, fbw, fbh)
    if mw == C_NULL
      ccall(s.window_destroy, Cvoid, (Ptr{Cvoid},), mac_win)
      error("MetalBridge.window_create failed for native macOS window")
    end
    metal_windows[objectid(w)] = mw
  end

  setfield!(w, :handle, mac_win)
  handle_to_window[mac_win] = w
  delete!(closing_windows, objectid(w))

  ccall(s.window_set_resize_cb, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}),
        mac_win, @cfunction(resize_cb, Cvoid, (Ptr{Cvoid}, Bool)))

  isnothing(w.cursor) || apply_cursor!(w, w.cursor)
  ccall(s.window_show, Cvoid, (Ptr{Cvoid},), mac_win)

  # Sync actual geometry in case macOS clamped size or position to fit the screen
  px_x, px_y = get_pos(mac_win)
  lw, lh = get_size(mac_win)
  fbw, fbh = get_fb_size(mac_win)
  sx, sy = get_scale(mac_win)
  sync_position!(w, Vec2{px}(px(px_x), px(px_y)))
  sync_size!(w, Vec2{px}(px(lw), px(lh)))
  scr = getscreen(w)
  w.screen = Screen(scr.monitor, scr.size, scr.position, Vec2{Float32}(sx, sy), scr.name)

  push!(windows, w)
  stale!(w)
  invokelatest(onopen, w)
  invokelatest(onbuffer_resize, w, (fbw, fbh))
  w
end

"Draw window `w`. False means that its frame is drawn, but macOS couldn't show it."
function redraw(w::AbstractWindow)
  haskey(painters, objectid(w)) && return redraw_gl(w)
  mw = get(metal_windows, objectid(w), C_NULL)
  mw == C_NULL && return nothing
  image = invokelatest(frame, w)
  image === nothing && return nothing
  fbw, fbh = framebuffer_size(w)
  (fbw <= 0 || fbh <= 0) && return nothing
  if image isa Drawn
    MetalBridge.window_present(mw)
  elseif image isa SkiaFrame
    MetalBridge.window_resize(mw, fbw, fbh)
    h, w_img = size(image)
    pixels = parent(parent(parent(image)))::Vector{UInt32}
    MetalBridge.window_present_pixels(mw, pixels, w_img, h; is_bgra=true, by_column=false)
  else
    MetalBridge.window_resize(mw, fbw, fbh)
    h, w_img = size(image)
    pixels = image isa Matrix{RGBA{N0f8}} ? image : unpack.(image)
    MetalBridge.window_present_pixels(mw, pixels, w_img, h; is_bgra=false, by_column=true)
  end
end

function shut!(w::AbstractWindow)
  id = objectid(w)
  mac_win = w.handle
  s = resolve()
  if mac_win != C_NULL
    s === nothing || ccall(s.window_set_resize_cb, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), mac_win, C_NULL)
    delete!(handle_to_window, mac_win)
  end
  make_context_current(w)
  painter = pop!(painters, id, nothing)
  painter === nothing || GL.free(painter)
  invokelatest(drop_gpu!, w)
  mw = pop!(metal_windows, id, C_NULL)
  mw == C_NULL || MetalBridge.window_destroy(mw)
  if mac_win != C_NULL
    s === nothing || ccall(s.window_destroy, Cvoid, (Ptr{Cvoid},), mac_win)
    setfield!(w, :handle, C_NULL)
  end
  delete!(closing_windows, id)
  filter!(o -> o !== w, windows)
  delete!(stale, id)
  delete!(drawn, id)
  delete!(took, id)
  delete!(behind, id)
  delete!(unshown, id)
  clear_window_callbacks!(w)
  invokelatest(onclose, w)
  nothing
end

function close!(w::AbstractWindow)
  if isopen(w)
    push!(closing_windows, objectid(w))
    wake!()
  else
    filter!(o -> o !== w, waiting)
    clear_window_callbacks!(w)
    invokelatest(onclose, w)
  end
  nothing
end

should_close(w::AbstractWindow) = objectid(w) in closing_windows

# --- Event loop & draining ---------------------------------------------------

function wake!()
  woken[] = true
  s = resolve()
  s === nothing || ccall(s.wake, Cvoid, ())
  nothing
end

function wait_events(seconds=Inf)
  Threads.threadid() == 1 || error("MiniFB waits for input on the main thread only")
  s = resolve()
  s === nothing && return nothing
  t = isinf(seconds) ? -1.0 : Float64(seconds)
  fn = s.wait_events
  @ccall gc_safe=true $fn(t::Cdouble)::Cvoid
  nothing
end

function poll_events()
  s = resolve()
  s === nothing && return nothing
  ccall(s.poll_events, Cvoid, ())
  nothing
end

# When animating, sleep in AppKit's runloop for CADisplayLink ticks instead of spinning CPU.
wait_animating() = wait_events(1.0 / 30.0)

function set_animating!(active::Bool)
  active == animating_active[] && return nothing
  animating_active[] = active
  s = resolve()
  s === nothing || ccall(s.set_animating, Cvoid, (Bool,), active)
  nothing
end

has_pending_events() = quit_requested[]

modifiers!(w::AbstractWindow, mods::UInt32) =
  for (bit, key) in MAC_MODIFIERS
    (mods & bit) != 0 ? (w.keys |= key) : release!(w, key)
  end

"""
Release each key that's down in window `w`, which has lost the keyboard. macOS
sends the key-up elsewhere. It still sends `w` the end of a drag, so the mouse
buttons stay down.
"""
release_keys!(w::AbstractWindow) =
  for (code, key) in MAC_KEYMAP
    key in w.keys || continue
    stale!(w)
    release!(w, key)
    invokelatest(onkey, w, KeyRelease{key}(Int(code), w))
  end

mac_mouse_button(button::Int32) =
  button == 0 ? Keys.mouse_left :
  button == 1 ? Keys.mouse_right :
  button == 3 ? Keys.mouse_back :
  button == 4 ? Keys.mouse_forward : Keys.mouse_middle

function handle_quit_request!()
  for win in copy(windows)
    (!isopen(win) || should_close(win)) && continue
    if allow_close(win)
      push!(closing_windows, objectid(win))
    else
      stale!(win)
    end
  end
  nothing
end

function dispatch_event!(evt::MacEvent, text::String)
  kind = evt.kind
  if kind == MAC_EVT_DISPLAY_LINK
    return nothing
  elseif kind == MAC_EVT_QUIT_REQUEST
    return handle_quit_request!()
  end

  w = get(handle_to_window, evt.window, nothing)
  (w === nothing || !isopen(w) || should_close(w)) && return nothing

  if kind == MAC_EVT_KEY
    stale!(w)
    modifiers!(w, evt.mods)
    key = get(MAC_KEYMAP, evt.a, nothing)
    key === nothing && return nothing
    if evt.b == 0
      release!(w, key)
      invokelatest(onkey, w, KeyRelease{key}(Int(evt.a), w))
    else
      is_repeat = evt.b == 2
      is_repeat || (w.keys |= key)
      invokelatest(onkey, w, KeyPress{key}(Int(evt.a), is_repeat, w))
    end
  elseif kind == MAC_EVT_TYPED
    stale!(w)
    for c in text
      invokelatest(ontype, w, Typed(c, w))
    end
  elseif kind == MAC_EVT_MOUSE_MOVE
    stale!(w)
    modifiers!(w, evt.mods)
    newpos = Vec2{px}(px(evt.x), px(evt.y))
    invokelatest(onmouse, w, MouseMove(newpos, w))
    w.mouse = newpos
  elseif kind == MAC_EVT_MOUSE_BUTTON
    stale!(w)
    modifiers!(w, evt.mods)
    w.mouse = Vec2{px}(px(evt.x), px(evt.y))
    btn = mac_mouse_button(evt.a)
    if evt.b != 0
      w.keys |= btn
      invokelatest(onkey, w, KeyPress{btn}(0, w))
    else
      release!(w, btn)
      invokelatest(onkey, w, KeyRelease{btn}(0, w))
      over_window(w, w.mouse) || mouse_left!(w)
    end
  elseif kind == MAC_EVT_MOUSE_LEAVE
    mouse_left!(w)
  elseif kind == MAC_EVT_SCROLL
    stale!(w)
    modifiers!(w, evt.mods)
    prev = last_scroll_by_wheel[]
    last_scroll_by_wheel[] = (evt.a == 0)
    try
      invokelatest(onscroll, w, Vec2{px}(px(evt.x), px(evt.y)))
    finally
      last_scroll_by_wheel[] = prev
    end
  elseif kind == MAC_EVT_PINCH
    stale!(w)
    invokelatest(onpinch, w, evt.x)
  elseif kind == MAC_EVT_SWIPE
    stale!(w)
    btn = evt.x > 0 ? Keys.mouse_back : evt.x < 0 ? Keys.mouse_forward : nothing
    if btn !== nothing
      invokelatest(onkey, w, KeyPress{btn}(0, w))
      invokelatest(onkey, w, KeyRelease{btn}(0, w))
    end
  elseif kind == MAC_EVT_RESIZE
    stale!(w)
    lw, lh = w.handle != C_NULL ? get_size(w.handle) : (Int(evt.a), Int(evt.b))
    fbw, fbh = w.handle != C_NULL ? get_fb_size(w.handle) : (round(Int, evt.x), round(Int, evt.y))
    sync_size!(w, Vec2{px}(px(lw), px(lh)))
    invokelatest(onbuffer_resize, w, (fbw, fbh))
  elseif kind == MAC_EVT_MOVE
    stale!(w)
    px_x, px_y = w.handle != C_NULL ? get_pos(w.handle) : (Int(evt.a), Int(evt.b))
    sync_position!(w, Vec2{px}(px(px_x), px(px_y)))
  elseif kind == MAC_EVT_SCALE
    stale!(w)
    scr = w.screen
    w.screen = Screen(scr.monitor, scr.size, scr.position, Vec2{Float32}(Float32(evt.x), Float32(evt.y)), scr.name)
    lw, lh = get_size(w.handle)
    sync_size!(w, Vec2{px}(px(lw), px(lh)))
  elseif kind == MAC_EVT_FOCUS
    stale!(w)
    front = evt.a != 0
    front || mouse_left!(w)
    fire_focus!(w, front)
    front || release_keys!(w)
  elseif kind == MAC_EVT_CLOSE_REQUEST
    if allow_close(w)
      push!(closing_windows, objectid(w))
    else
      stale!(w)
    end
  elseif kind == MAC_EVT_FILE_DROP
    stale!(w)
    paths = isempty(text) ? String[] : String.(split(text, '\0'))
    invokelatest(onfiledrop, w, paths)
  end
  nothing
end

function drain_events!()
  if Threads.atomic_xchg!(quit_requested, false)
    handle_quit_request!()
  end
  s = resolve()
  s === nothing && return nothing
  evt = Ref{MacEvent}()
  len = Ref{Csize_t}(0)
  buf = event_text_buf
  while true
    found = GC.@preserve buf ccall(
      s.next_event, Bool, (Ref{MacEvent}, Ptr{UInt8}, Csize_t, Ref{Csize_t}),
      evt, pointer(buf), length(buf), len)
    if found
      dispatch_event!(evt[], String(buf[1:min(len[], length(buf))]))
    elseif len[] > length(buf)
      resize!(buf, len[])   # The next event's text, like a drop of many files, needs a bigger buffer
    else
      return nothing
    end
  end
end

# --- OS-agnostic API implementations -----------------------------------------

native_handle(w::AbstractWindow) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return C_NULL
  ccall(s.window_nswindow, Ptr{Cvoid}, (Ptr{Cvoid},), w.handle)
end

is_focused(w::AbstractWindow) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return false
  ccall(s.window_is_focused, Bool, (Ptr{Cvoid},), w.handle)
end

front!(w::AbstractWindow) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return w
  ccall(s.window_is_miniaturized, Bool, (Ptr{Cvoid},), w.handle) &&
    ccall(s.window_restore, Cvoid, (Ptr{Cvoid},), w.handle)
  ccall(s.window_focus, Cvoid, (Ptr{Cvoid},), w.handle)
  stale!(w)
  w
end

terminate!() = begin
  set_animating!(false)
  set_drag_handler!(nothing, nothing)
  foreach(shut!, copy(windows))
  destroy_unused_cursors!()
  s = resolve()
  s === nothing || ccall(s.terminate, Cvoid, ())
  nothing
end

clipboard(w::AbstractWindow) = clipboard()
clipboard() = begin
  s = resolve()
  s === nothing && return ""
  n = ccall(s.clipboard_get, Int64, (Ptr{UInt8}, Csize_t), C_NULL, Csize_t(0))
  n <= 0 && return ""
  buf = Vector{UInt8}(undef, Int(n))
  n2 = GC.@preserve buf ccall(s.clipboard_get, Int64, (Ptr{UInt8}, Csize_t), pointer(buf), Csize_t(length(buf)))
  String(buf[1:min(Int(n2), length(buf))])
end

clipboard!(w::AbstractWindow, text::AbstractString) = clipboard!(text)
clipboard!(text::AbstractString) = begin
  s = resolve()
  s === nothing || ccall(s.clipboard_set, Bool, (Cstring,), String(text))
  nothing
end

lock_cursor!(w::AbstractWindow, locked::Bool) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) || ccall(s.window_lock_cursor, Cvoid, (Ptr{Cvoid}, Bool), w.handle, locked)
  w
end

set_cursor_pos!(w::AbstractWindow, x, y) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) ||
    ccall(s.window_set_cursor_pos, Cvoid, (Ptr{Cvoid}, Float64, Float64),
          w.handle, Float64(flt(x)), Float64(flt(y)))
  w
end

cmd_sides(::AbstractWindow) = cmd_sides()
cmd_sides() = begin
  s = resolve()
  s === nothing && return (false, false)
  l, r = Ref{Bool}(false), Ref{Bool}(false)
  ccall(s.cmd_sides, Cvoid, (Ref{Bool}, Ref{Bool}), l, r)
  (l[], r[])
end

scrolled_by_wheel() = last_scroll_by_wheel[]

set_ime_rect!(w::AbstractWindow, x, y, width, height) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) ||
    ccall(s.window_set_ime_rect, Cvoid, (Ptr{Cvoid}, Float64, Float64, Float64, Float64),
          w.handle, Float64(flt(x)), Float64(flt(y)), Float64(flt(width)), Float64(flt(height)))
  w
end

framebuffer_size(w::AbstractWindow) = get_fb_size(w.handle)

cursor_pos(w::AbstractWindow) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return w.mouse
  x, y = Ref{Float64}(0.0), Ref{Float64}(0.0)
  ccall(s.window_get_cursor_pos, Cvoid, (Ptr{Cvoid}, Ref{Float64}, Ref{Float64}), w.handle, x, y)
  Vec2{px}(px(x[]), px(y[]))
end

set_opaque!(w::AbstractWindow, opaque::Bool) = begin
  mw = get(metal_windows, objectid(w), C_NULL)
  mw == C_NULL && return false
  MetalBridge.window_set_opaque!(mw, opaque)
  true
end

register_drag_types!(w::AbstractWindow, types::AbstractVector{<:AbstractString}) = begin
  s = resolve()
  (s === nothing || w.handle == C_NULL) && return w
  strs = String.(types)
  ptrs = Base.unsafe_convert.(Cstring, strs)
  GC.@preserve strs ptrs ccall(
    s.window_register_drag_types, Cvoid, (Ptr{Cvoid}, Ptr{Cstring}, Cint),
    w.handle, isempty(ptrs) ? Ptr{Cstring}(C_NULL) : pointer(ptrs), Cint(length(ptrs)))
  w
end

function drag_enter_trampoline(nswin::Ptr{Cvoid}, sender::Ptr{Cvoid})::UInt64
  fn = drag_enter_fn[]
  fn === nothing && return UInt64(0)
  try
    UInt64(invokelatest(fn, nswin, sender))
  catch e
    @error "MiniFB drag enter handler failed" exception=(e, catch_backtrace())
    UInt64(0)
  end
end

function drag_drop_trampoline(nswin::Ptr{Cvoid}, sender::Ptr{Cvoid})::Bool
  fn = drag_drop_fn[]
  fn === nothing && return false
  try
    Bool(invokelatest(fn, nswin, sender))
  catch e
    @error "MiniFB drag drop handler failed" exception=(e, catch_backtrace())
    false
  end
end

set_drag_handler!(enter_cb, drop_cb) = begin
  drag_enter_fn[] = enter_cb isa Function ? enter_cb : nothing
  drag_drop_fn[] = drop_cb isa Function ? drop_cb : nothing
  s = resolve()
  s === nothing && return nothing
  eptr = enter_cb isa Function ? @cfunction(drag_enter_trampoline, UInt64, (Ptr{Cvoid}, Ptr{Cvoid})) :
         enter_cb isa Ptr{Cvoid} ? enter_cb : C_NULL
  dptr = drop_cb isa Function ? @cfunction(drag_drop_trampoline, Bool, (Ptr{Cvoid}, Ptr{Cvoid})) :
         drop_cb isa Ptr{Cvoid} ? drop_cb : C_NULL
  ccall(s.set_drag_callbacks, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}), eptr, dptr)
  nothing
end
