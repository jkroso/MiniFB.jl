# Tests for the window that asks a question: see choose.jl. They show no window,
# unless MINIFB_ASK_REAL is set. Then the system shows two, and another program
# has to click in them.
@use Test: @test, @testset
@use "./choose" => Choose

const TWO, THREE = ["Don't Allow", "Allow"], ["Don't Allow", "Allow", "Check It First"]
args(name, buttons; kw...) = Choose.question_command((name, "/usr/bin/$name"), 0, "App", "Go on?", "It's a \\ big step.", buttons).exec

@testset "the desktop's programs get the question" begin
  z = args("zenity", THREE)
  @test z[1:2] == ["/usr/bin/zenity", "--question"] && "--no-markup" in z && "--default-cancel" in z
  @test z[findfirst(==("--text"), z) + 1] == "Go on?\n\nIt's a \\\\ big step."
  @test z[findfirst(==("--cancel-label"), z) + 1] == "Don't Allow" && z[findfirst(==("--ok-label"), z) + 1] == "Allow"
  @test z[end-1:end] == ["--extra-button", "Check It First"]
  k = args("kdialog", TWO)
  @test k[end-1:end] == ["--yesno", "Go on?\n\nIt's a \\ big step."] && k[findfirst(==("--yes-label"), k) + 1] == "Don't Allow"
  @test args("kdialog", THREE)[end-1] == "--yesnocancel"
  @test args("zenity", ["OK"])[2] == "--info" && args("kdialog", ["OK"])[end-1] == "--msgbox"
end

@testset "closing the window is the first answer" begin
  c = Choose.clicked
  @test [c("zenity", code, said, THREE) for (code, said) in ((0, ""), (1, ""), (1, "Check It First"))] == [2, 1, 3]
  @test [c("kdialog", code, "", THREE) for code in 0:2] == [3, 2, 1]
  @test [c("kdialog", code, "", TWO) for code in 0:2] == [1, 2, 1]
  @test [c("zenity", code, "", TWO) for code in 0:1] == [2, 1]
  @test c("zenity", 0, "", ["OK"]) == 1
end

Sys.islinux() && @testset "a desktop's program is run, and its answer is read" begin
  dir = mktempdir()
  write(joinpath(dir, "zenity"), "#!/bin/sh\necho 'Check It First'\nexit 1\n"); chmod(joinpath(dir, "zenity"), 0o755)
  withenv("PATH" => dir * ":" * ENV["PATH"], "XDG_CURRENT_DESKTOP" => "GNOME") do
    @test Choose.ask_person(; title="Go on?", buttons=THREE) == 3
    write(joinpath(dir, "zenity"), "#!/bin/sh\nexit 255\n")
    @test Choose.ask_person(; title="Go on?", buttons=THREE) === nothing   # it couldn't show a window
  end
end

haskey(ENV, "MINIFB_ASK_REAL") && @testset "the system's own window" begin
  for want in (1, 3)
    got = Choose.ask_person(; app="App", title="Let example.com load the package somebody/Blocks.jl from GitHub, which isn't on your computer yet?",
                            words="The code of this page runs in a sandbox, and it wants to do that. If you allow it, the code of example.com does it from now on.\n\nThe sandbox can't check a package's code.",
                            buttons=THREE)
    println("asked: ", got)
    @test got == want
  end
end
