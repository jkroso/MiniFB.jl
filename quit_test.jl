# Tests that a quit closes the window at once. The loop used to hear of it
# only at the next input, and the app's answer said that it wouldn't quit,
# which stops a Mac from restarting.
#
# It opens four real windows, one after the other, for about two seconds
# each. Run it in Ladder's folder, whose version of Skia the Mac library needs:
# `KIP_FROZEN=1 julia -O0 --threads=4 --project=. ../MiniFB.jl/quit_test.jl`.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

const LATE = 8.0

"When the window that's open now is late"
const late_at = Ref(0.0)

"Close the window if it's late. An earlier window's timer can end while a later one is open."
close_late(::Ptr{Cvoid})::Cvoid = begin
  time() < late_at[] - 0.5 && return nothing
  foreach(close, copy(MiniFB.windows))
  MiniFB.wake!()
end

"Have macOS close the window after `LATE` seconds, so a quit that isn't heard fails the test and doesn't hang it"
wake_late() = begin
  late_at[] = time() + LATE
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, LATE * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, @cfunction(close_late, Cvoid, (Ptr{Cvoid},)))
end

MiniFB.frame(::Window) = fill(RGBA{N0f8}(1, 1, 1, 1), 120, 200)

"Open a window that `quit` closes, and give how many seconds it was open"
open_for(quit; title) = begin
  w = Window(title=title, size=Vec2{px}(200px, 120px), position=Vec2{px}(60px, 60px))
  wake_late()
  quit(w)
  start = time()
  open(w)
  @test !isopen(w)
  time() - start
end

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)

"Choose Quit in the app's menu, as ⌘Q does, in `seconds`"
menu_quit(seconds) = begin
  app = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}),
              ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), "NSApplication"), sel("sharedApplication"))
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Float64),
        app, sel("performSelector:withObject:afterDelay:"), sel("terminate:"), C_NULL, seconds)
end

"Press ⌘Q in `seconds`, by giving the app the key as macOS does"
press_quit(seconds) = begin
  cls(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)
  app = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), cls("NSApplication"), sel("sharedApplication"))
  q = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Cstring), cls("NSString"), sel("stringWithUTF8String:"), "q")
  # Type 10 is a key going down, bit 20 is ⌘, and key code 12 is Q
  event = ccall(:objc_msgSend, Ptr{Cvoid},
                (Ptr{Cvoid}, Ptr{Cvoid}, Culong, NTuple{2,Float64}, Culong, Float64, Clong, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Bool, Cushort),
                cls("NSEvent"),
                sel("keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:"),
                10, (0.0, 0.0), 1 << 20, 0.0, 0, C_NULL, q, q, false, 12)
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Float64),
        app, sel("performSelector:withObject:afterDelay:"), sel("sendEvent:"), event, seconds)
end

Sys.isapple() && @testset "quitting" begin
  # Without its library MiniFB opens GLFW's windows, and these tests would say nothing about its own
  @test MiniFB.backend_name() == (get(ENV, "MINIFB_BACKEND", "native") == "glfw" ? :glfw : :macos)

  # The menu bar has to hold Quit for ⌘Q to do anything
  @testset "⌘Q" begin
    @test 1.5 < open_for(_ -> press_quit(2.0), title="⌘Q test") < 4
  end

  # GLFW takes over the app's answer to ⌘Q when it starts. Version 3 of GLFW.jl starts it as soon as it loads
  @testset "⌘Q once GLFW has started" begin
    MiniFB.GLFWBackend.GLFW.Init()
    @test 1.5 < open_for(_ -> press_quit(2.0), title="⌘Q with GLFW test") < 4
  end

  @testset "Quit in the app's menu" begin
    @test 1.5 < open_for(_ -> menu_quit(2.0), title="menu quit test") < 4
  end

  @testset "a quit from the Dock, a script or a restart" begin
    answer = tempname()
    # Prints the error in the app's answer: 0 when it takes the request, and -128 when it refuses
    script = """
      ObjC.import("Foundation"); delay(2);
      const code = s => [...s].reduce((n, c) => n * 256 + c.charCodeAt(0), 0);
      const app = \$.NSAppleEventDescriptor.descriptorWithProcessIdentifier($(getpid()));
      const ask = \$.NSAppleEventDescriptor.appleEventWithEventClassEventIDTargetDescriptorReturnIDTransactionID(code("aevt"), code("quit"), app, -1, 0);
      const answer = ask.sendEventWithOptionsTimeoutError(3, 5, null);
      answer.isNil() ? "no answer" : String(answer.paramDescriptorForKeyword(code("errn")).int32Value || 0)
      """
    seconds = open_for(title="quit request test") do _
      run(pipeline(ignorestatus(`osascript -l JavaScript -e $script`), stdout=answer, stderr=answer), wait=false)
    end
    @test 1.5 < seconds < 5
    sleep(0.5)
    said = strip(read(answer, String))
    @test said == "0"
  end
end
