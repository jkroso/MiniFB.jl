// Native macOS AppKit window & event shell for MiniFB.jl.
// Compiled alongside metal_bridge.mm into libminifb_skia_metal.dylib.
// Zero Julia callbacks during AppKit event dispatch: all events are pushed into
// a mutex-protected queue drained safely by Julia after wait_events returns.
#define GL_SILENCE_DEPRECATION
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/CADisplayLink.h>
#import <QuartzCore/CAMetalLayer.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#include <IOKit/hidsystem/IOLLEvent.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <vector>

// ---------------------------------------------------------------------------
// Plain-C ABI types (must match Julia struct layouts byte-for-byte)
// ---------------------------------------------------------------------------

enum MacEventKind : int32_t {
  MAC_EVT_KEY           = 1,
  MAC_EVT_TYPED         = 2,
  MAC_EVT_MOUSE_MOVE    = 3,
  MAC_EVT_MOUSE_BUTTON  = 4,
  MAC_EVT_MOUSE_LEAVE   = 5,
  MAC_EVT_SCROLL        = 6,
  MAC_EVT_PINCH         = 7,
  MAC_EVT_SWIPE         = 8,
  MAC_EVT_RESIZE        = 9,
  MAC_EVT_MOVE          = 10,
  MAC_EVT_SCALE         = 11,
  MAC_EVT_FOCUS         = 12,
  MAC_EVT_CLOSE_REQUEST = 13,
  MAC_EVT_FILE_DROP     = 14,
  MAC_EVT_DISPLAY_LINK  = 15,
  MAC_EVT_QUIT_REQUEST  = 16,
};

enum MacModMask : uint32_t {
  MAC_MOD_SHIFT    = 1u << 0,
  MAC_MOD_CTRL     = 1u << 1,
  MAC_MOD_OPT      = 1u << 2,
  MAC_MOD_CMD      = 1u << 3,
  MAC_MOD_CAPSLOCK = 1u << 4,
};

struct MacEvent {
  int32_t kind;
  uint32_t mods;
  void *window;
  int32_t a;
  int32_t b;
  double x;
  double y;
};

struct MacScreenInfo {
  double x;
  double y;
  double w;
  double h;
  double work_x;
  double work_y;
  double work_w;
  double work_h;
  float scale;
};

static_assert(sizeof(MacEvent) == 40, "MacEvent ABI size mismatch");
static_assert(sizeof(MacScreenInfo) == 72, "MacScreenInfo ABI size mismatch");

struct MacWindow;

extern "C" bool minifb_macos_init();
extern "C" void minifb_macos_wake();

// ---------------------------------------------------------------------------
// Forward declarations of Objective-C classes
// ---------------------------------------------------------------------------

@class MiniFBWindow;
@class MiniFBView;
@class MiniFBWindowDelegate;
@class MiniFBAppHelper;
@class MiniFBDisplayLinkTarget;

// ---------------------------------------------------------------------------
// Internal structures & global state
// ---------------------------------------------------------------------------

struct MacWindow {
  MiniFBWindow *window = nil;
  MiniFBView *view = nil;
  MiniFBWindowDelegate *delegate = nil;
  NSCursor *cursor = nil;
  void (*resize_cb)(void *, bool dragged) = nullptr;
  double ime_x = 0.0;
  double ime_y = 0.0;
  double ime_w = 0.0;
  double ime_h = 0.0;
  double cursor_x = 0.0;
  double cursor_y = 0.0;
  NSOpenGLContext *gl = nil;   // for a window that OpenGL draws, and nil for one that Metal draws
  bool lock_wanted = false;    // the app asked for the lock
  bool cursor_locked = false;  // the pointer is hidden and held, which only the window with the keyboard can do
  bool skip_move = false;      // grab_cursor moved the pointer, and the next move of the mouse can include that
  bool in_live_resize = false;
};

struct MacCursor {
  NSCursor *ns = nil;
};

namespace {

constexpr short kWakeEventSubtype = 0x4D46;  // 'MF'
constexpr AEEventClass kEvtClassCore = 'aevt';
constexpr AEEventID kEvtIDQuit = 'quit';

struct QueuedEvent {
  MacEvent evt;
  std::string text;
};

// Event queue (never hold g_event_mu across AppKit calls).
std::mutex g_event_mu;
std::deque<QueuedEvent> g_events;
bool g_display_link_queued = false;

// Global runtime state (main thread except atomics).
bool g_initialized = false;
bool g_finished_launching = false;
MiniFBAppHelper *g_app_helper = nil;
std::vector<MacWindow *> g_windows;

std::atomic<bool> g_left_cmd{false};
std::atomic<bool> g_right_cmd{false};
std::atomic<bool> g_animating{false};

// Display link state (main thread).
id g_ca_display_link = nil;  // CADisplayLink* on macOS 14+
MiniFBDisplayLinkTarget *g_dl_target = nil;
MacWindow *g_dl_window = nullptr;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
CVDisplayLinkRef g_cv_display_link = nullptr;
#pragma clang diagnostic pop

// Optional pluggable drag-and-drop callbacks.
using DragEnterCb = uint64_t (*)(void *nswindow, void *sender);
using DragDropCb = bool (*)(void *nswindow, void *sender);
DragEnterCb g_drag_enter_cb = nullptr;
DragDropCb g_drag_drop_cb = nullptr;

void push_event(const MacEvent &evt, std::string text = {}) {
  std::lock_guard<std::mutex> lock(g_event_mu);
  if (evt.kind == MAC_EVT_DISPLAY_LINK) {
    if (g_display_link_queued) return;
    g_display_link_queued = true;
  }
  g_events.push_back(QueuedEvent{evt, std::move(text)});
}

bool has_queued_events() {
  std::lock_guard<std::mutex> lock(g_event_mu);
  return !g_events.empty();
}

void purge_window_events(void *win) {
  std::lock_guard<std::mutex> lock(g_event_mu);
  auto it = g_events.begin();
  while (it != g_events.end()) {
    if (it->evt.window == win) {
      it = g_events.erase(it);
    } else {
      ++it;
    }
  }
}

uint32_t extract_mods(NSEventModifierFlags flags) {
  uint32_t m = 0;
  if (flags & NSEventModifierFlagShift) m |= MAC_MOD_SHIFT;
  if (flags & NSEventModifierFlagControl) m |= MAC_MOD_CTRL;
  if (flags & NSEventModifierFlagOption) m |= MAC_MOD_OPT;
  if (flags & NSEventModifierFlagCommand) m |= MAC_MOD_CMD;
  if (flags & NSEventModifierFlagCapsLock) m |= MAC_MOD_CAPSLOCK;
  return m;
}

void update_cmd_sides_from_flags(NSEventModifierFlags flags) {
  bool l = (flags & NX_DEVICELCMDKEYMASK) != 0;
  bool r = (flags & NX_DEVICERCMDKEYMASK) != 0;
  if (!(flags & NSEventModifierFlagCommand)) {
    l = false;
    r = false;
  } else if (!l && !r) {
    // Synthetic event with generic Command flag only: default to left.
    l = true;
  }
  g_left_cmd.store(l, std::memory_order_relaxed);
  g_right_cmd.store(r, std::memory_order_relaxed);
}

bool modifier_key_is_down(unsigned short keyCode, NSEventModifierFlags flags) {
  switch (keyCode) {
    case 56:  // Left Shift
      return (flags & NX_DEVICELSHIFTKEYMASK) != 0 ||
             ((flags & NSEventModifierFlagShift) != 0 &&
              (flags & NX_DEVICERSHIFTKEYMASK) == 0);
    case 60:  // Right Shift
      return (flags & NX_DEVICERSHIFTKEYMASK) != 0;
    case 59:  // Left Control
      return (flags & NX_DEVICELCTLKEYMASK) != 0 ||
             ((flags & NSEventModifierFlagControl) != 0 &&
              (flags & NX_DEVICERCTLKEYMASK) == 0);
    case 62:  // Right Control
      return (flags & NX_DEVICERCTLKEYMASK) != 0;
    case 58:  // Left Option
      return (flags & NX_DEVICELALTKEYMASK) != 0 ||
             ((flags & NSEventModifierFlagOption) != 0 &&
              (flags & NX_DEVICERALTKEYMASK) == 0);
    case 61:  // Right Option
      return (flags & NX_DEVICERALTKEYMASK) != 0;
    case 55:  // Left Command
      return (flags & NX_DEVICELCMDKEYMASK) != 0 ||
             ((flags & NSEventModifierFlagCommand) != 0 &&
              (flags & NX_DEVICERCMDKEYMASK) == 0);
    case 54:  // Right Command
      return (flags & NX_DEVICERCMDKEYMASK) != 0;
    case 57:  // Caps Lock
      return (flags & NSEventModifierFlagCapsLock) != 0;
    case 63:  // Fn
      return (flags & NSEventModifierFlagFunction) != 0;
    default:
      return false;
  }
}

CGFloat primary_screen_height() {
  NSArray<NSScreen *> *screens = [NSScreen screens];
  if (screens.count > 0) {
    return screens[0].frame.size.height;
  }
  return 0.0;
}

NSPoint window_content_top_left(NSWindow *window) {
  NSRect content = [window contentRectForFrameRect:[window frame]];
  return NSMakePoint(content.origin.x,
                     primary_screen_height() - (content.origin.y + content.size.height));
}

// Lets the pointer go, but remembers that the app wants it locked.
void release_cursor(MacWindow *mw) {
  if (!mw || !mw->cursor_locked) return;
  mw->cursor_locked = false;
  mw->skip_move = false;
  CGAssociateMouseAndMouseCursorPosition(true);
  [NSCursor unhide];
}

void unlock_cursor(MacWindow *mw) {
  if (!mw) return;
  mw->lock_wanted = false;
  release_cursor(mw);
}

void grab_cursor(MacWindow *mw);
void push_resize_event(MacWindow *mw);
void push_move_event(MacWindow *mw);
void stop_display_link();
void start_display_link();
void move_display_link();

}  // namespace

// ---------------------------------------------------------------------------
// Objective-C helper classes
// ---------------------------------------------------------------------------

@interface MiniFBAppHelper : NSObject
- (void)handleQuitEvent:(NSAppleEventDescriptor *)event
         withReplyEvent:(NSAppleEventDescriptor *)replyEvent;
@end

@implementation MiniFBAppHelper
- (void)handleQuitEvent:(NSAppleEventDescriptor *)event
         withReplyEvent:(NSAppleEventDescriptor *)replyEvent {
  (void)event;
  (void)replyEvent;
  MacEvent evt{};
  evt.kind = MAC_EVT_QUIT_REQUEST;
  evt.window = nullptr;
  push_event(evt);
  minifb_macos_wake();
}
@end

@interface MiniFBDisplayLinkTarget : NSObject
- (void)tick:(id)sender;
@end

@implementation MiniFBDisplayLinkTarget
- (void)tick:(id)sender {
  (void)sender;
  if (!g_animating.load(std::memory_order_relaxed)) return;
  MacEvent evt{};
  evt.kind = MAC_EVT_DISPLAY_LINK;
  evt.window = nullptr;
  push_event(evt);
  minifb_macos_wake();
}
@end

@interface MiniFBWindow : NSWindow
@end

@implementation MiniFBWindow
- (BOOL)canBecomeKeyWindow {
  return YES;
}
- (BOOL)canBecomeMainWindow {
  return YES;
}
@end

@interface MiniFBView : NSView <NSTextInputClient, NSDraggingDestination>
@property (nonatomic, assign) MacWindow *macWindow;
- (instancetype)initWithFrame:(NSRect)frameRect macWindow:(MacWindow *)mw;
@end

@implementation MiniFBView {
  NSTrackingArea *_trackingArea;
  NSMutableAttributedString *_markedText;
  NSRange _markedRange;
  NSRange _selectedRange;
}

- (instancetype)initWithFrame:(NSRect)frameRect macWindow:(MacWindow *)mw {
  self = [super initWithFrame:frameRect];
  if (self) {
    _macWindow = mw;
    _markedText = [[NSMutableAttributedString alloc] init];
    _markedRange = NSMakeRange(NSNotFound, 0);
    _selectedRange = NSMakeRange(0, 0);
    [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
  }
  return self;
}

- (BOOL)acceptsFirstResponder {
  return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
  (void)event;
  return YES;
}

- (void)updateTrackingAreas {
  if (_trackingArea) {
    [self removeTrackingArea:_trackingArea];
    _trackingArea = nil;
  }
  NSTrackingAreaOptions opts =
      NSTrackingMouseEnteredAndExited |
      NSTrackingMouseMoved |
      NSTrackingActiveAlways |
      NSTrackingInVisibleRect;
  _trackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                               options:opts
                                                 owner:self
                                              userInfo:nil];
  [self addTrackingArea:_trackingArea];
  [super updateTrackingAreas];
}

- (void)resetCursorRects {
  NSCursor *c = (_macWindow && _macWindow->cursor) ? _macWindow->cursor : [NSCursor arrowCursor];
  [self addCursorRect:self.bounds cursor:c];
}

- (void)updateCursorPosFromEvent:(NSEvent *)event {
  if (!_macWindow) return;
  if (_macWindow->cursor_locked) {
    if (!_macWindow->skip_move) {
      _macWindow->cursor_x += [event deltaX];
      _macWindow->cursor_y += [event deltaY];
    }
    _macWindow->skip_move = false;
  } else {
    NSPoint pt = [self convertPoint:[event locationInWindow] fromView:nil];
    _macWindow->cursor_x = pt.x;
    _macWindow->cursor_y = self.bounds.size.height - pt.y;
  }
}

- (void)emitMouseMove:(NSEvent *)event {
  if (!_macWindow) return;
  // The pointer passes over a window that waits for its lock. That isn't a move of its locked mouse.
  if (_macWindow->lock_wanted && !_macWindow->cursor_locked) return;
  [self updateCursorPosFromEvent:event];
  MacEvent evt{};
  evt.kind = MAC_EVT_MOUSE_MOVE;
  evt.mods = extract_mods([event modifierFlags]);
  evt.window = _macWindow;
  evt.x = _macWindow->cursor_x;
  evt.y = _macWindow->cursor_y;
  push_event(evt);
}

- (void)emitMouseButton:(int32_t)button pressed:(bool)pressed event:(NSEvent *)event {
  if (!_macWindow) return;
  if (!_macWindow->lock_wanted) {
    NSPoint pt = [self convertPoint:[event locationInWindow] fromView:nil];
    _macWindow->cursor_x = pt.x;
    _macWindow->cursor_y = self.bounds.size.height - pt.y;
  }
  MacEvent evt{};
  evt.kind = MAC_EVT_MOUSE_BUTTON;
  evt.mods = extract_mods([event modifierFlags]);
  evt.window = _macWindow;
  evt.a = button;
  evt.b = pressed ? 1 : 0;
  evt.x = _macWindow->cursor_x;
  evt.y = _macWindow->cursor_y;
  push_event(evt);
}

- (void)mouseEntered:(NSEvent *)event {
  if (_macWindow && _macWindow->cursor) {
    [_macWindow->cursor set];
  }
  // A locked mouse doesn't enter the window. grab_cursor put the pointer there
  if (_macWindow && _macWindow->lock_wanted) return;
  [self emitMouseMove:event];
}

- (void)mouseExited:(NSEvent *)event {
  if (!_macWindow) return;
  MacEvent evt{};
  evt.kind = MAC_EVT_MOUSE_LEAVE;
  evt.mods = extract_mods([event modifierFlags]);
  evt.window = _macWindow;
  push_event(evt);
}

- (void)mouseMoved:(NSEvent *)event {
  [self emitMouseMove:event];
}

- (void)mouseDragged:(NSEvent *)event {
  [self emitMouseMove:event];
}

- (void)rightMouseDragged:(NSEvent *)event {
  [self emitMouseMove:event];
}

- (void)otherMouseDragged:(NSEvent *)event {
  [self emitMouseMove:event];
}

- (void)mouseDown:(NSEvent *)event {
  [self emitMouseButton:0 pressed:true event:event];
}

- (void)mouseUp:(NSEvent *)event {
  [self emitMouseButton:0 pressed:false event:event];
}

- (void)rightMouseDown:(NSEvent *)event {
  [self emitMouseButton:1 pressed:true event:event];
}

- (void)rightMouseUp:(NSEvent *)event {
  [self emitMouseButton:1 pressed:false event:event];
}

- (void)otherMouseDown:(NSEvent *)event {
  [self emitMouseButton:static_cast<int32_t>([event buttonNumber]) pressed:true event:event];
}

- (void)otherMouseUp:(NSEvent *)event {
  [self emitMouseButton:static_cast<int32_t>([event buttonNumber]) pressed:false event:event];
}

- (void)scrollWheel:(NSEvent *)event {
  if (!_macWindow) return;
  BOOL precise = [event hasPreciseScrollingDeltas];
  double dx = [event scrollingDeltaX];
  double dy = [event scrollingDeltaY];
  if (precise) {
    dx *= 0.1;
    dy *= 0.1;
  }
  if (std::fabs(dx) == 0.0 && std::fabs(dy) == 0.0) return;
  MacEvent evt{};
  evt.kind = MAC_EVT_SCROLL;
  evt.mods = extract_mods([event modifierFlags]);
  evt.window = _macWindow;
  evt.a = precise ? 1 : 0;
  evt.x = dx;
  evt.y = dy;
  push_event(evt);
}

- (void)magnifyWithEvent:(NSEvent *)event {
  if (!_macWindow) return;
  MacEvent evt{};
  evt.kind = MAC_EVT_PINCH;
  evt.mods = extract_mods([event modifierFlags]);
  evt.window = _macWindow;
  evt.x = 1.0 + [event magnification];
  push_event(evt);
}

- (void)swipeWithEvent:(NSEvent *)event {
  if (!_macWindow) return;
  MacEvent evt{};
  evt.kind = MAC_EVT_SWIPE;
  evt.mods = extract_mods([event modifierFlags]);
  evt.window = _macWindow;
  evt.x = [event deltaX];
  evt.y = [event deltaY];
  push_event(evt);
}

- (void)keyDown:(NSEvent *)event {
  if (!_macWindow) return;
  NSEventModifierFlags flags = [event modifierFlags];
  MacEvent evt{};
  evt.kind = MAC_EVT_KEY;
  evt.mods = extract_mods(flags);
  evt.window = _macWindow;
  evt.a = static_cast<int32_t>([event keyCode]);
  evt.b = [event isARepeat] ? 2 : 1;
  push_event(evt);

  if (!(flags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) {
    [self interpretKeyEvents:@[event]];
  }
}

- (void)keyUp:(NSEvent *)event {
  if (!_macWindow) return;
  MacEvent evt{};
  evt.kind = MAC_EVT_KEY;
  evt.mods = extract_mods([event modifierFlags]);
  evt.window = _macWindow;
  evt.a = static_cast<int32_t>([event keyCode]);
  evt.b = 0;
  push_event(evt);
}

- (void)flagsChanged:(NSEvent *)event {
  if (!_macWindow) return;
  NSEventModifierFlags flags = [event modifierFlags];
  update_cmd_sides_from_flags(flags);
  unsigned short keyCode = [event keyCode];
  bool down = modifier_key_is_down(keyCode, flags);

  MacEvent evt{};
  evt.kind = MAC_EVT_KEY;
  evt.mods = extract_mods(flags);
  evt.window = _macWindow;
  evt.a = static_cast<int32_t>(keyCode);
  evt.b = down ? 1 : 0;
  push_event(evt);
}

// --- NSTextInputClient ---

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
  (void)replacementRange;
  [_markedText setAttributedString:[[NSAttributedString alloc] initWithString:@""]];
  _markedRange = NSMakeRange(NSNotFound, 0);
  if (!_macWindow) return;

  NSString *str = nil;
  if ([string isKindOfClass:[NSAttributedString class]]) {
    str = [(NSAttributedString *)string string];
  } else if ([string isKindOfClass:[NSString class]]) {
    str = (NSString *)string;
  }
  if (!str || str.length == 0) return;

  // Filter out non-printable control characters and AppKit private-use function keys.
  NSMutableString *filtered = [NSMutableString stringWithCapacity:str.length];
  NSUInteger i = 0;
  while (i < str.length) {
    NSRange r = [str rangeOfComposedCharacterSequenceAtIndex:i];
    if (r.length == 1) {
      unichar ch = [str characterAtIndex:i];
      if (ch < 0x20 || ch == 0x7F || (ch >= 0xF700 && ch <= 0xF8FF)) {
        i += r.length;
        continue;
      }
    }
    [filtered appendString:[str substringWithRange:r]];
    i += r.length;
  }
  if (filtered.length == 0) return;

  const char *utf8 = [filtered UTF8String];
  if (!utf8 || utf8[0] == '\0') return;
  std::string payload(utf8);
  MacEvent evt{};
  evt.kind = MAC_EVT_TYPED;
  evt.window = _macWindow;
  evt.a = static_cast<int32_t>(payload.size());
  push_event(evt, std::move(payload));
}

- (void)setMarkedText:(id)string
        selectedRange:(NSRange)selectedRange
     replacementRange:(NSRange)replacementRange {
  (void)replacementRange;
  if ([string isKindOfClass:[NSAttributedString class]]) {
    [_markedText setAttributedString:(NSAttributedString *)string];
  } else if ([string isKindOfClass:[NSString class]]) {
    [_markedText setAttributedString:[[NSAttributedString alloc] initWithString:(NSString *)string]];
  } else {
    [_markedText setAttributedString:[[NSAttributedString alloc] initWithString:@""]];
  }
  _markedRange = _markedText.length > 0 ? NSMakeRange(0, _markedText.length)
                                        : NSMakeRange(NSNotFound, 0);
  _selectedRange = selectedRange;
}

- (void)unmarkText {
  [_markedText setAttributedString:[[NSAttributedString alloc] initWithString:@""]];
  _markedRange = NSMakeRange(NSNotFound, 0);
}

- (NSRange)selectedRange {
  return _selectedRange;
}

- (NSRange)markedRange {
  return _markedRange;
}

- (BOOL)hasMarkedText {
  return _markedText.length > 0;
}

- (nullable NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range
                                                         actualRange:(nullable NSRangePointer)actualRange {
  (void)range;
  (void)actualRange;
  return nil;
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
  return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range
                         actualRange:(nullable NSRangePointer)actualRange {
  if (actualRange) *actualRange = range;
  if (!_macWindow || !self.window) return NSZeroRect;
  // Convert cached IME rect from top-left logical view coords to AppKit bottom-left view coords,
  // then to window coords, then to AppKit screen coords.
  CGFloat vx = _macWindow->ime_x;
  CGFloat vy = self.bounds.size.height - (_macWindow->ime_y + _macWindow->ime_h);
  NSRect viewRect = NSMakeRect(vx, vy, _macWindow->ime_w, _macWindow->ime_h);
  NSRect winRect = [self convertRect:viewRect toView:nil];
  return [self.window convertRectToScreen:winRect];
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
  (void)point;
  return 0;
}

- (void)doCommandBySelector:(SEL)selector {
  (void)selector;
}

// --- NSDraggingDestination ---

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
  if (g_drag_enter_cb && self.window) {
    return static_cast<NSDragOperation>(
        g_drag_enter_cb((__bridge void *)self.window, (__bridge void *)sender));
  }
  NSPasteboard *pb = [sender draggingPasteboard];
  if ([pb canReadObjectForClasses:@[[NSURL class]]
                          options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]) {
    return NSDragOperationCopy;
  }
  return NSDragOperationNone;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
  if (_macWindow) {
    NSPoint pt = [self convertPoint:[sender draggingLocation] fromView:nil];
    _macWindow->cursor_x = pt.x;
    _macWindow->cursor_y = self.bounds.size.height - pt.y;
    MacEvent moveEvt{};
    moveEvt.kind = MAC_EVT_MOUSE_MOVE;
    moveEvt.window = _macWindow;
    moveEvt.x = _macWindow->cursor_x;
    moveEvt.y = _macWindow->cursor_y;
    push_event(moveEvt);
  }
  if (g_drag_drop_cb && self.window) {
    if (g_drag_drop_cb((__bridge void *)self.window, (__bridge void *)sender)) {
      return YES;
    }
  }
  if (!_macWindow) return NO;
  NSPasteboard *pb = [sender draggingPasteboard];
  NSArray<NSURL *> *urls = [pb readObjectsForClasses:@[[NSURL class]]
                                             options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
  if (urls.count == 0) return NO;

  std::string payload;
  int32_t count = 0;
  for (NSURL *url in urls) {
    NSString *path = [url path];
    if (!path) continue;
    const char *utf8 = [path UTF8String];
    if (!utf8) continue;
    if (count > 0) payload.push_back('\0');
    payload.append(utf8);
    ++count;
  }
  if (count == 0) return NO;

  MacEvent evt{};
  evt.kind = MAC_EVT_FILE_DROP;
  evt.window = _macWindow;
  evt.a = static_cast<int32_t>(payload.size());
  evt.b = count;
  push_event(evt, std::move(payload));
  return YES;
}

@end

@interface MiniFBWindowDelegate : NSObject <NSWindowDelegate>
@property (nonatomic, assign) MacWindow *macWindow;
- (instancetype)initWithMacWindow:(MacWindow *)mw;
@end

@implementation MiniFBWindowDelegate

- (instancetype)initWithMacWindow:(MacWindow *)mw {
  self = [super init];
  if (self) {
    _macWindow = mw;
  }
  return self;
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
  (void)sender;
  if (_macWindow) {
    MacEvent evt{};
    evt.kind = MAC_EVT_CLOSE_REQUEST;
    evt.window = _macWindow;
    push_event(evt);
  }
  return NO;
}

- (void)windowWillStartLiveResize:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow) return;
  _macWindow->in_live_resize = true;
  if (_macWindow->view && [_macWindow->view.layer isKindOfClass:[CAMetalLayer class]]) {
    ((CAMetalLayer *)_macWindow->view.layer).presentsWithTransaction = YES;
  }
}

- (void)windowDidEndLiveResize:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow) return;
  _macWindow->in_live_resize = false;
  if (_macWindow->view && [_macWindow->view.layer isKindOfClass:[CAMetalLayer class]]) {
    ((CAMetalLayer *)_macWindow->view.layer).presentsWithTransaction = NO;
  }
}

- (void)windowDidResize:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow) return;
  [_macWindow->gl update];
  push_resize_event(_macWindow);
  if (!_macWindow->resize_cb) return;
  // macOS shows the new size when this returns, so the frame that the callback draws has to
  // appear with it. A frame that comes later leaves the old one on the screen for a moment.
  CALayer *layer = _macWindow->view.layer;
  CAMetalLayer *metal = [layer isKindOfClass:[CAMetalLayer class]] ? (CAMetalLayer *)layer : nil;
  const BOOL together = metal.presentsWithTransaction;
  metal.presentsWithTransaction = YES;
  _macWindow->resize_cb(_macWindow, _macWindow->in_live_resize);
  metal.presentsWithTransaction = together;
}

- (void)windowDidMove:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow) return;
  [_macWindow->gl update];
  push_move_event(_macWindow);
}

- (void)windowDidChangeBackingProperties:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow || !_macWindow->window) return;
  CGFloat scale = _macWindow->window.backingScaleFactor;
  if (scale <= 0.0) scale = 1.0;
  MacEvent evt{};
  evt.kind = MAC_EVT_SCALE;
  evt.window = _macWindow;
  evt.x = scale;
  evt.y = scale;
  push_event(evt);
  push_resize_event(_macWindow);
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow) return;
  MacEvent evt{};
  grab_cursor(_macWindow);
  evt.kind = MAC_EVT_FOCUS;
  evt.window = _macWindow;
  evt.a = 1;
  push_event(evt);
}

- (void)windowDidResignKey:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow) return;
  release_cursor(_macWindow);
  g_left_cmd.store(false, std::memory_order_relaxed);
  g_right_cmd.store(false, std::memory_order_relaxed);
  MacEvent evt{};
  evt.kind = MAC_EVT_FOCUS;
  evt.window = _macWindow;
  evt.a = 0;
  push_event(evt);
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
  (void)notification;
  move_display_link();
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow) return;
  push_resize_event(_macWindow);
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
  (void)notification;
  if (!_macWindow) return;
  push_resize_event(_macWindow);
}

@end

// ---------------------------------------------------------------------------
// Display Link helpers (ProMotion 120Hz CADisplayLink on macOS 14+, CVDisplayLink fallback)
// ---------------------------------------------------------------------------

namespace {

void push_resize_event(MacWindow *mw) {
  if (!mw || !mw->view) return;
  NSRect bounds = mw->view.bounds;
  NSRect backing = [mw->view convertRectToBacking:bounds];
  MacEvent evt{};
  evt.kind = MAC_EVT_RESIZE;
  evt.window = mw;
  evt.a = static_cast<int32_t>(std::llround(bounds.size.width));
  evt.b = static_cast<int32_t>(std::llround(bounds.size.height));
  evt.x = backing.size.width;
  evt.y = backing.size.height;
  push_event(evt);
  // Another app, or macOS itself, can change the size with no input that ends the loop's wait.
  // A drag of the window's edge does end it, when the mouse button goes up.
  if (!mw->in_live_resize) minifb_macos_wake();
}

void push_move_event(MacWindow *mw) {
  if (!mw || !mw->window) return;
  NSPoint tl = window_content_top_left(mw->window);
  MacEvent evt{};
  evt.kind = MAC_EVT_MOVE;
  evt.window = mw;
  evt.a = static_cast<int32_t>(std::llround(tl.x));
  evt.b = static_cast<int32_t>(std::llround(tl.y));
  push_event(evt);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
CVReturn cv_display_link_cb(CVDisplayLinkRef link,
                            const CVTimeStamp *now,
                            const CVTimeStamp *outputTime,
                            CVOptionFlags flagsIn,
                            CVOptionFlags *flagsOut,
                            void *ctx) {
  (void)link;
  (void)now;
  (void)outputTime;
  (void)flagsIn;
  (void)flagsOut;
  (void)ctx;
  if (!g_animating.load(std::memory_order_relaxed)) return kCVReturnSuccess;
  MacEvent evt{};
  evt.kind = MAC_EVT_DISPLAY_LINK;
  evt.window = nullptr;
  push_event(evt);
  minifb_macos_wake();
  return kCVReturnSuccess;
}
#pragma clang diagnostic pop

void stop_display_link() {
  if (@available(macOS 14.0, *)) {
    if (g_ca_display_link) {
      [(CADisplayLink *)g_ca_display_link invalidate];
      g_ca_display_link = nil;
    }
  }
  g_dl_window = nullptr;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  if (g_cv_display_link) {
    CVDisplayLinkStop(g_cv_display_link);
    CVDisplayLinkRelease(g_cv_display_link);
    g_cv_display_link = nullptr;
  }
#pragma clang diagnostic pop
}

// True when the user can see some of the window. macOS stops a window's CADisplayLink while they can't.
bool is_seen(MacWindow *mw) {
  return ([mw->window occlusionState] & NSWindowOcclusionStateVisible) != 0;
}

// The window to take the animation's clock from: one that the user can see, if there is one.
MacWindow *find_visible_window() {
  MacWindow *open = nullptr;
  for (MacWindow *mw : g_windows) {
    if (!mw || !mw->window || !mw->view || ![mw->window isVisible]) continue;
    if (is_seen(mw)) return mw;
    if (!open) open = mw;
  }
  return open;
}

// Moves the animation's clock to a window that the user can see, once its own window is hidden.
void move_display_link() {
  if (!g_ca_display_link || !g_animating.load(std::memory_order_relaxed)) return;
  if (g_dl_window && is_seen(g_dl_window)) return;
  MacWindow *mw = find_visible_window();
  if (mw && mw != g_dl_window) start_display_link();
}

// Hides and holds the pointer for a window that wants it locked, once it has the keyboard.
// cursor_x and cursor_y stay as they are, so a 3D view doesn't turn when the user comes back.
void grab_cursor(MacWindow *mw) {
  if (!mw || !mw->lock_wanted || mw->cursor_locked || ![mw->window isKeyWindow]) return;
  NSPoint winPt = [mw->window mouseLocationOutsideOfEventStream];
  NSRect bounds = mw->view.bounds;
  if (!NSPointInRect([mw->view convertPoint:winPt fromView:nil], bounds)) {
    // Clicks go to whatever is under the hidden pointer, so it has to be over this window
    NSPoint mid = [mw->view convertPoint:NSMakePoint(NSMidX(bounds), NSMidY(bounds)) toView:nil];
    NSRect on_screen = [mw->window convertRectToScreen:NSMakeRect(mid.x, mid.y, 0.0, 0.0)];
    mw->skip_move = true;
    CGWarpMouseCursorPosition(CGPointMake(on_screen.origin.x, primary_screen_height() - on_screen.origin.y));
  }
  mw->cursor_locked = true;
  CGAssociateMouseAndMouseCursorPosition(false);
  [NSCursor hide];
}

// Makes this the active app, so its window gets the keyboard. macOS has a newer call,
// [NSApp activate], but it does nothing while another app is in front, which is usual
// for a program that was started from a terminal.
void activate_app() {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
}

void start_display_link() {
  stop_display_link();
  if (@available(macOS 14.0, *)) {
    if (!g_dl_target) {
      g_dl_target = [[MiniFBDisplayLinkTarget alloc] init];
    }
    CADisplayLink *link = nil;
    MacWindow *attached = nullptr;
    MacWindow *vis = find_visible_window();
    if (vis && vis->view) {
      link = [vis->view displayLinkWithTarget:g_dl_target selector:@selector(tick:)];
      if (link) attached = vis;
    } else {
      NSScreen *scr = [NSScreen mainScreen] ?: [[NSScreen screens] firstObject];
      if (scr) {
        link = [scr displayLinkWithTarget:g_dl_target selector:@selector(tick:)];
      }
    }
    if (link) {
      [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
      g_ca_display_link = link;
      g_dl_window = attached;
      return;
    }
  }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  CVDisplayLinkRef cv = nullptr;
  if (CVDisplayLinkCreateWithActiveCGDisplays(&cv) == kCVReturnSuccess && cv) {
    CVDisplayLinkSetOutputCallback(cv, cv_display_link_cb, nullptr);
    CVDisplayLinkStart(cv);
    g_cv_display_link = cv;
  }
#pragma clang diagnostic pop
}

void dispatch_event(NSEvent *e) {
  if (!e) return;
  if ([e type] == NSEventTypeApplicationDefined && [e subtype] == kWakeEventSubtype) {
    return;
  }
  if ([e type] == NSEventTypeKeyUp && ([e modifierFlags] & NSEventModifierFlagCommand)) {
    [[NSApp keyWindow] sendEvent:e];
    return;
  }
  [NSApp sendEvent:e];
}

// The app's name, as the menu shows it: the bundle's, or the program's when it runs without a bundle.
NSString *app_name() {
  NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
  for (NSString *key in @[@"CFBundleDisplayName", @"CFBundleName", @"CFBundleExecutable"]) {
    id name = info[key];
    if ([name isKindOfClass:[NSString class]] && [name length] > 0) return name;
  }
  return [[NSProcessInfo processInfo] processName];
}

// Make the menu bar: the app's menu and the Window menu. macOS finds a key such
// as ⌘Q, ⌘H or ⌘M by looking for a menu item that has it, so without these
// items the keys do nothing. An app can add its own menus to [NSApp mainMenu].
void make_menu_bar() {
  NSString *name = app_name();
  NSMenu *bar = [[NSMenu alloc] init];

  NSMenu *app = [[NSMenu alloc] init];
  [[bar addItemWithTitle:@"" action:nil keyEquivalent:@""] setSubmenu:app];
  [app addItemWithTitle:[@"About " stringByAppendingString:name]
                 action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
  [app addItem:[NSMenuItem separatorItem]];
  NSMenu *services = [[NSMenu alloc] init];
  [[app addItemWithTitle:@"Services" action:nil keyEquivalent:@""] setSubmenu:services];
  [app addItem:[NSMenuItem separatorItem]];
  [app addItemWithTitle:[@"Hide " stringByAppendingString:name] action:@selector(hide:) keyEquivalent:@"h"];
  [[app addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"]
      setKeyEquivalentModifierMask:NSEventModifierFlagOption | NSEventModifierFlagCommand];
  [app addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
  [app addItem:[NSMenuItem separatorItem]];
  [app addItemWithTitle:[@"Quit " stringByAppendingString:name] action:@selector(terminate:) keyEquivalent:@"q"];

  NSMenu *window = [[NSMenu alloc] initWithTitle:@"Window"];
  [[bar addItemWithTitle:@"" action:nil keyEquivalent:@""] setSubmenu:window];
  [window addItemWithTitle:@"Minimise" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
  [window addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
  [window addItem:[NSMenuItem separatorItem]];
  [window addItemWithTitle:@"Bring All to Front" action:@selector(arrangeInFront:) keyEquivalent:@""];
  [window addItem:[NSMenuItem separatorItem]];
  [[window addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"]
      setKeyEquivalentModifierMask:NSEventModifierFlagControl | NSEventModifierFlagCommand];

  [NSApp setMainMenu:bar];
  [NSApp setServicesMenu:services];
  [NSApp setWindowsMenu:window];
}

}  // namespace

// ---------------------------------------------------------------------------
// App lifecycle & event loop C ABI
// ---------------------------------------------------------------------------

extern "C" bool minifb_macos_init() {
  @autoreleasepool {
    if (g_initialized) return true;
    [NSApplication sharedApplication];
    if ([NSApp activationPolicy] == NSApplicationActivationPolicyProhibited) {
      [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    }
    if (!g_app_helper) {
      g_app_helper = [[MiniFBAppHelper alloc] init];
      [[NSAppleEventManager sharedAppleEventManager]
          setEventHandler:g_app_helper
              andSelector:@selector(handleQuitEvent:withReplyEvent:)
            forEventClass:kEvtClassCore
               andEventID:kEvtIDQuit];
    }
    if (!g_finished_launching) {
      // A held letter repeats. By default macOS shows a list of accents for it.
      [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"ApplePressAndHoldEnabled": @NO}];
      // Otherwise macOS adds items for window tabs to the Window menu, and they take ⌃Tab
      [NSWindow setAllowsAutomaticWindowTabbing:NO];
      make_menu_bar();
      [NSApp finishLaunching];
      g_finished_launching = true;
    }
    g_initialized = true;
    return true;
  }
}

extern "C" void minifb_macos_terminate() {
  @autoreleasepool {
    g_animating.store(false, std::memory_order_relaxed);
    stop_display_link();
    for (MacWindow *mw : g_windows) {
      unlock_cursor(mw);
    }
    std::lock_guard<std::mutex> lock(g_event_mu);
    g_events.clear();
    g_display_link_queued = false;
  }
}

extern "C" void minifb_macos_wait_events(double timeout_sec) {
  @autoreleasepool {
    if (!NSApp) return;
    // Don't wait when something is queued already, but still ask macOS for input. The clock
    // of macOS 12 and 13 queues a tick from its own thread during each slow frame, so
    // without this a slow animation would never hear the mouse or the keyboard.
    if (has_queued_events()) timeout_sec = 0.0;
    NSDate *until = nil;
    if (std::isnan(timeout_sec) || timeout_sec == 0.0) {
      until = [NSDate distantPast];
    } else if (timeout_sec < 0.0 || std::isinf(timeout_sec)) {
      until = [NSDate distantFuture];
    } else {
      until = [NSDate dateWithTimeIntervalSinceNow:timeout_sec];
    }
    NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                    untilDate:until
                                       inMode:NSDefaultRunLoopMode
                                      dequeue:YES];
    if (e) dispatch_event(e);
    while ((e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                   untilDate:[NSDate distantPast]
                                      inMode:NSDefaultRunLoopMode
                                     dequeue:YES]) != nil) {
      dispatch_event(e);
    }
    [NSApp updateWindows];
  }
}

extern "C" void minifb_macos_poll_events() {
  @autoreleasepool {
    if (!NSApp) return;
    NSEvent *e = nil;
    while ((e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                   untilDate:[NSDate distantPast]
                                      inMode:NSDefaultRunLoopMode
                                     dequeue:YES]) != nil) {
      dispatch_event(e);
    }
    [NSApp updateWindows];
  }
}

extern "C" void minifb_macos_wake() {
  @autoreleasepool {
    NSApplication *app = NSApp;
    if (!app) return;
    NSEvent *event = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                        location:NSZeroPoint
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:0
                                         context:nil
                                         subtype:kWakeEventSubtype
                                           data1:0
                                           data2:0];
    if (event) {
      [app postEvent:event atStart:NO];
    }
  }
}

// Takes the oldest event off the queue and copies its text to `text_buf`. When the text
// doesn't fit, the event stays on the queue, and this returns false with the size that
// the text needs in `text_len`. It's 0 when the queue is empty.
extern "C" bool minifb_macos_next_event(MacEvent *out, char *text_buf, size_t text_cap, size_t *text_len) {
  QueuedEvent qe;
  {
    std::lock_guard<std::mutex> lock(g_event_mu);
    if (g_events.empty()) {
      if (text_len) *text_len = 0;
      return false;
    }
    const size_t size = g_events.front().text.size();
    if (text_buf && size > text_cap) {
      if (text_len) *text_len = size;
      return false;
    }
    qe = std::move(g_events.front());
    g_events.pop_front();
    if (qe.evt.kind == MAC_EVT_DISPLAY_LINK) {
      g_display_link_queued = false;
    }
  }
  if (out) *out = qe.evt;
  if (text_len) *text_len = qe.text.size();
  if (text_buf && text_cap > 0 && !qe.text.empty()) {
    size_t n = std::min(text_cap, qe.text.size());
    std::memcpy(text_buf, qe.text.data(), n);
  }
  return true;
}

extern "C" void minifb_macos_set_animating(bool active) {
  @autoreleasepool {
    bool was = g_animating.exchange(active, std::memory_order_relaxed);
    if (active) {
      if (!was || (!g_ca_display_link && !g_cv_display_link)) {
        start_display_link();
      }
    } else {
      stop_display_link();
    }
  }
}

// ---------------------------------------------------------------------------
// Window C ABI
// ---------------------------------------------------------------------------

extern "C" MacWindow *minifb_macos_window_create(
    int x, int y, int w, int h, const char *title, bool visible) {
  @autoreleasepool {
    minifb_macos_init();
    if (w <= 0) w = 1;
    if (h <= 0) h = 1;

    CGFloat ph = primary_screen_height();
    NSRect contentRect = NSMakeRect(x, ph - (y + h), w, h);
    NSWindowStyleMask style =
        NSWindowStyleMaskTitled |
        NSWindowStyleMaskClosable |
        NSWindowStyleMaskMiniaturizable |
        NSWindowStyleMaskResizable;

    MiniFBWindow *win = [[MiniFBWindow alloc] initWithContentRect:contentRect
                                                        styleMask:style
                                                          backing:NSBackingStoreBuffered
                                                            defer:NO];
    if (!win) return nullptr;
    [win setReleasedWhenClosed:NO];
    [win setColorSpace:[NSColorSpace sRGBColorSpace]];
    [win setAcceptsMouseMovedEvents:YES];
    [win setRestorable:NO];
    if (title) {
      NSString *nsTitle = [NSString stringWithUTF8String:title];
      [win setTitle:nsTitle ?: @""];
    }

    MacWindow *mw = new MacWindow();
    MiniFBView *view = [[MiniFBView alloc] initWithFrame:NSMakeRect(0, 0, w, h) macWindow:mw];
    [view setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [win setContentView:view];
    [win makeFirstResponder:view];

    MiniFBWindowDelegate *del = [[MiniFBWindowDelegate alloc] initWithMacWindow:mw];
    [win setDelegate:del];

    mw->window = win;
    mw->view = view;
    mw->delegate = del;
    g_windows.push_back(mw);

    if (visible) {
      [win makeKeyAndOrderFront:nil];
      if (g_animating.load(std::memory_order_relaxed) && !g_dl_window) {
        start_display_link();
      }
    }
    return mw;
  }
}

extern "C" void minifb_macos_window_show(MacWindow *mw) {
  @autoreleasepool {
    if (!mw || !mw->window) return;
    activate_app();
    [mw->window makeKeyAndOrderFront:nil];
    if (g_animating.load(std::memory_order_relaxed) && !g_dl_window) {
      start_display_link();
    }
  }
}

extern "C" void minifb_macos_window_destroy(MacWindow *mw) {
  @autoreleasepool {
    if (!mw) return;
    unlock_cursor(mw);
    g_windows.erase(std::remove(g_windows.begin(), g_windows.end(), mw), g_windows.end());
    purge_window_events(mw);

    bool need_dl_reattach = (g_dl_window == mw);
    if (need_dl_reattach) {
      stop_display_link();
    }
    if (mw->gl) {
      if ([NSOpenGLContext currentContext] == mw->gl) [NSOpenGLContext clearCurrentContext];
      [mw->gl clearDrawable];
      mw->gl = nil;
    }
    if (mw->view) mw->view.macWindow = nullptr;
    if (mw->delegate) mw->delegate.macWindow = nullptr;
    if (mw->window) {
      [mw->window setDelegate:nil];
      [mw->window orderOut:nil];
      [mw->window close];
    }
    mw->view = nil;
    mw->delegate = nil;
    mw->window = nil;
    mw->cursor = nil;
    delete mw;

    if (need_dl_reattach && g_animating.load(std::memory_order_relaxed)) {
      start_display_link();
    }
  }
  // macOS only starts to fade the window out when the app next handles events. After the
  // last window closes, that might never happen.
  minifb_macos_poll_events();
}

// Gives the window an OpenGL context to draw with, and makes it the current one. It's the
// same kind of context that GLFW makes: OpenGL 3.3 or later, with a stencil for Skia.
extern "C" bool minifb_macos_window_gl_create(MacWindow *mw) {
  @autoreleasepool {
    if (!mw || !mw->view || mw->gl) return false;
    const NSOpenGLPixelFormatAttribute attributes[] = {
        NSOpenGLPFAAccelerated, NSOpenGLPFAClosestPolicy, NSOpenGLPFADoubleBuffer,
        NSOpenGLPFAOpenGLProfile, NSOpenGLProfileVersion4_1Core,
        NSOpenGLPFAColorSize, 24, NSOpenGLPFAAlphaSize, 8,
        NSOpenGLPFADepthSize, 24, NSOpenGLPFAStencilSize, 8, 0};
    NSOpenGLPixelFormat *format = [[NSOpenGLPixelFormat alloc] initWithAttributes:attributes];
    if (!format) return false;
    NSOpenGLContext *gl = [[NSOpenGLContext alloc] initWithFormat:format shareContext:nil];
    if (!gl) return false;
    const GLint one = 1;
    [gl setValues:&one forParameter:NSOpenGLContextParameterSwapInterval];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [mw->view setWantsBestResolutionOpenGLSurface:YES];
    [gl setView:mw->view];
#pragma clang diagnostic pop
    [gl makeCurrentContext];
    mw->gl = gl;
    return true;
  }
}

extern "C" void minifb_macos_window_gl_make_current(MacWindow *mw) {
  @autoreleasepool {
    if (mw) [mw->gl makeCurrentContext];
  }
}

// Shows what OpenGL has drawn since the last time.
extern "C" void minifb_macos_window_gl_show(MacWindow *mw) {
  @autoreleasepool {
    if (mw) [mw->gl flushBuffer];
  }
}

extern "C" void *minifb_macos_window_nswindow(MacWindow *mw) {
  return (mw && mw->window) ? (__bridge void *)mw->window : nullptr;
}

extern "C" void minifb_macos_window_set_title(MacWindow *mw, const char *title) {
  @autoreleasepool {
    if (!mw || !mw->window) return;
    NSString *nsTitle = title ? ([NSString stringWithUTF8String:title] ?: @"") : @"";
    [mw->window setTitle:nsTitle];
  }
}

extern "C" void minifb_macos_window_set_pos(MacWindow *mw, int x, int y) {
  @autoreleasepool {
    if (!mw || !mw->window) return;
    NSRect content = [mw->window contentRectForFrameRect:[mw->window frame]];
    content.origin.x = x;
    content.origin.y = primary_screen_height() - (y + content.size.height);
    NSRect frame = [mw->window frameRectForContentRect:content];
    [mw->window setFrame:frame display:YES];
  }
}

extern "C" void minifb_macos_window_get_pos(MacWindow *mw, int *x, int *y) {
  @autoreleasepool {
    if (!mw || !mw->window) {
      if (x) *x = 0;
      if (y) *y = 0;
      return;
    }
    NSPoint tl = window_content_top_left(mw->window);
    if (x) *x = static_cast<int>(std::llround(tl.x));
    if (y) *y = static_cast<int>(std::llround(tl.y));
  }
}

extern "C" void minifb_macos_window_set_size(MacWindow *mw, int w, int h) {
  @autoreleasepool {
    if (!mw || !mw->window || w <= 0 || h <= 0) return;
    NSRect content = [mw->window contentRectForFrameRect:[mw->window frame]];
    CGFloat oldTop = content.origin.y + content.size.height;
    content.size.width = w;
    content.size.height = h;
    content.origin.y = oldTop - h;
    NSRect frame = [mw->window frameRectForContentRect:content];
    [mw->window setFrame:frame display:YES];
  }
}

extern "C" void minifb_macos_window_get_size(MacWindow *mw, int *w, int *h) {
  @autoreleasepool {
    if (!mw || !mw->view) {
      if (w) *w = 0;
      if (h) *h = 0;
      return;
    }
    NSRect bounds = mw->view.bounds;
    if (w) *w = static_cast<int>(std::llround(bounds.size.width));
    if (h) *h = static_cast<int>(std::llround(bounds.size.height));
  }
}

extern "C" void minifb_macos_window_get_fb_size(MacWindow *mw, int *w, int *h) {
  @autoreleasepool {
    if (!mw || !mw->view) {
      if (w) *w = 0;
      if (h) *h = 0;
      return;
    }
    NSRect backing = [mw->view convertRectToBacking:mw->view.bounds];
    if (w) *w = static_cast<int>(std::llround(backing.size.width));
    if (h) *h = static_cast<int>(std::llround(backing.size.height));
  }
}

extern "C" void minifb_macos_window_get_scale(MacWindow *mw, float *sx, float *sy) {
  @autoreleasepool {
    CGFloat s = (mw && mw->window) ? mw->window.backingScaleFactor : 1.0;
    if (s <= 0.0) s = 1.0;
    if (sx) *sx = static_cast<float>(s);
    if (sy) *sy = static_cast<float>(s);
  }
}

extern "C" void minifb_macos_window_focus(MacWindow *mw) {
  @autoreleasepool {
    if (!mw || !mw->window) return;
    activate_app();
    [mw->window makeKeyAndOrderFront:nil];
  }
}

extern "C" bool minifb_macos_window_is_focused(MacWindow *mw) {
  @autoreleasepool {
    return (mw && mw->window) ? ([mw->window isKeyWindow] ? true : false) : false;
  }
}

extern "C" bool minifb_macos_window_is_miniaturized(MacWindow *mw) {
  @autoreleasepool {
    return (mw && mw->window) ? ([mw->window isMiniaturized] ? true : false) : false;
  }
}

extern "C" void minifb_macos_window_restore(MacWindow *mw) {
  @autoreleasepool {
    if (!mw || !mw->window) return;
    if ([mw->window isMiniaturized]) {
      [mw->window deminiaturize:nil];
    }
  }
}

extern "C" void minifb_macos_window_set_resize_cb(MacWindow *mw, void (*cb)(void *, bool)) {
  if (!mw) return;
  mw->resize_cb = cb;
}

extern "C" void minifb_macos_window_set_ime_rect(
    MacWindow *mw, double x, double y, double w, double h) {
  if (!mw) return;
  mw->ime_x = x;
  mw->ime_y = y;
  mw->ime_w = w;
  mw->ime_h = h;
}

extern "C" bool minifb_macos_window_get_ime_screen_rect(
    MacWindow *mw, double *x, double *y, double *w, double *h) {
  @autoreleasepool {
    if (!mw || !mw->view) return false;
    NSRect r = [mw->view firstRectForCharacterRange:NSMakeRange(0, 0) actualRange:nullptr];
    if (x) *x = r.origin.x;
    if (y) *y = r.origin.y;
    if (w) *w = r.size.width;
    if (h) *h = r.size.height;
    return true;
  }
}

extern "C" void minifb_macos_window_get_cursor_pos(MacWindow *mw, double *x, double *y) {
  @autoreleasepool {
    if (!mw || !mw->window || !mw->view) {
      if (x) *x = 0.0;
      if (y) *y = 0.0;
      return;
    }
    if (mw->lock_wanted) {
      if (x) *x = mw->cursor_x;
      if (y) *y = mw->cursor_y;
      return;
    }
    NSPoint winPt = [mw->window mouseLocationOutsideOfEventStream];
    NSPoint viewPt = [mw->view convertPoint:winPt fromView:nil];
    if (x) *x = viewPt.x;
    if (y) *y = mw->view.bounds.size.height - viewPt.y;
  }
}

extern "C" void minifb_macos_window_set_cursor_pos(MacWindow *mw, double x, double y) {
  @autoreleasepool {
    if (!mw || !mw->window || !mw->view) return;
    mw->cursor_x = x;
    mw->cursor_y = y;
    if (mw->lock_wanted) return;
    NSPoint viewPt = NSMakePoint(x, mw->view.bounds.size.height - y);
    NSPoint winPt = [mw->view convertPoint:viewPt toView:nil];
    NSRect screenRect = [mw->window convertRectToScreen:NSMakeRect(winPt.x, winPt.y, 0.0, 0.0)];
    CGPoint cgPt = CGPointMake(screenRect.origin.x,
                               primary_screen_height() - screenRect.origin.y);
    CGWarpMouseCursorPosition(cgPt);
    CGAssociateMouseAndMouseCursorPosition(true);
  }
}

extern "C" void minifb_macos_window_lock_cursor(MacWindow *mw, bool locked) {
  @autoreleasepool {
    if (!mw || mw->lock_wanted == locked) return;
    if (locked) {
      if (mw->window && mw->view) {
        NSPoint winPt = [mw->window mouseLocationOutsideOfEventStream];
        NSPoint viewPt = [mw->view convertPoint:winPt fromView:nil];
        mw->cursor_x = viewPt.x;
        mw->cursor_y = mw->view.bounds.size.height - viewPt.y;
      }
      mw->lock_wanted = true;
      grab_cursor(mw);
    } else {
      unlock_cursor(mw);
    }
  }
}

extern "C" void minifb_macos_cmd_sides(bool *left, bool *right) {
  @autoreleasepool {
    NSEventModifierFlags cur = [NSEvent modifierFlags];
    bool l = false;
    bool r = false;
    if (cur & NSEventModifierFlagCommand) {
      l = g_left_cmd.load(std::memory_order_relaxed);
      r = g_right_cmd.load(std::memory_order_relaxed);
      if (!l && !r) {
        CGEventFlags cg = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
        l = (cg & NX_DEVICELCMDKEYMASK) != 0;
        r = (cg & NX_DEVICERCMDKEYMASK) != 0;
        if (!l && !r) l = true;
      }
    } else {
      g_left_cmd.store(false, std::memory_order_relaxed);
      g_right_cmd.store(false, std::memory_order_relaxed);
    }
    if (left) *left = l;
    if (right) *right = r;
  }
}

extern "C" void minifb_macos_window_register_drag_types(
    MacWindow *mw, const char **types, int count) {
  @autoreleasepool {
    if (!mw || !mw->view) return;
    NSMutableArray<NSPasteboardType> *arr =
        [NSMutableArray arrayWithObject:NSPasteboardTypeFileURL];
    if (types && count > 0) {
      for (int i = 0; i < count; ++i) {
        if (!types[i]) continue;
        NSString *s = [NSString stringWithUTF8String:types[i]];
        if (s && ![arr containsObject:s]) {
          [arr addObject:s];
        }
      }
    }
    [mw->view registerForDraggedTypes:arr];
  }
}

extern "C" void minifb_macos_set_drag_callbacks(
    uint64_t (*enter_cb)(void *, void *), bool (*drop_cb)(void *, void *)) {
  g_drag_enter_cb = enter_cb;
  g_drag_drop_cb = drop_cb;
}

// ---------------------------------------------------------------------------
// Clipboard C ABI
// ---------------------------------------------------------------------------

extern "C" int64_t minifb_macos_clipboard_get(char *buf, size_t cap) {
  @autoreleasepool {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSString *str = [pb stringForType:NSPasteboardTypeString];
    if (!str) return 0;
    const char *utf8 = [str UTF8String];
    if (!utf8) return 0;
    size_t len = std::strlen(utf8);
    if (buf && cap > 0 && len > 0) {
      size_t n = std::min(len, cap);
      std::memcpy(buf, utf8, n);
    }
    return static_cast<int64_t>(len);
  }
}

extern "C" bool minifb_macos_clipboard_set(const char *utf8) {
  @autoreleasepool {
    if (!utf8) return false;
    NSString *str = [NSString stringWithUTF8String:utf8];
    if (!str) return false;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    return [pb setString:str forType:NSPasteboardTypeString] ? true : false;
  }
}

// ---------------------------------------------------------------------------
// Cursor C ABI
// ---------------------------------------------------------------------------

extern "C" void *minifb_macos_cursor_standard(int kind) {
  @autoreleasepool {
    NSCursor *c = nil;
    switch (kind) {
      case 0: c = [NSCursor arrowCursor]; break;
      case 1: c = [NSCursor IBeamCursor]; break;
      case 2: c = [NSCursor crosshairCursor]; break;
      case 3: c = [NSCursor pointingHandCursor]; break;
      case 4: c = [NSCursor resizeLeftRightCursor]; break;
      case 5: c = [NSCursor resizeUpDownCursor]; break;
      case 6:  // nwse_resize
        if (@available(macOS 15.0, *)) {
          c = [NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTopLeft
                                         inDirections:NSCursorFrameResizeDirectionsAll];
        } else {
          SEL s = NSSelectorFromString(@"_windowResizeNorthWestSouthEastCursor");
          if ([NSCursor respondsToSelector:s]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            c = [NSCursor performSelector:s];
#pragma clang diagnostic pop
          } else {
            c = [NSCursor arrowCursor];
          }
        }
        break;
      case 7:  // nesw_resize
        if (@available(macOS 15.0, *)) {
          c = [NSCursor frameResizeCursorFromPosition:NSCursorFrameResizePositionTopRight
                                         inDirections:NSCursorFrameResizeDirectionsAll];
        } else {
          SEL s = NSSelectorFromString(@"_windowResizeNorthEastSouthWestCursor");
          if ([NSCursor respondsToSelector:s]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            c = [NSCursor performSelector:s];
#pragma clang diagnostic pop
          } else {
            c = [NSCursor arrowCursor];
          }
        }
        break;
      case 8: c = [NSCursor closedHandCursor]; break;  // resize_all
      case 9: c = [NSCursor operationNotAllowedCursor]; break;
      default: c = [NSCursor arrowCursor]; break;
    }
    if (!c) return nullptr;
    return new MacCursor{c};
  }
}

extern "C" void *minifb_macos_cursor_custom(
    const uint8_t *rgba, int w, int h, int hx, int hy) {
  @autoreleasepool {
    if (!rgba || w <= 0 || h <= 0) return nullptr;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:nil
                      pixelsWide:w
                      pixelsHigh:h
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                    bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
                     bytesPerRow:w * 4
                    bitsPerPixel:32];
    if (!rep) return nullptr;
    std::memcpy([rep bitmapData], rgba, static_cast<size_t>(w) * static_cast<size_t>(h) * 4);
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(w, h)];
    [img addRepresentation:rep];
    NSCursor *c = [[NSCursor alloc] initWithImage:img hotSpot:NSMakePoint(hx, hy)];
    if (!c) return nullptr;
    return new MacCursor{c};
  }
}

extern "C" void minifb_macos_cursor_destroy(void *c) {
  @autoreleasepool {
    if (!c) return;
    delete static_cast<MacCursor *>(c);
  }
}

extern "C" void minifb_macos_window_set_cursor(MacWindow *mw, void *c) {
  @autoreleasepool {
    if (!mw || !mw->window || !mw->view) return;
    mw->cursor = c ? static_cast<MacCursor *>(c)->ns : [NSCursor arrowCursor];
    [mw->window invalidateCursorRectsForView:mw->view];
    NSPoint winPt = [mw->window mouseLocationOutsideOfEventStream];
    NSPoint viewPt = [mw->view convertPoint:winPt fromView:nil];
    if (NSPointInRect(viewPt, mw->view.bounds)) {
      [mw->cursor set];
    }
  }
}

// ---------------------------------------------------------------------------
// Screen C ABI
// ---------------------------------------------------------------------------

extern "C" int minifb_macos_screen_count() {
  @autoreleasepool {
    return static_cast<int>([[NSScreen screens] count]);
  }
}

extern "C" bool minifb_macos_screen_info(
    int idx, MacScreenInfo *out, char *name_buf, size_t name_cap) {
  @autoreleasepool {
    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (idx < 0 || idx >= static_cast<int>(screens.count) || !out) return false;
    NSScreen *scr = screens[idx];
    CGFloat ph = screens[0].frame.size.height;
    NSRect f = scr.frame;
    NSRect v = scr.visibleFrame;

    out->x = f.origin.x;
    out->y = ph - (f.origin.y + f.size.height);
    out->w = f.size.width;
    out->h = f.size.height;
    out->work_x = v.origin.x;
    out->work_y = ph - (v.origin.y + v.size.height);
    out->work_w = v.size.width;
    out->work_h = v.size.height;
    out->scale = static_cast<float>(scr.backingScaleFactor);

    if (name_buf && name_cap > 0) {
      NSString *name = [scr localizedName];
      const char *utf8 = name ? [name UTF8String] : "";
      if (!utf8) utf8 = "";
      size_t len = std::min(std::strlen(utf8), name_cap - 1);
      std::memcpy(name_buf, utf8, len);
      name_buf[len] = '\0';
    }
    return true;
  }
}
