# choose.jl: the system's own window for choosing a file, on Windows and on Linux.
#
# Windows shows it for a program that asks through COM, its way of calling an
# object: a pointer to a table of functions, each known by its place in the
# table. On Linux it belongs to the desktop, which has a program for it:
# `zenity` in GNOME and most others, and `kdialog` in KDE.
#
# A Mac's app asks AppKit itself, so `choose_path` gives nothing there.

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

"True when `choose_path` can show a window: always on Windows, and on Linux when the desktop has a program for it"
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
  said = Pipe()
  # The desktop's programs find their own libraries, and not the ones that this program came with
  cmd = addenv(desktop_command(program, UInt(owner), save, from, kinds, folder), "LD_LIBRARY_PATH" => nothing, "WINDOWID" => string(UInt(owner)))
  asked = run(pipeline(ignorestatus(cmd), stdin=devnull, stdout=said, stderr=devnull); wait=false)
  close(said.in)
  answer = @async read(said, String)
  while !(process_exited(asked) && istaskdone(answer))
    pump()
    sleep(0.02)
  end
  path = String(chomp(fetch(answer)))
  asked.exitcode == 0 && isabspath(path) ? path : nothing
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

export choose_path, can_choose
