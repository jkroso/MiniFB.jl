# Tests what a window does when it gets the keyboard: it's drawn again, and it
# locks the pointer again if the app had locked it. GLFW does the second part by
# itself, so only the Mac's own windows are tested for that.
#
# It opens two small windows for about six seconds, hides the pointer for some of
# that, and brings Finder to the front twice.
# Run it in Ladder's folder, once for each kind of window:
# `KIP_FROZEN=1 julia -O0 --project=. ../MiniFB.jl/focus_test.jl`, and the same
# with `MINIFB_BACKEND=glfw` in front.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window front! lock_cursor! set_cursor_pos! cursor_pos
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)

"Run `f` on the main thread in `seconds`, while the loop waits for input"
after(f, seconds) =
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, seconds * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, f)

finder() = (run(`open -b com.apple.finder`, wait=false); nothing)
pointer_shows() = ccall(:CGCursorIsVisible, Cint, ()) != 0

const FOCUSED = Dict{String,Bool}("a" => false, "b" => false)
const DREW = Dict{String,Bool}()   # whether each window had the keyboard when it was last drawn
const STALE = Ref(false)    # whether `a` was due to be drawn when it was told that it has the keyboard
const REDREW = Ref(false)
const SHOWS = Bool[]
const PLACES = Any[]
const POINTER = Ref((0.0, 0.0))

window(title) = MiniFB.windows[findfirst(w -> w.title == title, MiniFB.windows)]
note() = (push!(SHOWS, pointer_shows()); push!(PLACES, cursor_pos(window("a"))))

# From the last step to the first. The windows open, and `b` has the keyboard
done(_) = (note(); foreach(close, MiniFB.windows); MiniFB.wake!(); nothing)
let_go(_) = (lock_cursor!(window("a"), false); front!(window("a")); after(@cfunction(done, Cvoid, (Ptr{Cvoid},)), 0.8); nothing)
returned(_) = (note(); finder(); after(@cfunction(let_go, Cvoid, (Ptr{Cvoid},)), 1); nothing)
covered(_) = (note(); front!(window("a")); after(@cfunction(returned, Cvoid, (Ptr{Cvoid},)), 0.8); nothing)
leave(_) = (note(); finder(); after(@cfunction(covered, Cvoid, (Ptr{Cvoid},)), 1); nothing)
lock_it(_) = begin
  REDREW[] = DREW["a"]
  MiniFB.backend_name() == :macos || return done(C_NULL)
  lock_cursor!(window("a"), true)
  set_cursor_pos!(window("a"), 5000, 4000)
  after(@cfunction(leave, Cvoid, (Ptr{Cvoid},)), 0.3)
  nothing
end
switch(_) = begin
  delete!(MiniFB.stale, objectid(window("a")))
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), MiniFB.native_handle(window("a")), sel("makeKeyAndOrderFront:"), C_NULL)
  after(@cfunction(lock_it, Cvoid, (Ptr{Cvoid},)), 0.5)
  nothing
end
# Another app can be in front by now, if someone is using the Mac
start(_) = (front!(window("b")); after(@cfunction(switch, Cvoid, (Ptr{Cvoid},)), 0.4); nothing)

new_window(title, x) = Window(title=title, size=Vec2{px}(200px, 100px), position=Vec2{px}(px(x), 60px))
MiniFB.frame(w::Window) = (DREW[w.title] = FOCUSED[w.title]; fill(RGBA{N0f8}(0.8, 0.5, 0.2, 1), 100, 200))
MiniFB.onfocus(w::Window, focused::Bool) = begin
  FOCUSED[w.title] = focused
  w.title == "a" && focused && (STALE[] = objectid(w) in MiniFB.stale)
end
MiniFB.onopen(w::Window) = w.title == "a" ? open(new_window("b", 300)) : after(@cfunction(start, Cvoid, (Ptr{Cvoid},)), 1)

"Where the pointer is on the screen"
pointer() = begin
  event = ccall(:CGEventCreate, Ptr{Cvoid}, (Ptr{Cvoid},), C_NULL)
  place = ccall(:CGEventGetLocation, NTuple{2,Float64}, (Ptr{Cvoid},), event)
  ccall(:CFRelease, Cvoid, (Ptr{Cvoid},), event)
  place
end

Sys.isapple() && @testset "a window that gets the keyboard ($(MiniFB.backend_name()))" begin
  place = pointer()
  open(new_window("a", 60))
  ccall(:CGWarpMouseCursorPosition, Cint, (NTuple{2,Float64},), place)

  @testset "is drawn again" begin
    @test STALE[]
    @test REDREW[]
  end
  MiniFB.backend_name() == :macos && @testset "locks the pointer again, unless the app has let it go" begin
    #                 locked  Finder in front  back   let go behind Finder, then back
    @test SHOWS == [false,  true,            false, true]
    # The locked mouse is where it was, give or take a touch of the real one
    @test all(p -> abs(p[1].value - 5000) < 500 && abs(p[2].value - 4000) < 500, PLACES[1:3])
    @test PLACES[4][1].value < 4000
  end
end
