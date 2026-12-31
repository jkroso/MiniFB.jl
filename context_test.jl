# Tests the OpenGL contexts that draw off the screen, on every system. It opens
# one small window for a moment: `KIP_FROZEN=1 julia -O0 --project=. ../MiniFB.jl/context_test.jl`.
@use Test: @test, @testset
@use "./main" => MiniFB
@use "./main" Window
@use "./context" => GLContext
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8
@use ModernGL...

"A framebuffer whose picture is a renderbuffer of 8 × 8 pixels, cleared to a colour"
picture(colour) = begin
  fbo, buffer = Ref{UInt32}(0), Ref{UInt32}(0)
  glGenFramebuffers(1, fbo)
  glGenRenderbuffers(1, buffer)
  glBindRenderbuffer(GL_RENDERBUFFER, buffer[])
  glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, 8, 8)
  glBindFramebuffer(GL_FRAMEBUFFER, fbo[])
  glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, buffer[])
  glClearColor(colour...)
  glClear(GL_COLOR_BUFFER_BIT)
  glFinish()
  fbo[], buffer[]
end
pixel() = (p = zeros(UInt8, 4); glReadPixels(3, 3, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, p); Tuple(p))

"The number of a program that draws one colour over everything, from shaders for OpenGL 4.1"
program() = begin
  shader(kind, code) = begin
    n = glCreateShader(kind)
    text = GLContext.glsl(code)
    glShaderSource(n, 1, Ref(pointer(text)), C_NULL)
    glCompileShader(n)
    ok = Ref{GLint}(0)
    glGetShaderiv(n, GL_COMPILE_STATUS, ok)
    @test ok[] == 1
    n
  end
  p = glCreateProgram()
  glAttachShader(p, shader(GL_VERTEX_SHADER, "#version 410 core\nvoid main() { vec2 at = vec2(gl_VertexID % 2, gl_VertexID / 2) * 4.0 - 1.0; gl_Position = vec4(at, 0, 1); }"))
  glAttachShader(p, shader(GL_FRAGMENT_SHADER, "#version 410 core\nlayout(location = 0) out vec4 colour;\nvoid main() { colour = vec4(0, 1, 0, 1); }"))
  glLinkProgram(p)
  p
end

@testset "a context off the screen draws, and gives back the one before" begin
  was = GLContext.current()
  c = GLContext.make()
  @test c != C_NULL
  @test GLContext.current() == was
  @test GLContext.use(c)
  @test GLContext.current() == c
  println("OpenGL off the screen: ", unsafe_string(glGetString(GL_VERSION)))
  picture((1, 0, 0, 1))
  @test pixel() == (0xff, 0x00, 0x00, 0xff)
  p, vao = program(), Ref{UInt32}(0)
  glGenVertexArrays(1, vao)
  glBindVertexArray(vao[])
  glViewport(0, 0, 8, 8)
  glUseProgram(p)
  glDrawArrays(GL_TRIANGLES, 0, 3)
  @test glGetError() == 0
  @test pixel() == (0x00, 0xff, 0x00, 0xff)
  @test GLContext.proc(:glClear) != C_NULL && GLContext.proc(:glBlitFramebuffer) != C_NULL
  GLContext.use(was)
  GLContext.release!(c)
end

@testset "it shares a window's pictures, and can outlive the window" begin
  w = Window(title="Contexts", size=Vec2{px}(200px, 150px), position=Vec2{px}(60px, 60px))
  MiniFB.frame(w::Window) = fill(RGBA{N0f8}(1, 1, 1, 1), 150, 200)
  b = MiniFB.backend()
  b.show!(w)
  b.redraw(w)
  MiniFB.make_context_current(w)
  mine = GLContext.current()
  if mine == C_NULL
    @test Sys.isapple()     # a Mac window draws with Metal, and has no context of OpenGL
  else
    c = GLContext.make(mine)
    @test c != C_NULL
    GLContext.use(c)
    _, buffer = picture((0, 0, 1, 1))
    GLContext.use(mine)
    # A framebuffer of the window's context with the other context's picture
    fbo = Ref{UInt32}(0)
    glGenFramebuffers(1, fbo)
    glBindFramebuffer(GL_FRAMEBUFFER, fbo[])
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, buffer)
    @test glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE
    @test pixel() == (0x00, 0x00, 0xff, 0xff)
    glBindFramebuffer(GL_FRAMEBUFFER, 0)
    @test !GLContext.shared(mine)
    GLContext.keep!(mine)
    @test GLContext.shared(mine)
    b.shut!(w)
    @test !GLContext.shared(mine)
    @test GLContext.use(mine)     # the window is gone, and its context can still be tidied
    glDeleteFramebuffers(1, fbo)
    @test glGetError() == 0
    GLContext.use(C_NULL)
    GLContext.release!(mine)
    @test !GLContext.use(mine)
    GLContext.release!(c)
  end
  isopen(w) && b.shut!(w)
end
