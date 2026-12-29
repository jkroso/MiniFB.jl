# Tests that MiniFB provides each name that the examples ask it for. It opens no windows.
@use Test: @test, @testset
@use "./main" => MiniFB

const ASKS = "@" * "use \"..\""

"The names that `line` imports, without `=>` and the module's name after it"
names_in(line) = filter(!isempty, split(replace(chopprefix(line, ASKS), r"=>\s*\w+" => "")))

@testset "$file gets the names it asks for" for file in readdir(joinpath(@__DIR__, "examples"))
  for line in eachline(joinpath(@__DIR__, "examples", file))
    startswith(line, ASKS) || continue
    @test filter(name -> !isdefined(MiniFB, Symbol(name)), names_in(line)) == []
  end
end
