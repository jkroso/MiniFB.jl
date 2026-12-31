# OS-agnostic core types, event structs, shared hooks, and loop state for MiniFB.jl.
# Zero GLFW, ModernGL, or AppKit imports.
@use "github.com/jkroso/Prospects.jl" @def @abstract Field ["BitSet" @BitSet]
@use "github.com/jkroso/Font.jl/units" px mm Length
@use GeometryBasics: Vec2, Vec2i
@use Colors...
@use LinearAlgebra: Adjoint

int(p::px) = int(p.value)
int(p::Length) = int(convert(px, p))
int(x::AbstractFloat) = round(Int, x)
int(x) = x

flt(p::px) = flt(p.value)
flt(p::Length) = flt(convert(px, p))
flt(x) = Float32(x)

unpack(c::Colorant) = reinterpret(NTuple{4,UInt8}, RGBA{Colors.N0f8}(c))
unpack(c::UInt32) = reinterpret(NTuple{4,UInt8}, c)
unpack(m::AbstractMatrix) = unpack.(m)
unpack(m::AbstractMatrix{RGBA{Colors.N0f8}}) = reinterpret(NTuple{4,UInt8}, m)

"""
A very efficient way of representing every possible keyboard and mouse button combination.
To test if the user did a cmd+click you write:

  key_state == Keys.cmd|Keys.mouse_left
"""
@BitSet Keys """
  tilde minus equal left_bracket right_bracket semicolon apostrophe comma period slash backslash times plus
  a:z 0:9 num(0:9) f(1:25) tab capslock enter shft cmd opt ctrl escape delete backspace space fn home pageup
  pagedown _end clear eject insert left right up down mouse_left mouse_right mouse_middle mouse_back mouse_forward
"""

abstract type KeyEvent{key} end

struct KeyPress{key} <: KeyEvent{key}
  keycode::Int
  is_repeat::Bool
  window
end
KeyPress{key}(keycode, window) where key = KeyPress{key}(Int(keycode), false, window)

struct KeyRelease{key} <: KeyEvent{key}
  keycode::Int
  is_repeat::Bool
  window
end
KeyRelease{key}(keycode, window) where key = KeyRelease{key}(Int(keycode), false, window)

struct MouseMove
  position::Vec2{px}
  window
end

"""
The user typed `char`. A key press says which key went down. This says which
character that made on the user's keyboard layout, after Shift, Option and
dead keys: `?` from Shift and `/` on a US keyboard, or `é` from Option-E then E.
Keys held with Cmd don't type anything.
"""
struct Typed
  char::Char
  window
end

"""
What `frame` returns when it drew the window itself, with the graphics card,
like `drawing` in skia.jl does. Then there are no pixels to send to the card.
"""
struct Drawn end

# What `drawing` in skia.jl returns: Skia's own buffer, wrapped but not copied
const SkiaFrame = Adjoint{ARGB32,<:Base.ReshapedArray{ARGB32,2,<:Base.ReinterpretArray{ARGB32,1,UInt32,Vector{UInt32}}}}

"""
Represents the screen/monitor where the window is displayed.
Provides access to screen size, resolution, and DPI scale factors.
"""
struct Screen
  monitor::Any
  size::Vec2{px}
  position::Vec2{px}
  content_scale::Vec2{Float32}
  name::String
end

"Create a synthetic `Screen` for tests or headless rendering without touching the OS."
virtual_screen(; size=Vec2{px}(1920px, 1080px), position=Vec2{px}(0px, 0px),
                 scale=Vec2{Float32}(2f0, 2f0), name="virtual") =
  Screen(nothing,
         Vec2{px}(convert(px, size[1]), convert(px, size[2])),
         Vec2{px}(convert(px, position[1]), convert(px, position[2])),
         Vec2{Float32}(Float32(scale[1]), Float32(scale[2])),
         String(name))

const default_screen_fn = Ref{Function}(virtual_screen)
Screen() = default_screen_fn[]()

const CURSOR_ALIASES = Dict{Symbol,Symbol}(
  :pointer => :hand,
  :grab => :hand,
  :grabbing => :hand,
  :resize_x => :ew_resize,
  :ew => :ew_resize,
  :resize_y => :ns_resize,
  :ns => :ns_resize,
  :move => :resize_all,
)

const STANDARD_CURSORS = Set{Symbol}((
  :arrow, :ibeam, :crosshair, :hand,
  :ew_resize, :ns_resize, :nwse_resize, :nesw_resize,
  :resize_all, :not_allowed,
))

"Normalize standard cursor symbols and aliases to one of the 10 canonical cursor names."
normalize_cursor_shape(shape::Symbol) = begin
  s = get(CURSOR_ALIASES, shape, shape)
  s in STANDARD_CURSORS ? s : :arrow
end

const cursor_standard_fn = Ref{Function}(_ -> nothing)
const cursor_custom_fn = Ref{Function}((_, _) -> nothing)

"Auto-managed OS cursor handle (standard shape or custom RGBA image)."
mutable struct Cursor
  image::AbstractMatrix
  hotspot::Vec2{px}
  shape::Union{Nothing,Symbol}
  handle::Any
end

Cursor(shape::Symbol) = begin
  canonical = normalize_cursor_shape(shape)
  h = cursor_standard_fn[](canonical)
  c = Cursor(Matrix{NTuple{4,RGBA{Colors.N0f8}}}(undef, 0, 0), Vec2{px}(0px, 0px), canonical, h)
  finalizer(destroy, c)
  c
end

Cursor(image::AbstractMatrix, hotspot=Vec2{px}(0px, 0px)) = begin
  hs = Vec2{px}(convert(px, hotspot[1]), convert(px, hotspot[2]))
  h = cursor_custom_fn[](image, hs)
  c = Cursor(image, hs, nothing, h)
  finalizer(destroy, c)
  c
end

"The cursor handles that nothing uses any more, which the loop destroys on the main thread."
const unused_cursors = Any[]
const unused_lock = Threads.SpinLock()   # SpinLock, since a finalizer can't wait for a lock that yields

"""
The finalizer of a Cursor. Julia runs it on whichever thread collects garbage.
OS cursor destruction must run on the main thread outside callbacks, so this
queues the raw handle for the event loop to release between frames.
"""
destroy(c::Cursor) = begin
  h = c.handle
  (h === nothing || h === C_NULL) && return nothing
  c.handle = nothing
  lock(() -> push!(unused_cursors, h), unused_lock)
  nothing
end

"Pop all queued unused cursor handles safely."
take_unused_cursors!() = lock(unused_lock) do
  list = copy(unused_cursors)
  empty!(unused_cursors)
  list
end

const default_cursor = Ref{Cursor}()

@abstract struct AbstractWindow
  handle::Ptr{Cvoid}=C_NULL
  glfw::Vector=[] # everything needed by GLFW to manage the window
  title::String=""
  size::Vec2{px}=Vec2(0px, 0px)
  position::Vec2{px}=Vec2(0px, 0px)
  mouse::Vec2{px}=Vec2(0px, 0px)
  keys::Keys=Keys(0)
  animating::Bool=false
  # While it isn't animating, the window is only drawn again when something
  # happens to it. Set `wake` to draw it again after that many seconds anyway,
  # e.g. to blink a caret. 0 means wait for as long as it takes.
  wake::Float64=0.0
  cursor::Cursor=default_cursor[]
  screen::Screen=Screen()
  focus::Any=nothing
  ui::Any=nothing
  # Set this before the window opens if its `frame` makes its own OpenGL calls.
  # The window's OpenGL context is then the current one in `onopen` and `frame`,
  # and `frame` returns `Drawn()`. Without it, a Mac window is drawn with Metal.
  opengl::Bool=false
end

"If your app only has one kind of window then you may as well just use this type."
@def mutable struct Window <: AbstractWindow
  buffer::Matrix{RGBA{Colors.N0f8}}=Matrix{RGBA{Colors.N0f8}}(undef, 0, 0)
end

"True while window `w` is on the screen."
Base.isopen(w::AbstractWindow) = w.handle != C_NULL || !isempty(w.glfw)

# --- Overridable window hooks ------------------------------------------------

"Generate a pixel buffer to display (or `Drawn()` when drawn directly to GPU)."
frame(w) = nothing

"Called on any keyboard/mouse button press or release."
onkey(w::AbstractWindow, event) = w.focus !== nothing ? onkey(w.focus, event) : nothing
onkey(target, event) = nothing

"Called with each character the user types, as a `Typed`."
ontype(w::AbstractWindow, event::Typed) = w.focus !== nothing ? ontype(w.focus, event) : nothing
ontype(target, event) = nothing

"Called when the mouse moves. Position is relative to the window's top-left."
onmouse(w::AbstractWindow, event::MouseMove) = w.focus !== nothing ? onmouse(w.focus, event) : nothing
onmouse(target, event) = nothing

"""
Called when the mouse leaves the window, or another window comes to the front,
after which macOS doesn't say where the mouse is. While a button is held, as in
a drag, it waits until the button comes up outside the window.
"""
onmouseleave(window) = nothing

"Called when either scroll wheel is moved. `delta` is a `Vec2{px}` in (horizontal, vertical) order."
onscroll(window, delta) = nothing

"Called on a trackpad pinch gesture. `scale` is the multiplicative zoom factor (`1 + magnification`)."
onpinch(window, scale) = nothing

"Called when files are dropped onto the window. `paths` is a vector of file paths."
onfiledrop(window, paths) = nothing

"Called once when the window first opens."
onopen(window) = nothing

"Called once when the window has closed."
onclose(window) = nothing

"Called when the user requests to close `window`. Return `false` to veto closing."
onclosing(window) = true

"Called when `window` gains (`true`) or loses (`false`) keyboard focus."
onfocus(window, focused::Bool) = nothing

"Called whenever the window logical size changes."
onresize(window, newsize) = nothing

"Called whenever the window position changes."
onreposition(window, pos) = nothing

"Called whenever the window framebuffer size changes."
onbuffer_resize(window, newsize) = nothing
onbuffer_resize(w::Window, (x, y)) = w.buffer = Matrix{RGBA{Colors.N0f8}}(undef, int(y), int(x))

"""
Called just before window `w` leaves the screen, while its OpenGL context is
current (or before its Metal window is destroyed). `skia.jl` releases GPU state here.
"""
drop_gpu!(w) = nothing

# --- Per-window callback registries ------------------------------------------

const focus_callbacks = Dict{UInt,Vector{Function}}()
const closing_callbacks = Dict{UInt,Vector{Function}}()

"Register a per-window focus listener `f(focused::Bool)` for `w`."
on_focus!(w::AbstractWindow, f::Function) = (push!(get!(Vector{Function}, focus_callbacks, objectid(w)), f); w)

"Register a per-window closing veto callback `f()::Bool` for `w`. Return `false` to cancel close."
on_closing!(w::AbstractWindow, f::Function) = (push!(get!(Vector{Function}, closing_callbacks, objectid(w)), f); w)

"Remove all per-window callbacks registered for `w`."
clear_window_callbacks!(w::AbstractWindow) = begin
  id = objectid(w)
  delete!(focus_callbacks, id)
  delete!(closing_callbacks, id)
  nothing
end

"Notify `onfocus` and all `on_focus!` callbacks for `w`."
fire_focus!(w::AbstractWindow, focused::Bool) = begin
  invokelatest(onfocus, w, focused)
  cbs = get(focus_callbacks, objectid(w), nothing)
  cbs === nothing || foreach(cb -> invokelatest(cb, focused), copy(cbs))
  nothing
end

"Evaluate `onclosing(w)` and all `on_closing!` callbacks. Returns `false` if any vetoes closing."
allow_close(w::AbstractWindow) = begin
  invokelatest(onclosing, w) === false && return false
  cbs = get(closing_callbacks, objectid(w), nothing)
  if cbs !== nothing
    for cb in copy(cbs)
      invokelatest(cb) === false && return false
    end
  end
  true
end

# --- Shared loop, Metal, and window state ------------------------------------

"False to fall back to OpenGL on macOS under GLFW. `MINIFB_METAL=0` sets it false when MiniFB loads."
const use_metal = Ref(true)
"Live MetalWindow handles keyed by `objectid(w)`."
const metal_windows = Dict{UInt,Ptr{Cvoid}}()

is_metal_window(w::AbstractWindow) = haskey(metal_windows, objectid(w))

"The windows that are on the screen, in the order they opened."
const windows = AbstractWindow[]
"The windows that `open` was given, which the loop hasn't put on the screen yet."
const waiting = AbstractWindow[]
"The windows that show something old, by `objectid`. The loop draws them on its next turn."
const stale = Set{UInt}()
"When each window on the screen was last drawn, by `objectid`."
const drawn = Dict{UInt,Float64}()
"How many seconds each window's last frame took to draw, by `objectid`."
const took = Dict{UInt,Float64}()
"The windows whose newest size has no frame yet, by `objectid`. `draw_now!` skipped it."
const behind = Set{UInt}()
"The windows whose last frame is drawn, but macOS couldn't show it, by `objectid`."
const unshown = Set{UInt}()
"The windows that the loop draws only because their `wake` time has passed, by `objectid`."
const timed = Set{UInt}()
"True while the loop runs."
const looping = Ref(false)
"True when `terminate!` was called while the loop runs."
const ending = Ref(false)
"True while the loop waits for input."
const idle = Ref(false)
"Set by `wake!`, on any thread: something changed that no window was told of."
const woken = Threads.Atomic{Bool}(false)
"True while `catch_up` is queued to run."
const queued = Ref(false)
"The most seconds that `draw_now!` waits between frames, while the user drags the edge of a window."
const MOST_REST = 0.1

"Say that window `w` shows something old, so the loop draws it again on its next turn."
stale!(w::AbstractWindow) = (push!(stale, objectid(w)); nothing)

"""
True while the loop draws window `w` only because its `wake` time has passed:
it got no input, nothing called `stale!` or `wake!`, and it isn't animating.
"""
on_time(w::AbstractWindow) = objectid(w) in timed

"True when window `w` asked to be drawn again after its `wake`, and that time has passed."
overdue(w::AbstractWindow) = w.wake > 0 && time() - get(drawn, objectid(w), 0.0) >= w.wake

"The windows that the loop should draw on this turn."
to_draw() = begin
  due = filter(w -> w.animating || objectid(w) in stale || overdue(w), windows)
  isempty(due) ? copy(windows) : due
end

"Note that `key` is up in window `w`."
release!(w::AbstractWindow, key) = (key in w.keys && (w.keys ⊻= key); nothing)

"True when `pos` is inside window `w`."
over_window(w::AbstractWindow, pos) = 0px <= pos[1] < w.size[1] && 0px <= pos[2] < w.size[2]

"Tell window `w` that the mouse has left it, unless a button is held."
mouse_left!(w::AbstractWindow) = begin
  any(in(w.keys), (Keys.mouse_left, Keys.mouse_right, Keys.mouse_middle)) && return nothing
  stale!(w)
  invokelatest(onmouseleave, w)
  nothing
end

"True when the system measures windows and the mouse in the screen's own pixels, as Windows and X11 do, and not in logical ones as a Mac does"
const physical_pixels = Ref(Sys.iswindows())

"How many of the pixels that the system measures window `w` in make one logical pixel"
win_scale(w::AbstractWindow; windows::Bool=physical_pixels[]) = windows ? w.screen.content_scale : Vec2{Float32}(1f0, 1f0)

"Convert a window/cursor position `(x, y)` into logical pixels using `scale`."
logical_pos(x::Real, y::Real, scale) = Vec2{px}(px(x / scale[1]), px(y / scale[2]))

"Physical client-area `(x, y)` for placing a newly opened window so its title bar stays on screen on Windows."
initial_pos(pos, frame, work, scale; windows::Bool=physical_pixels[]) = begin
  x, y = round(Int, flt(pos[1]) * scale[1]), round(Int, flt(pos[2]) * scale[2])
  windows || return (x, y)
  min_x, min_y = work.x + frame.left, work.y + frame.top
  (pos[1] == 0px && pos[2] == 0px) ? (min_x, min_y) : (x, max(y, min_y))
end

# --- Backend property/callback seams (wired in `__init__` by active backend) -

const apply_cursor_fn = Ref{Function}((_, _) -> nothing)
const apply_position_fn = Ref{Function}((_, _) -> nothing)
const apply_size_fn = Ref{Function}((_, _) -> nothing)
const apply_title_fn = Ref{Function}((_, _) -> nothing)
const getscreen_fn = Ref{Function}(_ -> Screen())
const draw_now_fn = Ref{Function}((_; dragged=true) -> nothing)

"Update `w.position` from OS events without echoing a window move back."
sync_position!(w::AbstractWindow, position) = begin
  pos = Vec2{px}(convert(px, position[1]), convert(px, position[2]))
  pos == w.position && return pos
  invokelatest(onreposition, w, pos)
  setfield!(w, :position, pos)
  w.screen = getscreen_fn[](w)
  pos
end

"Update `w.size` from OS events without echoing a window resize back."
sync_size!(w::AbstractWindow, size) = begin
  sz = Vec2{px}(convert(px, size[1]), convert(px, size[2]))
  sz == w.size && return sz
  invokelatest(onresize, w, sz)
  setfield!(w, :size, sz)
  w.screen = getscreen_fn[](w)
  sz
end

Base.setproperty!(w::AbstractWindow, ::Field{:cursor}, cursor) = begin
  c = cursor isa Cursor ? cursor : Cursor(cursor)
  setfield!(w, :cursor, c)
  isopen(w) && apply_cursor_fn[](w, c)
  cursor
end

Base.setproperty!(w::AbstractWindow, ::Field{:position}, position) = begin
  pos = Vec2{px}(convert(px, position[1]), convert(px, position[2]))
  pos == w.position && return position
  invokelatest(onreposition, w, pos)
  setfield!(w, :position, pos)
  isopen(w) && apply_position_fn[](w, pos)
  w.screen = getscreen_fn[](w)
  position
end

Base.setproperty!(w::AbstractWindow, ::Field{:size}, size) = begin
  sz = Vec2{px}(convert(px, size[1]), convert(px, size[2]))
  sz == w.size && return size
  invokelatest(onresize, w, sz)
  setfield!(w, :size, sz)
  isopen(w) && apply_size_fn[](w, sz)
  w.screen = getscreen_fn[](w)
  size
end

Base.setproperty!(w::AbstractWindow, ::Field{:title}, title) = begin
  s = String(title)
  s == w.title && return title
  setfield!(w, :title, s)
  isopen(w) && apply_title_fn[](w, s)
  title
end

function __init__()
  empty!(metal_windows)
  empty!(windows)
  empty!(waiting)
  empty!(stale)
  empty!(drawn)
  empty!(took)
  empty!(behind)
  empty!(unshown)
  empty!(timed)
  empty!(focus_callbacks)
  empty!(closing_callbacks)
  lock(() -> empty!(unused_cursors), unused_lock)
  looping[] = false
  ending[] = false
  idle[] = false
  woken[] = false
  queued[] = false
  physical_pixels[] = Sys.iswindows()
  use_metal[] = get(ENV, "MINIFB_METAL", "1") != "0"
  default_cursor[] = Cursor(Matrix{NTuple{4,RGBA{Colors.N0f8}}}(undef, 0, 0), Vec2{px}(0px, 0px), :arrow, nothing)
end

export int, flt, unpack, Keys, KeyEvent, KeyPress, KeyRelease, MouseMove, Typed, Drawn, SkiaFrame,
       Screen, virtual_screen, Cursor, STANDARD_CURSORS, normalize_cursor_shape, destroy, take_unused_cursors!,
       unused_cursors, unused_lock, default_cursor, AbstractWindow, Window,
       frame, onkey, ontype, onmouse, onmouseleave, onscroll, onpinch, onfiledrop,
       onopen, onclose, onclosing, onfocus, onresize, onreposition, onbuffer_resize, drop_gpu!,
       focus_callbacks, closing_callbacks, on_focus!, on_closing!, clear_window_callbacks!, fire_focus!, allow_close,
       use_metal, metal_windows, is_metal_window, windows, waiting, stale, drawn, took, behind, unshown, timed,
       looping, ending, idle, woken, queued, MOST_REST, stale!, on_time, overdue, to_draw,
       release!, over_window, mouse_left!, win_scale, physical_pixels, logical_pos, initial_pos, sync_position!, sync_size!,
       default_screen_fn, cursor_standard_fn, cursor_custom_fn,
       apply_cursor_fn, apply_position_fn, apply_size_fn, apply_title_fn, getscreen_fn, draw_now_fn, px, mm, Length
