# Tests a window whose `frame` makes its own OpenGL calls: `Window(opengl=true)`.
#
# It opens two small windows for about a second. Run it in Ladder's folder, once
# for each kind of window: `KIP_FROZEN=1 julia -O0 --project=. ../MiniFB.jl/gl_test.jl`,
# and the same with `MINIFB_BACKEND=glfw` in front.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window Drawn stale! is_metal_window framebuffer_size
@use "./skia" => SK
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8
@use ModernGL...

const w = Window(title="OpenGL test", size=Vec2{px}(200px, 100px), position=Vec2{px}(60px, 60px), opengl=true)
const other = Window(title="Metal test", size=Vec2{px}(200px, 100px), position=Vec2{px}(300px, 60px))
const SEEN = Dict{Symbol,Any}()
const FRAMES = Ref(0)
const deadline = time() + 15

"The colour that OpenGL has at `(x, y)` in the window, in its own px from the top left, in `buffer`"
colour(x, y, buffer=GL_BACK) = begin
  glReadBuffer(buffer)
  scale = framebuffer_size(w)[1] / 200
  out = zeros(UInt8, 4)
  glReadPixels(round(Int, x * scale), framebuffer_size(w)[2] - 1 - round(Int, y * scale), 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, out)
  Tuple(Int.(out[1:3]))
end

"A picture with a different colour in each quarter, one row for each px down"
quarters() = [RGBA{N0f8}(x > 100, y > 50, 0.4, 1) for y in 1:100, x in 1:200]

MiniFB.onopen(win::Window) = begin
  win === w || return
  SEEN[:onopen] = unsafe_string(glGetString(GL_VERSION))
  SEEN[:metal] = is_metal_window(w)
  open(other)
end

MiniFB.frame(win::Window) = begin
  win === w || return fill(RGBA{N0f8}(0.2, 0.5, 0.8, 1), 100, 200)
  n = FRAMES[] += 1
  stale!(w)
  time() > deadline && return (foreach(close, MiniFB.windows); Drawn())
  if n == 1
    glClearColor(1, 0.4, 0, 1)
    glClear(GL_COLOR_BUFFER_BIT)
    SEEN[:own] = colour(50, 50)
    SEEN[:error] = glGetError()
    Drawn()
  elseif n == 2
    quarters()
  elseif n == 3
    SEEN[:matrix] = [colour(x, y, GL_FRONT) for (x, y) in ((50, 25), (150, 25), (50, 75), (150, 75))]
    out = SK.drawing((canvas, size) -> SK.Skia.sk_canvas_clear(canvas, 0xff6e28be), w)
    SEEN[:skia] = (out isa Drawn, SK.gpus[objectid(w)].backend, colour(50, 50))
    out
  elseif n == 4
    w.size = Vec2{px}(240px, 120px)
    Drawn()
  elseif framebuffer_size(w)[1] / w.screen.content_scale[1] >= 240 || n > 60
    glClearColor(0, 1, 0, 1)
    glClear(GL_COLOR_BUFFER_BIT)
    view = zeros(GLint, 4)
    glGetIntegerv(GL_VIEWPORT, view)
    SEEN[:resized] = (Tuple(Int.(view[3:4])) == framebuffer_size(w), colour(190, 95))
    foreach(close, MiniFB.windows)
    Drawn()
  else
    Drawn()
  end
end

@testset "a window that OpenGL draws ($(MiniFB.backend_name()))" begin
  open(w)
  @test !SEEN[:metal]
  @test VersionNumber(first(split(SEEN[:onopen]))) >= v"3.3"
  @testset "frame makes its own OpenGL calls" begin
    @test SEEN[:own] == (255, 102, 0)
    @test SEEN[:error] == GL_NO_ERROR
  end
  @testset "frame returns a matrix" begin
    @test SEEN[:matrix] == [(0, 0, 102), (255, 0, 102), (0, 255, 102), (255, 255, 102)]
  end
  @testset "frame draws with Skia" begin
    @test SEEN[:skia] == (true, :gl, (110, 40, 190))
  end
  @testset "the window gets a new size" begin
    @test SEEN[:resized] == (true, (0, 255, 0))
  end
  @testset "it frees what it used when it closes" begin
    @test MiniFB.backend_name() != :macos || isempty(MiniFB.MacOS.painters)
    @test !haskey(SK.gpus, objectid(w))
  end
end
