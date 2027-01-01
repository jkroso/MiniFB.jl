# Linux's own windows, for MiniFB.jl. It calls Xlib straight from Julia, with no
# GLFW and no library to compile. OpenGL draws them, through GLX. A desktop that
# runs Wayland shows them too, through its Xwayland.
#
# What it does that GLFW's windows don't:
# - A touchpad scrolls by as little as a finger moves, and a pinch zooms. Those
#   come from version 2 of X's input extension.
# - Sizes and places are in logical pixels, so a screen of twice the detail shows
#   a window at the size it should have.
# - Julia's garbage collector can run while a frame waits for the screen.
# - The desktop waits for a frame of the new size while you drag a window's edge,
#   so the edge and what's inside move together.
@use Libdl
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8
@use "./types"...
@use "./native"...
@use "./native" => Shared
@use "./context" => GLContext

const libX11, libXi, libXrandr, libXcursor, libXext, libGL =
  "libX11.so.6", "libXi.so.6", "libXrandr.so.2", "libXcursor.so.1", "libXext.so.6", "libGL.so.1"

const Display = Ptr{Cvoid}
const XID = Culong   # a window, a cursor, an atom or any other thing that the X server has

# --- the numbers of X --------------------------------------------------------------

const KeyPressed, KeyReleased, ButtonPressed, ButtonReleased, MotionNotify, EnterNotify, LeaveNotify = 2, 3, 4, 5, 6, 7, 8
const FocusIn, FocusOut, Expose, UnmapNotify, MapNotify, ConfigureNotify = 9, 10, 12, 18, 19, 22
const PropertyNotify, SelectionClear, SelectionRequest, SelectionNotify, ClientMessage, GenericEvent = 28, 29, 30, 31, 33, 35
const XI_DeviceChanged, XI_ButtonPress, XI_ButtonRelease, XI_Motion = 1, 4, 5, 6
const XI_PinchBegin, XI_PinchUpdate = 27, 28
# Keys, buttons, the mouse going in and out, its moves, drawing, changes of place and size, focus and properties
const EVENTS = Clong(0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20 | 0x40 | 0x8000 | 0x20000 | 0x200000 | 0x400000)
const ShiftMask, LockMask, ControlMask, Mod1Mask, Mod4Mask = 0x01, 0x02, 0x04, 0x08, 0x40
const POINTER_EMULATED = 1 << 16   # a button press that X made from a scroll

# The keys by their place on the keyboard, as `Keys` is on a Mac. These are the
# numbers that Linux gives them, and X adds 8.
const KEY_CODES = begin
  row(from, names) = [from + i - 1 + 8 => getproperty(Keys, Symbol(n)) for (i, n) in enumerate(names)]
  Dict{Int,Keys}(vcat(
    row(1, ["escape", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "minus", "equal", "backspace", "tab"]),
    row(16, ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p", "left_bracket", "right_bracket", "enter", "ctrl"]),
    row(30, ["a", "s", "d", "f", "g", "h", "j", "k", "l", "semicolon", "apostrophe", "tilde", "shft", "backslash"]),
    row(44, ["z", "x", "c", "v", "b", "n", "m", "comma", "period", "slash", "shft", "times", "opt", "space", "capslock"]),
    row(59, ["f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10"]),
    row(71, ["num7", "num8", "num9", "minus", "num4", "num5", "num6", "plus", "num1", "num2", "num3", "num0", "period"]),
    row(87, ["f11", "f12"]),
    row(96, ["enter", "ctrl", "slash"]),
    row(102, ["home", "up", "pageup", "left", "right", "_end", "down", "pagedown", "insert", "delete"]),
    row(183, ["f13", "f14", "f15", "f16", "f17", "f18", "f19", "f20", "f21", "f22", "f23", "f24"]),
    [100 + 8 => Keys.opt, 117 + 8 => Keys.equal, 125 + 8 => Keys.cmd, 126 + 8 => Keys.cmd]))
end

"What only X11's windows have"
mutable struct System
  const id::XID
  const context::Ptr{Cvoid}     # its OpenGL context
  const colours::XID            # its colormap
  const input::Ptr{Cvoid}       # what turns its keys into text (an XIC), or C_NULL
  const counter::XID            # which the desktop waits for as it changes the window's size, or 0
  cursor::XID
  owed::Int64                   # the count that the desktop waits for, or -1
  edges::NTuple{4,Int}          # of the desktop's frame: left, right, top and bottom
  spot::NTuple{2,Int}           # where the caret is, for an input method
  full::Bool                    # it fills its screen, as the desktop says
end

"How far a wheel or a touchpad has turned, as X counts it: which number it is, how many make a notch, and the last count"
mutable struct Wheel
  const number::Int
  const across::Bool
  const notch::Float64
  last::Float64
end

"What MiniFB knows of the X server, once it's connected"
mutable struct Server
  display::Display
  screen::Cint
  root::XID
  scale::Float32
  input_extension::Cint         # the number of X's input extension, or 0
  pinches::Bool
  wheels::Dict{Cint,Vector{Wheel}}
  method::Ptr{Cvoid}            # which turns keys into text (an XIM), or C_NULL
  config::Ptr{Cvoid}            # the kind of pixels that OpenGL draws the windows with
  create_context::Ptr{Cvoid}
  swap_interval::Ptr{Cvoid}
  atoms::Dict{String,XID}
  helper::XID                   # a window that nobody sees, which has the clipboard
  copied::Union{String,Vector{UInt8}}   # what this program put on the clipboard: text, or a picture as a PNG file
  time::Culong                  # of the last event with one
  held::Set{Int}                # the keys that are down, to tell a press from a repeat
  hidden_cursor::XID
  wake_read::Cint
  wake_write::Cint
  period::Float64               # how long the screen shows a frame, in seconds
  dragged::Vector{UInt8}        # not used between drags: the type of what another program drags in
  source::XID                   # the window that something is dragged from
  drag_time::Culong
end

const server = Ref{Union{Nothing,Server}}(nothing)
const trouble = Ref("")
s!() = server[]::Server

atom(name::String) = (s = s!(); get!(() -> @ccall(libX11.XInternAtom(s.display::Display, name::Cstring, 0::Cint)::XID), s.atoms, name))

problem() = trouble[]
"True when an X server answers, and its OpenGL can draw the windows"
available() = begin
  Sys.isunix() && !Sys.isapple() || return false
  server[] === nothing || return true
  try
    connect!()
    true
  catch e
    trouble[] = sprint(showerror, e)
    false
  end
end

"An error of X's own. Without this, Xlib ends the program. The one that's common is of a window that another program has just closed."
x_error(::Display, ::Ptr{Cvoid})::Cint = Cint(0)

connect!() = begin
  @ccall libX11.XInitThreads()::Cint   # the graphics driver has threads of its own that talk to X
  display = @ccall libX11.XOpenDisplay(C_NULL::Ptr{Cvoid})::Display
  display == C_NULL && error(haskey(ENV, "DISPLAY") ? "the screen $(ENV["DISPLAY"]) doesn't answer" : "there's no X screen (DISPLAY isn't set)")
  @ccall libX11.XSetErrorHandler(@cfunction(x_error, Cint, (Display, Ptr{Cvoid}))::Ptr{Cvoid})::Ptr{Cvoid}
  screen = @ccall libX11.XDefaultScreen(display::Display)::Cint
  root = @ccall libX11.XRootWindow(display::Display, screen::Cint)::XID
  config = choose_config(display, screen)
  proc(name) = @ccall libGL.glXGetProcAddressARB(name::Cstring)::Ptr{Cvoid}
  words = split(unsafe_string(@ccall libGL.glXQueryExtensionsString(display::Display, screen::Cint)::Cstring))
  "GLX_ARB_create_context" in words || error("the graphics driver has no OpenGL 3.3")
  interval = "GLX_EXT_swap_control" in words ? proc("glXSwapIntervalEXT") : C_NULL
  ends = zeros(Cint, 2)
  @ccall(pipe2(ends::Ptr{Cint}, 0x80800::Cint)::Cint) == 0 || error("the system gave no pipe")   # neither end waits, and neither goes to a child
  helper = @ccall libX11.XCreateSimpleWindow(display::Display, root::XID, (-10)::Cint, (-10)::Cint, 1::Cuint, 1::Cuint, 0::Cuint, 0::Culong, 0::Culong)::XID
  s = server[] = Server(display, screen, root, content_scale(display), 0, false, Dict(), C_NULL, config, proc("glXCreateContextAttribsARB"), interval,
                        Dict(), helper, "", 0, Set(), 0, ends[1], ends[2], 1 / 60, UInt8[], 0, 0)
  @ccall libX11.XkbSetDetectableAutoRepeat(display::Display, 1::Cint, C_NULL::Ptr{Cvoid})::Cint   # a held key sends presses, with no release between
  @ccall libX11.XSelectInput(display::Display, root::XID, 0x400000::Clong)::Cint   # to hear of a new scale
  find_input_extension!(s)
  open_input_method!(s)
  s.hidden_cursor = empty_cursor(display, root)
  s.period = refresh_period(display, root)
  s
end

"How many of the screen's pixels make a logical one: `Xft.dpi`, which the desktop sets from the person's scale"
content_scale(display::Display) = begin
  text = @ccall libX11.XResourceManagerString(display::Display)::Cstring
  found = text == C_NULL ? nothing : match(r"^Xft\.dpi:\s*([\d.]+)"m, unsafe_string(text))
  dpi = found === nothing ? nothing : tryparse(Float32, found[1])
  dpi === nothing || dpi < 48 ? 1f0 : dpi / 96f0
end

"The kind of pixels to draw with: 8 bits a colour, 8 of stencil for Skia's clips, two buffers, and a window that isn't see-through"
choose_config(display::Display, screen::Cint) = begin
  wants = Cint[0x8012, 1, 0x8010, 1, 0x8011, 1, 5, 1, 8, 8, 9, 8, 10, 8, 13, 8, 0]
  count = Ref{Cint}(0)
  configs = @ccall libGL.glXChooseFBConfig(display::Display, screen::Cint, wants::Ptr{Cint}, count::Ref{Cint})::Ptr{Ptr{Cvoid}}
  (configs == C_NULL || count[] == 0) && error("the graphics driver has no kind of pixels that MiniFB can draw with")
  found = unsafe_load(configs)
  for i in 1:count[]
    config = unsafe_load(configs, i)
    visual = @ccall libGL.glXGetVisualFromFBConfig(display::Display, config::Ptr{Cvoid})::Ptr{Cvoid}
    visual == C_NULL && continue
    depth = visual_info(visual).depth
    @ccall libX11.XFree(visual::Ptr{Cvoid})::Cint
    depth == 24 && (found = config; break)
  end
  @ccall libX11.XFree(configs::Ptr{Cvoid})::Cint
  found
end
"The parts of an XVisualInfo that a window is made with"
visual_info(p::Ptr{Cvoid}) = (visual=unsafe_load(Ptr{Ptr{Cvoid}}(p)), depth=unsafe_load(Ptr{Cint}(p + 20)))

"How long the main screen shows each frame for, in seconds"
refresh_period(display::Display, root::XID) = begin
  try
    info = @ccall libXrandr.XRRGetScreenInfo(display::Display, root::XID)::Ptr{Cvoid}
    info == C_NULL && return 1 / 60
    rate = @ccall libXrandr.XRRConfigCurrentRate(info::Ptr{Cvoid})::Cshort
    @ccall libXrandr.XRRFreeScreenConfigInfo(info::Ptr{Cvoid})::Cvoid
    rate > 20 ? 1 / rate : 1 / 60
  catch
    1 / 60
  end
end

"See if the X server can send scrolls in parts of a notch, which version 2 of its input extension does, and pinches, which 2.4 does"
find_input_extension!(s::Server) = begin
  number, event, wrong = Ref{Cint}(0), Ref{Cint}(0), Ref{Cint}(0)
  @ccall(libX11.XQueryExtension(s.display::Display, "XInputExtension"::Cstring, number::Ref{Cint}, event::Ref{Cint}, wrong::Ref{Cint})::Cint) == 0 && return
  major, minor = Ref{Cint}(2), Ref{Cint}(4)
  try
    @ccall(libXi.XIQueryVersion(s.display::Display, major::Ref{Cint}, minor::Ref{Cint})::Cint) == 0 || return
  catch
    return   # this computer has no libXi. The wheel still comes as buttons 4 to 7.
  end
  s.input_extension = number[]
  s.pinches = (major[], minor[]) >= (2, 4)
  read_wheels!(s)
end

"Read what each mouse and touchpad scrolls with"
read_wheels!(s::Server) = begin
  s.input_extension == 0 && return
  empty!(s.wheels)
  count = Ref{Cint}(0)
  devices = @ccall libXi.XIQueryDevice(s.display::Display, 0::Cint, count::Ref{Cint})::Ptr{Cvoid}
  devices == C_NULL && return
  for i in 0:count[]-1
    d = devices + 40i   # an XIDeviceInfo
    wheels = Wheel[]
    classes = unsafe_load(Ptr{Ptr{Ptr{Cvoid}}}(d + 32))
    for j in 1:unsafe_load(Ptr{Cint}(d + 28))
      c = unsafe_load(classes, j)
      unsafe_load(Ptr{Cint}(c)) == 3 || continue   # an XIScrollClassInfo
      notch = unsafe_load(Ptr{Cdouble}(c + 16))
      notch == 0 || push!(wheels, Wheel(unsafe_load(Ptr{Cint}(c + 8)), unsafe_load(Ptr{Cint}(c + 12)) == 2, notch, NaN))
    end
    s.wheels[unsafe_load(Ptr{Cint}(d))] = wheels
  end
  @ccall libXi.XIFreeDeviceInfo(devices::Ptr{Cvoid})::Cvoid
end

"Forget where each wheel was. It turned over other windows since, and X counts that too."
forget_wheels!(s::Server) = foreach(list -> foreach(w -> w.last = NaN, list), values(s.wheels))

open_input_method!(s::Server) = begin
  @ccall setlocale(0::Cint, ""::Cstring)::Cstring   # LC_CTYPE, so that X knows the person's language
  @ccall libX11.XSetLocaleModifiers(""::Cstring)::Cstring
  s.method = @ccall libX11.XOpenIM(s.display::Display, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid})::Ptr{Cvoid}
  if s.method == C_NULL   # the input method that the person's settings name doesn't run
    @ccall libX11.XSetLocaleModifiers("@im=none"::Cstring)::Cstring
    s.method = @ccall libX11.XOpenIM(s.display::Display, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid})::Ptr{Cvoid}
  end
end

empty_cursor(display, root) = begin
  bits, black = zeros(UInt8, 1), zeros(UInt8, 16)
  map = @ccall libX11.XCreateBitmapFromData(display::Display, root::XID, bits::Ptr{UInt8}, 1::Cuint, 1::Cuint)::XID
  cursor = @ccall libX11.XCreatePixmapCursor(display::Display, map::XID, map::XID, black::Ptr{UInt8}, black::Ptr{UInt8}, 0::Cuint, 0::Cuint)::XID
  @ccall libX11.XFreePixmap(display::Display, map::XID)::Cint
  cursor
end

init!() = begin
  Shared.forget!()
  server[] === nothing && connect!()
  merge!(empty!(keyboard), KEY_CODES)
  physical_pixels[] = true
  make_context_current_fn[] = use_context!
  GLContext.calls[] = GLContext.Calls(share -> make_context(spare(), share), destroy_context, () -> @ccall(libGL.glXGetCurrentContext()::Ptr{Cvoid}), use,
                                  name -> @ccall(libGL.glXGetProcAddressARB(name::Cstring)::Ptr{Cvoid}))
  cursor_standard_fn[] = standard_cursor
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

# --- screens ------------------------------------------------------------------------

"Each screen's place and size in its own pixels, with its name. The main one comes first."
monitors() = begin
  s = server[]
  s === nothing && return []
  count = Ref{Cint}(0)
  list = try
    @ccall libXrandr.XRRGetMonitors(s.display::Display, s.root::XID, 1::Cint, count::Ref{Cint})::Ptr{Cvoid}
  catch
    C_NULL
  end
  out = NamedTuple{(:name, :main, :place, :room),Tuple{String,Bool,NTuple{2,Int},NTuple{2,Int}}}[]
  for i in 0:count[]-1
    m = list + 56i   # an XRRMonitorInfo
    n(offset) = Int(unsafe_load(Ptr{Cint}(m + offset)))
    text = @ccall libX11.XGetAtomName(s.display::Display, unsafe_load(Ptr{XID}(m))::XID)::Cstring
    push!(out, (name=text == C_NULL ? "" : unsafe_string(text), main=n(8) != 0, place=(n(20), n(24)), room=(n(28), n(32))))
    text == C_NULL || @ccall libX11.XFree(text::Cstring)::Cint
  end
  list == C_NULL || @ccall libXrandr.XRRFreeMonitors(list::Ptr{Cvoid})::Cvoid
  if isempty(out)
    room = (Int(@ccall libX11.XDisplayWidth(s.display::Display, s.screen::Cint)::Cint), Int(@ccall libX11.XDisplayHeight(s.display::Display, s.screen::Cint)::Cint))
    push!(out, (name="screen", main=true, place=(0, 0), room=room))
  end
  sort!(out, by=m -> !m.main)
end

screens() = begin
  scale = server[] === nothing ? 1f0 : s!().scale
  map(enumerate(monitors())) do (i, m)
    Screen(i - 1, Vec2{px}(px.(m.room ./ scale)...), Vec2{px}(px.(m.place ./ scale)...), Vec2{Float32}(scale, scale), m.name)
  end
end
primary_screen() = (all = screens(); isempty(all) ? virtual_screen() : all[1])
getscreen(w::AbstractWindow) = screen_of(w, screens())

"The numbers that a property of a window holds"
numbers(window::XID, name::String, most=64) = begin
  s = s!()
  kind, form, count, left, data = Ref{XID}(0), Ref{Cint}(0), Ref{Culong}(0), Ref{Culong}(0), Ref{Ptr{Culong}}(C_NULL)
  @ccall libX11.XGetWindowProperty(s.display::Display, window::XID, atom(name)::XID, 0::Clong, most::Clong, 0::Cint, 0::XID, kind::Ref{XID},
                                   form::Ref{Cint}, count::Ref{Culong}, left::Ref{Culong}, data::Ref{Ptr{Culong}})::Cint
  data[] == C_NULL && return Int[]
  out = form[] == 32 ? [reinterpret(Int, unsafe_load(data[], i)) for i in 1:count[]] : Int[]
  @ccall libX11.XFree(data[]::Ptr{Cvoid})::Cint
  out
end
"Give a window a property that holds numbers"
numbers!(window::XID, name::String, kind::String, values::Vector{<:Integer}) = begin
  data = Culong[v % Culong for v in values]
  @ccall libX11.XChangeProperty(s!().display::Display, window::XID, atom(name)::XID, atom(kind)::XID, 32::Cint, 0::Cint, data::Ptr{Culong}, length(data)::Cint)::Cint
end
bytes!(window::XID, name, kind, data) =
  @ccall libX11.XChangeProperty(s!().display::Display, window::XID, (name isa String ? atom(name) : name)::XID, (kind isa String ? atom(kind) : kind)::XID,
                                8::Cint, 0::Cint, data::Ptr{UInt8}, sizeof(data)::Cint)::Cint

# --- opening and closing --------------------------------------------------------------

"A window of X's own, which isn't shown yet, and its colormap"
make_window(place, room) = begin
  s = s!()
  info = @ccall libGL.glXGetVisualFromFBConfig(s.display::Display, s.config::Ptr{Cvoid})::Ptr{Cvoid}
  visual, depth = visual_info(info)
  @ccall libX11.XFree(info::Ptr{Cvoid})::Cint
  colours = @ccall libX11.XCreateColormap(s.display::Display, s.root::XID, visual::Ptr{Cvoid}, 0::Cint)::XID
  # An XSetWindowAttributes. No background, so the desktop doesn't paint one over the last frame as the size changes.
  attributes = zeros(UInt64, 14)
  attributes[2 + 0] = 0; attributes[5] = 1   # bit_gravity (at 32) is NorthWest: what's drawn stays at the top left
  attributes[10] = EVENTS % UInt64           # event_mask, at 72
  attributes[13] = colours                   # colormap, at 96
  mask = 0x1 | 0x8 | 0x10 | 0x800 | 0x2000   # background, border, bit gravity, events and colours
  id = @ccall libX11.XCreateWindow(s.display::Display, s.root::XID, place[1]::Cint, place[2]::Cint, room[1]::Cuint, room[2]::Cuint, 0::Cuint, depth::Cint,
                                   1::Cuint, visual::Ptr{Cvoid}, mask::Culong, attributes::Ptr{Cvoid})::XID
  (id, colours)
end

"""
An OpenGL context that draws on the window `id`, with version 4.1, or 3.3 when
that's all that the graphics driver has. It has the buffers and textures of
`share` too. C_NULL when there's neither.
"""
make_context(id::XID, share::Ptr{Cvoid}=C_NULL) = begin
  s = s!()
  create = s.create_context
  for (major, minor) in ((4, 1), (3, 3))
    context = @ccall $create(s.display::Display, s.config::Ptr{Cvoid}, share::Ptr{Cvoid}, 1::Cint, Cint[0x2091, major, 0x2092, minor, 0x9126, 1, 0]::Ptr{Cint})::Ptr{Cvoid}
    @ccall libX11.XSync(s.display::Display, 0::Cint)::Cint   # X says no with an error, which comes later
    context == C_NULL || (drawables[context] = id; return context)
  end
  C_NULL
end

"What each context draws on: its window, or the spare one when it draws off the screen"
const drawables = Dict{Ptr{Cvoid},XID}()
const spare_window = Ref{XID}(0)
"A window that nobody sees, for the contexts that draw off the screen"
spare() = (spare_window[] == 0 && (spare_window[] = make_window((-10, -10), (1, 1))[1]); spare_window[])
use(c::Ptr{Cvoid}) = begin
  c == C_NULL || haskey(drawables, c) || return false
  @ccall(libGL.glXMakeCurrent(s!().display::Display, (c == C_NULL ? XID(0) : drawables[c])::XID, c::Ptr{Cvoid})::Cint) != 0
end
destroy_context(c::Ptr{Cvoid}) = (delete!(drawables, c); @ccall libGL.glXDestroyContext(s!().display::Display, c::Ptr{Cvoid})::Cvoid)

use_context!(n::Native) = @ccall(libGL.glXGetCurrentContext()::Ptr{Cvoid}) == n.system.context || use(n.system.context)

handle(id::XID) = Ptr{Cvoid}(UInt(id))

show!(w::AbstractWindow) = begin
  s = s!()
  scale = s.scale
  all = monitors()
  at = w.screen.monitor
  m = all[at isa Int && 0 <= at < length(all) ? at + 1 : 1]
  room = (clamp(round(Int, flt(w.size[1]) * scale), 1, m.room[1]), clamp(round(Int, flt(w.size[2]) * scale), 1, m.room[2]))
  # The desktop picks the place of a window that has none
  placed = w.position != Vec2{px}(0px, 0px)
  place = placed ? (round(Int, flt(w.position[1]) * scale), round(Int, flt(w.position[2]) * scale)) : m.place
  id, colours = make_window(place, room)
  context = make_context(id)
  if context == C_NULL
    @ccall libX11.XDestroyWindow(s.display::Display, id::XID)::Cint
    error("The graphics driver couldn't make an OpenGL 3.3 context")
  end
  describe!(id, w, place, room, placed)
  c = w.cursor.handle isa XID ? w.cursor.handle : XID(0)
  n = Native(w, handle(id), place, room, scale, System(id, context, colours, input_context(s, id), sync_counter(s, id), c, -1, (0, 0, 0, 0), (-1, -1), false))
  select_scrolls!(s, id)
  c == 0 || @ccall libX11.XDefineCursor(s.display::Display, id::XID, c::XID)::Cint
  GLContext.users[context] = 1
  use_context!(n)
  interval = s.swap_interval
  interval == C_NULL || @ccall $interval(s.display::Display, id::XID, 1::Cint)::Cvoid
  @ccall libX11.XMapRaised(s.display::Display, id::XID)::Cint
  @ccall libX11.XSync(s.display::Display, 0::Cint)::Cint
  opened!(w, n)
end

"Tell the desktop what the window is: its title, its program, its place, and what it answers to"
describe!(id::XID, w::AbstractWindow, place, room, placed::Bool) = begin
  s = s!()
  set_title!(id, w.title)
  name = program_name()
  class = "$name\0$(uppercasefirst(name))\0"
  bytes!(id, "WM_CLASS", "STRING", class)   # by which a desktop finds the program's icon
  numbers!(id, "_NET_WM_PID", "CARDINAL", [getpid()])
  bytes!(id, "WM_CLIENT_MACHINE", "STRING", gethostname())
  numbers!(id, "_NET_WM_WINDOW_TYPE", "ATOM", [atom("_NET_WM_WINDOW_TYPE_NORMAL")])
  numbers!(id, "WM_PROTOCOLS", "ATOM", [atom("WM_DELETE_WINDOW"), atom("_NET_WM_PING"), atom("WM_TAKE_FOCUS"), atom("_NET_WM_SYNC_REQUEST")])
  numbers!(id, "XdndAware", "ATOM", [5])   # files can be dropped on it
  hints = zeros(Int, 18)                   # WM_NORMAL_HINTS: the place, when the program chose it, and the size
  hints[1] = (placed ? 5 : 0) | 8
  hints[2:5] .= (place..., room...)
  numbers!(id, "WM_NORMAL_HINTS", "WM_SIZE_HINTS", hints)
  numbers!(id, "WM_HINTS", "WM_HINTS", [1, 1, 1, 0, 0, 0, 0, 0, 0])   # it takes the keyboard
end
"The name of the program, like \"ladder\": what `MINIFB_APP_NAME` says, or the name of its file"
program_name() = (name = get(ENV, "MINIFB_APP_NAME", ""); lowercase(isempty(name) ? basename(unsafe_string(Base.JLOptions().julia_bin)) : name))

set_title!(id::XID, title::String) = begin
  bytes!(id, "_NET_WM_NAME", "UTF8_STRING", title)
  bytes!(id, "WM_NAME", "UTF8_STRING", title)
end

"What turns the keys that a window gets into text"
input_context(s::Server, id::XID) = begin
  s.method == C_NULL && return C_NULL
  # 0x408 is no preview of its own and no status bar: the input method shows both
  @ccall libX11.XCreateIC(s.method::Ptr{Cvoid}; "inputStyle"::Cstring, 0x408::Culong, "clientWindow"::Cstring, id::XID, "focusWindow"::Cstring, id::XID, C_NULL::Ptr{Cvoid})::Ptr{Cvoid}
end

"A number that the desktop waits for before it gives the window its next size"
sync_counter(s::Server, id::XID) = begin
  major, minor = Ref{Cint}(0), Ref{Cint}(0)
  counter = try
    @ccall(libXext.XSyncInitialize(s.display::Display, major::Ref{Cint}, minor::Ref{Cint})::Cint) == 0 ? XID(0) :
      @ccall libXext.XSyncCreateCounter(s.display::Display, 0::Int64)::XID
  catch
    XID(0)
  end
  counter == 0 || numbers!(id, "_NET_WM_SYNC_REQUEST_COUNTER", "CARDINAL", [counter])
  counter
end

struct EventMask; device::Cint; size::Cint; mask::Ptr{UInt8} end
"Ask for the moves, the buttons and the scrolls of the input extension in place of X's old ones, which know no part of a notch"
select_scrolls!(s::Server, id::XID) = begin
  s.input_extension == 0 && return
  bits = zeros(UInt8, 4)
  wants = [XI_DeviceChanged, XI_ButtonPress, XI_ButtonRelease, XI_Motion]
  s.pinches && append!(wants, (XI_PinchBegin, XI_PinchUpdate, 29))
  foreach(e -> bits[e÷8+1] |= 1 << (e % 8), wants)
  GC.@preserve bits begin
    mask = Ref(EventMask(1, 4, pointer(bits)))   # 1 is all the pointers that the person sees
    @ccall libXi.XISelectEvents(s.display::Display, id::XID, mask::Ref{EventMask}, 1::Cint)::Cint
  end
end

redraw(w::AbstractWindow) = draw_native(w) do n
  s = s!()
  @ccall gc_safe=true libGL.glXSwapBuffers(s.display::Display, n.system.id::XID)::Cvoid
  if n.system.owed >= 0
    @ccall libXext.XSyncSetCounter(s.display::Display, n.system.counter::XID, n.system.owed::Int64)::Cint
    n.system.owed = -1
  end
end

shut!(w::AbstractWindow) = shut_native!(w) do n
  s, own = s!(), n.system
  use(C_NULL)
  drawables[own.context] = spare()   # something can still use the context
  GLContext.release!(own.context)
  own.input == C_NULL || @ccall libX11.XDestroyIC(own.input::Ptr{Cvoid})::Cvoid
  own.counter == 0 || @ccall libXext.XSyncDestroyCounter(s.display::Display, own.counter::XID)::Cint
  @ccall libX11.XDestroyWindow(s.display::Display, own.id::XID)::Cint
  @ccall libX11.XFreeColormap(s.display::Display, own.colours::XID)::Cint
  @ccall libX11.XFlush(s.display::Display)::Cint
end
close!(w::AbstractWindow) = (close_native!(w); wake!())

# --- what X tells a window --------------------------------------------------------------

"Read a value of type `T` that's `offset` bytes into the event `e`"
at(::Type{T}, e::Ptr{UInt8}, offset) where T = unsafe_load(Ptr{T}(e + offset))

modifiers(state::Integer) = begin
  keys = Keys(0)
  state & ShiftMask != 0 && (keys |= Keys.shft)
  state & ControlMask != 0 && (keys |= Keys.ctrl)
  state & Mod1Mask != 0 && (keys |= Keys.opt)
  state & Mod4Mask != 0 && (keys |= Keys.cmd)
  keys
end

window_of(id::XID) = get(natives, handle(id), nothing)

hear!(e::Ptr{UInt8}) = begin
  s = s!()
  kind = at(Cint, e, 0) & 0x7f
  kind == GenericEvent && return hear_input!(s, e)
  # An input method takes the keys that it makes a character of
  @ccall(libX11.XFilterEvent(e::Ptr{UInt8}, 0::XID)::Cint) != 0 && return nothing
  kind == SelectionRequest && return give_clipboard!(s, e)
  # Another program has the clipboard now, unless this one took it back before it heard of that
  kind == SelectionClear && return (clipboard_owner() == :own || (s.copied = ""); nothing)
  id = at(XID, e, 32)
  if kind == PropertyNotify && haskey(parts, (id, at(XID, e, 40)))
    at(Cint, e, 56) == 1 && next_part!(s, id, at(XID, e, 40))   # 1 says that it was deleted
    return nothing
  end
  if id == s.root
    kind == PropertyNotify && at(XID, e, 40) == atom("RESOURCE_MANAGER") && rescale!(s)
    return nothing
  end
  kind == SelectionNotify && return take_drop!(s, e)
  n = window_of(id)
  n === nothing && return nothing
  w = n.window
  if kind == KeyPressed || kind == KeyReleased
    s.time = at(Culong, e, 56)
    hear_key!(s, n, e, kind == KeyPressed)
  elseif kind == ButtonPressed || kind == ButtonReleased
    s.time = at(Culong, e, 56)
    hear_button!(n, Int(at(Cuint, e, 84)), kind == ButtonPressed, (at(Cint, e, 64), at(Cint, e, 68)), at(Cuint, e, 80))
  elseif kind == MotionNotify
    hear_move!(n, (at(Cint, e, 64), at(Cint, e, 68)), at(Cuint, e, 80))
  elseif kind == EnterNotify
    forget_wheels!(s)
    at(Cint, e, 80) == 0 && hear_move!(n, (at(Cint, e, 64), at(Cint, e, 68)), at(Cuint, e, 96))
  elseif kind == LeaveNotify
    # The desktop takes the pointer for a moment as its own shortcuts run, and it hasn't left then
    at(Cint, e, 80) == 0 && !n.locked && note!(:leave, w)
  elseif kind == FocusIn || kind == FocusOut
    mode, detail = at(Cint, e, 40), at(Cint, e, 44)
    (mode in (1, 2) || detail in (5, 6, 7)) && return nothing   # a grab, or the focus follows the pointer
    front = kind == FocusIn
    front == n.focused && return nothing
    n.focused = front
    empty!(s.held)
    input = n.system.input
    input == C_NULL || (front ? @ccall(libX11.XSetICFocus(input::Ptr{Cvoid})::Cvoid) : @ccall(libX11.XUnsetICFocus(input::Ptr{Cvoid})::Cvoid))
    n.locked && (front ? hold_pointer!(n) : free_pointer!())
    note!(:focus, w; down=front)
  elseif kind == Expose
    note!(:stale, w)
  elseif kind == UnmapNotify
    n.hidden = true
  elseif kind == MapNotify
    n.hidden = false
    note!(:stale, w)
  elseif kind == ConfigureNotify
    hear_place!(s, n, e)
  elseif kind == PropertyNotify
    if at(XID, e, 40) == atom("_NET_FRAME_EXTENTS")
      edges = numbers(id, "_NET_FRAME_EXTENTS")
      length(edges) == 4 && (n.system.edges = Tuple(edges))
    elseif at(XID, e, 40) == atom("_NET_WM_STATE")
      n.system.full = atom("_NET_WM_STATE_FULLSCREEN") in numbers(id, "_NET_WM_STATE")
      note!(:stale, w)
    end
  elseif kind == ClientMessage
    hear_message!(s, n, e)
  end
  nothing
end

hear_place!(s::Server, n::Native, e) = begin
  room = (Int(at(Cint, e, 56)), Int(at(Cint, e, 60)))
  # A place in an event that X itself sends is from the desktop's frame round the window, so it's asked for
  x, y, child = Ref{Cint}(0), Ref{Cint}(0), Ref{XID}(0)
  @ccall libX11.XTranslateCoordinates(s.display::Display, n.system.id::XID, s.root::XID, 0::Cint, 0::Cint, x::Ref{Cint}, y::Ref{Cint}, child::Ref{XID})::Cint
  place = (Int(x[]), Int(y[]))
  if place != n.place
    n.place = place
    note!(:place, n.window)
  end
  if room != n.room
    n.room = room
    note!(:resize, n.window)
  end
end

hear_message!(s::Server, n::Native, e) = begin
  kind = at(XID, e, 40)
  if kind == atom("WM_PROTOCOLS")
    what = at(XID, e, 56)
    if what == atom("WM_DELETE_WINDOW")
      note!(:close, n.window)
    elseif what == atom("_NET_WM_PING")   # the desktop asks if the program still answers
      unsafe_store!(Ptr{XID}(e + 32), s.root)
      @ccall libX11.XSendEvent(s.display::Display, s.root::XID, 0::Cint, 0x180000::Clong, e::Ptr{UInt8})::Cint
    elseif what == atom("WM_TAKE_FOCUS")
      @ccall libX11.XSetInputFocus(s.display::Display, n.system.id::XID, 2::Cint, at(Culong, e, 64)::Culong)::Cint
    elseif what == atom("_NET_WM_SYNC_REQUEST")
      n.system.owed = Int64(at(Culong, e, 72)) | Int64(at(Culong, e, 80)) << 32
      note!(:stale, n.window)   # the frame that's drawn next answers it
    end
  elseif startswith(atom_name(kind), "Xdnd")
    hear_drag!(s, n, e, atom_name(kind))
  end
end
atom_name(a::XID) = (s = s!(); something(findfirst(==(a), s.atoms), begin
  text = @ccall libX11.XGetAtomName(s.display::Display, a::XID)::Cstring
  name = text == C_NULL ? "" : unsafe_string(text)
  text == C_NULL || @ccall libX11.XFree(text::Cstring)::Cint
  isempty(name) || (s.atoms[name] = a)
  name
end))

hear_key!(s::Server, n::Native, e, pressed::Bool) = begin
  code = Int(at(Cuint, e, 84))
  mods = modifiers(at(Cuint, e, 80))
  key = get(KEY_CODES, code, nothing)
  again = pressed && code in s.held
  pressed ? push!(s.held, code) : delete!(s.held, code)
  if key !== nothing
    # X gives the modifiers from before the key, which can be one itself
    key in (Keys.shft, Keys.ctrl, Keys.opt, Keys.cmd) && (pressed ? (mods |= key) : key in mods && (mods ⊻= key))
    note!(:key, n.window; key, code, down=pressed, again, mods)
  end
  pressed || return nothing
  text = typed(s, n, e)
  # Ctrl or Super with a letter is a shortcut. Enter, Tab and Backspace make text here too, and they're keys.
  (isempty(text) || iscntrl(text[1]) || Keys.ctrl in mods || Keys.cmd in mods) && return nothing
  note!(:text, n.window; text)
end

"The text that a key press makes"
typed(s::Server, n::Native, e) = begin
  room = zeros(UInt8, 128)
  symbol, status = Ref{Culong}(0), Ref{Cint}(0)
  input = n.system.input
  count = if input == C_NULL
    @ccall libX11.XLookupString(e::Ptr{UInt8}, room::Ptr{UInt8}, 127::Cint, symbol::Ref{Culong}, C_NULL::Ptr{Cvoid})::Cint
  else
    @ccall libX11.Xutf8LookupString(input::Ptr{Cvoid}, e::Ptr{UInt8}, room::Ptr{UInt8}, 127::Cint, symbol::Ref{Culong}, status::Ref{Cint})::Cint
  end
  if status[] == -1   # more text than there's room for, as an input method can make a sentence
    room = zeros(UInt8, count + 1)
    count = @ccall libX11.Xutf8LookupString(input::Ptr{Cvoid}, e::Ptr{UInt8}, room::Ptr{UInt8}, count::Cint, symbol::Ref{Culong}, status::Ref{Cint})::Cint
  end
  count <= 0 && return ""
  text = room[1:count]
  input == C_NULL ? join(Char.(text)) : String(text)   # without an input method, X gives Latin-1
end

const MOUSE = Dict(1 => Keys.mouse_left, 2 => Keys.mouse_middle, 3 => Keys.mouse_right, 8 => Keys.mouse_back, 9 => Keys.mouse_forward)

hear_button!(n::Native, button::Int, pressed::Bool, spot, state) = begin
  if 4 <= button <= 7   # one notch of a wheel, on a server with no input extension
    pressed && note!(:scroll, n.window; x=button == 6 ? 1.0 : button == 7 ? -1.0 : 0.0, y=button == 4 ? 1.0 : button == 5 ? -1.0 : 0.0, down=true, mods=modifiers(state))
    return nothing
  end
  key = get(MOUSE, button, nothing)
  key === nothing && return nothing
  n.locked && (spot = n.far)
  note!(:button, n.window; key, down=pressed, x=spot[1], y=spot[2], mods=modifiers(state))
end

hear_move!(n::Native, spot, state) = begin
  if n.locked
    n.focused || return nothing
    middle = n.room .÷ 2
    round.(Int, spot) == middle && return nothing   # the pointer that `hold_pointer!` put back
    n.far = n.far .+ (spot .- middle)
    put_pointer!(n, middle)
    spot = n.far
  end
  note!(:move, n.window; x=spot[1], y=spot[2], mods=modifiers(state))
end

"An event of the input extension: a move, a button, a scroll or a pinch"
hear_input!(s::Server, e::Ptr{UInt8}) = begin
  at(Cint, e, 32) == s.input_extension || return nothing
  @ccall(libX11.XGetEventData(s.display::Display, e::Ptr{UInt8})::Cint) == 0 && return nothing
  try
    kind, d = at(Cint, e, 36), at(Ptr{UInt8}, e, 48)
    kind == XI_DeviceChanged && return read_wheels!(s)
    pinch = kind in (XI_PinchBegin, XI_PinchUpdate, 29)
    n = window_of(at(XID, d, 72))
    n === nothing && return nothing
    s.time = at(Culong, d, 40)
    if pinch
      # An XIGesturePinchEvent has how much bigger the pinch is since it began
      size = at(Cdouble, d, 152)
      kind == XI_PinchUpdate && PINCH[] > 0 && size > 0 && note!(:pinch, n.window; x=size / PINCH[])
      PINCH[] = kind == XI_PinchBegin ? 1.0 : size
      return nothing
    end
    spot = (at(Cdouble, d, 104), at(Cdouble, d, 112))
    state = at(Cint, d, 180)
    button = Int(at(Cint, d, 56))
    if kind == XI_Motion
      hear_scroll!(s, n, d, state) || hear_move!(n, spot, state)
    elseif !(4 <= button <= 7 && at(Cint, d, 120) & POINTER_EMULATED != 0)
      hear_button!(n, button, kind == XI_ButtonPress, spot, state)
    end
    nothing
  finally
    @ccall libX11.XFreeEventData(s.display::Display, e::Ptr{UInt8})::Cvoid
  end
end
const PINCH = Ref(1.0)

"Note how far the wheels have turned in a move event. True when one did, and the pointer stayed."
hear_scroll!(s::Server, n::Native, d::Ptr{UInt8}, state) = begin
  wheels = get(s.wheels, at(Cint, d, 52), nothing)   # of the device that the event came from
  (wheels === nothing || isempty(wheels)) && (wheels = get(s.wheels, at(Cint, d, 48), nothing))
  (wheels === nothing || isempty(wheels)) && return false
  size, mask, values = at(Cint, d, 144), at(Ptr{UInt8}, d, 152), at(Ptr{Cdouble}, d, 160)
  across = down = 0.0
  found, others, i = false, false, 0
  for number in 0:8size-1
    unsafe_load(mask, number ÷ 8 + 1) >> (number % 8) & 1 == 0 && continue
    value = unsafe_load(values, i += 1)
    j = findfirst(w -> w.number == number, wheels)
    if j === nothing
      others = true
      continue
    end
    wheel = wheels[j]
    turned = isnan(wheel.last) ? 0.0 : (value - wheel.last) / wheel.notch
    wheel.last = value
    turned == 0 && continue
    found = true
    wheel.across ? (across -= turned) : (down -= turned)
  end
  found || return !others && i > 0
  whole(x) = abs(x - round(x)) < 1e-6
  note!(:scroll, n.window; x=across, y=down, down=whole(across) && whole(down), mods=modifiers(state))
  !others
end

"The person chose another scale for the screen"
rescale!(s::Server) = begin
  # Xlib keeps the settings that it read as it connected, so this reads them again
  text = read_text(s.root, "RESOURCE_MANAGER")
  found = match(r"^Xft\.dpi:\s*([\d.]+)"m, text)
  scale = found === nothing ? 1f0 : max(0.5f0, parse(Float32, found[1]) / 96f0)
  scale == s.scale && return nothing
  s.scale = scale
  for n in values(natives)
    n.scale = scale
    note!(:scale, n.window)
  end
end

# --- the clipboard, and what's dragged in ---------------------------------------------------

"The text that a property of a window holds"
read_text(window::XID, name::String; take::Bool=false) = begin
  s = s!()
  kind, form, count, left, data = Ref{XID}(0), Ref{Cint}(0), Ref{Culong}(0), Ref{Culong}(0), Ref{Ptr{UInt8}}(C_NULL)
  @ccall libX11.XGetWindowProperty(s.display::Display, window::XID, atom(name)::XID, 0::Clong, 0x1fffffff::Clong, take::Cint, 0::XID, kind::Ref{XID},
                                   form::Ref{Cint}, count::Ref{Culong}, left::Ref{Culong}, data::Ref{Ptr{UInt8}})::Cint
  data[] == C_NULL && return ""
  LAST_KIND[] = kind[]
  text = form[] == 8 ? unsafe_string(data[], count[]) : ""
  @ccall libX11.XFree(data[]::Ptr{Cvoid})::Cint
  text
end
const LAST_KIND = Ref{XID}(0)

const EVENT_BYTES = 192
"Wait up to `seconds` for an event of `kind` at `window`, and leave the others for the loop"
wait_for(f, kind::Int, window::XID, seconds) = begin
  s = s!()
  e = zeros(UInt8, EVENT_BYTES)
  until = time() + seconds
  while true
    GC.@preserve e while @ccall(libX11.XCheckTypedWindowEvent(s.display::Display, window::XID, kind::Cint, e::Ptr{UInt8})::Cint) != 0
      f(pointer(e)) && return true
    end
    left = until - time()
    left <= 0 && return false
    @ccall libX11.XFlush(s.display::Display)::Cint
    wait_for_input(min(left, 0.02))
  end
end

"The program whose clipboard this is: `:none`, `:own` for this one, or `:other`"
clipboard_owner() = begin
  s = server[]
  s === nothing && return :own
  owner = @ccall libX11.XGetSelectionOwner(s.display::Display, atom("CLIPBOARD")::XID)::XID
  owner == 0 ? :none : owner == s.helper ? :own : :other
end

"""
What another program put on the clipboard as one of `kinds`, like
"UTF8_STRING" or "image/png": the first kind that the program has, and its
bytes. Nothing when it has none of them, or when it doesn't answer.
"""
copied_as(kinds) = begin
  s = s!()
  board, place = atom("CLIPBOARD"), atom("MINIFB_COPY")
  for kind in kinds
    @ccall libX11.XDeleteProperty(s.display::Display, s.helper::XID, place::XID)::Cint
    @ccall libX11.XConvertSelection(s.display::Display, board::XID, atom(kind)::XID, place::XID, s.helper::XID, 0::Culong)::Cint
    given = Ref(false)
    wait_for(e -> (given[] = at(XID, e, 56) != 0; true), SelectionNotify, s.helper, 1.0) || return nothing
    given[] || continue
    # Its owner sends a lot of data in parts, and each is there once the last was taken
    @ccall libX11.XSelectInput(s.display::Display, s.helper::XID, 0x400000::Clong)::Cint
    # X says each time that this property changes, and it has done so for the one that's here now. That isn't news of a part.
    wait_for(_ -> false, PropertyNotify, s.helper, 0.0)
    data = read_text(s.helper, "MINIFB_COPY"; take=true)
    LAST_KIND[] == atom("INCR") || return kind => data
    parts = IOBuffer()
    while wait_for(e -> at(XID, e, 40) == place && at(Cint, e, 56) == 0, PropertyNotify, s.helper, 1.0)
      part = read_text(s.helper, "MINIFB_COPY"; take=true)
      isempty(part) && break
      write(parts, part)
    end
    return kind => String(take!(parts))
  end
  nothing
end

# What a program with no screen copied: it keeps it to itself
const own_copy = Ref{Union{String,Vector{UInt8}}}("")

clipboard(::AbstractWindow) = clipboard()
clipboard() = begin
  whose = clipboard_owner()
  whose == :none && return ""
  if whose == :own
    own = server[] === nothing ? own_copy[] : server[].copied
    return own isa String ? own : ""
  end
  found = copied_as(("UTF8_STRING", "STRING"))
  found === nothing && return ""
  kind, text = found
  kind == "STRING" ? join(Char.(codeunits(text))) : text
end

clipboard_files() = begin
  clipboard_owner() == :other || return String[]
  found = copied_as(("text/uri-list",))
  found === nothing ? String[] : file_paths(found[2])
end

clipboard_picture() = begin
  whose = clipboard_owner()
  if whose == :own
    own = server[] === nothing ? own_copy[] : server[].copied
    return own isa String ? nothing : ("png", copy(own))
  end
  whose == :other || return nothing
  found = copied_as(("image/png", "image/jpeg", "image/webp", "image/gif"))
  found === nothing || isempty(found[2]) ? nothing : (found[1][7:end], Vector{UInt8}(found[2]))
end

"The paths of the files in a list of addresses, one on each line"
file_paths(list::AbstractString) = [unescape_url(replace(line[8:end], r"^localhost(?=/)" => "")) for line in split(list, r"\r?\n") if startswith(line, "file://")]

clipboard!(::AbstractWindow, text::AbstractString) = clipboard!(text)
clipboard!(text::AbstractString) = (copy!_(String(text)); nothing)
clipboard_picture!(png::Vector{UInt8}) = !isempty(png) && copy!_(png)

"Put text or a picture on the clipboard. True when this program has the clipboard after that."
copy!_(it) = begin
  s = server[]
  s === nothing && return (own_copy[] = it; true)
  s.copied = it
  @ccall libX11.XSetSelectionOwner(s.display::Display, atom("CLIPBOARD")::XID, s.helper::XID, 0::Culong)::Cint
  clipboard_owner() == :own
end

# What's on its way to other programs in parts, since it's too long for one: by the window and the property that
# a part goes in, what kind it is, and the bytes, with how many are gone and when the last one went. A program takes
# a part by deleting it.
mutable struct Parts; const kind::XID; const data::Vector{UInt8}; gone::Int; at::Float64 end
const parts = Dict{Tuple{XID,XID},Parts}()
"How many bytes of a part"
const PART = 200_000

"Have the program with the window `asker` get `data` in parts"
give_parts!(s::Server, asker::XID, place::XID, kind::XID, data) = begin
  filter!(((_, p),) -> time() - p.at < 60, parts)   # a program that closed halfway takes no more
  parts[(asker, place)] = Parts(kind, data isa String ? Vector{UInt8}(data) : data, 0, time())
  @ccall libX11.XSelectInput(s.display::Display, asker::XID, 0x400000::Clong)::Cint
  size = Culong[length(data isa String ? codeunits(data) : data)]
  @ccall libX11.XChangeProperty(s.display::Display, asker::XID, place::XID, atom("INCR")::XID, 32::Cint, 0::Cint, size::Ptr{Culong}, 1::Cint)::Cint
end

"The program with the window `asker` took a part, so it gets the next one. An empty one is the end."
next_part!(s::Server, asker::XID, place::XID) = begin
  p = parts[(asker, place)]
  some = p.data[p.gone+1:min(p.gone + PART, length(p.data))]
  p.gone += length(some)
  p.at = time()
  bytes!(asker, place, p.kind, some)
  @ccall libX11.XFlush(s.display::Display)::Cint
  isempty(some) && delete!(parts, (asker, place))
  nothing
end

"Give what this program copied to the program that asks for it"
give_clipboard!(s::Server, e::Ptr{UInt8}) = begin
  asker, board, kind, place, when = (at(XID, e, 40), at(XID, e, 48), at(XID, e, 56), at(XID, e, 64), at(Culong, e, 72))
  place == 0 && (place = kind)
  name = atom_name(kind)
  gave = true
  if name == "TARGETS"
    kinds = Culong[atom(k) for k in (s.copied isa String ? ("TARGETS", "UTF8_STRING", "STRING", "text/plain;charset=utf-8") : ("TARGETS", "image/png"))]
    @ccall libX11.XChangeProperty(s.display::Display, asker::XID, place::XID, atom("ATOM")::XID, 32::Cint, 0::Cint, kinds::Ptr{Culong}, length(kinds)::Cint)::Cint
  elseif s.copied isa String ? name in ("UTF8_STRING", "STRING", "TEXT", "text/plain", "text/plain;charset=utf-8") : name == "image/png"
    most = 4 * (Int(@ccall libX11.XMaxRequestSize(s.display::Display)::Clong) - 32)
    bigger = 4 * (Int(@ccall libX11.XExtendedMaxRequestSize(s.display::Display)::Clong) - 32)
    data = s.copied
    if sizeof(data) <= max(most, bigger)
      bytes!(asker, place, kind, data)
    else
      give_parts!(s, asker, place, kind, data)
    end
  else
    gave = false
  end
  answer = zeros(UInt8, EVENT_BYTES)
  GC.@preserve answer begin
    p = pointer(answer)
    unsafe_store!(Ptr{Cint}(p), Cint(SelectionNotify))
    foreach(((offset, value),) -> unsafe_store!(Ptr{Culong}(p + offset), value), (32 => asker, 40 => board, 48 => kind, 56 => gave ? place : XID(0), 64 => when))
    @ccall libX11.XSendEvent(s.display::Display, asker::XID, 0::Cint, 0::Clong, p::Ptr{UInt8})::Cint
  end
  nothing
end

"Send another program's window a message with up to five numbers"
send_message(to::XID, about::XID, kind::String, data::Vector{<:Integer}, mask=0) = begin
  s = s!()
  e = zeros(UInt8, EVENT_BYTES)
  GC.@preserve e begin
    p = pointer(e)
    unsafe_store!(Ptr{Cint}(p), Cint(ClientMessage))
    unsafe_store!(Ptr{XID}(p + 32), about)
    unsafe_store!(Ptr{XID}(p + 40), atom(kind))
    unsafe_store!(Ptr{Cint}(p + 48), Cint(32))
    foreach(((i, v),) -> unsafe_store!(Ptr{Clong}(p + 48 + 8i), v % Clong), enumerate(data))
    @ccall libX11.XSendEvent(s.display::Display, to::XID, 0::Cint, mask::Clong, p::Ptr{UInt8})::Cint
  end
  @ccall libX11.XFlush(s.display::Display)::Cint
end

"Another program drags something over the window, or drops it there"
hear_drag!(s::Server, n::Native, e::Ptr{UInt8}, kind::String) = begin
  id = n.system.id
  if kind == "XdndEnter"
    s.source = at(XID, e, 56)
    many = at(Culong, e, 64) & 1 != 0
    kinds = many ? XID.(numbers(s.source, "XdndTypeList")) : [at(XID, e, 72 + 8i) for i in 0:2]
    s.dragged = Vector{UInt8}(atom("text/uri-list") in kinds ? "text/uri-list" : "")
  elseif kind == "XdndPosition"
    where_ = at(Culong, e, 72)
    x, y = Int(where_ >> 16 & 0xffff) - n.place[1], Int(where_ & 0xffff) - n.place[2]
    isempty(s.dragged) || note!(:move, n.window; x, y)
    send_message(s.source, s.source, "XdndStatus", [id, isempty(s.dragged) ? 0 : 1, 0, 0, isempty(s.dragged) ? 0 : atom("XdndActionCopy")])
  elseif kind == "XdndLeave"
    note!(:leave, n.window)
  elseif kind == "XdndDrop"
    if isempty(s.dragged)
      send_message(s.source, s.source, "XdndFinished", [id, 0, 0])
    else
      @ccall libX11.XConvertSelection(s.display::Display, atom("XdndSelection")::XID, atom("text/uri-list")::XID, atom("MINIFB_DROP")::XID, id::XID, at(Culong, e, 72)::Culong)::Cint
    end
  end
  nothing
end

"The files that were dropped are here"
take_drop!(s::Server, e::Ptr{UInt8}) = begin
  n = window_of(at(XID, e, 32))
  (n === nothing || at(XID, e, 40) != atom("XdndSelection")) && return nothing
  text = at(XID, e, 56) == 0 ? "" : read_text(n.system.id, "MINIFB_DROP"; take=true)
  paths = file_paths(text)
  isempty(paths) || note!(:files, n.window; text=join(paths, '\0'))
  send_message(s.source, s.source, "XdndFinished", [n.system.id, isempty(paths) ? 0 : 1, isempty(paths) ? 0 : atom("XdndActionCopy")])
  nothing
end
"The path in a `file://` address. It can start with the name of this computer, and its odd characters are written as %20 and the like."
unescape_url(s::AbstractString) = begin
  slash = findfirst('/', s)
  s = slash === nothing ? s : s[slash:end]
  out, bytes, i = UInt8[], codeunits(s), 1
  while i <= length(bytes)
    code = bytes[i] == UInt8('%') && i + 2 <= length(bytes) ? tryparse(UInt8, String(bytes[i+1:i+2]), base=16) : nothing
    push!(out, code === nothing ? bytes[i] : code)
    i += code === nothing ? 1 : 3
  end
  String(out)
end

# --- waiting ---------------------------------------------------------------------------------

wake!() = begin
  woken[] = true
  s = server[]
  s === nothing || @ccall write(s.wake_write::Cint, UInt8[1]::Ptr{UInt8}, 1::Csize_t)::Cssize_t
  nothing
end

"Take each event that has come from X"
poll_events() = begin
  s = s!()
  e = zeros(UInt8, EVENT_BYTES)
  @ccall libX11.XFlush(s.display::Display)::Cint
  GC.@preserve e while @ccall(libX11.XPending(s.display::Display)::Cint) > 0
    @ccall libX11.XNextEvent(s.display::Display, e::Ptr{UInt8})::Cint
    try
      hear!(pointer(e))
    catch err
      @error "MiniFB couldn't handle an event from X" exception=(err, catch_backtrace())
    end
  end
  nothing
end

struct Watched; file::Cint; events::Cshort; happened::Cshort end
struct Seconds; whole::Clong; nano::Clong end
"Wait for X to send something, for `wake!`, or for `seconds` to pass"
wait_for_input(seconds) = begin
  Threads.threadid() == 1 || error("MiniFB waits for input on the main thread only")
  s = s!()
  @ccall(libX11.XPending(s.display::Display)::Cint) > 0 && return nothing   # it can have read some already
  files = [Watched(@ccall(libX11.XConnectionNumber(s.display::Display)::Cint), 1, 0), Watched(s.wake_read, 1, 0)]
  limit = isinf(seconds) ? C_NULL : Ref(Seconds(floor(Clong, seconds), round(Clong, 1e9 * mod(seconds, 1))))
  if limit === C_NULL
    @ccall gc_safe=true ppoll(files::Ptr{Watched}, 2::Culong, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid})::Cint
  else
    @ccall gc_safe=true ppoll(files::Ptr{Watched}, 2::Culong, limit::Ref{Seconds}, C_NULL::Ptr{Cvoid})::Cint
  end
  if files[2].happened != 0
    room = zeros(UInt8, 64)
    while @ccall(read(s.wake_read::Cint, room::Ptr{UInt8}, 64::Csize_t)::Cssize_t) == 64 end
  end
  nothing
end

"""
Take events until one is news for a window, another thread calls `wake!`, or
`seconds` have passed. Not each message from X is news: a graphics driver gets
one after each frame, to say that the screen shows it. The loop draws every
window when a wait ends with nothing due, so if such a message ended the wait,
each frame would bring on the next one for as long as the window is open.
"""
wait_events(seconds=Inf) = begin
  stop = time() + max(0.0, seconds)
  while true
    wait_for_input(max(0.0, stop - time()))
    poll_events()
    (woken[] || has_pending_events() || any(w -> objectid(w) in stale, windows) || time() >= stop) && return nothing
  end
end

"""
Wait until it's time for the next frame, or for input. The schedule runs a little
faster than the screen. So `glXSwapBuffers` waits for the screen for the last
part of each frame, which keeps the two in step.
"""
wait_animating() = begin
  now = time()
  wait_events(next_frame!(now, 0.97 * s!().period) - now)
end
set_animating!(::Bool) = nothing
drain_events!() = (server[] === nothing || poll_events(); tell_windows!())
has_pending_events() = Shared.has_pending_events()
should_close(w::AbstractWindow) = Shared.should_close(w)
framebuffer_size(w::AbstractWindow) = Shared.framebuffer_size(w)
is_focused(w::AbstractWindow) = Shared.is_focused(w)
scrolled_by_wheel() = by_wheel[]

# --- what the program can ask of a window -------------------------------------------------------

"The number of the X window, as a pointer"
native_handle(w::AbstractWindow) = w.handle
make_context_current(w::AbstractWindow) = (n = native(w); n === nothing || use_context!(n); nothing)

# The names that cursor themes have for each shape, the newest first, and its number in X's own font of cursors
const CURSORS = Dict(:arrow => (["default", "left_ptr"], 68), :ibeam => (["text", "xterm"], 152), :crosshair => (["crosshair"], 34),
  :hand => (["pointer", "hand2"], 60), :ew_resize => (["ew-resize", "sb_h_double_arrow"], 108), :ns_resize => (["ns-resize", "sb_v_double_arrow"], 116),
  :nwse_resize => (["nwse-resize", "bottom_right_corner"], 14), :nesw_resize => (["nesw-resize", "bottom_left_corner"], 12),
  :resize_all => (["all-scroll", "fleur"], 52), :not_allowed => (["not-allowed", "crossed_circle"], 0))

standard_cursor(shape::Symbol) = begin
  s = server[]
  s === nothing && return nothing
  names, number = CURSORS[normalize_cursor_shape(shape)]
  for name in names
    c = try
      @ccall libXcursor.XcursorLibraryLoadCursor(s.display::Display, name::Cstring)::XID
    catch
      XID(0)
    end
    c == 0 || return c
  end
  @ccall libX11.XCreateFontCursor(s.display::Display, number::Cuint)::XID
end
own_cursor(image::AbstractMatrix, spot::Vec2{px}) = begin
  s = server[]
  high, wide = size(image)
  (s === nothing || high == 0 || wide == 0) && return nothing
  try
    p = @ccall libXcursor.XcursorImageCreate(wide::Cint, high::Cint)::Ptr{UInt8}
    p == C_NULL && return nothing
    unsafe_store!(Ptr{UInt32}(p + 16), UInt32(clamp(int(spot[1]), 0, wide - 1)))
    unsafe_store!(Ptr{UInt32}(p + 20), UInt32(clamp(int(spot[2]), 0, high - 1)))
    pixels = unsafe_load(Ptr{Ptr{UInt32}}(p + 32))
    for row in 1:high, column in 1:wide
      r, g, b, a = unpack(image[row, column])
      part(v) = UInt32(round(UInt8, v * (a / 255)))   # X wants each colour times its alpha
      unsafe_store!(pixels, UInt32(a) << 24 | part(r) << 16 | part(g) << 8 | part(b), (row - 1) * wide + column)
    end
    c = @ccall libXcursor.XcursorImageLoadCursor(s.display::Display, p::Ptr{UInt8})::XID
    @ccall libXcursor.XcursorImageDestroy(p::Ptr{UInt8})::Cvoid
    c == 0 ? nothing : c
  catch
    nothing
  end
end
destroy_unused_cursors!() = begin
  s = server[]
  for h in take_unused_cursors!()
    s !== nothing && h isa XID && h != 0 && @ccall libX11.XFreeCursor(s.display::Display, h::XID)::Cint
  end
end
apply_cursor!(w::AbstractWindow, c::Cursor) = begin
  n = native(w)
  n === nothing && return nothing
  n.system.cursor = c.handle isa XID ? c.handle : XID(0)
  n.locked || @ccall libX11.XDefineCursor(s!().display::Display, n.system.id::XID, n.system.cursor::XID)::Cint
  nothing
end

apply_title!(w::AbstractWindow, title::String) = (n = native(w); n === nothing || set_title!(n.system.id, title); nothing)
apply_position!(w::AbstractWindow, place::Vec2{px}) = begin
  n = native(w)
  n === nothing && return nothing
  left, _, top, _ = n.system.edges   # the desktop puts the corner of its frame there
  @ccall libX11.XMoveWindow(s!().display::Display, n.system.id::XID, (round(Int, flt(place[1]) * n.scale) - left)::Cint, (round(Int, flt(place[2]) * n.scale) - top)::Cint)::Cint
  nothing
end
set_room!(n::Native, room) = (@ccall libX11.XResizeWindow(s!().display::Display, n.system.id::XID, max(1, room[1])::Cuint, max(1, room[2])::Cuint)::Cint; nothing)
apply_size!(w::AbstractWindow, size::Vec2{px}) = begin
  n = native(w)
  n === nothing || set_room!(n, (round(Int, flt(size[1]) * n.scale), round(Int, flt(size[2]) * n.scale)))
  nothing
end
trigger_live_resize!(w::AbstractWindow, width::Integer, height::Integer) = begin
  n = native(w)
  n === nothing && return nothing
  set_room!(n, (Int(width), Int(height)))
  @ccall libX11.XSync(s!().display::Display, 0::Cint)::Cint
  poll_events()
  draw_meanwhile!()
end

"""
Note the X server's time as it is now. A desktop keeps a window back that asks
for the front with an older time than the person's last click. This is for a
click that no window of this program had, like one on a file in another program.
"""
now!() = begin
  s = s!()
  @ccall libX11.XSelectInput(s.display::Display, s.helper::XID, 0x400000::Clong)::Cint
  numbers!(s.helper, "MINIFB_NOW", "CARDINAL", [1])
  # The server says when it changed
  wait_for(e -> at(XID, e, 40) == atom("MINIFB_NOW") && (s.time = at(Culong, e, 48); true), PropertyNotify, s.helper, 0.5)
  nothing
end

front!(w::AbstractWindow) = begin
  n = native(w)
  n === nothing && return w
  s, id = s!(), n.system.id
  n.hidden && @ccall libX11.XMapWindow(s.display::Display, id::XID)::Cint
  send_message(s.root, id, "_NET_ACTIVE_WINDOW", [1, s.time, 0], 0x180000)
  @ccall libX11.XRaiseWindow(s.display::Display, id::XID)::Cint
  isempty(numbers(s.root, "_NET_SUPPORTING_WM_CHECK")) &&   # no desktop to give it the keyboard
    @ccall libX11.XSetInputFocus(s.display::Display, id::XID, 2::Cint, 0::Culong)::Cint
  stale!(w)
  w
end

is_full_screen(w::AbstractWindow) = (n = native(w); n !== nothing && n.system.full)
"""
Ask the desktop to have window `w` fill its screen with no frame, or with `on`
false to put it back where it was. The desktop takes a moment, and a computer
with no desktop does nothing.
"""
full_screen!(w::AbstractWindow, on::Bool) = begin
  n = native(w)
  n === nothing || send_message(s!().root, n.system.id, "_NET_WM_STATE", [on ? 1 : 0, atom("_NET_WM_STATE_FULLSCREEN"), 0, 1, 0], 0x180000)
  w
end

"Have the mouse move window `w` until its button comes up. The desktop does it, with its own places to drop a window, and the window never hears the button go up."
drag_by_mouse!(w::AbstractWindow) = begin
  n = native(w)
  n === nothing && return w
  s = s!()
  x, y, inside_x, inside_y, a, b, state = Ref{Cint}(0), Ref{Cint}(0), Ref{Cint}(0), Ref{Cint}(0), Ref{XID}(0), Ref{XID}(0), Ref{Cuint}(0)
  @ccall libX11.XQueryPointer(s.display::Display, s.root::XID, a::Ref{XID}, b::Ref{XID}, x::Ref{Cint}, y::Ref{Cint}, inside_x::Ref{Cint}, inside_y::Ref{Cint}, state::Ref{Cuint})::Cint
  @ccall libX11.XUngrabPointer(s.display::Display, 0::Culong)::Cint
  s.input_extension == 0 || @ccall libXi.XIUngrabDevice(s.display::Display, 2::Cint, 0::Culong)::Cint
  send_message(s.root, n.system.id, "_NET_WM_MOVERESIZE", [x[], y[], 8, 1, 1], 0x180000)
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
  x, y, inside_x, inside_y, a, b, state = Ref{Cint}(0), Ref{Cint}(0), Ref{Cint}(0), Ref{Cint}(0), Ref{XID}(0), Ref{XID}(0), Ref{Cuint}(0)
  @ccall libX11.XQueryPointer(s!().display::Display, n.system.id::XID, a::Ref{XID}, b::Ref{XID}, x::Ref{Cint}, y::Ref{Cint}, inside_x::Ref{Cint}, inside_y::Ref{Cint}, state::Ref{Cuint})::Cint
  logical(n, (inside_x[], inside_y[]))
end
put_pointer!(n::Native, spot) = begin
  @ccall libX11.XWarpPointer(s!().display::Display, 0::XID, n.system.id::XID, 0::Cint, 0::Cint, 0::Cuint, 0::Cuint, spot[1]::Cint, spot[2]::Cint)::Cint
  @ccall libX11.XFlush(s!().display::Display)::Cint
end
set_cursor_pos!(w::AbstractWindow, x, y) = begin
  n = native(w)
  n === nothing && return w
  spot = (Float64(flt(x)) * n.scale, Float64(flt(y)) * n.scale)
  n.locked ? (n.far = spot) : put_pointer!(n, round.(Int, spot))
  w
end

"Hide the pointer, and keep it in the window"
hold_pointer!(n::Native) = begin
  s, id = s!(), n.system.id
  @ccall libX11.XDefineCursor(s.display::Display, id::XID, s.hidden_cursor::XID)::Cint
  @ccall libX11.XGrabPointer(s.display::Display, id::XID, 1::Cint, 0x4c::Cuint, 1::Cint, 1::Cint, id::XID, s.hidden_cursor::XID, 0::Culong)::Cint
  put_pointer!(n, n.room .÷ 2)
end
free_pointer!() = @ccall libX11.XUngrabPointer(s!().display::Display, 0::Culong)::Cint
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
    @ccall libX11.XDefineCursor(s!().display::Display, n.system.id::XID, n.system.cursor::XID)::Cint
    put_pointer!(n, round.(Int, clamp.(n.far, 0, n.room .- 1)))
  end
  w
end

cmd_sides(::AbstractWindow) = cmd_sides()
"Which Ctrl keys are down. Ctrl does on Linux what ⌘ does on a Mac."
cmd_sides() = begin
  s = server[]
  s === nothing && return (false, false)
  keys = zeros(UInt8, 32)
  @ccall libX11.XQueryKeymap(s.display::Display, keys::Ptr{UInt8})::Cint
  is_down(code) = keys[code ÷ 8 + 1] >> (code % 8) & 1 == 1
  (is_down(29 + 8), is_down(97 + 8))
end

struct Spot; x::Cshort; y::Cshort end
"Have the list of words that an input method offers open under the caret"
set_ime_rect!(w::AbstractWindow, x, y, width, height) = begin
  n = native(w)
  (n === nothing || n.system.input == C_NULL) && return w
  spot = (round(Int, flt(x) * n.scale), round(Int, flt(y + height) * n.scale))
  spot == n.system.spot && return w
  n.system.spot = spot
  place = Ref(Spot(clamp.(spot, -32768, 32767)...))
  GC.@preserve place begin
    list = @ccall libX11.XVaCreateNestedList(0::Cint; "spotLocation"::Cstring, place::Ref{Spot}, C_NULL::Ptr{Cvoid})::Ptr{Cvoid}
    @ccall libX11.XSetICValues(n.system.input::Ptr{Cvoid}; "preeditAttributes"::Cstring, list::Ptr{Cvoid}, C_NULL::Ptr{Cvoid})::Cstring
    @ccall libX11.XFree(list::Ptr{Cvoid})::Cint
  end
  w
end

"Ask the desktop for a dark title bar, or a light one"
set_dark!(w::AbstractWindow, dark::Bool) = (n = native(w); n === nothing || bytes!(n.system.id, "_GTK_THEME_VARIANT", "UTF8_STRING", dark ? "dark" : "light"); w)
set_opaque!(::AbstractWindow, ::Bool) = false   # every window here is opaque
register_drag_types!(w::AbstractWindow, ::AbstractVector{<:AbstractString}) = w
set_drag_handler!(_, _) = nothing

__init__() = (server[] = nothing; own_copy[] = ""; empty!(parts); empty!(drawables); spare_window[] = 0; trouble[] = ""; PINCH[] = 1.0; nothing)
