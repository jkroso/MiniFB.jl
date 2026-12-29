# Builds Skia 159, which is newer than the one that comes with the Skia package (136), and has a project use it:
#
#     julia --project=/path/to/project build_skia.jl
#
# It's the Skia of Chrome 159, in one library with the C functions that the
# Skia package calls. Only the project it's run for changes. To go back to the
# package's own Skia, delete the project's `LocalPreferences.toml`.
#
# The library goes in ~/.cache/minifb/skia, with the C++ headers it was built
# from, so that `build_metal.jl` can build MiniFB's Metal windows for it. A
# second project uses the same copy. The first build downloads about 600 MB,
# which it deletes at the end. It needs Xcode and Python 3.
@use SHA: sha256
@use "./build_metal" compile

const SKIA = "https://github.com/google/skia.git" => "9512aca3e71f1f5b9d8148e3936b43e7213d3c91"    # branch chrome/m159_8154_113
# The C functions, which Skia doesn't have itself. They're under the Mozilla Public License 2.0, and so is the patch to them.
const CSKIA = "https://github.com/stensmo/cskia.git" => "0d760c68e73c7099051e1dbadb77fee4d6a1a9bd"
const LIBRARIES = ("expat", "libjpeg-turbo", "libpng", "libwebp", "wuffs", "zlib")   # what Skia reads pictures and SVGs with
const PATCH = joinpath(@__DIR__, "skia-159.patch")   # the C functions, changed to call Skia 159
const SKIA_JLL = "775d8421-ae54-5f59-bb96-f071f11d00ce"

const FLAGS = """
is_component_build = true
is_official_build = true
target_cpu = "$(Sys.ARCH === :aarch64 ? "arm64" : "x64")"
target_os = "mac"
skia_enable_pdf = true
skia_enable_svg = true
skia_enable_skottie = false
skia_enable_tools = false
skia_enable_fontmgr_fontconfig = false
skia_use_dng_sdk = false
skia_use_fontconfig = false
skia_use_fonthost_mac = true
skia_use_freetype = false
skia_use_gl = true
skia_use_harfbuzz = false
skia_use_icu = false
skia_use_lua = false
skia_use_metal = true
skia_use_partition_alloc = false
skia_use_piex = false
skia_use_system_expat = false
skia_use_system_libjpeg_turbo = false
skia_use_system_libpng = false
skia_use_system_libwebp = false
skia_use_system_zlib = false
skia_use_x11 = false
extra_cflags = ["-fvisibility=default", "-DSKIA_C_DLL"]
"""

"Where the library and its headers go. The name changes when anything it's built from does."
const HOME = joinpath(homedir(), ".cache", "minifb", "skia",
                      "159-" * bytes2hex(sha256(join((last(SKIA), last(CSKIA), FLAGS, read(PATCH, String)), '\0')))[1:12])
const LIB = joinpath(HOME, "lib", "libskia.dylib")

"Download one commit of a git repository, without its history"
fetch_commit((url, commit), dir) = begin
  mkpath(dir)
  git(args...) = run(`git -C $dir -c advice.detachedHead=false $args`)
  git("init", "--quiet")
  git("fetch", "--quiet", "--depth", "1", url, commit)
  git("checkout", "--quiet", "FETCH_HEAD")
  dir
end

"The commit of each library in `LIBRARIES` that this version of Skia is tested with, from its own list"
libraries(skia) = begin
  list = read(joinpath(skia, "DEPS"), String)
  map(LIBRARIES) do name
    m = match(Regex("\"third_party/externals/$name\"\\s*:\\s*\"([^\"@]+)@([0-9a-f]{40})\""), list)
    m === nothing && error("Skia's DEPS file has no commit for $name")
    joinpath(skia, "third_party", "externals", name) => (String(m[1]) => String(m[2]))
  end
end

"Where Xcode is. Skia's build looks for the Mac's headers there, and the command line tools alone don't have them all."
xcode() = get(ENV, "DEVELOPER_DIR", isdir("/Applications/Xcode.app") ? "/Applications/Xcode.app/Contents/Developer" : readchomp(`xcode-select -p`))

"Build the library and put it in `HOME`"
build() = mktempdir() do tmp
  Sys.isapple() || error("This builds Skia for a Mac")
  println("Downloading Skia")
  skia, cskia = asyncmap(fetch_commit, (SKIA, CSKIA), (joinpath(tmp, "skia"), joinpath(tmp, "cskia")))
  asyncmap(((dir, source),) -> fetch_commit(source, dir), libraries(skia))
  cp(joinpath(cskia, "capi", "sk_capi.h"), joinpath(skia, "include", "sk_capi.h"))
  cp(joinpath(cskia, "capi", "sk_capi.cpp"), joinpath(skia, "src", "sk_capi.cpp"))
  run(`git -C $skia apply $PATCH`)
  foreach(tool -> run(Cmd(`python3 bin/$tool`, dir=skia)), ("fetch-gn", "fetch-ninja"))
  out = mkpath(joinpath(skia, "out", "lib"))
  write(joinpath(out, "args.gn"), FLAGS)
  println("Building Skia, which takes a minute or more")
  withenv("DEVELOPER_DIR" => xcode()) do
    run(Cmd(`bin/gn gen out/lib --quiet`, dir=skia))
    run(Cmd(`third_party/ninja/ninja --quiet -C out/lib skia`, dir=skia))
  end
  # It's put together beside its place and then moved there, so a build that stops part way leaves nothing to load
  mkpath(dirname(HOME))
  mktempdir(dirname(HOME)) do made
    new = mkpath(joinpath(made, "skia"))
    mkpath(joinpath(new, "lib")); mkpath(joinpath(new, "modules"))
    lib = joinpath(new, "lib", "libskia.dylib")
    run(pipeline(`strip -x $(joinpath(out, "libskia.dylib")) -o $lib`, stderr=devnull))   # it warns that this breaks the signature
    run(pipeline(`codesign --force --sign - $lib`, stderr=devnull))
    cp(joinpath(skia, "include"), joinpath(new, "include"))
    cp(joinpath(skia, "modules", "skcms"), joinpath(new, "modules", "skcms"))
    cp(joinpath(skia, "LICENSE"), joinpath(new, "LICENSE"))
    rm(HOME, recursive=true, force=true)
    mv(new, HOME)
  end
  LIB
end

"""
Have the project in `dir` load the library at `lib`. Julia reads this from the
project's `LocalPreferences.toml`, and only for a package that its
`Project.toml` names.
"""
use_skia(dir, lib=LIB) = begin
  project = joinpath(dir, "Project.toml")
  text = read(project, String)
  if !occursin(SKIA_JLL, text)
    entry = "Skia_jll = \"$SKIA_JLL\"\n"
    write(project, occursin(r"^\[extras\]"m, text) ? replace(text, r"^\[extras\]\n"m => "[extras]\n" * entry) : rstrip(text) * "\n\n[extras]\n" * entry)
  end
  file = joinpath(dir, "LocalPreferences.toml")
  kept = isfile(file) ? read(file, String) : ""
  occursin("[Skia_jll]", kept) && error("$file already has settings for Skia_jll. Set its libskia_path to $(repr(lib)).")
  write(file, (isempty(kept) ? "" : rstrip(kept) * "\n\n") * "[Skia_jll]\nlibskia_path = $(repr(lib))\n")
end

if abspath(PROGRAM_FILE) == (@__FILE__)
  isfile(LIB) || build()
  println("Skia 159 is at ", LIB)
  dir = dirname(Base.active_project())
  file = joinpath(dir, "LocalPreferences.toml")
  if isfile(file) && occursin(repr(LIB), read(file, String))
    println(compile())
  else
    use_skia(dir)
    # A new Julia reads the setting, and builds the Metal windows for the new library
    run(`$(Base.julia_cmd()) --project=$dir $(joinpath(@__DIR__, "build_metal.jl"))`)
  end
  println(dir, " uses it from now on")
end
