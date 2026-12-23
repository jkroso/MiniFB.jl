# Tests for drawing a window with Skia. The window isn't put on the screen.
# Run it with `julia --project=. skia_test.jl`.
@use Test: @test, @testset
@use "./main" Window
@use "./skia" => SK
@use "./skia" drawing drop_buffer! invalidate_surface! rounded_rectangle rectangle text
@use Skia
@use "github.com/jkroso/Font.jl/units" px
@use GeometryBasics: Vec2
@use Colors: ARGB32, RGB
@use Base64: base64decode

const w = Window(title="skia test", size=Vec2{px}(400px, 300px))

"Draw `w` filled with orange, and return its picture and the place of its pixels in memory"
picture() = begin
  image = drawing(w) do canvas, size
    Skia.sk_canvas_clear(canvas, 0xffff8000)   # orange, as 0xAARRGGBB
  end
  image, pointer(parent(parent(parent(image))))
end

@testset "a window that grows a little at a time keeps its buffer" begin
  places = Set{Ptr{UInt32}}()
  for i in 1:30
    w.size = Vec2{px}(px(400 + i), px(300 + i))
    image, place = picture()
    push!(places, place)
    scale = w.screen.content_scale
    @test size(image) == (round(Int, (300 + i)scale[2]), round(Int, (400 + i)scale[1]))
    @test image[end, end] == reinterpret(ARGB32, 0xffff8000)
  end
  # 30 sizes, up to 18% more pixels than the first, and its buffer has room for 25% more
  @test length(places) == 1
end

@testset "a window that becomes much smaller gives the memory back" begin
  _, before = picture()
  w.size = Vec2{px}(200px, 150px)
  image, after = picture()
  @test after != before
  @test image[1, 1] == reinterpret(ARGB32, 0xffff8000)
  drop_buffer!(w)
end

# A PNG of 2×2 pixels of #F38020 with the Display P3 colour profile, as an
# iPhone saves a photo. In P3 the numbers of its pixels are (228,134,59).
const P3_ORANGE = base64decode("iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAABY2lDQ1BrQ0dDb2xvclNwYWNlRGlzcGxheVAzAAAokX2QsUvDUBDGv1aloHUQHRwcMolDlJIKuji0FURxCFXB6pS+pqmQxkeSIgU3/4GC/4EKzm4Whzo6OAiik+jm5KTgouV5L4mkInqP435877vjOCA5bnBu9wOoO75bXMorm6UtJfWMBL0gDObxnK6vSv6uP+P9PvTeTstZv///jcGK6TGqn5QZxl0fSKjE+p7PJe8Tj7m0FHFLshXyieRyyOeBZ71YIL4mVljNqBC/EKvlHt3q4brdYNEOcvu06WysyTmUE1jEDjxw2DDQhAId2T/8s4G/gF1yN+FSn4UafOrJkSInmMTLcMAwA5VYQ4ZSk3eO7ncX3U+NtYMnYKEjhLiItZUOcDZHJ2vH2tQ8MDIEXLW54RqB1EeZrFaB11NguASM3lDPtlfNauH26Tww8CjE2ySQOgS6LSE+joToHlPzA3DpfAEDp2ITpJYOWwAAAARjSUNQDA0AAW4D4+8AAAA4ZVhJZk1NACoAAAAIAAGHaQAEAAAAAQAAABoAAAAAAAKgAgAEAAAAAQAAAAKgAwAEAAAAAQAAAAIAAAAAztCekAAAABNJREFUCB1jfNJmzcDAwATEQAAAFI8Bqa3DfC0AAAAASUVORK5CYII=")

@testset "a picture with a colour profile of its own is drawn in sRGB" begin
  data = Skia.sk_data_new_with_copy(pointer(P3_ORANGE), Csize_t(length(P3_ORANGE)))
  image = Skia.sk_image_new_from_encoded(data)
  Skia.sk_data_unref(data)
  whole = Ref(Skia.sk_rect_t(0f0, 0f0, 2f0, 2f0))
  sampling = Ref(Skia.sk_sampling_options_t(0, false, Skia.sk_cubic_resampler_t(0f0, 0f0), Skia.SK_FILTER_MODE_NEAREST, Skia.SK_MIPMAP_MODE_NONE))
  out = drawing((2, 2); scale=(1.0, 1.0)) do canvas, size
    paint = Skia.sk_paint_new()
    Skia.sk_canvas_draw_image_rect(canvas, image, whole, whole, sampling, paint, Skia.SRC_RECT_CONSTRAINT_FAST)
    Skia.sk_paint_delete(paint)
  end
  Skia.sk_image_unref(image)
  v = reinterpret(UInt32, out[1, 1])
  # Copied as they are, the numbers would be (228,134,59), and the photo would look dull
  @test all(abs.(Int.((v >> 16 & 0xff, v >> 8 & 0xff, v & 0xff)) .- (243, 128, 32)) .<= 1)
end

@testset "rounded_rectangle and text draw cleanly without leaking blobs" begin
  f = SK.SkiaFont(Skia.getDefaultFont(), 16px)
  out = drawing((120, 60); scale=(1.0, 1.0)) do canvas, size
    Skia.sk_canvas_clear(canvas, 0xffffffff)
    rounded_rectangle(canvas, 4, 4, 112, 52, 8; background=RGB(0.95, 0.95, 0.95), color=RGB(0.2, 0.2, 0.2), stroke_width=2)
    rounded_rectangle(canvas, 10, 10, 20, 20, 0; background=RGB(0.1, 0.4, 0.9))
    for i in 1:100
      text(canvas, (40, 36), f, RGB(0.0, 0.0, 0.0), "Hello $i")
    end
  end
  # Square fill at (15, 15) is blue, rounded interior at (110, 50) is light grey, text area has dark pixels
  px_blue = reinterpret(UInt32, out[16, 16])
  @test (px_blue & 0xff) > 200 && ((px_blue >> 16) & 0xff) < 50
  @test any(c -> ((reinterpret(UInt32, c) >> 16) & 0xff) < 80, out[20:42, 40:100])
end

@testset "font_hinting changes only the fonts made after it's set" begin
  made() = SK.SkiaFont(Skia.getDefaultFont(), 16px)
  # The pixels of some words, which are the same when the hinting is
  drawn(f) = copy(drawing((120, 30); scale=(1.0, 1.0)) do canvas, size
    Skia.sk_canvas_clear(canvas, 0xffffffff)
    text(canvas, (4, 20), f, RGB(0.0, 0.0, 0.0), "Hamburgefons")
  end)
  ink(image) = sum(c -> 255 - Int((reinterpret(UInt32, c) >> 16) & 0xff), image)
  usual = made()
  SK.font_hinting[] = Skia.SK_FONT_HINTING_NONE
  light = made()
  SK.font_hinting[] = nothing
  @test drawn(made()) == drawn(usual)
  Sys.isapple() && @test ink(drawn(light)) < ink(drawn(usual))
end

@testset "CPU retained buffer dirty-rect and scroll-blit match full redraw" begin
  w2 = Window(title="dirty test", size=Vec2{px}(200px, 160px))
  calls = Ref(0)
  draw_scene(canvas, size, offset, accent) = begin
    calls[] += 1
    Skia.sk_canvas_clear(canvas, 0xffffffff)
    for k in 0:12
      y = k * 20 - offset
      col = iseven(k) ? RGB(0.15, 0.35, 0.85) : RGB(0.85, 0.25, 0.2)
      rectangle(canvas, 10, y, 140, 14, background=col)
    end
    rectangle(canvas, 160, 10, 20, 20, background=accent)
  end
  # Initial full paint
  img0 = drawing(w2) do c, s
    draw_scene(c, s, 0, RGB(0.1, 0.8, 0.2))
  end
  @test calls[] == 1
  # Empty dirty skips Skia callback and preserves retained buffer
  img_idle = drawing(w2; dirty=NTuple{4,Float64}[]) do c, s
    draw_scene(c, s, 0, RGB(0.9, 0.1, 0.9))
  end
  @test calls[] == 1
  @test img_idle == img0
  # Partial dirty repaints only the accent box and matches full redraw
  img_dirty = copy(drawing(w2; dirty=[(158.0, 8.0, 24.0, 24.0)]) do c, s
    draw_scene(c, s, 0, RGB(0.9, 0.6, 0.0))
  end)
  @test calls[] == 2
  invalidate_surface!(w2)
  img_full_accent = copy(drawing(w2) do c, s
    draw_scene(c, s, 0, RGB(0.9, 0.6, 0.0))
  end)
  @test img_dirty == img_full_accent
  # Scroll-blit down by 20px (content shifts up by dy = -20) + exposed strip at bottom
  img_scroll = copy(drawing(w2; dirty=[(0.0, 140.0, 155.0, 20.0)], scroll_blit=(0.0, 0.0, 155.0, 160.0, 0.0, -20.0)) do c, s
    draw_scene(c, s, 20, RGB(0.9, 0.6, 0.0))
  end)
  invalidate_surface!(w2)
  img_full_scroll = copy(drawing(w2) do c, s
    draw_scene(c, s, 20, RGB(0.9, 0.6, 0.0))
  end)
  @test img_scroll == img_full_scroll
  drop_buffer!(w2)
end
