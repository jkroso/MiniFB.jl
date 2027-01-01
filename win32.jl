# Windows' own windows, for MiniFB.jl. It calls Windows straight from Julia, with
# no GLFW and no library to compile. OpenGL draws them, through WGL.
#
# What it does that GLFW's windows don't:
# - A window goes on drawing while you drag it, drag its edge or open its menu.
#   Windows holds the program in a loop of its own then: see `draw_meanwhile!`.
# - `SwapBuffers` doesn't wait for the screen, which held up input and Julia's
#   garbage collector. A window that animates starts each frame just after the
#   screen has shown the last one: see `wait_animating`.
# - A touchpad scrolls by as little as a finger moves, and a pinch zooms.
# - A new window shows once its first frame is drawn, so it never flashes white.
# - The list of words that an input method offers opens beside the caret.
@use Libdl
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8, red, green, blue
@use Skia
@use "./types"...
@use "./native"...
@use "./native" => Shared
@use "./context" => GLContext

const user32, gdi32, kernel32, shell32, opengl32, dwmapi, shcore, imm32, winmm =
  "user32", "gdi32", "kernel32", "shell32", "opengl32", "dwmapi", "shcore", "imm32", "winmm"

const Handle = Ptr{Cvoid}
handle(n::Integer) = Ptr{Cvoid}(n % UInt)
"Text as Windows wants it, with a 0 at its end. A character that isn't valid shows as �."
wide(s::AbstractString) = push!(transcode(UInt16, map(c -> isvalid(c) ? c : '\ufffd', String(s))), 0x0000)
low(n) = Int(n % Int16)
high(n) = Int((n >> 16) % Int16)

# --- the structs of Windows -----------------------------------------------------

struct Rect; left::Int32; top::Int32; right::Int32; bottom::Int32 end
struct Point; x::Int32; y::Int32 end
struct Msg; window::Handle; message::UInt32; wide::UInt; long::Int; time::UInt32; place::Point; private::UInt32 end
struct WindowClass
  size::UInt32; style::UInt32; procedure::Handle; class_extra::Int32; window_extra::Int32
  instance::Handle; icon::Handle; cursor::Handle; background::Handle; menu::Handle; name::Ptr{UInt16}; small_icon::Handle
end
struct MonitorInfo; size::UInt32; all::Rect; work::Rect; flags::UInt32; name::NTuple{32,UInt16} end
struct PixelFormat
  size::UInt16; version::UInt16; flags::UInt32; kind::UInt8; colour_bits::UInt8; shades::NTuple{8,UInt8}
  accum::NTuple{5,UInt8}; depth::UInt8; stencil::UInt8; aux::UInt8; layer::UInt8; reserved::UInt8; masks::NTuple{3,UInt32}
end
struct Track; size::UInt32; flags::UInt32; window::Handle; hover::UInt32 end
struct BitmapInfo; size::UInt32; wide::Int32; high::Int32; planes::UInt16; bits::UInt16; rest::NTuple{6,UInt32} end
struct IconInfo; icon::Int32; x::UInt32; y::UInt32; mask::Handle; colour::Handle end
struct Composition; style::UInt32; place::Point; area::Rect end
struct Candidates; index::UInt32; style::UInt32; place::Point; area::Rect end

# --- the numbers of Windows -----------------------------------------------------

const WM_MOVE, WM_SIZE, WM_SETFOCUS, WM_KILLFOCUS, WM_PAINT, WM_CLOSE = 0x0003, 0x0005, 0x0007, 0x0008, 0x000f, 0x0010
const WM_QUERYENDSESSION, WM_ERASEBKGND, WM_ENDSESSION, WM_SETCURSOR, WM_DISPLAYCHANGE = 0x0011, 0x0014, 0x0016, 0x0020, 0x007e
const WM_KEYDOWN, WM_KEYUP, WM_CHAR, WM_SYSKEYDOWN, WM_SYSKEYUP, WM_SYSCHAR = 0x0100, 0x0101, 0x0102, 0x0104, 0x0105, 0x0106
const WM_SYSCOMMAND, WM_TIMER = 0x0112, 0x0113
const WM_MOUSEMOVE, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP = 0x0200, 0x0201, 0x0202, 0x0204, 0x0205
const WM_MBUTTONDOWN, WM_MBUTTONUP, WM_MOUSEWHEEL, WM_XBUTTONDOWN, WM_XBUTTONUP, WM_MOUSEHWHEEL = 0x0207, 0x0208, 0x020a, 0x020b, 0x020c, 0x020e
const WM_ENTERMENULOOP, WM_EXITMENULOOP, WM_CAPTURECHANGED = 0x0211, 0x0212, 0x0215
const WM_ENTERSIZEMOVE, WM_EXITSIZEMOVE, WM_DROPFILES, WM_MOUSELEAVE, WM_DPICHANGED = 0x0231, 0x0232, 0x0233, 0x02a3, 0x02e0
const WM_NCLBUTTONDOWN, HTCLIENT, HTCAPTION = 0x00a1, 1, 2
const SC_KEYMENU, SIZE_MINIMIZED = 0xf100, 1
const VK_SHIFT, VK_CONTROL, VK_LWIN, VK_RWIN, VK_LCONTROL, VK_RCONTROL, VK_LMENU, VK_RMENU, VK_PROCESSKEY =
  0x10, 0x11, 0x5b, 0x5c, 0xa2, 0xa3, 0xa4, 0xa5, 0xe5
const WS_OVERLAPPEDWINDOW, WS_CLIP, WS_EX_APPWINDOW, WS_EX_ACCEPTFILES = 0x00cf0000, 0x06000000, 0x00040000, 0x00000010
const SWP_NOSIZE, SWP_NOMOVE, SWP_NOZORDER, SWP_NOACTIVATE, SWP_FRAMECHANGED, SWP_NOOWNERZORDER = 0x01, 0x02, 0x04, 0x10, 0x20, 0x0200
const CLASS = "MiniFBWindow"
"The timer that draws a window while Windows holds the program in a loop of its own"
const MEANWHILE = UInt(1)

# The keys by their place on the keyboard, as `Keys` is on a Mac and as GLFW gives
# them. 0x100 is added to a key that a keyboard of 1986 added to the ones before.
const SCAN_CODES = begin
  row(from, names) = [from + i - 1 => getproperty(Keys, Symbol(n)) for (i, n) in enumerate(names)]
  Dict{Int,Keys}(vcat(
    row(0x02, ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "minus", "equal", "backspace", "tab"]),
    row(0x10, ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p", "left_bracket", "right_bracket", "enter", "ctrl"]),
    row(0x1e, ["a", "s", "d", "f", "g", "h", "j", "k", "l", "semicolon", "apostrophe", "tilde", "shft", "backslash"]),
    row(0x2c, ["z", "x", "c", "v", "b", "n", "m", "comma", "period", "slash", "shft", "times", "opt", "space", "capslock"]),
    row(0x3b, ["f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10"]),
    row(0x47, ["num7", "num8", "num9", "minus", "num4", "num5", "num6", "plus", "num1", "num2", "num3", "num0", "period"]),
    row(0x64, ["f13", "f14", "f15", "f16", "f17", "f18", "f19", "f20"]),
    [0x01 => Keys.escape, 0x57 => Keys.f11, 0x58 => Keys.f12, 0x59 => Keys.equal,
     0x11c => Keys.enter, 0x11d => Keys.ctrl, 0x135 => Keys.slash, 0x138 => Keys.opt,
     0x147 => Keys.home, 0x148 => Keys.up, 0x149 => Keys.pageup, 0x14b => Keys.left, 0x14d => Keys.right,
     0x14f => Keys._end, 0x150 => Keys.down, 0x151 => Keys.pagedown, 0x152 => Keys.insert, 0x153 => Keys.delete,
     0x15b => Keys.cmd, 0x15c => Keys.cmd]))
end

"What only Windows' windows have"
mutable struct System
  const device::Handle      # what OpenGL draws on (an HDC)
  const context::Handle     # its OpenGL context
  style::UInt32
  cursor::Handle
  tracked::Bool             # Windows will say when the mouse leaves
  pair::UInt16              # the first half of a character that comes in two messages
  altgr::Bool               # Windows says that Ctrl is down, and it's the AltGr key
  cloaked::Bool             # it's open, and it isn't shown until its first frame is drawn
  spot::NTuple{4,Int}       # where the caret is, for an input method
  bar::NTuple{2,UInt32}     # the colours of the title bar and of its words, or COLOUR_DEFAULT
  before::NTuple{11,UInt32} # where the window was before it filled the screen (a WINDOWPLACEMENT), or zeros while it doesn't
  const held::Vector{Keys}  # the buttons of the mouse that went down in the window and haven't come up
end

const COLOUR_DEFAULT = 0xffffffff   # Windows' own colour
const NOT_FULL = ntuple(_ -> 0x00000000, 11)

# --- what the program has one of --------------------------------------------------

const wake_event = Ref{Handle}(C_NULL)
const frame_timer = Ref{Handle}(C_NULL)
const instance = Ref{Handle}(C_NULL)
const choose_format = Ref{Handle}(C_NULL)
const create_context = Ref{Handle}(C_NULL)
const swap_interval = Ref{Handle}(C_NULL)
# The number of the clipboard's text format, and of the arrow cursor
const CF_DIB, CF_UNICODETEXT, CF_HDROP, IDC_ARROW = UInt32(8), UInt32(13), UInt32(15), 32512
const CURSORS = Dict{Symbol,Int}(:arrow => 32512, :ibeam => 32513, :crosshair => 32515, :hand => 32649, :ew_resize => 32644,
  :ns_resize => 32645, :nwse_resize => 32642, :nesw_resize => 32643, :resize_all => 32646, :not_allowed => 32648)
"A cursor that MiniFB made, which it must destroy. Windows owns those of `CURSORS`."
struct OwnCursor; handle::Handle end

available() = Sys.iswindows()

"Why these windows do not work here"
problem() = "this is not Windows"
problem(what) = error("Windows couldn't $what (error $(Libc.GetLastError()))")

init!() = begin
  forget_native!()
  # Windows would stretch the windows of a program that doesn't say it knows each screen's scale. -4 is per monitor, version 2.
  @ccall user32.SetProcessDpiAwarenessContext(handle(-4)::Handle)::Cint
  instance[] = @ccall kernel32.GetModuleHandleW(C_NULL::Handle)::Handle
  wake_event[] == C_NULL && (wake_event[] = @ccall kernel32.CreateEventW(C_NULL::Handle, 0::Cint, 0::Cint, C_NULL::Handle)::Handle)
  # A timer that keeps time to a part of a millisecond, which Windows has had since 2018. An older one keeps it to about 15 ms.
  if frame_timer[] == C_NULL
    frame_timer[] = @ccall kernel32.CreateWaitableTimerExW(C_NULL::Handle, C_NULL::Handle, 2::UInt32, 0x1f0003::UInt32)::Handle
    frame_timer[] == C_NULL && (frame_timer[] = @ccall kernel32.CreateWaitableTimerExW(C_NULL::Handle, C_NULL::Handle, 0::UInt32, 0x1f0003::UInt32)::Handle)
  end
  register_class!()
  merge!(empty!(keyboard), SCAN_CODES)
  physical_pixels[] = true
  make_context_current_fn[] = use_context!
  GLContext.calls[] = GLContext.Calls(offscreen, destroy_context, () -> @ccall(opengl32.wglGetCurrentContext()::Handle), use, proc)
  cursor_standard_fn[] = shape -> @ccall(user32.LoadCursorW(C_NULL::Handle, handle(CURSORS[normalize_cursor_shape(shape)])::Handle)::Handle)
  cursor_custom_fn[] = own_cursor
  apply_cursor_fn[] = apply_cursor!
  apply_position_fn[] = apply_position!
  apply_size_fn[] = apply_size!
  apply_title_fn[] = apply_title!
  default_screen_fn[] = primary_screen
  getscreen_fn[] = getscreen
  default_cursor[] = Cursor(:arrow)
  nothing
end

function procedure end   # so that `@cfunction` below finds it

register_class!() = begin
  name = wide(CLASS)
  # The program's own icon, which app/bundle.jl puts in it as number 1
  icon = @ccall user32.LoadIconW(instance[]::Handle, handle(1)::Handle)::Handle
  icon == C_NULL && (icon = @ccall user32.LoadIconW(C_NULL::Handle, handle(32512)::Handle)::Handle)
  GC.@preserve name begin
    class = Ref(WindowClass(sizeof(WindowClass), 0x23, @cfunction(procedure, Int, (Handle, UInt32, UInt, Int)), 0, 0, instance[],
                            icon, @ccall(user32.LoadCursorW(C_NULL::Handle, handle(IDC_ARROW)::Handle)::Handle), C_NULL, C_NULL, pointer(name), icon))
    @ccall user32.UnregisterClassW(name::Ptr{UInt16}, instance[]::Handle)::Cint   # an earlier start of MiniFB in this program can have left one
    @ccall(user32.RegisterClassExW(class::Ref{WindowClass})::UInt16) == 0 && problem("register a kind of window")
  end
  nothing
end

# --- screens ----------------------------------------------------------------------

const found = Handle[]
found_screen(screen::Handle, ::Handle, ::Handle, ::Int)::Cint = (push!(found, screen); Cint(1))

monitor_info(screen::Handle) = begin
  info = Ref(MonitorInfo(sizeof(MonitorInfo), Rect(0, 0, 0, 0), Rect(0, 0, 0, 0), 0, ntuple(_ -> 0x0000, 32)))
  @ccall user32.GetMonitorInfoW(screen::Handle, info::Ref{MonitorInfo})::Cint
  info[]
end

"Each screen: its handle, what Windows says of it, and its scale. The main one comes first."
monitors() = begin
  empty!(found)
  @ccall user32.EnumDisplayMonitors(C_NULL::Handle, C_NULL::Handle, @cfunction(found_screen, Cint, (Handle, Handle, Handle, Int))::Handle, 0::Int)::Cint
  out = map(copy(found)) do screen
    x, y = Ref{UInt32}(96), Ref{UInt32}(96)
    @ccall shcore.GetDpiForMonitor(screen::Handle, 0::Cint, x::Ref{UInt32}, y::Ref{UInt32})::Int32
    (; screen, info=monitor_info(screen), scale=Float32(x[] / 96))
  end
  sort!(out, by=m -> m.info.flags & 1 == 0)
end

screens() = map(enumerate(monitors())) do (i, m)
  r, s = m.info.all, m.scale
  Screen(i - 1, Vec2{px}(px((r.right - r.left) / s), px((r.bottom - r.top) / s)), Vec2{px}(px(r.left / s), px(r.top / s)),
         Vec2{Float32}(s, s), transcode(String, collect(Iterators.takewhile(!=(0), m.info.name))))
end
primary_screen() = (all = screens(); isempty(all) ? virtual_screen() : all[1])
getscreen(w::AbstractWindow) = screen_of(w, screens())

"The part of the screen that window `w` opens on that the taskbar leaves free"
work_area(w::AbstractWindow) = begin
  all = monitors()
  at = w.screen.monitor
  r = all[at isa Int && 0 <= at < length(all) ? at + 1 : 1].info.work
  (x=Int(r.left), y=Int(r.top), width=Int(r.right - r.left), height=Int(r.bottom - r.top))
end

"How far the frame reaches past what's inside it, at `scale`"
frame_edges(style, scale) = begin
  r = Ref(Rect(0, 0, 0, 0))
  @ccall user32.AdjustWindowRectExForDpi(r::Ref{Rect}, style::UInt32, 0::Cint, WS_EX_APPWINDOW::UInt32, round(UInt32, 96scale)::UInt32)::Cint
  (left=Int(-r[].left), top=Int(-r[].top), right=Int(r[].right), bottom=Int(r[].bottom))
end

# --- opening and closing ------------------------------------------------------------

make_window(title, style, x, y, wide_, high_) = begin
  @ccall user32.CreateWindowExW((WS_EX_APPWINDOW | WS_EX_ACCEPTFILES)::UInt32, wide(CLASS)::Ptr{UInt16}, wide(title)::Ptr{UInt16}, style::UInt32,
                                x::Cint, y::Cint, wide_::Cint, high_::Cint, C_NULL::Handle, C_NULL::Handle, instance[]::Handle, C_NULL::Handle)::Handle
end

wgl(name::String) = begin
  f = @ccall opengl32.wglGetProcAddress(name::Cstring)::Handle
  UInt(f) in (0, 1, 2, 3, typemax(UInt)) ? C_NULL : f
end

"""
Find the functions that make a context of OpenGL 3.3. Windows gives them only
while an old context is the current one, so this makes one in a window that
nobody sees.
"""
find_wgl!() = begin
  choose_format[] == C_NULL || return nothing
  # Windows gives a kind of pixels that OpenGL can't use when OpenGL's library isn't loaded yet. This loads it.
  @ccall opengl32.wglGetCurrentContext()::Handle
  window = make_window("", WS_OVERLAPPEDWINDOW, 0, 0, 16, 16)
  window == C_NULL && problem("make a window")
  device = @ccall user32.GetDC(window::Handle)::Handle
  format = Ref(PixelFormat(sizeof(PixelFormat), 1, 0x25, 0, 32, ntuple(_ -> 0x00, 8), ntuple(_ -> 0x00, 5), 24, 8, 0, 0, 0, (0, 0, 0)))
  @ccall gdi32.SetPixelFormat(device::Handle, @ccall(gdi32.ChoosePixelFormat(device::Handle, format::Ref{PixelFormat})::Cint)::Cint, format::Ref{PixelFormat})::Cint
  context = @ccall opengl32.wglCreateContext(device::Handle)::Handle
  @ccall opengl32.wglMakeCurrent(device::Handle, context::Handle)::Cint
  choose_format[] = wgl("wglChoosePixelFormatARB")
  create_context[] = wgl("wglCreateContextAttribsARB")
  swap_interval[] = wgl("wglSwapIntervalEXT")
  @ccall opengl32.wglMakeCurrent(C_NULL::Handle, C_NULL::Handle)::Cint
  context == C_NULL || @ccall opengl32.wglDeleteContext(context::Handle)::Cint
  @ccall user32.ReleaseDC(window::Handle, device::Handle)::Cint
  @ccall user32.DestroyWindow(window::Handle)::Cint
  (choose_format[] == C_NULL || create_context[] == C_NULL) && (choose_format[] = C_NULL; error("This computer's graphics driver has no OpenGL 3.3"))
  nothing
end

"""
An OpenGL context for a window's `device`, with version 4.1, or 3.3 when that's
all that the graphics driver has. It's double buffered, with 8 bits of stencil,
which Skia clips with. It has the buffers and textures of `share` too.
"""
make_context(device::Handle, share::Handle=C_NULL) = begin
  wants = Cint[0x2001, 1, 0x2010, 1, 0x2011, 1, 0x2003, 0x2027, 0x2013, 0x202b, 0x2014, 24, 0x201b, 8, 0x2023, 8, 0]
  format, count = Ref{Cint}(0), Ref{UInt32}(0)
  choose, create = choose_format[], create_context[]
  @ccall $choose(device::Handle, wants::Ptr{Cint}, C_NULL::Handle, 1::UInt32, format::Ref{Cint}, count::Ref{UInt32})::Cint
  count[] == 0 && error("This computer's graphics driver has no kind of pixels that MiniFB can draw with")
  told = Ref(PixelFormat(sizeof(PixelFormat), 1, 0, 0, 0, ntuple(_ -> 0x00, 8), ntuple(_ -> 0x00, 5), 0, 0, 0, 0, 0, (0, 0, 0)))
  @ccall gdi32.DescribePixelFormat(device::Handle, format[]::Cint, sizeof(PixelFormat)::UInt32, told::Ref{PixelFormat})::Cint
  if @ccall(gdi32.GetPixelFormat(device::Handle)::Cint) == 0   # a window's kind of pixels can be set only once
    @ccall(gdi32.SetPixelFormat(device::Handle, format[]::Cint, told::Ref{PixelFormat})::Cint) == 0 && problem("set the kind of pixels of a window")
  end
  for (major, minor) in ((4, 1), (3, 3))
    context = @ccall $create(device::Handle, share::Handle, Cint[0x2091, major, 0x2092, minor, 0x9126, 1, 0]::Ptr{Cint})::Handle
    context == C_NULL || (devices[context] = device; return context)
  end
  problem("make an OpenGL 3.3 context")
end

"What each context draws on: its window's device, or the spare one's when it draws off the screen"
const devices = Dict{Handle,Handle}()
const spare_window = Ref{Handle}(C_NULL)
"The device of a window that nobody sees, for the contexts that draw off the screen"
spare() = begin
  spare_window[] == C_NULL && (spare_window[] = make_window("", WS_OVERLAPPEDWINDOW, 0, 0, 16, 16))
  @ccall user32.GetDC(spare_window[]::Handle)::Handle
end
offscreen(share::Handle) = try
  find_wgl!()
  make_context(spare(), share)
catch e
  @warn "Windows couldn't make an OpenGL context" exception=e maxlog=1
  C_NULL
end
use(c::Handle) = c == C_NULL ? @ccall(opengl32.wglMakeCurrent(C_NULL::Handle, C_NULL::Handle)::Cint) != 0 :
                 haskey(devices, c) && @ccall(opengl32.wglMakeCurrent(devices[c]::Handle, c::Handle)::Cint) != 0
destroy_context(c::Handle) = (delete!(devices, c); @ccall opengl32.wglDeleteContext(c::Handle)::Cint)
"A function of OpenGL. Those of version 1.1 are in Windows' own library, and the driver gives the rest."
proc(name::String) = (f = wgl(name); f == C_NULL ? something(Libdl.dlsym(Libdl.dlopen(opengl32), name, throw_error=false), C_NULL) : f)

use_context!(n::Native) =
  @ccall(opengl32.wglGetCurrentContext()::Handle) == n.system.context || use(n.system.context)

"Show or hide a window that's open. A hidden one is drawn, and it has the keyboard."
cloak!(window::Handle, hide::Bool) = begin
  value = Ref{Cint}(hide)
  @ccall(dwmapi.DwmSetWindowAttribute(window::Handle, 13::UInt32, value::Ref{Cint}, 4::UInt32)::Int32) == 0
end

show!(w::AbstractWindow) = begin
  find_wgl!()
  scale = Float32(w.screen.content_scale[1])
  style = WS_OVERLAPPEDWINDOW | WS_CLIP
  edges, work = frame_edges(style, scale), work_area(w)
  room = (min(round(Int, flt(w.size[1]) * scale), work.width - edges.left - edges.right),
          min(round(Int, flt(w.size[2]) * scale), work.height - edges.top - edges.bottom))
  x, y = initial_pos(w.position, edges, work, (scale, scale); windows=true)
  window = make_window(w.title, style, x - edges.left, y - edges.top, room[1] + edges.left + edges.right, room[2] + edges.top + edges.bottom)
  window == C_NULL && problem("make a window")
  device = @ccall user32.GetDC(window::Handle)::Handle
  n = try
    c = w.cursor.handle isa OwnCursor ? w.cursor.handle.handle : w.cursor.handle isa Handle ? w.cursor.handle : C_NULL
    Native(w, window, (x, y), room, scale, System(device, make_context(device), style, c, false, 0x0000, false, cloak!(window, true), (0, 0, 0, 0), (COLOUR_DEFAULT, COLOUR_DEFAULT), NOT_FULL, Keys[]))
  catch
    @ccall user32.DestroyWindow(window::Handle)::Cint
    rethrow()
  end
  GLContext.users[n.system.context] = 1
  use_context!(n)
  interval = swap_interval[]
  interval == C_NULL || @ccall $interval(0::Cint)::Cint
  n.scale = @ccall(user32.GetDpiForWindow(window::Handle)::UInt32) / 96f0
  measure!(n)
  opened!(w, n)
  @ccall shell32.DragAcceptFiles(window::Handle, 1::Cint)::Cvoid
  @ccall user32.ShowWindow(window::Handle, 1::Cint)::Cint
  @ccall user32.SetForegroundWindow(window::Handle)::Cint
  w
end

"Read where the inside of the window is, and how big"
measure!(n::Native) = begin
  r, p = Ref(Rect(0, 0, 0, 0)), Ref(Point(0, 0))
  @ccall user32.GetClientRect(n.handle::Handle, r::Ref{Rect})::Cint
  @ccall user32.ClientToScreen(n.handle::Handle, p::Ref{Point})::Cint
  n.room, n.place = (Int(r[].right), Int(r[].bottom)), (Int(p[].x), Int(p[].y))
  nothing
end

redraw(w::AbstractWindow) = draw_native(w) do n
  s = n.system
  # Julia can free memory on its other threads while the graphics driver takes its time
  @ccall gc_safe=true gdi32.SwapBuffers(s.device::Handle)::Cint
  if s.cloaked
    @ccall gc_safe=true dwmapi.DwmFlush()::Int32   # so that Windows has the frame before it shows the window
    s.cloaked = false
    cloak!(n.handle, false)
  end
end

shut!(w::AbstractWindow) = shut_native!(w) do n
  use(C_NULL)
  devices[n.system.context] = spare()   # something can still use the context
  GLContext.release!(n.system.context)
  @ccall user32.ReleaseDC(n.handle::Handle, n.system.device::Handle)::Cint
  @ccall user32.DestroyWindow(n.handle::Handle)::Cint
end
close!(w::AbstractWindow) = (close_native!(w); wake!())

# --- what Windows tells a window ------------------------------------------------------

down(key) = @ccall(user32.GetKeyState(key::Cint)::Int16) < 0

"The modifier keys that are down. Windows calls AltGr Ctrl and Alt together, and it's Alt alone here."
modifiers(altgr::Bool=false) = begin
  keys = Keys(0)
  down(VK_SHIFT) && (keys |= Keys.shft)
  (down(VK_RCONTROL) || (down(VK_LCONTROL) && !altgr)) && (keys |= Keys.ctrl)
  (down(VK_LMENU) || down(VK_RMENU)) && (keys |= Keys.opt)
  (down(VK_LWIN) || down(VK_RWIN)) && (keys |= Keys.cmd)
  keys
end

"""
What Windows calls with each message to a window, often in the middle of a call
of its own. An error can't pass through Windows, so it's logged here.
"""
function procedure(window::Handle, message::UInt32, wide::UInt, long::Int)::Int
  n = get(natives, window, nothing)
  if n !== nothing
    try
      answer = hear(n, message, wide, long)::Union{Nothing,Int}
      answer === nothing || return answer
    catch e
      @error "MiniFB couldn't handle a message from Windows" message exception=(e, catch_backtrace())
    end
  end
  @ccall gc_safe=true user32.DefWindowProcW(window::Handle, message::UInt32, wide::UInt, long::Int)::Int
end

"Note what a message says. It gives the answer for Windows, or nothing to have Windows do what it always does."
hear(n::Native, message::UInt32, wide::UInt, long::Int) = begin
  w, s = n.window, n.system
  if message == WM_MOUSEMOVE
    spot = (low(long), high(long))
    isempty(s.held) || lost_buttons!(n, wide, spot)
    hear_mouse(n, spot)
  elseif message == WM_SETCURSOR
    (low(long) == HTCLIENT || n.locked) || return nothing
    @ccall user32.SetCursor((n.locked ? C_NULL : s.cursor)::Handle)::Handle
    1
  elseif message in (WM_LBUTTONDOWN, WM_LBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP, WM_MBUTTONDOWN, WM_MBUTTONUP, WM_XBUTTONDOWN, WM_XBUTTONUP)
    hear_button(n, message, wide, (low(long), high(long)))
  elseif message == WM_MOUSEWHEEL || message == WM_MOUSEHWHEEL
    hear_wheel(n, message == WM_MOUSEHWHEEL, high(wide))
  elseif message == WM_MOUSELEAVE
    s.tracked = false
    note!(:leave, w)
    0
  elseif message in (WM_KEYDOWN, WM_SYSKEYDOWN, WM_KEYUP, WM_SYSKEYUP)
    hear_key(n, message, wide, long)
    # Windows itself answers to Alt-F4 and to Alt with the space bar
    message in (WM_SYSKEYDOWN, WM_SYSKEYUP) ? nothing : 0
  elseif message == WM_CHAR
    hear_text(n, wide % UInt16)
    0
  elseif message == WM_SYSCHAR
    wide == UInt(' ') ? nothing : 0   # Alt with a letter opens no menu here, and Windows would beep
  elseif message == WM_SYSCOMMAND
    wide & 0xfff0 == SC_KEYMENU && long != Int(' ') ? 0 : nothing   # Alt alone, or F10
  elseif message == WM_SIZE
    was = n.hidden
    n.hidden = wide == SIZE_MINIMIZED
    n.hidden && return 0
    size = (Int(long & 0xffff), Int((long >> 16) & 0xffff))
    if size != n.room
      n.room = size
      note!(:resize, w)
      draw_meanwhile!()
    elseif was
      note!(:stale, w)
    end
    0
  elseif message == WM_MOVE
    # Windows parks a minimised window far off the screen. `hidden` changes only after this message, both ways.
    @ccall(user32.IsIconic(n.handle::Handle)::Cint) == 0 || return 0
    n.place = (low(long), high(long))
    note!(:place, w)
    0
  elseif message == WM_DPICHANGED
    n.scale = (wide & 0xffff) / 96f0
    r = s.before == NOT_FULL ? unsafe_load(Ptr{Rect}(long)) : whole_screen(n.handle)
    @ccall user32.SetWindowPos(n.handle::Handle, C_NULL::Handle, r.left::Cint, r.top::Cint, (r.right - r.left)::Cint, (r.bottom - r.top)::Cint, (SWP_NOZORDER | SWP_NOACTIVATE)::UInt32)::Cint
    measure!(n)
    note!(:scale, w)
    0
  elseif message == WM_DISPLAYCHANGE
    if s.before != NOT_FULL
      r = whole_screen(n.handle)
      @ccall user32.SetWindowPos(n.handle::Handle, C_NULL::Handle, r.left::Cint, r.top::Cint, (r.right - r.left)::Cint, (r.bottom - r.top)::Cint, (SWP_NOZORDER | SWP_NOACTIVATE)::UInt32)::Cint
    end
    note!(:scale, w)
    nothing
  elseif message == WM_SETFOCUS || message == WM_KILLFOCUS
    front = message == WM_SETFOCUS
    front == n.focused && return 0
    n.focused = front
    s.altgr = false
    n.locked && (front ? hold_pointer!(n) : free_pointer!())
    note!(:focus, w; down=front)
    0
  elseif message == WM_PAINT
    note!(:stale, w)
    nothing
  elseif message == WM_ERASEBKGND
    1   # The next frame covers all of it
  elseif message == WM_ENTERSIZEMOVE || message == WM_ENTERMENULOOP
    @ccall user32.SetTimer(n.handle::Handle, MEANWHILE::UInt, 8::UInt32, C_NULL::Handle)::UInt
    nothing
  elseif message == WM_EXITSIZEMOVE || message == WM_EXITMENULOOP
    @ccall user32.KillTimer(n.handle::Handle, MEANWHILE::UInt)::Cint
    nothing
  elseif message == WM_TIMER && wide == MEANWHILE
    draw_meanwhile!()
    0
  elseif message == WM_CLOSE
    note!(:close, w)
    0
  elseif message == WM_DROPFILES
    hear_files(n, handle(wide))
    0
  elseif message == WM_QUERYENDSESSION
    all(allow_close, copy(windows)) ? 1 : 0   # The person signs out. A window that says no keeps them from losing work.
  elseif message == WM_ENDSESSION && wide != 0
    foreach(shut!, copy(windows))             # The program ends as soon as this returns
    0
  end
end

hear_mouse(n::Native, spot) = begin
  s = n.system
  if !s.tracked
    s.tracked = true
    @ccall user32.TrackMouseEvent(Ref(Track(sizeof(Track), 2, n.handle, 0))::Ref{Track})::Cint
  end
  if n.locked
    n.focused || return 0
    middle = n.room .÷ 2
    spot == middle && return 0   # the pointer that `hold_pointer!` put back
    n.far = n.far .+ (spot .- middle)
    hold_pointer!(n)
    note!(:move, n.window; x=n.far[1], y=n.far[2], mods=modifiers(s.altgr))
  else
    note!(:move, n.window; x=spot[1], y=spot[2], mods=modifiers(s.altgr))
  end
  0
end

hear_button(n::Native, message, wide, spot) = begin
  extra = message in (WM_XBUTTONDOWN, WM_XBUTTONUP)
  pressed = message in (WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN, WM_XBUTTONDOWN)
  key = extra ? (high(wide) == 1 ? Keys.mouse_back : Keys.mouse_forward) :
        message in (WM_LBUTTONDOWN, WM_LBUTTONUP) ? Keys.mouse_left :
        message in (WM_RBUTTONDOWN, WM_RBUTTONUP) ? Keys.mouse_right : Keys.mouse_middle
  held = n.system.held
  filter!(!=(key), held)
  pressed && push!(held, key)
  # A drag that goes past the window's edge still belongs to it, until every button is up
  if pressed
    @ccall user32.SetCapture(n.handle::Handle)::Handle
  elseif wide & 0x73 == 0
    @ccall user32.ReleaseCapture()::Cint
  end
  n.locked && (spot = n.far)
  note!(:button, n.window; key, down=pressed, x=spot[1], y=spot[2], mods=modifiers(n.system.altgr))
  extra ? 1 : 0
end

# The bit for each button in what Windows says with a move of the mouse
const HELD_BITS = (Keys.mouse_left => 0x01, Keys.mouse_right => 0x02, Keys.mouse_middle => 0x10, Keys.mouse_back => 0x20, Keys.mouse_forward => 0x40)

"""
Note each button that has come up since the last move, when the window didn't
hear it. Another window had the mouse by then, as one does after Alt-Tab in the
middle of a drag, and the drag would go on with no button down.
"""
lost_buttons!(n::Native, wide, spot) =
  for (key, bit) in HELD_BITS
    key in n.system.held && wide & bit == 0 || continue
    filter!(!=(key), n.system.held)
    note!(:button, n.window; key, down=false, x=spot[1], y=spot[2], mods=modifiers(n.system.altgr))
  end

"How many lines, or letters, the person's settings scroll by for one notch of a wheel. Windows starts with 3."
per_notch(across::Bool) = begin
  lines = Ref{UInt32}(3)
  @ccall user32.SystemParametersInfoW((across ? 0x006c : 0x0068)::UInt32, 0::UInt32, lines::Ref{UInt32}, 0::UInt32)::Cint
  1 <= lines[] <= 100 ? lines[] / 3 : 1.0
end

hear_wheel(n::Native, across::Bool, turn::Int) = begin
  notches = turn / 120
  wheel = turn % 120 == 0
  # Windows makes a pinch on a touchpad into a wheel with Ctrl, and no Ctrl key is down
  if !across && down(VK_CONTROL) && @ccall(user32.GetAsyncKeyState(VK_CONTROL::Cint)::Int16) >= 0
    note!(:pinch, n.window; x=exp(notches / 4))
    return 0
  end
  notches *= per_notch(across)
  note!(:scroll, n.window; x=across ? -notches : 0.0, y=across ? 0.0 : notches, down=wheel, mods=modifiers(n.system.altgr))
  0
end

"""
Windows sends a Ctrl that nobody pressed just before AltGr, at the same time to
the millisecond. Without this, AltGr-E for € would be the shortcut Ctrl-Alt-E.
"""
comes_with_altgr(message) = begin
  next = Ref(Msg(C_NULL, 0, 0, 0, 0, Point(0, 0), 0))
  @ccall(user32.PeekMessageW(next::Ref{Msg}, C_NULL::Handle, 0::UInt32, 0::UInt32, 0::UInt32)::Cint) == 0 && return false
  m = next[]
  m.message in (WM_KEYDOWN, WM_SYSKEYDOWN, WM_KEYUP, WM_SYSKEYUP) && m.wide == 0x12 && (m.long >> 24) & 1 == 1 &&
    m.time == @ccall(user32.GetMessageTime()::Clong) % UInt32
end

hear_key(n::Native, message, wide, long) = begin
  s = n.system
  wide == VK_PROCESSKEY && return nothing   # an input method took it
  code = Int((long >> 16) & 0x1ff)
  if code == 0   # a program made the key, such as a keyboard on the screen, and gave no place
    place = Int(@ccall user32.MapVirtualKeyW(wide::UInt32, 4::UInt32)::UInt32)
    code = place & 0xff | (place > 0xff ? 0x100 : 0)
  end
  pressed = message in (WM_KEYDOWN, WM_SYSKEYDOWN)
  if code == 0x1d && comes_with_altgr(message)
    s.altgr = pressed
    return nothing
  end
  key = get(SCAN_CODES, code, nothing)
  # The Pause key and a few others have no name in `Keys`, but the modifiers may have changed
  key === nothing && return note!(:stale, n.window; mods=modifiers(s.altgr))
  note!(:key, n.window; key, code, down=pressed, again=pressed && (long >> 30) & 1 == 1, mods=modifiers(s.altgr))
end

hear_text(n::Native, unit::UInt16) = begin
  s = n.system
  if 0xd800 <= unit <= 0xdbff
    s.pair = unit
    return nothing
  end
  text = 0xdc00 <= unit <= 0xdfff ? (s.pair == 0 ? "" : transcode(String, [s.pair, unit])) : string(Char(unit))
  s.pair = 0x0000
  # Ctrl with a letter, Enter, Tab and Backspace come here too. They're keys, and not text.
  (isempty(text) || iscntrl(text[1])) && return nothing
  note!(:text, n.window; text)
end

"The paths of the files that were dropped or copied"
file_paths(drop::Handle) = begin
  count = @ccall shell32.DragQueryFileW(drop::Handle, 0xffffffff::UInt32, C_NULL::Ptr{UInt16}, 0::UInt32)::UInt32
  map(0:Int(count)-1) do i
    room = @ccall shell32.DragQueryFileW(drop::Handle, i::UInt32, C_NULL::Ptr{UInt16}, 0::UInt32)::UInt32
    path = zeros(UInt16, room + 1)
    @ccall shell32.DragQueryFileW(drop::Handle, i::UInt32, path::Ptr{UInt16}, length(path)::UInt32)::UInt32
    transcode(String, path[1:end-1])
  end
end

hear_files(n::Native, drop::Handle) = begin
  paths = file_paths(drop)
  spot = Ref(Point(0, 0))
  @ccall shell32.DragQueryPoint(drop::Handle, spot::Ref{Point})::Cint
  @ccall shell32.DragFinish(drop::Handle)::Cvoid
  note!(:move, n.window; x=spot[].x, y=spot[].y)   # so that the window knows where they were dropped
  note!(:files, n.window; text=join(paths, '\0'))
end

# --- waiting --------------------------------------------------------------------------

wake!() = begin
  woken[] = true
  wake_event[] == C_NULL || @ccall kernel32.SetEvent(wake_event[]::Handle)::Cint
  nothing
end

"Have Windows give each message that has come to its window"
poll_events() = begin
  m = Ref(Msg(C_NULL, 0, 0, 0, 0, Point(0, 0), 0))
  while @ccall(user32.PeekMessageW(m::Ref{Msg}, C_NULL::Handle, 0::UInt32, 0::UInt32, 1::UInt32)::Cint) != 0
    if m[].message == 0x0012   # WM_QUIT
      quit_asked[] = true
      continue
    end
    @ccall user32.TranslateMessage(m::Ref{Msg})::Cint
    # A drag of the window lasts as long as this call, and other threads can free memory meanwhile
    @ccall gc_safe=true user32.DispatchMessageW(m::Ref{Msg})::Int
  end
  nothing
end

const FOREVER = 0xffffffff
"Wait for a message, for `wake!`, or for `ms` to pass. With `timer`, `frame_timer` ends the wait too."
wait_for_message(ms::UInt32, timer::Bool=false) = begin
  Threads.threadid() == 1 || error("MiniFB waits for input on the main thread only")
  handles = Handle[wake_event[], frame_timer[]]
  # 0x04ff is every kind of message, and 4 counts those that came before the wait
  @ccall gc_safe=true user32.MsgWaitForMultipleObjectsEx((timer ? 2 : 1)::UInt32, handles::Ptr{Handle}, ms::UInt32, 0x04ff::UInt32, 4::UInt32)::UInt32
  poll_events()
end

wait_events(seconds=Inf) = wait_for_message(isinf(seconds) ? FOREVER : ceil(UInt32, clamp(1000seconds, 0, 1e9)))

"The time in the ticks that Windows counts frames with, and how many there are in a second"
ticks() = (t = Ref{Int64}(0); @ccall(kernel32.QueryPerformanceCounter(t::Ref{Int64})::Cint); t[])
tick_rate() = (t = Ref{Int64}(0); @ccall(kernel32.QueryPerformanceFrequency(t::Ref{Int64})::Cint); t[])

"When the screen last began a new frame, in ticks, and how many ticks a frame takes. Nothing when Windows can't say."
screen_beat() = begin
  info = zeros(UInt8, TIMING_SIZE)
  GC.@preserve info begin
    unsafe_store!(Ptr{UInt32}(pointer(info)), UInt32(TIMING_SIZE))
    @ccall(dwmapi.DwmGetCompositionTimingInfo(C_NULL::Handle, info::Ptr{UInt8})::Int32) == 0 || return nothing
    at(offset) = Int64(ltoh(unsafe_load(Ptr{UInt64}(pointer(info) + offset))))
    period, last = at(12), at(28)
    period > 0 ? (last, period) : nothing
  end
end
const TIMING_SIZE = 33 * 8 + 7 * 4   # a DWM_TIMING_INFO, which has no gaps between its fields

"""
Wait until just after the screen has begun its next frame, or for input. A frame
that starts then has all of the time until the one after to be drawn in. Input
ends the wait, and the window is drawn with it.
"""
wait_animating() = begin
  beat, now, rate = screen_beat(), ticks(), tick_rate()
  last, period = beat === nothing ? (nothing, 1 / 60) : (beat[1] / rate + 0.0002, beat[2] / rate)
  left = next_frame!(now / rate, period, last) - now / rate
  left <= 0 && return poll_events()
  after = Ref{Int64}(-max(1, round(Int64, 10_000_000left)))   # less than 0 is from now, in tenths of a microsecond
  @ccall kernel32.SetWaitableTimer(frame_timer[]::Handle, after::Ref{Int64}, 0::Cint, C_NULL::Handle, C_NULL::Handle, 0::Cint)::Cint
  wait_for_message(UInt32(50), true)
end

const fine_clock = Ref(false)
"Have Windows' clock keep time to a millisecond while a window animates. It costs power, so it's only then."
set_animating!(on::Bool) = begin
  fine_clock[] == on && return nothing
  fine_clock[] = on
  on ? @ccall(winmm.timeBeginPeriod(1::UInt32)::UInt32) : @ccall(winmm.timeEndPeriod(1::UInt32)::UInt32)
  nothing
end
drain_events!() = tell_windows!()
has_pending_events() = Shared.has_pending_events()
should_close(w::AbstractWindow) = Shared.should_close(w)
framebuffer_size(w::AbstractWindow) = Shared.framebuffer_size(w)
is_focused(w::AbstractWindow) = Shared.is_focused(w)
scrolled_by_wheel() = by_wheel[]

# --- what the program can ask of a window ------------------------------------------------

native_handle(w::AbstractWindow) = w.handle
make_context_current(w::AbstractWindow) = (n = native(w); n === nothing || use_context!(n); nothing)

apply_cursor!(w::AbstractWindow, c::Cursor) = begin
  n = native(w)
  n === nothing && return nothing
  n.system.cursor = c.handle isa OwnCursor ? c.handle.handle : c.handle isa Handle ? c.handle : C_NULL
  spot, r = Ref(Point(0, 0)), Ref(Rect(0, 0, 0, 0))
  @ccall user32.GetCursorPos(spot::Ref{Point})::Cint
  @ccall user32.ScreenToClient(n.handle::Handle, spot::Ref{Point})::Cint
  inside = 0 <= spot[].x < n.room[1] && 0 <= spot[].y < n.room[2]
  inside && !n.locked && @ccall user32.SetCursor(n.system.cursor::Handle)::Handle
  nothing
end

"A cursor from the pixels of `image`, which Windows wants as rows of blue, green, red and alpha"
own_cursor(image::AbstractMatrix, spot::Vec2{px}) = begin
  high_, wide_ = size(image)
  (high_ == 0 || wide_ == 0) && return nothing
  info = Ref(BitmapInfo(40, wide_, -high_, 1, 32, ntuple(_ -> UInt32(0), 6)))
  bits = Ref{Ptr{UInt32}}(C_NULL)
  screen = @ccall user32.GetDC(C_NULL::Handle)::Handle
  colour = @ccall gdi32.CreateDIBSection(screen::Handle, info::Ref{BitmapInfo}, 0::UInt32, bits::Ref{Ptr{UInt32}}, C_NULL::Handle, 0::UInt32)::Handle
  @ccall user32.ReleaseDC(C_NULL::Handle, screen::Handle)::Cint
  colour == C_NULL && return nothing
  for row in 1:high_, column in 1:wide_
    r, g, b, a = unpack(image[row, column])
    unsafe_store!(bits[], UInt32(a) << 24 | UInt32(r) << 16 | UInt32(g) << 8 | b, (row - 1) * wide_ + column)
  end
  mask = @ccall gdi32.CreateBitmap(wide_::Cint, high_::Cint, 1::UInt32, 1::UInt32, C_NULL::Handle)::Handle
  icon = Ref(IconInfo(0, clamp(int(spot[1]), 0, wide_ - 1), clamp(int(spot[2]), 0, high_ - 1), mask, colour))
  made = @ccall user32.CreateIconIndirect(icon::Ref{IconInfo})::Handle
  @ccall gdi32.DeleteObject(colour::Handle)::Cint
  @ccall gdi32.DeleteObject(mask::Handle)::Cint
  made == C_NULL ? nothing : OwnCursor(made)
end

destroy_unused_cursors!() =
  for h in take_unused_cursors!()
    h isa OwnCursor && @ccall user32.DestroyCursor(h.handle::Handle)::Cint
  end

apply_title!(w::AbstractWindow, title::String) = begin
  w.handle == C_NULL || @ccall user32.SetWindowTextW(w.handle::Handle, wide(title)::Ptr{UInt16})::Cint
  nothing
end
apply_position!(w::AbstractWindow, place::Vec2{px}) = begin
  n = native(w)
  n === nothing && return nothing
  edges = frame_edges(n.system.style, n.scale)
  x, y = round(Int, flt(place[1]) * n.scale) - edges.left, round(Int, flt(place[2]) * n.scale) - edges.top
  @ccall user32.SetWindowPos(n.handle::Handle, C_NULL::Handle, x::Cint, y::Cint, 0::Cint, 0::Cint, (SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE)::UInt32)::Cint
  nothing
end
set_room!(n::Native, room) = begin
  edges = frame_edges(n.system.style, n.scale)
  @ccall user32.SetWindowPos(n.handle::Handle, C_NULL::Handle, 0::Cint, 0::Cint, (room[1] + edges.left + edges.right)::Cint, (room[2] + edges.top + edges.bottom)::Cint,
                             (SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE)::UInt32)::Cint
  nothing
end
apply_size!(w::AbstractWindow, size::Vec2{px}) = begin
  n = native(w)
  n === nothing || set_room!(n, (round(Int, flt(size[1]) * n.scale), round(Int, flt(size[2]) * n.scale)))
  nothing
end
trigger_live_resize!(w::AbstractWindow, width::Integer, height::Integer) = begin
  n = native(w)
  n === nothing && return nothing
  set_room!(n, (Int(width), Int(height)))
  draw_meanwhile!()
end

front!(w::AbstractWindow) = begin
  w.handle == C_NULL && return w
  @ccall(user32.IsIconic(w.handle::Handle)::Cint) == 0 || @ccall user32.ShowWindow(w.handle::Handle, 9::Cint)::Cint
  @ccall user32.BringWindowToTop(w.handle::Handle)::Cint
  @ccall user32.SetForegroundWindow(w.handle::Handle)::Cint
  @ccall user32.SetFocus(w.handle::Handle)::Handle
  stale!(w)
  w
end

is_full_screen(w::AbstractWindow) = (n = native(w); n !== nothing && n.system.before != NOT_FULL)

"All of the screen that most of the window is on, with the part behind the taskbar"
whole_screen(window) = monitor_info(@ccall user32.MonitorFromWindow(window::Handle, 2::UInt32)::Handle).all

"""
Have window `w` fill its screen with no frame and with no taskbar, or with
`on` false put it back where it was, and as big. Windows keeps the taskbar
behind a window that's as big as its screen.
"""
full_screen!(w::AbstractWindow, on::Bool) = begin
  n = native(w)
  (n === nothing || is_full_screen(w) == on) && return w
  s, window = n.system, n.handle
  style(new) = @ccall user32.SetWindowLongW(window::Handle, (-16)::Cint, new::UInt32)::Int32
  now = @ccall(user32.GetWindowLongW(window::Handle, (-16)::Cint)::Int32) % UInt32
  if on
    place = Ref((UInt32(44), ntuple(_ -> 0x00000000, 10)...))
    @ccall(user32.GetWindowPlacement(window::Handle, place::Ref{NTuple{11,UInt32}})::Cint) == 0 && return w
    s.before = place[]
    r = whole_screen(window)
    s.style &= ~WS_OVERLAPPEDWINDOW
    style(now & ~WS_OVERLAPPEDWINDOW)
    @ccall user32.SetWindowPos(window::Handle, C_NULL::Handle, r.left::Cint, r.top::Cint, (r.right - r.left)::Cint, (r.bottom - r.top)::Cint,
                               (SWP_NOOWNERZORDER | SWP_FRAMECHANGED)::UInt32)::Cint
  else
    place = Ref(s.before)
    s.before = NOT_FULL
    s.style |= WS_OVERLAPPEDWINDOW
    style(now | WS_OVERLAPPEDWINDOW)
    @ccall user32.SetWindowPlacement(window::Handle, place::Ref{NTuple{11,UInt32}})::Cint
    @ccall user32.SetWindowPos(window::Handle, C_NULL::Handle, 0::Cint, 0::Cint, 0::Cint, 0::Cint,
                               (SWP_NOSIZE | SWP_NOMOVE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED)::UInt32)::Cint
  end
  stale!(w)
  w
end

"""
Have the mouse move window `w` until its button comes up. Windows does it, with
its own places to drop a window at the screen's edges. It starts once the loop
waits again, so the window can draw meanwhile. The window never hears the
button go up: Windows takes that.
"""
drag_by_mouse!(w::AbstractWindow) = begin
  n = native(w)
  n === nothing && return w
  filter!(!=(Keys.mouse_left), n.system.held)
  @ccall user32.ReleaseCapture()::Cint
  @ccall user32.PostMessageW(n.handle::Handle, WM_NCLBUTTONDOWN::UInt32, HTCAPTION::UInt, 0::Int)::Cint
  w
end

terminate!() = begin
  foreach(shut!, copy(windows))
  destroy_unused_cursors!()
  nothing
end

cursor_pos(w::AbstractWindow) = begin
  n = native(w)
  n === nothing && return w.mouse
  n.locked && return logical(n, n.far)
  spot = Ref(Point(0, 0))
  @ccall user32.GetCursorPos(spot::Ref{Point})::Cint
  @ccall user32.ScreenToClient(n.handle::Handle, spot::Ref{Point})::Cint
  logical(n, (spot[].x, spot[].y))
end
set_cursor_pos!(w::AbstractWindow, x, y) = begin
  n = native(w)
  n === nothing && return w
  spot = (Float64(flt(x)) * n.scale, Float64(flt(y)) * n.scale)
  n.locked ? (n.far = spot) : put_pointer!(n, round.(Int, spot))
  w
end
put_pointer!(n::Native, spot) = begin
  p = Ref(Point(spot...))
  @ccall user32.ClientToScreen(n.handle::Handle, p::Ref{Point})::Cint
  @ccall user32.SetCursorPos(p[].x::Cint, p[].y::Cint)::Cint
end

"Put the pointer back in the middle of the window, and let it go nowhere else"
hold_pointer!(n::Native) = begin
  put_pointer!(n, n.room .÷ 2)
  a, b = Ref(Point(0, 0)), Ref(Point(n.room...))
  @ccall user32.ClientToScreen(n.handle::Handle, a::Ref{Point})::Cint
  @ccall user32.ClientToScreen(n.handle::Handle, b::Ref{Point})::Cint
  @ccall user32.ClipCursor(Ref(Rect(a[].x, a[].y, b[].x, b[].y))::Ref{Rect})::Cint
  @ccall user32.SetCursor(C_NULL::Handle)::Handle
end
free_pointer!() = @ccall user32.ClipCursor(C_NULL::Handle)::Cint
lock_cursor!(w::AbstractWindow, locked::Bool) = begin
  n = native(w)
  (n === nothing || n.locked == locked) && return w
  if locked
    spot = cursor_pos(w)
    n.far = (Float64(flt(spot[1])) * n.scale, Float64(flt(spot[2])) * n.scale)
    n.locked = true
    n.focused && hold_pointer!(n)
  else
    n.locked = false
    free_pointer!()
    put_pointer!(n, round.(Int, clamp.(n.far, 0, n.room .- 1)))
    @ccall user32.SetCursor(n.system.cursor::Handle)::Handle
  end
  w
end

cmd_sides(::AbstractWindow) = cmd_sides()
cmd_sides() = (down(VK_LCONTROL), down(VK_RCONTROL))   # Ctrl does on Windows what ⌘ does on a Mac

"Have the list of words that an input method offers open under the caret"
set_ime_rect!(w::AbstractWindow, x, y, width, height) = begin
  n = native(w)
  n === nothing && return w
  spot = map(v -> round(Int, flt(v) * n.scale), (x, y, width, height))
  spot == n.system.spot && return w
  n.system.spot = spot
  method = @ccall imm32.ImmGetContext(n.handle::Handle)::Handle
  method == C_NULL && return w
  left, top, wide_, high_ = spot
  area = Rect(left, top, left + max(1, wide_), top + high_)
  @ccall imm32.ImmSetCompositionWindow(method::Handle, Ref(Composition(0x0020, Point(left, top), area))::Ref{Composition})::Cint
  @ccall imm32.ImmSetCandidateWindow(method::Handle, Ref(Candidates(0, 0x0080, Point(left, top), area))::Ref{Candidates})::Cint
  @ccall imm32.ImmReleaseContext(n.handle::Handle, method::Handle)::Cint
  w
end

"Have Windows draw the title bar dark, or light. Its number for that was 19 before 2020."
set_dark!(w::AbstractWindow, dark::Bool) = begin
  n = native(w)
  n === nothing || any((20, 19)) do what
    @ccall(dwmapi.DwmSetWindowAttribute(n.handle::Handle, what::UInt32, Ref{Cint}(dark)::Ref{Cint}, 4::UInt32)::Int32) == 0
  end
  w
end

"A colour as Windows has it: blue, green and red, from the top"
colour_ref(c) = (part(x) = round(UInt32, 255clamp(Float64(x), 0, 1)); part(blue(c)) << 16 | part(green(c)) << 8 | part(red(c)))

"Have Windows draw the title bar in the colour `bar`, and its words in `words`. Windows 11 can, and Windows 10 keeps its own colours."
set_bar_colour!(w::AbstractWindow, bar, words) = begin
  n = native(w)
  n === nothing && return w
  asked = (colour_ref(bar), colour_ref(words))
  n.system.bar == asked && return w
  n.system.bar = asked
  for (what, colour) in zip((35, 36), asked)
    @ccall dwmapi.DwmSetWindowAttribute(n.handle::Handle, what::UInt32, Ref(colour)::Ref{UInt32}, 4::UInt32)::Int32
  end
  w
end
set_opaque!(::AbstractWindow, ::Bool) = false   # every window here is opaque
register_drag_types!(w::AbstractWindow, ::AbstractVector{<:AbstractString}) = w
set_drag_handler!(_, _) = nothing

# --- the clipboard --------------------------------------------------------------------------

"Run `f` with the clipboard open. Only one program can have it open, so this tries for a tenth of a second."
with_clipboard(f, otherwise) = begin
  owner = isempty(windows) ? C_NULL : windows[1].handle
  for _ in 1:20
    if @ccall(user32.OpenClipboard(owner::Handle)::Cint) != 0
      try
        return f()
      finally
        @ccall user32.CloseClipboard()::Cint
      end
    end
    Libc.systemsleep(0.005)
  end
  otherwise
end

clipboard(::AbstractWindow) = clipboard()
clipboard() = with_clipboard("") do
  memory = @ccall user32.GetClipboardData(CF_UNICODETEXT::UInt32)::Handle
  memory == C_NULL && return ""
  text = Ptr{UInt16}(@ccall kernel32.GlobalLock(memory::Handle)::Handle)
  text == C_NULL && return ""
  try
    most = Int(@ccall kernel32.GlobalSize(memory::Handle)::Csize_t) ÷ 2
    count = something(findfirst(i -> unsafe_load(text, i) == 0, 1:most), most + 1) - 1
    replace(transcode(String, unsafe_wrap(Array, text, count)), "\r\n" => "\n")
  finally
    @ccall kernel32.GlobalUnlock(memory::Handle)::Cint
  end
end

clipboard_files() = with_clipboard(String[]) do
  drop = @ccall user32.GetClipboardData(CF_HDROP::UInt32)::Handle
  drop == C_NULL ? String[] : file_paths(drop)
end

"The bytes that the clipboard, which is open, holds as `kind`, or nothing"
copied_as(kind::UInt32) = begin
  memory = @ccall user32.GetClipboardData(kind::UInt32)::Handle
  memory == C_NULL && return nothing
  place = Ptr{UInt8}(@ccall kernel32.GlobalLock(memory::Handle)::Handle)
  place == C_NULL && return nothing
  try
    copy(unsafe_wrap(Array, place, Int(@ccall kernel32.GlobalSize(memory::Handle)::Csize_t)))
  finally
    @ccall kernel32.GlobalUnlock(memory::Handle)::Cint
  end
end

clipboard_picture() = begin
  # A web browser and Windows' own screenshots give a PNG file. Every program's picture is there as a bitmap too.
  png = @ccall user32.RegisterClipboardFormatW(wide("PNG")::Ptr{UInt16})::UInt32
  with_clipboard(nothing) do
    data = png == 0 ? nothing : copied_as(png)
    data === nothing || return ("png", data)
    data = copied_as(CF_DIB)
    data === nothing || length(data) < 40 ? nothing : ("bmp", bitmap_file(data))
  end
end

"The bytes of a .bmp file with the bitmap `data`, which has no start of a file: its size, and where its pixels are"
bitmap_file(data::Vector{UInt8}) = begin
  number(T, at) = GC.@preserve data unsafe_load(Ptr{T}(pointer(data, at + 1)))
  head, bits, packing, colours = Int(number(UInt32, 0)), Int(number(UInt16, 14)), number(UInt32, 16), Int(number(UInt32, 32))
  bits <= 8 && colours == 0 && (colours = 1 << bits)
  masks = head == 40 ? (packing == 3 ? 12 : packing == 6 ? 16 : 0) : 0
  out = IOBuffer()
  write(out, "BM", UInt32(14 + length(data)), UInt32(0), UInt32(14 + head + masks + 4 * colours), data)
  take!(out)
end

clipboard!(::AbstractWindow, text::AbstractString) = clipboard!(text)
clipboard!(text::AbstractString) = with_clipboard(nothing) do
  units = wide(replace(String(text), "\r\n" => "\n", '\n' => "\r\n"))   # Windows' own programs want both characters
  @ccall user32.EmptyClipboard()::Cint
  put!_(CF_UNICODETEXT, units)
  nothing
end

"Put `data` on the clipboard, which is open, as `kind`. True when Windows took it."
put!_(kind::UInt32, data::Vector) = begin
  memory = @ccall kernel32.GlobalAlloc(2::UInt32, sizeof(data)::Csize_t)::Handle
  memory == C_NULL && return false
  place = @ccall kernel32.GlobalLock(memory::Handle)::Handle
  GC.@preserve data unsafe_copyto!(Ptr{UInt8}(place), Ptr{UInt8}(pointer(data)), sizeof(data))
  @ccall kernel32.GlobalUnlock(memory::Handle)::Cint
  # The clipboard owns the memory once it has it
  @ccall(user32.SetClipboardData(kind::UInt32, memory::Handle)::Handle) == C_NULL || return true
  @ccall kernel32.GlobalFree(memory::Handle)::Handle
  false
end

# A PNG file is what web browsers and Office take. Paint and older programs take the bitmap, and Windows makes the older kinds of it.
clipboard_picture!(png::Vector{UInt8}) = begin
  plain = bitmap(png)
  plain === nothing && return false
  kind = @ccall user32.RegisterClipboardFormatW(wide("PNG")::Ptr{UInt16})::UInt32
  with_clipboard(false) do
    @ccall user32.EmptyClipboard()::Cint
    kind == 0 || put!_(kind, png)
    put!_(CF_DIB, plain)
  end
end

"""
The picture in the bytes of a PNG file as Windows keeps one on the clipboard:
how big it is, then its rows from the last to the first. Such a picture can't
be clear, so what's clear in it is white. Nothing when it isn't a picture.
"""
bitmap(png::Vector{UInt8}) = begin
  data = GC.@preserve png Skia.sk_data_new_with_copy(pointer(png), Csize_t(length(png)))
  image = Skia.sk_image_new_from_encoded(data)
  Skia.sk_data_unref(data)
  image == C_NULL && return nothing
  w, h = Int(Skia.sk_image_get_width(image)), Int(Skia.sk_image_get_height(image))
  pixels = Matrix{UInt32}(undef, w, h)
  info = Ref(Skia.sk_image_info_t(C_NULL, Skia.SK_COLOR_TYPE_BGRA_8888, Skia.SK_ALPHA_TYPE_PREMUL, w, h))
  read = GC.@preserve info pixels Skia.sk_image_read_pixels(image, pointer_from_objref(info), pointer(pixels), Csize_t(4w), Cint(0), Cint(0), Skia.sk_image_caching_hint_t(0))
  Skia.sk_image_unref(image)
  read || return nothing
  # Each colour is multiplied by how solid it is already, so the rest of it is white
  white(p) = (rest = 0xff - p >> 24; p + (rest << 24 | rest << 16 | rest << 8 | rest))
  out = IOBuffer(sizehint=40 + 4w * h)
  write(out, UInt32(40), Int32(w), Int32(h), UInt16(1), UInt16(32), UInt32(0), UInt32(4w * h), zeros(UInt32, 4))
  for row in h:-1:1
    write(out, map(white, view(pixels, :, row)))
  end
  take!(out)
end

"Forget what an earlier start of MiniFB left, as when an app that was built starts"
forget_native!() = Shared.forget!()

function __init__()
  foreach(r -> r[] = C_NULL, (wake_event, frame_timer, instance, choose_format, create_context, swap_interval, spare_window))
  empty!(found)
  empty!(devices)
  fine_clock[] = false
  nothing
end
