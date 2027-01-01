// ObjC++ Metal-Skia bridge for MiniFB.jl on macOS.
// Owns the shared MTLDevice, MTLCommandQueue, Skia GrDirectContexts,
// per-window CAMetalLayer + retained SkSurface, offscreen surfaces,
// zero-copy MTLTexture -> SkImage wrapping, and GPU resource cache controls.
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>

#include "include/core/SkAlphaType.h"
#include "include/core/SkBlendMode.h"
#include "include/core/SkCanvas.h"
#include "include/core/SkColorSpace.h"
#include "include/core/SkColorType.h"
#include "include/core/SkImage.h"
#include "include/core/SkImageInfo.h"
#include "include/core/SkMatrix.h"
#include "include/core/SkPaint.h"
#include "include/core/SkPixmap.h"
#include "include/core/SkRect.h"
#include "include/core/SkSamplingOptions.h"
#include "include/core/SkSurface.h"
#include "include/gpu/ganesh/GrBackendSurface.h"
#include "include/gpu/ganesh/GrDirectContext.h"
#include "include/gpu/ganesh/SkImageGanesh.h"
#include "include/gpu/ganesh/SkSurfaceGanesh.h"
#include "include/gpu/ganesh/mtl/GrMtlBackendContext.h"
#include "include/gpu/ganesh/mtl/GrMtlBackendSurface.h"
#include "include/gpu/ganesh/mtl/GrMtlDirectContext.h"

namespace {

struct MetalRuntime {
  id<MTLDevice> device = nil;
  id<MTLCommandQueue> queue = nil;
  sk_sp<GrDirectContext> window_ctx;
  sk_sp<GrDirectContext> offscreen_ctx;
  std::atomic<GrDirectContext *> offscreen_ctx_raw{nullptr};
  std::recursive_mutex offscreen_mu;

  MetalRuntime() {
    @autoreleasepool {
      device = MTLCreateSystemDefaultDevice();
      if (device) {
        queue = [device newCommandQueue];
      }
    }
  }

  sk_sp<GrDirectContext> make_context() {
    if (!device || !queue) return nullptr;
    GrMtlBackendContext backend;
    backend.fDevice.retain((__bridge const void *)device);
    backend.fQueue.retain((__bridge const void *)queue);
    return GrDirectContexts::MakeMetal(backend);
  }

  GrDirectContext *window_context() {
    if (!window_ctx) {
      window_ctx = make_context();
    }
    return window_ctx.get();
  }

  GrDirectContext *offscreen_context_locked() {
    if (!offscreen_ctx) {
      offscreen_ctx = make_context();
      offscreen_ctx_raw.store(offscreen_ctx.get(), std::memory_order_release);
    }
    return offscreen_ctx.get();
  }

  GrDirectContext *offscreen_context() {
    std::lock_guard<std::recursive_mutex> guard(offscreen_mu);
    return offscreen_context_locked();
  }

  std::unique_lock<std::recursive_mutex> lock_if_offscreen(GrDirectContext *ctx) {
    if (ctx && ctx == offscreen_ctx_raw.load(std::memory_order_acquire)) {
      return std::unique_lock<std::recursive_mutex>(offscreen_mu);
    }
    return {};
  }
};

// Intentionally leaked singleton to avoid static destructor ordering issues
// against Metal/ObjC runtime teardown on process exit.
MetalRuntime &runtime() {
  static MetalRuntime *rt = new MetalRuntime();
  return *rt;
}

sk_sp<SkSurface> make_retained_surface(GrDirectContext *ctx, int w, int h) {
  if (!ctx || w <= 0 || h <= 0) return nullptr;
  auto info = SkImageInfo::Make(w, h, kBGRA_8888_SkColorType, kPremul_SkAlphaType,
                                SkColorSpace::MakeSRGB());
  return SkSurfaces::RenderTarget(ctx, skgpu::Budgeted::kNo, info, 1,
                                  kTopLeft_GrSurfaceOrigin, nullptr);
}

}  // namespace

struct MetalWindow {
  __weak NSView *view = nil;
  CAMetalLayer *layer = nil;
  sk_sp<SkSurface> retained;
  int width = 0;
  int height = 0;
  bool rest_filled = false;   // the layer's own colour is that of the frame in `retained`
};

struct OffscreenSurface {
  bool use_window_ctx = false;
  sk_sp<SkSurface> surface;
  SkImageInfo info;
};

// ---------------------------------------------------------------------------
// Shared Metal runtime accessors
// ---------------------------------------------------------------------------

extern "C" void *minifb_metal_device() {
  @autoreleasepool {
    return (__bridge void *)runtime().device;
  }
}

extern "C" void *minifb_metal_queue() {
  @autoreleasepool {
    return (__bridge void *)runtime().queue;
  }
}

extern "C" GrDirectContext *minifb_metal_window_context() {
  @autoreleasepool {
    return runtime().window_context();
  }
}

extern "C" GrDirectContext *minifb_metal_offscreen_context() {
  @autoreleasepool {
    return runtime().offscreen_context();
  }
}

// ---------------------------------------------------------------------------
// Window lifecycle
// ---------------------------------------------------------------------------

namespace {

void match_scale(MetalWindow *mw) {
  NSView *view = mw->view;
  const CGFloat scale = view.window ? view.window.backingScaleFactor : 0;
  if (scale > 0) mw->layer.contentsScale = scale;
}

}  // namespace

extern "C" bool minifb_metal_window_read_pixel(MetalWindow *mw, int x, int y, uint8_t out_rgba[4]);

extern "C" MetalWindow *minifb_metal_window_create(void *nswindow_ptr, int w, int h) {
  @autoreleasepool {
    if (!nswindow_ptr || w <= 0 || h <= 0) return nullptr;
    auto &rt = runtime();
    GrDirectContext *ctx = rt.window_context();
    if (!rt.device || !rt.queue || !ctx) return nullptr;

    NSWindow *window = (__bridge NSWindow *)nswindow_ptr;
    NSView *view = [window contentView];
    if (!view) return nullptr;

    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = rt.device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (cs) {
      layer.colorspace = cs;
      CGColorSpaceRelease(cs);
    }
    layer.displaySyncEnabled = YES;
    layer.framebufferOnly = YES;
    layer.opaque = YES;
    // By default a layer stretches its last frame over a new size until the next frame comes
    layer.contentsGravity = kCAGravityTopLeft;
    layer.drawableSize = CGSizeMake(w, h);
    CGFloat scale = window.backingScaleFactor;
    if (scale > 0) layer.contentsScale = scale;

    auto retained = make_retained_surface(ctx, w, h);
    if (!retained) return nullptr;

    // Setting layer before wantsLayer makes view a layer-hosting NSView.
    view.layer = layer;
    view.wantsLayer = YES;

    auto mw = std::make_unique<MetalWindow>();
    mw->view = view;
    mw->layer = layer;
    mw->retained = std::move(retained);
    mw->width = w;
    mw->height = h;
    return mw.release();
  }
}

extern "C" bool minifb_metal_window_resize(MetalWindow *mw, int w, int h) {
  @autoreleasepool {
    if (!mw || !mw->layer || w <= 0 || h <= 0) return false;
    GrDirectContext *ctx = runtime().window_context();
    if (!ctx) return false;

    if (mw->width == w && mw->height == h && mw->retained) {
      mw->layer.drawableSize = CGSizeMake(w, h);
      match_scale(mw);
      return true;
    }

    auto next = make_retained_surface(ctx, w, h);
    if (!next) return false;

    mw->layer.drawableSize = CGSizeMake(w, h);
    match_scale(mw);
    mw->retained = std::move(next);
    mw->width = w;
    mw->height = h;
    return true;
  }
}

extern "C" void minifb_metal_window_set_opaque(MetalWindow *mw, bool opaque) {
  @autoreleasepool {
    if (!mw || !mw->layer) return;
    mw->layer.opaque = opaque ? YES : NO;
    // A see-through window shows what's behind it, and not the colour from `fill_rest`
    if (!opaque) mw->layer.backgroundColor = nil;
    mw->rest_filled = false;
  }
}

// A window that got bigger shows its last frame at its top left until the next one comes. Give
// the rest of it the colour of that frame's bottom right corner. Call it between two frames.
extern "C" void minifb_metal_window_fill_rest(MetalWindow *mw) {
  @autoreleasepool {
    if (!mw || !mw->layer || !mw->layer.opaque || mw->rest_filled) return;
    uint8_t c[4];
    if (!minifb_metal_window_read_pixel(mw, mw->width - 1, mw->height - 1, c)) return;
    CGColorRef colour = CGColorCreateSRGB(c[0] / 255.0, c[1] / 255.0, c[2] / 255.0, 1);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];   // otherwise the colour fades in
    mw->layer.backgroundColor = colour;
    [CATransaction commit];
    CGColorRelease(colour);
    mw->rest_filled = true;
  }
}

extern "C" void minifb_metal_window_set_presents_with_transaction(MetalWindow *mw, bool on) {
  @autoreleasepool {
    if (!mw || !mw->layer) return;
    mw->layer.presentsWithTransaction = on ? YES : NO;
  }
}

extern "C" SkSurface *minifb_metal_window_retained_surface(MetalWindow *mw) {
  @autoreleasepool {
    return mw ? mw->retained.get() : nullptr;
  }
}

extern "C" bool minifb_metal_window_present(MetalWindow *mw) {
  @autoreleasepool {
    if (!mw || !mw->layer || !mw->retained) return false;
    auto &rt = runtime();
    GrDirectContext *ctx = rt.window_context();
    if (!ctx || !rt.queue) return false;

    mw->rest_filled = false;
    id<CAMetalDrawable> drawable = [mw->layer nextDrawable];
    if (!drawable) return false;
    id<MTLTexture> tex = drawable.texture;
    if (!tex) return false;

    int dw = static_cast<int>(tex.width);
    int dh = static_cast<int>(tex.height);
    if (dw <= 0 || dh <= 0) return false;

    GrMtlTextureInfo tex_info;
    tex_info.fTexture.retain((__bridge const void *)tex);
    auto target = GrBackendRenderTargets::MakeMtl(dw, dh, tex_info);
    auto dst = SkSurfaces::WrapBackendRenderTarget(
        ctx, target, kTopLeft_GrSurfaceOrigin,
        kBGRA_8888_SkColorType, SkColorSpace::MakeSRGB(), nullptr);
    if (!dst) return false;

    auto snap = mw->retained->makeImageSnapshot();
    if (!snap) return false;

    SkPaint paint;
    paint.setBlendMode(SkBlendMode::kSrc);
    if (dw == mw->width && dh == mw->height) {
      dst->getCanvas()->drawImage(snap, 0, 0, SkSamplingOptions(), &paint);
    } else {
      dst->getCanvas()->drawImageRect(
          snap,
          SkRect::MakeIWH(mw->width, mw->height),
          SkRect::MakeIWH(dw, dh),
          SkSamplingOptions(SkFilterMode::kLinear),
          &paint,
          SkCanvas::kFast_SrcRectConstraint);
    }

    snap.reset();
    dst.reset();

    ctx->flush();
    if (!ctx->submit(GrSyncCpu::kNo)) return false;

    id<MTLCommandBuffer> cb = [rt.queue commandBuffer];
    if (!cb) return false;
    if (mw->layer.presentsWithTransaction) {
      [cb commit];
      [cb waitUntilScheduled];
      [drawable present];
    } else {
      [cb presentDrawable:drawable];
      [cb commit];
    }
    return true;
  }
}

extern "C" bool minifb_metal_window_present_pixels(
    MetalWindow *mw, const void *pixels, int src_w, int src_h, bool is_bgra, bool by_column) {
  @autoreleasepool {
    if (!mw || !mw->retained || !pixels || src_w <= 0 || src_h <= 0) return false;

    // An RGBA colour isn't multiplied by its alpha yet. An opaque window has nothing behind it
    // to show through, so it ignores the alpha, as OpenGL does. Otherwise the colour goes dark.
    SkColorType ct = is_bgra ? kBGRA_8888_SkColorType
                   : mw->layer.opaque ? kRGB_888x_SkColorType : kRGBA_8888_SkColorType;
    SkAlphaType at = is_bgra ? kPremul_SkAlphaType
                   : mw->layer.opaque ? kOpaque_SkAlphaType : kUnpremul_SkAlphaType;
    // Julia keeps a matrix column by column, so to Skia it's a picture that lies on its side.
    // The graphics card turns it, since moving each pixel with the CPU is slow.
    const int pic_w = by_column ? src_h : src_w;
    const int pic_h = by_column ? src_w : src_h;
    auto src_info = SkImageInfo::Make(pic_w, pic_h, ct, at, SkColorSpace::MakeSRGB());
    SkPixmap pixmap(src_info, pixels, static_cast<size_t>(pic_w) * 4);

    if (!by_column && src_w == mw->width && src_h == mw->height) {
      mw->retained->writePixels(pixmap, 0, 0);
    } else {
      auto *ctx = runtime().window_context();
      auto img = SkImages::RasterFromPixmap(pixmap, nullptr, nullptr);
      if (!ctx || !img) return false;
      SkPaint paint;
      paint.setBlendMode(SkBlendMode::kSrc);
      SkCanvas *canvas = mw->retained->getCanvas();
      canvas->save();
      canvas->setMatrix(by_column ? SkMatrix::MakeAll(0, 1, 0, 1, 0, 0, 0, 0, 1) : SkMatrix::I());
      canvas->drawImageRect(
          img,
          SkRect::MakeIWH(pic_w, pic_h),
          by_column ? SkRect::MakeIWH(mw->height, mw->width) : SkRect::MakeIWH(mw->width, mw->height),
          SkSamplingOptions(SkFilterMode::kNearest),
          &paint,
          SkCanvas::kFast_SrcRectConstraint);
      canvas->restore();
      // `img` doesn't copy the pixels, so Skia has to read them before the caller can change them
      ctx->flush(mw->retained.get());
    }

    return minifb_metal_window_present(mw);
  }
}

extern "C" bool minifb_metal_window_read_pixel(MetalWindow *mw, int x, int y, uint8_t out_rgba[4]) {
  @autoreleasepool {
    if (!mw || !mw->retained || !out_rgba) return false;
    if (x < 0 || y < 0 || x >= mw->width || y >= mw->height) return false;
    auto dst_info = SkImageInfo::Make(1, 1, kRGBA_8888_SkColorType, kUnpremul_SkAlphaType,
                                      SkColorSpace::MakeSRGB());
    return mw->retained->readPixels(dst_info, out_rgba, 4, x, y);
  }
}

extern "C" void minifb_metal_window_destroy(MetalWindow *mw) {
  @autoreleasepool {
    if (!mw) return;
    mw->retained.reset();
    NSView *view = mw->view;
    if (view && view.layer == mw->layer) {
      view.layer = nil;
    }
    mw->layer = nil;
    delete mw;
  }
}

// ---------------------------------------------------------------------------
// Zero-copy MTLTexture -> SkImage wrapping
// ---------------------------------------------------------------------------

extern "C" SkImage *minifb_metal_wrap_texture(
    GrDirectContext *ctx, void *mtl_texture, int w, int h, bool srgb, bool is_bgra) {
  @autoreleasepool {
    if (!ctx || !mtl_texture || w <= 0 || h <= 0) return nullptr;
    auto lock = runtime().lock_if_offscreen(ctx);
    GrMtlTextureInfo info;
    info.fTexture.retain(mtl_texture);
    auto backend_tex = GrBackendTextures::MakeMtl(w, h, skgpu::Mipmapped::kNo, info);
    if (!backend_tex.isValid()) return nullptr;
    SkColorType ct = is_bgra ? kBGRA_8888_SkColorType : kRGBA_8888_SkColorType;
    sk_sp<SkColorSpace> cs = srgb ? SkColorSpace::MakeSRGB() : nullptr;
    auto img = SkImages::BorrowTextureFrom(
        ctx, backend_tex, kTopLeft_GrSurfaceOrigin, ct, kPremul_SkAlphaType, std::move(cs));
    return img.release();
  }
}

// ---------------------------------------------------------------------------
// Offscreen surfaces
// ---------------------------------------------------------------------------

extern "C" OffscreenSurface *minifb_metal_offscreen_create(
    int w, int h, bool srgb, bool use_window_ctx) {
  @autoreleasepool {
    if (w <= 0 || h <= 0) return nullptr;
    auto &rt = runtime();
    std::unique_lock<std::recursive_mutex> lock;
    GrDirectContext *ctx = nullptr;
    if (use_window_ctx) {
      ctx = rt.window_context();
    } else {
      lock = std::unique_lock<std::recursive_mutex>(rt.offscreen_mu);
      ctx = rt.offscreen_context_locked();
    }
    if (!ctx) return nullptr;
    sk_sp<SkColorSpace> cs = srgb ? SkColorSpace::MakeSRGB() : nullptr;
    auto info = SkImageInfo::Make(w, h, kRGBA_8888_SkColorType, kPremul_SkAlphaType, std::move(cs));
    auto surface = SkSurfaces::RenderTarget(
        ctx, skgpu::Budgeted::kNo, info, 1, kTopLeft_GrSurfaceOrigin, nullptr);
    if (!surface) return nullptr;
    return new OffscreenSurface{use_window_ctx, std::move(surface), info};
  }
}

extern "C" SkSurface *minifb_metal_offscreen_surface(OffscreenSurface *s) {
  @autoreleasepool {
    if (!s) return nullptr;
    std::unique_lock<std::recursive_mutex> lock;
    if (!s->use_window_ctx) lock = std::unique_lock<std::recursive_mutex>(runtime().offscreen_mu);
    return s->surface.get();
  }
}

extern "C" SkCanvas *minifb_metal_offscreen_canvas(OffscreenSurface *s) {
  @autoreleasepool {
    if (!s) return nullptr;
    std::unique_lock<std::recursive_mutex> lock;
    if (!s->use_window_ctx) lock = std::unique_lock<std::recursive_mutex>(runtime().offscreen_mu);
    return s->surface ? s->surface->getCanvas() : nullptr;
  }
}

extern "C" bool minifb_metal_offscreen_read(
    OffscreenSurface *s, void *rgba, size_t bytes, bool premul) {
  @autoreleasepool {
    if (!s || !rgba) return false;
    std::unique_lock<std::recursive_mutex> lock;
    if (!s->use_window_ctx) lock = std::unique_lock<std::recursive_mutex>(runtime().offscreen_mu);
    if (!s->surface) return false;
    SkAlphaType at = premul ? kPremul_SkAlphaType : kUnpremul_SkAlphaType;
    auto dst_info = s->info.makeAlphaType(at);
    if (bytes < dst_info.computeMinByteSize()) return false;
    return s->surface->readPixels(dst_info, rgba, dst_info.minRowBytes(), 0, 0);
  }
}

extern "C" void minifb_metal_offscreen_destroy(OffscreenSurface *s) {
  @autoreleasepool {
    if (!s) return;
    std::unique_lock<std::recursive_mutex> lock;
    if (!s->use_window_ctx) lock = std::unique_lock<std::recursive_mutex>(runtime().offscreen_mu);
    delete s;
  }
}

// ---------------------------------------------------------------------------
// Direct C++ GPU resource cache controls
// ---------------------------------------------------------------------------

extern "C" void minifb_metal_set_cache_limit(GrDirectContext *ctx, size_t bytes) {
  @autoreleasepool {
    if (!ctx) return;
    auto lock = runtime().lock_if_offscreen(ctx);
    ctx->setResourceCacheLimit(bytes);
  }
}

extern "C" size_t minifb_metal_get_cache_limit(GrDirectContext *ctx) {
  @autoreleasepool {
    if (!ctx) return 0;
    auto lock = runtime().lock_if_offscreen(ctx);
    return ctx->getResourceCacheLimit();
  }
}

extern "C" void minifb_metal_get_cache_usage(
    GrDirectContext *ctx, int *count, size_t *bytes, size_t *purgeable) {
  @autoreleasepool {
    if (!ctx) {
      if (count) *count = 0;
      if (bytes) *bytes = 0;
      if (purgeable) *purgeable = 0;
      return;
    }
    auto lock = runtime().lock_if_offscreen(ctx);
    ctx->getResourceCacheUsage(count, bytes);
    if (purgeable) *purgeable = ctx->getResourceCachePurgeableBytes();
  }
}

extern "C" void minifb_metal_purge_unlocked(GrDirectContext *ctx, bool scratch_only) {
  @autoreleasepool {
    if (!ctx) return;
    auto lock = runtime().lock_if_offscreen(ctx);
    ctx->purgeUnlockedResources(
        scratch_only ? GrPurgeResourceOptions::kScratchResourcesOnly
                     : GrPurgeResourceOptions::kAllResources);
  }
}

extern "C" void minifb_metal_deferred_cleanup(
    GrDirectContext *ctx, int64_t unused_ms, bool scratch_only) {
  @autoreleasepool {
    if (!ctx) return;
    auto lock = runtime().lock_if_offscreen(ctx);
    ctx->performDeferredCleanup(
        std::chrono::milliseconds(unused_ms),
        scratch_only ? GrPurgeResourceOptions::kScratchResourcesOnly
                     : GrPurgeResourceOptions::kAllResources);
  }
}
