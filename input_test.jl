# Tests MiniFB's own windows on Windows and on Linux with real input: the system
# makes each key, click and scroll, so it goes all of the way that a person's does.
# On Linux it needs a screen with a window manager, and libXtst. It opens two
# windows for about ten seconds in all, and it takes the mouse and the keyboard.
# Run it in Ladder's folder: `KIP_FROZEN=1 julia -O0 --project=. ../MiniFB.jl/input_test.jl`.
@use Test: @test, @testset, @test_broken
@use Base64: base64decode
@use "./main" => MiniFB
@use "./main" Window Keys KeyPress KeyRelease MouseMove Typed Cursor clipboard clipboard! clipboard_files clipboard_picture clipboard_picture! lock_cursor! cmd_sides scrolled_by_wheel front! screens
@use "./x11" => X
@use "./win32" => W
@use "./native" => Shared
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: RGBA, N0f8

# A Mac's windows have their own tests: see macos_window_test.jl
Sys.isapple() && exit()

# --- make input, as a person's keyboard and mouse do ----------------------------------

const windows_ = Sys.iswindows()
# The keys on each system: Linux's number for the place of a key, and 8, or Windows' number for the key and for its place
const KEY = windows_ ? Dict(:a => (0x41, 0x1e), :v => (0x56, 0x2f), :shift => (0x10, 0x2a), :ctrl => (0x11, 0x1d), :alt => (0x12, 0x38), :enter => (0x0d, 0x1c),
                            :left => (0x25, 0x14b), :end_ => (0x23, 0x14f), :f5 => (0x74, 0x3f), :minus => (0xbd, 0x0c)) :
                       Dict(:a => 38, :v => 55, :shift => 50, :ctrl => 37, :alt => 64, :enter => 36, :left => 113, :end_ => 115, :f5 => 71, :minus => 20)

"A keyboard or a mouse event as Windows' SendInput takes it"
struct Input; kind::UInt32; pad::UInt32; a::UInt32; b::UInt32; data::UInt32; flags::UInt32; time::UInt32; pad2::UInt32; extra::UInt end
mouse_input(flags, x=0, y=0, data=0) = Input(0, 0, x % UInt32, y % UInt32, data % UInt32, flags, 0, 0, 0)
key_input((number, scan), up) = Input(1, 0, Int(scan & 0xff) << 16 | number, (up ? 2 : 0) | (scan > 0xff ? 1 : 0), 0, 0, 0, 0, 0)
send(i::Input) = @ccall "user32".SendInput(1::UInt32, Ref(i)::Ref{Input}, sizeof(Input)::Cint)::UInt32

flush_() = windows_ || @ccall "libX11.so.6".XFlush(X.s!().display::Ptr{Cvoid})::Cint
key!(name, down) = begin
  windows_ ? send(key_input(KEY[name], !down)) : @ccall "libXtst.so.6".XTestFakeKeyEvent(X.s!().display::Ptr{Cvoid}, KEY[name]::Cuint, down::Cint, 0::Culong)::Cint
  flush_()
end
tap!(name) = (key!(name, true); key!(name, false))
"Move the mouse to a place in window `w`, in logical pixels"
move!(w, x, y) = begin
  n = Shared.native(w)
  spot = n.place .+ round.(Int, (x, y) .* n.scale)
  windows_ ? @ccall("user32".SetCursorPos(spot[1]::Cint, spot[2]::Cint)::Cint) :
             @ccall("libXtst.so.6".XTestFakeMotionEvent(X.s!().display::Ptr{Cvoid}, (-1)::Cint, spot[1]::Cint, spot[2]::Cint, 0::Culong)::Cint)
  flush_()
end
const BUTTON = windows_ ? Dict(:left => (0x2, 0x4, 0), :right => (0x8, 0x10, 0), :middle => (0x20, 0x40, 0), :back => (0x80, 0x100, 1)) : Dict(:left => 1, :middle => 2, :right => 3, :back => 8)
button!(name, down) = begin
  windows_ ? (b = BUTTON[name]; send(mouse_input(b[down ? 1 : 2], 0, 0, b[3]))) :
             @ccall("libXtst.so.6".XTestFakeButtonEvent(X.s!().display::Ptr{Cvoid}, BUTTON[name]::Cuint, down::Cint, 0::Culong)::Cint)
  flush_()
end
"Turn the wheel by one notch: `:up`, `:down`, `:left` or `:right`"
wheel!(way) = begin
  if windows_
    send(way in (:up, :down) ? mouse_input(0x800, 0, 0, way === :up ? 120 : -120) : mouse_input(0x1000, 0, 0, way === :right ? 120 : -120))
  else
    b = (up=4, down=5, left=6, right=7)[way]
    foreach(d -> @ccall("libXtst.so.6".XTestFakeButtonEvent(X.s!().display::Ptr{Cvoid}, b::Cuint, d::Cint, 0::Culong)::Cint), (true, false))
  end
  flush_()
end

# --- a window that notes what it hears ---------------------------------------------------

const heard = Any[]
const white = fill(RGBA{N0f8}(1, 1, 1, 1), 300, 400)
const frames = Ref(0)
MiniFB.frame(w::Window) = (frames[] += 1; w.title == "slow" && Libc.systemsleep(0.01); white)
MiniFB.onkey(w::Window, e::KeyPress{K}) where K = push!(heard, (:press, K, e.is_repeat, w.keys))
MiniFB.onkey(w::Window, e::KeyRelease{K}) where K = push!(heard, (:release, K))
MiniFB.ontype(w::Window, e::Typed) = push!(heard, (:type, e.char))
MiniFB.onmouse(w::Window, e::MouseMove) = push!(heard, (:mouse, e.position))
MiniFB.onmouseleave(w::Window) = push!(heard, :leave)
MiniFB.onscroll(w::Window, d) = push!(heard, (:scroll, d, scrolled_by_wheel()))
MiniFB.onresize(w::Window, size) = push!(heard, (:size, size))
MiniFB.onreposition(w::Window, place) = push!(heard, (:place, place))
MiniFB.onfocus(w::Window, front::Bool) = push!(heard, (:focus, front))
MiniFB.onfiledrop(w::Window, paths) = push!(heard, (:files, paths))

"Run the loop until `done`, for at most `seconds`"
settle(done=() -> false, seconds=0.4) = begin
  b, until = MiniFB.backend(), time() + seconds
  while time() < until && !done()
    b.wait_events(0.01)
    b.drain_events!()
  end
  done()
end
"What the window hears after `f`"
after(f, done=() -> false, seconds=0.4) = (empty!(heard); f(); settle(done, seconds); copy(heard))
kinds(events) = [e isa Tuple ? e[1] : e for e in events]

w = Window(title="Input test", size=Vec2{px}(400px, 300px), position=Vec2{px}(120px, 90px))
b = MiniFB.backend()
@test MiniFB.backend_name() == (windows_ ? :windows : :x11)
b.show!(w)
b.redraw(w)
front!(w)

@testset "it opens where it should, with the keyboard" begin
  @test settle(() -> b.is_focused(w), 2.0)
  settle()
  @test w.size == Vec2{px}(400px, 300px)
  @test isapprox(w.position[1].value, 120, atol=2) && isapprox(w.position[2].value, 90, atol=40)
  @test b.framebuffer_size(w) == round.(Int, (400, 300) .* w.screen.content_scale[1])
end

@testset "keys, by their place on the keyboard" begin
  e = after(() -> tap!(:a), () -> (:release, Keys.a) in heard)
  @test e == [(:press, Keys.a, false, Keys.a), (:type, 'a'), (:release, Keys.a)]
  e = after(() -> (key!(:shift, true); tap!(:a); key!(:shift, false)), () -> (:release, Keys.shft) in heard)
  @test e == [(:press, Keys.shft, false, Keys.shft), (:press, Keys.a, false, Keys.a | Keys.shft), (:type, 'A'), (:release, Keys.a), (:release, Keys.shft)]
  @test w.keys == Keys(0)
  e = after(() -> (key!(:ctrl, true); tap!(:v); key!(:ctrl, false)), () -> (:release, Keys.ctrl) in heard)
  @test (:press, Keys.v, false, Keys.v | Keys.ctrl) in e
  @test !(:type in kinds(e))       # Ctrl-V is a shortcut, and it types nothing
  e = after(() -> foreach(tap!, (:enter, :left, :end_, :f5)), () -> (:release, Keys.f5) in heard)
  @test [x[2] for x in e if x[1] === :press] == [Keys.enter, Keys.left, Keys._end, Keys.f5]
  @test !(:type in kinds(e))
end

@testset "a held key repeats" begin
  e = after(() -> key!(:a, true), () -> count(==(:type), kinds(heard)) >= 3, 2.0)
  key!(:a, false)
  settle()
  presses = [x for x in e if x[1] === :press]
  if !windows_ || length(presses) > 1    # Windows doesn't repeat a key that SendInput holds
    @test length(presses) >= 3 && !presses[1][3] && all(p -> p[3], presses[2:end])
    @test !((:release, Keys.a) in e)
  end
end

@testset "which Ctrl is down" begin
  key!(:ctrl, true)
  settle()
  @test cmd_sides(w) == (true, false)
  key!(:ctrl, false)
  settle()
  @test cmd_sides(w) == (false, false)
end

@testset "the mouse" begin
  e = after(() -> move!(w, 100, 80), () -> w.mouse == Vec2{px}(100px, 80px))
  @test w.mouse == Vec2{px}(100px, 80px)
  @test (:mouse, Vec2{px}(100px, 80px)) in e
  e = after(() -> (button!(:left, true); button!(:left, false)), () -> (:release, Keys.mouse_left) in heard)
  @test e == [(:press, Keys.mouse_left, false, Keys.mouse_left), (:release, Keys.mouse_left)]
  e = after(() -> foreach(k -> (button!(k, true); button!(k, false)), (:middle, :back)), () -> (:release, Keys.mouse_back) in heard)
  @test [x[2] for x in e if x[1] === :press] == [Keys.mouse_middle, Keys.mouse_back]
  e = after(() -> (button!(:right, true); button!(:right, false)), () -> (:release, Keys.mouse_right) in heard)
  @test (:press, Keys.mouse_right, false, Keys.mouse_right) in e
  @test w.keys == Keys(0)
end

@testset "a drag past the edge still belongs to the window" begin
  move!(w, 200, 150); settle()
  button!(:left, true); settle()
  e = after(() -> move!(w, 460, 150), () -> w.mouse[1] > 450px)
  @test isapprox(w.mouse[1].value, 460, atol=1)
  @test !(:leave in e)
  e = after(() -> button!(:left, false), () -> (:release, Keys.mouse_left) in heard)
  @test (:release, Keys.mouse_left) in e
  @test settle(() -> :leave in heard, 1.0)
  move!(w, 200, 150); settle()
end

windows_ && @testset "a button that came up in another window" begin
  for (name, key) in (:left => Keys.mouse_left, :right => Keys.mouse_right, :back => Keys.mouse_back)
    button!(name, true); settle()
    @test key in w.keys
    # Another window takes the mouse, as one does when the person presses Alt-Tab in the middle of a drag
    @ccall "user32".ReleaseCapture()::Cint
    move!(w, 460, 150); settle()
    button!(name, false); settle()
    e = after(() -> move!(w, 200, 150), () -> (:release, key) in heard)
    @test count(==((:release, key)), e) == 1 && !(key in w.keys)
    name == :right && (tap!(:alt); settle())   # closes what the click opened on the desktop
  end
  front!(w); settle(() -> b.is_focused(w), 1.0)
end

@testset "the wheel" begin
  up(e) = [x[2] for x in e if x[1] === :scroll]
  # X counts from where the wheel was, so the first turn after the mouse comes in can be lost
  after(() -> wheel!(:up), () -> :scroll in kinds(heard))
  for (way, x, y) in ((:up, 0, 1), (:down, 0, -1), (:left, 1, 0), (:right, -1, 0))
    e = after(() -> wheel!(way), () -> :scroll in kinds(heard))
    @test length(up(e)) == 1 && isapprox(up(e)[1][1].value, x, atol=.01) && isapprox(up(e)[1][2].value, y, atol=.01)
    @test e[1][3]                       # a wheel, and not a touchpad
    @test !any(k -> k in (:press, :release), kinds(e))
  end
end

@testset "size and place" begin
  s = w.screen.content_scale[1]
  room = round.(Int, (500, 350) .* s)
  after(() -> (w.size = Vec2{px}(500px, 350px)), () -> b.framebuffer_size(w) == room, 1.5)
  settle()
  @test b.framebuffer_size(w) == room && w.size == Vec2{px}(500px, 350px)
  spot = round.(Int, (200, 160) .* s)
  after(() -> (w.position = Vec2{px}(200px, 160px)), () -> all(abs.(Shared.native(w).place .- spot) .<= 2), 1.5)
  settle()
  @test all(abs.(Shared.native(w).place .- spot) .<= 2)
  @test isapprox(w.position[1].value, 200, atol=2) && isapprox(w.position[2].value, 160, atol=2)
end

@testset "a minimised window still has its frames, and front! brings it back" begin
  place, room = Shared.native(w).place, b.framebuffer_size(w)
  after(() -> windows_ ? @ccall("user32".ShowWindow(w.handle::Ptr{Cvoid}, 6::Cint)::Cint) :
                         (@ccall("libX11.so.6".XIconifyWindow(X.s!().display::Ptr{Cvoid}, Shared.native(w).system.id::Culong, 0::Cint)::Cint); flush_()),
        () -> Shared.native(w).hidden, 1.5)
  @test Shared.native(w).hidden
  before = frames[]
  b.redraw(w)
  @test frames[] == before + 1 && b.framebuffer_size(w) == room
  after(() -> (front!(w); flush_()), () -> !Shared.native(w).hidden && b.is_focused(w), 2.0)
  settle()
  @test !Shared.native(w).hidden && b.is_focused(w)
  @test b.framebuffer_size(w) == room && all(abs.(Shared.native(w).place .- place) .<= 2)
  b.redraw(w)
  @test frames[] == before + 2
end

@testset "it fills the screen, and goes back where it was" begin
  s = first(screens())
  whole = round.(Int, (s.size[1].value, s.size[2].value) .* s.content_scale[1])
  there() = b.framebuffer_size(w) == whole && Shared.native(w).place == (0, 0)
  frame_w(big) = (big ? @ccall("user32".ShowWindow(w.handle::Ptr{Cvoid}, 3::Cint)::Cint) : @ccall("user32".ShowWindow(w.handle::Ptr{Cvoid}, 9::Cint)::Cint))
  # From its usual size, and on Windows from a window made as big as the taskbar allows
  for big in (windows_ ? (false, true) : (false,))
    big && (after(() -> frame_w(true)); @test !MiniFB.is_full_screen(w))
    place, room = Shared.native(w).place, b.framebuffer_size(w)
    @test !MiniFB.is_full_screen(w) && !there()
    events = after(() -> MiniFB.full_screen!(w), () -> MiniFB.is_full_screen(w) && there(), 2.0)
    @test MiniFB.is_full_screen(w) && there() && b.is_focused(w)
    settle()
    @test there()
    after(() -> MiniFB.full_screen!(w))   # again changes nothing
    @test MiniFB.is_full_screen(w) && there()
    # A screen with another scale, or another size
    if windows_
      dpi, small = round(UInt, 96 * s.content_scale[1]), Ref((Int32(10), Int32(10), Int32(300), Int32(200)))
      say(message, wide, long) = @ccall "user32".SendMessageW(w.handle::Ptr{Cvoid}, message::UInt32, wide::UInt, long::Ptr{Cvoid})::Int
      GC.@preserve small after(() -> say(0x02e0, dpi << 16 | dpi, Base.unsafe_convert(Ptr{Cvoid}, small)))
      @test there()
      @ccall "user32".SetWindowPos(w.handle::Ptr{Cvoid}, C_NULL::Ptr{Cvoid}, 10::Cint, 10::Cint, 300::Cint, 200::Cint, 0x14::UInt32)::Cint
      after(() -> say(0x007e, UInt(32), C_NULL))
      @test there()
    end
    after(() -> MiniFB.full_screen!(w, false), () -> !MiniFB.is_full_screen(w) && b.framebuffer_size(w) == room, 2.0)
    settle()
    @test !MiniFB.is_full_screen(w) && b.framebuffer_size(w) == room && all(abs.(Shared.native(w).place .- place) .<= 2)
  end
  windows_ && after(() -> frame_w(false))
end

@testset "the clipboard" begin
  before = clipboard()
  for text in ("plain", "é ß 漢字 👩‍🚀", "two\nlines\n", "", "long " ^ 60_000)
    clipboard!(text)
    @test clipboard() == text
  end
  windows_ || @testset "between two programs" begin
    # Another program asks for it while this one runs its loop
    clipboard!("from MiniFB é")
    out = Pipe()
    p = run(pipeline(`xclip -selection clipboard -o`, stdout=out), wait=false)
    close(out.in)
    settle(() -> !process_running(p), 3.0)
    @test read(out, String) == "from MiniFB é"
    for text in ("from xclip é", "long text " ^ 80_000)
      open(io -> write(io, text), `xclip -selection clipboard -i`, "w")
      settle(() -> clipboard() == text, 1.0)     # xclip ends before X has its request
      # It's whole each time, and after X has said something else of the clipboard's window
      @test all(i -> (isodd(i) && X.now!(); clipboard() == text), 1:5)
    end
  end
  @testset "files and pictures that another program copied" begin
    clipboard!("words")
    @test isempty(clipboard_files()) && clipboard_picture() === nothing
    dir = mktempdir()
    file, picture = joinpath(dir, "a plan é.txt"), joinpath(dir, "red.png")
    write(file, "x")
    # A picture of 3 by 2 red pixels
    write(picture, base64decode("iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR4nGP4z8AAQQxwFgBB0gX7h/C5SAAAAABJRU5ErkJggg=="))
    if windows_
      ps(code) = run(pipeline(`powershell -NoProfile -STA -Command $code`, stdout=devnull))
      ps("Set-Clipboard -LiteralPath '$file'")
      @test clipboard_files() == [file]
      ps("Add-Type -AssemblyName System.Windows.Forms, System.Drawing; [Windows.Forms.Clipboard]::SetImage([Drawing.Image]::FromFile('$picture'))")
      kind, data = clipboard_picture()
      @test kind in ("png", "bmp") && isempty(clipboard_files())
      if kind == "bmp"
        # The first pixel is where the file says, as blue, green and red
        start = reinterpret(UInt32, data[11:14])[1]
        @test data[1:2] == b"BM" && reinterpret(UInt32, data[3:6])[1] == length(data) && data[start .+ (1:3)] == [0x00, 0x00, 0xff]
      end
    else
      open(io -> write(io, "file://", replace(file, " " => "%20", "é" => "%C3%A9"), "\r\n"), `xclip -selection clipboard -t text/uri-list -i`, "w")
      settle(() -> clipboard_files() == [file], 1.0)
      @test clipboard_files() == [file]
      open(io -> write(io, read(picture)), `xclip -selection clipboard -t image/png -i`, "w")
      settle(() -> clipboard_picture() !== nothing, 1.0)
      @test clipboard_picture() == ("png", read(picture)) && isempty(clipboard_files())
    end
    # A picture that this program copies, for another program
    red = read(picture)
    @test clipboard_picture!(red) && clipboard_picture() == ("png", red) && clipboard() == "" && isempty(clipboard_files())
    @test !clipboard_picture!(UInt8[])
    if windows_
      # Windows' own programs get it as a bitmap
      code = "Add-Type -AssemblyName System.Windows.Forms, System.Drawing; \$i = [Windows.Forms.Clipboard]::GetImage(); \"\$(\$i.Width) \$(\$i.Height) \$(\$i.GetPixel(1, 1).ToArgb())\""
      @test split(read(`powershell -NoProfile -STA -Command $code`, String)) == ["3", "2", "-65536"]
    else
      # `name` of it as another program gets it, while this one runs its loop
      got(name) = begin
        out = Pipe()
        p = run(pipeline(`xclip -selection clipboard -t $name -o`, stdout=out), wait=false)
        close(out.in)
        bytes = @async read(out)
        settle(() -> (yield(); istaskdone(bytes)), 10.0)
        fetch(bytes)
      end
      @test got("image/png") == red
      @test split(String(got("TARGETS"))) == ["TARGETS", "image/png"]
      # One that X can't send at once goes in parts
      big = [red; rand(UInt8, 20_000_000)]
      @test clipboard_picture!(big) && got("image/png") == big
      clipboard!("é" ^ 9_000_000)
      @test got("UTF8_STRING") == codeunits("é" ^ 9_000_000)
    end
  end
  clipboard!(before)
end

@testset "a held pointer" begin
  move!(w, 200, 150); settle()
  lock_cursor!(w, true); settle()
  start = w.mouse
  nudge(dx, dy) = windows_ ? send(mouse_input(0x1, dx, dy)) :
    (@ccall("libXtst.so.6".XTestFakeRelativeMotionEvent(X.s!().display::Ptr{Cvoid}, dx::Cint, dy::Cint, 0::Culong)::Cint); flush_())
  for _ in 1:40
    nudge(30, 0)
    settle(() -> false, 0.02)
  end
  @test w.mouse[1] > start[1] + 400px     # past the window's edge, and maybe the screen's
  @test isapprox(w.mouse[2].value, start[2].value, atol=1)
  lock_cursor!(w, false); settle()
  @test 0px <= w.mouse[1] <= w.size[1]
end

@testset "cursors" begin
  for shape in (:arrow, :ibeam, :hand, :crosshair, :ew_resize, :ns_resize, :nwse_resize, :nesw_resize, :resize_all, :not_allowed)
    c = Cursor(shape)
    @test c.handle !== nothing && c.handle != C_NULL
    w.cursor = c
  end
  w.cursor = Cursor(fill(RGBA{N0f8}(1, 0, 0, 1), 16, 16), Vec2{px}(8px, 8px))
  @test w.cursor.handle !== nothing
  w.cursor = Cursor(:arrow)
end

@testset "another window takes the keyboard, and gives it back" begin
  key!(:shift, true); settle()
  other = Window(title="Other", size=Vec2{px}(200px, 150px), position=Vec2{px}(700px, 90px))
  e = after(() -> (b.show!(other); b.redraw(other); front!(other)), () -> (:focus, false) in heard && b.is_focused(other), 2.0)
  @test b.is_focused(other) && !b.is_focused(w)
  @test (:release, Keys.shft) in e || !(Keys.shft in w.keys)
  key!(:shift, false); settle()
  b.shut!(other)
  @test settle(() -> b.is_focused(w), 2.0) || (front!(w); settle(() -> b.is_focused(w), 2.0))
end

"Leave the window with nothing to do, as the loop does when it has drawn it"
rest!() = (settle(); empty!(MiniFB.stale); MiniFB.woken[] = false; nothing)

@testset "a wake from another thread ends the wait" begin
  for _ in 1:3
    rest!()
    started = time()
    t = Threads.@spawn (Libc.systemsleep(0.05); MiniFB.wake!())
    b.wait_events(3.0)
    @test time() - started < 1
    wait(t)
  end
end

# A graphics driver gets a message from X after each frame. When that ended the wait, each frame brought on the next.
windows_ || @testset "a message that isn't news for the window doesn't end the wait" begin
  rest!()
  id = Shared.native(w).system.id
  X.send_message(id, id, "_MINIFB_NOTHING", [0, 0, 0, 0, 0])
  flush_()
  started = time()
  b.wait_events(0.3)
  @test time() - started >= 0.29
  # A key still ends it
  rest!()
  tap!(:a)
  started = time()
  b.wait_events(3.0)
  @test time() - started < 1
  settle()
end

@testset "it closes when asked, unless the window says no" begin
  says = Ref(false)
  MiniFB.on_closing!(w, () -> says[])
  ask() = windows_ ? @ccall("user32".PostMessageW(w.handle::Ptr{Cvoid}, 0x0010::UInt32, 0::UInt, 0::Int)::Cint) :
                     X.send_message(Shared.native(w).system.id, Shared.native(w).system.id, "WM_PROTOCOLS", [X.atom("WM_DELETE_WINDOW"), 0])
  ask(); settle()
  @test !b.should_close(w)
  says[] = true
  ask()
  @test settle(() -> b.should_close(w), 1.0)
  b.shut!(w)
  @test !isopen(w) && isempty(Shared.natives)
end

windows_ || @testset "a file's address, as a drag gives it" begin
  @test X.unescape_url("/home/a/My%20Page.md") == "/home/a/My Page.md"
  @test X.unescape_url("host/tmp/100%25.md") == "/tmp/100%.md"
  @test X.unescape_url("/tmp/%C3%A9%") == "/tmp/é%"
end

@testset "the schedule of an animation" begin
  p = 1 / 60
  Shared.due[] = 0.0
  t = 100.0
  @test Shared.next_frame!(t, p) == t             # the first frame starts at once
  starts = Float64[]
  for _ in 1:60
    at = Shared.next_frame!(t + 0.007, p)
    push!(starts, at)
    t = at + 0.003                               # each wait ends 3 ms late
  end
  @test all(d -> isapprox(d, p, atol=1e-9), diff(starts))
  t = Shared.due[] + 0.040                        # a frame that took 40 ms: the next starts now, and it's not a burst
  @test Shared.next_frame!(t, p) == t
  @test Shared.next_frame!(t + 0.002, p) ≈ t + p
  # The schedule goes to the screen's beat, a little at a time
  foreach(_ -> Shared.next_frame!(Shared.due[] + 0.001, p, 50.005), 1:40)
  @test abs(rem(Shared.due[] - 50.005, p, RoundNearest)) < 1e-4
end
