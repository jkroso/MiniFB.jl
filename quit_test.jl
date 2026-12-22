# Tests that a quit closes the window at once. The loop used to hear of it
# only at the next input, and the app's answer said that it wouldn't quit,
# which stops a Mac from restarting.
#
# It opens two real windows, one after the other, for about two seconds
# each. Run it with `julia --project=. quit_test.jl`.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

const LATE = 8.0

"Have macOS close the window after `LATE` seconds, so a quit that isn't heard fails the test and doesn't hang it"
wake_late() =
  ccall(:dispatch_after_f, Cvoid, (UInt64, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}),
        ccall(:dispatch_time, UInt64, (UInt64, Int64), 0, round(Int64, LATE * 1e9)),
        cglobal(:_dispatch_main_q), C_NULL, @cfunction(_ -> (foreach(close, MiniFB.windows); MiniFB.wake!()), Cvoid, (Ptr{Cvoid},)))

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

Sys.isapple() && @testset "quitting" begin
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
