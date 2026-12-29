# julia --project=/path/to/project build_metal.jl
# Compiles metal_bridge.mm and macos_window.mm into libminifb_skia_metal.dylib against the project's Skia.
# Skia_jll ships the binary without C++ headers, so we fetch and verify the
# exact Skia source archive matching Skia_jll (reusing a cached archive when present).
# A Skia that `build_skia.jl` built has its headers beside it.
@use Downloads
@use SHA: sha256
@use Skia
@use "./metal_bridge" => MetalBridge

const REVISION = "482de011c920d85fdbe21a81c45852655df6a809"
const DIGEST = "679eacdde81006f83c2de91641180f6832968f57571af0fa801daf199372e6ec"
const CACHE = joinpath(homedir(), ".cache", "minifb", "skia-metal")

default_path() = MetalBridge.built_library()

valid_archive(path) = isfile(path) && bytes2hex(open(sha256, path)) == DIGEST

function headers()
  name = "skia-$REVISION.tar.gz"
  candidates = (
    joinpath(CACHE, name),
    normpath(@__DIR__, "../Ladder/build/skia-metal", name),
    joinpath(pwd(), "build/skia-metal", name),
  )
  for path in candidates
    valid_archive(path) && return path
  end
  mkpath(CACHE)
  archive = joinpath(CACHE, name)
  url = "https://codeload.github.com/google/skia/tar.gz/$REVISION"
  mktempdir(CACHE) do tmp
    path = Downloads.download(url, joinpath(tmp, "skia.tar.gz"))
    bytes2hex(open(sha256, path)) == DIGEST || error("Unexpected Skia archive checksum")
    mv(path, archive, force=true)
  end
  valid_archive(archive) || error("Invalid Skia archive at $archive")
  archive
end

function compile(out=default_path(); bundled=false)
  Sys.isapple() || error("Building the Metal bridge requires macOS")
  own = MetalBridge.OWN_SKIA
  own !== nothing || Base.pkgversion(Skia.Skia_jll) == MetalBridge.SKIA_VERSION ||
    error("Update the Metal bridge headers to match the installed Skia_jll")
  out = abspath(out)
  libdir = dirname(Skia.libskia)
  artifact = basename(Skia.Skia_jll.artifact_dir)   # a built app has either Skia in the package's folder
  rpath = bundled ? "@loader_path/../share/julia/artifacts/$artifact/lib" : libdir
  archive = own === nothing ? headers() : nothing
  sources = joinpath.(@__DIR__, MetalBridge.SOURCES)
  mkpath(dirname(out))
  mktempdir(dirname(out)) do tmp
    own === nothing && run(`tar -xzf $archive -C $tmp --strip-components 1 skia-$REVISION/include skia-$REVISION/modules/skcms`)
    dylib = joinpath(tmp, MetalBridge.LIBRARY)
    run(`clang++ -std=$(own === nothing ? "c++17" : "c++20") -O2 -fobjc-arc -Wall -Wextra -Wno-unused-parameter -DNDEBUG -DSK_GANESH -DSK_METAL
         -mmacosx-version-min=12.0 -I$(something(own, tmp)) -dynamiclib $sources -o $dylib
         -L$libdir -lskia -framework Foundation -framework AppKit -framework QuartzCore
         -framework CoreGraphics -framework CoreVideo -framework Metal
         -Wl,-rpath,$rpath -Wl,-install_name,@rpath/$(MetalBridge.LIBRARY)`)
    mv(dylib, out, force=true)
  end
  out
end

abspath(PROGRAM_FILE) == (@__FILE__) && println(compile())
