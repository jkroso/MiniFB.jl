# Tests for Windows HiDPI coordinate scaling, initial window-frame placement,
# and zero-size (minimized) CPU draw safety. Run with `julia --project=. windows_test.jl`.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window Screen Drawn px
@use "./skia" => SK
@use GeometryBasics: Vec2
@use GLFW

@testset "Windows HiDPI cursor scaling" begin
  hidpi = Screen(GLFW.Monitor(C_NULL), Vec2{px}(1920px, 1080px), Vec2{px}(0px, 0px), Vec2{Float32}(2f0, 2f0), "virtual")
  w = Window(size=(800px, 600px), screen=hidpi)

  @test MiniFB.win_scale(w; windows=true) == Vec2{Float32}(2f0, 2f0)
  @test MiniFB.win_scale(w; windows=false) == Vec2{Float32}(1f0, 1f0)

  @test MiniFB.logical_pos(300.0, 450.0, MiniFB.win_scale(w; windows=true)) == Vec2{px}(150px, 225px)
  @test MiniFB.logical_pos(300.0, 450.0, Vec2{Float32}(1.5f0, 1.5f0)) == Vec2{px}(200px, 300px)
  @test MiniFB.logical_pos(300.0, 450.0, MiniFB.win_scale(w; windows=false)) == Vec2{px}(300px, 450px)
end

@testset "Windows initial window placement keeps title bar on screen" begin
  frame = (left=8, top=39, right=8, bottom=8)
  work = (x=0, y=0, width=3840, height=2080)
  scale = (2f0, 2f0)

  # Default (0, 0) places client area below/right of the window frame so the Windows title bar is visible
  @test MiniFB.initial_pos(Vec2{px}(0px, 0px), frame, work, scale; windows=true) == (8, 39)
  # Secondary monitor offset workarea is respected
  work2 = (x=1920, y=40, width=1920, height=1040)
  @test MiniFB.initial_pos(Vec2{px}(0px, 0px), frame, work2, (1f0, 1f0); windows=true) == (1928, 79)
  # Explicit position near the top clamps y so the title bar stays on screen, preserving x
  @test MiniFB.initial_pos(Vec2{px}(100px, 5px), frame, work, scale; windows=true) == (200, 39)
  # Explicit position well inside the screen is preserved
  @test MiniFB.initial_pos(Vec2{px}(100px, 80px), frame, work, scale; windows=true) == (200, 160)
  # macOS leaves coordinates unshifted
  @test MiniFB.initial_pos(Vec2{px}(0px, 0px), frame, work, (1f0, 1f0); windows=false) == (0, 0)
end

@testset "Zero-size window returns Drawn without crashing CPU path" begin
  w = Window(size=(0px, 0px))
  @test SK.draw_with_cpu((canvas, size) -> nothing, w) isa Drawn
end
