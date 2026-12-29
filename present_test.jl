# Tests that a frame which macOS can't show is shown as soon as it can. macOS
# says no by giving the window's Metal layer nothing to draw on, so the test
# makes the layer do that for a second.
#
# It opens a small window for about two seconds. Run it in Ladder's folder, once
# for each kind of window: `KIP_FROZEN=1 julia -O0 --project=. ../MiniFB.jl/present_test.jl`,
# and the same with `MINIFB_BACKEND=glfw` in front.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window stale!
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)

"Run `f` on the main thread in `seconds`, while the loop waits for input"
after(f, seconds) =
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, seconds * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, f)

const REFUSE = Ref(false)
const ASKED = Ref(0)   # how many times MiniFB asked the layer for something to draw on
const GIVEN = Ref(0)   # how many times it got it
const FRAMES = Ref(0)

const METHOD = ccall(:class_getInstanceMethod, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}),
                     ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), "CAMetalLayer"), sel("nextDrawable"))
const REAL = ccall(:method_getImplementation, Ptr{Cvoid}, (Ptr{Cvoid},), METHOD)
next_drawable(layer::Ptr{Cvoid}, cmd::Ptr{Cvoid})::Ptr{Cvoid} = begin
  ASKED[] += 1
  REFUSE[] && return C_NULL
  GIVEN[] += 1
  ccall(REAL, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), layer, cmd)
end

counts() = (asked=ASKED[], given=GIVEN[], frames=FRAMES[])
const SEEN = NamedTuple[]
shown(_) = (push!(SEEN, counts()); foreach(close, MiniFB.windows); MiniFB.wake!(); nothing)
allow(_) = (push!(SEEN, counts()); REFUSE[] = false; after(@cfunction(shown, Cvoid, (Ptr{Cvoid},)), 0.6); nothing)
refuse(_) = begin
  push!(SEEN, counts())
  REFUSE[] = true
  stale!(MiniFB.windows[1])
  MiniFB.wake!()
  after(@cfunction(allow, Cvoid, (Ptr{Cvoid},)), 1)
  nothing
end

MiniFB.frame(::Window) = (FRAMES[] += 1; fill(RGBA{N0f8}(0.8, 0.5, 0.2, 1), 100, 200))
MiniFB.onopen(::Window) = after(@cfunction(refuse, Cvoid, (Ptr{Cvoid},)), 0.8)

Sys.isapple() && @testset "a frame that macOS couldn't show is shown later ($(MiniFB.backend_name()))" begin
  ccall(:method_setImplementation, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), METHOD,
        @cfunction(next_drawable, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid})))
  open(Window(title="present test", size=Vec2{px}(200px, 100px), position=Vec2{px}(60px, 60px)))
  opened, refused, later = SEEN
  @test opened.given == opened.asked > 0
  @test refused.frames > opened.frames && refused.given == opened.given
  @test refused.asked - opened.asked < 10    # it rests between tries
  @test later.given == refused.given + 1     # shown once
  @test later.frames == refused.frames       # and not drawn again for that
end
