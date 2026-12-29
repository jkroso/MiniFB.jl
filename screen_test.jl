# Tests what the user sees when a window opens and closes: it comes to the front
# and gets the keyboard, even when another app is in front, and it goes from the
# screen when it closes, though the program handles no more events.
#
# It brings Finder to the front, opens a small window for a few seconds, and then
# brings back the app that was in front. Then it opens five more, one after the
# other. Run it in Ladder's folder, once for each kind of window:
# `KIP_FROZEN=1 julia -O0 --project=. ../MiniFB.jl/screen_test.jl`, and the same
# with `MINIFB_BACKEND=glfw` in front.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window front!
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
cls(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)
msg(obj, name) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name))
msg(obj, name, arg) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name), arg)
nsstring(s) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Cstring), cls("NSString"), sel("stringWithUTF8String:"), s)
int(obj, name) = ccall(:objc_msgSend, Cint, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name))

"The name that macOS has for the app in front. A program only hears that it changed when it handles macOS's events."
app_in_front() = begin
  MiniFB.poll_events()
  id = msg(msg(msg(cls("NSWorkspace"), "sharedWorkspace"), "frontmostApplication"), "bundleIdentifier")
  id == C_NULL ? "" : unsafe_string(ccall(:objc_msgSend, Cstring, (Ptr{Cvoid}, Ptr{Cvoid}), id, sel("UTF8String")))
end

"Bring another app to the front, and wait until macOS has done it"
bring(app) = (run(`open -b $app`); sleep(1))

"How solid this program's windows are on the screen, from 0 for none to 1. A closed window fades to 0."
solidity() = begin
  list = ccall(:CGWindowListCopyWindowInfo, Ptr{Cvoid}, (UInt32, UInt32), 1, 0)
  all = map(0:Int(ccall(:objc_msgSend, Culong, (Ptr{Cvoid}, Ptr{Cvoid}), list, sel("count")))-1) do i
    info = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Culong), list, sel("objectAtIndex:"), i)
    int(msg(info, "objectForKey:", nsstring("kCGWindowOwnerPID")), "intValue") == getpid() || return 0.0
    ccall(:objc_msgSend, Float64, (Ptr{Cvoid}, Ptr{Cvoid}), msg(info, "objectForKey:", nsstring("kCGWindowAlpha")), sel("doubleValue"))
  end
  maximum(all, init=0.0)
end

"Run `f` on the main thread in `seconds`, while the loop waits for input"
after(f, seconds) =
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, seconds * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, f)

const FOCUSED = Bool[]
const SOLID = Float64[]
note() = (push!(FOCUSED, MiniFB.is_focused(MiniFB.windows[1])); push!(SOLID, solidity()))
# From the last step to the first: the window opens over Finder, Finder comes to the front, and the window asks to
back(_) = (note(); foreach(close, MiniFB.windows); MiniFB.wake!(); nothing)
covered(_) = (note(); front!(MiniFB.windows[1]); after(@cfunction(back, Cvoid, (Ptr{Cvoid},)), 0.8); nothing)
opened(_) = (note(); run(`open -b com.apple.finder`, wait=false); after(@cfunction(covered, Cvoid, (Ptr{Cvoid},)), 1); nothing)

shut(_) = (foreach(close, MiniFB.windows); MiniFB.wake!(); nothing)

MiniFB.frame(::Window) = fill(RGBA{N0f8}(0.8, 0.5, 0.2, 1), 100, 200)
MiniFB.onopen(w::Window) =
  w.title == "brief" ? after(@cfunction(shut, Cvoid, (Ptr{Cvoid},)), 0.3) : after(@cfunction(opened, Cvoid, (Ptr{Cvoid},)), 0.8)

Sys.isapple() && @testset "a window comes to the front, and goes when it closes ($(MiniFB.backend_name()))" begin
  before = app_in_front()
  try
    bring("com.apple.finder")
    @test app_in_front() == "com.apple.finder"
    open(Window(title="screen test", size=Vec2{px}(200px, 100px), position=Vec2{px}(60px, 60px)))
    Libc.systemsleep(1)   # Nothing handles macOS's events from here
    @test FOCUSED == [true, false, true]
    @test SOLID == [1, 1, 1]
    @test solidity() < 0.05
  finally
    isempty(before) || bring(before)
  end
end

# The first window that a program closes can go when a later one doesn't
Sys.isapple() && @testset "each window goes when it closes ($(MiniFB.backend_name()))" begin
  for _ in 1:5
    open(Window(title="brief", size=Vec2{px}(200px, 100px), position=Vec2{px}(60px, 60px)))
    Libc.systemsleep(0.5)
    @test solidity() < 0.05
  end
end
