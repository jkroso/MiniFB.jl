# Tests that a window hears that the mouse has left it. macOS tells the window's
# view, so the test tells the view the same, and the real mouse stays put.
#
# It opens a small window for a moment. Run it with `julia --project=. leave_test.jl`.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window Keys KeyRelease mouse_left! over_window
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8
@use GLFW

const LEFT = Ref(0)
MiniFB.onmouseleave(::Window) = (LEFT[] += 1; nothing)

sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
"Tell the view of `w` what macOS tells it when the mouse goes out of it"
exit!(w) = begin
  win = ccall((:glfwGetCocoaWindow, GLFW.libglfw), Ptr{Cvoid}, (GLFW.Window,), w.glfw[1])
  view = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), win, sel("contentView"))
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), view, sel("mouseExited:"), C_NULL)
end

const SEEN = Int[]
MiniFB.frame(w::Window) = begin
  if isempty(SEEN)
    LEFT[] = 0
    exit!(w); push!(SEEN, LEFT[])
    w.keys |= Keys.mouse_left           # a drag that leaves the window
    exit!(w); push!(SEEN, LEFT[])
    w.keys ⊻= Keys.mouse_left
  end
  close(w)
  fill!(w.buffer, RGBA{N0f8}(0.8, 0.5, 0.2, 1))
end

@testset "a window hears that the mouse has left" begin
  w = Window(title="leave test", size=Vec2{px}(200px, 100px), position=Vec2{px}(60px, 60px))
  @test over_window(w, Vec2{px}(0px, 99px)) && !over_window(w, Vec2{px}(200px, 50px)) && !over_window(w, Vec2{px}(-1px, 50px))
  if Sys.isapple()
    open(w)
    @test SEEN == [1, 1]                # once when it left, and not while the button was held
  end
end
