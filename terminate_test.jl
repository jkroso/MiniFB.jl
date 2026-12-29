# Tests that a key handler can call `terminate!`. GLFW can't destroy a window
# while it runs a handler, so the loop has to do it afterwards.
#
# It opens a small window for a moment. Run it in Ladder's folder, once for each
# kind of window: `KIP_FROZEN=1 julia -O0 --project=. ../MiniFB.jl/terminate_test.jl`,
# and the same with `MINIFB_BACKEND=glfw` in front.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window KeyPress Keys
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
cls(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)

"Run `f` on the main thread in `seconds`, while the loop waits for input"
after(f, seconds) =
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, seconds * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, f)

"Tell the first window's view that the key A went down, as macOS does"
press_a(_) = begin
  view = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), MiniFB.native_handle(first(MiniFB.windows)), sel("contentView"))
  a = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Cstring), cls("NSString"), sel("stringWithUTF8String:"), "a")
  # Type 10 is a key going down, and key code 0 is A
  event = ccall(:objc_msgSend, Ptr{Cvoid},
                (Ptr{Cvoid}, Ptr{Cvoid}, Culong, NTuple{2,Float64}, Culong, Float64, Clong, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Bool, Cushort),
                cls("NSEvent"),
                sel("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:"),
                10, (0.0, 0.0), 0, 0.0, 0, C_NULL, a, a, false, 0)
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), view, sel("keyDown:"), event)
  MiniFB.wake!()   # a real key ends the loop's wait, and this one doesn't
  nothing
end

"Close each window, so a loop that doesn't end fails the test and doesn't hang it"
close_all(_) = (foreach(close, MiniFB.windows); MiniFB.wake!(); nothing)

const PRESSED = Ref(0)
const CLOSED = String[]
MiniFB.frame(::Window) = fill(RGBA{N0f8}(0.8, 0.5, 0.2, 1), 100, 200)
MiniFB.onclose(w::Window) = push!(CLOSED, w.title)
MiniFB.onopen(w::Window) = w.title == "first" && after(@cfunction(press_a, Cvoid, (Ptr{Cvoid},)), 0.3)
MiniFB.onkey(w::Window, ::KeyPress{Keys.a}) = begin
  PRESSED[] += 1
  open(Window(title="waiting"))         # the loop hasn't shown this one yet
  MiniFB.terminate!()
end

Sys.isapple() && @testset "a key handler ends MiniFB ($(MiniFB.backend_name()))" begin
  w = Window(title="first", size=Vec2{px}(200px, 100px), position=Vec2{px}(60px, 60px))
  after(@cfunction(close_all, Cvoid, (Ptr{Cvoid},)), 5)
  start = time()
  open(w)
  @test time() - start < 4
  @test PRESSED[] == 1
  @test !isopen(w)
  @test sort(CLOSED) == ["first", "waiting"]
  @test isempty(MiniFB.windows) && isempty(MiniFB.waiting)
  @test !MiniFB.looping[]
  @test !MiniFB.GLFWBackend.GLFW.is_initialized()
end
