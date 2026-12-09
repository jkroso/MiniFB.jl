# Tests that every GLFW key either maps to its Keys bit (including KEY_END => Keys._end)
# or is safely ignored by the key callback instead of throwing a KeyError.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window Keys KeyPress KeyRelease
@use GLFW

mutable struct ProbeWindow <: MiniFB.AbstractWindow
  keys::Keys
  events::Vector{Any}
  ProbeWindow() = new(Keys(0), Any[])
end

MiniFB.onkey(w::ProbeWindow, e) = push!(w.events, e)

@testset "GLFW key mapping and unmapped keys" begin
  @test convert(Keys, GLFW.KEY_END) == Keys._end

  w = ProbeWindow()
  # Pressing and releasing End emits KeyPress/KeyRelease for Keys._end
  MiniFB.handle_key!(w, GLFW.KEY_END, Int32(0), GLFW.PRESS, Int32(0))
  @test Keys._end in w.keys
  @test length(w.events) == 1 && w.events[1] isa KeyPress{Keys._end}

  MiniFB.handle_key!(w, GLFW.KEY_END, Int32(0), GLFW.RELEASE, Int32(0))
  @test !(Keys._end in w.keys)
  @test length(w.events) == 2 && w.events[2] isa KeyRelease{Keys._end}

  # Unmapped GLFW keys (e.g. KEY_MENU, KEY_UNKNOWN) must not throw, and still sync modifiers
  empty!(w.events)
  for k in instances(GLFW.Key)
    MiniFB.handle_key!(w, k, Int32(0), GLFW.PRESS, Int32(0))
    MiniFB.handle_key!(w, k, Int32(0), GLFW.RELEASE, Int32(0))
  end

  empty!(w.events)
  MiniFB.handle_key!(w, GLFW.KEY_MENU, Int32(0), GLFW.PRESS, Int32(GLFW.MOD_SHIFT))
  @test Keys.shft in w.keys
  @test isempty(w.events)
end
