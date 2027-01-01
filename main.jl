# MiniFB.jl entry point: OS-agnostic core + runtime backend selection.
#
# Each system has windows of its own: `:macos` (AppKit and Metal), `:windows`
# (Win32 and OpenGL) and `:x11` (Xlib and OpenGL, on Linux). `:glfw` is for a
# computer where those don't work, and for `MINIFB_BACKEND=glfw`.
@use "github.com/jkroso/Prospects.jl" @def   # Apps import these three names from here too
@use GeometryBasics: Vec2, Vec2i
@use "./types"...
@use "./metal_bridge" => MetalBridge
@use "./macos" => MacOS
@use "./win32" => Win32
@use "./x11" => X11
@use "./context" => GLContext
@use "./glfw" => GLFWBackend
@use "./choose" => Choose

const active_backend = Ref{Module}(GLFWBackend)
const active_backend_name = Ref{Symbol}(:glfw)

backend() = active_backend[]
backend_name() = active_backend_name[]

"The windows that this system has of its own, and their name, or nothing"
own_windows() = Sys.isapple() ? (MacOS, :macos) : Sys.iswindows() ? (Win32, :windows) : Sys.isunix() ? (X11, :x11) : nothing
wants_native() = own_windows() !== nothing && get(ENV, "MINIFB_BACKEND", "native") != "glfw"

"True when MiniFB uses GLFW only because the system's own windows don't work. The first `open` says so."
const fell_back = Ref(false)
"Why the system's own windows don't work"
why_fell_back() = Sys.isapple() ? MetalBridge.problem() : own_windows()[1].problem()

function __init__()
  empty!(metal_windows)
  use_metal[] = get(ENV, "MINIFB_METAL", "1") != "0"
  draw_now_fn[] = draw_now!
  fell_back[] = wants_native() && !own_windows()[1].available()
  if wants_native() && !fell_back[]
    active_backend[], active_backend_name[] = own_windows()
  else
    active_backend[] = GLFWBackend
    active_backend_name[] = :glfw
  end
  retrying[] = false
  active_backend[].init!()
  nothing
end

# --- Backend-delegated operations --------------------------------------------

show!(w::AbstractWindow) = backend().show!(w)
redraw(w::AbstractWindow) = backend().redraw(w)
shut!(w::AbstractWindow) = backend().shut!(w)
wake!() = backend().wake!()
wait_events(seconds=Inf) = backend().wait_events(seconds)
poll_events() = backend().poll_events()
drain_events!() = backend().drain_events!()
destroy_unused_cursors!() = backend().destroy_unused_cursors!()
trigger_live_resize!(w::AbstractWindow, width::Integer, height::Integer) = backend().trigger_live_resize!(w, width, height)

native_handle(w::AbstractWindow) = backend().native_handle(w)
is_focused(w::AbstractWindow) = backend().is_focused(w)
front!(w::AbstractWindow) = backend().front!(w)

"""
Close every window, without asking `onclosing`, and shut down what MiniFB uses
to show them. While the loop runs, the loop does this on its next turn, since
GLFW can't destroy a window inside a callback such as `onkey`.
"""
terminate!() = begin
  looping[] || return backend().terminate!()
  ending[] = true
  foreach(close, [waiting; windows])
  wake!()
end

clipboard(w::AbstractWindow) = backend().clipboard(w)
clipboard() = backend().clipboard()
clipboard!(w::AbstractWindow, text::AbstractString) = backend().clipboard!(w, text)
clipboard!(text::AbstractString) = backend().clipboard!(text)

"The paths of the files that were copied in a file manager. It's always empty with a Mac's own windows and with GLFW's."
clipboard_files() = (b = backend(); isdefined(b, :clipboard_files) ? b.clipboard_files() : String[])
"""
The picture that was copied, like a screenshot: the kind of its file, "png",
"jpeg", "webp", "gif" or "bmp", and the bytes of the file. It's nothing when
there's none, and always with a Mac's own windows and with GLFW's.
"""
clipboard_picture() = (b = backend(); isdefined(b, :clipboard_picture) ? b.clipboard_picture() : nothing)
"Copy a picture, which `png` has as the bytes of a PNG file, for any program to paste. False when that didn't work, and always with a Mac's own windows and with GLFW's."
clipboard_picture!(png::AbstractVector{UInt8}) = (b = backend(); isdefined(b, :clipboard_picture!) ? b.clipboard_picture!(Vector{UInt8}(png)) : false)
"""
Hide the pointer and hold it still, so that `cursor_pos(w)` says how far the
mouse has gone, as a 3D view needs. The pointer is let go while another window
has the keyboard, and it's locked again when `w` gets the keyboard back.
"""
lock_cursor!(w::AbstractWindow, locked::Bool) = backend().lock_cursor!(w, locked)
set_cursor_pos!(w::AbstractWindow, x, y) = backend().set_cursor_pos!(w, x, y)
cmd_sides(w::AbstractWindow) = backend().cmd_sides(w)
cmd_sides() = backend().cmd_sides()
scrolled_by_wheel() = backend().scrolled_by_wheel()
set_ime_rect!(w::AbstractWindow, x, y, width, height) = backend().set_ime_rect!(w, x, y, width, height)
framebuffer_size(w::AbstractWindow) = backend().framebuffer_size(w)
cursor_pos(w::AbstractWindow) = backend().cursor_pos(w)
screens() = backend().screens()
primary_screen() = backend().primary_screen()
getscreen(w::AbstractWindow) = backend().getscreen(w)
set_opaque!(w::AbstractWindow, opaque::Bool) = backend().set_opaque!(w, opaque)
make_context_current(w::AbstractWindow) = backend().make_context_current(w)
"""
Have the mouse move window `w` until its button comes up, as when you drag it by
its title bar. The window never hears the button go up. False when the backend can't, as on a Mac, where the app asks AppKit.
"""
drag_by_mouse!(w::AbstractWindow) = isdefined(backend(), :drag_by_mouse!) && (backend().drag_by_mouse!(w); true)
"Have the system draw the title bar of `w` dark, or light. False when the backend can't."
dark_title_bar!(w::AbstractWindow, dark::Bool) = isdefined(backend(), :set_dark!) && (backend().set_dark!(w, dark); true)
"""
Have the system draw the title bar of `w` in the colour `bar`, and its words in
`words`. Asking for the colours that it has costs nothing. False when the backend can't.
"""
colour_title_bar!(w::AbstractWindow, bar, words) = isdefined(backend(), :set_bar_colour!) && (backend().set_bar_colour!(w, bar, words); true)
"""
Have window `w` fill its screen with no frame, or with `on` false put it back
where it was. On Linux the desktop takes a moment. False when the backend
can't, as on a Mac, where the app asks AppKit.
"""
full_screen!(w::AbstractWindow, on::Bool=true) = isdefined(backend(), :full_screen!) && (backend().full_screen!(w, on); true)
"True while window `w` fills its screen, as `full_screen!` makes it"
is_full_screen(w::AbstractWindow) = isdefined(backend(), :is_full_screen) && backend().is_full_screen(w)
"""
Show the system's own window for choosing a file over window `w`, and wait
until the person has chosen or cancelled. It gives the path, or nothing.

- `save`: a name for the file, when it asks where to save one
- `folder`: true when it asks for a folder
- `from`: the folder that it starts in
- `kinds`: the endings of the files that can be chosen, like `["png", "jpg"]`

What you type meanwhile isn't told to `w`. It gives nothing on a Mac, where the
app asks AppKit, and where `can_choose()` is false.
"""
choose_path(w::AbstractWindow; kw...) = begin
  b = backend()
  path = Choose.choose_path(Ptr{Cvoid}(native_handle(w)); pump=() -> isdefined(b, :Shared) ? (b.poll_events(); b.Shared.drop_input!()) : nothing, kw...)
  isdefined(b, :Shared) && b.Shared.drop_input!()
  path
end
"""
Ask the person the question `title` in the system's own window over window
`w`, and wait for the answer. `words` are under it, in smaller letters, and
`app` is the name of the app. `buttons` are the answers, and it gives the
number of the one they click. The first is the safe one: it's what closing the
window gives. What you type meanwhile isn't told to `w`. It gives nothing on a
Mac, where the app asks AppKit, and where `can_choose()` is false.
"""
ask_person(w::AbstractWindow; kw...) = begin
  b = backend()
  answer = Choose.ask_person(Ptr{Cvoid}(native_handle(w)); pump=() -> isdefined(b, :Shared) ? (b.poll_events(); b.Shared.drop_input!()) : nothing, kw...)
  isdefined(b, :Shared) && b.Shared.drop_input!()
  answer
end
"True when `choose_path` and `ask_person` can show a window: on Windows, and on Linux when the desktop has a program for it, `zenity` or `kdialog`"
can_choose() = Choose.can_choose()
register_drag_types!(w::AbstractWindow, types::AbstractVector{<:AbstractString}) = backend().register_drag_types!(w, types)
set_drag_handler!(enter_cb, drop_cb) = backend().set_drag_handler!(enter_cb, drop_cb)

# Forward GLFW key helper for existing unit tests (`keymap_test.jl`)
handle_key!(args...) = GLFWBackend.handle_key!(args...)

"""
Close window `w`. The loop takes it off the screen on its next turn, and then
tells it with `onclose`. A window that isn't on the screen, like one a test
makes, is told now.
"""
Base.close(w::AbstractWindow) = backend().close!(w)

# --- Unified event loop ------------------------------------------------------

"""
Open window `w`. The first window that's opened runs the loop that draws every
window, so this returns when the last window has closed. While that loop
runs, this returns at once, and the window is on the screen a moment later.
"""
Base.open(w::AbstractWindow) = begin
  any(o -> o === w, waiting) || isopen(w) || push!(waiting, w)
  looping[] && return nothing
  if fell_back[]
    fell_back[] = false
    @warn "MiniFB opens GLFW windows, because $(why_fell_back())"
  end
  looping[] = true
  b = backend()
  try
    while true
      b.destroy_unused_cursors!()
      while !isempty(waiting)
        b.show!(popfirst!(waiting))
      end
      b.drain_events!()
      isempty(windows) && break
      due = to_draw()
      woke = Threads.atomic_xchg!(woken, false)
      for win in copy(windows)
        if b.should_close(win)
          b.shut!(win)
        elseif any(o -> o === win, due)
          id = objectid(win)
          !woke && !win.animating && !(id in stale) && overdue(win) && push!(timed, id)
          delete!(stale, id)
          try
            draw!(win)
          finally
            delete!(timed, id)
          end
        end
      end
      isempty(windows) && isempty(waiting) && break
      b.set_animating!(any(win -> win.animating, windows))
      yield()
      # A window that opened or closed, or went stale, while the others were drawn is seen to first
      if isempty(waiting) && !isempty(windows) &&
         !any(win -> objectid(win) in stale || b.should_close(win), windows) &&
         !b.has_pending_events()
        wait_for_input()
      end
    end
  finally
    b.set_animating!(false)
    foreach(b.shut!, copy(windows))
    empty!(waiting)
    b.destroy_unused_cursors!()
    looping[] = false
    ending[] && (ending[] = false; b.terminate!())
  end
  nothing
end

"Wait until a window gets input, or until the first window's `wake` time."
wait_for_input() = begin
  idle[] = true
  b = backend()
  try
    any(w -> w.animating, windows) && return b.wait_animating()
    now = time()
    left = minimum((get(drawn, objectid(w), now) + w.wake - now for w in windows if w.wake > 0), init=Inf)
    left == Inf ? b.wait_events() : left > 0 ? b.wait_events(left) : b.poll_events()
  finally
    idle[] = false
  end
end

"Draw window `w`, and note when its frame started and how long it took."
draw!(w::AbstractWindow) = begin
  id = objectid(w)
  start = drawn[id] = time()
  delete!(behind, id)
  shown = invokelatest(redraw, w)
  took[id] = time() - start
  shown === true && delete!(unshown, id)
  shown === false && (push!(unshown, id); show_later!(RETRY))
  nothing
end

"How many seconds MiniFB waits before it tries again to show a frame."
const RETRY = 0.25
"True while `show_again` is queued to run."
const retrying = Ref(false)

"True when the user can see some of window `w`. Only a Mac window asks."
visible(w::AbstractWindow) = !Sys.isapple() ||
  ccall(:objc_msgSend, Culong, (Ptr{Cvoid}, Ptr{Cvoid}), native_handle(w),
        ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), "occlusionState")) & 2 != 0

"""
Show each frame that macOS couldn't show before. The frame is still in the
window's Metal surface, so nothing is drawn again. macOS can take a second to
say no, so this rests as long as that took, and it doesn't ask for a window
that's hidden.
"""
show_again(_) = begin
  retrying[] = false
  start = time()
  for w in windows
    id = objectid(w)
    id in unshown && visible(w) && MetalBridge.window_present(metal_windows[id]) && delete!(unshown, id)
  end
  isempty(unshown) || show_later!(max(RETRY, time() - start))
  nothing
end

"Ask macOS to run `show_again` in `seconds`."
show_later!(seconds) = begin
  retrying[] && return nothing
  retrying[] = true
  run_later(@cfunction(show_again, Cvoid, (Ptr{Cvoid},)), seconds)
end

"""
Draw window `w` now, if the loop is waiting for input. While the user drags an
edge of a window, macOS keeps the loop in that wait until the mouse button
goes up. When frames are slow and the edge is `dragged`, this skips some of the
sizes, so that the edge keeps up with the mouse. For a skipped size, the window
shows its last frame, unstretched, until the next one.
"""
draw_now!(w::AbstractWindow; dragged::Bool=true) = begin
  idle[] || return
  id = objectid(w)
  rested = time() - get(drawn, id, 0.0) - get(took, id, 0.0)
  rest = min(get(took, id, 0.0), MOST_REST)
  if dragged && rested < rest && later!(rest - rested)
    push!(behind, id)
    is_metal_window(w) && MetalBridge.window_fill_rest!(metal_windows[id])
    return
  end
  idle[] = false
  try
    draw!(w)
    idle[] = true
  catch
    # The window is still stale, so the loop draws it again when the wait ends.
  end
  nothing
end

"Draw each window whose newest size has no frame yet."
catch_up(_) = begin
  queued[] = false
  for w in copy(windows)
    objectid(w) in behind && draw_now!(w)
  end
  nothing
end

"Ask macOS to run the C function `f` in `seconds`, on this thread."
run_later(f, seconds) =
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, seconds * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, f)

"Ask macOS to run `catch_up` in `seconds`."
later!(seconds) = begin
  Sys.isapple() || return false
  queued[] && return true
  queued[] = true
  run_later(@cfunction(catch_up, Cvoid, (Ptr{Cvoid},)), seconds)
  true
end

export choose_path, can_choose, ask_person, Window, AbstractWindow, frame, redraw, onkey, KeyPress, KeyRelease, Keys, MouseMove, Typed, ontype,
       onopen, onclose, onclosing, onfocus, onmouse, onmouseleave, onscroll, onpinch, onfiledrop,
       onresize, onreposition, onbuffer_resize, Cursor, Screen, virtual_screen, screens, primary_screen,
       stale!, front!, win_scale, cursor_pos, set_opaque!, is_metal_window, use_metal, metal_windows,
       Drawn, wake!, on_time, int, flt,
       native_handle, is_focused, terminate!, lock_cursor!, set_cursor_pos!,
       cmd_sides, scrolled_by_wheel, set_ime_rect!, on_focus!, on_closing!, framebuffer_size,
       make_context_current, register_drag_types!, set_drag_handler!, drag_by_mouse!, dark_title_bar!, colour_title_bar!, full_screen!, is_full_screen, backend_name
