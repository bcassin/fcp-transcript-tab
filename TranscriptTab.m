// Transcript Tab — Premiere-style text-based editing as a fifth tab in Final Cut Pro's inspector.
// A SpliceKit plugin (https://github.com/elliotttate/SpliceKit). Built for FCP 12.4 + SpliceKit 3.3.9;
// it uses FCP's private classes, so other versions may need changes.
// Copyright (c) 2026 Inner Parakeet. MIT License (see LICENSE).
#import <dlfcn.h>
#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <NaturalLanguage/NaturalLanguage.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kTabIdent = @"SKInspectorTabTranscriptIdentifier";
static NSString *kLog = @"/tmp/transcript-tab.log";
static void TLog(NSString *fmt, ...) {
    va_list a; va_start(a, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:a]; va_end(a);
    FILE *f = fopen(kLog.UTF8String, "a");
    if (f) { fprintf(f, "%s\n", s.UTF8String); fclose(f); }
}

@interface FFInspectorModule : NSResponder
- (void)setCurrentItems:(id)items;
- (void)setView:(NSView *)view;
- (NSView *)view;
@end

// Does `obj` answer `sel` with a CMTimeRange? Checked once per (class, selector) with the method
// signature, then called directly through objc_msgSend (arm64 returns the 48-byte struct through
// the same entry point). v78: this replaced an NSInvocation per call, which dominated refresh time.
static BOOL SKReturnsRange(id obj, SEL sel) {
    struct SKRangeCacheEntry { Class cls; SEL sel; BOOL ok; };
    static struct SKRangeCacheEntry cache[48]; static int n;
    Class c = object_getClass(obj);
    for (int i = 0; i < n; i++) if (cache[i].cls == c && cache[i].sel == sel) return cache[i].ok;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    BOOL ok = sig && sig.methodReturnLength == sizeof(CMTimeRange);
    if (n < 48) { cache[n].cls = c; cache[n].sel = sel; cache[n].ok = ok; n++; }
    return ok;
}
static CMTimeRange SKTimeRange(id obj) {
    static SEL sel; if (!sel) sel = NSSelectorFromString(@"timeRange");
    if (!SKReturnsRange(obj, sel)) return kCMTimeRangeZero;
    return ((CMTimeRange(*)(id,SEL))objc_msgSend)(obj, sel);
}

// One rendered word: where it sits in the text view, in the source media and on the timeline.
@interface SKWord : NSObject
@property (nonatomic) NSRange range;
@property (nonatomic) double srcStart, srcEnd;
@property (nonatomic) double origStart, origEnd;   // FCP's own times (keys for corrections and speaker overrides)
@property (nonatomic) double tlStart, tlEnd;   // NAN when the word has no timeline position (source view)
@property (nonatomic) BOOL pause;              // a silence item rather than a spoken word
@property (nonatomic) BOOL filler;             // um / uh and friends
@property (nonatomic, copy) NSString *speaker;   // display name, nil when unknown
@property (nonatomic, copy) NSString *mediaPath; // source file the word comes from
@property (nonatomic, copy) NSString *original;  // the transcript's text for the word (always FCP's since v104)
@property (nonatomic, copy) NSString *text;      // what we show: the original or a correction
@property (nonatomic) BOOL paragraphStart;       // first word of a phrase paragraph
@property (nonatomic, strong) id sourceClip;     // browser clip the word belongs to (source view only)
@property (nonatomic) CMTime clipOrigin;         // that clip's start time, i.e. its media timecode origin
@property (nonatomic) CMTime clipFrame;          // that clip's frame duration (may differ from the project's)
@property (nonatomic) BOOL nested;               // v129: from inside a compound / multicam clip
@property (nonatomic) double clipShift;          // v129: add to srcStart for the time since the start of the browser clip shown (0 unless nested)
@property (nonatomic, strong) id connectedClip;  // timeline view: the connected clip the word is from (nil = primary storyline)
@end
@implementation SKWord
// What the word's times count from in source view: its file, or the compound / multicam clip around it.
- (NSString *)sourceKey { return self.nested && self.sourceClip ? [NSString stringWithFormat:@"%p", self.sourceClip] : self.mediaPath ?: @""; }
- (NSString *)sourceName {
    if (self.nested && self.sourceClip) @try { NSString *n = [self.sourceClip valueForKey:@"displayName"]; if (n.length) return n; } @catch (id e) {}
    return [[self.mediaPath lastPathComponent] stringByDeletingPathExtension] ?: @"";
}
@end

@class SKInspectorModuleTranscript;
@interface SKSelectionLayoutManager : NSLayoutManager
@property (nonatomic, weak) NSTextView *selView;
@property (nonatomic) CGFloat textLeft;   // x of the text column (container coordinates); the selection never starts left of it
@end
@implementation SKSelectionLayoutManager
// v119: the selection is painted here, per line from the first to the last selected glyph, in FCP's
// slate-blue; wrapped lines no longer start in the timecode gutter, and it looks the same focused or not.
- (BOOL)sk_isSystemSelectionColor:(NSColor *)c {
    if (!c) return NO;
    for (NSColor *sc in @[NSColor.selectedTextBackgroundColor, NSColor.unemphasizedSelectedTextBackgroundColor]) {
        NSColor *x = [c colorUsingColorSpace:NSColorSpace.sRGBColorSpace], *y = [sc colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        if (x && y && fabs(x.redComponent - y.redComponent) < 0.01 && fabs(x.greenComponent - y.greenComponent) < 0.01 &&
            fabs(x.blueComponent - y.blueComponent) < 0.01 && fabs(x.alphaComponent - y.alphaComponent) < 0.01) return YES;
    }
    return NO;
}
// Skip the system's own selection fills (focused or not); the selection is drawn in drawBackgroundForGlyphRange.
- (void)fillBackgroundRectArray:(const NSRect *)rects count:(NSUInteger)n forCharacterRange:(NSRange)cr color:(NSColor *)color {
    if ([self sk_isSystemSelectionColor:color]) return;
    [super fillBackgroundRectArray:rects count:n forCharacterRange:cr color:color];
}
- (void)drawBackgroundForGlyphRange:(NSRange)glyphsToShow atPoint:(NSPoint)origin {
    [super drawBackgroundForGlyphRange:glyphsToShow atPoint:origin];
    NSTextView *tv = self.selView;
    NSRange sel = tv.selectedRange;
    if (!tv || sel.length == 0) return;
    // v123: one block like a macOS text selection: middle lines run from the text column to the right
    // edge, the first line starts at the first selected word, the last line ends at the last one, and
    // each line reaches down to the next (no gaps, no stair steps).
    NSRange gsel = [self glyphRangeForCharacterRange:sel actualCharacterRange:NULL];
    if (gsel.length == 0 || NSIntersectionRange(gsel, glyphsToShow).length == 0) return;
    NSMutableArray<NSValue *> *lines = [NSMutableArray array];
    __block CGFloat rightEdge = 0;
    [self enumerateLineFragmentsForGlyphRange:gsel usingBlock:^(NSRect r, NSRect used, NSTextContainer *tc, NSRange lg, BOOL *stop) {
        NSRange part = NSIntersectionRange(lg, gsel);
        if (part.length == 0) return;
        NSRect b = [self boundingRectForGlyphRange:part inTextContainer:tc];
        rightEdge = tc.size.width - tc.lineFragmentPadding;
        [lines addObject:[NSValue valueWithRect:NSMakeRect(b.origin.x, r.origin.y, NSMaxX(b), NSMaxY(r))]];   // x0, y0, x1, y1
    }];
    if (!lines.count) return;
    [[NSColor colorWithSRGBRed:0x53/255.0 green:0x5F/255.0 blue:0x7D/255.0 alpha:1] setFill];
    CGFloat left = self.textLeft;
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSRect v = lines[i].rectValue;
        CGFloat x0 = i == 0 ? MAX(left, v.origin.x) : left;
        CGFloat x1 = i + 1 == lines.count ? MAX(x0, v.size.width) : MAX(rightEdge, x0);
        CGFloat y0 = v.origin.y, y1 = i + 1 < lines.count ? lines[i + 1].rectValue.origin.y : v.size.height;
        if (x1 <= x0 || y1 <= y0) continue;
        NSRectFill(NSMakeRect(x0 + origin.x, y0 + origin.y, x1 - x0, y1 - y0));
    }
}
@end

// v124: help + Export live in FCP's own inspector footer bar (FFInspectorTabModule moduleFooterAccessoryView,
// an empty 28 pt view for our tab), not in a second bar of ours. The host stays in that view; its contents
// show only while the Transcript tab is on screen with a transcript (checked before each draw, no flicker).
@interface SKFooterHost : NSView
@property (nonatomic, weak) id module;
- (BOOL)sk_shouldShow;
@end

@interface SKTranscriptTextView : NSTextView
@property (nonatomic, weak) SKInspectorModuleTranscript *module;
- (BOOL)sk_handleClickAtViewPoint:(NSPoint)p;
@end

// Inspector-style section header (v63): bold title on the inspector ground, "Hide" / "Show" at
// the right while the pointer is over it, click anywhere to fold the section.
@interface SKSectionHeaderView : NSView
@property (nonatomic, copy) NSString *sectionID;
@property (nonatomic, weak) id owner;
@property (nonatomic, strong) NSTextField *titleLabel, *hideLabel;
@property (nonatomic) BOOL collapsed;
@property (nonatomic) BOOL topLine;           // v110: 2 px #2D2D2D separator above the header (not on the first)
@end

// Speaker color picker (v64), drawn like FCP's role color picker: a dark rounded panel with a
// pointer on its right edge and the 2 x 9 role palette as touching swatches.
@interface SKRoleColorPicker : NSView
@property (nonatomic) NSInteger selected, hover;
@property (nonatomic) CGFloat arrowY;                         // pointer position, from the top
@property (nonatomic, copy) void (^onPick)(NSInteger index);
@end

// Flat fill (the lighter gray behind parameter rows, the footer band), with optional row separators.
@interface SKFillView : NSView
@property (nonatomic, strong) NSColor *fill;
@property (nonatomic) CGFloat rowHeight;     // > 0: draw a separator between rows of this height
@property (nonatomic) BOOL topLine;          // a line along the top edge
@property (nonatomic, strong) NSColor *lineColor;   // v110: its color (default #141414)
@property (nonatomic) CGFloat lineHeight;           // v110: its thickness (default 1)
@end

@interface SKInspectorModuleTranscript : FFInspectorModule <NSTextFieldDelegate, NSSearchFieldDelegate>
@property (nonatomic, strong) SKTranscriptTextView *textView;
@property (nonatomic, strong) NSScrollView *scroll;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSArray<SKWord *> *words;      // items drawn in the text view
@property (nonatomic, strong) NSArray<SKWord *> *allItems;   // every timeline item in order, including filtered-out ones
@property (nonatomic, strong) NSArray<NSString *> *mediaPaths;
@property (nonatomic, copy) NSString *timelineName;   // project name in timeline view, else nil (export file name)
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *proxyPaths;   // media path -> FCP proxy file, when one exists
@property (nonatomic, strong) NSPopUpButton *speakerPopup, *assignPopup;
@property (nonatomic, strong) NSButton *detectButton;
@property (nonatomic, strong) NSSearchField *searchField;
@property (nonatomic, strong) NSTextField *replaceField, *findCount, *editField;
@property (nonatomic, strong) NSButton *prevButton, *nextButton, *replaceButton, *replaceAllButton;
@property (nonatomic, strong) NSArray<NSValue *> *findMatches;
@property (nonatomic) NSInteger findIndex;
@property (nonatomic, strong) SKWord *editingWord;
@property (nonatomic, copy) NSString *editingSpeaker;          // set while a speaker name is being renamed
@property (nonatomic, strong) NSArray<NSArray *> *labelRanges; // @[NSValue range, name] for each speaker label drawn
@property (nonatomic, strong) NSPopUpButton *exportPopup;
@property (nonatomic, strong) NSButton *captionsButton;
@property (nonatomic, strong) NSButton *helpButton;
@property (nonatomic, strong) NSButton *transcribeButton;   // under the "no transcript yet" line (v62)
@property (nonatomic, strong) NSSegmentedControl *sizeControl;
@property (nonatomic, strong) NSPopUpButton *thresholdPopup;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections;   // @{id, header, box?, rows?} top to bottom (v63)
@property (nonatomic, strong) SKFillView *footer;
@property (nonatomic, strong) NSStackView *footerStack;
@property (nonatomic, strong) NSView *footerHost;
- (BOOL)sk_isShowing;
@property (nonatomic, strong) NSPopUpButton *timecodePopup;
@property (nonatomic, strong) NSButton *barsCheckbox;
@property (nonatomic, strong) NSButton *timingCheckbox;   // View › Word timing (v81)
@property (nonatomic, strong) NSView *emptyView;                // v110: the no-transcript / transcribing / failed view
@property (nonatomic, strong) NSImageView *emptyIcon;
@property (nonatomic, strong) NSTextField *emptyTitleLabel, *emptyBodyLabel;
@property (nonatomic, strong) NSProgressIndicator *emptySpinner;
@property (nonatomic) NSInteger emptyKind;                       // 0 none, 1 no transcript, 2 transcribing, 3 failed
@property (nonatomic, strong) NSPopUpButton *languagePopup;   // Transcript › Language (v104)
@property (nonatomic, strong) NSButton *darkCheckbox;   // View › Background: dark instead of the row gray (v74)
@property (nonatomic, strong) NSArray<NSArray *> *blocks;        // @[NSValue range name…last word, NSColor] per speaker run
@property (nonatomic, strong) NSArray<NSValue *> *pauseRanges;   // pause items, drawn as capsules
@property (nonatomic) CGFloat barX;                              // color bar x, in text-container coordinates
@property (nonatomic, strong) NSPanel *colorPanel;               // the open speaker color picker, if any
@property (nonatomic, strong) id colorLocalMonitor, colorGlobalMonitor;
@property (nonatomic) NSUInteger menuIndex;                      // character the last right-click menu was for
@property (nonatomic, strong) NSButton *colorWheelButton;        // FCP's role color circle, beside the speaker name under the pointer (v68)
@property (nonatomic, copy) NSString *hoverSpeaker;              // the name that circle belongs to
@property (nonatomic, strong) NSArray<NSButton *> *sourceButtons;
@property (nonatomic) BOOL sourceMarked;
@property (nonatomic) NSRange highlighted;
@property (nonatomic, strong) NSView *container;
@property (nonatomic, strong) NSButton *fillerButton, *pauseButton;
@property (nonatomic) BOOL built;
@property (nonatomic) NSUInteger tickCount;
@property (nonatomic, copy) NSString *renderedSignature, *renderedKey;
@property (nonatomic) BOOL needsRefresh, refreshQueued;   // v78: coalesced, visible-only redraws
- (void)sk_refresh;
- (void)sk_requestRefresh;
- (BOOL)sk_deleteAllFillers:(BOOL)fillers;
- (NSArray<SKWord *> *)sk_selectedWords;
- (void)sk_rebuildSpeakerMenus:(NSArray<NSString *> *)names;
- (void)sk_setFilter:(NSString *)name;
- (void)sk_detectSpeakers:(id)sender;
- (BOOL)sk_assignSpeaker:(NSString *)name;
- (NSArray<SKWord *> *)sk_selectedSpokenWords;
- (NSString *)sk_copyText;
- (BOOL)sk_copyToPasteboard;
- (NSMenu *)sk_contextMenuAtIndex:(NSUInteger)idx;
- (BOOL)sk_renameSpeaker:(NSString *)old to:(NSString *)new;
- (void)sk_beginEditingWord:(SKWord *)w;
- (void)sk_endEditing:(BOOL)commit;
- (NSString *)sk_speakerLabelAtIndex:(NSUInteger)idx;
- (void)sk_beginEditingSpeakerAtIndex:(NSUInteger)idx;
- (void)sk_updateFind:(BOOL)reveal;
- (void)sk_findStep:(NSInteger)delta;
- (NSUInteger)sk_replaceAll:(BOOL)all;
- (void)sk_focusSearch;
- (SKWord *)sk_wordAtIndex:(NSUInteger)idx;
- (BOOL)sk_export:(NSInteger)kind toPath:(NSString *)path;
- (BOOL)sk_createCaptions:(id)sender;
- (void)sk_openManual:(id)sender;
- (BOOL)sk_seekSourceWord:(SKWord *)w;
- (BOOL)sk_markSourceSelection;
- (void)sk_updateSourceButtons;
- (BOOL)sk_editSource:(NSString *)kind;
- (void)sk_tickSource:(SKWord *)sample;
- (void)sk_reattachIfNeeded;
- (void)sk_focusPlaybackOwner;
- (NSSegmentedControl *)sk_makeSizeControl;
- (void)sk_sizeChanged:(NSSegmentedControl *)sender;
- (void)sk_applyControlScale;
- (void)sk_layoutSections;
- (void)sk_toggleSection:(NSString *)sid;
- (void)sk_drawDecorationsInRect:(NSRect)dirty;
- (void)sk_showColorPickerFor:(NSString *)name anchor:(NSPoint)anchor;
- (void)sk_hoverAtViewPoint:(NSPoint)p;
- (void)sk_closeColorPicker;
- (void)sk_tick;
- (BOOL)sk_clickedCharacterAtIndex:(NSUInteger)idx;
- (void)sk_snapSelectionToWords;
- (BOOL)sk_deleteSelectionLift:(BOOL)lift;
@end

static __weak id gTabModule;                          // FCP's FFInspectorTabModule (set from the ids hook)
static __weak SKInspectorModuleTranscript *gModule;   // live module instance
static NSArray *gItems;                               // last items FCP asked the tab controller about
static NSMapTable *gTranscribeState;                  // asset -> @"running" or a failure reason (on-demand transcription)
static NSRange gRetryRange = {NSNotFound, 0};         // the blank line the Transcribe / Try again button sits on
static NSString *gTranscribeLabel;                    // that button's title
static NSArray *gUntranscribedClips, *gUntranscribedAssets;   // what that link would transcribe (from the last render)
static NSMutableDictionary *gSpeakers;                // media path -> speaker data (see Speakers)
static NSString *gSpeakerFilter;                      // display name to show exclusively, or nil
static BOOL gDetecting;
// Transcript text size: 1.0 (FCP's normal inspector size), 1.25 or 1.5. Remembered in user defaults.
static NSString *const kSKTextScaleKey = @"SKTranscriptTabTextScale";
static const double kSKTextScales[] = {1.0, 1.25, 1.5};
static double SKTextScale(void) {
    double v = [[NSUserDefaults standardUserDefaults] doubleForKey:kSKTextScaleKey];
    return v >= 1.0 && v <= 1.5 ? v : 1.0;
}
static CGFloat SKPt(CGFloat base) { return round(base * SKTextScale()); }
static double gPauseThreshold = 0.5;                  // shortest silence shown as a pause item, seconds

#pragma mark - FCP helpers

static id SKTimelineModule(void) {
    id delegate = [NSApp delegate];
    SEL aec = NSSelectorFromString(@"activeEditorContainer"), tm = NSSelectorFromString(@"timelineModule");
    if (![delegate respondsToSelector:aec]) return nil;
    id container = ((id(*)(id,SEL))objc_msgSend)(delegate, aec);
    return [container respondsToSelector:tm] ? ((id(*)(id,SEL))objc_msgSend)(container, tm) : nil;
}

static void SKTimelineAction(NSString *selName) {
    id tl = SKTimelineModule();
    SEL sel = NSSelectorFromString(selName);
    if ([tl respondsToSelector:sel]) ((void(*)(id,SEL,id))objc_msgSend)(tl, sel, nil);
    else if (![NSApp sendAction:sel to:nil from:nil]) TLog(@"nothing handled %@", selName);   // window-level commands such as goToTimeline:
}

static BOOL SKInvokeRange(id obj, NSString *selName, id arg, CMTimeRange *out) {
    SEL sel = NSSelectorFromString(selName);
    if (!SKReturnsRange(obj, sel)) return NO;
    *out = ((CMTimeRange(*)(id,SEL,id))objc_msgSend)(obj, sel, arg);
    return YES;
}

// The timeline's player clock (its FFContext), which tracks playback frame by frame — the same
// source the browser view follows. Falls back to the timeline module's currentSequenceTime.
static id SKTimelineContext(void) {
    id tl = SKTimelineModule();
    return [tl respondsToSelector:@selector(context)] ? ((id(*)(id,SEL))objc_msgSend)(tl, @selector(context)) : nil;
}
static double SKPlayheadSeconds(void) {
    id ctx = SKTimelineContext();
    if ([ctx respondsToSelector:NSSelectorFromString(@"time")]) {
        CMTime t = ((CMTime(*)(id,SEL))objc_msgSend)(ctx, NSSelectorFromString(@"time"));
        if (CMTIME_IS_NUMERIC(t)) return CMTimeGetSeconds(t);
    }
    id tl = SKTimelineModule();
    SEL sel = NSSelectorFromString(@"currentSequenceTime");
    if (![tl respondsToSelector:sel]) return -1;
    return CMTimeGetSeconds(((CMTime(*)(id,SEL))objc_msgSend)(tl, sel));
}
static BOOL SKTimelinePlaying(void) {
    id ctx = SKTimelineContext();
    return [ctx respondsToSelector:NSSelectorFromString(@"rate")] && ((double(*)(id,SEL))objc_msgSend)(ctx, NSSelectorFromString(@"rate")) != 0;
}

// The sequence's frame duration, or 1/600s if it can't be read.
static CMTime SKFrameDuration(void) {
    id tl = SKTimelineModule();
    SEL fdSel = NSSelectorFromString(@"sequenceFrameDuration");
    if ([tl respondsToSelector:fdSel]) {
        CMTime fd = ((CMTime(*)(id,SEL))objc_msgSend)(tl, fdSel);
        if (fd.timescale > 0 && fd.value > 0) return fd;
    }
    return CMTimeMake(1, 600);
}

// Seconds -> frame-aligned CMTime. direction > 0 picks the first frame at or after the time,
// < 0 the last frame at or before it, 0 the nearest.
static CMTime SKFrameTime(double seconds, int direction) {
    CMTime fd = SKFrameDuration();
    double frames = seconds * fd.timescale / fd.value;
    int64_t n = direction > 0 ? (int64_t)ceil(frames - 1e-6) : direction < 0 ? (int64_t)floor(frames + 1e-6) : (int64_t)llround(frames);
    return CMTimeMake(MAX(n, 0) * fd.value, fd.timescale);
}

static void SKSeek(double seconds) {
    id tl = SKTimelineModule();
    SEL set = NSSelectorFromString(@"setPlayheadTime:");
    if ([tl respondsToSelector:set]) ((void(*)(id,SEL,CMTime))objc_msgSend)(tl, set, SKFrameTime(seconds, 1));
}

// Clips in the open project's primary storyline, in timeline order.
static NSArray *SKPrimaryItems(void) {
    @try {
        id tl = SKTimelineModule();
        id sequence = [tl respondsToSelector:@selector(sequence)] ? ((id(*)(id,SEL))objc_msgSend)(tl, @selector(sequence)) : nil;
        id primary = [sequence respondsToSelector:NSSelectorFromString(@"primaryObject")] ? [sequence valueForKey:@"primaryObject"] : nil;
        id items = [primary valueForKey:@"containedItems"];
        return [items isKindOfClass:[NSArray class]] ? items : nil;
    } @catch (id e) { return nil; }
}

// v103: retime. Source seconds per timeline second for a retimed item (1 for everything else).
static BOOL SKUntimedClippedStart(id clip, double *start) {
    CMTimeRange u;
    if (SKInvokeRange(clip, @"untimedClippedRange", nil, &u) && CMTIME_IS_NUMERIC(u.start)) { *start = CMTimeGetSeconds(u.start); return YES; }
    return NO;
}
static double SKClipRate(id clip) {
    @try {
        SEL rs = NSSelectorFromString(@"isRetimed");
        if (![clip respondsToSelector:rs] || !((BOOL(*)(id,SEL))objc_msgSend)(clip, rs)) return 1;
        CMTimeRange c, u;
        if (SKInvokeRange(clip, @"clippedRange", nil, &c) && SKInvokeRange(clip, @"untimedClippedRange", nil, &u)
            && CMTIME_IS_NUMERIC(c.duration) && CMTIME_IS_NUMERIC(u.duration) && CMTimeGetSeconds(c.duration) > 0) {
            double r = CMTimeGetSeconds(u.duration) / CMTimeGetSeconds(c.duration);
            if (r > 0.01 && r < 100 && fabs(r - 1) > 1e-4) return r;
        }
    } @catch (id e) {}
    return 1;
}

// Where a primary-storyline clip sits: its start on the timeline, and where its trim begins in
// the media. FCP's transcript word times count from the start of the file, while a clip's
// ranges are in its own time, which starts at the camera timecode (e.g. 19:14:00:00); the
// unclipped range's start is that origin, so subtracting it puts the trim in word time.
static BOOL SKClipPlacement(id clip, double *tlStart, double *trimStart, double *duration) {
    @try {
        id tl = SKTimelineModule();
        id sequence = ((id(*)(id,SEL))objc_msgSend)(tl, @selector(sequence));
        id primary = [sequence valueForKey:@"primaryObject"];
        CMTimeRange eff, clipped = kCMTimeRangeZero, unclipped = kCMTimeRangeZero;
        if (!SKInvokeRange(primary, @"effectiveRangeOfObject:", clip, &eff)) return NO;
        SKInvokeRange(clip, @"clippedRange", nil, &clipped);
        SKInvokeRange(clip, @"unclippedRange", nil, &unclipped);
        *tlStart = CMTimeGetSeconds(eff.start);
        *duration = CMTimeGetSeconds(eff.duration);
        *trimStart = CMTimeGetSeconds(clipped.start) - CMTimeGetSeconds(unclipped.start);
        // v103: a retimed item (e.g. 25 fps media conformed into a 24 fps project plays 25/24 fast)
        // keeps clippedRange/unclippedRange in timeline-speed time, but media and transcripts are in
        // source time: take the trim from the untimed ranges (the rate comes from SKClipRate).
        double rate = SKClipRate(clip), us = 0;
        if (rate != 1 && SKUntimedClippedStart(clip, &us)) {
            CMTimeRange uu = kCMTimeRangeZero;
            if (SKInvokeRange(clip, @"untimedUnclippedRange", nil, &uu) && CMTIME_IS_NUMERIC(uu.start)) *trimStart = us - CMTimeGetSeconds(uu.start);
        }
        return *duration > 0;
    } @catch (id e) { TLog(@"placement threw %@", e); return NO; }
}

static NSArray *SKAssetsForItem(id item);
// Connected clips (v76). Their words are shown only where the primary storyline is a gap, so
// primary dialogue is never interrupted and nothing overlaps. Gaps as {start, end} seconds.
static NSArray<NSValue *> *SKPrimaryGaps(NSArray *primary) {
    NSMutableArray *gaps = [NSMutableArray array];
    for (id it in primary) {
        if (![NSStringFromClass([it class]) containsString:@"Gap"]) continue;
        double a = 0, t = 0, d = 0;
        if (SKClipPlacement(it, &a, &t, &d)) [gaps addObject:[NSValue valueWithPoint:NSMakePoint(a, a + d)]];
    }
    return gaps;
}
static BOOL SKTimeInGaps(NSArray<NSValue *> *gaps, double t) {
    for (NSValue *v in gaps) if (t >= v.pointValue.x - 1e-4 && t < v.pointValue.y + 1e-4) return YES;
    return NO;
}
static BOOL SKCallBool(id obj, NSString *sel) {
    SEL s = NSSelectorFromString(sel);
    return [obj respondsToSelector:s] && ((BOOL(*)(id,SEL))objc_msgSend)(obj, s);
}
// Connected clips (and clips inside connected storylines) with media that overlap a primary gap,
// each as @{clip, tl, trim, dur} in timeline seconds (trim = where the visible part starts in the media).
// v101: is this item anywhere in the open timeline — primary, connected to a primary item, or
// inside a connected storyline? Inspector items that are (a camera angle connected on top, a
// title…) keep the timeline view; before, only connected clips over gaps did, so a connected
// angle under the playhead flipped the tab to that clip's own transcript, and a text selection
// there sent the timeline clip to the browser, which crashed FCP (-sequenceRecord).
static BOOL SKIsTimelineItem(id item, NSArray *primary) {
    if (!item) return NO;
    if ([primary containsObject:item]) return YES;
    @try {
        for (id p in primary) {
            id anchored = [p respondsToSelector:NSSelectorFromString(@"anchoredItems")] ? [p valueForKey:@"anchoredItems"] : nil;
            NSArray *list = [anchored isKindOfClass:[NSSet class]] ? [(NSSet *)anchored allObjects] : [anchored isKindOfClass:[NSArray class]] ? anchored : @[];
            for (id a in list) {
                if (a == item) return YES;
                if (SKCallBool(a, @"isConnectedStoryline"))
                    for (id inner in [a valueForKey:@"containedItems"]) if (inner == item) return YES;
            }
        }
    } @catch (id e) {}
    return NO;
}

static NSArray<NSDictionary *> *SKConnectedOverGaps(NSArray *primary, NSArray<NSValue *> *gaps) {
    NSMutableArray *out = [NSMutableArray array];
    if (!gaps.count) return out;
    @try {
        id seq = ((id(*)(id,SEL))objc_msgSend)(SKTimelineModule(), @selector(sequence));
        id prim = [seq valueForKey:@"primaryObject"];
        void (^add)(id, double, double) = ^(id item, double start, double dur) {
            if (dur <= 0 || !SKAssetsForItem(item).count) return;
            BOOL overGap = NO;
            for (NSValue *g in gaps) if (start < g.pointValue.y - 1e-4 && start + dur > g.pointValue.x + 1e-4) { overGap = YES; break; }
            if (!overGap) return;
            CMTimeRange clipped = kCMTimeRangeZero, unclipped = kCMTimeRangeZero;
            SKInvokeRange(item, @"clippedRange", nil, &clipped);
            SKInvokeRange(item, @"unclippedRange", nil, &unclipped);
            [out addObject:@{@"clip": item, @"tl": @(start), @"dur": @(dur),
                             @"trim": @(CMTimeGetSeconds(clipped.start) - CMTimeGetSeconds(unclipped.start))}];
        };
        for (id p in primary) {
            id anchored = [p respondsToSelector:NSSelectorFromString(@"anchoredItems")] ? [p valueForKey:@"anchoredItems"] : nil;
            NSArray *list = [anchored isKindOfClass:[NSSet class]] ? [(NSSet *)anchored allObjects] : [anchored isKindOfClass:[NSArray class]] ? anchored : @[];
            for (id a in list) {
                NSString *cls = NSStringFromClass([a class]);
                if ([cls containsString:@"Caption"] || [cls containsString:@"Marker"]) continue;
                CMTimeRange eff;
                if (!SKInvokeRange(prim, @"effectiveRangeOfObject:", a, &eff)) continue;
                double start = CMTimeGetSeconds(eff.start), dur = CMTimeGetSeconds(eff.duration);
                if (SKCallBool(a, @"isConnectedStoryline")) {
                    // Clips inside a connected storyline: their range in the storyline's own time,
                    // shifted to where the storyline sits on the timeline.
                    CMTimeRange sc = kCMTimeRangeZero; SKInvokeRange(a, @"clippedRange", nil, &sc);
                    for (id inner in [a valueForKey:@"containedItems"]) {
                        CMTimeRange ie;
                        if (!SKInvokeRange(a, @"effectiveRangeOfObject:", inner, &ie)) continue;
                        add(inner, start + CMTimeGetSeconds(ie.start) - CMTimeGetSeconds(sc.start), CMTimeGetSeconds(ie.duration));
                    }
                } else add(a, start, dur);
            }
        }
    } @catch (id e) { TLog(@"connected clips threw %@", e); }
    return out;
}

// The FCP proxy file for an asset, if FCP has one on disk. Proxies keep every audio channel and
// the original's timing, and are a fraction of the size, so audio comes out of them far faster
// (39 min: ~7 s from the proxy vs ~145 s from a 4K MXF on the same drive).
static NSString *SKProxyPathUncached(id asset) {
    @try {
        SEL avail = NSSelectorFromString(@"proxyAvailable"), rep = NSSelectorFromString(@"proxyMediaRep");
        if (![asset respondsToSelector:avail] || !((BOOL(*)(id,SEL))objc_msgSend)(asset, avail) || ![asset respondsToSelector:rep]) return nil;
        id mediaRep = ((id(*)(id,SEL))objc_msgSend)(asset, rep);
        NSURL *url = [mediaRep respondsToSelector:NSSelectorFromString(@"fileURL")] ? [mediaRep valueForKey:@"fileURL"] : nil;
        NSString *path = [url.path stringByResolvingSymlinksInPath];
        return path && [[NSFileManager defaultManager] fileExistsAtPath:path] ? path : nil;
    } @catch (id e) { return nil; }
}

static NSString *SKProxyPath(id asset) {
    static NSMapTable *cache; static CFAbsoluteTime born;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!cache || now - born > 900) { cache = [NSMapTable strongToStrongObjectsMapTable]; born = now; }
    id hit = [cache objectForKey:asset];
    if (hit) return [hit isKindOfClass:[NSNull class]] ? nil : hit;
    NSString *p = SKProxyPathUncached(asset);
    [cache setObject:p ?: (id)[NSNull null] forKey:asset];
    return p;
}

static NSArray *SKAssetsForItem(id item) {
    if (![item respondsToSelector:NSSelectorFromString(@"assets")]) return @[];
    id a = [item valueForKey:@"assets"];
    return [a isKindOfClass:[NSSet class]] ? [(NSSet *)a allObjects] : @[];
}

// v102: synced clips. A multi-asset clip (camera file + recorder WAV) holds each file at its own
// place; FCP's word times count from the start of THAT file. Find the media component that holds
// `asset` and return where second 0 of its file lands in the outer clip's time base.
static NSString *SKMediaPath(id asset);
static BOOL SKFindComponentForAsset(id node, id asset, int depth, id *found) {
    if (!node || depth > 6) return NO;
    @try {
        NSString *cn = NSStringFromClass([node class]);
        if ([cn containsString:@"MediaComponent"]) {
            NSArray *as = SKAssetsForItem(node);
            if ([as containsObject:asset]) { *found = node; return YES; }
        }
        for (NSString *key in @[@"containedItems", @"anchoredItems"]) {
            if (![node respondsToSelector:NSSelectorFromString(key)]) continue;
            id items = [node valueForKey:key];
            if (![items isKindOfClass:[NSArray class]] && ![items isKindOfClass:[NSSet class]]) continue;
            for (id c in items) if (SKFindComponentForAsset(c, asset, depth + 1, found)) return YES;
        }
    } @catch (id e) {}
    return NO;
}
static BOOL SKAssetOriginInClip(id clip, id asset, double *origin) {
    static NSMapTable *cache;   // clip -> (asset -> NSNumber or NSNull)
    if (!cache) cache = [NSMapTable weakToStrongObjectsMapTable];
    NSMapTable *per = [cache objectForKey:clip];
    if (!per) { per = [NSMapTable weakToStrongObjectsMapTable]; [cache setObject:per forKey:clip]; }
    id hit = [per objectForKey:asset];
    if (hit) { if ([hit isKindOfClass:[NSNull class]]) return NO; *origin = [hit doubleValue]; return YES; }
    BOOL ok = NO; double val = 0;
    @try {
        id root = clip;
        if ([clip respondsToSelector:NSSelectorFromString(@"primaryObject")]) {
            id p = [clip valueForKey:@"primaryObject"];
            if (p) root = p;
        }
        id comp = nil;
        if (SKFindComponentForAsset(root, asset, 0, &comp) && comp) {
            CMTimeRange un = kCMTimeRangeZero;
            if (SKInvokeRange(comp, @"unclippedRange", nil, &un) && CMTIME_IS_NUMERIC(un.start)) {
                // v103: file start (the component's local time) plus the local-to-parent offset of the
                // component and of every ancestor below the outer item (the item's own offset, and its
                // retime, are the item's business: they map timeline time, not where media sits in it).
                SEL ltop = NSSelectorFromString(@"localToParentOffset"), pi = NSSelectorFromString(@"parentItem");
                double base = CMTimeGetSeconds(un.start), off = 0;
                BOOL reached = NO;
                NSMutableString *chain = [NSMutableString string];
                id n = comp;
                for (int d = 0; n && d < 16; d++) {
                    if (n == clip || n == root) { reached = YES; break; }
                    if ([n respondsToSelector:ltop]) {
                        CMTime o = ((CMTime(*)(id,SEL))objc_msgSend)(n, ltop);
                        if (CMTIME_IS_NUMERIC(o)) { off += CMTimeGetSeconds(o); [chain appendFormat:@" %@%+.6f", [n respondsToSelector:NSSelectorFromString(@"displayName")] ? [n valueForKey:@"displayName"] : @"?", CMTimeGetSeconds(o)]; }
                    }
                    n = [n respondsToSelector:pi] ? ((id(*)(id,SEL))objc_msgSend)(n, pi) : nil;
                }
                if (!reached) {   // not a descendant by parentItem: use the component's own offset only
                    off = 0;
                    if ([comp respondsToSelector:ltop]) { CMTime o = ((CMTime(*)(id,SEL))objc_msgSend)(comp, ltop); if (CMTIME_IS_NUMERIC(o)) off = CMTimeGetSeconds(o); }
                }
                val = base + off;
                ok = YES;
                double cstart = 0; CMTimeRange cr;
                if (SKInvokeRange(clip, @"clippedRange", nil, &cr)) cstart = CMTimeGetSeconds(cr.start);
                double ustart = cstart;
                SKUntimedClippedStart(clip, &ustart);
                TLog(@"asset origin: %@ in %@ = %.4f (file start %.6f + offsets%@ = %+.6f, chain %@; clip start %.4f, untimed %.4f, rate %.5f)", SKMediaPath(asset).lastPathComponent,
                     [clip respondsToSelector:NSSelectorFromString(@"displayName")] ? [clip valueForKey:@"displayName"] : [clip class], val, base,
                     reached ? @"" : @" (own only)", off, chain, cstart, ustart, SKClipRate(clip));
            }
        }
    } @catch (id e) { ok = NO; }
    [per setObject:ok ? (id)@(val) : (id)[NSNull null] forKey:asset];
    if (ok) *origin = val;
    return ok;
}
static BOOL SKAssetHasVideo(id asset) {
    SEL s = NSSelectorFromString(@"videoSourceCount");
    if (![asset respondsToSelector:s]) return YES;
    return ((long(*)(id,SEL))objc_msgSend)(asset, s) > 0;
}

@class SKRawWord;
// v129: compound and multicam clips. FCP's -assets lists every file somewhere inside them, but the
// clip itself holds no items: its content is another sequence (referencedSequence), where each file
// has its own position and trim. Before v129 the outer clip's trim was applied to every file, which
// put words in the wrong place or dropped them. SKNestedSegments walks that inner timeline and
// returns the stretches of media that play inside a window of the outer clip, in order, each as
//   @{asset, t0: start in the outer clip's own time, dur: length in that time,
//     trim: where it starts in the file (s), rate: file seconds per outer second}
// Same rule as the main timeline: the inner primary storyline speaks, connected clips fill in where
// it has nothing to say. A multicam clip uses its active audio angle(s).
static NSArray<NSArray<SKRawWord *> *> *SKPhrasesForAsset(id asset);
static NSArray *SKListOf(id obj, NSString *key) {
    if (![obj respondsToSelector:NSSelectorFromString(key)]) return @[];
    id v = [obj valueForKey:key];
    return [v isKindOfClass:[NSSet class]] ? [(NSSet *)v allObjects] : [v isKindOfClass:[NSArray class]] ? v : @[];
}
// v129: the files of the item itself. FCP's -assets also counts every clip attached to the item (even
// for a gap), so an interview with a talking clip connected to it listed both clips' words.
static NSArray *SKOwnAssets(id item) {
    if ([NSStringFromClass([item class]) containsString:@"Gap"]) return @[];
    NSArray *all = SKAssetsForItem(item);
    @try {
        NSMutableSet *attached = [NSMutableSet set];
        for (id a in SKListOf(item, @"anchoredItems")) [attached addObjectsFromArray:SKAssetsForItem(a)];
        if (!attached.count) return all;
        NSMutableArray *own = [NSMutableArray array];
        for (id a in all) {
            BOOL mine = ![attached containsObject:a];
            // The same file can be both the item's and an attached clip's: look inside the item.
            if (!mine) for (id c in SKListOf(item, @"containedItems")) { id comp = nil; if (SKFindComponentForAsset(c, a, 0, &comp)) { mine = YES; break; } }
            if (mine) [own addObject:a];
        }
        // A bare media component (no items inside) whose video and audio halves share one file.
        return own.count || SKListOf(item, @"containedItems").count ? own : all;
    } @catch (id e) { return all; }
}
static id SKNestedOwner(id clip) {   // the FFAnchoredClip / FFAnchoredAngle that references a sequence, or nil
    @try {
        SEL po = NSSelectorFromString(@"primaryObject"), rs = NSSelectorFromString(@"referencedSequence");
        id o = clip;
        if ([o respondsToSelector:po]) o = ((id(*)(id,SEL))objc_msgSend)(o, po) ?: clip;   // a browser clip is a sequence around it
        if ([o respondsToSelector:rs] && ((id(*)(id,SEL))objc_msgSend)(o, rs)) return o;
    } @catch (id e) {}
    return nil;
}
static double SKClippedStart(id item, double rate) {   // where an item's visible part starts, in its own (source-speed) time
    double s = 0; CMTimeRange c;
    if (rate != 1 && SKUntimedClippedStart(item, &s)) return s;
    return SKInvokeRange(item, @"clippedRange", nil, &c) && CMTIME_IS_NUMERIC(c.start) ? CMTimeGetSeconds(c.start) : 0;
}
static NSArray *SKActiveAudioAngles(id owner) {   // angle containers that supply the audio, the video's own angle first
    SEL find = NSSelectorFromString(@"angleObjectForAngleID:");
    if (![owner respondsToSelector:find]) return @[];
    NSString *video = [owner respondsToSelector:NSSelectorFromString(@"videoAngle")] ? [owner valueForKey:@"videoAngle"] : nil;
    NSMutableArray *ids = [[[SKListOf(owner, @"audioAngles") valueForKey:@"description"] sortedArrayUsingSelector:@selector(compare:)] mutableCopy];
    if (video && [ids containsObject:video]) { [ids removeObject:video]; [ids insertObject:video atIndex:0]; }
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *i in ids) { id a = ((id(*)(id,SEL,id))objc_msgSend)(owner, find, i); if (a) [out addObject:a]; }
    return out;
}
// Lay `extra` under `main`: keep only the parts of extra's stretches where main has no words.
static NSArray<NSDictionary *> *SKFillSegments(NSArray<NSDictionary *> *main, NSArray<NSDictionary *> *extra) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableArray *speaking = [NSMutableArray array];
    for (NSDictionary *m in main) if ([m[@"words"] boolValue]) [speaking addObject:m];
    for (NSDictionary *x in extra) {
        NSMutableArray<NSValue *> *parts = [NSMutableArray arrayWithObject:[NSValue valueWithPoint:NSMakePoint([x[@"t0"] doubleValue], [x[@"t0"] doubleValue] + [x[@"dur"] doubleValue])]];
        for (NSDictionary *m in speaking) {
            double a = [m[@"t0"] doubleValue], b = a + [m[@"dur"] doubleValue];
            NSMutableArray *next = [NSMutableArray array];
            for (NSValue *v in parts) {
                double p = v.pointValue.x, q = v.pointValue.y;
                if (b <= p || a >= q) { [next addObject:v]; continue; }
                if (a - p > 1e-3) [next addObject:[NSValue valueWithPoint:NSMakePoint(p, a)]];
                if (q - b > 1e-3) [next addObject:[NSValue valueWithPoint:NSMakePoint(b, q)]];
            }
            parts = next;
        }
        for (NSValue *v in parts) {
            NSMutableDictionary *d = [x mutableCopy];
            d[@"t0"] = @(v.pointValue.x); d[@"dur"] = @(v.pointValue.y - v.pointValue.x);
            d[@"trim"] = @([x[@"trim"] doubleValue] + (v.pointValue.x - [x[@"t0"] doubleValue]) * [x[@"rate"] doubleValue]);
            [out addObject:d];
        }
    }
    // A silent stretch of main that extra talks over isn't missing a transcript.
    for (NSDictionary *m in main) {
        BOOL covered = NO;
        if (![m[@"words"] boolValue]) for (NSDictionary *x in out)
            if ([x[@"words"] boolValue] && [x[@"t0"] doubleValue] < [m[@"t0"] doubleValue] + [m[@"dur"] doubleValue] - 1e-3
                && [x[@"t0"] doubleValue] + [x[@"dur"] doubleValue] > [m[@"t0"] doubleValue] + 1e-3) { covered = YES; break; }
        if (!covered) [out addObject:m];
    }
    [out sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"t0"] compare:b[@"t0"]]; }];
    return out;
}
static NSArray<NSDictionary *> *SKSegmentsOfItem(id item, double c0, double c1, double t0, double rate, int depth);
// Items of a container (inner primary storyline, connected storyline, angle) that play during
// [w0, w1] of its own time; w0 falls at outer time t0, `rate` = container seconds per outer second.
static NSArray<NSDictionary *> *SKSegmentsInContainer(id container, double w0, double w1, double t0, double rate, int depth) {
    NSMutableArray *main = [NSMutableArray array], *extra = [NSMutableArray array];
    if (!container || depth > 8 || w1 - w0 < 1e-4) return main;
    void (^visit)(id, NSMutableArray *) = ^(id it, NSMutableArray *into) {
        CMTimeRange eff;
        if (!SKInvokeRange(container, @"effectiveRangeOfObject:", it, &eff) || !CMTIME_IS_NUMERIC(eff.start) || !CMTIME_IS_NUMERIC(eff.duration)) return;
        double s = CMTimeGetSeconds(eff.start), a = MAX(w0, s), b = MIN(w1, s + CMTimeGetSeconds(eff.duration));
        if (b - a < 1e-4) return;
        double r = SKClipRate(it), c = SKClippedStart(it, r) + (a - s) * r;
        [into addObjectsFromArray:SKSegmentsOfItem(it, c, c + (b - a) * r, t0 + (a - w0) / rate, rate * r, depth + 1)];
    };
    for (id it in SKListOf(container, @"containedItems")) {
        visit(it, main);
        for (id a in SKListOf(it, @"anchoredItems")) {
            NSString *cls = NSStringFromClass([a class]);
            if (![cls containsString:@"Caption"] && ![cls containsString:@"Marker"]) visit(a, extra);
        }
    }
    return SKFillSegments(main, extra);
}
// The stretches playing during [c0, c1] of an item's own time.
static NSArray<NSDictionary *> *SKSegmentsOfItem(id item, double c0, double c1, double t0, double rate, int depth) {
    if (depth > 8) return @[];
    id owner = SKNestedOwner(item);
    if (owner) {
        id seq = ((id(*)(id,SEL))objc_msgSend)(owner, NSSelectorFromString(@"referencedSequence"));
        id root = [seq valueForKey:@"primaryObject"];
        if (!SKCallBool(owner, @"isMultiAngle")) return SKSegmentsInContainer(root, c0, c1, t0, rate, depth + 1);
        NSArray *out = @[];
        for (id angle in SKActiveAudioAngles(owner)) {
            CMTimeRange eff;
            if (!SKInvokeRange(root, @"effectiveRangeOfObject:", angle, &eff) || !CMTIME_IS_NUMERIC(eff.start)) continue;
            double s = CMTimeGetSeconds(eff.start), a = MAX(c0, s), b = MIN(c1, s + CMTimeGetSeconds(eff.duration));
            if (b - a < 1e-4) continue;
            double c = SKClippedStart(angle, 1) + (a - s);
            out = SKFillSegments(out, SKSegmentsInContainer(angle, c, c + (b - a), t0 + (a - c0) / rate, rate, depth + 1));
        }
        return out;
    }
    if (SKCallBool(item, @"isConnectedStoryline")) return SKSegmentsInContainer(item, c0, c1, t0, rate, depth + 1);
    NSArray *assets = SKOwnAssets(item);
    NSMutableArray *withWords = [NSMutableArray array], *audioOnly = [NSMutableArray array], *hearable = [NSMutableArray array];
    SEL asc = NSSelectorFromString(@"audioSourceCount");
    for (id a in assets) {
        if ([a respondsToSelector:asc] && ((long(*)(id,SEL))objc_msgSend)(a, asc) == 0) continue;   // stills, silent video
        [hearable addObject:a];
        if (SKPhrasesForAsset(a)) { [withWords addObject:a]; if (!SKAssetHasVideo(a)) [audioOnly addObject:a]; }
    }
    NSMutableArray *out = [NSMutableArray array];
    for (id a in withWords.count ? (audioOnly.count ? audioOnly : withWords) : hearable) {
        double origin = 0; CMTimeRange un;
        if (assets.count > 1 && SKAssetOriginInClip(item, a, &origin)) {}
        else if (SKInvokeRange(item, SKClipRate(item) != 1 ? @"untimedUnclippedRange" : @"unclippedRange", nil, &un) && CMTIME_IS_NUMERIC(un.start)) origin = CMTimeGetSeconds(un.start);
        else continue;
        [out addObject:@{@"asset": a, @"t0": @(t0), @"dur": @((c1 - c0) / rate), @"trim": @(c0 - origin), @"rate": @(rate), @"words": @(withWords.count > 0)}];
    }
    return out;
}
// All stretches inside a compound / multicam clip's visible part; nil for any other clip.
static NSArray<NSDictionary *> *SKNestedSegments(id clip) {
    id owner = SKNestedOwner(clip);
    if (!owner) return nil;
    NSArray *segs = @[];
    @try {
        double rate = SKClipRate(clip), c0 = SKClippedStart(clip, rate); CMTimeRange c;
        if (!SKInvokeRange(clip, @"clippedRange", nil, &c)) return segs;
        segs = SKSegmentsOfItem(clip, c0, c0 + CMTimeGetSeconds(c.duration) * rate, c0, 1, 0);
        static NSString *last; NSMutableString *d = [NSMutableString string];
        for (NSDictionary *s in segs) [d appendFormat:@"\n  %@ at %.3f for %.3f = file %.3f, rate %.4f%@", SKMediaPath(s[@"asset"]).lastPathComponent,
            [s[@"t0"] doubleValue], [s[@"dur"] doubleValue], [s[@"trim"] doubleValue], [s[@"rate"] doubleValue], [s[@"words"] boolValue] ? @"" : @" (no transcript)"];
        NSString *line = [NSString stringWithFormat:@"nested: %@ '%@' from %.3f, rate %.4f: %lu stretch(es)%@", [owner class], [clip valueForKey:@"displayName"], c0, rate, (unsigned long)segs.count, d];
        if (![line isEqualToString:last]) { last = line; TLog(@"%@", line); }
    } @catch (id e) { TLog(@"nested clip threw %@", e); }
    return segs;
}

// FCP's stored transcript for an asset, else one we generated this session, else nil.
static NSString *SKMediaPath(id asset);
static id SKTranscriptForAsset(id asset) {
    id retriever = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFTranscriptRetriever"), NSSelectorFromString(@"sharedInstance"));
    if (((BOOL(*)(id,SEL,id))objc_msgSend)(retriever, NSSelectorFromString(@"hasTranscriptForAsset:"), asset)) {
        NSError *err = nil;
        id t = ((id(*)(id,SEL,id,NSError**))objc_msgSend)(retriever, NSSelectorFromString(@"fetchTranscriptForAsset:error:"), asset, &err);
        // A stored transcript with no words (e.g. from an interrupted transcription) counts as
        // missing, so the panel offers Transcribe instead of "No speech" (v72).
        if (t) {
            for (id phrase in (NSArray *)[t valueForKey:@"phrases"]) if ([[phrase valueForKey:@"words"] count]) return t;
            static NSMutableSet *loggedEmpty;
            if (!loggedEmpty) loggedEmpty = [NSMutableSet set];
            if (![loggedEmpty containsObject:asset]) { [loggedEmpty addObject:asset]; TLog(@"stored transcript for %@ has no words; treating it as missing", SKMediaPath(asset).lastPathComponent); }
            return nil;
        }
        TLog(@"stored transcript fetch failed: %@", err);
    }
    return nil;
}

// v78: a short-lived cache of each asset's words (and media / proxy paths). Fetching FCP's stored
// transcript and walking it through KVC for every refresh was the bulk of a refresh. Only
// transcripts WITH words are cached (a missing one is re-checked every time, so the Transcribe flow
// sees it appear at once); everything expires after 15 min, and a finished transcription clears it.
@interface SKRawWord : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic) double s, e;     // times in use (Parakeet's when re-timed)
@property (nonatomic) double os, oe;   // FCP's own times
@property (nonatomic) NSInteger pk;    // matched Parakeet word (index into the speaker file's words), -1 = none
@end
@implementation SKRawWord
@end
static NSMapTable *gPhraseCache;       // asset -> NSArray<NSArray<SKRawWord *> *>
static CFAbsoluteTime gPhraseCacheBorn;
static void SKClearAssetCaches(void) { gPhraseCache = nil; }
// v81: FCP's word times are approximate: inside a phrase they are often 0.1-0.6 s early (measured on
// an 80-minute interview: 70% of words off by more than 0.15 s against Parakeet), which put cut
// words inside clips and dropped kept ones. Detect speakers runs SpliceKit's Parakeet, whose word
// times match the audio, and since v81 stores each word's text too. Each FCP word is matched to the
// Parakeet word with the same text closest in time (within 1.5 s, in order) and takes its times; an
// unmatched word is moved by the offset of its matched neighbours. The text stays FCP's.
static NSDictionary *SKSpeakerEntryForPath(NSString *path);
static BOOL SKPreciseTiming(void);
static NSString *SKNormWord(NSString *s) {
    NSMutableString *o = [NSMutableString string];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == 0x2019) c = '\'';
        if ([[NSCharacterSet alphanumericCharacterSet] characterIsMember:c] || c == '\'') [o appendFormat:@"%C", c];
    }
    return o.lowercaseString;
}
static void SKRetimeWithParakeet(NSArray<NSArray<SKRawWord *> *> *phrases, NSString *path) {
    NSArray *rows = SKSpeakerEntryForPath(path)[@"words"];
    if (rows.count == 0 || [rows.firstObject count] < 4) return;   // detected before v81: no text, keep FCP's times
    NSUInteger n = rows.count;
    double *ps = malloc(n * sizeof(double)), *pe = malloc(n * sizeof(double));
    NSMutableArray<NSString *> *pt = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) {
        NSArray *r = rows[i];
        ps[i] = [r[0] doubleValue]; pe[i] = [r[1] doubleValue];
        [pt addObject:[r[3] isKindOfClass:[NSString class]] ? SKNormWord(r[3]) : @""];
    }
    // 1. Match each FCP word, in order, to the Parakeet word with the same text closest in time.
    NSMutableArray<SKRawWord *> *all = [NSMutableArray array];
    for (NSArray<SKRawWord *> *pw in phrases) [all addObjectsFromArray:pw];
    NSUInteger m = all.count, j0 = 0, matched = 0;
    NSInteger *pk = malloc(MAX(m, 1) * sizeof(NSInteger));   // matched Parakeet index, or -1
    for (NSUInteger wi = 0; wi < m; wi++) {
        SKRawWord *w = all[wi]; pk[wi] = -1;
        NSString *key = SKNormWord(w.text);
        NSUInteger j = j0; while (j < n && ps[j] < w.os - 1.5) j++;
        NSInteger best = -1;
        for (NSUInteger k = j; k < n && ps[k] <= w.os + 1.5; k++)
            if ([pt[k] isEqualToString:key] && (best < 0 || fabs(ps[k] - w.os) < fabs(ps[best] - w.os))) best = k;
        if (best >= 0) { w.s = ps[best]; w.e = pe[best]; pk[wi] = best; w.pk = best; j0 = best + 1; matched++; }
    }
    // 2. Runs of unmatched FCP words (often words FCP misheard: "The length of he" for one long word)
    //    are spread over the Parakeet words between the matched neighbours that overlap the run, keeping
    //    FCP's relative spacing. With nothing between them, they move by the neighbours' offset.
    for (NSUInteger a = 0; a < m; ) {
        if (pk[a] >= 0) { a++; continue; }
        NSUInteger b = a; while (b < m && pk[b] < 0) b++;          // run = a ..< b
        NSInteger L = (NSInteger)a - 1, R = b < m ? (NSInteger)b : -1;  // matched neighbours
        double lo = NAN, hi = NAN;
        double os0 = all[a].os, oe1 = MAX(all[b - 1].oe, all[b - 1].os);
        if (L >= 0 && R >= 0 && pk[R] - pk[L] > 1) {
            // Only the unheard-by-FCP Parakeet words that overlap where FCP put the run (FCP is up
            // to ~0.6 s early), so an "um, okay" before it isn't pulled in.
            for (NSInteger k = pk[L] + 1; k < pk[R]; k++) {
                if (pe[k] <= os0 - 0.15 || ps[k] >= oe1 + 0.6) continue;
                if (isnan(lo)) lo = ps[k];
                hi = pe[k];
            }
        }
        if (!isnan(lo) && hi - lo > 0.04 * (b - a)) {
            double scale = oe1 - os0 > 1e-3 ? (hi - lo) / (oe1 - os0) : 0;
            for (NSUInteger i = a; i < b; i++) {
                SKRawWord *w = all[i];
                w.s = lo + (w.os - os0) * scale; w.e = lo + (MAX(w.oe, w.os) - os0) * scale;
                if (scale == 0) { w.s = lo + (hi - lo) * (i - a) / (b - a); w.e = lo + (hi - lo) * (i - a + 1) / (b - a); }
            }
        } else {
            double oa = L >= 0 ? all[L].s - all[L].os : NAN, ob = R >= 0 ? all[R].s - all[R].os : NAN;
            for (NSUInteger i = a; i < b; i++) {
                double off = 0;
                if (!isnan(oa) && !isnan(ob)) off = oa + (ob - oa) * (double)(i - L) / (double)(R - L);
                else if (!isnan(oa)) off = oa; else if (!isnan(ob)) off = ob;
                SKRawWord *w = all[i]; w.s = w.os + off; w.e = MAX(w.oe, w.os) + off;
            }
        }
        for (NSUInteger i = a; i < b; i++) {   // keep order with the neighbours
            SKRawWord *w = all[i];
            if (L >= 0) w.s = MAX(w.s, all[L].e);
            if (R >= 0) w.e = MIN(w.e, all[R].s);
            if (w.e < w.s) w.e = w.s;
        }
        a = b;
    }
    free(pk);
    NSUInteger total = m;
    free(ps); free(pe);
    TLog(@"retimed %@: %lu of %lu words matched to Parakeet", path.lastPathComponent, (unsigned long)matched, (unsigned long)total);
}

// v106: Apple's English transcript drops um/uh (2 in a whole radio edit vs Parakeet's 675), so
// they could not be seen or deleted. Each Parakeet filler (from Detect) that no FCP word matched and
// that doesn't sit on an FCP word is added, in time order, to the phrase of the FCP word before it.
// It keeps Parakeet's (tightened) times and its row (pk, for the main-sound edge rule); its FCP-
// equivalent time (os, the correction key) uses the offset of the FCP word before it.
static BOOL SKIsFiller(NSString *text);
static void SKAddParakeetFillers(NSMutableArray<NSMutableArray<SKRawWord *> *> *phrases, NSString *path) {
    NSArray *rows = SKSpeakerEntryForPath(path)[@"words"];
    if (rows.count == 0 || [rows.firstObject count] < 4) return;
    NSMutableArray<SKRawWord *> *flat = [NSMutableArray array];
    NSMutableArray<NSNumber *> *phraseOf = [NSMutableArray array];
    NSMutableIndexSet *used = [NSMutableIndexSet indexSet];
    for (NSUInteger p = 0; p < phrases.count; p++) for (SKRawWord *w in phrases[p]) {
        [flat addObject:w]; [phraseOf addObject:@(p)];
        if (w.pk >= 0) [used addIndex:w.pk];
    }
    if (!flat.count) return;
    NSUInteger added = 0, skipped = 0;
    for (NSUInteger k = 0; k < rows.count; k++) {
        NSArray *r = rows[k];
        if (![r[3] isKindOfClass:[NSString class]] || !SKIsFiller(r[3])) continue;
        if ([used containsIndex:k]) {
            for (SKRawWord *w in flat) if (w.pk == (NSInteger)k) { if (skipped + added < 20) TLog(@"fillers: '%@' %.2f already in FCP's text as '%@'", r[3], [r[0] doubleValue], w.text); break; }
            continue;
        }
        double s = [r[0] doubleValue], e = MAX([r[1] doubleValue], s);
        // Last FCP word starting at or before the filler (binary search; flat is in time order).
        NSInteger lo = 0, hi = (NSInteger)flat.count - 1, a = -1;
        while (lo <= hi) { NSInteger mid = (lo + hi) / 2; if (flat[mid].s <= s) { a = mid; lo = mid + 1; } else hi = mid - 1; }
        // On top of an FCP word (more than half the filler inside it): FCP heard something there; leave it.
        double over = 0;
        for (NSInteger i = MAX(a, 0); i <= MIN(a + 1, (NSInteger)flat.count - 1); i++)
            over = MAX(over, MIN(e, flat[i].e) - MAX(s, flat[i].s));
        if (over > (e - s) / 2) {
            if (skipped++ < 20) TLog(@"fillers: '%@' %.2f-%.2f left out, on FCP '%@' %.2f-%.2f / '%@' %.2f-%.2f", r[3], s, e,
                                     flat[MAX(a, 0)].text, flat[MAX(a, 0)].s, flat[MAX(a, 0)].e,
                                     flat[MIN(a + 1, (NSInteger)flat.count - 1)].text, flat[MIN(a + 1, (NSInteger)flat.count - 1)].s, flat[MIN(a + 1, (NSInteger)flat.count - 1)].e);
            continue;
        }
        // Next to a filler FCP already has (e.g. FCP's "um," a word away that the matching paired with
        // nothing): the same sound, don't show it twice.
        if ((a >= 0 && SKIsFiller(flat[a].text)) || (a + 1 < (NSInteger)flat.count && SKIsFiller(flat[a + 1].text))) { skipped++; continue; }
        SKRawWord *ref = flat[MAX(a, 0)];
        double off = ref.s - ref.os;
        SKRawWord *x = [SKRawWord new];
        x.text = [r[3] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        x.s = s; x.e = e; x.os = s - off; x.oe = e - off; x.pk = k;
        NSMutableArray *ph = phrases[phraseOf[MAX(a, 0)].integerValue];
        NSUInteger at = 0; while (at < ph.count && ((SKRawWord *)ph[at]).s <= s) at++;
        [ph insertObject:x atIndex:at];
        added++;
    }
    TLog(@"fillers %@: %lu um/uh added from Parakeet (%lu left out: on or next to an FCP word/filler)", path.lastPathComponent, (unsigned long)added, (unsigned long)skipped);
}

static NSArray<NSArray<SKRawWord *> *> *SKPhrasesForAsset(id asset) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!gPhraseCache || now - gPhraseCacheBorn > 900) { gPhraseCache = [NSMapTable strongToStrongObjectsMapTable]; gPhraseCacheBorn = now; }
    NSArray *hit = [gPhraseCache objectForKey:asset];
    if (hit) return hit;
    id transcript = SKTranscriptForAsset(asset);
    if (!transcript) return nil;
    NSMutableArray *phrases = [NSMutableArray array];
    for (id phrase in (NSArray *)[transcript valueForKey:@"phrases"]) {
        NSArray *pw = [phrase valueForKey:@"words"];
        if (![pw isKindOfClass:[NSArray class]]) continue;
        NSMutableArray *list = [NSMutableArray arrayWithCapacity:pw.count];
        for (id w in pw) {
            NSString *t = [[w valueForKey:@"text"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!t.length) continue;
            CMTimeRange tr = SKTimeRange(w);
            SKRawWord *rw = [SKRawWord new];
            rw.text = t; rw.s = rw.os = CMTimeGetSeconds(tr.start); rw.e = rw.oe = rw.s + CMTimeGetSeconds(tr.duration);
            rw.pk = -1;
            [list addObject:rw];
        }
        [phrases addObject:list];
    }
    // v104-v106: the text is FCP's. For English transcripts only (the CTC aligner is English-only and
    // the matching was tuned on English), Detect's Parakeet words tighten the word times and put back
    // the um/uh Apple leaves out. Other languages keep FCP's words and times as they are.
    NSMutableString *sample = [NSMutableString string];
    for (NSArray<SKRawWord *> *pw in phrases) { for (SKRawWord *w in pw) { [sample appendString:w.text]; [sample appendString:@" "]; } if (sample.length > 2000) break; }
    NLLanguageRecognizer *rec = [NLLanguageRecognizer new];
    [rec processString:sample];
    NSString *lang = rec.dominantLanguage;
    NSString *path = SKMediaPath(asset);
    if ([lang isEqualToString:NLLanguageEnglish]) {
        SKRetimeWithParakeet(phrases, path);      // match FCP's words to Parakeet's (no-op without Detect text)
        SKAddParakeetFillers(phrases, path);
        if (!SKPreciseTiming())                   // Word timing off: FCP's times (fillers: FCP-equivalent)
            for (NSArray<SKRawWord *> *pw in phrases) for (SKRawWord *w in pw) { w.s = w.os; w.e = w.oe; w.pk = -1; }
    } else if (sample.length) TLog(@"%@: transcript language %@, FCP's words and times only", path.lastPathComponent, lang ?: @"unknown");
    [gPhraseCache setObject:phrases forKey:asset];
    return phrases;
}

// Browser clips (event clips) whose media is one of `assets`, across all open libraries.
// Analyze and Fix works on browser clips, so a project or timeline clip is transcribed through
// the browser clip of the same media — what you'd select by hand.
static NSArray *SKBrowserClipsForAssets(NSArray *assets) {
    NSMutableArray *out = [NSMutableArray array];
    NSSet *want = [NSSet setWithArray:assets];
    id libs = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFLibraryDocument"), NSSelectorFromString(@"copyActiveLibraries"));
    for (id lib in libs) for (id ev in [lib valueForKey:@"events"]) {
        id proj = [ev respondsToSelector:@selector(project)] ? [ev valueForKey:@"project"] : nil;
        id clips = [proj respondsToSelector:NSSelectorFromString(@"ownedClips")] ? [proj valueForKey:@"ownedClips"] : nil;
        for (id clip in clips) {
            NSArray *ca = SKAssetsForItem(clip);
            if (ca.count == 1 && [want containsObject:ca.firstObject] && ![out containsObject:clip]) [out addObject:clip];
        }
    }
    return out;
}

static void SKRefreshModule(void);
static void SKClearAssetCaches(void);
// Every 2 s: redraw as transcripts land in FCP's store. If FCP has no transcription task running
// for 15 s and some are still missing, mark those as failed so the panel can offer Try again.
static void SKPollTranscription(NSArray *assets, CFAbsoluteTime started) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        static CFAbsoluteTime lastBusy;
        id coord = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFTranscriptionCoordinator"), NSSelectorFromString(@"sharedCoordinator"));
        BOOL busy = ((BOOL(*)(id,SEL))objc_msgSend)(coord, NSSelectorFromString(@"hasTranscriptionTasksInProgress"));
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (busy) lastBusy = now;
        double idleFor = now - MAX(lastBusy, started);
        NSUInteger done = 0; NSMutableArray *pending = [NSMutableArray array];
        for (id a in assets) {
            if (![[gTranscribeState objectForKey:a] isEqualToString:@"running"]) continue;
            if (SKTranscriptForAsset(a)) { [gTranscribeState removeObjectForKey:a]; done++; }
            else [pending addObject:a];
        }
        if (done) { TLog(@"transcribe: %lu transcript(s) stored by FCP", (unsigned long)done); SKClearAssetCaches(); SKRefreshModule(); }
        if (!pending.count) return;
        if (!busy && idleFor > 15) {
            TLog(@"transcribe: FCP idle with %lu asset(s) still untranscribed after %.0fs", (unsigned long)pending.count, now - started);
            for (id a in pending) [gTranscribeState setObject:@"Final Cut Pro finished without producing a transcript" forKey:a];
            SKRefreshModule();
            return;
        }
        SKPollTranscription(pending, started);
    });
}

#pragma mark - Speakers
// FCP's transcripts carry no speaker information, so speakers are kept here, per media file:
//   words:     @[@[start, end, speakerID], …] from SpliceKit's parakeet-transcriber --speakers
//   overrides: @[@[start, end, speakerID], …] manual assignments in source time; later entries win
//   names:     @{speakerID: display name}
// Saved as JSON so labels survive an FCP restart.

static NSString *SKSpeakerStorePath(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit"];
    return [dir stringByAppendingPathComponent:@"transcript-tab-speakers.json"];
}

static void SKLoadSpeakers(void) {
    if (gSpeakers) return;
    gSpeakers = [NSMutableDictionary dictionary];
    NSData *data = [NSData dataWithContentsOfFile:SKSpeakerStorePath()];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:NULL] : nil;
    if (![json isKindOfClass:[NSDictionary class]]) return;
    // Merge entries saved under a library's link path into the real file path (older builds
    // keyed by the link). Detected words: keep the larger set; everything else is combined.
    BOOL migrated = NO;
    for (NSString *key in json) {
        NSString *real = [key stringByResolvingSymlinksInPath];
        NSMutableDictionary *in = json[key], *have = gSpeakers[real];
        if (![real isEqualToString:key]) migrated = YES;
        if (!have) { gSpeakers[real] = in; continue; }
        if ([in[@"words"] count] > [have[@"words"] count]) have[@"words"] = in[@"words"];
        if ([in[@"overrides"] count]) have[@"overrides"] = [[have[@"overrides"] ?: @[] arrayByAddingObjectsFromArray:in[@"overrides"]] mutableCopy];
        NSMutableDictionary *names = [have[@"names"] mutableCopy] ?: [NSMutableDictionary dictionary];
        [names addEntriesFromDictionary:in[@"names"] ?: @{}]; have[@"names"] = names;
        NSMutableDictionary *corr = [have[@"corrections"] mutableCopy] ?: [NSMutableDictionary dictionary];
        [corr addEntriesFromDictionary:in[@"corrections"] ?: @{}]; have[@"corrections"] = corr;
        migrated = YES;
    }
    TLog(@"speaker store: %lu file(s)%@", (unsigned long)gSpeakers.count, migrated ? @", merged by real path" : @"");
    if (migrated) {
        NSData *out = [NSJSONSerialization dataWithJSONObject:gSpeakers options:0 error:NULL];
        [out writeToFile:SKSpeakerStorePath() atomically:YES];
    }
}

static void SKSaveSpeakers(void) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:gSpeakers options:0 error:NULL];
    [data writeToFile:SKSpeakerStorePath() atomically:YES];
}

static NSMutableDictionary *SKSpeakerEntry(NSString *path, BOOL create);
static NSDictionary *SKSpeakerEntryForPath(NSString *path) { return SKSpeakerEntry(path, NO); }
static NSMutableDictionary *SKSpeakerEntry(NSString *path, BOOL create) {
    SKLoadSpeakers();
    if (!path) return nil;
    NSMutableDictionary *e = gSpeakers[path];
    if (!e && create) {
        e = [@{@"words": @[], @"overrides": [NSMutableArray array], @"names": [NSMutableDictionary dictionary], @"corrections": [NSMutableDictionary dictionary]} mutableCopy];
        gSpeakers[path] = e;
    }
    return e;
}

// The media file behind an asset, with symlinks resolved. Each library reaches an external
// file through its own link (…/Library.fcpbundle/Event/Original Media/clip.mxf), so the real
// path is what lets speaker labels and corrections follow a clip between libraries.
static NSString *SKMediaPathUncached(id asset) {
    for (NSString *keyPath in @[@"resolvedURL", @"originalMediaURL", @"URL", @"assetMediaReference.resolvedURL", @"media.originalMediaURL", @"originalMediaRep.URL"]) {
        @try {
            id v = [asset valueForKeyPath:keyPath];
            if ([v isKindOfClass:[NSURL class]]) return [[(NSURL *)v path] stringByResolvingSymlinksInPath];
        } @catch (id e) {}
    }
    return nil;
}
// v78: cached for 60 s (a failed key path throws, and the symlink resolution hits the disk).
static NSString *SKMediaPath(id asset) {
    static NSMapTable *cache; static CFAbsoluteTime born;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!cache || now - born > 900) { cache = [NSMapTable strongToStrongObjectsMapTable]; born = now; }
    id hit = [cache objectForKey:asset];
    if (hit) return [hit isKindOfClass:[NSNull class]] ? nil : hit;
    NSString *p = SKMediaPathUncached(asset);
    [cache setObject:p ?: (id)[NSNull null] forKey:asset];
    return p;
}

// Speaker ID at a source time: manual overrides first, then the detected word nearest in time.
static NSString *SKSpeakerIDAt(NSDictionary *entry, double t) {
    for (NSArray *o in [entry[@"overrides"] reverseObjectEnumerator])
        if (t >= [o[0] doubleValue] && t < [o[1] doubleValue]) return o[2];
    NSArray *words = entry[@"words"];
    if (words.count == 0) return nil;
    NSUInteger lo = 0, hi = words.count;   // last word starting at or before t
    while (hi - lo > 1) { NSUInteger mid = (lo + hi) / 2; if ([words[mid][0] doubleValue] <= t) lo = mid; else hi = mid; }
    NSArray *w = words[lo];
    if (t > [w[1] doubleValue] && lo + 1 < words.count && [words[lo + 1][0] doubleValue] - t < t - [w[1] doubleValue]) w = words[lo + 1];
    return w[2];
}

static NSString *SKSpeakerName(NSDictionary *entry, NSString *sid) {
    NSString *name = entry[@"names"][sid];
    if (name.length) return name;
    if ([sid hasPrefix:@"S"] && [[sid substringFromIndex:1] integerValue] > 0) return [NSString stringWithFormat:@"Speaker %@", [sid substringFromIndex:1]];
    return sid;
}

// The ID a display name maps to in this file, or the name itself for a brand-new speaker.
static NSString *SKSpeakerIDForName(NSMutableDictionary *entry, NSString *name) {
    NSMutableSet *ids = [NSMutableSet setWithArray:[entry[@"names"] allKeys]];
    for (NSArray *w in entry[@"words"]) [ids addObject:w[2]];
    for (NSArray *o in entry[@"overrides"]) [ids addObject:o[2]];
    for (NSString *sid in ids) if ([SKSpeakerName(entry, sid) isEqualToString:name]) return sid;
    entry[@"names"][name] = name;
    return name;
}

// v109: speakers have their own muted palette of 8, kept away from FCP's role hues (Dialogue blue,
// Music green, Effects purple…), which mean something in FCP. Each name keeps its color everywhere
// (saved in FCP's defaults). The old role-palette indexes (0-17, key SKTranscriptTabSpeakerColors) are
// remapped once per name; see kSKOldToNewSpeakerColor.
#define kSKSpeakerColorCount 8
static const uint32_t kSKSpeakerPalette[kSKSpeakerColorCount] = {0xE8A33D, 0x35B8A0, 0xC57BD0, 0x5AA9F0, 0xF07878, 0xA6C93A, 0x38BFE0, 0xE06FA8};   // amber, teal, orchid, sky, coral, lime, aqua, pink (v115: more saturated; v109's muted set was barely visible)
static const int kSKOldToNewSpeakerColor[18] = {3, 5, 1, 2, 0, 4, 5, 7, 6, 2, 4, 0, 3, 5, 2, 6, 5, 3};
static NSString *const kSKSpeakerColorsKey = @"SKTranscriptTabSpeakerColors2";
static NSString *const kSKOldSpeakerColorsKey = @"SKTranscriptTabSpeakerColors";
static NSColor *SKSpeakerSwatch(NSInteger i) {
    uint32_t h = kSKSpeakerPalette[MAX(0, MIN(kSKSpeakerColorCount - 1, i))];
    return [NSColor colorWithSRGBRed:((h >> 16) & 255) / 255.0 green:((h >> 8) & 255) / 255.0 blue:(h & 255) / 255.0 alpha:1];
}
// The palette index for a speaker name. A name seen under the role palette keeps its look (nearest new
// color, or the next free one if another speaker already took it); a new name gets the first unused color.
static NSInteger SKSpeakerColorIndex(NSString *name) {
    if (!name.length) return -1;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSDictionary *saved = [d dictionaryForKey:kSKSpeakerColorsKey] ?: @{};
    NSNumber *n = saved[name];
    if ([n isKindOfClass:[NSNumber class]] && n.integerValue >= 0 && n.integerValue < kSKSpeakerColorCount) return n.integerValue;
    NSSet *used = [NSSet setWithArray:saved.allValues];
    NSInteger pick = -1;
    NSNumber *old = [d dictionaryForKey:kSKOldSpeakerColorsKey][name];
    if ([old isKindOfClass:[NSNumber class]] && old.integerValue >= 0 && old.integerValue < 18) {
        NSInteger want = kSKOldToNewSpeakerColor[old.integerValue];
        if (![used containsObject:@(want)]) pick = want;
    }
    for (int i = 0; pick < 0 && i < kSKSpeakerColorCount; i++) if (![used containsObject:@(i)]) pick = i;
    if (pick < 0) pick = saved.count % kSKSpeakerColorCount;
    NSMutableDictionary *m = [saved mutableCopy];
    m[name] = @(pick);
    [d setObject:m forKey:kSKSpeakerColorsKey];
    return pick;
}
static void SKSetSpeakerColorIndex(NSString *name, NSInteger i) {
    if (!name.length) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *m = [[d dictionaryForKey:kSKSpeakerColorsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (i < 0) [m removeObjectForKey:name]; else m[name] = @(i);
    [d setObject:m forKey:kSKSpeakerColorsKey];
}
// The swatch lightened 12% toward white so it reads as text (and as a bar) on the dark inspector.
static NSColor *SKSpeakerTextColor(NSString *name) {
    NSInteger i = SKSpeakerColorIndex(name);
    if (i < 0) return [NSColor secondaryLabelColor];
    uint32_t h = kSKSpeakerPalette[i];
    double c[3] = {(h >> 16) & 255, (h >> 8) & 255, h & 255};
    for (int k = 0; k < 3; k++) c[k] += (255 - c[k]) * 0.12;
    return [NSColor colorWithSRGBRed:c[0] / 255 green:c[1] / 255 blue:c[2] / 255 alpha:1];
}
// The small dot shown beside a hovered speaker name: the speaker's own color.
static NSImage *SKColorDotImage(NSInteger i) {
    NSColor *c = SKSpeakerSwatch(i);
    return [NSImage imageWithSize:NSMakeSize(16, 16) flipped:NO drawingHandler:^BOOL(NSRect r) {
        NSRect dot = NSInsetRect(r, 2, 2);
        [c setFill]; [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(dot, 0.5, 0.5)];
        ring.lineWidth = 1; [[NSColor colorWithWhite:1 alpha:0.55] setStroke]; [ring stroke];
        return YES;
    }];
}
static NSImage *SKSwatchImage(NSColor *c) {
    return [NSImage imageWithSize:NSMakeSize(16, 12) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [c setFill]; [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 1) xRadius:2 yRadius:2] fill];
        return YES;
    }];
}

// View settings (v63), saved in FCP's defaults.
static NSString *const kSKTimecodeKey = @"SKTranscriptTabTimecode";             // 0 short, 1 min:sec:frames, 2 project timecode, 3 hidden
static NSString *const kSKColorBarsKey = @"SKTranscriptTabColorBars";
static NSString *const kSKPreciseTimingKey = @"SKTranscriptTabPreciseTiming";   // v81: word times from Parakeet (Detect speakers) instead of FCP's
static NSString *const kSKCollapsedKey = @"SKTranscriptTabCollapsedSections";
static NSString *const kSKDarkBackgroundKey = @"SKTranscriptTabDarkBackground";   // NO (default): row gray #2D2D2D; YES: inspector dark #1F1F1F
static NSColor *SKTranscriptBackground(void) {
    return [NSColor colorWithWhite:[[NSUserDefaults standardUserDefaults] boolForKey:kSKDarkBackgroundKey] ? 0.122 : 0.176 alpha:1];
}
static NSInteger SKTimecodeMode(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:kSKTimecodeKey];
    return v ? MAX(0, MIN(3, [v integerValue])) : 1;
}
static BOOL SKPreciseTiming(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:kSKPreciseTimingKey];
    return v ? [v boolValue] : YES;
}
// v82-v103 could show Parakeet's words (View › Words, SKTranscriptTabParakeetText); v104 removed
// that: the text is always FCP's (FCP 13 transcribes 45 locales), Parakeet only tightens English timing.
static NSString *const kSKTranscribeLanguageKey = @"SKTranscriptTabTranscribeLanguage";   // v104: "fr-FR", "en-US"…
// Locales FCP can transcribe (FFTranscriptionCoordinator), as hyphenated identifiers sorted by display name.
static NSArray<NSArray<NSString *> *> *SKTranscribeLocales(void) {
    static NSArray *list;
    if (list) return list;
    @try {
        id set = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFTranscriptionCoordinator"), NSSelectorFromString(@"qualifiedLocaleIdentifiers"));
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *ident in set) {
            NSString *h = [ident stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
            NSString *name = [[NSLocale currentLocale] localizedStringForLocaleIdentifier:ident] ?: h;
            [out addObject:@[h, name]];   // names carry the region ("French (Canada)"), so they are unique
        }
        [out sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [a[1] localizedCaseInsensitiveCompare:b[1]]; }];
        if (out.count) list = out;
    } @catch (id e) { TLog(@"locales threw %@", e); }
    return list ?: @[@[@"en-US", @"English (United States)"]];
}
static BOOL SKColorBars(void) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:kSKColorBarsKey];
    return v ? [v boolValue] : YES;
}
static NSArray *SKCollapsedSections(void) {
    return [[NSUserDefaults standardUserDefaults] arrayForKey:kSKCollapsedKey] ?: @[@"find"];   // Find & Replace starts folded
}
static NSString *SKTimecodeDF(double t);
// A transcript line's time in the chosen style. `frame` is the frame duration to count in.
static NSString *SKStampText(double t, CMTime frame, NSInteger mode) {
    if (mode == 3) return @"";
    if (frame.value <= 0 || frame.timescale <= 0) frame = CMTimeMake(1, 30);
    int64_t fps = MAX(1, llround((double)frame.timescale / frame.value));
    int64_t frames = (int64_t)floor(MAX(0, t) * frame.timescale / frame.value + 1e-6), secs = frames / fps, ff = frames % fps;
    if (mode == 0) return [NSString stringWithFormat:@"%lld:%02lld", secs / 60, secs % 60];
    if (mode == 1) return [NSString stringWithFormat:@"%lld:%02lld:%02lld", secs / 60, secs % 60, ff];
    return [NSString stringWithFormat:@"%02lld:%02lld:%02lld:%02lld", secs / 3600, secs / 60 % 60, secs % 60, ff];
}

#pragma mark - Section header and fill views

@implementation SKSectionHeaderView
- (instancetype)initWithTitle:(NSString *)title sectionID:(NSString *)sid owner:(id)owner {
    self = [super initWithFrame:NSMakeRect(0, 0, 400, 22)];
    if (!self) return nil;
    self.sectionID = sid; self.owner = owner;
    self.titleLabel = [NSTextField labelWithString:title];
    self.titleLabel.textColor = [NSColor colorWithWhite:0.886 alpha:1];
    self.hideLabel = [NSTextField labelWithString:@"Hide"];
    self.hideLabel.textColor = [NSColor colorWithWhite:0.45 alpha:1];
    self.hideLabel.hidden = YES;
    [self addSubview:self.titleLabel]; [self addSubview:self.hideLabel];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect owner:self userInfo:nil]];
    return self;
}
- (void)setFont:(NSFont *)bold plain:(NSFont *)plain {
    self.titleLabel.font = bold; self.hideLabel.font = plain;
    [self resizeSubviewsWithOldSize:self.bounds.size];
}
- (void)resizeSubviewsWithOldSize:(NSSize)old {
    NSSize t = self.titleLabel.intrinsicContentSize, h = self.hideLabel.intrinsicContentSize;
    CGFloat H = NSHeight(self.bounds), W = NSWidth(self.bounds);
    CGFloat line = self.topLine ? 2 : 0, mid = (H - line) / 2;   // v110: text at x = 26, Hide/Show 29 from the right edge, like FCP's inspector
    self.titleLabel.frame = NSMakeRect(26, floor(mid - t.height / 2), MAX(0, W - 26 - 29 - h.width - 8), t.height);
    self.hideLabel.frame = NSMakeRect(W - 29 - h.width, floor(mid - h.height / 2), h.width, h.height);
}
- (void)setCollapsed:(BOOL)collapsed {
    _collapsed = collapsed;
    self.hideLabel.stringValue = collapsed ? @"Show" : @"Hide";
    [self resizeSubviewsWithOldSize:self.bounds.size];
    self.toolTip = collapsed ? [NSString stringWithFormat:@"Show %@", self.titleLabel.stringValue] : [NSString stringWithFormat:@"Hide %@", self.titleLabel.stringValue];
}
- (void)mouseEntered:(NSEvent *)e { self.hideLabel.hidden = NO; }
- (void)mouseExited:(NSEvent *)e { self.hideLabel.hidden = YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)mouseDown:(NSEvent *)e { [(SKInspectorModuleTranscript *)self.owner sk_toggleSection:self.sectionID]; }
- (void)setTopLine:(BOOL)topLine { if (_topLine == topLine) return; _topLine = topLine; [self resizeSubviewsWithOldSize:self.bounds.size]; [self setNeedsDisplay:YES]; }
- (void)drawRect:(NSRect)dirty {
    if (!self.topLine) return;
    [[NSColor colorWithWhite:0.176 alpha:1] setFill];   // v110: 2 px #2D2D2D above each header, lighter than the ground (FCP's own)
    NSRectFill(NSMakeRect(0, NSHeight(self.bounds) - 2, NSWidth(self.bounds), 2));
}
@end

static const CGFloat kSKSwatch = 28, kSKSwatchH = 28, kSKPickerPad = 2, kSKPickerArrow = 10;   // v109: 4 x 2 swatches (was FCP's 2 x 9 role picker)
static const int kSKPickerCols = 4, kSKPickerRows = 2;

@implementation SKRoleColorPicker
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (NSRect)sk_cell:(NSInteger)i { return NSMakeRect(kSKPickerPad + (i % kSKPickerCols) * kSKSwatch, kSKPickerPad + (i / kSKPickerCols) * kSKSwatchH, kSKSwatch, kSKSwatchH); }
- (NSInteger)sk_indexAt:(NSPoint)p {
    for (NSInteger i = 0; i < kSKSpeakerColorCount; i++) if (NSPointInRect(p, [self sk_cell:i])) return i;
    return -1;
}
- (void)updateTrackingAreas {
    for (NSTrackingArea *t in self.trackingAreas) [self removeTrackingArea:t];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
    [super updateTrackingAreas];
}
- (void)mouseMoved:(NSEvent *)e {
    NSInteger i = [self sk_indexAt:[self convertPoint:e.locationInWindow fromView:nil]];
    if (i != self.hover) { self.hover = i; [self setNeedsDisplay:YES]; }
}
- (void)mouseExited:(NSEvent *)e { self.hover = -1; [self setNeedsDisplay:YES]; }
- (void)mouseDown:(NSEvent *)e {}
- (void)mouseUp:(NSEvent *)e {
    NSInteger i = [self sk_indexAt:[self convertPoint:e.locationInWindow fromView:nil]];
    if (i >= 0 && self.onPick) self.onPick(i);
}
- (void)drawRect:(NSRect)dirty {
    // Matches FCP's role color picker (measured from a screenshot): the swatches fill the panel,
    // framed by a 1 px #494949 line inside a 1 px near-black outline, and nothing else (v67: a light
    // inner edge read as a thicker frame); the grid has rounded ends; a slate-blue pointer sits on the right edge.
    NSRect grid = NSMakeRect(kSKPickerPad, kSKPickerPad, kSKSwatch * kSKPickerCols, kSKSwatchH * kSKPickerRows);
    CGFloat rad = 10;
    [[NSColor colorWithSRGBRed:0.04 green:0.03 blue:0.07 alpha:1] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(grid, -2, -2) xRadius:rad + 2 yRadius:rad + 2] fill];
    [[NSColor colorWithWhite:0.286 alpha:1] setFill];   // #494949
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(grid, -1, -1) xRadius:rad + 1 yRadius:rad + 1] fill];
    [NSGraphicsContext saveGraphicsState];
    NSBezierPath *clip = [NSBezierPath bezierPathWithRoundedRect:grid xRadius:rad yRadius:rad];
    [clip addClip];
    for (NSInteger i = 0; i < kSKSpeakerColorCount; i++) { [SKSpeakerSwatch(i) setFill]; NSRectFill([self sk_cell:i]); }
    [NSGraphicsContext restoreGraphicsState];
    if (self.selected >= 0 && self.selected < kSKSpeakerColorCount) {
        NSBezierPath *sel = [NSBezierPath bezierPathWithRect:NSInsetRect([self sk_cell:self.selected], 1.5, 1.5)];
        sel.lineWidth = 2; [[NSColor whiteColor] setStroke]; [sel stroke];
    }
    if (self.hover >= 0 && self.hover != self.selected) {
        NSBezierPath *hv = [NSBezierPath bezierPathWithRect:NSInsetRect([self sk_cell:self.hover], 1, 1)];
        hv.lineWidth = 1.5; [[NSColor colorWithWhite:1 alpha:0.6] setStroke]; [hv stroke];
    }
    // Pointer: from the panel's right edge out to the tip, level with arrowY.
    CGFloat h = 11, baseX = NSMaxX(grid) + 1, tipX = baseX + kSKPickerArrow - 1;
    CGFloat ay = MAX(NSMinY(grid) + rad + h, MIN(NSMaxY(grid) - rad - h, self.arrowY));
    NSBezierPath *arrow = [NSBezierPath bezierPath];
    [arrow moveToPoint:NSMakePoint(baseX, ay - h)];
    [arrow lineToPoint:NSMakePoint(tipX, ay)];
    [arrow lineToPoint:NSMakePoint(baseX, ay + h)];
    [arrow closePath];
    [[NSColor colorWithSRGBRed:0.243 green:0.302 blue:0.451 alpha:1] setFill];   // #3E4D73
    [arrow fill];
    NSBezierPath *edge = [NSBezierPath bezierPath];
    [edge moveToPoint:NSMakePoint(baseX, ay - h)];
    [edge lineToPoint:NSMakePoint(tipX, ay)];
    [edge lineToPoint:NSMakePoint(baseX, ay + h)];
    edge.lineWidth = 2; edge.lineJoinStyle = NSLineJoinStyleRound;
    [[NSColor colorWithSRGBRed:0.08 green:0.09 blue:0.13 alpha:1] setStroke]; [edge stroke];   // dark outline
    edge.lineWidth = 1;
    [[NSColor colorWithSRGBRed:0.325 green:0.373 blue:0.490 alpha:1] setStroke]; [edge stroke];   // #535F7D lighter edge
}
@end

@implementation SKFillView
- (void)drawRect:(NSRect)dirty {
    [self.fill setFill];
    NSRectFill(dirty);
    if (self.rowHeight > 0) {
        [[NSColor colorWithWhite:0.122 alpha:1] setFill];   // v110: 1 px of the ground (#1F1F1F) between and under parameter rows, as in FCP
        for (CGFloat y = 0; y < NSHeight(self.bounds); y += self.rowHeight) NSRectFill(NSMakeRect(0, round(y), NSWidth(self.bounds), 1));
    }
    if (self.topLine) {
        [(self.lineColor ?: [NSColor colorWithWhite:0.078 alpha:1]) setFill];
        CGFloat lh = self.lineHeight > 0 ? self.lineHeight : 1;
        NSRectFill(NSMakeRect(0, NSHeight(self.bounds) - lh, NSWidth(self.bounds), lh));
    }
}
@end

#pragma mark - Text view

@implementation SKFooterHost
- (BOOL)sk_shouldShow {
    id m = self.module;
    return m && [m sk_isShowing] && [[m valueForKey:@"emptyKind"] integerValue] == 0;
}
- (void)viewWillDraw {
    BOOL show = [self sk_shouldShow];
    for (NSView *v in self.subviews) if (v.hidden == show) v.hidden = !show;
    [super viewWillDraw];
}
- (NSView *)hitTest:(NSPoint)p { return [self sk_shouldShow] ? [super hitTest:p] : nil; }
@end

@implementation SKTranscriptTextView
- (void)drawViewBackgroundInRect:(NSRect)rect {
    [super drawViewBackgroundInRect:rect];
    [self.module sk_drawDecorationsInRect:rect];
}
// Hover over a speaker name's line shows FCP's role color circle beside the name.
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *t in self.trackingAreas) if (t.owner == self && (t.options & NSTrackingMouseMoved)) [self removeTrackingArea:t];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect owner:self userInfo:nil]];
}
- (void)mouseMoved:(NSEvent *)e {
    [super mouseMoved:e];
    [self.module sk_hoverAtViewPoint:[self convertPoint:e.locationInWindow fromView:nil]];
}
- (void)mouseExited:(NSEvent *)e {
    [super mouseExited:e];
    [self.module sk_hoverAtViewPoint:NSMakePoint(-1e6, -1e6)];
}
// Map a point in view coordinates to a character and tell the module. Returns NO if the point is not on a glyph.
- (BOOL)sk_handleClickAtViewPoint:(NSPoint)p {
    p.x -= self.textContainerOrigin.x; p.y -= self.textContainerOrigin.y;
    CGFloat frac = 0;
    NSUInteger glyph = [self.layoutManager glyphIndexForPoint:p inTextContainer:self.textContainer fractionOfDistanceThroughGlyph:&frac];
    NSRect r = [self.layoutManager boundingRectForGlyphRange:NSMakeRange(glyph, 1) inTextContainer:self.textContainer];
    if (!NSPointInRect(p, r)) return NO;
    if ([self.module sk_clickedCharacterAtIndex:[self.layoutManager characterIndexForGlyphAtIndex:glyph]]) {
        // Hand keyboard focus to whatever the transcript belongs to once the click finishes, so
        // Space/JKL drive playback straight away instead of landing in this text view.
        dispatch_async(dispatch_get_main_queue(), ^{ [self.module sk_focusPlaybackOwner]; });
    }
    return YES;
}

// A plain click seeks; a drag leaves a selection, which we widen to whole words and keep focus for.
// Right-click: speaker menu for the clicked line (or the current selection).
- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSPoint q = NSMakePoint(p.x - self.textContainerOrigin.x, p.y - self.textContainerOrigin.y);
    NSUInteger glyph = [self.layoutManager glyphIndexForPoint:q inTextContainer:self.textContainer];
    NSMenu *menu = [self.module sk_contextMenuAtIndex:[self.layoutManager characterIndexForGlyphAtIndex:glyph]];
    return menu ?: [super menuForEvent:event];
}

// A double-click opens the word for correction.
- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    [super mouseDown:event];   // returns after mouse-up
    if (event.clickCount == 2) {
        NSPoint q = NSMakePoint(p.x - self.textContainerOrigin.x, p.y - self.textContainerOrigin.y);
        NSUInteger glyph = [self.layoutManager glyphIndexForPoint:q inTextContainer:self.textContainer];
        NSUInteger idx = [self.layoutManager characterIndexForGlyphAtIndex:glyph];
        if ([self.module sk_speakerLabelAtIndex:idx]) [self.module sk_beginEditingSpeakerAtIndex:idx];
        else [self.module sk_beginEditingWord:[self.module sk_wordAtIndex:idx]];
        return;
    }
    if (self.selectedRange.length == 0) [self sk_handleClickAtViewPoint:p];
    else { [self.module sk_snapSelectionToWords]; [self.module sk_markSourceSelection]; }
}

// Delete cuts the selected words out of the timeline (Shift-Delete leaves a gap). Every other
// key belongs to FCP: pass it to the timeline, then take focus back so the selection stays live.
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (self.window.firstResponder == self && (event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == NSEventModifierFlagCommand
        && [event.charactersIgnoringModifiers isEqualToString:@"f"]) { [self.module sk_focusSearch]; return YES; }
    // Cmd-C copies the transcript text (FCP's Edit › Copy would copy timeline clips);
    // Cmd-A selects the whole transcript.
    if (self.window.firstResponder == self && (event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == NSEventModifierFlagCommand) {
        NSString *k = event.charactersIgnoringModifiers.lowercaseString;
        if ([k isEqualToString:@"c"]) { if (![self.module sk_copyToPasteboard]) NSBeep(); return YES; }
        if ([k isEqualToString:@"a"]) { self.selectedRange = NSMakeRange(0, self.textStorage.length); return YES; }
    }
    return [super performKeyEquivalent:event];
}

- (void)copy:(id)sender { if (![self.module sk_copyToPasteboard]) NSBeep(); }

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(copy:)) return [self.module sk_copyText].length > 0;
    return [super validateMenuItem:item];
}

- (void)keyDown:(NSEvent *)event {
    if ((event.keyCode == 36 || event.keyCode == 76) && self.selectedRange.length > 0) {   // Return: correct the selected word
        SKWord *w = [self.module sk_selectedSpokenWords].firstObject ?: [self.module sk_wordAtIndex:self.selectedRange.location];   // the selection may start on a speaker name
        [self.module sk_beginEditingWord:w];
        return;
    }
    BOOL isDelete = event.keyCode == 51 || event.keyCode == 117;
    if (isDelete && self.selectedRange.length > 0) {
        TLog(@"keyDown delete (shift=%d)", (event.modifierFlags & NSEventModifierFlagShift) != 0);
        if (![self.module sk_deleteSelectionLift:(event.modifierFlags & NSEventModifierFlagShift) != 0]) NSBeep();
        return;
    }
    static BOOL forwarding;
    if (forwarding) return;
    forwarding = YES;
    [self.module sk_focusPlaybackOwner];
    [NSApp sendEvent:event];
    forwarding = NO;
    if (self.selectedRange.length > 0) [self.window makeFirstResponder:self];
}
@end

#pragma mark - Module

@implementation SKInspectorModuleTranscript
- (void)sk_build {
    if (self.built) return;
    self.built = YES;
    gModule = self;
    self.highlighted = NSMakeRange(NSNotFound, 0);
    NSView *container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 400, 600)];
    container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSButton *(^barButton)(SEL) = ^(SEL action) {
        NSButton *b = [NSButton buttonWithTitle:@"" target:self action:action];
        b.bezelStyle = NSBezelStylePush; b.controlSize = NSControlSizeSmall;
        b.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
        return b;
    };
    self.fillerButton = barButton(@selector(sk_deleteFillersClicked:));
    self.pauseButton = barButton(@selector(sk_deletePausesClicked:));
    NSPopUpButton *threshold = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    threshold.controlSize = NSControlSizeSmall; threshold.font = self.fillerButton.font;
    for (NSNumber *tenths in @[@3, @5, @10, @20]) {
        [threshold addItemWithTitle:[NSString stringWithFormat:@"≥ %.1fs", tenths.intValue / 10.0]];
        threshold.lastItem.tag = tenths.intValue;
    }
    [threshold selectItemWithTag:(NSInteger)llround(gPauseThreshold * 10)];
    threshold.target = self; threshold.action = @selector(sk_thresholdChanged:);
    threshold.toolTip = @"Shortest silence shown as a pause";
    self.thresholdPopup = threshold;
    NSPopUpButton *(^barPopup)(BOOL) = ^(BOOL pullsDown) {
        NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:pullsDown];
        pop.controlSize = NSControlSizeSmall; pop.font = self.fillerButton.font;
        return pop;
    };
    self.speakerPopup = barPopup(NO);
    self.speakerPopup.target = self; self.speakerPopup.action = @selector(sk_filterChanged:);
    self.speakerPopup.toolTip = @"Show only one speaker";
    self.assignPopup = barPopup(YES);
    self.assignPopup.toolTip = @"Label the selected words";
    self.detectButton = barButton(@selector(sk_detectSpeakers:));
    // Row 3: find.  Row 4: replace.
    self.searchField = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    self.searchField.controlSize = NSControlSizeSmall; self.searchField.font = self.fillerButton.font;
    self.searchField.placeholderString = @"Find in transcript";
    self.searchField.sendsSearchStringImmediately = YES;
    self.searchField.delegate = self;
    self.findCount = [NSTextField labelWithString:@""];
    self.findCount.font = self.fillerButton.font; self.findCount.textColor = [NSColor secondaryLabelColor];
    self.prevButton = barButton(@selector(sk_findPrev:)); self.prevButton.title = @"‹";
    self.nextButton = barButton(@selector(sk_findNext:)); self.nextButton.title = @"›";
    self.replaceField = [NSTextField textFieldWithString:@""];
    self.replaceField.controlSize = NSControlSizeSmall; self.replaceField.font = self.fillerButton.font;
    self.replaceField.placeholderString = @"Replace with";
    self.replaceField.delegate = self;
    self.replaceButton = barButton(@selector(sk_replaceOneClicked:)); self.replaceButton.title = @"Replace";
    self.replaceAllButton = barButton(@selector(sk_replaceAllClicked:)); self.replaceAllButton.title = @"All";
    for (NSControl *f in @[self.searchField, self.replaceField]) {
        [f setContentHuggingPriority:NSLayoutPriorityDefaultLow - 10 forOrientation:NSLayoutConstraintOrientationHorizontal];
        [f.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;
    }
    // Row 5: export and captions.
    self.exportPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:YES];
    self.exportPopup.controlSize = NSControlSizeSmall; self.exportPopup.font = self.fillerButton.font;
    [self.exportPopup addItemWithTitle:@"Export"];
    NSArray *exportItems = @[@[@"Transcript with timecodes…", @3], @[@"Transcript by speaker…", @4], @[@"Plain text (no timecodes)…", @0], @[@"Subtitles (SRT)…", @2]];
    for (NSArray *e in exportItems) {
        NSMenuItem *it = [self.exportPopup.menu addItemWithTitle:e[0] action:@selector(sk_exportMenu:) keyEquivalent:@""];
        it.target = self; it.tag = [e[1] integerValue];
    }
    self.captionsButton = barButton(@selector(sk_createCaptions:)); self.captionsButton.title = @"Create Captions";
    self.captionsButton.toolTip = @"Add the transcript to the timeline as native captions";
    // View settings: timecode style, text size, color bars.
    self.timecodePopup = barPopup(NO);
    for (NSArray *t in @[@[@"Short (0:10)", @0], @[@"Min:Sec:Frames (0:10:12)", @1], @[@"Project Timecode (00:00:10:12)", @2], @[@"Hidden", @3]]) {
        [self.timecodePopup addItemWithTitle:t[0]];
        self.timecodePopup.lastItem.tag = [t[1] integerValue];
    }
    [self.timecodePopup selectItemWithTag:SKTimecodeMode()];
    self.timecodePopup.target = self; self.timecodePopup.action = @selector(sk_timecodeChanged:);
    self.timecodePopup.toolTip = @"How each line's time is shown";
    self.barsCheckbox = [NSButton checkboxWithTitle:@"" target:self action:@selector(sk_barsChanged:)];
    self.barsCheckbox.controlSize = NSControlSizeSmall;
    self.barsCheckbox.state = SKColorBars() ? NSControlStateValueOn : NSControlStateValueOff;
    self.barsCheckbox.toolTip = @"A bar in the speaker's color beside their lines";
    self.darkCheckbox = [NSButton checkboxWithTitle:@"" target:self action:@selector(sk_darkChanged:)];
    self.darkCheckbox.controlSize = NSControlSizeSmall;
    self.darkCheckbox.state = [[NSUserDefaults standardUserDefaults] boolForKey:kSKDarkBackgroundKey] ? NSControlStateValueOn : NSControlStateValueOff;
    self.darkCheckbox.toolTip = @"Darker transcript background (otherwise the same gray as these rows)";
    self.timingCheckbox = [NSButton checkboxWithTitle:@"" target:self action:@selector(sk_timingChanged:)];
    self.timingCheckbox.controlSize = NSControlSizeSmall;
    self.timingCheckbox.state = SKPreciseTiming() ? NSControlStateValueOn : NSControlStateValueOff;
    self.timingCheckbox.toolTip = @"Use the word timings from Speakers › Detect (Parakeet) instead of Final Cut Pro's, which are often a few tenths of a second early. English transcripts only; the words themselves are always Final Cut Pro's. Files detected before this option existed need Re-detect once.";
    self.languagePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 200, 22) pullsDown:NO];
    self.languagePopup.controlSize = NSControlSizeSmall;
    self.languagePopup.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    self.languagePopup.target = self; self.languagePopup.action = @selector(sk_languageChanged:);
    [self.languagePopup setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.languagePopup.toolTip = @"Language Transcribe uses (Final Cut Pro 13's list). Clips already transcribed keep the language they were transcribed in.";
    {
        NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:kSKTranscribeLanguageKey];
        if (!saved) {   // FCP's own default for Analyze and Fix
            NSString *d = [[NSUserDefaults standardUserDefaults] stringForKey:@"FFAnalyzeAndFixTranscriptionLanguage"];
            saved = d.length ? [d stringByReplacingOccurrencesOfString:@"_" withString:@"-"] : @"en-US";
        }
        for (NSArray *l in SKTranscribeLocales()) {
            [self.languagePopup addItemWithTitle:l[1]];
            self.languagePopup.lastItem.representedObject = l[0];
            if ([l[0] isEqualToString:saved]) [self.languagePopup selectItem:self.languagePopup.lastItem];
        }
    }

    // FCP inspector layout (v63): sections with a header band, labelled rows on the lighter gray,
    // the transcript below, and Export / Create Captions in a footer bar.
    NSMutableArray *sections = [NSMutableArray array];
    NSArray *(^makeRow)(NSString *, NSArray *) = ^NSArray *(NSString *label, NSArray *views) {
        NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 400, 26)];
        NSTextField *l = [NSTextField labelWithString:label];
        l.alignment = NSTextAlignmentLeft;   // v110: labels on the left at x = 26
        l.textColor = [NSColor colorWithWhite:0.71 alpha:1];
        NSStackView *st = [NSStackView stackViewWithViews:views];
        st.orientation = NSUserInterfaceLayoutOrientationHorizontal; st.spacing = 6;
        st.alignment = NSLayoutAttributeCenterY;
        st.translatesAutoresizingMaskIntoConstraints = YES;
        [row addSubview:l]; [row addSubview:st];
        return @[row, l, st];
    };
    void (^addSection)(NSString *, NSString *, NSArray *) = ^(NSString *sid, NSString *title, NSArray *rows) {
        SKSectionHeaderView *h = [[SKSectionHeaderView alloc] initWithTitle:title sectionID:sid owner:self];
        h.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
        [container addSubview:h];
        NSMutableDictionary *sec = [@{@"id": sid, @"header": h} mutableCopy];
        if (rows.count) {
            SKFillView *box = [[SKFillView alloc] initWithFrame:NSMakeRect(0, 0, 400, 26 * rows.count)];
            box.fill = [NSColor colorWithWhite:0.176 alpha:1];   // #2D2D2D, FCP's parameter rows
            box.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
            for (NSArray *r in rows) [box addSubview:r[0]];
            [container addSubview:box];
            sec[@"box"] = box; sec[@"rows"] = rows;
        }
        [sections addObject:sec];
    };
    // v110: one control per row, labels left, values right (FCP's inspector).
    addSection(@"cleanup", @"Cleanup", @[makeRow(@"Fillers", @[self.fillerButton]), makeRow(@"Pauses", @[self.pauseButton]),
                                         makeRow(@"Pauses longer than", @[threshold])]);
    addSection(@"speakers", @"Speakers", @[makeRow(@"Show", @[self.speakerPopup]), makeRow(@"Detection", @[self.detectButton])]);
    addSection(@"view", @"View", @[makeRow(@"Timecode", @[self.timecodePopup]), makeRow(@"Text size", @[[self sk_makeSizeControl]]),
                                   makeRow(@"Color bars", @[self.barsCheckbox]), makeRow(@"Dark background", @[self.darkCheckbox]),
                                   makeRow(@"Precise word timing", @[self.timingCheckbox])]);
    addSection(@"find", @"Find & Replace", @[makeRow(@"Find", @[self.searchField, self.findCount, self.prevButton, self.nextButton]),
                                             makeRow(@"Replace", @[self.replaceField, self.replaceButton, self.replaceAllButton])]);
    addSection(@"transcript", @"Transcript", @[makeRow(@"Language", @[self.languagePopup])]);
    self.sections = sections;
    SKFillView *footer = [[SKFillView alloc] initWithFrame:NSMakeRect(0, 0, 400, 30)];
    footer.fill = [NSColor colorWithWhite:0.122 alpha:1]; footer.topLine = YES;
    footer.lineColor = [NSColor colorWithWhite:0.176 alpha:1]; footer.lineHeight = 2;   // v110: the same 2 px separator as the sections
    footer.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    NSStackView *fst = [[NSStackView alloc] initWithFrame:footer.bounds];
    fst.orientation = NSUserInterfaceLayoutOrientationHorizontal; fst.spacing = 6;
    fst.translatesAutoresizingMaskIntoConstraints = YES;
    fst.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.helpButton =[NSButton buttonWithTitle:@"" target:self action:@selector(sk_openManual:)];
    self.helpButton.bezelStyle = NSBezelStyleHelpButton; self.helpButton.controlSize = NSControlSizeSmall;
    self.helpButton.title = @""; self.helpButton.contentTintColor = [NSColor labelColor];   // v116: the standard gray help button (the ? had taken the accent color)
    self.helpButton.toolTip = @"Open the Transcript Tab manual in your browser";
    [fst addView:self.helpButton inGravity:NSStackViewGravityLeading];   // v117: help at the bottom-left (HIG), then Export
    [fst addView:self.exportPopup inGravity:NSStackViewGravityLeading];
    SKFooterHost *host = [[SKFooterHost alloc] initWithFrame:NSMakeRect(0, 0, 400, 28)];
    host.module = self; host.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [host addSubview:fst];
    self.footerHost = host;
    footer.hidden = YES;   // v124: the old bar of ours stays unused
    [container addSubview:footer];
    self.footer = footer; self.footerStack = fst;
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 30, 400, 400)];
    sv.hasVerticalScroller = YES;
    sv.drawsBackground = YES; sv.backgroundColor = SKTranscriptBackground();   // row gray #2D2D2D (v73), or dark with View › Background (v74)
    sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    SKTranscriptTextView *tv = [[SKTranscriptTextView alloc] initWithFrame:sv.bounds];
    tv.module = self;
    // v118: selection in FCP's lighter slate-blue, the same whether or not the panel has focus
    tv.selectedTextAttributes = @{NSBackgroundColorAttributeName: [NSColor clearColor],   // drawn by SKTranscriptTextView (v119)
                                  NSForegroundColorAttributeName: [NSColor whiteColor]};
    { SKSelectionLayoutManager *slm = [SKSelectionLayoutManager new]; slm.selView = tv; [tv.textContainer replaceLayoutManager:slm]; }
    tv.editable = NO; tv.drawsBackground = NO;
    tv.textContainerInset = NSMakeSize(26, 8);   // v110: timecodes start at x = 26, like the labels
    tv.autoresizingMask = NSViewWidthSizable;
    sv.documentView = tv;
    self.transcribeButton = barButton(@selector(sk_transcribeClicked:));
    self.transcribeButton.title = @"Transcribe";
    self.transcribeButton.bezelStyle = NSBezelStyleRounded;
    self.transcribeButton.controlSize = NSControlSizeRegular;
    self.transcribeButton.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    self.transcribeButton.bezelColor = [NSColor controlAccentColor];
    self.transcribeButton.toolTip = @"Transcribe with Final Cut Pro's built-in transcription (same as Modify › Analyze and Fix › Transcribe); the transcript is saved in the library";
    self.transcribeButton.hidden = YES;
    // v110: the no-transcript / transcribing / failed view, over the transcript area.
    NSView *ev = [[NSView alloc] initWithFrame:NSMakeRect(0, 30, 400, 400)];
    ev.hidden = YES;
    self.emptyIcon = [NSImageView imageViewWithImage:[NSImage new]];
    self.emptyIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
    self.emptySpinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0, 0, 32, 32)];
    self.emptySpinner.style = NSProgressIndicatorStyleSpinning; self.emptySpinner.indeterminate = YES; self.emptySpinner.hidden = YES;
    self.emptyTitleLabel = [NSTextField labelWithString:@""];
    self.emptyTitleLabel.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    self.emptyTitleLabel.textColor = [NSColor colorWithWhite:0.93 alpha:1]; self.emptyTitleLabel.alignment = NSTextAlignmentCenter;
    self.emptyBodyLabel = [NSTextField wrappingLabelWithString:@""];
    self.emptyBodyLabel.font = [NSFont systemFontOfSize:12];
    self.emptyBodyLabel.textColor = [NSColor colorWithWhite:0.62 alpha:1]; self.emptyBodyLabel.alignment = NSTextAlignmentCenter;
    self.emptyBodyLabel.selectable = NO;
    for (NSView *v in @[self.emptyIcon, self.emptySpinner, self.emptyTitleLabel, self.emptyBodyLabel, self.transcribeButton]) [ev addSubview:v];
    self.emptyView = ev;
    NSImage *wheel = SKColorDotImage(0);   // v109: a dot in the speaker's own color (was FCP's role color circle); recolored on hover
    self.colorWheelButton = [NSButton buttonWithImage:wheel target:self action:@selector(sk_colorWheelClicked:)];
    self.colorWheelButton.bordered = NO;
    self.colorWheelButton.imageScaling = NSImageScaleProportionallyDown;
    self.colorWheelButton.frame = NSMakeRect(0, 0, 16, 16);
    self.colorWheelButton.hidden = YES;
    self.colorWheelButton.toolTip = @"Change this speaker's color";
    [tv addSubview:self.colorWheelButton];
    [container addSubview:sv];
    [container addSubview:ev];
    self.textView = tv; self.scroll = sv; self.container = container;
    // v110: rows and right-aligned controls are placed by hand, so lay them out again whenever the inspector is resized.
    container.postsFrameChangedNotifications = YES;
    __weak SKInspectorModuleTranscript *wl = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:NSViewFrameDidChangeNotification object:container queue:nil usingBlock:^(NSNotification *n) { [wl sk_layoutSections]; }];
    [self sk_applyControlScale];
    [self setView:container];
    __weak SKInspectorModuleTranscript *weakSelf = self;
    self.timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) { [weakSelf sk_tick]; }];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    TLog(@"module view built");
    // Test hooks (no real mouse needed): post these NSNotifications with a string object.
    //   SKTranscriptTestClick  "word"          click that word
    //   SKTranscriptTestSelect "some words"    select that text and focus the view
    //   SKTranscriptTestDelete "ripple"|"lift" delete the current selection
    //   SKTranscriptTestBulk   "fillers"|"pauses" run the bulk-delete buttons
    //   SKTranscriptTestThreshold "0.2"        set the pause threshold in seconds
    //   SKTranscriptTestFind "find:text" | "next" | "replace:new" | "replaceall:new" | "edit:word" | "editspeaker:Name" | "type:text" | "key:return|tab|escape"
    //   SKTranscriptTestExport "txt:/path" | "tc:/path" | "srt:/path" | "premiere:/path" | "captions"
    //   SKTranscriptTestSource "append" | "insert" | "overwrite" | "connect"
    //   SKTranscriptTestSize "0" | "1" | "2"   text size: normal, 125%, 150%
    //   SKTranscriptTestSpeaker "detect" | "filter:Name" | "filter:" | "assign:Name" | "rename:Old=New" | "selectall" | "context:word=Menu item"
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:@"SKTranscriptTestClick" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        SKInspectorModuleTranscript *m = weakSelf;
        NSRange r = [m.textView.string rangeOfString:[n.object description]];
        if (r.location == NSNotFound) { TLog(@"test click: word not found"); return; }
        NSRange g = [m.textView.layoutManager glyphRangeForCharacterRange:r actualCharacterRange:NULL];
        NSRect rect = [m.textView.layoutManager boundingRectForGlyphRange:g inTextContainer:m.textView.textContainer];
        NSPoint p = NSMakePoint(NSMidX(rect) + m.textView.textContainerOrigin.x, NSMidY(rect) + m.textView.textContainerOrigin.y);
        TLog(@"test click '%@' hit=%d", n.object, [m.textView sk_handleClickAtViewPoint:p]);
    }];
    [nc addObserverForName:@"SKTranscriptTestSelect" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        SKInspectorModuleTranscript *m = weakSelf;
        // "from…to" selects from the first match of `from` through the next match of `to`.
        NSString *text = m.textView.string;
        NSArray *ends = [[n.object description] componentsSeparatedByString:@"…"];
        NSRange r = [text rangeOfString:ends.firstObject];
        if (ends.count == 2 && r.location != NSNotFound) {
            NSRange tail = [text rangeOfString:ends[1] options:0 range:NSMakeRange(r.location, text.length - r.location)];
            r = tail.location == NSNotFound ? tail : NSUnionRange(r, tail);
        }
        if (r.location == NSNotFound) { TLog(@"test select: text not found (%@)", n.object); return; }
        [m.textView.window makeFirstResponder:m.textView];
        m.textView.selectedRange = r;
        [m sk_snapSelectionToWords];
        [m sk_markSourceSelection];
        TLog(@"test select '%@' -> %lu item(s) firstResponder=%@", n.object, (unsigned long)[m sk_selectedWords].count, [m.textView.window.firstResponder class]);
    }];
    [nc addObserverForName:@"SKTranscriptTestDelete" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        TLog(@"test delete %@ ok=%d", n.object, [weakSelf sk_deleteSelectionLift:[[n.object description] isEqualToString:@"lift"]]);
    }];
    [nc addObserverForName:@"SKTranscriptTestThreshold" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        gPauseThreshold = [[n.object description] doubleValue];
        [weakSelf sk_refresh];
    }];
    [nc addObserverForName:@"SKTranscriptTestSpeaker" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        SKInspectorModuleTranscript *m = weakSelf;
        NSString *cmd = [n.object description], *arg = @"";
        NSRange colon = [cmd rangeOfString:@":"];
        if (colon.location != NSNotFound) { arg = [cmd substringFromIndex:colon.location + 1]; cmd = [cmd substringToIndex:colon.location]; }
        if ([cmd isEqualToString:@"detect"]) [m sk_detectSpeakers:nil];
        else if ([cmd isEqualToString:@"filter"]) [m sk_setFilter:arg];
        else if ([cmd isEqualToString:@"assign"]) TLog(@"test assign ok=%d", [m sk_assignSpeaker:arg]);
        else if ([cmd isEqualToString:@"rename"]) {
            NSArray *parts = [arg componentsSeparatedByString:@"="];
            TLog(@"test rename ok=%d", parts.count == 2 && [m sk_renameSpeaker:parts[0] to:parts[1]]);
        } else if ([cmd isEqualToString:@"context"]) {   // "context:word=Item title"
            NSArray *parts = [arg componentsSeparatedByString:@"="];
            NSRange r = [m.textView.string rangeOfString:parts.firstObject];
            NSMenu *menu = r.location == NSNotFound ? nil : [m sk_contextMenuAtIndex:r.location];
            if (parts.count == 2) for (NSMenuItem *it in menu.itemArray) if ([it.title isEqualToString:parts[1]] && it.action) {
                ((void(*)(id,SEL,id))objc_msgSend)(it.target, it.action, it); TLog(@"test context chose '%@'", it.title); break;
            }
        } else if ([cmd isEqualToString:@"color"]) {   // "color:Name" or "color:Name=index"
            NSArray *parts = [arg componentsSeparatedByString:@"="];
            if (parts.count == 2) { SKSetSpeakerColorIndex(parts[0], [parts[1] integerValue]); [m sk_refresh]; TLog(@"test color set"); return; }
            for (NSArray *l in m.labelRanges) if ([l[1] isEqualToString:arg]) {
                NSLayoutManager *lm = m.textView.layoutManager;
                NSRect nr = [lm boundingRectForGlyphRange:[lm glyphRangeForCharacterRange:[l[0] rangeValue] actualCharacterRange:NULL] inTextContainer:m.textView.textContainer];
                [m sk_hoverAtViewPoint:NSMakePoint(m.textView.textContainerOrigin.x + NSMidX(nr), m.textView.textContainerOrigin.y + NSMidY(nr))];
                TLog(@"test color: circle %@ at %@", m.colorWheelButton.hidden ? @"hidden" : @"shown", NSStringFromRect(m.colorWheelButton.frame));
                [m.colorWheelButton performClick:nil];
                NSButton *wb = m.colorWheelButton;
                TLog(@"test color: after click circle hidden=%d image=%@ super=%@ panel=%d", wb.hidden, NSStringFromSize(wb.image.size), [wb.superview class], m.colorPanel != nil);
                NSRect around = NSInsetRect(wb.frame, -90, -14);
                NSBitmapImageRep *tr = [m.textView bitmapImageRepForCachingDisplayInRect:around];
                [m.textView cacheDisplayInRect:around toBitmapImageRep:tr];
                [[tr representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@"/tmp/sk-wheel.png" atomically:YES];
                NSView *v = m.colorPanel.contentView;
                NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
                [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
                [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@"/tmp/sk-color-picker.png" atomically:YES];
                TLog(@"test color picker shown, saved /tmp/sk-color-picker.png");
                break;
            }
        } else if ([cmd isEqualToString:@"selectall"]) {
            [m.textView.window makeFirstResponder:m.textView];
            m.textView.selectedRange = NSMakeRange(0, m.textView.string.length);
            TLog(@"test selectall: %lu item(s)", (unsigned long)[m sk_selectedWords].count);
        }
    }];
    [nc addObserverForName:@"SKTranscriptTestFind" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        SKInspectorModuleTranscript *m = weakSelf;
        NSString *cmd = [n.object description], *arg = @"";
        NSRange colon = [cmd rangeOfString:@":"];
        if (colon.location != NSNotFound) { arg = [cmd substringFromIndex:colon.location + 1]; cmd = [cmd substringToIndex:colon.location]; }
        if ([cmd isEqualToString:@"find"]) { m.searchField.stringValue = arg; m.findIndex = 0; [m sk_updateFind:YES]; }
        else if ([cmd isEqualToString:@"next"]) [m sk_findStep:+1];
        else if ([cmd isEqualToString:@"replace"] || [cmd isEqualToString:@"replaceall"]) { m.replaceField.stringValue = arg; [m sk_replaceAll:[cmd isEqualToString:@"replaceall"]]; }
        else if ([cmd isEqualToString:@"key"] && m.editField) {   // what Return / Tab / Escape send to the editor
            SEL sel = [arg isEqualToString:@"tab"] ? @selector(insertTab:) : [arg isEqualToString:@"escape"] ? @selector(cancelOperation:) : @selector(insertNewline:);
            [m control:m.editField textView:(NSTextView *)m.editField.currentEditor doCommandBySelector:sel];
        }
        else if ([cmd isEqualToString:@"editspeaker"]) {
            for (NSArray *l in m.labelRanges) if ([l[1] isEqualToString:arg]) { [m sk_beginEditingSpeakerAtIndex:[l[0] rangeValue].location]; break; }
        }
        else if ([cmd isEqualToString:@"type"] && m.editField) m.editField.stringValue = arg;
        else if ([cmd isEqualToString:@"edit"]) {
            NSRange r = [m.textView.string rangeOfString:arg];
            [m sk_beginEditingWord:r.location == NSNotFound ? nil : [m sk_wordAtIndex:r.location]];
        }
        TLog(@"test find %@ -> count label '%@' playhead %.2f", n.object, m.findCount.stringValue, SKPlayheadSeconds());
    }];
    [nc addObserverForName:@"SKTranscriptTestExport" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        SKInspectorModuleTranscript *m = weakSelf;
        NSString *cmd = [n.object description];
        if ([cmd isEqualToString:@"captions"]) { TLog(@"test captions ok=%d", [m sk_createCaptions:nil]); return; }
        if ([cmd isEqualToString:@"copy"]) { TLog(@"test copy ok=%d", [m sk_copyToPasteboard]); return; }
        NSRange colon = [cmd rangeOfString:@":"];
        if (colon.location == NSNotFound) return;
        NSInteger kind = [@[@"txt", @"tc", @"srt", @"premiere", @"speakers"] indexOfObject:[cmd substringToIndex:colon.location]];
        if (kind != NSNotFound) [m sk_export:kind toPath:[cmd substringFromIndex:colon.location + 1]];
    }];
    // Find a browser clip by name in any open library, report it, and select it whole in the browser.
    [nc addObserverForName:@"SKTranscriptTestSize" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        weakSelf.sizeControl.selectedSegment = [[n.object description] integerValue];
        [weakSelf sk_sizeChanged:weakSelf.sizeControl];
    }];
    [nc addObserverForName:@"SKTranscriptTestSource" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        TLog(@"test source %@ ok=%d", n.object, [weakSelf sk_editSource:[n.object description]]);
    }];
    [nc addObserverForName:@"SKTranscriptTestBulk" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        TLog(@"test bulk %@ ok=%d", n.object, [weakSelf sk_deleteAllFillers:[[n.object description] isEqualToString:@"fillers"]]);
    }];
    [self sk_refresh];
}
// FCP can create a fresh module for the tab (e.g. after the app is deactivated and reactivated)
// without asking it to load a view, which left the tab blank. Build at creation instead.
- (instancetype)init {
    self = [super init];
    if (self) { TLog(@"module created %p", self); [self sk_build]; }
    return self;
}
- (void)dealloc { TLog(@"module released %p", self); [_timer invalidate]; }
// Text size: three segments drawn as "A" at increasing sizes.
- (NSSegmentedControl *)sk_makeSizeControl {
    NSMutableArray *images = [NSMutableArray array];
    for (NSNumber *pt in @[@9, @11, @13]) {
        NSAttributedString *a = [[NSAttributedString alloc] initWithString:@"A" attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:pt.doubleValue weight:NSFontWeightMedium], NSForegroundColorAttributeName: [NSColor blackColor]}];
        NSImage *img = [NSImage imageWithSize:NSMakeSize(12, 14) flipped:NO drawingHandler:^BOOL(NSRect r) {
            NSSize sz = a.size;
            [a drawAtPoint:NSMakePoint((r.size.width - sz.width) / 2, (r.size.height - sz.height) / 2)];
            return YES;
        }];
        img.template = YES;
        [images addObject:img];
    }
    NSSegmentedControl *seg = [NSSegmentedControl segmentedControlWithImages:images trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(sk_sizeChanged:)];
    seg.controlSize = NSControlSizeSmall;
    seg.segmentStyle = NSSegmentStyleRounded;
    NSArray *labels = @[@"Normal text", @"Larger text (125%)", @"Largest text (150%)"];
    for (NSInteger i = 0; i < 3; i++) {
        [seg setToolTip:labels[i] forSegment:i];
        [seg.cell setTag:i forSegment:i];
        if (fabs(kSKTextScales[i] - SKTextScale()) < 0.01) seg.selectedSegment = i;
    }
    seg.toolTip = @"Transcript text size";
    self.sizeControl = seg;
    return seg;
}
- (void)sk_sizeChanged:(NSSegmentedControl *)sender {
    NSInteger i = MAX(0, MIN(2, sender.selectedSegment));
    [[NSUserDefaults standardUserDefaults] setDouble:kSKTextScales[i] forKey:kSKTextScaleKey];
    TLog(@"text size -> %.0f%%", kSKTextScales[i] * 100);
    [self sk_endEditing:YES];
    [self sk_applyControlScale];
    [self sk_refresh];
}

// Sets the controls' size and fonts, then lays the sections out.
- (void)sk_applyControlScale {
    // Controls, section headers and the footer stay at FCP's inspector size: Text size only scales
    // the transcript (v71). Before v71 it scaled the whole panel.
    NSControlSize size = NSControlSizeSmall;
    NSFont *font = [NSFont systemFontOfSize:[NSFont systemFontSizeForControlSize:NSControlSizeSmall]];
    for (NSControl *c in @[self.fillerButton, self.pauseButton, self.thresholdPopup, self.speakerPopup, self.detectButton,
                           self.exportPopup, self.captionsButton, self.searchField, self.prevButton, self.nextButton,
                           self.replaceField, self.replaceButton, self.replaceAllButton]) {
        c.controlSize = size; c.font = font;
    }
    self.findCount.font = font;
    self.sizeControl.controlSize = size;
    self.timecodePopup.controlSize = size; self.timecodePopup.font = font;
    self.barsCheckbox.controlSize = size; self.barsCheckbox.font = font;
    self.darkCheckbox.controlSize = size; self.darkCheckbox.font = font;
    self.timingCheckbox.controlSize = size; self.timingCheckbox.font = font;
    self.languagePopup.controlSize = size; self.languagePopup.font = font;
    // v110: pop-ups are borderless text with a chevron (12 pt) like FCP's; raised buttons stay for actions.
    NSFont *popFont = [NSFont systemFontOfSize:12];
    for (NSPopUpButton *pop in @[self.thresholdPopup, self.speakerPopup, self.timecodePopup, self.languagePopup, self.exportPopup]) { pop.bordered = NO; pop.font = popFont; if (pop != self.exportPopup) pop.alignment = NSTextAlignmentRight; }
    NSFont *bold = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium], *plain = [NSFont systemFontOfSize:12];
    for (NSDictionary *sec in self.sections) {
        [(SKSectionHeaderView *)sec[@"header"] setFont:bold plain:plain];
        for (NSArray *r in sec[@"rows"]) ((NSTextField *)r[1]).font = plain;
    }
    [self sk_layoutSections];
}

// Stack the sections from the top: header, then its rows unless folded. The transcript fills the
// space down to the footer. Folded sections are remembered in FCP's defaults.
// v110 geometry (measured from FCP's inspector): 25 px header band under a 2 px #2D2D2D line, 24 px rows
// with a 1 px ground divider, labels at x = 26, values right-aligned 29 px from the edge, 32 px footer.
// With no transcript (emptyKind != 0) only the Transcript header, its Language row and the empty view show.
- (void)sk_layoutSections {
    CGFloat W = NSWidth(self.container.bounds), H = NSHeight(self.container.bounds);
    const CGFloat hh = 25, hline = 2, rh = 24, rp = 25, fh = 32, padL = 26, padR = 29, labelW = 120;
    BOOL empty = self.emptyKind != 0;
    CGFloat y = H;
    BOOL first = YES;
    NSArray *collapsed = SKCollapsedSections();
    for (NSDictionary *sec in self.sections) {
        BOOL isTranscript = [sec[@"id"] isEqualToString:@"transcript"];
        SKSectionHeaderView *h = sec[@"header"];
        SKFillView *box = sec[@"box"];
        if (empty && !isTranscript) { h.hidden = YES; box.hidden = YES; continue; }
        h.hidden = NO;
        BOOL closed = [collapsed containsObject:sec[@"id"]];
        h.topLine = !first;
        CGFloat hH = hh + (first ? 0 : hline);
        first = NO;
        h.frame = NSMakeRect(0, y - hH, W, hH); y -= hH;
        h.collapsed = closed;
        if (box) {
            NSArray *rows = sec[@"rows"];
            BOOL showRows = !closed && (!isTranscript || empty);   // Language only matters before Transcribe
            box.hidden = !showRows;
            if (showRows) {
                CGFloat bh = rp * rows.count;
                box.frame = NSMakeRect(0, y - bh, W, bh); box.rowHeight = rp; y -= bh;
                for (NSUInteger i = 0; i < rows.count; i++) {
                    NSArray *r = rows[i];
                    ((NSView *)r[0]).frame = NSMakeRect(0, bh - rp * (i + 1) + 1, W, rh);
                    NSTextField *l = r[1];
                    CGFloat lh = ceil(l.intrinsicContentSize.height);
                    l.frame = NSMakeRect(padL, floor((rh - lh) / 2), labelW, lh);
                    NSStackView *st = r[2];
                    BOOL stretch = [st.arrangedSubviews containsObject:self.searchField] || [st.arrangedSubviews containsObject:self.replaceField];
                    if (stretch) st.frame = NSMakeRect(padL + labelW, 0, MAX(0, W - padL - labelW - padR), rh);
                    else {
                        CGFloat fw = st.spacing * MAX(0, (NSInteger)st.arrangedSubviews.count - 1);
                        for (NSView *v in st.arrangedSubviews) {
                            CGFloat cw = [v isKindOfClass:[NSControl class]] && ((NSControl *)v).cell ? [((NSControl *)v).cell cellSize].width : 0;
                            fw += MAX(cw, MAX(v.fittingSize.width, v.intrinsicContentSize.width > 0 ? v.intrinsicContentSize.width : 0));
                        }
                        st.frame = NSMakeRect(W - padR - fw, 0, fw, rh);
                        [st layoutSubtreeIfNeeded];   // the stack packs its views to the left: shift so the last one ends at the right edge
                        CGFloat gap = fw - NSMaxX(st.arrangedSubviews.lastObject.frame);
                        if (gap > 0.5) st.frame = NSMakeRect(W - padR - fw + gap, 0, fw, rh);
                    }
                }
                [box setNeedsDisplay:YES];
            }
        }
        if (isTranscript) {   // the transcript text (or the empty view), below its rows
            CGFloat fb = 0;   // v124: no footer of ours (help + Export sit in FCP's footer bar)
            NSRect area = NSMakeRect(0, fb, W, MAX(0, y - fb));
            self.scroll.hidden = closed || empty;
            self.scroll.frame = area;
            self.emptyView.frame = area;
            self.emptyView.hidden = !empty || closed;
            y = fb;
        }
    }
    self.footer.hidden = YES;
    self.footer.frame = NSMakeRect(0, 0, W, fh);

    [self sk_layoutEmpty];
}
// Centers the icon / spinner, title, sentence and button in the empty view.
- (void)sk_layoutEmpty {
    NSView *ev = self.emptyView;
    if (!ev || ev.hidden) return;
    CGFloat W = NSWidth(ev.bounds), H = NSHeight(ev.bounds), bodyW = MIN(400, MAX(120, W - 48));
    NSSize ts = self.emptyTitleLabel.intrinsicContentSize;
    self.emptyBodyLabel.preferredMaxLayoutWidth = bodyW;
    NSRect br = [self.emptyBodyLabel.attributedStringValue boundingRectWithSize:NSMakeSize(bodyW, 1000) options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading];
    CGFloat iconH = self.emptySpinner.hidden ? 52 : 32, bodyH = ceil(br.size.height) + 2;
    BOOL btn = !self.transcribeButton.hidden;
    [self.transcribeButton sizeToFit];
    CGFloat btnH = btn ? MAX(24, NSHeight(self.transcribeButton.frame)) : 0, btnW = btn ? MAX(110, NSWidth(self.transcribeButton.frame) + 20) : 0;
    CGFloat total = iconH + 8 + ceil(ts.height) + 8 + bodyH + (btn ? 12 + btnH : 0);
    CGFloat top = MAX(8, (H - total) / 2 + total * 0.08);   // a little above center
    CGFloat yy = H - top;   // views are not flipped: work down from the top
    NSView *iconView = self.emptySpinner.hidden ? (NSView *)self.emptyIcon : (NSView *)self.emptySpinner;
    CGFloat iw = self.emptySpinner.hidden ? 56 : 32;
    iconView.frame = NSMakeRect(round((W - iw) / 2), yy - iconH, iw, iconH); yy -= iconH + 8;
    self.emptyTitleLabel.frame = NSMakeRect(0, yy - ceil(ts.height), W, ceil(ts.height)); yy -= ceil(ts.height) + 8;
    self.emptyBodyLabel.frame = NSMakeRect(round((W - bodyW) / 2), yy - bodyH, bodyW, bodyH); yy -= bodyH + 12;
    if (btn) self.transcribeButton.frame = NSMakeRect(round((W - btnW) / 2), yy - btnH, btnW, btnH);
}
// Sets the empty view's state: 0 hides it; 1 no transcript, 2 transcribing, 3 failed.
- (void)sk_setEmptyKind:(NSInteger)kind title:(NSString *)title body:(NSString *)body {
    BOOL changed = kind != self.emptyKind;
    self.emptyKind = kind;
    if (kind) {
        self.emptyTitleLabel.stringValue = title ?: @"";
        self.emptyBodyLabel.stringValue = body ?: @"";
        NSString *sym = kind == 3 ? @"exclamationmark.triangle" : @"text.quote";
        NSImage *img = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil];
        NSColor *iconColor = kind == 3 ? [NSColor colorWithSRGBRed:0.88 green:0.57 blue:0.25 alpha:1] : [NSColor colorWithWhite:0.55 alpha:1];
        NSImageSymbolConfiguration *cfg = [[NSImageSymbolConfiguration configurationWithPointSize:44 weight:NSFontWeightLight] configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[iconColor, iconColor]]];
        self.emptyIcon.image = [img imageWithSymbolConfiguration:cfg];
        self.emptyIcon.hidden = kind == 2;
        self.emptySpinner.hidden = kind != 2;
        if (kind == 2) [self.emptySpinner startAnimation:nil]; else [self.emptySpinner stopAnimation:nil];
        self.transcribeButton.hidden = kind == 2;
        if (kind != 2) self.transcribeButton.title = gTranscribeLabel ?: (kind == 3 ? @"Try Again" : @"Transcribe");
    } else {
        [self.emptySpinner stopAnimation:nil];
        self.transcribeButton.hidden = YES;
    }
    if (changed) [self sk_layoutSections]; else [self sk_layoutEmpty];
}
- (void)sk_toggleSection:(NSString *)sid {
    NSMutableArray *c = [SKCollapsedSections() mutableCopy];
    if ([c containsObject:sid]) [c removeObject:sid]; else [c addObject:sid];
    [[NSUserDefaults standardUserDefaults] setObject:c forKey:kSKCollapsedKey];
    TLog(@"section %@ %@", sid, [c containsObject:sid] ? @"hidden" : @"shown");
    [self sk_layoutSections];
}
- (void)sk_timecodeChanged:(NSPopUpButton *)sender {
    [[NSUserDefaults standardUserDefaults] setInteger:sender.selectedTag forKey:kSKTimecodeKey];
    TLog(@"timecode style -> %ld", (long)sender.selectedTag);
    [self sk_refresh];
}
- (void)sk_darkChanged:(NSButton *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.state == NSControlStateValueOn forKey:kSKDarkBackgroundKey];
    self.scroll.backgroundColor = SKTranscriptBackground();
    TLog(@"transcript background -> %@", sender.state == NSControlStateValueOn ? @"dark" : @"gray");
}
- (void)sk_languageChanged:(NSPopUpButton *)sender {
    NSString *l = sender.selectedItem.representedObject;
    if (l) [[NSUserDefaults standardUserDefaults] setObject:l forKey:kSKTranscribeLanguageKey];
    TLog(@"transcribe language -> %@", l);
}
- (void)sk_timingChanged:(NSButton *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.state == NSControlStateValueOn forKey:kSKPreciseTimingKey];
    TLog(@"precise timing -> %d", sender.state == NSControlStateValueOn);
    SKClearAssetCaches();
    [self sk_refresh];
}

- (void)sk_barsChanged:(NSButton *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.state == NSControlStateValueOn forKey:kSKColorBarsKey];
    [self sk_refresh];
}

// Color bars (one per speaker run: from the top of the name to the baseline of their last word)
// and pause capsules, drawn behind the text.
- (void)sk_drawDecorationsInRect:(NSRect)dirty {
    NSTextView *tv = self.textView;
    NSLayoutManager *lm = tv.layoutManager;
    NSTextContainer *tcont = tv.textContainer;
    NSPoint o = tv.textContainerOrigin;
    NSUInteger len = tv.textStorage.length;
    [[NSColor colorWithWhite:1 alpha:0.075] setFill];
    for (NSValue *v in self.pauseRanges) {
        NSRange r = v.rangeValue;
        if (r.location == NSNotFound || NSMaxRange(r) > len) continue;
        NSRange g = [lm glyphRangeForCharacterRange:r actualCharacterRange:NULL];
        [lm enumerateEnclosingRectsForGlyphRange:g withinSelectedGlyphRange:NSMakeRange(NSNotFound, 0) inTextContainer:tcont usingBlock:^(NSRect rr, BOOL *stop) {
            rr = NSInsetRect(NSOffsetRect(rr, o.x, o.y), 0, 1.5);
            if (NSIntersectsRect(rr, dirty)) [[NSBezierPath bezierPathWithRoundedRect:rr xRadius:NSHeight(rr) / 2 yRadius:NSHeight(rr) / 2] fill];
        }];
    }
    if (!SKColorBars()) return;
    for (NSArray *b in self.blocks) {
        NSRange r = [b[0] rangeValue];
        if (r.length == 0 || NSMaxRange(r) > len) continue;
        NSUInteger g0 = [lm glyphIndexForCharacterAtIndex:r.location], g1 = [lm glyphIndexForCharacterAtIndex:NSMaxRange(r) - 1];
        NSRect f0 = [lm lineFragmentRectForGlyphAtIndex:g0 effectiveRange:NULL], f1 = [lm lineFragmentRectForGlyphAtIndex:g1 effectiveRange:NULL];
        CGFloat base0 = NSMinY(f0) + [lm locationForGlyphAtIndex:g0].y, base1 = NSMinY(f1) + [lm locationForGlyphAtIndex:g1].y;
        NSFont *nameFont = [tv.textStorage attribute:NSFontAttributeName atIndex:r.location effectiveRange:NULL];
        CGFloat top = base0 - (nameFont ? nameFont.capHeight : 8);
        NSRect bar = NSMakeRect(o.x + self.barX, o.y + top, 2, MAX(2, base1 - top));
        if (!NSIntersectsRect(bar, dirty)) continue;
        [(NSColor *)b[1] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:1 yRadius:1] fill];
    }
}

// Row 6: edit the marked source range into the timeline.
- (NSArray *)sk_makeSourceButtons:(NSButton *(^)(SEL))barButton {
    NSMutableArray *buttons = [NSMutableArray array];
    for (NSArray *b in @[@[@"Append", @"append", @"E"], @[@"Insert", @"insert", @"W"], @[@"Overwrite", @"overwrite", @"D"], @[@"Connect", @"connect", @"Q"]]) {
        NSButton *btn = barButton(@selector(sk_sourceButton:));
        btn.title = b[0]; btn.identifier = b[1];
        btn.toolTip = [NSString stringWithFormat:@"%@ the marked range to the timeline (%@)", b[0], b[2]];
        btn.enabled = NO;
        [buttons addObject:btn];
    }
    self.sourceButtons = buttons;
    return buttons;
}
- (BOOL)loadView { [self sk_build]; return YES; }
- (void)loadNib { [self sk_build]; }
- (BOOL)isNibLoaded { return self.built; }
- (NSView *)view { [self sk_build]; return self.container; }
- (BOOL)shouldDisplayModuleWithItems:(id)items { return YES; }
- (void)setCurrentItems:(id)items {
    @try { [super setCurrentItems:items]; } @catch (id e) { TLog(@"super setCurrentItems threw %@", e); }
    [self sk_build];
    [self sk_requestRefresh];
}

#pragma mark Rendering

static BOOL SKIsFiller(NSString *text) {
    static NSSet *fillers; static NSCharacterSet *strip;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fillers = [NSSet setWithArray:@[@"um", @"umm", @"uhm", @"uh", @"uhh", @"er", @"erm", @"ah", @"hmm", @"hm", @"mm", @"mhm"]];
        strip = [[NSCharacterSet letterCharacterSet] invertedSet];
    });
    return [fillers containsObject:[[text lowercaseString] stringByTrimmingCharactersInSet:strip]];
}

// v78: redraw requests from FCP events (selection changes, inspector show/hide) are coalesced into
// one per run-loop turn, and the (expensive) rebuild only happens while the tab is on screen. If it
// isn't, the request is remembered and sk_tick draws when the tab appears.
- (BOOL)sk_isShowing {
    NSView *v = self.container;
    BOOL showing = v.window && v.window.isVisible && !v.isHiddenOrHasHiddenAncestor;
    static int last = -1;
    if (last != (int)showing) { last = showing; TLog(@"showing=%d", showing); }
    return showing;
}
// Everything that decides what a refresh would draw, except what user actions change (those call
// sk_refresh directly). Selecting any clips of the primary storyline draws the same whole-timeline
// text, so they share one key.
- (NSString *)sk_renderKeyWithSignature:(NSString *)sig {
    NSArray *items = gItems, *primary = SKPrimaryItems();
    BOOL seq = items.count && primary.count;
    for (id it in items) if (![primary containsObject:it]) { seq = NO; break; }
    NSMutableString *k = [NSMutableString string];
    if (seq) [k appendString:@"SEQ"]; else for (id it in items) [k appendFormat:@"%p,", it];
    [k appendFormat:@"|%@|%@|%.3f|%ld|%d|%g|%.0f|%d", sig, gSpeakerFilter ?: @"", gPauseThreshold, (long)SKTimecodeMode(), SKColorBars(), SKTextScale(), gPhraseCacheBorn, SKPreciseTiming()];
    return k;
}
- (void)sk_requestRefresh {
    self.needsRefresh = YES;
    if (self.refreshQueued) return;
    self.refreshQueued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.refreshQueued = NO;
        if (!(self.needsRefresh && [self sk_isShowing])) return;
        if (self.words.count && self.renderedKey && [[self sk_renderKeyWithSignature:SKTimelineSignature()] isEqualToString:self.renderedKey]) { self.needsRefresh = NO; return; }   // nothing that matters changed
        [self sk_refresh];
    });
}

// Rebuild the text. If the selection is in the primary storyline we show the whole
// timeline's transcript (every primary clip, trimmed-out words omitted) with words mapped
// to timeline time, fillers tinted, silences of at least gPauseThreshold shown as
// "[… 0.8s]" items, and a speaker label wherever the speaker changes. With a speaker filter
// on, only that speaker's words are drawn (pauses are hidden too). Otherwise (e.g. a
// browser clip) we show that clip's source transcript.
- (void)sk_refresh {
    if (!self.textView) return;
    self.needsRefresh = NO;
    CFAbsoluteTime tRefresh0 = CFAbsoluteTimeGetCurrent();
    SKLoadSpeakers();
    NSArray *items = gItems;
    NSDictionary *body = @{NSFontAttributeName: [NSFont systemFontOfSize:SKPt(13)], NSForegroundColorAttributeName: [NSColor labelColor]};
    NSDictionary *dim = @{NSFontAttributeName: [NSFont systemFontOfSize:SKPt(11)], NSForegroundColorAttributeName: [NSColor secondaryLabelColor]};
    NSFont *stampFont = [NSFont monospacedDigitSystemFontOfSize:SKPt(11) weight:NSFontWeightRegular];   // v110: 11 pt timecodes
    NSDictionary *stamp = @{NSFontAttributeName: stampFont, NSForegroundColorAttributeName: [NSColor tertiaryLabelColor]};
    NSDictionary *pauseAttrs = @{NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:SKPt(10) weight:NSFontWeightRegular], NSForegroundColorAttributeName: [NSColor secondaryLabelColor], NSCursorAttributeName: [NSCursor pointingHandCursor]};
    // Layout (v63): "\t<time>\t<words>" — the time right-aligned in its own column, the words (and
    // their wrapped lines) hanging at textX; the speaker's color bar sits just left of textX.
    NSInteger tcMode = SKTimecodeMode();
    BOOL bars = SKColorBars();
    NSString *sample = @[@"00:00", @"00:00:00", @"00:00:00:00", @""][tcMode];
    CGFloat tcW = tcMode == 3 ? 0 : ceil([sample sizeWithAttributes:@{NSFontAttributeName: stampFont}].width);
    CGFloat textX = tcW + (tcW > 0 ? SKPt(8) : 0) + (bars ? SKPt(10) : 0);
    self.barX = textX - SKPt(10);
    if ([self.textView.layoutManager isKindOfClass:[SKSelectionLayoutManager class]]) ((SKSelectionLayoutManager *)self.textView.layoutManager).textLeft = textX;
    NSMutableParagraphStyle *linePS = [NSMutableParagraphStyle new];
    linePS.headIndent = textX;
    linePS.firstLineHeadIndent = tcW > 0 ? 0 : textX;
    linePS.tabStops = tcW > 0 ? @[[[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentRight location:tcW options:@{}],
                                  [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:textX options:@{}]] : @[];
    linePS.paragraphSpacing = SKPt(6);
    NSMutableParagraphStyle *namePS = [linePS mutableCopy];
    namePS.firstLineHeadIndent = textX; namePS.paragraphSpacingBefore = SKPt(6); namePS.paragraphSpacing = SKPt(2);
    NSMutableParagraphStyle *pausePS = [linePS mutableCopy];
    pausePS.firstLineHeadIndent = textX;
    NSMutableParagraphStyle *plainPS = [NSMutableParagraphStyle new];
    plainPS.paragraphSpacing = SKPt(6);
    NSMutableArray<NSValue *> *nameParas = [NSMutableArray array], *pauseParas = [NSMutableArray array], *pauseRanges = [NSMutableArray array];
    NSMutableArray<NSArray *> *blocks = [NSMutableArray array];
    __block NSUInteger blockStart = NSNotFound, blockEnd = 0;
    __block NSString *blockSpeaker = nil;
    void (^closeBlock)(void) = ^{
        if (blockStart != NSNotFound && blockEnd > blockStart)
            [blocks addObject:@[[NSValue valueWithRange:NSMakeRange(blockStart, blockEnd - blockStart)], SKSpeakerTextColor(blockSpeaker)]];
        blockStart = NSNotFound; blockEnd = 0;
    };
    NSUInteger statusStart = NSNotFound;
    NSMutableAttributedString *out = [NSMutableAttributedString new];
    NSMutableArray<SKWord *> *words = [NSMutableArray array], *all = [NSMutableArray array];
    NSMutableArray<NSArray *> *labels = [NSMutableArray array];
    NSMutableArray *missingAssets = [NSMutableArray array], *missingClips = [NSMutableArray array];
    NSMutableOrderedSet<NSString *> *speakerNames = [NSMutableOrderedSet orderedSet], *mediaPaths = [NSMutableOrderedSet orderedSet];
    NSMutableDictionary<NSString *, NSString *> *proxies = [NSMutableDictionary dictionary];
    void (^add)(NSString *, NSDictionary *) = ^(NSString *s, NSDictionary *a) { [out appendAttributedString:[[NSAttributedString alloc] initWithString:s attributes:a]]; };
    // Append a pause item covering [from, to) on the timeline.
    void (^addPause)(double, double, BOOL) = ^(double from, double to, BOOL ownLine) {
        SKWord *p = [SKWord new];
        p.pause = YES; p.tlStart = from; p.tlEnd = to; p.srcStart = p.srcEnd = NAN;
        [all addObject:p];
        if (gSpeakerFilter) { p.range = NSMakeRange(NSNotFound, 0); return; }
        // A small capsule (drawn behind the text): "1.7s pause" on its own line, just "0.1s" inside a line.
        NSString *t = [NSString stringWithFormat:ownLine ? @"\u2002%.1fs pause\u2002" : @"\u2002%.1fs\u2002", to - from];
        NSUInteger paraStart = out.length;
        p.range = NSMakeRange(out.length, t.length);
        [pauseRanges addObject:[NSValue valueWithRange:p.range]];
        add(t, pauseAttrs); add(ownLine ? @"\n" : @" ", body);
        if (ownLine) [pauseParas addObject:[NSValue valueWithRange:NSMakeRange(paraStart, out.length - paraStart)]];
        [words addObject:p];
    };
    NSUInteger fillerCount = 0, pauseCount = 0;

    gRetryRange = NSMakeRange(NSNotFound, 0);
    NSInteger emptyKindNew = 0; NSString *emptyTitleNew = nil, *emptyBodyNew = nil;   // v110
    NSString *timelineName = nil;
    @try {
        NSArray *primary = SKPrimaryItems();
        // Connected clips over primary gaps join the timeline view (v76; always on since v77).
        NSArray<NSValue *> *gaps = primary.count ? SKPrimaryGaps(primary) : @[];
        NSArray<NSDictionary *> *connected = gaps.count ? SKConnectedOverGaps(primary, gaps) : @[];
        NSArray *connectedClips = [connected valueForKey:@"clip"];
        BOOL sequenceMode = items.count > 0 && primary.count > 0;
        for (id item in items) if (![connectedClips containsObject:item] && !SKIsTimelineItem(item, primary)) sequenceMode = NO;
        NSArray *clips = sequenceMode ? primary : items;
        if (sequenceMode) {
            id seq = ((id(*)(id,SEL))objc_msgSend)(SKTimelineModule(), @selector(sequence));
            for (NSString *key in @[@"displayName", @"name"]) {
                @try { id n = [seq valueForKey:key]; if ([n isKindOfClass:[NSString class]] && [n length]) { timelineName = n; break; } } @catch (id e) {}
            }
        }
        // What to walk, in timeline order: primary items, then each connected clip at its start.
        NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
        for (id c in clips) {
            double a = 0, t = 0, d = 0;
            BOOL ok = sequenceMode && SKClipPlacement(c, &a, &t, &d);
            [entries addObject:ok ? @{@"clip": c, @"tl": @(a), @"trim": @(t), @"dur": @(d), @"rate": @(SKClipRate(c))} : @{@"clip": c}];
        }
        if (sequenceMode && connected.count) {
            for (NSDictionary *c in connected) { NSMutableDictionary *m = [c mutableCopy]; m[@"conn"] = @YES; [entries addObject:m]; }
            [entries sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
                double a = [x[@"tl"] doubleValue], b = [y[@"tl"] doubleValue];
                if (fabs(a - b) > 1e-4) return a < b ? NSOrderedAscending : NSOrderedDescending;
                return [x[@"conn"] boolValue] == [y[@"conn"] boolValue] ? NSOrderedSame : ([x[@"conn"] boolValue] ? NSOrderedDescending : NSOrderedAscending);
            }];
        }
        // v129: replace each compound / multicam clip by the stretches of media playing inside it. The
        // outer entry stays (as a shell) for the timeline's length.
        NSMutableArray<NSDictionary *> *flat = [NSMutableArray array];
        BOOL anyNested = NO;
        for (NSDictionary *e in entries) {
            NSArray<NSDictionary *> *segs = SKNestedSegments(e[@"clip"]);
            if (!segs) { [flat addObject:e]; continue; }
            anyNested = YES;
            double rate = [e[@"rate"] doubleValue]; if (rate <= 0) rate = 1;
            double c0 = SKClippedStart(e[@"clip"], SKClipRate(e[@"clip"]));
            NSMutableDictionary *shell = [e mutableCopy]; shell[@"shell"] = @YES; [flat addObject:shell];
            for (NSDictionary *s in segs) {
                NSMutableDictionary *m = [e mutableCopy];
                m[@"seg"] = s; m[@"trim"] = s[@"trim"]; m[@"rate"] = @([s[@"rate"] doubleValue] * rate);
                m[@"dur"] = @([s[@"dur"] doubleValue] / rate);
                if (e[@"tl"]) m[@"tl"] = @([e[@"tl"] doubleValue] + ([s[@"t0"] doubleValue] - c0) / rate);
                [flat addObject:m];
            }
        }
        if (anyNested) {
            entries = flat;
            if (sequenceMode) [entries sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
                double a = [x[@"tl"] doubleValue], b = [y[@"tl"] doubleValue];
                return fabs(a - b) <= 1e-4 ? NSOrderedSame : a < b ? NSOrderedAscending : NSOrderedDescending;
            }];
        }
        BOOL connectedSince = NO;   // connected words drawn since the last primary word (no pause item then)

        double prevEnd = 0, timelineEnd = 0;   // end of the last spoken word, and of the last primary item
        NSString *lastSpeaker = nil;           // speaker of the last word drawn
        BOOL skipped = NO;                     // filtered-out words since the last word drawn
        for (NSDictionary *entry in entries) {
            id clip = entry[@"clip"];
            BOOL isConn = [entry[@"conn"] boolValue];
            BOOL placed = sequenceMode && entry[@"tl"] != nil;
            double tlStart = [entry[@"tl"] doubleValue], trimStart0 = [entry[@"trim"] doubleValue], clipDur = [entry[@"dur"] doubleValue];
            double rate = [entry[@"rate"] doubleValue]; if (rate <= 0) rate = 1;   // v103: source seconds per timeline second
            double srcDur = clipDur * rate;
            CMTimeRange clipRange = kCMTimeRangeZero;
            CMTime clipFrame = CMTimeMake(1, 600);
            if (!sequenceMode) {
                SKInvokeRange(clip, @"clippedRange", nil, &clipRange);
                if ([clip respondsToSelector:NSSelectorFromString(@"frameDuration")]) {
                    CMTime f = ((CMTime(*)(id,SEL))objc_msgSend)(clip, NSSelectorFromString(@"frameDuration"));
                    if (f.timescale > 0 && f.value > 0) clipFrame = f;
                }
            }
            if (placed && !isConn) timelineEnd = MAX(timelineEnd, tlStart + clipDur);
            if (entry[@"shell"]) continue;
            NSDictionary *seg = entry[@"seg"];   // v129: a stretch inside a compound / multicam clip
            NSArray *assets = seg ? @[seg[@"asset"]] : SKOwnAssets(clip);
            if (assets.count == 0) continue;   // gaps, generators: their time shows up as a pause
            // v102: multi-asset (synced) clips: show one asset's text (audio-only ones first) and don't
            // prompt for transcripts of the others when one has words.
            BOOL multi = assets.count > 1;
            NSArray *useAssets = assets;
            if (multi) {
                NSMutableArray *withWords = [NSMutableArray array], *audioOnly = [NSMutableArray array];
                for (id a in assets) if (SKPhrasesForAsset(a)) { [withWords addObject:a]; if (!SKAssetHasVideo(a)) [audioOnly addObject:a]; }
                if (withWords.count) useAssets = audioOnly.count ? audioOnly : withWords;
            }
            for (id asset in useAssets) {
                NSArray<NSArray<SKRawWord *> *> *rawPhrases = SKPhrasesForAsset(asset);
                if (!rawPhrases) { if (!seg || ![missingAssets containsObject:asset]) [missingAssets addObject:asset]; if (![missingClips containsObject:clip]) [missingClips addObject:clip]; continue; }
                double trimStart = trimStart0;
                CMTime originTime = clipRange.start;
                if (multi) {
                    double org;
                    if (SKAssetOriginInClip(clip, asset, &org)) {
                        CMTimeRange cr = kCMTimeRangeZero; SKInvokeRange(clip, @"clippedRange", nil, &cr);
                        double cs0 = CMTimeGetSeconds(cr.start);
                        if (rate != 1) SKUntimedClippedStart(clip, &cs0);   // retimed: media time, not timeline-speed time
                        trimStart = cs0 - org;
                        originTime = CMTimeMakeWithSeconds(org, clipRange.start.timescale > 0 ? clipRange.start.timescale : 24000);
                    }
                }
                NSString *path = SKMediaPath(asset);
                if (path) {
                    [mediaPaths addObject:path];
                    if (!proxies[path]) { NSString *proxy = SKProxyPath(asset); if (proxy) proxies[path] = proxy; }
                }
                NSDictionary *entry = SKSpeakerEntry(path, NO);
                NSDictionary *corrections = [entry[@"corrections"] isKindOfClass:[NSDictionary class]] ? entry[@"corrections"] : nil;
                // v106: a word cut down to less than one project frame at a clip edge isn't shown: a
                // delete must stop on a frame line, so it could never be removed (a 0.03 s "uh" sliver
                // before "severe" stayed listed after Delete fillers). In media seconds.
                BOOL cut = placed || seg;   // words outside [trimStart, trimStart + srcDur) are trimmed away
                double minKeep = placed ? CMTimeGetSeconds(SKFrameDuration()) * rate : 0;
                for (NSArray<SKRawWord *> *pw in rawPhrases) {
                    BOOL opened = NO;
                    for (SKRawWord *rw in pw) {
                        NSString *t = rw.text;
                        double s = rw.s, e = MAX(rw.e, rw.s);
                        // v81: show a word if at least 2 frames' worth (0.06 s) of it, or half of it, is
                        // left inside the clip; with accurate times a word you can still partly hear stays.
                        // v88: when Detect stored the word's main sound (row[4..5]), judge by that: at least
                        // 0.1 s of it (or 60% of a shorter one) must be in the clip; a faint tail doesn't count.
                        NSArray *crow = (cut && rw.pk >= 0 && rw.pk < (NSInteger)[entry[@"words"] count]) ? entry[@"words"][rw.pk] : nil;
                        if (crow.count >= 6 && [crow[5] doubleValue] > [crow[4] doubleValue]) {
                            double cs = [crow[4] doubleValue], ce = [crow[5] doubleValue];
                            double ck = MIN(ce, trimStart + srcDur) - MAX(cs, trimStart);
                            if (ck < MIN(0.10, 0.6 * (ce - cs)) - 1e-4) continue;   // trimmed away
                            if ((cs < trimStart || ce > trimStart + srcDur) && ck < minKeep - 1e-4) continue;   // sub-frame sliver at a cut
                        } else if (cut) { double kept = MIN(e, trimStart + srcDur) - MAX(s, trimStart);
                            if (kept < MIN(0.06, (e - s) / 2) - 1e-4 || (e - s < 1e-4 && (s < trimStart - 0.001 || s >= trimStart + srcDur - 0.001))) continue;   // trimmed away
                            if ((s < trimStart || e > trimStart + srcDur) && kept < minKeep - 1e-4) continue; }   // sub-frame sliver at a cut
                        SKWord *word = [SKWord new];
                        word.srcStart = s; word.srcEnd = e; word.origStart = rw.os; word.origEnd = rw.oe; word.mediaPath = path;
                        if (!sequenceMode) { word.sourceClip = clip; word.clipOrigin = originTime; word.clipFrame = clipFrame; }
                        if (seg) {
                            word.nested = YES;
                            word.srcStart = MAX(s, trimStart); word.srcEnd = MIN(e, trimStart + srcDur);   // a word cut by an edit inside the clip
                            if (!sequenceMode) {   // where the word plays in the outer clip, as an offset from its file time
                                double at = [seg[@"t0"] doubleValue] + (s - trimStart) / rate;
                                word.clipOrigin = CMTimeMakeWithSeconds(at - s, 720000);
                                word.clipShift = at - s - CMTimeGetSeconds(clipRange.start);
                            }
                        }
                        word.original = t;
                        NSString *fixed = corrections[[NSString stringWithFormat:@"%.3f", rw.os]];
                        word.text = fixed ?: t;
                        word.tlStart = placed ? tlStart + MAX(s - trimStart, 0) / rate : NAN;
                        word.tlEnd = placed ? MIN(tlStart + (e - trimStart) / rate, tlStart + clipDur) : NAN;
                        word.filler = SKIsFiller(word.text);
                        NSString *sid = entry ? SKSpeakerIDAt(entry, (rw.os + rw.oe) / 2) : nil;
                        word.speaker = sid ? SKSpeakerName(entry, sid) : nil;
                        if (word.speaker) [speakerNames addObject:word.speaker];

                        if (isConn) {
                            // Only where the primary storyline is a gap (by the word's middle).
                            if (!SKTimeInGaps(gaps, (word.tlStart + word.tlEnd) / 2)) continue;
                            word.connectedClip = clip;
                            connectedSince = YES;
                        } else if (placed) {
                            // No pause item across a gap that connected speech fills: deleting it would delete the gap and the clips on it.
                            if (!connectedSince && word.tlStart - prevEnd >= gPauseThreshold - 1e-6) { addPause(prevEnd, word.tlStart, !opened); if (!gSpeakerFilter) pauseCount++; }
                            connectedSince = NO;
                            prevEnd = word.tlEnd;
                        }
                        [all addObject:word];
                        if (gSpeakerFilter && ![word.speaker isEqualToString:gSpeakerFilter]) { word.range = NSMakeRange(NSNotFound, 0); skipped = YES; continue; }
                        if (word.text.length == 0) { word.range = NSMakeRange(NSNotFound, 0); continue; }   // merged into a neighbour by a replace

                        // New paragraph when the speaker changes or filtered-out speech was skipped.
                        BOOL speakerChanged = word.speaker && ![word.speaker isEqualToString:lastSpeaker];
                        if (opened && (speakerChanged || skipped)) { add(@"\n", body); opened = NO; }
                        if (speakerChanged) {
                            closeBlock();
                            NSUInteger nameStart = out.length;
                            [labels addObject:@[[NSValue valueWithRange:NSMakeRange(out.length, word.speaker.length)], word.speaker]];
                            add([word.speaker stringByAppendingString:@"\n"], @{NSFontAttributeName: [NSFont systemFontOfSize:SKPt(12) weight:NSFontWeightSemibold],
                                NSForegroundColorAttributeName: SKSpeakerTextColor(word.speaker),
                                NSToolTipAttributeName: @"Double-click to rename this speaker everywhere; right-click to change its color"});
                            [nameParas addObject:[NSValue valueWithRange:NSMakeRange(nameStart, out.length - nameStart)]];
                            blockStart = nameStart; blockSpeaker = word.speaker;
                            lastSpeaker = word.speaker;
                        }
                        skipped = NO;
                        word.paragraphStart = !opened;
                        if (!opened) {
                            if (tcW > 0) {
                                // Timeline: timeline time. Browser clip: time into the media, or the clip's own timecode.
                                NSString *tc = placed ? (tcMode == 2 ? SKTimecodeDF(word.tlStart) : SKStampText(word.tlStart, SKFrameDuration(), tcMode))
                                                      : SKStampText((tcMode == 2 ? CMTimeGetSeconds(word.clipOrigin) : word.clipShift) + (seg ? word.srcStart : s), clipFrame, tcMode);
                                add([NSString stringWithFormat:@"\t%@\t", tc], stamp);
                            }
                            opened = YES;
                        }
                        NSMutableDictionary *attrs = [body mutableCopy];
                        if (placed || word.sourceClip) attrs[NSCursorAttributeName] = [NSCursor pointingHandCursor];
                        if (word.filler) { attrs[NSForegroundColorAttributeName] = [NSColor systemOrangeColor]; if (placed && !isConn) fillerCount++; }
                        if (fixed) attrs[NSUnderlineStyleAttributeName] = @(NSUnderlineStyleSingle | NSUnderlinePatternDot);   // corrected text
                        word.range = NSMakeRange(out.length, word.text.length);
                        add(word.text, attrs); add(@" ", body);
                        [words addObject:word];
                        if (blockStart != NSNotFound) blockEnd = NSMaxRange(word.range);
                    }
                    if (opened) add(@"\n", body);
                }
            }
        }
        if (sequenceMode && all.count && !connectedSince && timelineEnd - prevEnd >= gPauseThreshold - 1e-6) { addPause(prevEnd, timelineEnd, YES); if (!gSpeakerFilter) pauseCount++; }
        if (connected.count) TLog(@"connected: %lu clip(s) over %lu gap(s)", (unsigned long)connected.count, (unsigned long)gaps.count);
        closeBlock();
        if (missingAssets.count || words.count == 0) statusStart = out.length;
        if (missingAssets.count) {
            if (!gTranscribeState) gTranscribeState = [NSMapTable strongToStrongObjectsMapTable];
            // Nothing starts on its own: transcribing writes into the library, so it waits for the
            // Transcribe link below.
            NSMutableArray *idleAssets = [NSMutableArray array], *idleClips = [NSMutableArray array];
            for (id a in missingAssets) if (![[gTranscribeState objectForKey:a] isEqualToString:@"running"]) [idleAssets addObject:a];
            for (id c in missingClips) for (id a in SKAssetsForItem(c)) if ([idleAssets containsObject:a]) { [idleClips addObject:c]; break; }
            gUntranscribedClips = idleClips; gUntranscribedAssets = idleAssets;
            NSUInteger running = 0, failed = 0, notStarted = 0;
            NSMutableOrderedSet *reasons = [NSMutableOrderedSet orderedSet];
            for (id a in missingAssets) {
                NSString *st = [gTranscribeState objectForKey:a];
                if ([st isEqualToString:@"running"]) running++;
                else if (st) { failed++; [reasons addObject:st]; }
                else notStarted++;
            }
            NSString *(^clipsWord)(NSUInteger) = ^(NSUInteger n) { return n == 1 ? @"1 clip" : [NSString stringWithFormat:@"%lu clips", (unsigned long)n]; };
            if (words.count == 0) {   // v110: nothing to show, so the whole area becomes the empty view
                if (running) {
                    emptyKindNew = 2; emptyTitleNew = @"Transcribing…";
                    emptyBodyNew = [NSString stringWithFormat:@"Final Cut Pro's built-in transcription is reading the audio of %@. The transcript appears here when it's done. Progress: Window › Background Tasks.", clipsWord(running)];
                } else if (failed) {
                    emptyKindNew = 3; emptyTitleNew = @"Couldn\u2019t Transcribe"; gTranscribeLabel = @"Try Again";
                    emptyBodyNew = [NSString stringWithFormat:@"Final Cut Pro's built-in transcription couldn't transcribe %@: %@.", clipsWord(failed), [reasons.array componentsJoinedByString:@"; "]];
                } else {
                    emptyKindNew = 1; emptyTitleNew = @"No Transcript"; gTranscribeLabel = @"Transcribe";
                    emptyBodyNew = notStarted == 1 ? @"Transcribe this clip with Final Cut Pro's built-in transcription, the same as Modify › Analyze and Fix › Transcribe. The transcript is saved in your library."
                        : [NSString stringWithFormat:@"%lu clips have no transcript yet. Transcribe them with Final Cut Pro's built-in transcription, the same as Modify › Analyze and Fix › Transcribe. The transcripts are saved in your library.", (unsigned long)notStarted];
                }
            } else {
            if (running) add([NSString stringWithFormat:@"Transcribing %@ with Final Cut Pro… The transcript appears here when it's done (progress: Window › Background Tasks).\n", clipsWord(running)], dim);
            if (notStarted) add([NSString stringWithFormat:@"%@ no transcript yet. ", notStarted == 1 ? @"This clip has" : [NSString stringWithFormat:@"%lu clips have", (unsigned long)notStarted]], dim);
            if (failed) add([NSString stringWithFormat:@"Couldn't transcribe %@: %@. ", clipsWord(failed), [reasons.array componentsJoinedByString:@"; "]], dim);
            if (notStarted || failed) {
                // A real button (self.transcribeButton) is laid over this blank line after the text is set.
                add(@"\n", dim);
                NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
                ps.minimumLineHeight = ps.maximumLineHeight = SKPt(30);
                NSMutableDictionary *slot = [dim mutableCopy]; slot[NSParagraphStyleAttributeName] = ps;
                gTranscribeLabel = notStarted ? @"Transcribe" : @"Try again";
                gRetryRange = NSMakeRange(out.length, 1);
                add(@"\u200B\n", slot);
            }
            }
        } else if (words.count == 0) add(gSpeakerFilter ? @"Nothing from this speaker on the timeline.\n" : @"No speech in this selection.\n", dim);
        TLog(@"render: sequenceMode=%d clips=%lu shown=%lu of %lu fillers=%lu pauses=%lu (>=%.1fs) speakers=[%@] filter=%@", sequenceMode, (unsigned long)clips.count,
             (unsigned long)words.count, (unsigned long)all.count, (unsigned long)fillerCount, (unsigned long)pauseCount, gPauseThreshold,
             [speakerNames.array componentsJoinedByString:@", "], gSpeakerFilter);
    } @catch (id e) { add([NSString stringWithFormat:@"\n[error: %@]", e], dim); TLog(@"refresh threw %@", e); }
    // Paragraph styles: word lines by default, then names, pause lines and the status message.
    if (out.length) {
        [out addAttribute:NSParagraphStyleAttributeName value:linePS range:NSMakeRange(0, out.length)];
        for (NSValue *v in nameParas) [out addAttribute:NSParagraphStyleAttributeName value:namePS range:v.rangeValue];
        for (NSValue *v in pauseParas) [out addAttribute:NSParagraphStyleAttributeName value:pausePS range:v.rangeValue];
        if (statusStart != NSNotFound && statusStart < out.length) {
            NSUInteger end = gRetryRange.location != NSNotFound ? gRetryRange.location : out.length;
            if (end > statusStart) [out addAttribute:NSParagraphStyleAttributeName value:plainPS range:NSMakeRange(statusStart, end - statusStart)];
        }
    }
    self.blocks = blocks;
    self.pauseRanges = pauseRanges;

    self.words = words;
    self.allItems = all;
    self.labelRanges = labels;
    self.mediaPaths = mediaPaths.array;
    self.timelineName = timelineName;
    TLog(@"timeline name for export: %@", timelineName ?: @"(none)");
    self.proxyPaths = proxies;
    self.renderedSignature = SKTimelineSignature();
    self.renderedKey = [self sk_renderKeyWithSignature:self.renderedSignature];
    NSRange oldHighlight = self.highlighted;
    self.highlighted = NSMakeRange(NSNotFound, 0);
    // A redraw that produces the same text (selection changes in the browser, timeline
    // polling) keeps the user's selection and any range already marked from it.
    BOOL sameText = [out.string isEqualToString:self.textView.string];
    NSRange keep = self.textView.selectedRange;
    // v78: when the rebuilt text is identical (inspector toggles, tab switches, re-selecting the same
    // clip) keep the existing storage: replacing it throws away the glyphs and layout, which cost
    // more than the rebuild itself. The playhead tint is not part of `out`, so lift it for the
    // comparison; sk_tick puts it back.
    CFAbsoluteTime tBuilt = CFAbsoluteTimeGetCurrent();
    BOOL identical = NO;
    if (sameText) {
        NSTextStorage *ts = self.textView.textStorage;
        if (oldHighlight.location != NSNotFound && NSMaxRange(oldHighlight) <= ts.length) [ts removeAttribute:NSBackgroundColorAttributeName range:oldHighlight];
        identical = [ts isEqualToAttributedString:out];
    }
    if (!identical) [self.textView.textStorage setAttributedString:out];
    if (!self.colorPanel) { self.colorWheelButton.hidden = YES; self.hoverSpeaker = nil; }
    if (gRetryRange.location != NSNotFound && NSMaxRange(gRetryRange) <= out.length) {   // partial case: some clips have words, some don't
        NSLayoutManager *lm = self.textView.layoutManager;
        [lm ensureLayoutForTextContainer:self.textView.textContainer];
        NSRange g = [lm glyphRangeForCharacterRange:gRetryRange actualCharacterRange:NULL];
        NSRect line = [lm lineFragmentRectForGlyphAtIndex:g.location effectiveRange:NULL];
        NSButton *b = self.transcribeButton;
        if (b.superview != self.textView) { [self.textView addSubview:b]; b.controlSize = NSControlSizeSmall; b.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]]; b.bezelColor = nil; }
        b.title = gTranscribeLabel ?: @"Transcribe";
        [b sizeToFit];
        NSPoint o = self.textView.textContainerOrigin;
        [b setFrameOrigin:NSMakePoint(o.x - 4, o.y + NSMinY(line) + round((NSHeight(line) - NSHeight(b.frame)) / 2))];
        b.hidden = NO;
        [self sk_setEmptyKind:0 title:nil body:nil];
    } else if (emptyKindNew) {
        NSButton *b = self.transcribeButton;
        if (b.superview != self.emptyView) { [self.emptyView addSubview:b]; b.controlSize = NSControlSizeRegular; b.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium]; b.bezelColor = [NSColor controlAccentColor]; }
        [self sk_setEmptyKind:emptyKindNew title:emptyTitleNew body:emptyBodyNew];
    } else { self.transcribeButton.hidden = YES; [self sk_setEmptyKind:0 title:nil body:nil]; }
    self.textView.selectedRange = sameText && NSMaxRange(keep) <= out.length ? keep : NSMakeRange(0, 0);
    if (!sameText) self.sourceMarked = NO;
    self.fillerButton.title = [NSString stringWithFormat:@"Delete %lu", (unsigned long)fillerCount];
    self.pauseButton.title = [NSString stringWithFormat:@"Delete %lu", (unsigned long)pauseCount];
    self.fillerButton.toolTip = [NSString stringWithFormat:@"Delete %lu filler word%@ (um, uh…) from the timeline", (unsigned long)fillerCount, fillerCount == 1 ? @"" : @"s"];
    self.pauseButton.toolTip = [NSString stringWithFormat:@"Shorten %lu pause%@ to 0.1 s each side", (unsigned long)pauseCount, pauseCount == 1 ? @"" : @"s"];
    [self.textView setNeedsDisplay:YES];
    self.fillerButton.enabled = fillerCount > 0;
    self.pauseButton.enabled = pauseCount > 0;
    [self sk_rebuildSpeakerMenus:speakerNames.array];
    [self sk_updateFind:NO];
    [self sk_updateSourceButtons];
    TLog(@"refresh took %.0f ms (build %.0f, same text=%d identical=%d)", (CFAbsoluteTimeGetCurrent() - tRefresh0) * 1000, (tBuilt - tRefresh0) * 1000, sameText, identical);
    [self sk_tick];
}

- (SKWord *)sk_wordAtIndex:(NSUInteger)idx {
    for (SKWord *w in self.words) if (!w.pause && NSLocationInRange(idx, w.range)) return w;
    return nil;
}

#pragma mark Speakers: menus, detection, assignment

- (void)sk_rebuildSpeakerMenus:(NSArray<NSString *> *)names {
    NSMutableArray *all = [names mutableCopy];
    if (gSpeakerFilter && ![all containsObject:gSpeakerFilter]) [all addObject:gSpeakerFilter];
    [self.speakerPopup removeAllItems];
    [self.speakerPopup addItemWithTitle:@"All Speakers"];
    for (NSString *n in all) { [self.speakerPopup addItemWithTitle:n]; self.speakerPopup.lastItem.representedObject = n; }
    if (gSpeakerFilter) [self.speakerPopup selectItemWithTitle:gSpeakerFilter]; else [self.speakerPopup selectItemAtIndex:0];
    self.speakerPopup.enabled = all.count > 0;

    NSMenu *menu = [[NSMenu alloc] init];
    [menu addItemWithTitle:@"Set speaker" action:NULL keyEquivalent:@""];   // pull-down title
    for (NSString *n in all) {
        NSMenuItem *it = [menu addItemWithTitle:n action:@selector(sk_assignMenu:) keyEquivalent:@""];
        it.target = self; it.representedObject = n;
    }
    if (all.count) [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"New speaker…" action:@selector(sk_assignNew:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Rename speaker…" action:@selector(sk_renameSpeaker:) keyEquivalent:@""].target = self;
    self.assignPopup.menu = menu;
    self.detectButton.title = gDetecting ? @"Detecting…" : (names.count ? @"Re-detect" : @"Detect");
    self.detectButton.enabled = !gDetecting && self.mediaPaths.count > 0;
}

- (void)sk_setFilter:(NSString *)name { gSpeakerFilter = name.length ? [name copy] : nil; [self sk_refresh]; }
- (void)sk_filterChanged:(NSPopUpButton *)sender { [self sk_setFilter:sender.selectedItem.representedObject]; }

// Run SpliceKit's parakeet-transcriber --speakers on each media file in the transcript and
// keep the per-word speaker labels it returns. Manual assignments are left alone.
// The tool reads audio with AVFoundation, which can't open MXF and other pro camera formats,
// so the audio is first extracted (all channels mixed to mono, 16 kHz WAV) with the ffmpeg
// that ships with SpliceKit. Progress from the tool is shown on the button.
static NSString *SKSpliceKitTool(NSString *name) {
    for (NSString *dir in @[@"Applications/SpliceKit/tools", @"Library/Application Support/SpliceKit/tools"]) {
        NSString *full = [[NSHomeDirectory() stringByAppendingPathComponent:dir] stringByAppendingPathComponent:name];
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:full]) return full;
    }
    // v104: a SpliceKit reinstall can leave tools/ffmpeg a symlink to itself; use Homebrew's then.
    if ([name isEqualToString:@"ffmpeg"])
        for (NSString *full in @[@"/opt/homebrew/bin/ffmpeg", @"/usr/local/bin/ffmpeg"])
            if ([[NSFileManager defaultManager] isExecutableFileAtPath:full]) { TLog(@"using %@ (SpliceKit's ffmpeg is missing)", full); return full; }
    return nil;
}

// Run a tool to completion; returns stdout. Each stderr line goes to `lineHandler` as it arrives.
static NSData *SKRun(NSString *tool, NSArray *args, int *status, void (^lineHandler)(NSString *)) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = args;
    NSPipe *outPipe = [NSPipe pipe], *errPipe = [NSPipe pipe];
    task.standardOutput = outPipe; task.standardError = errPipe;
    NSMutableString *pending = [NSMutableString string];
    errPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *h) {
        NSString *chunk = [[NSString alloc] initWithData:h.availableData encoding:NSUTF8StringEncoding] ?: @"";
        @synchronized (pending) {
            [pending appendString:chunk];
            NSRange nl;
            while ((nl = [pending rangeOfString:@"\n"]).location != NSNotFound) {
                NSString *line = [pending substringToIndex:nl.location];
                [pending deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
                if (lineHandler) lineHandler(line);
            }
        }
    };
    if (![task launchAndReturnError:NULL]) { *status = -1; return nil; }
    NSData *data = [outPipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    errPipe.fileHandleForReading.readabilityHandler = nil;
    *status = task.terminationStatus;
    return data;
}

// v87: Parakeet's word times are only approximate (often 0.2-0.5 s off inside a sentence), so words
// at a cut were shown or hidden wrongly. `ctcalign` (built from ctcalign/main.swift, installed next
// to this dylib) places Parakeet's own words on the audio with FluidAudio's small Parakeet CTC model
// (forced alignment, 80 ms steps) and widens each span for the loudness fit that follows.
// Rows come back with new start/end; a word it couldn't place keeps Parakeet's times.
static NSArray *SKAlignWordsWithCTC(NSArray *rows, NSString *wavPath) {
    Dl_info info;
    if (!dladdr((const void *)SKAlignWordsWithCTC, &info) || !info.dli_fname) return rows;
    NSString *tool = [[@(info.dli_fname) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"ctcalign"];
    NSString *model = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/FluidAudio/Models/parakeet-ctc-110m-coreml/AudioEncoder.mlmodelc"];
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:tool] || ![[NSFileManager defaultManager] fileExistsAtPath:model]) {
        TLog(@"detect: no word alignment (tool %d, model %d)", [[NSFileManager defaultManager] isExecutableFileAtPath:tool], [[NSFileManager defaultManager] fileExistsAtPath:model]);
        return rows;
    }
    NSMutableArray *in = [NSMutableArray arrayWithCapacity:rows.count];
    for (NSArray *r in rows) [in addObject:@[r[0], r[1], r.count > 3 && [r[3] isKindOfClass:[NSString class]] ? r[3] : @""]];
    NSString *json = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"sk-align-%@.json", [[NSUUID UUID] UUIDString]]];
    [[NSJSONSerialization dataWithJSONObject:in options:0 error:NULL] writeToFile:json atomically:YES];
    NSDate *t0 = [NSDate date];
    int status = 0; __block NSString *summary = nil;
    NSData *data = SKRun(tool, @[wavPath, json], &status, ^(NSString *line) { summary = line; });
    [[NSFileManager defaultManager] removeItemAtPath:json error:NULL];
    NSArray *out = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if (status != 0 || ![out isKindOfClass:[NSArray class]] || out.count != rows.count) {
        TLog(@"detect: word alignment failed (exit %d, %lu rows) %@", status, (unsigned long)[out count], summary ?: @"");
        return rows;
    }
    NSMutableArray *res = [NSMutableArray arrayWithCapacity:rows.count];
    NSUInteger moved = 0;
    for (NSUInteger i = 0; i < rows.count; i++) {
        NSMutableArray *m = [rows[i] mutableCopy];
        NSArray *a = out[i];
        if ([a isKindOfClass:[NSArray class]] && a.count >= 3 && [a[2] doubleValue] > -99) {
            if (fabs([a[0] doubleValue] - [m[0] doubleValue]) > 0.15) moved++;
            m[0] = a[0]; m[1] = a[1];
        }
        [res addObject:m];
    }
    TLog(@"detect: aligned words in %.1fs, %lu moved > 0.15 s (%@)", -[t0 timeIntervalSinceNow], (unsigned long)moved, summary ?: @"");
    return res;
}

- (void)sk_setDetectStatus:(NSString *)title tip:(NSString *)tip {
    dispatch_async(dispatch_get_main_queue(), ^{
        SKInspectorModuleTranscript *m = gModule;
        m.detectButton.title = title;
        if (tip) m.detectButton.toolTip = tip;
    });
}

// Parakeet's word starts are accurate, but a word's end usually runs on to the next word's start,
// through any silence after it, so a word ending before a cut still looked "kept" (v81). Using the
// same 16 kHz mono WAV, each word's end is pulled back to its last loud 10 ms frame, and its start
// moved up to its first one (Parakeet also starts a word that follows silence 0.2-0.4 s early). Loud = above the room tone by 20% of the file's speech range.
static NSArray *SKTightenWordsWithAudio(NSArray *rows, NSString *wavPath) {
    NSData *d = [NSData dataWithContentsOfFile:wavPath options:NSDataReadingMappedIfSafe error:NULL];
    if (d.length < 64 || rows.count == 0) return rows;
    const uint8_t *b = d.bytes; NSUInteger off = 12, dataOff = 0, dataLen = 0;
    while (off + 8 <= d.length) {   // walk the RIFF chunks to "data"
        uint32_t len; memcpy(&len, b + off + 4, 4);
        if (!memcmp(b + off, "data", 4)) { dataOff = off + 8; dataLen = MIN((NSUInteger)len, d.length - dataOff); break; }
        off += 8 + len + (len & 1);
    }
    if (!dataOff) return rows;
    const int16_t *pcm = (const int16_t *)(b + dataOff);
    NSUInteger samples = dataLen / 2, hop = 160, frames = samples / hop;   // 10 ms at 16 kHz
    if (frames < 10) return rows;
    float *db = malloc(frames * sizeof(float)), *sorted = malloc(frames * sizeof(float));
    for (NSUInteger f = 0; f < frames; f++) {
        double s = 0; for (NSUInteger i = 0; i < hop; i++) { double x = pcm[f * hop + i]; s += x * x; }
        db[f] = sorted[f] = 10 * log10(s / hop + 1e-9);
    }
    qsort_b(sorted, frames, sizeof(float), ^int(const void *x, const void *y) { float a = *(const float *)x, c = *(const float *)y; return a < c ? -1 : a > c; });
    float floorDb = sorted[frames / 10], loud = sorted[frames * 9 / 10], thr = floorDb + 0.2f * (loud - floorDb);
    free(sorted);
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:rows.count];
    NSUInteger moved = 0;
    for (NSArray *r in rows) {
        double s = [r[0] doubleValue], e = [r[1] doubleValue];
        NSInteger f0 = (NSInteger)floor(s * 100), f1 = MIN((NSInteger)ceil(e * 100), (NSInteger)frames) - 1, a = -1, z = -1;
        for (NSInteger f = MAX(f0, 0); f <= f1; f++) if (db[f] > thr) { if (a < 0) a = f; z = f; }
        NSMutableArray *m = [r mutableCopy];
        if (z >= 0) {
            double ns = MAX(s, a / 100.0 - 0.02), ne = MIN(e, (z + 1) / 100.0 + 0.03);   // a word after silence starts ~0.3 s early in Parakeet
            if (ne - ns >= 0.05) { if (fabs(ns - s) > 0.005 || fabs(ne - e) > 0.005) moved++; m[0] = @(ns); m[1] = @(ne); }
        }
        [out addObject:m];
    }
    // v85-v86: Parakeet sometimes puts a filler in the silence just before its sound ("work,
    // uh nature": uh at 605.20-605.28, heard 605.31-605.53; "with uh the": uh at
    // 1502.08-1502.24, heard 1502.22-1502.41, which Parakeet gave to "the"), so cutting or deleting
    // the "uh" missed it. A filler whose span is all room tone (nothing above `thr`) moves onto the next
    // sound starting within 0.4 s (before the next word ends), up to the first dip of 6 dB below that
    // sound's peak (where the next word starts), at most 0.6 s; the next word then starts after it.
    // Fillers from the same speaker as the next word only: quiet off-mic questions must not move.
    NSUInteger shifted = 0;
    for (NSUInteger i = 0; i + 1 < out.count; i++) {
        NSMutableArray *w = out[i], *nx = out[i + 1];
        if (w.count < 4 || ![w[3] isKindOfClass:[NSString class]] || !SKIsFiller(w[3]) || ![w[2] isEqual:nx[2]]) continue;
        double s = [w[0] doubleValue], e = [w[1] doubleValue], ns = [nx[0] doubleValue], ne = [nx[1] doubleValue];
        NSInteger f0 = MAX((NSInteger)floor(s * 100), 0), f1 = MIN((NSInteger)ceil(e * 100), (NSInteger)frames) - 1;
        if (f1 < f0) continue;
        BOOL heard = NO;
        for (NSInteger f = f0; f <= f1; f++) if (db[f] > thr) { heard = YES; break; }
        if (heard) continue;
        NSInteger a = -1, lim = MIN(MIN(f1 + 40, (NSInteger)ceil(ne * 100) - 5), (NSInteger)frames - 2);
        for (NSInteger f = f1 + 1; f <= lim; f++) if (db[f] > thr) { a = f; break; }
        if (a < 0) continue;
        NSInteger z = -1, stop = MIN(a + 60, (NSInteger)frames - 1);
        float peak = db[a];
        for (NSInteger f = a + 1; f < stop; f++) {
            peak = MAX(peak, db[f]);
            if (f >= a + 8 && db[f] <= peak - 6 && db[f] <= db[f + 1]) { z = f; break; }
        }
        if (z < 0) { z = a; while (z + 1 < stop && db[z + 1] > thr) z++; z++; }
        double ws = a / 100.0 - 0.02, we = z / 100.0;
        if (we > ne - 0.05) continue;
        w[0] = @(ws); w[1] = @(we);
        if (ns < we) nx[0] = @(we);
        shifted++;
        TLog(@"detect: moved '%@' %.2f-%.2f -> %.2f-%.2f (next '%@' from %.2f)", w[3], s, e, ws, we, nx[3], [nx[0] doubleValue]);
    }
    // v86: a filler that starts mid-sound usually began a little earlier: Parakeet's filler starts are
    // ~0.06-0.09 s late in 4 of 10 fillers ("ACME um brought": um at 474.48, sound from
    // 474.39), and Delete cuts from the word's start, so the onset stayed. Pull the start back to the
    // first loud frame after the silence within 0.15 s before it (not into the previous word).
    NSUInteger onsets = 0;
    for (NSUInteger i = 1; i < out.count; i++) {
        NSMutableArray *w = out[i], *pv = out[i - 1];
        if (w.count < 4 || ![w[3] isKindOfClass:[NSString class]] || !SKIsFiller(w[3])) continue;
        double s = [w[0] doubleValue];
        NSInteger f = (NSInteger)floor(s * 100);
        if (f < 0 || f >= (NSInteger)frames || db[f] <= thr) continue;
        NSInteger g = -1;
        for (NSInteger k = f - 1; k >= MAX(f - 15, 0); k--) if (db[k] <= thr) { g = k; break; }
        if (g < 0) continue;
        double ns = (g + 1) / 100.0 - 0.01;
        if (ns < [pv[0] doubleValue] + 0.05 || s - ns < 0.015) continue;
        w[0] = @(ns);
        if ([pv[1] doubleValue] > ns) pv[1] = @(ns);
        onsets++;
    }
    if (onsets) TLog(@"detect: %lu filler start(s) moved back to their sound's onset", (unsigned long)onsets);
    // v88: each word's main sound, stored as row[4..5]: the longest stretch of the word's span that is
    // clearly voiced (above room tone + 40% of the speech range; dips up to 50 ms bridged; falls back to
    // + 20%). A word's span also holds its fading tail, a breath, or the next word's first frames, so a
    // cut that left only those still "kept" the word (test markers: um/but/support shown after the
    // cut with no audio). Longest stretch, not the loudest frame: the next word's onset is often louder.
    // The tab judges cuts by this. A word with nothing above room + 20% gets -1, -1 (the old rule applies).
    NSUInteger cores = 0;
    float mid = floorDb + 0.4f * (loud - floorDb);
    for (NSMutableArray *w in out) {
        while (w.count < 4) [w addObject:@""];
        double s = [w[0] doubleValue], e = [w[1] doubleValue];
        NSInteger f0 = MAX((NSInteger)floor(s * 100), 0), f1 = MIN((NSInteger)ceil(e * 100), (NSInteger)frames) - 1;
        double cs = -1, ce = -1;
        for (int pass = 0; pass < 2 && cs < 0; pass++) {
            float th = pass == 0 ? mid : thr;
            NSInteger a = -1, z = -1, ba = -1, bz = -1;
            for (NSInteger f = f0; f <= f1; f++) {
                if (db[f] < th) continue;
                if (a >= 0 && f - z <= 5) z = f;
                else { if (a >= 0 && (ba < 0 || z - a > bz - ba)) { ba = a; bz = z; } a = z = f; }
            }
            if (a >= 0 && (ba < 0 || z - a > bz - ba)) { ba = a; bz = z; }
            if (ba >= 0) { cs = ba / 100.0; ce = (bz + 1) / 100.0; cores++; }
        }
        if (w.count > 4) [w removeObjectsInRange:NSMakeRange(4, w.count - 4)];
        [w addObject:@(round(cs * 1000) / 1000)]; [w addObject:@(round(ce * 1000) / 1000)];
    }
    TLog(@"detect: main sound found for %lu of %lu words", (unsigned long)cores, (unsigned long)out.count);
    free(db);
    TLog(@"detect: word edges fitted to the audio for %lu of %lu words, %lu filler(s) moved onto their sound (room tone %.0f dB, speech %.0f dB)",
         (unsigned long)moved, (unsigned long)rows.count, (unsigned long)shifted, floorDb, loud);
    return out;
}

// A new detection run numbers speakers afresh (S1 may become S2). Map each new ID to the earlier ID
// it overlaps most in time, so names, colors and the filter stay with the right person (v81).
static NSArray *SKKeepSpeakerIDs(NSArray *old, NSArray *fresh) {
    if (old.count == 0 || fresh.count == 0) return fresh;
    NSDictionary *oldEntry = @{@"words": old};
    NSMutableDictionary<NSString *, NSCountedSet *> *votes = [NSMutableDictionary dictionary];
    for (NSArray *r in fresh) {
        NSString *was = SKSpeakerIDAt(oldEntry, ([r[0] doubleValue] + [r[1] doubleValue]) / 2);
        if (!was) continue;
        if (!votes[r[2]]) votes[r[2]] = [NSCountedSet set];
        [votes[r[2]] addObject:was];
    }
    // Greedy: strongest new→old pairs first, each old ID used once.
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *nid in votes) for (NSString *oid in votes[nid]) [pairs addObject:@[@([votes[nid] countForObject:oid]), nid, oid]];
    [pairs sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [b[0] compare:a[0]]; }];
    NSMutableDictionary *map = [NSMutableDictionary dictionary]; NSMutableSet *used = [NSMutableSet set];
    for (NSArray *p in pairs) if (!map[p[1]] && ![used containsObject:p[2]]) { map[p[1]] = p[2]; [used addObject:p[2]]; }
    // A speaker the old run didn't have (the new run split someone in two): keep the earlier label
    // of the words it covers, so a re-detect never turns part of a named speaker into "Speaker N".
    for (NSString *nid in votes) if (!map[nid]) {
        NSString *top = nil; NSUInteger best = 0;
        for (NSString *oid in votes[nid]) if ([votes[nid] countForObject:oid] > best) { best = [votes[nid] countForObject:oid]; top = oid; }
        if (top) map[nid] = top;
    }
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:fresh.count];
    for (NSArray *r in fresh) { NSMutableArray *m = [r mutableCopy]; m[2] = map[r[2]] ?: r[2]; [out addObject:m]; }
    TLog(@"detect: speaker IDs kept %@", map);
    return out;
}

- (void)sk_detectSpeakers:(id)sender {
    if (gDetecting) return;
    NSString *tool = SKSpliceKitTool(@"parakeet-transcriber"), *ffmpeg = SKSpliceKitTool(@"ffmpeg");
    NSArray *paths = [self.mediaPaths copy];
    NSDictionary *proxies = [self.proxyPaths copy];
    if (!tool || paths.count == 0) { TLog(@"detect: tool=%@ files=%lu", tool, (unsigned long)paths.count); NSBeep(); return; }
    gDetecting = YES;
    [self sk_rebuildSpeakerMenus:@[]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *found = [NSMutableDictionary dictionary];
        NSString *failure = nil;
        for (NSUInteger fi = 0; fi < paths.count; fi++) {
            NSString *path = paths[fi];
            NSString *label = paths.count > 1 ? [NSString stringWithFormat:@" (%lu/%lu)", (unsigned long)fi + 1, (unsigned long)paths.count] : @"";
            NSString *wav = nil;
            @try {
                NSDate *t0 = [NSDate date];
                NSString *input = path;
                NSString *audioSource = proxies[path] ?: path;   // labels are still stored under the original
                if (ffmpeg) {
                    [self sk_setDetectStatus:[(audioSource == path ? @"Reading audio…" : @"Reading proxy audio…") stringByAppendingString:label] tip:nil];
                    // How many audio streams? Mix them all, so every mic is heard.
                    int st = 0; __block NSUInteger streams = 0;
                    SKRun(ffmpeg, @[@"-hide_banner", @"-i", audioSource], &st, ^(NSString *line) { if ([line containsString:@"Stream #"] && [line containsString:@"Audio:"]) streams++; });
                    wav = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"sk-speakers-%@.wav", [[NSUUID UUID] UUIDString]]];
                    NSMutableArray *args = [@[@"-hide_banner", @"-loglevel", @"error", @"-y", @"-i", audioSource] mutableCopy];
                    if (streams > 1) {
                        NSMutableString *f = [NSMutableString string];
                        for (NSUInteger i = 0; i < streams; i++) [f appendFormat:@"[0:a:%lu]", (unsigned long)i];
                        [f appendFormat:@"amix=inputs=%lu:duration=longest[a]", (unsigned long)streams];
                        [args addObjectsFromArray:@[@"-filter_complex", f, @"-map", @"[a]"]];
                    } else [args addObjectsFromArray:@[@"-map", @"0:a:0"]];
                    [args addObjectsFromArray:@[@"-ac", @"1", @"-ar", @"16000", @"-c:a", @"pcm_s16le", wav]];
                    SKRun(ffmpeg, args, &st, nil);
                    if (st == 0 && [[NSFileManager defaultManager] fileExistsAtPath:wav]) input = wav;
                    TLog(@"detect: extracted %lu audio stream(s) from %@ %@ in %.1fs (exit %d)", (unsigned long)streams, audioSource == path ? @"original" : @"proxy",
                         audioSource.lastPathComponent, -[t0 timeIntervalSinceNow], st);
                }
                int status = 0;
                __block NSString *toolError = nil;
                [self sk_setDetectStatus:[@"Detecting…" stringByAppendingString:label] tip:nil];
                NSData *data = SKRun(tool, @[input, @"--speakers", @"--progress"], &status, ^(NSString *line) {
                    if ([line hasPrefix:@"PROGRESS:"]) {
                        NSArray *parts = [line componentsSeparatedByString:@":"];
                        if (parts.count >= 3) [self sk_setDetectStatus:[NSString stringWithFormat:@"Detecting %d%%%@", (int)([parts[1] doubleValue] * 100), label]
                                                                  tip:[[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@":"]];
                    } else if ([line hasPrefix:@"ERROR:"]) toolError = [line substringFromIndex:6];
                });
                id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
                NSMutableArray *rows = [NSMutableArray array];
                NSString *last = nil;
                for (NSDictionary *w in ([json isKindOfClass:[NSArray class]] ? json : @[])) {
                    if (![w isKindOfClass:[NSDictionary class]] || !w[@"startTime"]) continue;
                    NSString *sp = w[@"speaker"] ?: last;   // the tool leaves boundary words unlabelled: carry the previous speaker
                    if (sp) last = sp;
                    [rows addObject:@[w[@"startTime"], w[@"endTime"] ?: w[@"startTime"], sp ?: [NSNull null], [w[@"word"] isKindOfClass:[NSString class]] ? w[@"word"] : @""]];
                }
                NSString *firstKnown = nil;
                for (NSArray *r in rows) if (r[2] != [NSNull null]) { firstKnown = r[2]; break; }
                NSMutableArray *filled = [NSMutableArray array];
                if (firstKnown) for (NSArray *r in rows) [filled addObject:@[r[0], r[1], r[2] == [NSNull null] ? firstKnown : r[2], r[3]]];
                if (filled.count && wav) {
                    [self sk_setDetectStatus:[@"Aligning words…" stringByAppendingString:label] tip:nil];
                    filled = [SKAlignWordsWithCTC(filled, wav) mutableCopy];
                    filled = [SKTightenWordsWithAudio(filled, wav) mutableCopy];
                }
                if (filled.count) found[path] = filled;   // a failed run must not wipe earlier labels
                else failure = toolError ?: [NSString stringWithFormat:@"no speakers found (exit %d)", status];
                NSMutableSet *ids = [NSMutableSet set];
                for (NSArray *r in filled) [ids addObject:r[2]];
                TLog(@"detect: %@ -> %lu words, speakers [%@] in %.1fs (exit %d) %@", path.lastPathComponent, (unsigned long)filled.count,
                     [ids.allObjects componentsJoinedByString:@", "], -[t0 timeIntervalSinceNow], status, toolError ?: @"");
            } @catch (id e) { TLog(@"detect threw %@", e); failure = [e description]; }
            if (wav) [[NSFileManager defaultManager] removeItemAtPath:wav error:NULL];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            for (NSString *path in found) { NSMutableDictionary *entry = SKSpeakerEntry(path, YES); entry[@"words"] = SKKeepSpeakerIDs(entry[@"words"], found[path]); }
            SKSaveSpeakers();
            SKClearAssetCaches();   // re-time with the new words
            gDetecting = NO;
            [gModule sk_refresh];
            if (failure) {
                gModule.detectButton.title = @"Detection failed";
                gModule.detectButton.toolTip = failure;
                NSBeep();
            }
        });
    });
}

// Label the selected words as `name`, per media file, in source time.
// Spoken words in the text selection, from the timeline or a browser clip.
// Text for Copy — the selected words (or the whole transcript when nothing is selected)
// with a speaker name line at each change of speaker, a blank line between paragraphs, no
// timecodes and no pause capsules. Corrections are included (word.text).
- (NSString *)sk_copyText {
    NSRange sel = self.textView.selectedRange;
    BOOL whole = sel.length == 0;
    NSMutableString *out = [NSMutableString string];
    NSString *lastSpeaker = nil;
    BOOL lineOpen = NO;
    NSUInteger prevEnd = 0;
    for (SKWord *w in self.words) {
        if (w.pause || w.range.location == NSNotFound || w.text.length == 0) continue;
        if (!whole && NSIntersectionRange(sel, w.range).length == 0) continue;
        BOOL newSpeaker = w.speaker && ![w.speaker isEqualToString:lastSpeaker];
        // The name goes in only if its label (between the previous copied word and this one)
        // is part of the selection.
        BOOL nameSelected = whole;
        if (newSpeaker && !whole)
            for (NSArray *l in self.labelRanges) {
                NSRange r = [l[0] rangeValue];
                if (r.location >= prevEnd && r.location < w.range.location && NSIntersectionRange(r, sel).length) { nameSelected = YES; break; }
            }
        prevEnd = NSMaxRange(w.range);
        if (newSpeaker && !nameSelected) {
            if (out.length && lineOpen) { [out appendString:@"\n\n"]; lineOpen = NO; }   // still a new paragraph
            lastSpeaker = w.speaker;
        } else if (newSpeaker) {
            if (out.length) [out appendString:lineOpen ? @"\n\n" : @"\n"];
            [out appendFormat:@"%@\n", w.speaker];
            lastSpeaker = w.speaker; lineOpen = NO;
        } else if (w.paragraphStart && lineOpen) {
            // The panel starts a line at every cut; in the copy, a new paragraph only after a
            // sentence end, otherwise the sentence carries on (like the by-speaker export).
            unichar c = [out characterAtIndex:out.length - 1];
            if (c == '.' || c == '?' || c == '!') { [out appendString:@"\n\n"]; lineOpen = NO; }
        }
        if (lineOpen) [out appendString:@" "];
        [out appendString:w.text];
        lineOpen = YES;
    }
    if (lineOpen) [out appendString:@"\n"];
    return out;
}

- (BOOL)sk_copyToPasteboard {
    NSString *s = [self sk_copyText];
    TLog(@"copy: %lu chars (%@)", (unsigned long)s.length, self.textView.selectedRange.length ? @"selection" : @"whole transcript");
    if (s.length == 0) return NO;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:s forType:NSPasteboardTypeString];
    return YES;
}

- (NSArray<SKWord *> *)sk_selectedSpokenWords {
    NSRange sel = self.textView.selectedRange;
    NSMutableArray *hit = [NSMutableArray array];
    if (sel.length == 0) return hit;
    for (SKWord *w in self.words) if (!w.pause && w.mediaPath && NSIntersectionRange(sel, w.range).length > 0) [hit addObject:w];
    return hit;
}

- (BOOL)sk_assignSpeaker:(NSString *)name {
    NSArray<SKWord *> *hit = [self sk_selectedSpokenWords];
    name = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (name.length == 0) return NO;
    NSUInteger n = 0;
    for (SKWord *w in hit) {
        if (w.pause || !w.mediaPath) continue;
        NSMutableDictionary *entry = SKSpeakerEntry(w.mediaPath, YES);
        NSString *sid = SKSpeakerIDForName(entry, name);
        NSMutableArray *overrides = entry[@"overrides"];
        NSArray *prev = overrides.lastObject;
        // Extend the previous override when this word follows straight on from it.
        if (prev && [prev[2] isEqualToString:sid] && w.origStart >= [prev[0] doubleValue] && w.origStart - [prev[1] doubleValue] < 0.5)
            overrides[overrides.count - 1] = @[prev[0], @(MAX(w.srcEnd, [prev[1] doubleValue])), sid];
        else [overrides addObject:@[@(w.origStart), @(w.origEnd), sid]];
        n++;
    }
    TLog(@"assign '%@' to %lu word(s)", name, (unsigned long)n);
    if (n == 0) return NO;
    SKSaveSpeakers();
    [self sk_refresh];
    return YES;
}

- (BOOL)sk_renameSpeaker:(NSString *)old to:(NSString *)new {
    new = [new stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!old.length || !new.length) return NO;
    NSUInteger n = 0;
    for (NSString *path in self.mediaPaths) {
        NSMutableDictionary *entry = SKSpeakerEntry(path, NO);
        if (!entry) continue;
        NSMutableSet *ids = [NSMutableSet setWithArray:[entry[@"names"] allKeys]];
        for (NSArray *w in entry[@"words"]) [ids addObject:w[2]];
        for (NSArray *o in entry[@"overrides"]) [ids addObject:o[2]];
        for (NSString *sid in ids) {
            if (![SKSpeakerName(entry, sid) isEqualToString:old]) continue;
            if (![entry[@"names"] isKindOfClass:[NSMutableDictionary class]]) entry[@"names"] = [entry[@"names"] mutableCopy] ?: [NSMutableDictionary dictionary];
            entry[@"names"][sid] = new; n++;
        }
    }
    TLog(@"rename '%@' -> '%@' in %lu file(s)", old, new, (unsigned long)n);
    NSDictionary *colors = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kSKSpeakerColorsKey];
    if (n > 0 && colors[old] && !colors[new]) SKSetSpeakerColorIndex(new, [colors[old] integerValue]);   // the color follows the name
    if ([gSpeakerFilter isEqualToString:old]) gSpeakerFilter = [new copy];
    SKSaveSpeakers();
    [self sk_refresh];
    return n > 0;
}

- (NSString *)sk_promptForName:(NSString *)message initial:(NSString *)initial {
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    [alert addButtonWithTitle:@"OK"]; [alert addButtonWithTitle:@"Cancel"];
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 220, 22)];
    field.stringValue = initial ?: @"";
    alert.accessoryView = field;
    alert.window.initialFirstResponder = field;
    return [alert runModal] == NSAlertFirstButtonReturn ? field.stringValue : nil;
}
// Right-click menu. On a speaker name: rename it. On text: if the click isn't inside the current
// selection, select the line (phrase) under the pointer first; then offer every speaker to
// relabel the selected text, "New speaker…", and renaming that line's speaker.
- (NSMenu *)sk_contextMenuAtIndex:(NSUInteger)idx {
    self.menuIndex = idx;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Transcript"];
    menu.autoenablesItems = NO;
    NSString *label = [self sk_speakerLabelAtIndex:idx];
    if (label) {
        NSMenuItem *it = [menu addItemWithTitle:[NSString stringWithFormat:@"Rename “%@”…", label] action:@selector(sk_renameLabelMenu:) keyEquivalent:@""];
        it.target = self; it.representedObject = @(idx);
        return menu;
    }
    SKWord *clicked = [self sk_wordAtIndex:idx];
    if (!clicked) return nil;
    if (!NSLocationInRange(idx, self.textView.selectedRange)) {
        // The line: back to the word that opened its paragraph, forward until the next one or a pause.
        NSUInteger i = [self.words indexOfObject:clicked], a = i, b = i;
        while (a > 0 && !self.words[a].paragraphStart && !self.words[a - 1].pause) a--;
        while (b + 1 < self.words.count && !self.words[b + 1].paragraphStart && !self.words[b + 1].pause) b++;
        NSUInteger start = self.words[a].range.location;
        self.textView.selectedRange = NSMakeRange(start, NSMaxRange(self.words[b].range) - start);
        [self.textView.window makeFirstResponder:self.textView];
    }
    NSArray<SKWord *> *hit = [self sk_selectedSpokenWords];
    NSMutableOrderedSet *names = [NSMutableOrderedSet orderedSet];
    for (SKWord *w in self.allItems) if (w.speaker) [names addObject:w.speaker];
    NSSet *current = [NSSet setWithArray:[hit valueForKey:@"speaker"]];
    NSMenuItem *head = [menu addItemWithTitle:(hit.count == 1 ? @"Speaker for this word" : @"Speaker for the selected text") action:NULL keyEquivalent:@""];
    head.enabled = NO;
    for (NSString *n in names) {
        NSMenuItem *it = [menu addItemWithTitle:n action:@selector(sk_assignMenu:) keyEquivalent:@""];
        it.target = self; it.representedObject = n; it.indentationLevel = 1;
        if (current.count == 1 && [current containsObject:n]) it.state = NSControlStateValueOn;
    }
    NSMenuItem *add = [menu addItemWithTitle:@"New speaker…" action:@selector(sk_assignNew:) keyEquivalent:@""];
    add.target = self; add.indentationLevel = 1;
    if (clicked.speaker) {
        [menu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *rn = [menu addItemWithTitle:[NSString stringWithFormat:@"Rename “%@” everywhere…", clicked.speaker] action:@selector(sk_renameSpeakerNamed:) keyEquivalent:@""];
        rn.target = self; rn.representedObject = clicked.speaker;
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@""].target = self.textView;
    TLog(@"context menu at '%@': %lu word(s) selected; items %@", clicked.text, (unsigned long)hit.count, [[menu.itemArray valueForKey:@"title"] componentsJoinedByString:@" | "]);
    return menu;
}
// FCP's role color circle: shown beside a speaker name while the pointer is on that name's line
// (like the Role Editor); clicking it opens the picker pointing at the circle.
- (void)sk_hoverAtViewPoint:(NSPoint)p {
    NSTextView *tv = self.textView;
    NSLayoutManager *lm = tv.layoutManager;
    NSPoint o = tv.textContainerOrigin;
    NSUInteger len = tv.textStorage.length;
    for (NSArray *l in self.labelRanges) {
        NSRange r = [l[0] rangeValue];
        if (r.length == 0 || NSMaxRange(r) > len) continue;
        NSRange g = [lm glyphRangeForCharacterRange:r actualCharacterRange:NULL];
        NSRect line = NSOffsetRect([lm lineFragmentRectForGlyphAtIndex:g.location effectiveRange:NULL], o.x, o.y);
        if (p.y < NSMinY(line) || p.y >= NSMaxY(line)) continue;
        NSRect name = NSOffsetRect([lm boundingRectForGlyphRange:g inTextContainer:tv.textContainer], o.x, o.y);
        NSButton *b = self.colorWheelButton;
        [b setFrameOrigin:NSMakePoint(round(NSMaxX(name) + 6), round(NSMidY(name) - NSHeight(b.frame) / 2))];
        b.image = SKColorDotImage(SKSpeakerColorIndex(l[1]));
        b.hidden = NO;
        self.hoverSpeaker = l[1];
        return;
    }
    if (!self.colorPanel) { self.colorWheelButton.hidden = YES; self.hoverSpeaker = nil; }
}
- (void)sk_colorWheelClicked:(NSButton *)sender {
    if (!self.hoverSpeaker) return;
    [self sk_showColorPickerFor:self.hoverSpeaker anchor:NSMakePoint(NSMinX(sender.frame) - 1, NSMidY(sender.frame))];
}
// `anchor` (text view coordinates) is where the pointer's tip goes; the panel opens to its left.
- (void)sk_showColorPickerFor:(NSString *)name anchor:(NSPoint)anchor {
    BOOL circleShown = !self.colorWheelButton.hidden;
    [self sk_closeColorPicker];   // any picker already open (this also hides the circle…)
    if (circleShown) { self.colorWheelButton.hidden = NO; self.hoverSpeaker = name; }   // …which stays beside the name while its picker is open
    NSTextView *tv = self.textView;
    if (!tv.window) return;
    NSPoint screen = [tv.window convertPointToScreen:[tv convertPoint:anchor toView:nil]];
    CGFloat W = kSKPickerPad * 2 + kSKSwatch * kSKPickerCols + kSKPickerArrow, H = kSKPickerPad * 2 + kSKSwatchH * kSKPickerRows;
    NSRect fr = NSMakeRect(screen.x - W, screen.y - H / 2, W, H);
    NSRect vis = (tv.window.screen ?: [NSScreen mainScreen]).visibleFrame;
    fr.origin.y = MAX(NSMinY(vis) + 4, MIN(fr.origin.y, NSMaxY(vis) - H - 4));
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:fr styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
    panel.opaque = NO; panel.backgroundColor = [NSColor clearColor]; panel.hasShadow = NO;   // a shadow read as a thicker frame (v68)
    panel.level = NSPopUpMenuWindowLevel; panel.releasedWhenClosed = NO;
    SKRoleColorPicker *v = [[SKRoleColorPicker alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
    v.selected = SKSpeakerColorIndex(name); v.hover = -1;
    v.arrowY = NSMaxY(fr) - screen.y;
    __weak SKInspectorModuleTranscript *ws = self;
    v.onPick = ^(NSInteger i) {
        SKSetSpeakerColorIndex(name, i);
        TLog(@"speaker color '%@' -> %ld", name, (long)i);
        [ws sk_closeColorPicker];
        [ws sk_refresh];
    };
    panel.contentView = v;
    [panel orderFront:nil];
    self.colorPanel = panel;
    // Escape, or a click anywhere else (in FCP or another app), closes it.
    self.colorLocalMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        if (e.type == NSEventTypeKeyDown) { if (e.keyCode == 53) { [ws sk_closeColorPicker]; return nil; } return e; }
        if (e.window != ws.colorPanel) [ws sk_closeColorPicker];
        return e;
    }];
    self.colorGlobalMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown handler:^(NSEvent *e) { [ws sk_closeColorPicker]; }];
    TLog(@"color picker for '%@' at %@", name, NSStringFromRect(fr));
}
- (void)sk_closeColorPicker {
    if (self.colorLocalMonitor) { [NSEvent removeMonitor:self.colorLocalMonitor]; self.colorLocalMonitor = nil; }
    if (self.colorGlobalMonitor) { [NSEvent removeMonitor:self.colorGlobalMonitor]; self.colorGlobalMonitor = nil; }
    [self.colorPanel orderOut:nil];
    self.colorPanel = nil;
    self.colorWheelButton.hidden = YES; self.hoverSpeaker = nil;
}
- (void)sk_renameLabelMenu:(NSMenuItem *)item { [self sk_beginEditingSpeakerAtIndex:[item.representedObject unsignedIntegerValue]]; }
// Rename from the text: edit the nearest label for that speaker above the selection, else ask.
- (void)sk_renameSpeakerNamed:(NSMenuItem *)item {
    NSString *name = item.representedObject;
    NSArray *best = nil;
    for (NSArray *l in self.labelRanges)
        if ([l[1] isEqualToString:name] && [l[0] rangeValue].location <= self.textView.selectedRange.location) best = l;
    for (NSArray *l in self.labelRanges) if (!best && [l[1] isEqualToString:name]) best = l;
    if (best) {
        [self.textView scrollRangeToVisible:[best[0] rangeValue]];
        [self sk_beginEditingSpeakerAtIndex:[best[0] rangeValue].location];
    } else {
        NSString *n = [self sk_promptForName:[NSString stringWithFormat:@"Rename “%@”", name] initial:name];
        if (n) [self sk_renameSpeaker:name to:n];
    }
}

- (void)sk_assignMenu:(NSMenuItem *)item { if (![self sk_assignSpeaker:item.representedObject]) NSBeep(); }
- (void)sk_assignNew:(id)sender {
    if ([self sk_selectedSpokenWords].count == 0) { NSBeep(); return; }
    NSRange keep = self.textView.selectedRange;
    NSString *name = [self sk_promptForName:@"Name for the selected speech" initial:nil];
    self.textView.selectedRange = keep;
    if (name) [self sk_assignSpeaker:name];
}
// Menu "Rename speaker…": asks which speaker (preselecting the filtered one or the one under
// the selection) and the new name.
- (void)sk_renameSpeaker:(id)sender {
    NSMutableOrderedSet *names = [NSMutableOrderedSet orderedSet];
    for (SKWord *w in self.allItems) if (w.speaker) [names addObject:w.speaker];
    if (names.count == 0) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"No speakers yet";
        a.informativeText = @"Press “Detect speakers”, or select some words and choose a name from “Set speaker”.";
        [a runModal];
        return;
    }
    NSString *current = gSpeakerFilter ?: [self sk_selectedWords].firstObject.speaker ?: names.firstObject;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Rename speaker";
    alert.informativeText = @"The new name replaces it everywhere in this transcript.";
    [alert addButtonWithTitle:@"Rename"]; [alert addButtonWithTitle:@"Cancel"];
    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 240, 54)];
    NSPopUpButton *which = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 28, 240, 24) pullsDown:NO];
    [which addItemsWithTitles:names.array];
    [which selectItemWithTitle:current];
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 240, 22)];
    field.placeholderString = @"New name";
    [box addSubview:which]; [box addSubview:field];
    alert.accessoryView = box;
    alert.window.initialFirstResponder = field;
    if ([alert runModal] == NSAlertFirstButtonReturn) [self sk_renameSpeaker:which.titleOfSelectedItem to:field.stringValue];
}

// Ask FCP to transcribe, the same way Modify › Analyze and Fix › Transcribe does: background tasks
// whose results FCP stores in the library (so FCP's transcript features see them and they survive a
// restart). Progress shows in FCP's Background Tasks window. We poll FCP's store and redraw.
- (void)sk_requestTranscriptsForClips:(NSArray *)clips missingAssets:(NSArray *)missing {
    NSMutableArray *running = [NSMutableArray array];
    for (id a in missing) {
        NSUInteger audio = [a respondsToSelector:NSSelectorFromString(@"audioSourceCount")]
            ? ((NSUInteger(*)(id,SEL))objc_msgSend)(a, NSSelectorFromString(@"audioSourceCount")) : 1;
        if (audio == 0) { [gTranscribeState setObject:@"no audio" forKey:a]; continue; }
        [gTranscribeState setObject:@"running" forKey:a];
        [running addObject:a];
    }
    NSArray *todo = SKBrowserClipsForAssets(running);
    TLog(@"transcribe: %lu asset(s) missing, %lu with audio, %lu browser clip(s) to analyze (from %lu selected)",
         (unsigned long)missing.count, (unsigned long)running.count, (unsigned long)todo.count, (unsigned long)clips.count);
    void (^fail)(NSString *) = ^(NSString *why) {
        for (id a in running) [gTranscribeState setObject:why forKey:a];
        dispatch_async(dispatch_get_main_queue(), ^{ [gModule sk_refresh]; });
    };
    if (!running.count) { dispatch_async(dispatch_get_main_queue(), ^{ [gModule sk_refresh]; }); return; }
    if (!todo.count) { fail(@"couldn't find the clip in the browser"); return; }
    // Same path as Modify › Analyze and Fix… with only "Transcribe" ticked: FCP's shared
    // FFAnalyzeAndOptimizeViewController and its own default options, with every switch turned off
    // (its defaults include "create proxy media") except analyzeAndOptimizeShouldTranscribe.
    // Language comes from those defaults ("en-US"; v56–58 passed NSLocale's "en_US", which FCP
    // treated as a different language, and the job stalled).
    @try {
        id vc = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFAnalyzeAndOptimizeViewController"), NSSelectorFromString(@"sharedInstance"));
        NSDictionary *defaults = ((id(*)(id,SEL,BOOL))objc_msgSend)(vc, NSSelectorFromString(@"defaultAnalyzeAndOptimizeOptions:"), NO);
        NSMutableDictionary *options = [defaults mutableCopy] ?: [NSMutableDictionary dictionary];
        for (NSString *k in defaults) {
            id v = defaults[k];
            // NSNumber booleans are the switches; leave numeric settings (proxy sizing mode) alone.
            if ([v isKindOfClass:[NSNumber class]] && strcmp([v objCType], @encode(char)) == 0) options[k] = @NO;
            else if ([v isKindOfClass:[NSNumber class]] && ([v isEqual:@0] || [v isEqual:@1]) && ![k containsString:@"Mode"]) options[k] = @NO;
        }
        options[@"analyzeAndOptimizeShouldTranscribe"] = @YES;
        NSString *lang = self.languagePopup.selectedItem.representedObject
            ?: ([defaults[@"analyzeAndOptimizeTranscriptionLanguage"] isKindOfClass:[NSString class]] ? defaults[@"analyzeAndOptimizeTranscriptionLanguage"] : @"en-US");
        options[@"analyzeAndOptimizeTranscriptionLanguage"] = lang;
        ((void(*)(id,SEL,id,id))objc_msgSend)(vc, NSSelectorFromString(@"analyzeAndOptimizeClips:options:"), todo, options);
        TLog(@"transcribe: Analyze and Fix (%@) for %@ options %@", lang, [todo valueForKey:@"displayName"], options);
    } @catch (id e) {
        TLog(@"transcribe threw %@", e);
        fail([NSString stringWithFormat:@"Final Cut Pro refused (%@)", [e respondsToSelector:@selector(reason)] ? [e reason] : e]);
        return;
    }
    SKPollTranscription(running, CFAbsoluteTimeGetCurrent());
}

#pragma mark Click to seek / playhead highlight

// Returns YES when the click landed on a word and moved the playhead.
- (void)sk_transcribeClicked:(id)sender {
    TLog(@"transcribe: button clicked for %lu asset(s)", (unsigned long)gUntranscribedAssets.count);
    if (gUntranscribedAssets.count) [self sk_requestTranscriptsForClips:gUntranscribedClips missingAssets:gUntranscribedAssets];
    [self sk_refresh];
}

- (BOOL)sk_clickedCharacterAtIndex:(NSUInteger)idx {
    for (SKWord *w in self.words) {
        if (!NSLocationInRange(idx, w.range)) continue;
        if (isnan(w.tlStart)) return [self sk_seekSourceWord:w];   // source view: move the browser playhead
        TLog(@"click word src=%.3f -> timeline %.3f", w.srcStart, w.tlStart);
        SKSeek(w.tlStart);
        [self sk_highlight:w.range];
        return YES;
    }
    return NO;
}

- (void)sk_highlight:(NSRange)range {
    if (NSEqualRanges(range, self.highlighted)) return;
    { static int logged; if (logged++ < 30) TLog(@"highlight -> %lu,%lu", (unsigned long)range.location, (unsigned long)range.length); }
    NSTextStorage *ts = self.textView.textStorage;
    if (self.highlighted.location != NSNotFound && NSMaxRange(self.highlighted) <= ts.length)
        [ts removeAttribute:NSBackgroundColorAttributeName range:self.highlighted];
    if (range.location != NSNotFound && NSMaxRange(range) <= ts.length) {
        [ts addAttribute:NSBackgroundColorAttributeName value:[NSColor colorWithSRGBRed:0x3E/255.0 green:0x4D/255.0 blue:0x73/255.0 alpha:1] range:range];   // v118: FCP's slate-blue
        if (self.textView.selectedRange.length == 0) [self sk_scrollPlayheadWordIntoView:range];
    }
    self.highlighted = range;
}

// Keep the playhead word on screen. When it is off screen (on open, or when playback runs off
// the bottom), put it a quarter of the way down the panel instead of centring it (v92).
- (void)sk_scrollPlayheadWordIntoView:(NSRange)range {
    NSTextView *tv = self.textView;
    NSLayoutManager *lm = tv.layoutManager;
    if (!lm || !tv.textContainer) { [tv scrollRangeToVisible:range]; return; }
    [lm ensureLayoutForCharacterRange:range];
    NSRange g = [lm glyphRangeForCharacterRange:range actualCharacterRange:NULL];
    NSRect r = [lm boundingRectForGlyphRange:g inTextContainer:tv.textContainer];
    r = NSOffsetRect(r, tv.textContainerOrigin.x, tv.textContainerOrigin.y);
    NSRect vis = tv.visibleRect;
    if (NSHeight(vis) <= 0) return;
    if (NSMinY(r) >= NSMinY(vis) && NSMaxY(r) <= NSMaxY(vis)) return;   // already visible
    CGFloat y = NSMinY(r) - NSHeight(vis) * 0.25;
    y = MAX(0, MIN(y, NSHeight(tv.bounds) - NSHeight(vis)));
    [tv scrollPoint:NSMakePoint(NSMinX(vis), y)];
}

// Cheap fingerprint of the primary storyline: which clips, where, and how they are trimmed.
static NSString *SKTimelineSignature(void) {
    NSMutableString *sig = [NSMutableString string];
    NSArray *primary = SKPrimaryItems();
    for (id clip in primary) {
        double a = 0, b = 0, d = 0;
        SKClipPlacement(clip, &a, &b, &d);
        [sig appendFormat:@"%p:%.3f:%.3f:%.3f;", clip, a, b, d];
        if (SKCallBool(clip, @"isMultiAngle"))   // v129: switching a multicam clip's audio angle changes the words
            @try { [sig appendFormat:@"%@;", [[[SKListOf(clip, @"audioAngles") valueForKey:@"description"] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","]]; } @catch (id e) {}
    }
    for (NSDictionary *c in SKConnectedOverGaps(primary, SKPrimaryGaps(primary)))
        [sig appendFormat:@"c%p:%.3f:%.3f:%.3f;", c[@"clip"], [c[@"tl"] doubleValue], [c[@"trim"] doubleValue], [c[@"dur"] doubleValue]];
    return sig;
}

// Highlight the last timeline word that starts at or before the playhead, and redraw when
// the timeline was edited outside this tab (blade, trim, undo, appended clips…).
- (void)sk_syncFooterHost {
    id tm = gTabModule;
    NSView *fav = tm && [tm respondsToSelector:NSSelectorFromString(@"moduleFooterAccessoryView")] ? [tm valueForKey:@"moduleFooterAccessoryView"] : nil;
    NSView *host = self.footerHost;
    if (!fav || !host) return;
    if (host.superview != fav) {
        [host removeFromSuperview];
        host.frame = fav.bounds;
        [fav addSubview:host];
        TLog(@"footer: help + Export placed in FCP's footer bar %@", NSStringFromRect(fav.bounds));
    }
    CGFloat W = NSWidth(host.bounds);
    NSRect f = NSMakeRect(26, 0, MAX(0, W - 26 - 29), NSHeight(host.bounds));
    if (!NSEqualRects(self.footerStack.frame, f)) self.footerStack.frame = f;
    BOOL show = [(SKFooterHost *)host sk_shouldShow];
    if (self.footerStack.hidden == show) { self.footerStack.hidden = !show; }
}
- (void)sk_tick {
    [self sk_syncFooterHost];
    if (self.tickCount % 3 == 0) [self sk_reattachIfNeeded];
    if (![self sk_isShowing]) { self.tickCount++; return; }
    if (self.needsRefresh) { [self sk_refresh]; return; }
    if (++self.tickCount % 5 == 0 && !SKTimelinePlaying()) {   // the timeline can't be edited mid-playback; keep the main thread free
        NSString *sig = SKTimelineSignature();
        if (self.renderedSignature && ![sig isEqualToString:self.renderedSignature]) { TLog(@"timeline changed, redrawing"); [self sk_refresh]; return; }
    }
    if (self.words.count == 0) return;
    SKWord *firstSource = nil;
    for (SKWord *w in self.words) if (w.sourceClip) { firstSource = w; break; }
    if (firstSource) { [self sk_tickSource:firstSource]; return; }
    @try {
        double t = SKPlayheadSeconds();
        if (t < 0) return;
        NSRange hit = NSMakeRange(NSNotFound, 0);
        SKWord *last = nil;
        for (SKWord *w in self.words) {
            if (isnan(w.tlStart)) continue;
            if (w.tlStart <= t + 0.02) { hit = w.range; last = w; } else break;
        }
        if (last && t > last.tlEnd + 1.5) hit = NSMakeRange(NSNotFound, 0);   // long pause or past the end
        [self sk_highlight:hit];
    } @catch (id e) {}
}

// After FCP is deactivated and reactivated (Cmd-Tab away and back) it leaves our tab selected
// but our view detached, so the tab shows blank. If the inspector's selected tab item is ours
// and our view isn't in a window, put it back into that item's view, filling it.
- (void)sk_reattachIfNeeded {
    @try {
        NSTabView *tabView = [gTabModule valueForKey:@"_tabView"];
        NSTabViewItem *item = tabView.selectedTabViewItem;
        if (!item || !tabView.window || item.identifier != self) return;   // only when our tab is the one showing
        if (item.view && (item.view == self.container || [self.container isDescendantOf:item.view])) return;   // already in place
        // Ours if its identifier is our tab, or its view tree is where our content used to live.
        // FCP uses the module object itself as each tab item's identifier.
        BOOL ours = item.identifier == self || [item.identifier isEqual:kTabIdent] || [item.view isEqual:self.container];
        if (!ours) {
            for (NSTabViewItem *it in tabView.tabViewItems)
                if (it.identifier == self || [it.identifier isEqual:kTabIdent]) { ours = (it == item); break; }
        }
        static NSUInteger logged;
        if (logged++ < 5) TLog(@"detached: item view=%@ (%lu subviews), our view's window=%@ visible=%d, superview=%@", [item.view class],
            (unsigned long)item.view.subviews.count, [self.container.window class], self.container.window.isVisible, [self.container.superview class]);
        if (!ours) return;
        NSView *host = item.view;
        if (!host || host == self.container) {
            item.view = self.container;
        } else {
            [self.container removeFromSuperview];
            self.container.frame = host.bounds;
            self.container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [host addSubview:self.container];
        }
        [self sk_applyControlScale];
        TLog(@"reattached transcript view (window=%d)", self.container.window != nil);
    } @catch (id e) { TLog(@"reattach threw %@", e); }
}

// Keyboard focus to the browser when showing a browser clip's transcript, else to the timeline.
// Focusing the timeline from a browser clip would make the inspector switch to the timeline.
- (void)sk_focusPlaybackOwner {
    BOOL source = NO;
    for (SKWord *w in self.words) if (w.sourceClip) { source = YES; break; }
    SKTimelineAction(source ? @"goToOrganizer:" : @"goToTimeline:");
    TLog(@"focus -> %@", source ? @"browser" : @"timeline");
}

// Source view: follow the browser/viewer playhead. The browser's FFContext time is in the
// clip's own time (camera timecode), so subtract the clip's start to get transcript time.
// Binary search, since a long interview is several thousand words.
- (void)sk_tickSource:(SKWord *)sample {
    @try {
        id fs = SKFilmstripModule();
        id ctx = [fs respondsToSelector:@selector(context)] ? ((id(*)(id,SEL))objc_msgSend)(fs, @selector(context)) : nil;
        if (![ctx respondsToSelector:NSSelectorFromString(@"time")]) return;
        CMTime ct = ((CMTime(*)(id,SEL))objc_msgSend)(ctx, NSSelectorFromString(@"time"));
        if (!CMTIME_IS_NUMERIC(ct)) return;
        double t = CMTimeGetSeconds(CMTimeSubtract(ct, sample.clipOrigin)) + sample.clipShift;
        NSArray<SKWord *> *ws = self.words;
        NSInteger lo = -1, hi = ws.count;   // last word with srcStart <= t (pauses are not in the source view)
        while (hi - lo > 1) { NSInteger mid = (lo + hi) / 2; if (ws[mid].srcStart + ws[mid].clipShift <= t + 0.02) lo = mid; else hi = mid; }
        NSRange hit = NSMakeRange(NSNotFound, 0);
        if (lo >= 0 && ws[lo].sourceClip == sample.sourceClip && t <= ws[lo].srcEnd + ws[lo].clipShift + 1.5) hit = ws[lo].range;
        [self sk_highlight:hit];
    } @catch (id e) {}
}

#pragma mark Source clips: mark a range from the text, then edit it into the timeline
// With a browser clip selected the tab shows that clip's transcript. Selecting words marks
// the same range on the clip in the browser (FCP's own range selection), so FCP's edit
// commands — Append (E), Insert (W), Overwrite (D), Connect (Q), drag to the timeline —
// all work on it. Clicking a word moves the browser playhead there.

static id SKFilmstripModule(void) {
    @try {
        id container = ((id(*)(id,SEL))objc_msgSend)([NSApp delegate], NSSelectorFromString(@"mediaEventOrganizerContainer"));
        id organizer = ((id(*)(id,SEL))objc_msgSend)(container, NSSelectorFromString(@"activeOrganizerModule"));
        SEL fs = NSSelectorFromString(@"filmstripModule");
        return [organizer respondsToSelector:fs] ? ((id(*)(id,SEL))objc_msgSend)(organizer, fs) : nil;
    } @catch (id e) { return nil; }
}

// The browser's list-view controller when the browser is in list view, else nil.
static id SKBrowserListController(id fs) {
    SEL cur = NSSelectorFromString(@"currentFilmViewController");
    id c = [fs respondsToSelector:cur] ? ((id(*)(id,SEL))objc_msgSend)(fs, cur) : nil;
    return [NSStringFromClass([c class]) containsString:@"FilmList"] ? c : nil;
}

// In list view `selectedRangesOfMedia` is nil; the selection lives in `activeSelection`.
static NSArray *SKBrowserSelection(id fs) {
    SEL sel = NSSelectorFromString(@"selectedRangesOfMedia");
    NSArray *r = [fs respondsToSelector:sel] ? ((id(*)(id,SEL))objc_msgSend)(fs, sel) : nil;
    if (!r.count && SKBrowserListController(fs)) {
        SEL act = NSSelectorFromString(@"activeSelection");
        if ([fs respondsToSelector:act]) r = ((id(*)(id,SEL))objc_msgSend)(fs, act);
    }
    return r;
}

// Does the browser selection hold `range` on `clip` (to within a frame)?
static BOOL SKBrowserSelectionIs(id fs, id clip, CMTimeRange range) {
    for (id r in SKBrowserSelection(fs)) {
        CMTimeRange got = kCMTimeRangeZero;
        if (!SKInvokeRange(r, @"CMTimeRange", nil, &got) && !SKInvokeRange(r, @"range", nil, &got)) {
            // FigTimeRangeAndObject keeps its range in the "timeRange"-style ivar; fall back to the description
            return [[r description] containsString:[NSString stringWithFormat:@"%.6f", CMTimeGetSeconds(range.start)]];
        }
        if (fabs(CMTimeGetSeconds(got.start) - CMTimeGetSeconds(range.start)) < 0.05 && fabs(CMTimeGetSeconds(got.duration) - CMTimeGetSeconds(range.duration)) < 0.05) return YES;
    }
    return NO;
}

// Select `range` (clip time) on a browser clip and put the browser playhead at `playhead`.
// Tries FCP's own range-selection call first, then reveal-and-select; logs what worked.
static BOOL SKRevealInBrowser(id clip, CMTimeRange range, CMTime playhead, CMTime frame) {
    id fs = SKFilmstripModule();
    if (!fs) { TLog(@"browser module unavailable"); return NO; }
    Class rao = objc_getClass("FigTimeRangeAndObject");
    // The browser's own object for this clip, if it is listed (the inspector may hand us a different wrapper).
    id browserObject = clip;
    for (NSString *listSel in @[@"filteredRanges", @"unfilteredRanges"]) {
        if (![fs respondsToSelector:NSSelectorFromString(listSel)]) continue;
        for (id r in ((id(*)(id,SEL))objc_msgSend)(fs, NSSelectorFromString(listSel))) {
            id o = [r respondsToSelector:@selector(object)] ? [r valueForKey:@"object"] : nil;
            if (o == clip) { browserObject = o; break; }
        }
    }
    id ranged = ((id(*)(id,SEL,CMTimeRange,id))objc_msgSend)(rao, NSSelectorFromString(@"rangeAndObjectWithRange:andObject:"), range, browserObject);
    BOOL ok = NO;
    // List view (v93): _selectMediaRanges: and the list's selectArbitraryRange: match the range to
    // rows in the list (whole clips, keyword/favorite sub-rows), so a range inside a clip selects the
    // wrong rows or nothing. Set In and Out instead, the way the I and O keys do (clip time; O marks
    // through the end of the frame it is given, so give it the last frame).
    id list = SKBrowserListController(fs);
    SEL inSel = NSSelectorFromString(@"setSelectionStartTime:clearExistingSelection:");
    SEL outSel = NSSelectorFromString(@"setSelectionEndTime:clearExistingSelection:");
    SEL move = NSSelectorFromString(@"moveToRangeOfMedia:andTime:");
    if (ranged && list && [list respondsToSelector:inSel] && [list respondsToSelector:outSel]) {
        // Clear the clip's existing marks first (Option-X); list view keeps several ranges per clip.
        // Then the playhead: In/Out act on the clip under the strip's playhead.
        // v100: FCP can throw inside these calls (e.g. an unrecognized selector in
        // -[FFOrganizerFilmstripView _conformArray:toBaseRangesMapTable:] under
        // setSelectionStartTime:), and an exception that reaches FCP's run loop aborts the app.
        // Catch it here: the marks may be left unset, but FCP keeps running.
        NSString *before = [SKBrowserSelection(fs) description];
        @try {
            SEL clear = NSSelectorFromString(@"clearSelection:");
            if ([fs respondsToSelector:clear]) ((void(*)(id,SEL,id))objc_msgSend)(fs, clear, nil);
            if ([fs respondsToSelector:move]) ((void(*)(id,SEL,id,CMTime))objc_msgSend)(fs, move, ranged, playhead);
            CMTime fd = CMTIME_IS_NUMERIC(frame) && frame.value > 0 ? frame : SKFrameDuration();
            CMTime lastFrame = CMTimeSubtract(CMTimeRangeGetEnd(range), fd);
            if (CMTimeCompare(lastFrame, range.start) < 0) lastFrame = range.start;
            ((void(*)(id,SEL,CMTime,BOOL))objc_msgSend)(list, inSel, range.start, YES);
            ((void(*)(id,SEL,CMTime,BOOL))objc_msgSend)(list, outSel, lastFrame, NO);
        } @catch (NSException *e) {
            NSString *name = nil; @try { name = [clip valueForKey:@"displayName"]; } @catch (id x) {}
            TLog(@"browser (list view) In/Out threw %@: %@ — clip '%@' (%@ %p), selection before: %@; stack: %@",
                 e.name, e.reason, name, [clip class], clip, before,
                 [[e.callStackSymbols subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)12, e.callStackSymbols.count))] componentsJoinedByString:@" | "]);
            return NO;   // don't try the other paths on a selection FCP just choked on
        }
        ok = SKBrowserSelectionIs(fs, browserObject, range);
        TLog(@"browser (list view) In/Out -> %@ (match=%d)", [SKBrowserSelection(fs) description], ok);
        TLog(@"browser mark %.3f–%.3f on %@ (%p, list view) -> %d", CMTimeGetSeconds(range.start), CMTimeGetSeconds(CMTimeRangeGetEnd(range)), [clip class], clip, ok);
        if (ok) return YES;
    }
    SEL selectSel = NSSelectorFromString(@"_selectMediaRanges:");
    if (!ok && ranged && [fs respondsToSelector:selectSel]) {
        ((void(*)(id,SEL,id))objc_msgSend)(fs, selectSel, @[ranged]);
        ok = SKBrowserSelectionIs(fs, browserObject, range);
        TLog(@"browser _selectMediaRanges: -> %@ (match=%d)", [SKBrowserSelection(fs) description], ok);
    }
    if (!ok) {
        SEL reveal = NSSelectorFromString(@"_revealAndSelectMediaRanges:");
        if (ranged && [fs respondsToSelector:reveal]) {
            ((void(*)(id,SEL,id))objc_msgSend)(fs, reveal, @[ranged]);
            ok = SKBrowserSelectionIs(fs, browserObject, range);
            TLog(@"browser _revealAndSelectMediaRanges: -> %@ (match=%d)", [SKBrowserSelection(fs) description], ok);
        }
    }
    // Browser playhead to the start of the range.
    if (ranged && [fs respondsToSelector:move]) ((void(*)(id,SEL,id,CMTime))objc_msgSend)(fs, move, ranged, playhead);
    TLog(@"browser mark %.3f–%.3f on %@ (%p, browser object %p) -> %d", CMTimeGetSeconds(range.start), CMTimeGetSeconds(CMTimeRangeGetEnd(range)),
         [clip class], clip, browserObject, ok);
    return ok;
}

// Clip time = the clip's own start (its media timecode origin) + the word's time in the media,
// on the clip's own frame grid. direction > 0 rounds up to a frame, < 0 down.
static CMTime SKClipTime(SKWord *w, double mediaSeconds, int direction) {
    CMTime fd = w.clipFrame.timescale > 0 && w.clipFrame.value > 0 ? w.clipFrame : SKFrameDuration();
    double frames = mediaSeconds * fd.timescale / fd.value;
    int64_t n = direction > 0 ? (int64_t)ceil(frames - 1e-6) : (int64_t)floor(frames + 1e-6);
    CMTime t = CMTimeAdd(w.clipOrigin, CMTimeMake(MAX(n, 0) * fd.value, fd.timescale));
    return t;
}

- (BOOL)sk_seekSourceWord:(SKWord *)w {
    if (!w.sourceClip) return NO;
    id fs = SKFilmstripModule();
    CMTimeRange whole = kCMTimeRangeZero;
    SKInvokeRange(w.sourceClip, @"clippedRange", nil, &whole);
    id ranged = ((id(*)(id,SEL,CMTimeRange,id))objc_msgSend)(objc_getClass("FigTimeRangeAndObject"), NSSelectorFromString(@"rangeAndObjectWithRange:andObject:"), whole, w.sourceClip);
    SEL move = NSSelectorFromString(@"moveToRangeOfMedia:andTime:");
    if (!ranged || ![fs respondsToSelector:move]) return NO;
    ((void(*)(id,SEL,id,CMTime))objc_msgSend)(fs, move, ranged, SKClipTime(w, w.srcStart, -1));
    TLog(@"browser playhead -> %.3f", w.srcStart);
    return YES;
}

static id SKClipAtTime(double t);
// Timeline view (v75): mark the selected words as a range on the timeline, like I and O — first
// word's start (frame floor) to last word's end (frame ceiling) — so FCP's edits act on it.
- (BOOL)sk_markTimelineSelection {
    NSRange sel = self.textView.selectedRange;
    SKWord *a = nil, *b = nil;
    for (SKWord *w in self.words) if (!isnan(w.tlStart) && NSIntersectionRange(sel, w.range).length) { if (!a) a = w; b = w; }
    if (!a) return NO;
    CMTime s = SKFrameTime(a.tlStart, -1), e = SKFrameTime(b.tlEnd, 1);
    if (CMTimeCompare(e, s) <= 0) return NO;
    @try {
        id tl = SKTimelineModule();
        SEL selRange = NSSelectorFromString(@"_selectRange:extendRange:selectedItem:");
        if (![tl respondsToSelector:selRange]) { TLog(@"range selection API missing"); return NO; }
        id onItem = a.connectedClip && a.connectedClip == b.connectedClip ? a.connectedClip : SKClipAtTime(CMTimeGetSeconds(s));
        ((void(*)(id,SEL,CMTimeRange,BOOL,id))objc_msgSend)(tl, selRange, CMTimeRangeFromTimeToTime(s, e), NO, onItem);
        BOOL ok = ((BOOL(*)(id,SEL))objc_msgSend)(tl, NSSelectorFromString(@"timelineHasSelectedRange"));
        TLog(@"mark timeline '%@'…'%@' %.3f–%.3f -> %@", a.text ?: @"pause", b.text ?: @"pause", CMTimeGetSeconds(s), CMTimeGetSeconds(e), ok ? @"range set" : @"no range");
        [self.textView.window makeFirstResponder:self.textView];   // keep Delete / key forwarding working on the text selection
        // When the range lands on another clip, FCP changes its selection a moment later and
        // moves focus to the timeline, so Cmd-C / Delete would go to FCP. Take focus back while
        // the text selection is unchanged.
        NSTextView *tv = self.textView;
        for (NSNumber *delay in @[@0.15, @0.5, @1.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                NSWindow *w = tv.window;
                if (!w || !NSEqualRanges(tv.selectedRange, sel) || w.firstResponder == tv) return;
                if ([w.firstResponder isKindOfClass:[NSText class]]) return;   // typing in a field
                if (NSEvent.pressedMouseButtons) return;
                TLog(@"focus taken back from %@ after timeline mark", NSStringFromClass([w.firstResponder class]));
                [w makeFirstResponder:tv];
            });
        }
        return ok;
    } @catch (id ex) { TLog(@"mark timeline threw %@", ex); return NO; }
}

// Mark the selected words as the clip's range: first word's onset to last word's end.
// In timeline view the range goes on the timeline instead.
- (BOOL)sk_markSourceSelection {
    for (SKWord *w in self.words) if (!isnan(w.tlStart)) return [self sk_markTimelineSelection];
    NSMutableArray<SKWord *> *hit = [NSMutableArray array];
    NSRange sel = self.textView.selectedRange;
    for (SKWord *w in self.words) if (!w.pause && w.sourceClip && NSIntersectionRange(sel, w.range).length) [hit addObject:w];
    if (hit.count == 0) return NO;
    for (SKWord *w in hit) if (w.sourceClip != hit.firstObject.sourceClip) { TLog(@"selection spans clips; not marking"); NSBeep(); return NO; }
    SKWord *a = hit.firstObject, *b = hit.lastObject;
    CMTime s = SKClipTime(a, a.srcStart, -1), e = SKClipTime(b, b.srcEnd, 1);
    NSString *clipName = nil; @try { clipName = [a.sourceClip valueForKey:@"displayName"]; } @catch (id x) {}
    TLog(@"mark source '%@'…'%@' media %.3f–%.3f in '%@' (%@ %p)", a.text, b.text, a.srcStart, b.srcEnd, clipName, [a.sourceClip class], a.sourceClip);
    @try {   // v100: never let an FCP exception from the browser calls reach its run loop (it aborts)
        self.sourceMarked = SKRevealInBrowser(a.sourceClip, CMTimeRangeFromTimeToTime(s, e), s, a.clipFrame);
    } @catch (NSException *ex) {
        TLog(@"mark source threw %@: %@", ex.name, ex.reason);
        self.sourceMarked = NO;
    }
    [self sk_updateSourceButtons];
    return self.sourceMarked;
}

- (void)sk_updateSourceButtons {
    BOOL source = NO;
    for (SKWord *w in self.words) if (w.sourceClip) { source = YES; break; }
    for (NSButton *b in self.sourceButtons) b.enabled = source && self.sourceMarked;
}

// Append / Insert / Overwrite / Connect the marked range, as FCP's E / W / D / Q do.
- (BOOL)sk_editSource:(NSString *)kind {
    NSDictionary *actions = @{@"append": @"appendWithSelectedMedia:", @"insert": @"insertWithSelectedMedia:",
                              @"overwrite": @"overwriteWithSelectedMedia:", @"connect": @"anchorWithSelectedMedia:"};
    NSString *action = actions[kind];
    if (!action || !self.sourceMarked) { NSBeep(); return NO; }
    if (self.textView.selectedRange.length) [self sk_markSourceSelection];   // re-assert the range in case the browser selection moved on
    TLog(@"source edit: %@", action);
    SKTimelineAction(action);
    return YES;
}
- (void)sk_sourceButton:(NSButton *)sender { [self sk_editSource:sender.identifier]; }

#pragma mark Export and captions

static NSString *SKTimecode(double t) {
    CMTime fd = SKFrameDuration();
    int fps = MAX(1, (int)llround((double)fd.timescale / fd.value));
    int64_t frames = (int64_t)llround(t * fd.timescale / fd.value);
    return [NSString stringWithFormat:@"%02lld:%02lld:%02lld:%02lld", frames / fps / 3600, frames / fps / 60 % 60, frames / fps % 60, frames % fps];
}

static NSString *SKSRTTime(double t) {
    int64_t ms = (int64_t)llround(t * 1000);
    return [NSString stringWithFormat:@"%02lld:%02lld:%02lld,%03lld", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000];
}

// Timeline seconds as timecode. Drop-frame projects (29.97/59.94) count in drop frame and
// use ';' like Premiere; everything else is non-drop with ':'.
// Times round to the nearest frame, so a segment's end and the next block's start (the same
// instant) always print the same timecode and blocks never overlap.
static NSString *SKTimecodeDF(double t) {
    CMTime fd = SKFrameDuration();
    int64_t frames = (int64_t)llround(t * fd.timescale / fd.value);
    int fps = MAX(1, (int)llround((double)fd.timescale / fd.value));
    BOOL drop = NO;
    @try {
        id seq = ((id(*)(id,SEL))objc_msgSend)(SKTimelineModule(), @selector(sequence));
        SEL dfSel = NSSelectorFromString(@"timecodeDisplayDropFrame");
        drop = [seq respondsToSelector:dfSel] && ((long(*)(id,SEL))objc_msgSend)(seq, dfSel) != 0 && (fps == 30 || fps == 60) && fd.timescale % fd.value != 0;
    } @catch (id e) {}
    if (drop) {   // standard drop-frame renumbering: skip 2 (or 4) frame numbers each minute except every tenth
        int64_t d = fps == 60 ? 4 : 2, per10 = fps * 600 - d * 9, perMin = fps * 60 - d;
        int64_t tens = frames / per10, rem = frames % per10;
        frames += d * 9 * tens + (rem > d ? d * ((rem - d) / perMin) : 0);
    }
    NSString *sep = drop ? @";" : @":";
    return [NSString stringWithFormat:@"%02lld%@%02lld%@%02lld%@%02lld", frames / fps / 3600, sep, frames / fps / 60 % 60, sep, frames / fps % 60, sep, frames % fps];
}

// Premiere Pro's transcript text format: one block per speech segment —
//   00;00;02;15 - 00;00;04;24
//   Speaker Name
//   Text of the segment.
//   (blank line)
// Segments break at phrase boundaries, speaker changes and pauses; each pause item becomes
// an empty block (blank speaker and text lines), as Premiere writes silences.
- (NSString *)sk_exportPremiere {
    NSMutableString *out = [NSMutableString string];
    NSMutableArray<SKWord *> *seg = [NSMutableArray array];
    void (^flush)(void) = ^{
        if (seg.count == 0) return;
        SKWord *a = seg.firstObject, *b = seg.lastObject;
        double s = isnan(a.tlStart) ? a.srcStart + a.clipShift : a.tlStart, e = isnan(b.tlEnd) ? b.srcEnd + b.clipShift : b.tlEnd;
        [out appendFormat:@"%@ - %@\n%@\n%@\n\n", SKTimecodeDF(s), SKTimecodeDF(e), a.speaker ?: @"Unknown",
            [[seg valueForKey:@"text"] componentsJoinedByString:@" "]];
        [seg removeAllObjects];
    };
    for (SKWord *w in self.words) {
        if (w.pause) {
            flush();
            [out appendFormat:@"%@ - %@\n\n\n\n", SKTimecodeDF(w.tlStart), SKTimecodeDF(w.tlEnd)];
            continue;
        }
        if (w.text.length == 0) continue;
        if (seg.count && (w.paragraphStart || ![w.speaker ?: @"" isEqualToString:seg.lastObject.speaker ?: @""])) flush();
        [seg addObject:w];
    }
    flush();
    return out;
}

// One block per speaker turn —
//   Title
//   (blank line)
//   00:00:05.880 — 00:00:20.760 · Speaker Name
//   Everything that speaker says until the next speaker (or a long silence).
//   (blank line) next paragraph of the same turn, after a cut or a pause
//   (two blank lines)
// A new block starts at a speaker change or a silence of 4 s or more; inside a block a new
// paragraph starts at a cut (the source jumps or the media file changes) or a 1.5 s silence,
// when the previous word ends a sentence.
static NSString *SKClockMS(double t) {
    int64_t ms = (int64_t)llround(MAX(0, t) * 1000);
    return [NSString stringWithFormat:@"%02lld:%02lld:%02lld.%03lld", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000];
}
- (NSString *)sk_exportSpeakerBlocks {
    NSMutableString *out = [NSMutableString string];
    SKWord *firstWord = nil; NSMutableSet *sources = [NSMutableSet set]; BOOL anyNested = NO;
    for (SKWord *w in self.words) if (!w.pause && w.text.length) { if (!firstWord) firstWord = w; anyNested |= w.nested; [sources addObject:w.sourceKey]; }
    NSString *title = self.timelineName.length ? self.timelineName : firstWord.nested ? firstWord.sourceName
        : [[self.mediaPaths.firstObject lastPathComponent] stringByDeletingPathExtension];
    if (title.length) [out appendFormat:@"%@\n\n", title];
    // Source view with several clips: each file's times start at 0, so each file gets its own
    // name line and blocks never run across files.
    BOOL multiFile = !self.timelineName.length && (anyNested ? sources.count : self.mediaPaths.count) > 1;
    if (multiFile) [out setString:@""];
    if (multiFile && firstWord.sourceName.length) [out appendFormat:@"%@\n\n", firstWord.sourceName];
    NSMutableArray<NSString *> *paras = [NSMutableArray array];
    NSMutableArray<NSString *> *para = [NSMutableArray array];
    __block double bStart = NAN, bEnd = NAN;
    __block NSString *bSpeaker = nil;
    __block NSUInteger blocks = 0;
    void (^endPara)(void) = ^{ if (para.count) [paras addObject:[para componentsJoinedByString:@" "]]; [para removeAllObjects]; };
    void (^endBlock)(void) = ^{
        endPara();
        if (paras.count) {
            [out appendFormat:@"%@ — %@ · %@\n%@\n\n\n", SKClockMS(bStart), SKClockMS(bEnd), bSpeaker ?: @"Unknown",
                [paras componentsJoinedByString:@"\n\n"]];
            blocks++;
        }
        [paras removeAllObjects];
    };
    SKWord *prev = nil;
    for (SKWord *w in self.words) {
        if (w.pause || w.text.length == 0) continue;
        BOOL tl = !isnan(w.tlStart);
        double s = tl ? w.tlStart : w.srcStart + w.clipShift, e = tl ? w.tlEnd : w.srcEnd + w.clipShift;
        if (prev) {
            double ps = tl && !isnan(prev.tlStart) ? prev.tlStart : prev.srcStart + prev.clipShift, pe = tl && !isnan(prev.tlEnd) ? prev.tlEnd : prev.srcEnd + prev.clipShift;
            double gap = s - pe;
            BOOL cut = ![w.mediaPath ?: @"" isEqualToString:prev.mediaPath ?: @""]
                || ((tl || w.nested) && fabs((w.srcStart - prev.srcStart) - (s - ps)) > 0.5);
            // (Not on a file change in timeline view: a synchronized clip holds several mics of one person.)
            BOOL newFile = !tl && ![w.sourceKey isEqualToString:prev.sourceKey];
            if (newFile || ![w.speaker ?: @"" isEqualToString:bSpeaker ?: @""] || gap >= 4.0) endBlock();
            if (newFile) [out appendFormat:@"%@\n\n", w.sourceName];
            else if (cut || gap >= 1.5) {   // only between sentences: cuts that drop an um mid-sentence don't split it
                unichar last = prev.text.length ? [prev.text characterAtIndex:prev.text.length - 1] : 0;
                if (last == '.' || last == '?' || last == '!' || last == '"' || last == 0x201D) endPara();
            }
        }
        if (para.count == 0 && paras.count == 0) { bStart = s; bSpeaker = w.speaker; }
        bEnd = e;
        [para addObject:w.text];
        prev = w;
    }
    endBlock();
    TLog(@"export speaker blocks: %lu blocks", (unsigned long)blocks);
    return blocks ? out : @"";
}

// The transcript as plain text, one paragraph per phrase, with "Name:" when speakers are
// known and "[timecode]" when asked. Follows what the tab shows: corrections, and the speaker
// filter if one is on. Pause markers are left out.
- (NSString *)sk_exportTextWithTimecodes:(BOOL)timecodes {
    NSMutableString *out = [NSMutableString string];
    __block NSMutableString *para = nil;
    NSString *lastSpeaker = nil;
    BOOL anySpeaker = NO;
    for (SKWord *w in self.words) if (w.speaker) { anySpeaker = YES; break; }
    void (^flush)(void) = ^{ if (para.length) [out appendFormat:@"%@\n\n", para]; };
    for (SKWord *w in self.words) {
        if (w.pause) continue;
        if (!para || w.paragraphStart || (w.speaker && ![w.speaker isEqualToString:lastSpeaker])) {
            flush();
            para = [NSMutableString string];
            double t = isnan(w.tlStart) ? w.srcStart + w.clipShift : w.tlStart;
            if (timecodes) [para appendFormat:@"[%@] ", SKTimecode(t)];
            if (anySpeaker) [para appendFormat:@"%@: ", w.speaker ?: @"Unknown"];
            lastSpeaker = w.speaker;
        } else [para appendString:@" "];
        [para appendString:w.text];
    }
    flush();
    return out;
}

// Caption cues from the timeline transcript (all speakers, corrected text). A cue breaks at a
// pause, a speaker change, sentence ends once it has some length, ~84 characters or 6 seconds,
// and is wrapped onto two lines past 42 characters. Times are frame-aligned so FCP accepts
// them without retiming.
- (NSArray<NSDictionary *> *)sk_captionCues {
    NSMutableArray *cues = [NSMutableArray array];
    NSMutableArray<SKWord *> *cur = [NSMutableArray array];
    void (^flush)(void) = ^{
        if (cur.count == 0) return;
        NSString *text = [[cur valueForKey:@"text"] componentsJoinedByString:@" "];
        if (text.length > 42) {   // two lines, split at the space nearest the middle
            NSUInteger mid = text.length / 2, best = NSNotFound;
            for (NSUInteger i = 0; i < text.length; i++)
                if ([text characterAtIndex:i] == ' ' && (best == NSNotFound || labs((long)i - (long)mid) < labs((long)best - (long)mid))) best = i;
            if (best != NSNotFound) text = [NSString stringWithFormat:@"%@\n%@", [text substringToIndex:best], [text substringFromIndex:best + 1]];
        }
        [cues addObject:@{@"start": @(cur.firstObject.tlStart), @"end": @(cur.lastObject.tlEnd), @"text": text}];
        [cur removeAllObjects];
    };
    NSString *lastSpeaker = nil;
    for (SKWord *w in self.allItems) {
        if (w.pause) { flush(); continue; }
        if (isnan(w.tlStart) || w.text.length == 0) continue;
        if (w.filler) continue;   // um/uh stay out of captions
        if (w.speaker && lastSpeaker && ![w.speaker isEqualToString:lastSpeaker]) flush();
        lastSpeaker = w.speaker ?: lastSpeaker;
        NSUInteger len = 0; for (SKWord *c in cur) len += c.text.length + 1;
        if (cur.count && (len + w.text.length > 84 || w.tlEnd - cur.firstObject.tlStart > 6.0)) flush();
        [cur addObject:w];
        unichar last = [w.text characterAtIndex:w.text.length - 1];
        if ((last == '.' || last == '?' || last == '!') && len + w.text.length >= 20) flush();
    }
    flush();
    // Hold each cue at least a second (without running into the next), then snap to frames.
    double frame = CMTimeGetSeconds(SKFrameDuration());
    NSMutableArray *snapped = [NSMutableArray array];
    for (NSUInteger i = 0; i < cues.count; i++) {
        double s = [cues[i][@"start"] doubleValue], e = [cues[i][@"end"] doubleValue];
        double limit = i + 1 < cues.count ? [cues[i + 1][@"start"] doubleValue] : e + 1.0;
        e = MIN(MAX(e, s + 1.0), limit);
        s = CMTimeGetSeconds(SKFrameTime(s, -1)); e = CMTimeGetSeconds(SKFrameTime(e, -1));
        if (e - s < frame) e = s + frame;
        [snapped addObject:@{@"start": @(s), @"end": @(e), @"text": cues[i][@"text"]}];
    }
    return snapped;
}

- (NSString *)sk_srt {
    NSMutableString *srt = [NSMutableString string];
    NSArray *cues = [self sk_captionCues];
    for (NSUInteger i = 0; i < cues.count; i++)
        [srt appendFormat:@"%lu\n%@ --> %@\n%@\n\n", (unsigned long)i + 1, SKSRTTime([cues[i][@"start"] doubleValue]), SKSRTTime([cues[i][@"end"] doubleValue]), cues[i][@"text"]];
    return srt;
}

// kind: 0 text, 1 text with timecodes, 2 SRT, 3 Premiere-style transcript, 4 speaker blocks. Writes to `path`,
// or asks with a save panel.
- (BOOL)sk_export:(NSInteger)kind toPath:(NSString *)path {
    if (kind == 1) kind = 3;   // "with timecodes" is the Premiere-style layout
    NSString *body = kind == 4 ? [self sk_exportSpeakerBlocks] : kind == 3 ? [self sk_exportPremiere] : kind == 2 ? [self sk_srt] : [self sk_exportTextWithTimecodes:NO];
    if (body.length == 0) {   // e.g. FCP is still transcribing: don't write an empty file
        TLog(@"export kind=%ld skipped: no transcript yet", (long)kind);
        NSBeep();
        return NO;
    }
    if (!path) {
        NSSavePanel *panel = [NSSavePanel savePanel];
        NSString *base = self.timelineName.length ? [self.timelineName stringByAppendingString:@"_transcript"]
            : [[[self.mediaPaths.firstObject lastPathComponent] stringByDeletingPathExtension] ?: @"Transcript" stringByAppendingString:@" transcript"];
        base = [base stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
        panel.nameFieldStringValue = [base stringByAppendingPathExtension:kind == 2 ? @"srt" : @"txt"];
        if ([panel runModal] != NSModalResponseOK) return NO;
        path = panel.URL.path;
    }
    NSError *err = nil;
    BOOL ok = [body writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err];
    TLog(@"export kind=%ld -> %@ (%lu chars) ok=%d %@", (long)kind, path, (unsigned long)body.length, ok, err ?: @"");
    return ok;
}
- (void)sk_exportMenu:(NSMenuItem *)item { if (![self sk_export:item.tag toPath:nil]) TLog(@"export cancelled or failed"); }

// Native captions: write the cues as an SRT file and run FCP's own File > Import > Closed
// Captions with it. The import's open panel is answered by SKOpenPanel* hooks below (it never
// appears), so FCP parses, places and adds the captions itself, as one undoable step.
static NSURL *gPendingCaptionURL;
// MANUAL.html sits next to the dylib (install.sh puts it there).
- (void)sk_openManual:(id)sender {
    @try {
        Dl_info info; NSString *dir = nil;
        if (dladdr((const void *)SKAlignWordsWithCTC, &info) && info.dli_fname) dir = [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
        if (!dir.length) dir = [@"~/Library/Application Support/SpliceKit/plugins/com.innerparakeet.transcript-tab" stringByExpandingTildeInPath];
        NSString *path = [dir stringByAppendingPathComponent:@"MANUAL.html"];
        if (![NSFileManager.defaultManager isReadableFileAtPath:path]) { TLog(@"manual not found at %@", path); NSBeep(); return; }
        TLog(@"opening manual %@", path);
        [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:path]];
    } @catch (NSException *e) { TLog(@"openManual threw %@", e.reason); }
}

- (BOOL)sk_createCaptions:(id)sender {
    NSString *srt = [self sk_srt];
    if (srt.length == 0) { NSBeep(); return NO; }
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"SpliceKit Transcript Captions.srt"];
    [srt writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    gPendingCaptionURL = [NSURL fileURLWithPath:path];
    TLog(@"create captions: %lu cue(s) via %@", (unsigned long)[self sk_captionCues].count, path);
    SKTimelineAction(@"importCaptions:");
    // FCP may open the panel a beat later; stop answering for it after a few seconds.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ gPendingCaptionURL = nil; });
    return YES;
}

#pragma mark Find, replace and word correction
// Corrections only change what the transcript says; the media is untouched. They are stored
// per media file next to the speaker data, keyed by the word's source start time, so they
// survive re-renders and restarts. An empty correction hides a word (used when a replacement
// merges several words into one, e.g. "sound bite" -> "soundbite").

static NSString *SKCorrectionKey(SKWord *w) { return [NSString stringWithFormat:@"%.3f", w.origStart]; }

static NSMutableDictionary *SKCorrections(NSString *path, BOOL create) {
    NSMutableDictionary *entry = SKSpeakerEntry(path, create);
    if (!entry) return nil;
    if (![entry[@"corrections"] isKindOfClass:[NSMutableDictionary class]]) {
        if (!create && !entry[@"corrections"]) return nil;
        entry[@"corrections"] = [entry[@"corrections"] mutableCopy] ?: [NSMutableDictionary dictionary];
    }
    return entry[@"corrections"];
}

// Record new text for a word (nil or the original text reverts it). Caller saves and refreshes.
- (void)sk_setText:(NSString *)text forWord:(SKWord *)w {
    if (w.pause || !w.mediaPath) return;
    NSMutableDictionary *c = SKCorrections(w.mediaPath, YES);
    if (!text || [text isEqualToString:w.original]) [c removeObjectForKey:SKCorrectionKey(w)];
    else c[SKCorrectionKey(w)] = text;
}

- (void)sk_commitCorrections { SKSaveSpeakers(); [self sk_refresh]; }

// Inline editor: a text field laid over the word. Return commits, Tab commits and moves to the
// next word, Escape cancels. An empty field reverts the word to FCP's original text.
- (void)sk_beginEditingWord:(SKWord *)w {
    [self sk_endEditing:NO];
    if (!w || w.pause || w.range.location == NSNotFound) return;
    NSLayoutManager *lm = self.textView.layoutManager;
    NSRect rect = [lm boundingRectForGlyphRange:[lm glyphRangeForCharacterRange:w.range actualCharacterRange:NULL] inTextContainer:self.textView.textContainer];
    rect = NSOffsetRect(rect, self.textView.textContainerOrigin.x, self.textView.textContainerOrigin.y);
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(NSMinX(rect) - 3, NSMinY(rect) - 2, MAX(NSWidth(rect) + 60, 90), NSHeight(rect) + 4)];
    field.font = [NSFont systemFontOfSize:SKPt(13)];
    field.stringValue = w.text;
    field.placeholderString = w.original;
    field.delegate = self;
    field.focusRingType = NSFocusRingTypeExterior;
    [self.textView addSubview:field];
    self.editField = field; self.editingWord = w;
    [self.textView.window makeFirstResponder:field];
    [field.currentEditor selectAll:nil];
    TLog(@"editing word '%@' (original '%@')", w.text, w.original);
}

- (NSString *)sk_speakerLabelAtIndex:(NSUInteger)idx {
    for (NSArray *l in self.labelRanges) if (NSLocationInRange(idx, [l[0] rangeValue])) return l[1];
    return nil;
}

// Double-click on a speaker label: edit the name in place; Return renames that speaker everywhere.
- (void)sk_beginEditingSpeakerAtIndex:(NSUInteger)idx {
    [self sk_endEditing:NO];
    NSRange range = NSMakeRange(NSNotFound, 0); NSString *name = nil;
    for (NSArray *l in self.labelRanges) if (NSLocationInRange(idx, [l[0] rangeValue])) { range = [l[0] rangeValue]; name = l[1]; break; }
    if (!name) return;
    NSLayoutManager *lm = self.textView.layoutManager;
    NSRect rect = [lm boundingRectForGlyphRange:[lm glyphRangeForCharacterRange:range actualCharacterRange:NULL] inTextContainer:self.textView.textContainer];
    rect = NSOffsetRect(rect, self.textView.textContainerOrigin.x, self.textView.textContainerOrigin.y);
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(NSMinX(rect) - 3, NSMinY(rect) - 3, MAX(NSWidth(rect) + 80, 140), NSHeight(rect) + 6)];
    field.font = [NSFont boldSystemFontOfSize:SKPt(11)];
    field.stringValue = name;
    field.placeholderString = name;
    field.toolTip = @"Return renames this speaker everywhere; Escape cancels";
    field.delegate = self;
    field.focusRingType = NSFocusRingTypeExterior;
    [self.textView addSubview:field];
    self.editField = field; self.editingSpeaker = name;
    [self.textView.window makeFirstResponder:field];
    [field.currentEditor selectAll:nil];
    TLog(@"editing speaker '%@'", name);
}

- (void)sk_endEditing:(BOOL)commit {
    NSTextField *field = self.editField; SKWord *w = self.editingWord;
    NSString *speaker = self.editingSpeaker;
    if (!field) return;
    self.editField = nil; self.editingWord = nil; self.editingSpeaker = nil;
    NSString *text = [field.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [field removeFromSuperview];
    [self.textView.window makeFirstResponder:self.textView];
    if (speaker) {
        if (commit && text.length && ![text isEqualToString:speaker]) [self sk_renameSpeaker:speaker to:text];
        return;
    }
    if (!commit || [text isEqualToString:w.text]) return;
    TLog(@"correct '%@' -> '%@'", w.text, text.length ? text : w.original);
    [self sk_setText:(text.length ? text : nil) forWord:w];
    [self sk_commitCorrections];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)tv doCommandBySelector:(SEL)cmd {
    if (control == self.editField) {
        if (cmd == @selector(cancelOperation:)) { [self sk_endEditing:NO]; return YES; }
        if (cmd == @selector(insertNewline:)) { [self sk_endEditing:YES]; return YES; }
        if (cmd == @selector(insertTab:) && self.editingSpeaker) { [self sk_endEditing:YES]; return YES; }
        if (cmd == @selector(insertTab:)) {
            double after = self.editingWord.srcStart; NSString *path = self.editingWord.mediaPath;
            [self sk_endEditing:YES];
            // Re-find the following word after the refresh (the SKWord objects were rebuilt).
            for (SKWord *w in self.words)
                if (!w.pause && [w.mediaPath isEqualToString:path] && w.srcStart > after + 1e-4) { [self sk_beginEditingWord:w]; break; }
            return YES;
        }
    }
    if (control == self.searchField && cmd == @selector(insertNewline:)) { [self sk_findStep:+1]; return YES; }
    if (control == self.replaceField && cmd == @selector(insertNewline:)) { [self sk_replaceAll:NO]; return YES; }
    return NO;
}

- (void)controlTextDidChange:(NSNotification *)n {
    if (n.object == self.searchField) { self.findIndex = 0; [self sk_updateFind:YES]; }
}

- (void)controlTextDidEndEditing:(NSNotification *)n {
    // Clicking away from the inline editor keeps what was typed.
    if (n.object == self.editField && self.editField) [self sk_endEditing:YES];
}

// Matches for the search text, restricted to the transcript words (not timestamps, speaker
// labels or pause markers). A match may span several words.
- (void)sk_updateFind:(BOOL)reveal {
    NSLayoutManager *lm = self.textView.layoutManager;
    NSString *text = self.textView.string;
    [lm removeTemporaryAttribute:NSBackgroundColorAttributeName forCharacterRange:NSMakeRange(0, text.length)];
    NSString *q = self.searchField.stringValue;
    NSMutableArray<NSValue *> *matches = [NSMutableArray array];
    if (q.length) {
        NSMutableIndexSet *wordChars = [NSMutableIndexSet indexSet];
        SKWord *prev = nil;
        for (SKWord *w in self.words) {
            if (w.pause || w.range.location == NSNotFound) { prev = nil; continue; }
            if (prev && w.range.location == NSMaxRange(prev.range) + 1) [wordChars addIndex:NSMaxRange(prev.range)];   // the space between
            [wordChars addIndexesInRange:w.range];
            prev = w;
        }
        NSRange search = NSMakeRange(0, text.length);
        while (search.length) {
            NSRange r = [text rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch range:search];
            if (r.location == NSNotFound) break;
            if ([wordChars containsIndexesInRange:r]) [matches addObject:[NSValue valueWithRange:r]];
            search = NSMakeRange(NSMaxRange(r), text.length - NSMaxRange(r));
        }
    }
    self.findMatches = matches;
    if (self.findIndex >= (NSInteger)matches.count) self.findIndex = matches.count ? matches.count - 1 : 0;
    NSColor *all = [[NSColor systemYellowColor] colorWithAlphaComponent:0.35], *cur = [[NSColor systemOrangeColor] colorWithAlphaComponent:0.7];
    for (NSUInteger i = 0; i < matches.count; i++)
        [lm addTemporaryAttribute:NSBackgroundColorAttributeName value:(i == (NSUInteger)self.findIndex ? cur : all) forCharacterRange:matches[i].rangeValue];
    self.findCount.stringValue = q.length == 0 ? @"" : matches.count == 0 ? @"No matches" : [NSString stringWithFormat:@"%ld of %lu", (long)self.findIndex + 1, (unsigned long)matches.count];
    BOOL any = matches.count > 0;
    self.prevButton.enabled = self.nextButton.enabled = self.replaceButton.enabled = self.replaceAllButton.enabled = any;
    if (reveal && any) [self sk_revealMatch];
}

// Scroll to the current match and park the playhead on its first word.
- (void)sk_revealMatch {
    if (self.findMatches.count == 0) return;
    NSRange r = self.findMatches[self.findIndex].rangeValue;
    [self.textView scrollRangeToVisible:r];
    for (SKWord *w in self.words)
        if (!w.pause && NSIntersectionRange(w.range, r).length && !isnan(w.tlStart)) { SKSeek(w.tlStart); break; }
}

- (void)sk_findStep:(NSInteger)delta {
    NSInteger n = self.findMatches.count;
    if (n == 0) { NSBeep(); return; }
    self.findIndex = ((self.findIndex + delta) % n + n) % n;
    [self sk_updateFind:NO];
    [self sk_revealMatch];
}
- (void)sk_findPrev:(id)sender { [self sk_findStep:-1]; }
- (void)sk_findNext:(id)sender { [self sk_findStep:+1]; }

// Replace the current match (all=NO) or every match. Matches are applied from the end so the
// earlier ones' offsets stay valid; a match spanning words puts the result in the first word
// and hides the rest.
- (NSUInteger)sk_replaceAll:(BOOL)all {
    if (self.findMatches.count == 0) { NSBeep(); return 0; }
    NSString *repl = self.replaceField.stringValue;
    NSArray *targets = all ? self.findMatches : @[self.findMatches[self.findIndex]];
    NSMapTable<SKWord *, NSString *> *working = [NSMapTable strongToStrongObjectsMapTable];
    for (NSValue *v in targets.reverseObjectEnumerator) {
        NSRange r = v.rangeValue;
        NSMutableArray<SKWord *> *hit = [NSMutableArray array];
        for (SKWord *w in self.words) if (!w.pause && NSIntersectionRange(w.range, r).length) [hit addObject:w];
        if (hit.count == 0) continue;
        SKWord *first = hit.firstObject, *last = hit.lastObject;
        NSString *firstText = [working objectForKey:first] ?: first.text, *lastText = [working objectForKey:last] ?: last.text;
        NSUInteger pre = r.location - first.range.location, post = NSMaxRange(r) - last.range.location;
        NSString *merged = [NSString stringWithFormat:@"%@%@%@", [firstText substringToIndex:MIN(pre, firstText.length)], repl,
                            post < lastText.length ? [lastText substringFromIndex:post] : @""];
        [working setObject:merged forKey:first];
        for (NSUInteger k = 1; k < hit.count; k++) [working setObject:@"" forKey:hit[k]];
    }
    NSUInteger n = 0;
    for (SKWord *w in working) {
        NSString *t = [working objectForKey:w];
        // A word replaced down to nothing on its own reverts rather than vanishing.
        [self sk_setText:(t.length || w != [self.words firstObject] ? t : nil) forWord:w]; n++;
    }
    TLog(@"replace %@ '%@' -> '%@': %lu match(es), %lu word(s) changed", all ? @"all" : @"one", self.searchField.stringValue, repl, (unsigned long)targets.count, (unsigned long)n);
    [self sk_commitCorrections];
    return targets.count;
}
- (void)sk_replaceOneClicked:(id)sender { [self sk_replaceAll:NO]; }
- (void)sk_replaceAllClicked:(id)sender { [self sk_replaceAll:YES]; }
- (void)sk_focusSearch {
    if ([SKCollapsedSections() containsObject:@"find"]) [self sk_toggleSection:@"find"];
    [self.textView.window makeFirstResponder:self.searchField];
}

#pragma mark Select and delete

// Timeline items (words and pauses) touched by the current text selection, in order.
- (NSArray<SKWord *> *)sk_selectedWords {
    NSRange sel = self.textView.selectedRange;
    NSMutableArray *hit = [NSMutableArray array];
    if (sel.length == 0) return hit;
    for (SKWord *w in self.words)
        if (!isnan(w.tlStart) && NSIntersectionRange(sel, w.range).length > 0) [hit addObject:w];
    return hit;
}

- (void)sk_snapSelectionToWords {
    NSArray<SKWord *> *hit = [self sk_selectedWords];
    if (hit.count == 0) return;
    NSUInteger start = hit.firstObject.range.location;
    // A drag that starts on a speaker name keeps the name selected (so Copy includes it).
    NSRange sel = self.textView.selectedRange;
    for (NSArray *l in self.labelRanges) {
        NSRange r = [l[0] rangeValue];
        if (r.location < start && NSIntersectionRange(r, sel).length) { start = r.location; break; }
    }
    self.textView.selectedRange = NSMakeRange(start, NSMaxRange(hit.lastObject.range) - start);
}

// Frame-aligned timeline range that removes the consecutive items first…last.
//  - A word is cut from the frame containing its onset up to the frame before the next word
//    begins, or to its own end when a pause item (or the end of the timeline) follows.
//  - A pause at either edge of the run keeps kPausePad of air on that side, so removing
//    pauses tightens the edit without butting words together.
static const double kPausePad = 0.1;
- (CMTimeRange)sk_cutRangeFrom:(SKWord *)first to:(SKWord *)last {
    NSUInteger i = [self.allItems indexOfObject:last];   // the full list: a filtered-out word still bounds the cut
    SKWord *next = i != NSNotFound && i + 1 < self.allItems.count ? self.allItems[i + 1] : nil;
    if (next && isnan(next.tlStart)) next = nil;
    CMTime s = first.pause ? SKFrameTime(first.tlStart + (first.tlStart > 0 ? kPausePad : 0), 1) : SKFrameTime(first.tlStart, -1);
    CMTime e;
    if (last.pause) e = SKFrameTime(last.tlEnd - (next ? kPausePad : 0), -1);
    else if (next && !next.pause) e = SKFrameTime(next.tlStart, -1);
    else e = SKFrameTime(last.tlEnd, 1);
    if (CMTimeCompare(e, s) <= 0) return kCMTimeRangeInvalid;
    return CMTimeRangeFromTimeToTime(s, e);
}

// The primary-storyline clip under a timeline time (FCP wants one alongside a range selection).
static id SKClipAtTime(double t) {
    for (id clip in SKPrimaryItems()) {
        double tlStart = 0, trim = 0, dur = 0;
        if (SKClipPlacement(clip, &tlStart, &trim, &dur) && t >= tlStart - 1e-4 && t < tlStart + dur) return clip;
    }
    return nil;
}

// Remove timeline ranges (NSValue-wrapped CMTimeRange, ascending, non-overlapping). Ripple
// delete by default; lift leaves gaps. Tries one multi-range selection so the whole batch is
// a single undo step; otherwise deletes back to front, one undo step per range.
- (BOOL)sk_cutRanges:(NSArray<NSValue *> *)ranges lift:(BOOL)lift {
    return [self sk_cutRanges:ranges lift:lift onItem:nil];
}
// `item`: the clip the range belongs to (a connected clip); nil = the primary clip under it.
- (BOOL)sk_cutRanges:(NSArray<NSValue *> *)ranges lift:(BOOL)lift onItem:(id)item {
    if (ranges.count == 0) return NO;
    NSString *deleteSel = lift ? @"shiftDelete:" : @"delete:";
    CMTimeRange firstRange; [ranges.firstObject getValue:&firstRange];
    double cutAt = CMTimeGetSeconds(firstRange.start);
    @try {
        id tl = SKTimelineModule();
        SEL selRange = NSSelectorFromString(@"_selectRange:extendRange:selectedItem:");
        SEL hasRange = NSSelectorFromString(@"timelineHasSelectedRange");
        SEL rangesSel = NSSelectorFromString(@"selectedRangesOfMedia");
        if (![tl respondsToSelector:selRange] || ![tl respondsToSelector:hasRange]) { TLog(@"range selection API missing"); return NO; }
        void (^select)(CMTimeRange, BOOL) = ^(CMTimeRange r, BOOL extend) {
            ((void(*)(id,SEL,CMTimeRange,BOOL,id))objc_msgSend)(tl, selRange, r, extend, item ?: SKClipAtTime(CMTimeGetSeconds(r.start)));
        };
        BOOL batched = NO;
        if (ranges.count > 1 && [tl respondsToSelector:rangesSel]) {
            for (NSUInteger i = 0; i < ranges.count; i++) { CMTimeRange r; [ranges[i] getValue:&r]; select(r, i > 0); }
            id selected = ((id(*)(id,SEL))objc_msgSend)(tl, rangesSel);
            NSUInteger n = [selected respondsToSelector:@selector(count)] ? [selected count] : 0;
            batched = n == ranges.count;
            TLog(@"multi-range selection: asked %lu, FCP holds %lu -> %@", (unsigned long)ranges.count, (unsigned long)n, batched ? @"one delete" : @"falling back to one delete per range");
            if (batched) SKTimelineAction(deleteSel);
            else SKTimelineAction(@"deselectAll:");
        }
        if (!batched) {
            for (NSValue *v in ranges.reverseObjectEnumerator) {   // back to front keeps earlier times valid
                CMTimeRange r; [v getValue:&r];
                select(r, NO);
                if (!((BOOL(*)(id,SEL))objc_msgSend)(tl, hasRange)) { TLog(@"could not select range at %.3f", CMTimeGetSeconds(r.start)); continue; }
                SKTimelineAction(deleteSel);
            }
        }
    } @catch (id ex) { TLog(@"delete threw %@", ex); return NO; }

    // Park the playhead on the first cut, reselect a clip so the inspector keeps this tab,
    // and give the timeline focus so Cmd-Z and Space act on it.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        // A cut at the very end leaves the playhead past the last clip, where there is nothing
        // to select; pick up the final clip from one frame earlier, then park on the cut.
        double end = 0, a = 0, b = 0, d = 0;
        for (id clip in SKPrimaryItems()) if (SKClipPlacement(clip, &a, &b, &d)) end = MAX(end, a + d);
        if (cutAt >= end - 1e-4 && end > 0) SKSeek(end - 1.5 * CMTimeGetSeconds(SKFrameDuration()));
        else SKSeek(cutAt);
        SKTimelineAction(@"selectClipAtPlayhead:");
        SKSeek(cutAt);
        SKTimelineAction(@"goToTimeline:");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [gModule sk_refresh]; });
    });
    return YES;
}

// Delete / Shift-Delete on the current text selection. With a speaker filter on, the selected
// items are not all neighbours on the timeline, so each run of neighbours becomes its own cut
// and whatever the other speakers said in between is left alone.
- (BOOL)sk_deleteSelectionLift:(BOOL)lift {
    NSArray<SKWord *> *hit = [self sk_selectedWords];
    if (hit.count == 0) return NO;
    // Connected words (v76): cut that part of the connected clip; the primary storyline doesn't move.
    id conn = nil; BOOL primaryToo = NO, severalConn = NO;
    for (SKWord *w in hit) {
        if (w.connectedClip) { if (conn && conn != w.connectedClip) severalConn = YES; conn = w.connectedClip; }
        else primaryToo = YES;
    }
    if (conn) {
        if (primaryToo || severalConn) { TLog(@"delete: selection mixes %@; select words from one clip", primaryToo ? @"primary and connected words" : @"connected clips"); return NO; }
        CMTime s = SKFrameTime(hit.firstObject.tlStart, -1), e = SKFrameTime(hit.lastObject.tlEnd, 1);
        if (CMTimeCompare(e, s) <= 0) return NO;
        CMTimeRange r = CMTimeRangeFromTimeToTime(s, e);
        TLog(@"delete %lu connected word(s) '%@'…'%@' %.3f–%.3f", (unsigned long)hit.count, hit.firstObject.text, hit.lastObject.text, CMTimeGetSeconds(s), CMTimeGetSeconds(e));
        return [self sk_cutRanges:@[[NSValue valueWithBytes:&r objCType:@encode(CMTimeRange)]] lift:lift onItem:conn];
    }
    NSMutableArray<NSValue *> *ranges = [NSMutableArray array];
    NSUInteger runStart = 0;
    for (NSUInteger k = 1; k <= hit.count; k++) {
        BOOL adjacent = k < hit.count && [self.allItems indexOfObject:hit[k]] == [self.allItems indexOfObject:hit[k - 1]] + 1;
        if (adjacent) continue;
        CMTimeRange r = [self sk_cutRangeFrom:hit[runStart] to:hit[k - 1]];
        if (CMTIMERANGE_IS_VALID(r)) {
            CMTimeRange prev; if (ranges.count) [ranges.lastObject getValue:&prev];
            if (ranges.count && CMTimeCompare(r.start, CMTimeRangeGetEnd(prev)) <= 0) {   // touching: merge
                r = CMTimeRangeFromTimeToTime(prev.start, CMTimeRangeGetEnd(r));
                [ranges removeLastObject];
            }
            [ranges addObject:[NSValue valueWithBytes:&r objCType:@encode(CMTimeRange)]];
        }
        runStart = k;
    }
    double total = 0;
    for (NSValue *v in ranges) { CMTimeRange r; [v getValue:&r]; total += CMTimeGetSeconds(r.duration); }
    TLog(@"delete %lu item(s) '%@'…'%@' in %lu range(s), %.3fs, lift=%d", (unsigned long)hit.count,
         [self.textView.string substringWithRange:hit.firstObject.range], [self.textView.string substringWithRange:hit.lastObject.range],
         (unsigned long)ranges.count, total, lift);
    return [self sk_cutRanges:ranges lift:lift];
}

// Bulk removal: every filler word, or every pause item currently shown.
- (BOOL)sk_deleteAllFillers:(BOOL)fillers {
    NSMutableArray<NSValue *> *ranges = [NSMutableArray array];
    CMTimeRange prev = kCMTimeRangeInvalid;
    double total = 0;
    for (SKWord *w in self.words) {
        if (isnan(w.tlStart) || w.connectedClip || (fillers ? !w.filler : !w.pause)) continue;   // primary storyline only
        CMTimeRange r = [self sk_cutRangeFrom:w to:w];
        if (!CMTIMERANGE_IS_VALID(r)) {
            NSUInteger i = [self.allItems indexOfObject:w];
            SKWord *nx = i + 1 < self.allItems.count ? self.allItems[i + 1] : nil;
            TLog(@"bulk delete: skipped '%@' %.3f-%.3f (src %.3f-%.3f), next '%@' at %.3f: less than a frame", w.text, w.tlStart, w.tlEnd, w.srcStart, w.srcEnd, nx.text, nx.tlStart);
            continue;
        }
        if (CMTIMERANGE_IS_VALID(prev) && CMTimeCompare(r.start, CMTimeRangeGetEnd(prev)) <= 0) {   // touching: merge
            prev = CMTimeRangeFromTimeToTime(prev.start, CMTimeRangeGetEnd(r));
            [ranges removeLastObject];
        } else prev = r;
        [ranges addObject:[NSValue valueWithBytes:&prev objCType:@encode(CMTimeRange)]];
    }
    for (NSValue *v in ranges) { CMTimeRange r; [v getValue:&r]; total += CMTimeGetSeconds(r.duration); }
    TLog(@"bulk delete %@: %lu range(s), %.3fs", fillers ? @"fillers" : @"pauses", (unsigned long)ranges.count, total);
    return [self sk_cutRanges:ranges lift:NO];
}
- (void)sk_deleteFillersClicked:(id)sender { if (![self sk_deleteAllFillers:YES]) NSBeep(); }
- (void)sk_deletePausesClicked:(id)sender { if (![self sk_deleteAllFillers:NO]) NSBeep(); }
- (void)sk_thresholdChanged:(NSPopUpButton *)sender {
    gPauseThreshold = sender.selectedItem.tag / 10.0;
    [self sk_refresh];
}
@end

// While gPendingCaptionURL is set (only inside -sk_createCaptions:), NSOpenPanel reports that
// file as chosen and returns OK without showing. Added on NSOpenPanel only, so save panels
// and every other open panel behave as normal.
static IMP o_panelRunModal, o_panelURL, o_panelURLs, o_panelSheet;
static NSInteger h_panelRunModal(NSOpenPanel *self, SEL _cmd) {
    if (!gPendingCaptionURL) return ((NSInteger(*)(id,SEL))o_panelRunModal)(self, _cmd);
    id d = self.delegate;
    if ([d respondsToSelector:@selector(panelSelectionDidChange:)]) [d panelSelectionDidChange:self];   // lets FCP sniff format and language
    TLog(@"open panel answered with %@ (delegate %@)", gPendingCaptionURL.lastPathComponent, [d class]);
    return NSModalResponseOK;
}
static void h_panelSheet(NSOpenPanel *self, SEL _cmd, NSWindow *w, void (^handler)(NSModalResponse)) {
    if (!gPendingCaptionURL) { ((void(*)(id,SEL,id,id))o_panelSheet)(self, _cmd, w, handler); return; }
    NSModalResponse r = h_panelRunModal(self, @selector(runModal));
    if (handler) handler(r);
}
static id h_panelURL(NSOpenPanel *self, SEL _cmd) { return gPendingCaptionURL ?: ((id(*)(id,SEL))o_panelURL)(self, _cmd); }
static id h_panelURLs(NSOpenPanel *self, SEL _cmd) { return gPendingCaptionURL ? @[gPendingCaptionURL] : ((id(*)(id,SEL))o_panelURLs)(self, _cmd); }
static IMP SKOverride(Class cls, SEL sel, IMP imp) {
    Method m = class_getInstanceMethod(cls, sel);
    IMP original = method_getImplementation(m);
    if (!class_addMethod(cls, sel, imp, method_getTypeEncoding(m))) method_setImplementation(class_getInstanceMethod(cls, sel), imp);
    return original;
}

static IMP o_ids, o_image, o_alt, o_button;

// v129: with 6 or more tabs, FCP's -_finishSetCurrentItems builds only the ones on a short built-in
// list and drops the rest. A compound clip on the timeline already has 5 (Video, Color, Audio, Info,
// Share), so adding ours made both Transcript and Color vanish (titles, v79: same cause). That method
// is the list's only reader and asks for -count only for this check, so this list holds every tab but
// never reports more than 5.
@interface SKTabList : NSArray
@property (nonatomic, strong) NSArray *tabs;
@end
@implementation SKTabList
- (NSUInteger)count { return MIN(self.tabs.count, (NSUInteger)5); }
- (id)objectAtIndex:(NSUInteger)i { return [self.tabs objectAtIndex:i]; }
- (BOOL)containsObject:(id)o { return [self.tabs containsObject:o]; }
- (id)copyWithZone:(NSZone *)z { return self; }
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)st objects:(id __unsafe_unretained [])buf count:(NSUInteger)len {
    return [self.tabs countByEnumeratingWithState:st objects:buf count:len];
}
@end
// The tab bar's buttons are a fixed row of 5 from FCP's nib, and -_setupTabSelector asks for one per
// tab (-objectAtIndex:, which throws and aborts FCP past the end), so a sixth tab needs a sixth
// button: a copy of the last one. NO when that isn't possible; the caller must then stay at 5 tabs.
static BOOL SKEnsureTabButtons(id module, NSUInteger n) {
    @try {
        NSStackView *row = nil;
        unsigned int count = 0; Ivar *ivars = class_copyIvarList(objc_getClass("FFInspectorTabModule"), &count);
        for (unsigned int i = 0; i < count && !row; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id v = object_getIvar(module, ivars[i]);
            if ([v isKindOfClass:[NSStackView class]] && [[(NSStackView *)v views].lastObject isKindOfClass:[NSButton class]]) row = v;
        }
        free(ivars);
        if (!row) return NO;
        while (row.views.count < n) {
            NSUInteger before = row.views.count;
            NSButton *last = (NSButton *)row.views.lastObject;
            id target = last.target; last.target = nil;
            NSData *data = [NSKeyedArchiver archivedDataWithRootObject:last requiringSecureCoding:NO error:NULL];
            last.target = target;
            NSKeyedUnarchiver *u = data ? [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:NULL] : nil;
            u.requiresSecureCoding = NO;
            NSButton *b = [u decodeObjectForKey:NSKeyedArchiveRootObjectKey];
            if (![b isKindOfClass:[NSButton class]]) { TLog(@"tab button copy failed"); return NO; }
            b.target = target; b.action = last.action; b.tag = NSIntegerMax; b.enabled = NO; b.hidden = YES;
            NSStackViewGravity g = NSStackViewGravityCenter;
            for (NSStackViewGravity k = NSStackViewGravityTop; k <= NSStackViewGravityBottom; k++) if ([[row viewsInGravity:k] containsObject:last]) g = k;
            [row addView:b inGravity:g];
            [row setVisibilityPriority:NSStackViewVisibilityPriorityNotVisible forView:b];
            if (row.views.count <= before || row.views.lastObject != b) { TLog(@"tab button row refused a copy"); return NO; }
            TLog(@"tab button %lu added (%@, target %@, action %@)", (unsigned long)row.views.count, [b class], [target class], NSStringFromSelector(b.action));
        }
        return YES;
    } @catch (id e) { TLog(@"tab buttons threw %@", e); return NO; }
}
static BOOL h_ids(id self, SEL _cmd, id items, __autoreleasing id *outIds, __autoreleasing id *outMap) {
    BOOL r = ((BOOL(*)(id,SEL,id,__autoreleasing id*,__autoreleasing id*))o_ids)(self,_cmd,items,outIds,outMap);
    @try {
        gTabModule = self;
        NSArray *snapshot = [items isKindOfClass:[NSArray class]] ? [items copy] : nil;
        if (![snapshot isEqualToArray:gItems]) {
            NSMutableArray *desc = [NSMutableArray array];
            for (id it in snapshot) [desc addObject:[NSString stringWithFormat:@"%@ %p assets=%lu", [it class], it, (unsigned long)SKAssetsForItem(it).count]];
            TLog(@"items changed: %@", [desc componentsJoinedByString:@"; "]);
            gItems = snapshot;
            [gModule sk_requestRefresh];
        }
        if (!r || !outIds || !outMap || !*outIds || !*outMap) return r;
        NSArray *ids = [*outIds isKindOfClass:[NSOrderedSet class]] ? [(NSOrderedSet *)*outIds array] : (NSArray *)*outIds;
        if ([ids containsObject:kTabIdent]) return r;
        if ([ids containsObject:@"FFInspectorTabLibraryPropertiesIdentifier"]) return r;
        // v79: titles and other effects with their own inspector tab (Title/Text, identifier = the
        // effect class, e.g. FFMotionEffect) lose those tabs, and Color, if a tab is added here, so
        // leave the list alone for them. A title has no transcript anyway.
        for (id k in ids) if ([k isKindOfClass:[NSString class]] && ![k hasPrefix:@"FFInspectorTab"]) {
            static NSString *lastSkip; if (![k isEqual:lastSkip]) { lastSkip = k; TLog(@"no transcript tab for %@ (keeps its own tabs)", k); }
            return r;
        }
        NSMapTable *map = *outMap;
        id sample = [map objectForKey:ids.firstObject];
        id value;
        if ([sample isKindOfClass:[NSArray class]]) value = @[@"SKInspectorModuleTranscript"];
        else if ([sample isKindOfClass:[NSString class]]) value = @"SKInspectorModuleTranscript";
        else value = [SKInspectorModuleTranscript class];
        [map setObject:value forKey:kTabIdent];
        // Right after Info (before FCP's Share tab on browser clips), else at the end.
        NSMutableArray *newIds = [ids mutableCopy];
        NSUInteger infoIdx = NSNotFound;
        for (NSUInteger i = 0; i < ids.count; i++)
            if ([ids[i] isKindOfClass:[NSString class]] && [ids[i] rangeOfString:@"Info"].location != NSNotFound) infoIdx = i;
        if (infoIdx == NSNotFound) [newIds addObject:kTabIdent]; else [newIds insertObject:kTabIdent atIndex:infoIdx + 1];
        static NSString *lastOrder; NSString *order = [newIds componentsJoinedByString:@","];
        if (![order isEqual:lastOrder]) { lastOrder = order; TLog(@"tabs: %@", order); }
        if (newIds.count > 5 && !SKEnsureTabButtons(self, newIds.count)) [newIds removeObject:@"FFInspectorTabProjectSharingIdentifier"];
        if (newIds.count > 5 && !SKEnsureTabButtons(self, newIds.count)) return r;   // still too many: leave FCP's own tabs alone
        if (newIds.count > 5) { SKTabList *l = [SKTabList new]; l.tabs = [newIds copy]; *outIds = (id)l; return r; }
        *outIds = [*outIds isKindOfClass:[NSOrderedSet class]] ? (id)[NSOrderedSet orderedSetWithArray:newIds] : (id)newIds;
    } @catch (id e) { TLog(@"h_ids threw %@", e); }
    return r;
}
// FCP's own tab icons are 18×18 pt template images whose glyphs nearly fill the canvas (the Info
// circle is 18 pt across, the Video glyph about 18×14.6). SF Symbols carry their own padding, so
// render the symbol, crop to its visible pixels, and fit that into a kSKTabGlyphW × kSKTabGlyphH
// box on an 18×18 canvas, nudged kSKTabNudgeX right — measured on screen against Apple's icons
// (glyph ~15 px wide, 9 px gaps and ~24 px centre spacing like Video/Color/Audio/Info).
static const CGFloat kSKTabCanvas = 18, kSKTabGlyphW = 15, kSKTabGlyphH = 13, kSKTabNudgeX = 0.5;
static NSImage *SKTabImage(void) {
    static NSImage *cached;
    if (cached) return cached;
    NSImage *symbol = [[NSImage imageWithSystemSymbolName:@"text.quote" accessibilityDescription:@"Transcript"]
        imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:48 weight:NSFontWeightRegular]];
    NSRect full = NSMakeRect(0, 0, symbol.size.width, symbol.size.height);
    CGImageRef cg = [symbol CGImageForProposedRect:&full context:nil hints:nil];
    NSBitmapImageRep *rep = cg ? [[NSBitmapImageRep alloc] initWithCGImage:cg] : nil;
    CGImageRef cropped = NULL;
    if (rep) {   // tight bounds of non-transparent pixels
        NSInteger w = rep.pixelsWide, h = rep.pixelsHigh, minX = w, minY = h, maxX = -1, maxY = -1;
        for (NSInteger y = 0; y < h; y++) for (NSInteger x = 0; x < w; x++) {
            if ([rep colorAtX:x y:y].alphaComponent < 0.1) continue;
            minX = MIN(minX, x); maxX = MAX(maxX, x); minY = MIN(minY, y); maxY = MAX(maxY, y);
        }
        if (maxX >= minX) cropped = CGImageCreateWithImageInRect(cg, CGRectMake(minX, minY, maxX - minX + 1, maxY - minY + 1));
    }
    NSImage *glyph = cropped ? [[NSImage alloc] initWithCGImage:cropped size:NSZeroSize] : symbol;
    if (cropped) CGImageRelease(cropped);
    NSSize sz = glyph.size;
    CGFloat scale = MIN(kSKTabGlyphW / MAX(sz.width, 1), kSKTabGlyphH / MAX(sz.height, 1));
    NSSize fit = NSMakeSize(sz.width * scale, sz.height * scale);
    cached = [NSImage imageWithSize:NSMakeSize(kSKTabCanvas, kSKTabCanvas) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [glyph drawInRect:NSMakeRect((r.size.width - fit.width) / 2 + kSKTabNudgeX, (r.size.height - fit.height) / 2, fit.width, fit.height)];
        return YES;
    }];
    cached.template = YES;
    cached.accessibilityDescription = @"Transcript";
    return cached;
}
static id h_image(id self, SEL _cmd, id tab) {
    if ([tab isKindOfClass:[NSString class]] && [tab isEqualToString:kTabIdent]) return SKTabImage();
    return ((id(*)(id,SEL,id))o_image)(self,_cmd,tab);
}
// Average colour of the opaque pixels of an image (used to read FCP's selected-tab purple).
static NSColor *SKImageInkColor(NSImage *img) {
    NSRect r = NSMakeRect(0, 0, img.size.width, img.size.height);
    CGImageRef cg = [img CGImageForProposedRect:&r context:nil hints:nil];
    NSBitmapImageRep *rep = cg ? [[NSBitmapImageRep alloc] initWithCGImage:cg] : nil;
    double R = 0, G = 0, B = 0, n = 0;
    for (NSInteger y = 0; y < rep.pixelsHigh; y++) for (NSInteger x = 0; x < rep.pixelsWide; x++) {
        NSColor *c = [[rep colorAtX:x y:y] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (c.alphaComponent < 0.6) continue;
        R += c.redComponent; G += c.greenComponent; B += c.blueComponent; n++;
    }
    return n > 0 ? [NSColor colorWithSRGBRed:R / n green:G / n blue:B / n alpha:1] : nil;
}

// Selected state: FCP's own selected tab icons are tinted (purple); match the Info tab's tint.
static id h_alt(id self, SEL _cmd, id tab) {
    if (!([tab isKindOfClass:[NSString class]] && [tab isEqualToString:kTabIdent])) return ((id(*)(id,SEL,id))o_alt)(self,_cmd,tab);
    static NSImage *tinted; static NSColor *tint;
    NSImage *ref = ((id(*)(id,SEL,id))o_alt)(self,_cmd,@"FFInspectorTabInfoIdentifier");
    NSColor *c = (ref ? SKImageInkColor(ref) : nil) ?: [NSColor controlAccentColor];
    if (!tinted || ![c isEqual:tint]) {
        tint = c;
        NSImage *glyph = SKTabImage();
        tinted = [NSImage imageWithSize:glyph.size flipped:NO drawingHandler:^BOOL(NSRect r) {
            [glyph drawInRect:r];
            [c set];
            NSRectFillUsingOperation(r, NSCompositingOperationSourceAtop);
            return YES;
        }];
        tinted.template = NO;
        TLog(@"selected tab tint %@", c);
    }
    return tinted;
}
static id h_button(id self, SEL _cmd, id title, long tag) {
    return ((id(*)(id,SEL,id,long))o_button)(self,_cmd,title ?: @"Transcript",tag);
}
static IMP hook(Class c, NSString *sel, IMP n) {
    Method m = class_getInstanceMethod(c, NSSelectorFromString(sel));
    if (!m) { TLog(@"missing %@", sel); return NULL; }
    return method_setImplementation(m, n);
}
// Workaround for a SpliceKit 3.3.9 bug: after FCP is switched away from and back to (Cmd-Tab),
// the inspector loses its items and shows "Nothing to Inspect" on every tab, ours and FCP's.
// Remember what the inspector held when FCP went to the background; if it comes back empty,
// hand those same items back to the inspector.
static NSArray *gItemsAtResign;
static __weak NSResponder *gResponderAtResign;
static __weak NSWindow *gWindowAtResign;
// v53: the real cause (found with v52's caller log). When FCP goes to the background, SpliceKit's
// dual-timeline code (SpliceKit_dualTimelineSetFocusedContainer) calls
// -[PEEditorContainerModule _makeEditorActive:], which hands the editor's (empty) selection to
// PESelectionManager. The inspector container then swaps its inspector out, giving "Nothing to
// Inspect". While FCP is inactive the user can't have changed the active editor, so skip that call.
// (v52 refused the inspector's empty setCurrentItems: instead; that left the swapped-out
// inspector half torn down and permanently blank.)
static BOOL gInactive;
static IMP o_makeEditorActive;
static int gSkipLogged;
// Only SpliceKit's call is skipped: FCP itself calls _makeEditorActive: from viewDidLoad at launch,
// possibly while still in the background (v53 skipped that one too).
static BOOL SKCallerIsSpliceKit(void *ret) {
    Dl_info info;
    if (!dladdr(ret, &info) || !info.dli_fname) return NO;
    const char *base = strrchr(info.dli_fname, '/');
    return strcmp(base ? base + 1 : info.dli_fname, "SpliceKit") == 0;
}
static void h_makeEditorActive(id self, SEL _cmd, id editor) {
    if (gInactive && SKCallerIsSpliceKit(__builtin_return_address(0))) {
        TLog(@"skipped SpliceKit's _makeEditorActive: while FCP inactive");
        if (gSkipLogged++ < 1) TLog(@"caller:\n%@", [[NSThread callStackSymbols] componentsJoinedByString:@"\n"]);
        return;
    }
    ((void(*)(id,SEL,id))o_makeEditorActive)(self, _cmd, editor);
}
static void SKInstallInspectorRestore(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    Class ec = objc_getClass("PEEditorContainerModule");
    SEL mea = NSSelectorFromString(@"_makeEditorActive:");
    // `defaults write com.apple.FinalCut SKTranscriptTabNoEditorGuard -bool YES` turns this off
    // (for testing a SpliceKit build that fixes the cause upstream).
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"SKTranscriptTabNoEditorGuard"]) TLog(@"editor guard off (SKTranscriptTabNoEditorGuard)");
    else if (ec && class_getInstanceMethod(ec, mea)) o_makeEditorActive = SKOverride(ec, mea, (IMP)h_makeEditorActive);
    else TLog(@"no -[PEEditorContainerModule _makeEditorActive:]");
    [nc addObserverForName:NSApplicationWillResignActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        id tm = gTabModule;
        NSArray *cur = [tm respondsToSelector:@selector(currentItems)] ? [[tm valueForKey:@"currentItems"] copy] : nil;
        gItemsAtResign = [cur isKindOfClass:[NSArray class]] && cur.count ? cur : nil;
        gWindowAtResign = NSApp.mainWindow ?: NSApp.keyWindow;
        gResponderAtResign = gWindowAtResign.firstResponder;
        gInactive = YES;
        TLog(@"app resign: inspector held %lu item(s), focus %@", (unsigned long)gItemsAtResign.count, [gResponderAtResign class]);
    }];
    [nc addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        gInactive = NO;
        NSArray *saved = gItemsAtResign;
        if (!saved) return;
        // Give FCP a moment to finish its own reactivation work, then check.
        for (NSNumber *delay in @[@0.3, @1.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                id tm = gTabModule;
                if (!tm || ![tm respondsToSelector:@selector(setCurrentItems:)]) return;
                NSArray *cur = [tm valueForKey:@"currentItems"];
                if ([cur isKindOfClass:[NSArray class]] && cur.count) return;   // inspector is fine
                // The inspector follows the focused panel; SpliceKit leaves focus elsewhere on return.
                NSWindow *w = gWindowAtResign; NSResponder *r = gResponderAtResign;
                TLog(@"app active: inspector empty after %.1fs; focus now %@, restoring focus to %@", delay.doubleValue, [w.firstResponder class], [r class]);
                // 1. Bounce focus off and back on, so FCP re-reads the focused panel's selection.
                if (w && r) { [w makeFirstResponder:nil]; [w makeFirstResponder:r]; }
                // 2. Still empty and the browser has focus: re-select its own selection so it
                //    sends a fresh selection change (clear, then the same ranges again).
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    NSArray *now = [tm valueForKey:@"currentItems"];
                    if ([now isKindOfClass:[NSArray class]] && now.count) { TLog(@"inspector restored by refocus"); return; }
                    id fs = SKFilmstripModule();
                    NSArray *sel = SKBrowserSelection(fs);
                    SEL selSel = NSSelectorFromString(@"_selectMediaRanges:");
                    if (sel.count && [fs respondsToSelector:selSel] && [NSStringFromClass([w.firstResponder class]) hasPrefix:@"FFOrganizer"]) {
                        NSArray *keep = [sel copy];
                        ((void(*)(id,SEL,id))objc_msgSend)(fs, selSel, @[]);
                        ((void(*)(id,SEL,id))objc_msgSend)(fs, selSel, keep);
                        NSArray *after = [tm valueForKey:@"currentItems"];
                        TLog(@"reselected browser selection; inspector now %lu item(s)", (unsigned long)([after isKindOfClass:[NSArray class]] ? after.count : 0));
                    } else TLog(@"inspector still empty (focus %@)", [w.firstResponder class]);
                });
            });
        }
    }];
}

// SpliceKit's plugin loader (~/Library/Application Support/SpliceKit/plugins/<id>/plugin.json,
// "entry": {"native": "TranscriptTab.dylib"}) requires this symbol and unloads the dylib if it is
// missing, which would leave the hooks below pointing at unmapped code. All setup happens in the
// constructor, which runs when the dylib is opened, so there is nothing more to do here.
// SKTranscriptTestBrowse is installed at load (not with the module) so it can select the first
// clip even before the transcript tab exists.
static void SKInstallBrowseHook(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    // SKTranscriptTestTranscribe: click the Transcribe / Try again button.
    // SKTranscriptTestTab: "list" logs the inspector's tabs; "N" selects tab N (read-only; for benchmarking).
    [nc addObserverForName:@"SKTranscriptTestTab" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        @try {
            NSTabView *tv = [gTabModule valueForKey:@"_tabView"];
            NSString *cmd = [n.object description];
            if ([cmd isEqualToString:@"list"]) {
                for (NSUInteger i = 0; i < tv.tabViewItems.count; i++) { NSTabViewItem *it = tv.tabViewItems[i]; TLog(@"tab %lu: %@ id=%@%@", (unsigned long)i, it.label, [it.identifier class], it == tv.selectedTabViewItem ? @" (selected)" : @""); }
            } else {
                for (NSTabViewItem *it in tv.tabViewItems)   // by label ("Info"), or "transcript" for ours
                    if ([cmd isEqualToString:@"transcript"] ? (it.identifier == gModule) : [it.label isEqualToString:cmd]) { ((void(*)(id,SEL,NSUInteger))objc_msgSend)(gTabModule, NSSelectorFromString(@"selectInspectorTab:"), [tv.tabViewItems indexOfObject:it]); return; }
                TLog(@"test tab: no tab '%@'", cmd);
            }
        } @catch (id e) { TLog(@"test tab threw %@", e); }
    }];
    [nc addObserverForName:@"SKTranscriptTestTranscribe" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        TLog(@"test transcribe: button %@", gModule.transcribeButton.hidden ? @"hidden" : @"clicked");
        if (!gModule.transcribeButton.hidden) [gModule.transcribeButton performClick:nil];
    }];
    // SKTranscriptTestLanguage "fr-FR" (v104): pick that Transcript › Language item, as a click would.
    [nc addObserverForName:@"SKTranscriptTestLanguage" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        NSString *want = [n.object description];
        for (NSMenuItem *it in gModule.languagePopup.itemArray) if ([it.representedObject isEqualToString:want]) {
            [gModule.languagePopup selectItem:it];
            [gModule sk_languageChanged:gModule.languagePopup];
            TLog(@"test language: %@ (%@), %lu choices", want, it.title, (unsigned long)gModule.languagePopup.numberOfItems);
            return;
        }
        TLog(@"test language: %@ not in the list (%lu choices)", want, (unsigned long)gModule.languagePopup.numberOfItems);
    }];
    [nc addObserverForName:@"SKTranscriptTestBrowse" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        NSString *(^norm)(NSString *) = ^(NSString *x) {
            return [[[x lowercaseString] componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@""];
        };
        NSString *want = norm([n.object description]);
        NSUInteger total = 0;
        id libs = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFLibraryDocument"), NSSelectorFromString(@"copyActiveLibraries"));
        for (id lib in libs) for (id ev in [lib valueForKey:@"events"]) {
            id proj = [ev respondsToSelector:@selector(project)] ? [ev valueForKey:@"project"] : nil;
            id clips = [proj respondsToSelector:NSSelectorFromString(@"ownedClips")] ? [proj valueForKey:@"ownedClips"] : nil;
            TLog(@"browse: %@ / %@: %lu clip(s)", [lib valueForKey:@"displayName"], [proj valueForKey:@"displayName"], (unsigned long)[clips count]);
            for (id clip in clips) {
                total++;
                NSString *name = [clip respondsToSelector:NSSelectorFromString(@"displayName")] ? [clip valueForKey:@"displayName"] : nil;
                if (!name || ![norm(name) isEqualToString:want]) continue;
                CMTimeRange r = kCMTimeRangeZero; SKInvokeRange(clip, @"clippedRange", nil, &r);
                NSMutableArray *info = [NSMutableArray array];
                id retriever = ((id(*)(id,SEL))objc_msgSend)(objc_getClass("FFTranscriptRetriever"), NSSelectorFromString(@"sharedInstance"));
                for (id a in SKAssetsForItem(clip))
                    [info addObject:[NSString stringWithFormat:@"%@ stored=%d", SKMediaPath(a).lastPathComponent,
                        ((BOOL(*)(id,SEL,id))objc_msgSend)(retriever, NSSelectorFromString(@"hasTranscriptForAsset:"), a)]];
                TLog(@"browse '%@' in %@ / %@: %@ range %.3f–%.3f (%@ – %@) assets %@", name, [lib valueForKey:@"displayName"], [proj valueForKey:@"displayName"],
                     [clip class], CMTimeGetSeconds(r.start), CMTimeGetSeconds(CMTimeRangeGetEnd(r)), SKTimecodeDF(CMTimeGetSeconds(r.start)), SKTimecodeDF(CMTimeGetSeconds(CMTimeRangeGetEnd(r))), info);
                id ranged = ((id(*)(id,SEL,CMTimeRange,id))objc_msgSend)(objc_getClass("FigTimeRangeAndObject"), NSSelectorFromString(@"rangeAndObjectWithRange:andObject:"), r, clip);
                id fs = SKFilmstripModule();
                ((void(*)(id,SEL,id))objc_msgSend)(fs, NSSelectorFromString(@"_revealAndSelectMediaRanges:"), @[ranged]);
                TLog(@"browse: browser selection now %@", [SKBrowserSelection(fs) description]);
                SKTimelineAction(@"goToOrganizer:");
                return;
            }
        }
        TLog(@"browse: no clip named '%@' among %lu clip(s)", want, (unsigned long)total);
    }];
}

static void SKRefreshModule(void) { [gModule sk_refresh]; }

__attribute__((visibility("default"))) void SpliceKitPlugin_init(void *api) {
    (void)api;
    TLog(@"loaded as SpliceKit plugin");
}

__attribute__((constructor)) static void tab_init(void) {
    Class c = objc_getClass("FFInspectorTabModule");
    if (!c) { TLog(@"no FFInspectorTabModule"); return; }
    o_ids = hook(c, @"_identifiersAndClassesForItems:outTabIdentifiers:outClassesMap:", (IMP)h_ids);
    o_image = hook(c, @"imageForInspectorTab:", (IMP)h_image);
    o_alt = hook(c, @"altImageForInspectorTab:", (IMP)h_alt);
    o_button = hook(c, @"newTabSelectorButtonWithTitle:tag:", (IMP)h_button);
    Class op = [NSOpenPanel class];
    o_panelRunModal = SKOverride(op, @selector(runModal), (IMP)h_panelRunModal);
    o_panelSheet = SKOverride(op, @selector(beginSheetModalForWindow:completionHandler:), (IMP)h_panelSheet);
    o_panelURL = SKOverride(op, @selector(URL), (IMP)h_panelURL);
    o_panelURLs = SKOverride(op, @selector(URLs), (IMP)h_panelURLs);
    SKInstallInspectorRestore();
    SKInstallBrowseHook();
    TLog(@"Transcript Tab 1.5.1 loaded");
}
