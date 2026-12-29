# Isolated GLFW + OpenGL (and optional macOS GLFW+Metal) backend for MiniFB.jl.
# Used on Windows/Linux and when `MINIFB_BACKEND=glfw` is selected on macOS.
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use ModernGL...
@use Colors: RGBA, N0f8
@use GLFW...
@use "./types"...
@use "./metal_bridge" => MetalBridge

want_metal() = Sys.isapple() && use_metal[] && MetalBridge.available()

const vertexShaderSource = """
#version 330 core
layout (location = 0) in vec2 aPos;
layout (location = 1) in vec2 aTexCoord;
out vec2 TexCoord;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
    TexCoord = vec2(aTexCoord.x, 1.0 - aTexCoord.y);
}
"""

const fragmentShaderSource = """
#version 330 core
in vec2 TexCoord;
out vec4 FragColor;
uniform sampler2D texture1;
uniform bool by_column;
void main() {
    FragColor = texture(texture1, by_column ? vec2(TexCoord.y, TexCoord.x) : TexCoord);
}
"""

const vertices = Float32[
  -1.0, -1.0,  0.0, 0.0,
   1.0, -1.0,  1.0, 0.0,
   1.0,  1.0,  1.0, 1.0,
  -1.0,  1.0,  0.0, 1.0,
]

const indices = UInt32[0, 1, 2, 2, 3, 0]

const keymap = Dict(
  GLFW.KEY_ENTER => Keys.enter,
  GLFW.KEY_END => Keys._end,
  GLFW.KEY_PAGE_UP => Keys.pageup,
  GLFW.KEY_PAGE_DOWN => Keys.pagedown,
  GLFW.KEY_CAPS_LOCK => Keys.capslock,
  GLFW.KEY_KP_0 => Keys.num0,
  GLFW.KEY_KP_1 => Keys.num1,
  GLFW.KEY_KP_2 => Keys.num2,
  GLFW.KEY_KP_3 => Keys.num3,
  GLFW.KEY_KP_4 => Keys.num4,
  GLFW.KEY_KP_5 => Keys.num5,
  GLFW.KEY_KP_6 => Keys.num6,
  GLFW.KEY_KP_7 => Keys.num7,
  GLFW.KEY_KP_8 => Keys.num8,
  GLFW.KEY_KP_9 => Keys.num9,
  GLFW.KEY_KP_ADD => Keys.plus,
  GLFW.KEY_KP_MULTIPLY => Keys.times,
  GLFW.KEY_KP_DIVIDE => Keys.slash,
  GLFW.KEY_KP_SUBTRACT => Keys.minus,
  GLFW.KEY_KP_ENTER => Keys.enter,
  GLFW.KEY_KP_EQUAL => Keys.equal,
  GLFW.KEY_KP_DECIMAL => Keys.period,
  GLFW.KEY_LEFT_SHIFT => Keys.shft,
  GLFW.KEY_RIGHT_SHIFT => Keys.shft,
  GLFW.KEY_RIGHT_ALT => Keys.opt,
  GLFW.KEY_LEFT_ALT => Keys.opt,
  GLFW.KEY_LEFT_CONTROL => Keys.ctrl,
  GLFW.KEY_RIGHT_CONTROL => Keys.ctrl,
  GLFW.KEY_RIGHT_SUPER => Keys.cmd,
  GLFW.KEY_LEFT_SUPER => Keys.cmd,
  GLFW.KEY_GRAVE_ACCENT => Keys.tilde,
)

for k in instances(GLFW.Key)
  haskey(keymap, k) && continue
  s = Symbol(lowercase(string(k)[5:end]))
  hasproperty(Keys, s) && (keymap[k] = getproperty(Keys, s))
end

Base.convert(::Type{Keys}, k::GLFW.Key) = keymap[k]
Base.convert(::Type{Keys}, b::GLFW.MouseButton) =
  b == GLFW.MOUSE_BUTTON_1 ? Keys.mouse_left :
  b == GLFW.MOUSE_BUTTON_2 ? Keys.mouse_right :
  b == GLFW.MOUSE_BUTTON_4 ? Keys.mouse_back :
  b == GLFW.MOUSE_BUTTON_5 ? Keys.mouse_forward : Keys.mouse_middle

const modifiers = (
  (GLFW.MOD_SHIFT, Keys.shft),
  (GLFW.MOD_CONTROL, Keys.ctrl),
  (GLFW.MOD_ALT, Keys.opt),
  (GLFW.MOD_SUPER, Keys.cmd),
)

modifiers!(w::AbstractWindow, mods) =
  for (bit, key) in modifiers
    mods & bit != 0 ? (w.keys |= key) : release!(w, key)
  end

"Handle a GLFW key callback for `w`, ignoring keys that `Keys` doesn't represent."
handle_key!(w::AbstractWindow, keyenum::GLFW.Key, keycode::Int32, action::GLFW.Action, mods::Int32) = begin
  stale!(w)
  modifiers!(w, mods)
  key = get(keymap, keyenum, nothing)
  key === nothing && return nothing
  if action == GLFW.RELEASE
    release!(w, key)
    invokelatest(onkey, w, KeyRelease{key}(keycode, w))
  else
    is_repeat = action == GLFW.REPEAT
    is_repeat || (w.keys |= key)
    invokelatest(onkey, w, KeyPress{key}(keycode, is_repeat, w))
  end
end

# --- Cursor mapping ----------------------------------------------------------

function glfw_cursor_shape(shape::Symbol)
  s = normalize_cursor_shape(shape)
  s === :ibeam && return GLFW.IBEAM_CURSOR
  s === :crosshair && return GLFW.CROSSHAIR_CURSOR
  s === :hand && return GLFW.HAND_CURSOR
  s === :ew_resize && return GLFW.HRESIZE_CURSOR
  s === :ns_resize && return GLFW.VRESIZE_CURSOR
  s === :nwse_resize && return isdefined(GLFW, :RESIZE_NWSE_CURSOR) ? GLFW.RESIZE_NWSE_CURSOR : GLFW.ARROW_CURSOR
  s === :nesw_resize && return isdefined(GLFW, :RESIZE_NESW_CURSOR) ? GLFW.RESIZE_NESW_CURSOR : GLFW.ARROW_CURSOR
  s === :resize_all && return isdefined(GLFW, :RESIZE_ALL_CURSOR) ? GLFW.RESIZE_ALL_CURSOR : GLFW.HAND_CURSOR
  s === :not_allowed && return isdefined(GLFW, :NOT_ALLOWED_CURSOR) ? GLFW.NOT_ALLOWED_CURSOR : GLFW.ARROW_CURSOR
  GLFW.ARROW_CURSOR
end

function glfw_shape_to_symbol(e::GLFW.StandardCursorShape)
  e == GLFW.IBEAM_CURSOR && return :ibeam
  e == GLFW.CROSSHAIR_CURSOR && return :crosshair
  e == GLFW.HAND_CURSOR && return :hand
  e == GLFW.HRESIZE_CURSOR && return :ew_resize
  e == GLFW.VRESIZE_CURSOR && return :ns_resize
  isdefined(GLFW, :RESIZE_NWSE_CURSOR) && e == GLFW.RESIZE_NWSE_CURSOR && return :nwse_resize
  isdefined(GLFW, :RESIZE_NESW_CURSOR) && e == GLFW.RESIZE_NESW_CURSOR && return :nesw_resize
  isdefined(GLFW, :RESIZE_ALL_CURSOR) && e == GLFW.RESIZE_ALL_CURSOR && return :resize_all
  isdefined(GLFW, :NOT_ALLOWED_CURSOR) && e == GLFW.NOT_ALLOWED_CURSOR && return :not_allowed
  :arrow
end

# Convenience constructor preserving `Cursor(GLFW.HAND_CURSOR)` compatibility.
Cursor(e::GLFW.StandardCursorShape) = Cursor(glfw_shape_to_symbol(e))

create_standard_cursor(shape::Symbol) = GLFW.is_initialized() ? GLFW.CreateStandardCursor(glfw_cursor_shape(shape)) : nothing
create_custom_cursor(image::AbstractMatrix, hotspot::Vec2{px}) =
  GLFW.is_initialized() ? GLFW.CreateCursor(unpack(image), (int(hotspot[1]), int(hotspot[2]))) : nothing

destroy_unused_cursors!() = begin
  gone = take_unused_cursors!()
  isempty(gone) && return nothing
  GLFW.is_initialized() || return nothing
  for h in gone
    h isa GLFW.Cursor && GLFW.DestroyCursor(h)
  end
  nothing
end

# --- Screens -----------------------------------------------------------------

Screen(monitor::GLFW.Monitor) = begin
  mode = GLFW.GetVideoMode(monitor)
  width, height = mode.width, mode.height
  xpos, ypos = GLFW.GetMonitorPos(monitor)
  xscale, yscale = GLFW.GetMonitorContentScale(monitor)
  sx, sy = Sys.iswindows() ? (xscale, yscale) : (1f0, 1f0)
  name = GLFW.GetMonitorName(monitor)
  Screen(monitor, Vec2{px}(px(width / sx), px(height / sy)), Vec2{px}(px(xpos / sx), px(ypos / sy)),
         Vec2{Float32}(xscale, yscale), name)
end

screens() = GLFW.is_initialized() ? [Screen(m) for m in GLFW.GetMonitors()] : Screen[]

primary_screen() = begin
  GLFW.is_initialized() || return virtual_screen()
  m = GLFW.GetPrimaryMonitor()
  m.handle == C_NULL ? virtual_screen() : Screen(m)
end

"The usable area of `monitor` in GLFW screen coordinates (excluding taskbar/menu bar)."
monitor_workarea(monitor) = begin
  x, y, w, h = Ref{Cint}(0), Ref{Cint}(0), Ref{Cint}(0), Ref{Cint}(0)
  if monitor isa GLFW.Monitor && monitor.handle != C_NULL
    ccall((:glfwGetMonitorWorkarea, GLFW.libglfw), Cvoid,
          (Ptr{Cvoid}, Ref{Cint}, Ref{Cint}, Ref{Cint}, Ref{Cint}), monitor.handle, x, y, w, h)
  end
  (x=Int(x[]), y=Int(y[]), width=Int(w[]), height=Int(h[]))
end

function getscreen(w::AbstractWindow)
  isempty(w.glfw) && return primary_screen()
  win_pos = w.position
  win_size = w.size
  cur = w.screen
  if cur.monitor isa GLFW.Monitor && cur.monitor.handle != C_NULL &&
     win_pos[1] >= cur.position[1] && win_pos[2] >= cur.position[2] &&
     win_pos[1] + win_size[1] <= cur.position[1] + cur.size[1] &&
     win_pos[2] + win_size[2] <= cur.position[2] + cur.size[2]
    return cur
  end
  scrs = screens()
  isempty(scrs) && return cur
  _, i = findmax(scrs) do scr
    left = max(win_pos[1], scr.position[1])
    right = min(win_pos[1] + win_size[1], scr.position[1] + scr.size[1])
    top = max(win_pos[2], scr.position[2])
    bottom = min(win_pos[2] + win_size[2], scr.position[2] + scr.size[2])
    max(0px, right - left) * max(0px, bottom - top)
  end
  scrs[i]
end

# --- Initialization (NOT called eagerly in __init__!) ------------------------

function init!()
  GLFW.Init()
  GLFW.WindowHint(GLFW.CONTEXT_VERSION_MAJOR, 3)
  GLFW.WindowHint(GLFW.CONTEXT_VERSION_MINOR, 3)
  GLFW.WindowHint(GLFW.OPENGL_PROFILE, GLFW.OPENGL_CORE_PROFILE)
  GLFW.WindowHint(GLFW.TRANSPARENT_FRAMEBUFFER, false)
  GLFW.WindowHint(GLFW.STENCIL_BITS, 8)
  GLFW.WindowHint(GLFW.SAMPLES, 0)
  GLFW.WindowHint(GLFW.VISIBLE, false)
  GLFW.WindowHint(GLFW.FOCUSED, false)
  GLFW.WindowHint(GLFW.FOCUS_ON_SHOW, true)
  cursor_standard_fn[] = create_standard_cursor
  cursor_custom_fn[] = create_custom_cursor
  apply_cursor_fn[] = apply_cursor!
  apply_position_fn[] = apply_position!
  apply_size_fn[] = apply_size!
  apply_title_fn[] = apply_title!
  default_screen_fn[] = primary_screen
  getscreen_fn[] = getscreen
  default_cursor[] = Cursor(:arrow)
  nothing
end

apply_cursor!(w::AbstractWindow, c::Cursor) = begin
  isempty(w.glfw) && return nothing
  c.handle isa GLFW.Cursor && GLFW.SetCursor(w.glfw[1], c.handle)
  nothing
end

apply_position!(w::AbstractWindow, pos::Vec2{px}) = begin
  isempty(w.glfw) && return nothing
  sx, sy = win_scale(w)
  GLFW.SetWindowPos(w.glfw[1], round(Int, flt(pos[1]) * sx), round(Int, flt(pos[2]) * sy))
  nothing
end

apply_size!(w::AbstractWindow, sz::Vec2{px}) = begin
  isempty(w.glfw) && return nothing
  sx, sy = win_scale(w)
  GLFW.SetWindowSize(w.glfw[1], round(Int, flt(sz[1]) * sx), round(Int, flt(sz[2]) * sy))
  nothing
end

apply_title!(w::AbstractWindow, title::String) = begin
  isempty(w.glfw) && return nothing
  GLFW.SetWindowTitle(w.glfw[1], title)
  nothing
end

# --- macOS sRGB & quit helpers for GLFW backend ------------------------------

srgb!(window::GLFW.Window) = begin
  Sys.isapple() || return window
  sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
  nswindow = ccall((:glfwGetCocoaWindow, GLFW.libglfw), Ptr{Cvoid}, (GLFW.Window,), window)
  NSColorSpace = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), "NSColorSpace")
  srgb = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), NSColorSpace, sel("sRGBColorSpace"))
  ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}), nswindow, sel("setColorSpace:"), srgb)
  window
end

quit_asked(::Ptr{Cvoid}, ::Ptr{Cvoid}, ::Ptr{Cvoid}, ::Ptr{Cvoid})::Cvoid = begin
  for w in copy(windows)
    allow_close(w) && close!(w)
  end
  wake!()
  nothing
end

listen_for_quit!() = begin
  Sys.isapple() || return nothing
  sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
  cls(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)
  msg(obj, name) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name))
  class = cls("MiniFBQuitListener")
  is_new = class == C_NULL
  if is_new
    class = ccall(:objc_allocateClassPair, Ptr{Cvoid}, (Ptr{Cvoid}, Cstring, Csize_t), cls("NSObject"), "MiniFBQuitListener", 0)
    ccall(:objc_registerClassPair, Cvoid, (Ptr{Cvoid},), class)
  end
  ccall(:class_replaceMethod, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Cstring), class, sel("quit:reply:"),
        @cfunction(quit_asked, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid})), "v@:@@")
  is_new && ccall(:objc_msgSend, Cvoid, (Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, Ptr{Cvoid}, UInt32, UInt32),
                  msg(cls("NSAppleEventManager"), "sharedAppleEventManager"), sel("setEventHandler:andSelector:forEventClass:andEventID:"),
                  msg(msg(class, "alloc"), "init"), sel("quit:reply:"), 0x61657674, 0x71756974)
  nothing
end

# --- Window lifecycle --------------------------------------------------------

function show!(w::AbstractWindow)
  sx, sy = win_scale(w)
  width, height = round(Int, flt(w.size[1]) * sx), round(Int, flt(w.size[2]) * sy)
  metal = false
  window = nothing
  if want_metal()
    GLFW.WindowHint(GLFW.CLIENT_API, GLFW.NO_API)
    window = try
      srgb!(GLFW.CreateWindow(width, height, w.title))
    finally
      GLFW.WindowHint(GLFW.CLIENT_API, GLFW.OPENGL_API)
    end
    frame_sz = GLFW.GetWindowFrameSize(window)
    work = monitor_workarea(w.screen.monitor)
    px_x, px_y = initial_pos(w.position, frame_sz, work, (sx, sy))
    GLFW.SetWindowPos(window, px_x, px_y)
    GLFW.ShowWindow(window)
    nswindow = ccall((:glfwGetCocoaWindow, GLFW.libglfw), Ptr{Cvoid}, (GLFW.Window,), window)
    fb = GLFW.GetFramebufferSize(window)
    mw = MetalBridge.window_create(nswindow, Int(fb.width), Int(fb.height))
    if mw != C_NULL
      w.glfw = Any[window]
      metal_windows[objectid(w)] = mw
      metal = true
    else
      GLFW.DestroyWindow(window)
      window = nothing
    end
  end

  if !metal
    window = srgb!(GLFW.CreateWindow(width, height, w.title))
    GLFW.MakeContextCurrent(window)
    GLFW.SwapInterval(1)
    frame_sz = GLFW.GetWindowFrameSize(window)
    work = monitor_workarea(w.screen.monitor)
    px_x, px_y = initial_pos(w.position, frame_sz, work, (sx, sy))
    GLFW.SetWindowPos(window, px_x, px_y)
    glViewport(0, 0, GLFW.GetFramebufferSize(window)...)
    GLFW.ShowWindow(window)

    vertexShader = glCreateShader(GL_VERTEX_SHADER)
    glShaderSource(vertexShader, 1, [vertexShaderSource], C_NULL)
    glCompileShader(vertexShader)

    fragmentShader = glCreateShader(GL_FRAGMENT_SHADER)
    glShaderSource(fragmentShader, 1, [fragmentShaderSource], C_NULL)
    glCompileShader(fragmentShader)

    shaderProgram = glCreateProgram()
    glAttachShader(shaderProgram, vertexShader)
    glAttachShader(shaderProgram, fragmentShader)
    glLinkProgram(shaderProgram)
    glDeleteShader(vertexShader)
    glDeleteShader(fragmentShader)

    VAO = Ref{GLuint}(0)
    glGenVertexArrays(1, VAO)
    glBindVertexArray(VAO[])

    VBO = Ref{GLuint}(0)
    glGenBuffers(1, VBO)
    glBindBuffer(GL_ARRAY_BUFFER, VBO[])
    glBufferData(GL_ARRAY_BUFFER, sizeof(vertices), vertices, GL_STATIC_DRAW)

    EBO = Ref{GLuint}(0)
    glGenBuffers(1, EBO)
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, EBO[])
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof(indices), indices, GL_STATIC_DRAW)

    glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(Float32), C_NULL)
    glEnableVertexAttribArray(0)
    glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(Float32), Ptr{Cvoid}(2 * sizeof(Float32)))
    glEnableVertexAttribArray(1)
    glBindVertexArray(0)

    texture = Ref{GLuint}(0)
    glGenTextures(1, texture)
    glBindTexture(GL_TEXTURE_2D, texture[])
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST)
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE)
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE)

    w.glfw = Any[window, texture, shaderProgram, VAO, VBO, EBO]
  end

  GLFW.SetFramebufferSizeCallback(window, function(_, width, height)
    stale!(w)
    invokelatest(onbuffer_resize, w, (width, height))
  end)

  GLFW.SetKeyCallback(window, (_, keyenum, keycode, action, mods) -> handle_key!(w, keyenum, keycode, action, mods))
  GLFW.SetCharCallback(window, (_, char) -> (stale!(w); invokelatest(ontype, w, Typed(Char(char), w))))

  GLFW.SetCursorPosCallback(window, function(_, x::Float64, y::Float64)
    stale!(w)
    newpos = logical_pos(x, y, win_scale(w))
    invokelatest(onmouse, w, MouseMove(newpos, w))
    w.mouse = newpos
  end)

  GLFW.SetCursorEnterCallback(window, (_, entered) -> entered || mouse_left!(w))
  GLFW.SetWindowFocusCallback(window, (_, front) -> begin
    stale!(w)
    front || mouse_left!(w)
    fire_focus!(w, Bool(front))
  end)

  GLFW.SetMouseButtonCallback(window, function(_, button, action, mods)
    stale!(w)
    key = convert(Keys, button)
    modifiers!(w, mods)
    if action == GLFW.PRESS
      w.keys |= key
      invokelatest(onkey, w, KeyPress{key}(0, w))
    else
      release!(w, key)
      invokelatest(onkey, w, KeyRelease{key}(0, w))
      over_window(w, w.mouse) || mouse_left!(w)
    end
  end)

  GLFW.SetWindowSizeCallback(window, function(_, width, height)
    stale!(w)
    sx, sy = win_scale(w)
    sync_size!(w, Vec2{px}(px(width / sx), px(height / sy)))
    draw_now_fn[](w)
  end)
  GLFW.SetWindowPosCallback(window, function(_, x, y)
    stale!(w)
    sx, sy = win_scale(w)
    sync_position!(w, Vec2{px}(px(x / sx), px(y / sy)))
  end)
  GLFW.SetWindowContentScaleCallback(window, function(_, xscale, yscale)
    stale!(w)
    s = w.screen
    w.screen = Screen(s.monitor, s.size, s.position, Vec2{Float32}(xscale, yscale), s.name)
    room = GLFW.GetWindowSize(window)
    sx, sy = win_scale(w)
    sync_size!(w, Vec2{px}(px(room.width / sx), px(room.height / sy)))
  end)
  GLFW.SetScrollCallback(window, (_, x, y) -> (stale!(w); invokelatest(onscroll, w, Vec2{px}(x, y))))
  GLFW.SetDropCallback(window, (_, paths) -> (stale!(w); invokelatest(onfiledrop, w, paths)))
  GLFW.SetWindowCloseCallback(window, _ -> begin
    allow_close(w) || GLFW.SetWindowShouldClose(window, false)
    wake!()
  end)
  listen_for_quit!()

  place, room = GLFW.GetWindowPos(window), GLFW.GetWindowSize(window)
  sx, sy = win_scale(w)
  sync_position!(w, Vec2{px}(px(place.x / sx), px(place.y / sy)))
  sync_size!(w, Vec2{px}(px(room.width / sx), px(room.height / sy)))
  metal || glViewport(0, 0, GLFW.GetFramebufferSize(window)...)

  isnothing(w.cursor) || apply_cursor!(w, w.cursor)
  w.screen = getscreen(w)
  push!(windows, w)
  stale!(w)
  invokelatest(onopen, w)
  invokelatest(onbuffer_resize, w, GLFW.GetFramebufferSize(window))
  w
end

upload(image) = begin
  y, x = size(image)
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, y, x, 0, GL_RGBA, GL_UNSIGNED_BYTE, unpack(image))
  true
end

upload(image::SkiaFrame) = begin
  height, width = size(image)
  pixels = parent(parent(parent(image)))::Vector{UInt32}
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0, GL_BGRA, GL_UNSIGNED_BYTE, pixels)
  false
end

"Draw window `w`. False means that its frame is drawn, but macOS couldn't show it."
function redraw(w::AbstractWindow)
  if is_metal_window(w)
    mw = metal_windows[objectid(w)]
    image = invokelatest(frame, w)
    image === nothing && return nothing
    fbw, fbh = framebuffer_size(w)
    (fbw <= 0 || fbh <= 0) && return nothing
    return if image isa Drawn
      MetalBridge.window_present(mw)
    elseif image isa SkiaFrame
      MetalBridge.window_resize(mw, fbw, fbh)
      h, w_img = size(image)
      pixels = parent(parent(parent(image)))::Vector{UInt32}
      MetalBridge.window_present_pixels(mw, pixels, w_img, h; is_bgra=true, by_column=false)
    else
      MetalBridge.window_resize(mw, fbw, fbh)
      h, w_img = size(image)
      pixels = image isa Matrix{RGBA{N0f8}} ? image : unpack.(image)
      MetalBridge.window_present_pixels(mw, pixels, w_img, h; is_bgra=false, by_column=true)
    end
  end
  window, texture, shaderProgram, VAO, VBO, EBO = w.glfw
  GLFW.MakeContextCurrent(window)
  glViewport(0, 0, GLFW.GetFramebufferSize(window)...)
  image = invokelatest(frame, w)
  if image !== nothing && !(image isa Drawn)
    glDisable(GL_SCISSOR_TEST); glDisable(GL_STENCIL_TEST); glDisable(GL_BLEND)
    glBindTexture(GL_TEXTURE_2D, texture[])
    by_column = upload(image)
    glUseProgram(shaderProgram)
    glUniform1i(glGetUniformLocation(shaderProgram, "by_column"), by_column)
    glBindVertexArray(VAO[])
    glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_INT, C_NULL)
  end
  GLFW.SwapBuffers(window)
  nothing
end

function shut!(w::AbstractWindow)
  id = objectid(w)
  if is_metal_window(w)
    window = w.glfw[1]
    invokelatest(drop_gpu!, w)
    mw = pop!(metal_windows, id)
    MetalBridge.window_destroy(mw)
    GLFW.DestroyWindow(window)
  elseif !isempty(w.glfw)
    window, texture, shaderProgram, VAO, VBO, EBO = w.glfw
    GLFW.MakeContextCurrent(window)
    glDeleteTextures(1, [texture[]])
    glDeleteVertexArrays(1, [VAO[]])
    glDeleteBuffers(1, [VBO[]])
    glDeleteBuffers(1, [EBO[]])
    glDeleteProgram(shaderProgram)
    invokelatest(drop_gpu!, w)
    GLFW.DestroyWindow(window)
  end
  empty!(w.glfw)
  filter!(o -> o !== w, windows)
  delete!(stale, id)
  delete!(drawn, id)
  delete!(took, id)
  delete!(behind, id)
  delete!(unshown, id)
  clear_window_callbacks!(w)
  invokelatest(onclose, w)
  nothing
end

function close!(w::AbstractWindow)
  if isopen(w)
    GLFW.SetWindowShouldClose(w.glfw[1], true)
  else
    filter!(o -> o !== w, waiting)
    clear_window_callbacks!(w)
    invokelatest(onclose, w)
  end
  nothing
end

should_close(w::AbstractWindow) = !isempty(w.glfw) && GLFW.WindowShouldClose(w.glfw[1])

# --- Event loop primitives ---------------------------------------------------

wake!() = (woken[] = true; GLFW.is_initialized() && GLFW.PostEmptyEvent(); nothing)

wait_events(seconds=Inf) = begin
  Threads.threadid() == 1 || error("MiniFB waits for input on the main thread only")
  isinf(seconds) ? @ccall(gc_safe=true, GLFW.libglfw.glfwWaitEvents()::Cvoid) :
                   @ccall(gc_safe=true, GLFW.libglfw.glfwWaitEventsTimeout(seconds::Cdouble)::Cvoid)
  nothing
end

poll_events() = (GLFW.PollEvents(); nothing)
wait_animating() = poll_events()
set_animating!(::Bool) = nothing
drain_events!() = nothing
has_pending_events() = false

trigger_live_resize!(w::AbstractWindow, width::Integer, height::Integer) = begin
  isempty(w.glfw) && return nothing
  GLFW.SetWindowSize(w.glfw[1], Int(width), Int(height))
  nothing
end

# --- OS-agnostic API implementations -----------------------------------------

native_handle(w::AbstractWindow) = begin
  isempty(w.glfw) && return C_NULL
  if Sys.isapple()
    ccall((:glfwGetCocoaWindow, GLFW.libglfw), Ptr{Cvoid}, (GLFW.Window,), w.glfw[1])
  elseif Sys.iswindows()
    ccall((:glfwGetWin32Window, GLFW.libglfw), Ptr{Cvoid}, (GLFW.Window,), w.glfw[1])
  else
    C_NULL
  end
end

is_focused(w::AbstractWindow) = !isempty(w.glfw) && GLFW.GetWindowAttrib(w.glfw[1], GLFW.FOCUSED) != 0

front!(w::AbstractWindow) = begin
  isopen(w) || return w
  GLFW.GetWindowAttrib(w.glfw[1], GLFW.ICONIFIED) != 0 && GLFW.RestoreWindow(w.glfw[1])
  ccall((:glfwFocusWindow, GLFW.libglfw), Cvoid, (GLFW.Window,), w.glfw[1])
  stale!(w)
  w
end

terminate!() = begin
  GLFW.is_initialized() || return nothing
  foreach(shut!, copy(windows))
  destroy_unused_cursors!()
  GLFW.Terminate()
  nothing
end

clipboard(w::AbstractWindow) = begin
  GLFW.is_initialized() || return ""
  win = isempty(w.glfw) ? GLFW.Window(C_NULL) : w.glfw[1]
  try
    ptr = ccall((:glfwGetClipboardString, GLFW.libglfw), Cstring, (GLFW.Window,), win)
    ptr == C_NULL ? "" : unsafe_string(ptr)
  catch e
    e isa GLFW.GLFWError && e.code == GLFW.FORMAT_UNAVAILABLE && return ""
    rethrow()
  end
end
clipboard() = begin
  GLFW.is_initialized() || return ""
  try
    ptr = ccall((:glfwGetClipboardString, GLFW.libglfw), Cstring, (GLFW.Window,), GLFW.Window(C_NULL))
    ptr == C_NULL ? "" : unsafe_string(ptr)
  catch e
    e isa GLFW.GLFWError && e.code == GLFW.FORMAT_UNAVAILABLE && return ""
    rethrow()
  end
end

clipboard!(w::AbstractWindow, text::AbstractString) = begin
  GLFW.is_initialized() || return nothing
  win = isempty(w.glfw) ? GLFW.Window(C_NULL) : w.glfw[1]
  ccall((:glfwSetClipboardString, GLFW.libglfw), Cvoid, (GLFW.Window, Cstring), win, String(text))
  nothing
end
clipboard!(text::AbstractString) = begin
  GLFW.is_initialized() || return nothing
  ccall((:glfwSetClipboardString, GLFW.libglfw), Cvoid, (GLFW.Window, Cstring), GLFW.Window(C_NULL), String(text))
  nothing
end

lock_cursor!(w::AbstractWindow, locked::Bool) = begin
  isempty(w.glfw) || GLFW.SetInputMode(w.glfw[1], GLFW.CURSOR, locked ? GLFW.CURSOR_DISABLED : GLFW.CURSOR_NORMAL)
  w
end

set_cursor_pos!(w::AbstractWindow, x, y) = begin
  isempty(w.glfw) && return w
  sx, sy = win_scale(w)
  GLFW.SetCursorPos(w.glfw[1], Float64(flt(x)) * sx, Float64(flt(y)) * sy)
  w
end

cmd_sides(w::AbstractWindow) = begin
  isempty(w.glfw) && return (false, false)
  g = w.glfw[1]
  if Sys.isapple()
    (Bool(GLFW.GetKey(g, GLFW.KEY_LEFT_SUPER)), Bool(GLFW.GetKey(g, GLFW.KEY_RIGHT_SUPER)))
  else
    (Bool(GLFW.GetKey(g, GLFW.KEY_LEFT_CONTROL)), Bool(GLFW.GetKey(g, GLFW.KEY_RIGHT_CONTROL)))
  end
end
cmd_sides() = isempty(windows) ? (false, false) : cmd_sides(windows[1])

scrolled_by_wheel() = begin
  Sys.isapple() || return false
  sel(name) = ccall(:sel_registerName, Ptr{Cvoid}, (Cstring,), name)
  cls(name) = ccall(:objc_getClass, Ptr{Cvoid}, (Cstring,), name)
  msg(obj, name) = ccall(:objc_msgSend, Ptr{Cvoid}, (Ptr{Cvoid}, Ptr{Cvoid}), obj, sel(name))
  app = msg(cls("NSApplication"), "sharedApplication")
  app == C_NULL && return false
  ev = msg(app, "currentEvent")
  ev == C_NULL && return false
  ev_type = ccall(:objc_msgSend, UInt, (Ptr{Cvoid}, Ptr{Cvoid}), ev, sel("type"))
  ev_type == UInt(22) && !ccall(:objc_msgSend, Bool, (Ptr{Cvoid}, Ptr{Cvoid}), ev, sel("hasPreciseScrollingDeltas"))
end

set_ime_rect!(w::AbstractWindow, x, y, width, height) = w

framebuffer_size(w::AbstractWindow) = begin
  isempty(w.glfw) && return (0, 0)
  fb = GLFW.GetFramebufferSize(w.glfw[1])
  (Int(fb.width), Int(fb.height))
end

cursor_pos(w::AbstractWindow) = isempty(w.glfw) ? w.mouse : logical_pos(GLFW.GetCursorPos(w.glfw[1])..., win_scale(w))

set_opaque!(w::AbstractWindow, opaque::Bool) = begin
  mw = get(metal_windows, objectid(w), C_NULL)
  mw == C_NULL && return false
  MetalBridge.window_set_opaque!(mw, opaque)
  true
end

make_context_current(w::AbstractWindow) = begin
  (!is_metal_window(w) && !isempty(w.glfw)) && GLFW.MakeContextCurrent(w.glfw[1])
  nothing
end

register_drag_types!(w::AbstractWindow, types::AbstractVector{<:AbstractString}) = w
set_drag_handler!(enter_cb, drop_cb) = nothing
