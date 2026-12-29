# Shows the pixels that `frame` returns in a window that OpenGL draws. Both kinds
# of window use it: GLFW's, and a Mac window that was made with `opengl=true`.
# The window's OpenGL context must be the current one when these are called.
@use ModernGL...
@use "./types" SkiaFrame unpack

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

"What one window needs to show pixels: `(texture, shader program, VAO, VBO, EBO)`"
painter() = begin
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

  (texture, shaderProgram, VAO, VBO, EBO)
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

"Fill the window with `image`"
paint((texture, shaderProgram, VAO, VBO, EBO), image) = begin
  glDisable(GL_SCISSOR_TEST); glDisable(GL_STENCIL_TEST); glDisable(GL_BLEND)
  glBindTexture(GL_TEXTURE_2D, texture[])
  by_column = upload(image)
  glUseProgram(shaderProgram)
  glUniform1i(glGetUniformLocation(shaderProgram, "by_column"), by_column)
  glBindVertexArray(VAO[])
  glDrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_INT, C_NULL)
  nothing
end

free((texture, shaderProgram, VAO, VBO, EBO)) = begin
  glDeleteTextures(1, [texture[]])
  glDeleteVertexArrays(1, [VAO[]])
  glDeleteBuffers(1, [VBO[]])
  glDeleteBuffers(1, [EBO[]])
  glDeleteProgram(shaderProgram)
  nothing
end
