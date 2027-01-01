# Tests that a window gets a frame at its new size while the loop waits for
# input. A drag of the window's edge keeps the loop in that wait until the
# mouse button goes up, and without a new frame macOS stretches the old one.
#
# The test changes a window's size from a function that macOS runs on the
# main thread while the loop waits, which is where a drag changes it.
#
# Another app, or macOS itself, can change the size too, with no drag. The window
# draws that size before macOS shows it, and then the loop goes round once.
#
# It opens four real windows, one after the other, for about a second each. If
# some input wakes `b` or `c` too early, it opens that one again, since the loop
# draws a window for any input. Run it with `julia --project=. resize_test.jl`.
@use Test: @test, @test_skip, @testset
@use "./main" => MiniFB
@use "./main" Window
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

"Run `f` on the main thread in `seconds`, when the loop next lets macOS handle events"
after(f, seconds) =
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, seconds * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, f)

size_of(w) = (round(Int, w.size[1].value), round(Int, w.size[2].value))

"""
Each frame: the window, its size, the size of its picture, how many frames
were being drawn when it started, and when it started
"""
const frames = []
const depth = Ref(0)
const deadline = Ref(time() + 20)

const a = Window(title="resize test", size=Vec2{px}(300px, 200px), position=Vec2{px}(60px, 60px))
const b = Window(title="slow resize test", position=Vec2{px}(60px, 60px))
const c = Window(title="slower resize test", position=Vec2{px}(60px, 60px))
const d = Window(title="resize from outside", size=Vec2{px}(300px, 200px), position=Vec2{px}(60px, 60px))
"How many seconds a frame of `b` or `c` takes, once `squeeze!` makes it slow. `c` is slower than `MiniFB.MOST_REST`."
const SLOW = IdDict{Window,Float64}(b => 0.06, c => 0.3)
"The windows that `squeeze!` made slow"
const slowed = Base.IdSet{Window}()
"The windows that the loop drew at their last size, because of some input, before the catch-up could"
const disturbed = Base.IdSet{Window}()

MiniFB.frame(w::Window) = begin
  depth[] += 1
  try
    now = size_of(w)
    push!(frames, (w, now, size(w.buffer), depth[], time()))
    if w === a
      # The first frame at 360×240 makes the window bigger, as a page that grows might
      now == (360, 240) && (w.size = Vec2{px}(400px, 260px))
      # The loop draws that size when the wait ends, and then the test is done
      now == (400, 260) && close(w)
    elseif w === d
      # The loop's own frame at the new size. It comes with no input, and ends the test.
      outside[] !== nothing && now == (360, 240) && close(w)
      on_mac && now == (360, 240) && push!(together, flag(layer(w), "presentsWithTransaction"))
    else
      w in slowed && Libc.systemsleep(SLOW[w])
      # Only the catch-up draws this size, unless some input wakes the loop. The
      # loop has taken the window off its list by now, and the catch-up hasn't.
      if now == (380, 250)
        objectid(w) in MiniFB.stale || push!(disturbed, w)
        close(w)
        MiniFB.wake!()
      end
    end
    time() > deadline[] && close(w)   # so a test that goes wrong doesn't wait for ever
    fill!(w.buffer, RGBA{N0f8}(0.8, 0.5, 0.2, 1))
  finally
    depth[] -= 1
  end
end

"True when the loop never drew `d` at its new size by itself"
const gave_up_outside = Ref(false)
stop_waiting(_) = (isopen(d) && (gave_up_outside[] = true; close(d); MiniFB.wake!()); nothing)

"What `push_out` saw: how many frames there were before the new size, and after"
const outside = Ref{Any}(nothing)
"Whether each frame of `d` at its new size went on the screen together with that size"
const together = Bool[]

"Change the size of `d` with a plain call to AppKit, as a window manager does"
push_out(_) = begin
  before = length(frames)
  MiniFB.MacOS.apply_size!(d, Vec2{px}(360px, 240px))
  outside[] = (before, length(frames))
  nothing
end

"What `grow` saw: how many frames there were before the new size, and after"
const seen = Ref((0, 0))

grow(_) = begin
  before = length(frames)
  MiniFB.trigger_live_resize!(a, 360, 240)
  seen[] = (before, length(frames))
  MiniFB.wake!()
  nothing
end

"What `squeeze!` saw for each window: whether the second size got a frame at once, how long that size took to set, and when"
const squeezed = IdDict{Window,Tuple{Bool,Float64,Float64}}()
"The windows that the test stopped waiting for, since the frame that `squeeze!` skipped never came"
const gave_up = Base.IdSet{Window}()

give_up(_) = begin
  for w in keys(squeezed)
    # A window that opened again since then has more time
    isopen(w) && time() - squeezed[w][3] > 4.9 && (push!(gave_up, w); close(w))
  end
  MiniFB.wake!()
  nothing
end

"The colour that the window of each slow test gave the part that its last frame doesn't cover"
const filled = IdDict{Window,Vector{Float64}}()
fill_colour(w) = begin
  c = msg(layer(w), "backgroundColor")
  c == C_NULL ? Float64[] : copy(unsafe_wrap(Array, ccall(:CGColorGetComponents, Ptr{Float64}, (Ptr{Cvoid},), c), 4))
end

const on_mac = MiniFB.backend_name() == :macos
layer(w) = msg(msg(MiniFB.native_handle(w), "contentView"), "layer")
flag(of, name) = ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}), of, ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name))
msg(to, name) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), to, ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name))
"The app that you were using when the test started"
const yours = Sys.isapple() ? msg(msg(msg(ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), "NSWorkspace"), "sharedWorkspace"), "frontmostApplication"), "retain") : C_NULL

"""
Give the front back to the app that you were using, and leave the mouse to it.
macOS then doesn't tell the test about your mouse and keyboard, which would wake
the loop.
"""
step_back(_) = begin
  for w in MiniFB.windows
    ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Bool), MiniFB.native_handle(w),
          ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), "setIgnoresMouseEvents:"), true)
  end
  yours == C_NULL || ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}, Culong), yours,
                           ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), "activateWithOptions:"), 0)
  nothing
end

squeeze!(w) = begin
  push!(slowed, w)
  MiniFB.trigger_live_resize!(w, 360, 240)   # drawn at once, since the window has rested since its first frame
  before = length(frames)
  set = @elapsed MiniFB.trigger_live_resize!(w, 380, 250)   # skipped, since the window hasn't rested at all
  squeezed[w] = (length(frames) > before, set, time())
  on_mac && (filled[w] = fill_colour(w))
  after(@cfunction(give_up, Cvoid, (Ptr{Cvoid},)), 5)
  nothing
end
squeeze_b(_) = squeeze!(b)
squeeze_c(_) = squeeze!(c)

"Where each window's layer puts a frame that doesn't have the window's size"
const gravity = String[]

# Each one waits until the window has rested longer than `MOST_REST`, so that
# its first frame, which Julia compiles, doesn't make the next one skip
MiniFB.onopen(w::Window) = begin
  on_mac && push!(gravity, unsafe_string(ccall(:objc_msgSend, Cstring, (Ptr{Cvoid}, Ptr{Cvoid}), msg(layer(w), "contentsGravity"),
                                               ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), "UTF8String"))))
  w === d && return after(@cfunction(push_out, Cvoid, (Ptr{Cvoid},)), 0.5)
  Sys.isapple() && w !== a && after(@cfunction(step_back, Cvoid, (Ptr{Cvoid},)), 0.05)
  after(w === a ? @cfunction(grow, Cvoid, (Ptr{Cvoid},)) :
        w === b ? @cfunction(squeeze_b, Cvoid, (Ptr{Cvoid},)) :
                  @cfunction(squeeze_c, Cvoid, (Ptr{Cvoid},)), w === a ? 0.3 : 0.5)
end

a.wake = 0.5
open(a)
# `b` and `c` wait for as long as it takes, so only the catch-up can draw them
for w in (b, c)
  for try_ in 1:8
    delete!(slowed, w)
    delete!(disturbed, w)
    filter!(f -> f[1] !== w, frames)
    w.size = Vec2{px}(300px, 200px)
    deadline[] = time() + 10
    open(w)
    w in disturbed || break
    println("Some input woke \"$(w.title)\", so it opens again")
  end
end

on_mac && (deadline[] = time() + 10; after(@cfunction(stop_waiting, Cvoid, (Ptr{Cvoid},)), 5); open(d))

framesof(w) = filter(f -> f[1] === w, frames)

@testset "A window that gets a new size while the loop waits is drawn at once" begin
  before, after = seen[]
  new = frames[before+1:after]
  @test length(new) == 1
  if !isempty(new)
    @test new[1][2] == (360, 240)
    # The picture has the window's new size, in the screen's pixels
    scale = a.screen.content_scale
    @test new[1][3] == (round(Int, 240scale[2]), round(Int, 360scale[1]))
  end
end

@testset "A frame that changes the window's size isn't drawn again inside itself" begin
  @test maximum(f -> f[4], framesof(a)) == 1
  # The loop draws the window at the size that frame gave it, once the wait ends
  @test last(framesof(a))[2] == (400, 260)
end

@testset "A window with slow frames skips a size, and draws it once it has rested" for w in (b, c)
  w in disturbed && (@test_skip "the mouse and the keyboard were never still"; continue)
  drew_at_once, set, when = squeezed[w]
  @test !drew_at_once
  # The edge of the window moved without waiting for a frame
  @test set < SLOW[w] / 2
  @test !(w in gave_up)
  late = filter(f -> f[2] == (380, 250), framesof(w))
  @test length(late) == 1
  # It rested as long as its last frame took, but not longer than `MOST_REST`
  rest = min(SLOW[w], MiniFB.MOST_REST)
  isempty(late) || @test rest * 0.9 < late[1][5] - when < rest + 0.15
end

on_mac && @testset "A size that another app sets is drawn before macOS shows it" begin
  before, after = outside[]
  @test after - before == 1
  @test frames[before+1][2] == (360, 240)
  @test first(together)                       # macOS shows the frame and the size together
  @test length(framesof(d)) > after - before + 1 && last(framesof(d))[2] == (360, 240)
  @test !gave_up_outside[]                    # the loop went round without any input
end

on_mac && @testset "A frame at an old size isn't stretched" begin
  @test all(==("topLeft"), gravity)
  # The rest of the window has the colour of the last frame's corner
  for w in (b, c)
    w in disturbed || @test filled[w] ≈ [204, 128, 51, 255] ./ 255 atol=0.01
  end
end
