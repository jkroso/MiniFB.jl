# Tests an animation while another window is minimised, and while its frames are slow.
#
# It opens three small windows for about seven seconds in all, and minimises one.
# Run it in Ladder's folder, once for each kind of window:
# `KIP_FROZEN=1 julia -O0 --project=. ../MiniFB.jl/anim_test.jl`, and the same
# with `MINIFB_BACKEND=glfw` in front.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window MouseMove
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
class(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)

"Run `f` on the main thread in `seconds`, while the loop waits for input"
after(f, seconds) =
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, seconds * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, f)

"Give the app a move of the mouse over `w`, without moving the pointer"
move_mouse(w) = begin
  number = ccall(:objc_msgSend, Clong, (Ptr{Cvoid}, Ptr{Cvoid}), MiniFB.native_handle(w), sel("windowNumber"))
  event = ccall(:objc_msgSend, Ptr{Cvoid},
                (Ptr{Cvoid}, Ptr{Cvoid}, Culong, Cdouble, Cdouble, Culong, Cdouble, Clong, Ptr{Cvoid}, Clong, Clong, Cfloat),
                class("NSEvent"), sel("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:"),
                5, 50.0, 50.0, 0, 0.0, number, C_NULL, 0, 0, 0f0)
  app = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), class("NSApplication"), sel("sharedApplication"))
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Bool), app, sel("postEvent:atStart:"), event, false)
end

const FRAMES = Dict("a" => 0, "b" => 0, "slow" => 0)
const RATES = Float64[]       # frames a second of `b`: at first, with `a` minimised, and with `a` animated too
const MARK = Ref((0, 0.0))
const HEARD = Ref(0)          # the slow window's frame in which it heard about the mouse

window(title) = MiniFB.windows[findfirst(w -> w.title == title, MiniFB.windows)]
mark!() = MARK[] = (FRAMES["b"], time())
rate!() = push!(RATES, (FRAMES["b"] - MARK[][1]) / (time() - MARK[][2]))

# From the last step to the first
done(_) = (rate!(); foreach(close, MiniFB.windows); MiniFB.wake!(); nothing)
animate_both(_) = (rate!(); window("a").animating = true; mark!(); after(@cfunction(done, Cvoid, (Ptr{Cvoid},)), 0.7); nothing)
minimised(_) = (mark!(); after(@cfunction(animate_both, Cvoid, (Ptr{Cvoid},)), 0.7); nothing)
minimise(_) = begin
  rate!()
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), MiniFB.native_handle(window("a")), sel("miniaturize:"), C_NULL)
  after(@cfunction(minimised, Cvoid, (Ptr{Cvoid},)), 1.2)
  nothing
end
start(_) = (mark!(); after(@cfunction(minimise, Cvoid, (Ptr{Cvoid},)), 0.7); nothing)

new_window(title, x) = Window(title=title, size=Vec2{px}(200px, 100px), position=Vec2{px}(px(x), 60px), animating=title != "a")
MiniFB.onopen(w::Window) =
  w.title == "a" ? open(new_window("b", 300)) :
  w.title == "b" ? after(@cfunction(start, Cvoid, (Ptr{Cvoid},)), 0.8) : nothing
MiniFB.frame(w::Window) = begin
  FRAMES[w.title] += 1
  if w.title == "slow"
    Libc.systemsleep(0.05)
    FRAMES["slow"] == 10 && move_mouse(w)
    FRAMES["slow"] == 30 && close(w)
  end
  fill(RGBA{N0f8}(0.8, 0.5, 0.2, 1), 100, 200)
end
MiniFB.onmouse(w::Window, ::MouseMove) = w.title == "slow" && FRAMES["slow"] >= 10 && HEARD[] == 0 && (HEARD[] = FRAMES["slow"])

Sys.isapple() && @testset "animation ($(MiniFB.backend_name()))" begin
  @testset "an animation keeps its speed when another window is minimised" begin
    open(new_window("a", 60))
    println("frames a second: ", round.(Int, RATES))
    @test RATES[2] > 0.8RATES[1]
    @test RATES[3] > 0.8RATES[1]
  end
  @testset "a window hears the mouse while its frames are slow" begin
    open(new_window("slow", 60))
    @test HEARD[] in 10:12
  end
end
