# Tests that a new window hears, once, that it has the keyboard. On Windows it has
# it before GLFW can say so. This test works on every kind of computer.
#
# It opens two small windows for about two seconds. Don't click another app
# meanwhile. Run it with `julia --project=. first_focus_test.jl`.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2

"What each window heard, in order"
const HEARD = Dict("first" => Any[], "second" => Any[])
const STARTED = time()

new_window(title, x) = Window(title=title, size=Vec2{px}(200px, 100px), position=Vec2{px}(px(x), 60px), wake=0.1)
MiniFB.onopen(w::Window) = push!(HEARD[w.title], :opened)
MiniFB.onfocus(w::Window, focused::Bool) = push!(HEARD[w.title], focused)
MiniFB.frame(w::Window) = begin
  # The second window opens once the app is in front, so it gets the keyboard at once
  w.title == "first" && length(MiniFB.windows) == 1 && isempty(HEARD["second"]) && time() - STARTED > 1 && open(new_window("second", 300))
  # Each window's list is checked before it closes, since closing takes the keyboard away
  if time() - STARTED > 2 && !haskey(HEARD, "at the end")
    HEARD["at the end"] = [copy(HEARD["first"]), copy(HEARD["second"])]
    foreach(close, MiniFB.windows)
  end
  nothing
end

@testset "a new window hears once that it has the keyboard ($(MiniFB.backend_name()))" begin
  open(new_window("first", 60))
  first, second = HEARD["at the end"]
  @test first == [:opened, true, false]
  @test second == [:opened, true]
end
