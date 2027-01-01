# What MiniFB's own windows on Windows (win32.jl) and on Linux (x11.jl) share.
#
# The system tells a backend what happened to a window in the middle of its own
# calls, where a handler that takes long, or opens another window, does harm. So
# the backend only notes it, with `note!`. The loop tells the windows on its next
# turn, with `tell_windows!`, as macos.jl does with the events of AppKit.
#
# Both systems measure in the screen's own pixels. A `Window` measures in logical
# ones, which are `scale` times as big. A `Native` has the first kind, and what a
# window hears has the second.
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8
@use ModernGL: glViewport
@use "./types"...
@use "./gl" => GL

"What the system knows of a window that's on the screen. `system` holds what only one backend needs."
mutable struct Native{T}
  const window::AbstractWindow
  const handle::Ptr{Cvoid}
  place::NTuple{2,Int}      # of the top left of what's inside the frame, in the screen's pixels
  room::NTuple{2,Int}       # inside the frame, in the screen's pixels
  scale::Float32
  focused::Bool
  hidden::Bool              # minimised, so its frames aren't shown
  closing::Bool
  locked::Bool              # the pointer is hidden and held still: see `lock_cursor!` in main.jl
  far::NTuple{2,Float64}    # where a locked pointer would be by now, in the screen's pixels
  painter::Any              # what gl.jl shows pixels with, once a frame has needed it
  system::T
end
Native(w, handle, place, room, scale, system) =
  Native{typeof(system)}(w, handle, place, room, scale, false, false, false, false, (0.0, 0.0), nothing, system)

"Each window that's on the screen, by its handle"
const natives = Dict{Ptr{Cvoid},Native}()
native(w::AbstractWindow) = w.handle == C_NULL ? nothing : get(natives, w.handle, nothing)

"Something that happened to a window. `mods` is the modifier keys that were down then, or nothing when the system didn't say."
struct Event
  kind::Symbol
  window::AbstractWindow
  key::Keys
  code::Int
  down::Bool
  again::Bool               # a key that's held down, which the system sends again and again
  x::Float64
  y::Float64
  mods::Union{Nothing,Keys}
  text::String
end
Event(kind, w; key=Keys(0), code=0, down=false, again=false, x=0.0, y=0.0, mods=nothing, text="") =
  Event(kind, w, key, code, down, again, x, y, mods, text)

const events = Event[]
"True while a window hears of a scroll that a mouse wheel made, and not a touchpad"
const by_wheel = Ref(false)
"True when the system asked the whole program to end"
const quit_asked = Threads.Atomic{Bool}(false)

"""
Note an event, for the loop to tell its window. A mouse that moves can send a
thousand of them a second, and a window that's dragged by its edge sends many.
Only the newest of a run of those matters, so it takes the place of the last.
"""
note!(e::Event) = begin
  if !isempty(events) && e.kind in (:move, :resize, :place)
    last = events[end]
    last.kind === e.kind && last.window === e.window && pop!(events)
  end
  push!(events, e)
  nothing
end
note!(kind::Symbol, w::AbstractWindow; kw...) = note!(Event(kind, w; kw...))

has_pending_events() = quit_asked[] || !isempty(events)

"Forget the keys, the text and the mouse that no window has heard of yet, as those that came while another program's window was over this one"
drop_input!() = (filter!(e -> !(e.kind in (:key, :text, :button, :move, :scroll, :pinch)), events); nothing)

"Tell each window what happened to it since the last turn"
tell_windows!() = begin
  Threads.atomic_xchg!(quit_asked, false) && ask_to_quit!()
  while !isempty(events)
    tell!(popfirst!(events))
  end
  nothing
end

"Ask each window if it can close, and close those that say yes"
ask_to_quit!() =
  for w in copy(windows)
    ask_to_close!(w)
  end

ask_to_close!(w::AbstractWindow) = begin
  n = native(w)
  (n === nothing || n.closing) && return nothing
  allow_close(w) ? (n.closing = true) : stale!(w)
  nothing
end

logical(n::Native, (x, y)) = Vec2{px}(px(x / n.scale), px(y / n.scale))

const MODIFIERS = (Keys.shft, Keys.ctrl, Keys.opt, Keys.cmd)
modifiers!(w::AbstractWindow, mods::Nothing) = nothing
modifiers!(w::AbstractWindow, mods::Keys) =
  for key in MODIFIERS
    key in mods ? (w.keys |= key) : release!(w, key)
  end

const BUTTONS = (Keys.mouse_left, Keys.mouse_right, Keys.mouse_middle, Keys.mouse_back, Keys.mouse_forward)
"Each key that a keyboard has. The backend fills it in, so that `release_keys!` knows them."
const keyboard = Dict{Int,Keys}()

"Release each key that's down in window `w`, which has lost the keyboard: another window gets the key-up"
release_keys!(w::AbstractWindow) =
  for (code, key) in keyboard
    key in w.keys || continue
    release!(w, key)
    invokelatest(onkey, w, KeyRelease{key}(code, w))
  end

"Tell the window of `e` what happened"
tell!(e::Event) = begin
  w = e.window
  n = native(w)
  (n === nothing || n.closing) && return nothing
  e.kind in (:leave,) || stale!(w)
  # A key that comes up while another window has the keyboard is news to that window alone, so this one doesn't note it as down
  (n.focused || e.kind in (:move, :button, :scroll, :pinch)) && modifiers!(w, e.mods)
  tell!(w, n, e, Val(e.kind))
  nothing
end

tell!(w, n, e, ::Val{:key}) = begin
  key = e.key
  if e.down
    e.again || (w.keys |= key)
    invokelatest(onkey, w, KeyPress{key}(e.code, e.again, w))
  else
    release!(w, key)
    invokelatest(onkey, w, KeyRelease{key}(e.code, w))
  end
end
tell!(w, n, e, ::Val{:text}) = foreach(c -> invokelatest(ontype, w, Typed(c, w)), e.text)
tell!(w, n, e, ::Val{:move}) = begin
  spot = logical(n, (e.x, e.y))
  invokelatest(onmouse, w, MouseMove(spot, w))
  w.mouse = spot
end
tell!(w, n, e, ::Val{:button}) = begin
  w.mouse = logical(n, (e.x, e.y))
  key = e.key
  if e.down
    w.keys |= key
    invokelatest(onkey, w, KeyPress{key}(0, w))
  else
    release!(w, key)
    invokelatest(onkey, w, KeyRelease{key}(0, w))
    over_window(w, w.mouse) || mouse_left!(w)
  end
end
tell!(w, n, e, ::Val{:leave}) = mouse_left!(w)
tell!(w, n, e, ::Val{:scroll}) = begin
  before = by_wheel[]
  by_wheel[] = e.down
  try
    invokelatest(onscroll, w, Vec2{px}(px(e.x), px(e.y)))
  finally
    by_wheel[] = before
  end
end
tell!(w, n, e, ::Val{:pinch}) = invokelatest(onpinch, w, e.x)
tell!(w, n, e, ::Val{:resize}) = begin
  sync_size!(w, logical(n, n.room))
  invokelatest(onbuffer_resize, w, n.room)
end
tell!(w, n, e, ::Val{:place}) = sync_position!(w, logical(n, n.place))
tell!(w, n, e, ::Val{:scale}) = begin
  rescreen!(w, n)
  sync_position!(w, logical(n, n.place))
  sync_size!(w, logical(n, n.room))
  rescreen!(w, n)
  invokelatest(onbuffer_resize, w, n.room)
end
tell!(w, n, e, ::Val{:focus}) = begin
  e.down || mouse_left!(w)
  fire_focus!(w, e.down)
  e.down || release_keys!(w)
end
tell!(w, n, e, ::Val{:close}) = ask_to_close!(w)
tell!(w, n, e, ::Val{:files}) = invokelatest(onfiledrop, w, String.(split(e.text, '\0', keepempty=false)))
tell!(w, n, e, ::Val{:stale}) = nothing

"Give `w` the screen that it's on, with the scale that the system says the window has"
rescreen!(w::AbstractWindow, n::Native) = begin
  s = getscreen_fn[](w)
  w.screen = Screen(s.monitor, s.size, s.position, Vec2{Float32}(n.scale, n.scale), s.name)
end

# --- screens -------------------------------------------------------------------

"The one of `screens` that most of window `w` is on. A screen's `monitor` is its number there, from 0."
screen_of(w::AbstractWindow, screens::Vector{Screen}) = begin
  isempty(screens) && return w.screen
  w.handle == C_NULL && return screens[1]
  corner, size = w.position, w.size
  shown(s) = begin
    across = min(corner[1] + size[1], s.position[1] + s.size[1]) - max(corner[1], s.position[1])
    down = min(corner[2] + size[2], s.position[2] + s.size[2]) - max(corner[2], s.position[2])
    max(0px, across) * max(0px, down)
  end
  at = w.screen.monitor
  if at isa Int && 0 <= at < length(screens)
    s = screens[at + 1]
    shown(s) == size[1] * size[2] && return s   # it stays with its screen while it's all there
  end
  screens[findmax(shown, screens)[2]]
end

# --- drawing ------------------------------------------------------------------

"""
Draw window `w`, whose OpenGL context is the current one, and show it with
`swap(n)`. A frame of nothing leaves the window as it is. A minimised window
has its frames too, as on a Mac, since a program does its work in them. They
only aren't shown.
"""
draw_native(swap, w::AbstractWindow) = begin
  n = native(w)
  (n === nothing || minimum(n.room) <= 0) && return nothing
  make_context_current_fn[](n)
  glViewport(0, 0, n.room...)
  image = invokelatest(frame, w)
  (image === nothing || n.hidden) && return nothing
  if !(image isa Drawn)
    n.painter === nothing && (n.painter = GL.painter())
    GL.paint(n.painter, image)
  end
  native(w) === n && swap(n)   # `frame` can have closed the window
  nothing
end
const make_context_current_fn = Ref{Function}(_ -> nothing)

"Put window `w`, which the backend has made, in the loop, and tell it that it's open"
opened!(w::AbstractWindow, n::Native) = begin
  setfield!(w, :handle, n.handle)
  natives[n.handle] = n
  sync_position!(w, logical(n, n.place))
  sync_size!(w, logical(n, n.room))
  rescreen!(w, n)
  push!(windows, w)
  stale!(w)
  invokelatest(onopen, w)
  invokelatest(onbuffer_resize, w, n.room)
  w
end

"Take window `w` off the screen with `destroy(n)`, give back what it used, and tell it that it has closed"
shut_native!(destroy, w::AbstractWindow) = begin
  id = objectid(w)
  n = native(w)
  if n !== nothing
    make_context_current_fn[](n)
    n.painter === nothing || GL.free(n.painter)
    invokelatest(drop_gpu!, w)
    delete!(natives, n.handle)
    setfield!(w, :handle, C_NULL)
    destroy(n)
  end
  filter!(e -> e.window !== w, events)
  filter!(o -> o !== w, windows)
  foreach(d -> delete!(d, id), (stale, drawn, took, behind, unshown))
  clear_window_callbacks!(w)
  invokelatest(onclose, w)
  nothing
end

should_close(w::AbstractWindow) = (n = native(w); n !== nothing && n.closing)

"Mark window `w` to close on the loop's next turn. A window that isn't on the screen is told now."
close_native!(w::AbstractWindow) = begin
  n = native(w)
  if n !== nothing
    n.closing = true
  else
    filter!(o -> o !== w, waiting)
    clear_window_callbacks!(w)
    invokelatest(onclose, w)
  end
  nothing
end

framebuffer_size(w::AbstractWindow) = (n = native(w); n === nothing ? (0, 0) : n.room)
is_focused(w::AbstractWindow) = (n = native(w); n !== nothing && n.focused)

"""
Draw the windows that need it while the system holds the loop in a loop of its
own, as Windows does while you drag a window by its edge. `idle` says that MiniFB
waits for input, so no frame is half drawn.
"""
draw_meanwhile!() = begin
  idle[] || return nothing
  tell_windows!()
  Threads.atomic_xchg!(woken, false) && foreach(stale!, windows)
  for w in copy(windows)
    (w.animating || objectid(w) in stale || overdue(w)) || continue
    delete!(stale, objectid(w))
    draw_now_fn[](w)
  end
  nothing
end


"When the next frame of an animation should start, by the clock of the backend"
const due = Ref(0.0)

"""
Say when the next frame of an animation should start, in seconds, and remember it.
`now` is the time and `period` is how long the screen shows a frame for. The
frames keep a schedule, so a wait that ends late doesn't make the ones after it
late too. `beat` is a time when the screen began a frame, if the system knows.
The schedule moves towards it by a little each frame, so one wrong beat does no
harm, as from a screen that goes from 60 frames a second to 120.
"""
next_frame!(now::Float64, period::Float64, beat::Union{Nothing,Float64}=nothing) = begin
  t = due[]
  t <= now && (t += period)     # a frame that input brought on early leaves its time to the next
  (t <= now || t > now + 1.5period) && return due[] = now   # the last frame took too long, or this is the first
  beat === nothing || (t += clamp(rem(beat - t, period, RoundNearest), -period / 16, period / 16))
  due[] = max(now, t)
end

forget!() = begin
  empty!(natives)
  empty!(events)
  by_wheel[] = false
  quit_asked[] = false
  due[] = 0.0
  make_context_current_fn[] = _ -> nothing
  nothing
end
__init__() = forget!()

export next_frame!, Native, natives, native, Event, events, note!, tell_windows!, by_wheel, quit_asked, ask_to_quit!, keyboard,
       logical, rescreen!, screen_of, draw_native, make_context_current_fn, opened!, shut_native!, close_native!, draw_meanwhile!
