# OpenGL contexts, for a program that draws with OpenGL itself: into a window that
# MiniFB opened, or off the screen.
#
#     c = Context.make()            # one that draws off the screen, or C_NULL when the system can't
#     was = Context.current()
#     Context.use(c)                # false when it can't
#     ...                           # draw into a framebuffer of your own
#     Context.use(was)
#     Context.release!(c)
#
# `make(share)` makes one that has the same buffers and textures as `share`, as
# a window's own context. A Mac's own calls do all of this. On Windows and Linux
# the window's part of MiniFB does it: see `Calls`.
const GL = "/System/Library/Frameworks/OpenGL.framework/OpenGL"

"What win32.jl or x11.jl does for this file: each makes, destroys or uses a context, or finds a function of OpenGL"
struct Calls; make::Any; destroy::Any; current::Any; use::Any; proc::Any end
const calls = Ref{Union{Nothing,Calls}}(nothing)

"How many use each context, on Windows and Linux. The window or the program that made it is the first."
const users = Dict{Ptr{Cvoid},Int}()

"The OpenGL context that's current on this thread, or C_NULL"
current()::Ptr{Cvoid} = Sys.isapple() ? ccall((:CGLGetCurrentContext, GL), Ptr{Cvoid}, ()) :
                        calls[] === nothing ? C_NULL : (calls[]::Calls).current()

"Make `c` the current context, or none for C_NULL. False when it can't be, as when it's destroyed."
use(c::Ptr{Cvoid})::Bool = Sys.isapple() ? ccall((:CGLSetCurrentContext, GL), Int32, (Ptr{Cvoid},), c) == 0 :
                           calls[] === nothing ? false : c != C_NULL && !haskey(users, c) ? false : (calls[]::Calls).use(c)

"""
Make a context that draws off the screen, or C_NULL when the system can't. With
`share` it has the same buffers, textures and renderbuffers as that context, and
its kind of pixels. `release!` it when you're done.
"""
make(share::Ptr{Cvoid}=C_NULL)::Ptr{Cvoid} = begin
  if !Sys.isapple()
    calls[] === nothing && return C_NULL
    c = (calls[]::Calls).make(share)::Ptr{Cvoid}
    c == C_NULL || (users[c] = 1)
    return c
  end
  made = Ref{Ptr{Cvoid}}(C_NULL)
  if share == C_NULL
    attrs = Int32[99, 0x4100, 73, 96, 0]   # OpenGL 4.1, on the graphics card, which can be one that shows no screen
    pix, n = Ref{Ptr{Cvoid}}(C_NULL), Ref{Int32}(0)
    ccall((:CGLChoosePixelFormat, GL), Int32, (Ptr{Int32}, Ref{Ptr{Cvoid}}, Ref{Int32}), attrs, pix, n) == 0 && pix[] != C_NULL || return C_NULL
    failed = ccall((:CGLCreateContext, GL), Int32, (Ptr{Cvoid}, Ptr{Cvoid}, Ref{Ptr{Cvoid}}), pix[], C_NULL, made)
    ccall((:CGLReleasePixelFormat, GL), Cvoid, (Ptr{Cvoid},), pix[])
  else
    # The other context keeps its kind of pixels, so it isn't released here
    pix = ccall((:CGLGetPixelFormat, GL), Ptr{Cvoid}, (Ptr{Cvoid},), share)
    pix == C_NULL && return C_NULL
    failed = ccall((:CGLCreateContext, GL), Int32, (Ptr{Cvoid}, Ptr{Cvoid}, Ref{Ptr{Cvoid}}), pix, share, made)
  end
  failed == 0 ? made[] : C_NULL
end

"Keep `c` from being destroyed until you `release!` it, as for a framebuffer that you made in a window's context"
keep!(c::Ptr{Cvoid}) = begin
  Sys.isapple() ? ccall((:CGLRetainContext, GL), Ptr{Cvoid}, (Ptr{Cvoid},), c) : haskey(users, c) && (users[c] += 1)
  c
end

"Let go of `c`. It's destroyed when nothing else uses it, so it mustn't be the current context then."
release!(c::Ptr{Cvoid}) = begin
  c == C_NULL && return nothing
  if Sys.isapple()
    ccall((:CGLReleaseContext, GL), Cvoid, (Ptr{Cvoid},), c)
  elseif haskey(users, c) && (users[c] -= 1) == 0
    delete!(users, c)
    (calls[]::Calls).destroy(c)
  end
  nothing
end

"True when something other than you uses `c`, such as its window"
shared(c::Ptr{Cvoid}) = Sys.isapple() ? ccall((:CGLGetContextRetainCount, GL), UInt32, (Ptr{Cvoid},), c) > 1 : get(users, c, 0) > 1

const found = Dict{Symbol,Ptr{Cvoid}}()
"Where the OpenGL function `name` is. On Windows a context must be current the first time."
proc(name::Symbol)::Ptr{Cvoid} = get!(found, name) do
  Sys.isapple() ? Libc.Libdl.dlsym(Libc.Libdl.dlopen(GL), name) : calls[] === nothing ? C_NULL : (calls[]::Calls).proc(String(name))
end

const version = Dict{Ptr{Cvoid},Tuple{Int,Int}}()
"""
The text of a shader that the current context can read. Shaders here are written
for OpenGL 4.1, which every Mac has. A computer with 3.3 only, as some virtual
machines have, reads the same shader once its first line says 330.
"""
glsl(code::AbstractString) = begin
  Sys.isapple() && return code
  has = get!(version, current()) do
    n = Ref{Cint}(0)
    f = proc(:glGetIntegerv)
    f == C_NULL && return (4, 1)
    get_(what) = (ccall(f, Cvoid, (UInt32, Ref{Cint}), what, n); Int(n[]))
    (get_(0x821b), get_(0x821c))   # GL_MAJOR_VERSION and GL_MINOR_VERSION
  end
  has >= (4, 1) ? code : replace(code, r"#version\s+4\d0" => "#version 330", count=1)
end

"Forget what an earlier start left, as when an app that was built starts"
forget!() = (calls[] = nothing; empty!(users); empty!(found); empty!(version); nothing)
__init__() = forget!()
