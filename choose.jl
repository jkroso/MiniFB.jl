# choose.jl: the system's own window for choosing a file, and the one for asking a question, on Windows and on Linux.
#
# Windows shows it for a program that asks through COM, its way of calling an
# object: a pointer to a table of functions, each known by its place in the
# table. On Linux it belongs to the desktop, which has a program for it:
# `zenity` in GNOME and most others, and `kdialog` in KDE.
#
# A Mac's app asks AppKit itself, so `choose_path` and `ask_person` give nothing there.

"""
Show the system's own window for choosing a file over the window `owner`, and
wait until the person has chosen or cancelled. It gives the path, or nothing.
With `save`, a name for the file, it asks where to save one. With `folder`, it
asks for a folder. It starts in the folder `from`. `kinds` are the endings of
the files that can be chosen, like `["png", "jpg"]`, and all can be when it's
empty. `pump` is called again and again while another program shows the window.
"""
choose_path(owner::Ptr{Cvoid}=C_NULL; save::AbstractString="", from::AbstractString="", kinds=String[], folder::Bool=false, pump=() -> nothing) = begin
  from = isdir(from) ? abspath(from) : homedir()
  endings = String[lowercase(lstrip(k, '.')) for k in kinds]
  Sys.iswindows() ? ask_windows(owner, String(save), from, endings, folder) :
  Sys.isapple() ? nothing : ask_desktop(owner, String(save), from, endings, folder, pump)
end

"""
Ask the person the question `title` in the system's own window over the window
`owner`, and wait for the answer. `words` are under it, in smaller letters.
`buttons` are the answers, and it gives the number of the one they click. The
first is the safe one: it's what closing the window or pressing Escape gives.
It gives nothing when there's nothing to ask with.
"""
ask_person(owner::Ptr{Cvoid}=C_NULL; title::AbstractString, words::AbstractString="", buttons, app::AbstractString="", pump=() -> nothing) = begin
  buttons = String[buttons...]
  Sys.iswindows() ? question_windows(owner, String(app), String(title), String(words), buttons) :
  Sys.isapple() ? nothing : question_desktop(owner, String(app), String(title), String(words), buttons, pump)
end

"True when `choose_path` and `ask_person` can show a window: always on Windows, and on Linux when the desktop has a program for it"
can_choose() = Sys.iswindows() || !Sys.isapple() && desktop_program() !== nothing

# --- Linux ----------------------------------------------------------------------------------------

"The program that shows the desktop's window for choosing a file: its name and its path, or nothing"
desktop_program() = begin
  names = occursin("KDE", get(ENV, "XDG_CURRENT_DESKTOP", "")) ? ("kdialog", "zenity") : ("zenity", "kdialog")
  for name in names
    path = Sys.which(name)
    path === nothing || return (name, path)
  end
  nothing
end

"The command that asks. `owner` is the X window that it's shown over."
desktop_command((name, path), owner::Integer, save, from, kinds, folder) = begin
  start = joinpath(from, save)   # a folder's path ends with a slash, or the window shows the folder in the one that holds it
  globs = isempty(kinds) || folder ? String[] : [join(("*.$k" for k in kinds), ' ')]
  words = if name == "kdialog"
    [owner == 0 ? String[] : ["--attach", string(owner)];
     folder ? "--getexistingdirectory" : isempty(save) ? "--getopenfilename" : "--getsavefilename"; start; globs]
  else
    ["--file-selection"; "--modal"; "--title"; folder ? "Choose a Folder" : isempty(save) ? "Open" : "Save";
     folder ? ["--directory"] : isempty(save) ? String[] : ["--save", "--confirm-overwrite"]; "--filename"; start;
     isempty(globs) ? String[] : ["--file-filter"; globs]]
  end
  Cmd([path; words])
end

ask_desktop(owner, save, from, kinds, folder, pump) = begin
  program = desktop_program()
  program === nothing && return nothing
  code, path = answer_of(desktop_command(program, UInt(owner), save, from, kinds, folder), owner, pump)
  code == 0 && isabspath(path) ? path : nothing
end

"The command that asks the question `title`. kdialog gives Return the first of its buttons, so that one is never the one that says yes when there's another."
question_command((name, path), owner::Integer, app, title, words, buttons) = begin
  text = isempty(words) ? title : "$title\n\n$words"
  heading = isempty(app) ? String[] : ["--title", app]
  args = if name == "kdialog"
    over = owner == 0 ? String[] : ["--attach", string(owner)]
    length(buttons) == 1 ? [over; heading; "--msgbox"; text] :
    length(buttons) == 2 ? [over; heading; "--yes-label"; buttons[1]; "--no-label"; buttons[2]; "--yesno"; text] :
      [over; heading; "--yes-label"; buttons[3]; "--no-label"; buttons[2]; "--cancel-label"; buttons[1]; "--yesnocancel"; text]
  else
    # zenity reads a backslash as the start of a sign of its own
    said = ["--text"; replace(text, '\\' => "\\\\"); "--no-markup"; "--width"; "440"]
    length(buttons) == 1 ? ["--info"; "--modal"; heading; said; "--ok-label"; buttons[1]] :
      ["--question"; "--modal"; heading; said; "--default-cancel"; "--cancel-label"; buttons[1]; "--ok-label"; buttons[2]; reduce(vcat, (["--extra-button", b] for b in buttons[3:end]); init=String[])]
  end
  Cmd([path; args])
end

"The number of the button that the program `name` says was clicked, from its exit code and what it printed. Anything else, like a window that was closed, is the first button."
clicked(name, code, said, buttons) = begin
  length(buttons) == 1 && return 1
  name == "kdialog" && return length(buttons) == 2 ? (code == 1 ? 2 : 1) : code == 0 ? 3 : code == 1 ? 2 : 1
  code == 0 ? 2 : something(findfirst(==(said), buttons), 1)
end

question_desktop(owner, app, title, words, buttons, pump) = begin
  program = desktop_program()
  program === nothing && return nothing
  code, said = answer_of(question_command(program, UInt(owner), app, title, words, buttons), owner, pump)
  # Neither program ends with another number, unless it couldn't start or show a window
  0 <= code <= 2 || return nothing
  clicked(program[1], code, said, buttons)
end

"Run the desktop's program `cmd` over the X window `owner` until it ends. It gives its exit code, and what it printed."
answer_of(cmd, owner, pump) = begin
  said = Pipe()
  # The desktop's programs find their own libraries, and not the ones that this program came with
  cmd = addenv(cmd, "LD_LIBRARY_PATH" => nothing, "WINDOWID" => string(UInt(owner)))
  asked = run(pipeline(ignorestatus(cmd), stdin=devnull, stdout=said, stderr=devnull); wait=false)
  close(said.in)
  answer = @async read(said, String)
  while !(process_exited(asked) && istaskdone(answer))
    pump()
    sleep(0.02)
  end
  # A program that a signal ended has no exit code of its own
  (asked.termsignal == 0 ? asked.exitcode : -1, String(chomp(fetch(answer))))
end

# --- Windows --------------------------------------------------------------------------------------

struct GUID; a::UInt32; b::UInt16; c::UInt16; d::NTuple{8,UInt8} end
"The 128 bits that Windows knows a class or an interface by, from their usual spelling"
guid(text) = begin
  parts = split(text, '-')
  GUID(parse(UInt32, parts[1], base=16), parse(UInt16, parts[2], base=16), parse(UInt16, parts[3], base=16), Tuple(hex2bytes(parts[4] * parts[5])))
end
const OPENS, SAVES = guid("dc1c5a9c-e88a-4dde-a5a1-60f82a20aef7"), guid("c0b4e2f3-ba21-4773-8dba-335ec946eb8b")
const FILE_DIALOG, SHELL_ITEM = guid("42f85136-db7e-439c-85f1-e4075d135fc8"), guid("43826d1e-e718-42ee-bc55-a1e261c37bfe")

"The function of a COM object at `place` in its table, which starts at 0"
method(object::Ptr{Cvoid}, place::Integer) = unsafe_load(unsafe_load(Ptr{Ptr{Ptr{Cvoid}}}(object)), place + 1)
release!(object::Ptr{Cvoid}) = (object == C_NULL || ccall(method(object, 2), UInt32, (Ptr{Cvoid},), object); nothing)

wide_text(s) = push!(transcode(UInt16, String(s)), 0x0000)

struct Kinds; name::Ptr{UInt16}; globs::Ptr{UInt16} end

ask_windows(owner, save, from, kinds, folder) = begin
  # Windows wants this once in each thread before COM. It says no, with no harm, when something else did it another way.
  began = @ccall "ole32".CoInitializeEx(C_NULL::Ptr{Cvoid}, 2::UInt32)::Int32
  dialog = Ref{Ptr{Cvoid}}(C_NULL)
  try
    made = @ccall "ole32".CoCreateInstance((isempty(save) ? OPENS : SAVES)::Ref{GUID}, C_NULL::Ptr{Cvoid}, 1::UInt32, FILE_DIALOG::Ref{GUID}, dialog::Ref{Ptr{Cvoid}})::Int32
    made < 0 && return nothing
    show_dialog(dialog[], owner, save, from, kinds, folder)
  finally
    release!(dialog[])
    began >= 0 && @ccall "ole32".CoUninitialize()::Cvoid
  end
end

show_dialog(d::Ptr{Cvoid}, owner, save, from, kinds, folder) = begin
  options = Ref{UInt32}(0)
  ccall(method(d, 10), Int32, (Ptr{Cvoid}, Ref{UInt32}), d, options)
  # Only what's a file on the disk, and a folder when it asks for one
  ccall(method(d, 9), Int32, (Ptr{Cvoid}, UInt32), d, options[] | 0x40 | (folder ? 0x20 : 0x00))
  place = Ref{Ptr{Cvoid}}(C_NULL)
  if @ccall("shell32".SHCreateItemFromParsingName(wide_text(from)::Ptr{UInt16}, C_NULL::Ptr{Cvoid}, SHELL_ITEM::Ref{GUID}, place::Ref{Ptr{Cvoid}})::Int32) >= 0
    ccall(method(d, 12), Int32, (Ptr{Cvoid}, Ptr{Cvoid}), d, place[])
    release!(place[])
  end
  isempty(save) || ccall(method(d, 15), Int32, (Ptr{Cvoid}, Ptr{UInt16}), d, wide_text(save))
  # The ending of the name stays on a name that's typed without one
  ending = lstrip(splitext(save)[2], '.')
  isempty(kinds) && !isempty(ending) && (kinds = [lowercase(ending)])
  if !folder && !isempty(kinds)
    globs = wide_text(join(("*.$k" for k in kinds), ';'))
    name = wide_text(length(kinds) == 1 ? uppercase(kinds[1]) * " file" : "Files")
    every, all = wide_text("*.*"), wide_text("All files")
    GC.@preserve globs name every all begin
      # Windows copies these, so they needn't last
      ccall(method(d, 4), Int32, (Ptr{Cvoid}, UInt32, Ptr{Kinds}), d, 2, [Kinds(pointer(name), pointer(globs)), Kinds(pointer(all), pointer(every))])
    end
    isempty(ending) || ccall(method(d, 22), Int32, (Ptr{Cvoid}, Ptr{UInt16}), d, wide_text(ending))
  end
  # It has a loop of its own, which tells this program's windows what they need to hear
  shown = @ccall gc_safe=true $(method(d, 3))(d::Ptr{Cvoid}, owner::Ptr{Cvoid})::Int32
  shown == 0 || return nothing   # the person cancelled
  item = Ref{Ptr{Cvoid}}(C_NULL)
  ccall(method(d, 20), Int32, (Ptr{Cvoid}, Ref{Ptr{Cvoid}}), d, item) == 0 || return nothing
  text = Ref{Ptr{UInt16}}(C_NULL)
  path = nothing
  if ccall(method(item[], 5), Int32, (Ptr{Cvoid}, UInt32, Ref{Ptr{UInt16}}), item[], 0x80058000, text) == 0
    n = 0
    while unsafe_load(text[], n + 1) != 0 n += 1 end
    path = transcode(String, copy(unsafe_wrap(Array, text[], n)))
    @ccall "ole32".CoTaskMemFree(text[]::Ptr{UInt16})::Cvoid
  end
  release!(item[])
  path
end

# Windows draws a question with buttons of our own names only for a program that asks for version 6 of its controls. A
# manifest asks for it, and this one is only for the thread that asks, so the rest of the program needs none.
const CONTROLS = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <dependency><dependentAssembly>
    <assemblyIdentity type="win32" name="Microsoft.Windows.Common-Controls" version="6.0.0.0" processorArchitecture="*" publicKeyToken="6595b64144ccf1df" language="*"/>
  </dependentAssembly></dependency>
</assembly>
"""

struct ActivationContext
  size::UInt32; flags::UInt32; source::Ptr{UInt16}; cpu::UInt16; language::UInt16; folder::Ptr{UInt16}; resource::Ptr{UInt16}; app::Ptr{UInt16}; mod::Ptr{Cvoid}
end

"Call `f` with version 6 of Windows' controls in this thread. It gives nothing when Windows hasn't got it."
with_controls(f) = begin
  path = tempname() * ".manifest"
  write(path, CONTROLS)
  source, cookie = wide_text(path), Ref{UInt}(0)
  context = GC.@preserve source begin
    asked = Ref(ActivationContext(sizeof(ActivationContext), 0, pointer(source), 0, 0, C_NULL, C_NULL, C_NULL, C_NULL))
    @ccall "kernel32".CreateActCtxW(asked::Ref{ActivationContext})::Ptr{Cvoid}
  end
  rm(path, force=true)
  context == Ptr{Cvoid}(-1 % UInt) && return nothing
  try
    (@ccall "kernel32".ActivateActCtx(context::Ptr{Cvoid}, cookie::Ref{UInt})::Int32) == 0 && return nothing
    try
      f()
    finally
      @ccall "kernel32".DeactivateActCtx(0::UInt32, cookie[]::UInt)::Int32
    end
  finally
    @ccall "kernel32".ReleaseActCtx(context::Ptr{Cvoid})::Cvoid
  end
end

"The bytes of `parts`, one after the other with nothing between, as Windows packs what a question is made of"
packed(parts...) = (io = IOBuffer(); foreach(p -> write(io, p isa Ptr ? UInt(p) : p), parts); take!(io))

question_windows(owner, app, title, words, buttons) = with_controls() do
  lib = @ccall "kernel32".LoadLibraryW(wide_text("comctl32.dll")::Ptr{UInt16})::Ptr{Cvoid}
  lib == C_NULL && return nothing
  show = @ccall "kernel32".GetProcAddress(lib::Ptr{Cvoid}, "TaskDialogIndirect"::Cstring)::Ptr{Cvoid}
  show == C_NULL && return nothing
  # The safe answer is at the right, where Windows has Cancel. The numbers under 100 are Windows' own buttons, and 2 is a window that was closed.
  order = [2:length(buttons); 1]
  app, title, words, names = wide_text(app), wide_text(title), wide_text(words), wide_text.(buttons)
  answer = Ref{Cint}(0)
  GC.@preserve app title words names begin
    list = packed((x for i in order for x in (Int32(100 + i), pointer(names[i])))...)
    GC.@preserve list begin
      # Escape closes it, it's over the window, and it's as wide as its words need
      flags = 0x00000008 | 0x00001000 | 0x01000000
      none = C_NULL
      asked = packed(UInt32(160), owner, none, flags, UInt32(0), pointer(app), none, pointer(title), pointer(words), UInt32(length(buttons)), pointer(list), Int32(101),
                     UInt32(0), none, Int32(0), none, none, none, none, none, none, none, none, UInt32(0))
      shown = @ccall gc_safe=true $show(asked::Ptr{UInt8}, answer::Ref{Cint}, C_NULL::Ptr{Cvoid}, C_NULL::Ptr{Cvoid})::Int32
      shown < 0 && return nothing
    end
  end
  answer[] > 100 ? Int(answer[]) - 100 : 1
end

export choose_path, can_choose, ask_person
