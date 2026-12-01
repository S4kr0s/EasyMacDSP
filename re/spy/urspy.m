// urspy: in-process traffic logger + UI driver for dspMixFx UR44 (research tool).
// Injected via DYLD_INSERT_LIBRARIES into an ad-hoc re-signed COPY of the app.
//   URSPY_DIR  directory for traffic.log, cmd.fifo, reply.txt
#import <Cocoa/Cocoa.h>
#import <CoreMIDI/CoreMIDI.h>
#import <CoreAudio/CoreAudio.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/time.h>

#define INTERPOSE(repl, orig) \
  __attribute__((used)) static struct { const void *r; const void *o; } _ip_##orig \
  __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&repl, (const void *)(unsigned long)&orig };

static FILE *gLog; static pthread_mutex_t gMu = PTHREAD_MUTEX_INITIALIZER; static char gDir[1024];

static double now_ms(void) { struct timeval tv; gettimeofday(&tv, NULL); return tv.tv_sec * 1000.0 + tv.tv_usec / 1000.0; }
static void logline(const char *fmt, ...) {
  if (!gLog) return;
  pthread_mutex_lock(&gMu);
  fprintf(gLog, "%.1f ", now_ms());
  va_list ap; va_start(ap, fmt); vfprintf(gLog, fmt, ap); va_end(ap);
  fputc('\n', gLog); fflush(gLog);
  pthread_mutex_unlock(&gMu);
}
static void hex(char *out, size_t cap, const uint8_t *p, size_t n) {
  size_t o = 0; for (size_t i = 0; i < n && o + 3 < cap; i++) o += snprintf(out + o, cap - o, "%02x", p[i]); out[o] = 0;
}
static const char *fourcc(UInt32 v, char *b) {
  for (int i = 0; i < 4; i++) { char c = (v >> (24 - 8 * i)) & 0xff; b[i] = (c >= 32 && c < 127) ? c : '.'; } b[4] = 0; return b;
}
static void epname(MIDIObjectRef o, char *b, size_t cap) {
  CFStringRef s = NULL; b[0] = 0;
  if (o && MIDIObjectGetStringProperty(o, kMIDIPropertyName, &s) == noErr && s) { CFStringGetCString(s, b, cap, kCFStringEncodingUTF8); CFRelease(s); }
}

// ---------- MIDI ----------
static void logpkts(const char *dir, const char *who, const MIDIPacketList *pl) {
  const MIDIPacket *p = &pl->packet[0];
  for (UInt32 i = 0; i < pl->numPackets; i++) {
    char *h = malloc(p->length * 2 + 4); hex(h, p->length * 2 + 4, p->data, p->length);
    logline("MIDI %s %s len=%u %s", dir, who, p->length, h); free(h);
    p = MIDIPacketNext(p);
  }
}
static OSStatus my_MIDISend(MIDIPortRef port, MIDIEndpointRef dest, const MIDIPacketList *pl) {
  char n[128]; epname(dest, n, sizeof n); char w[160]; snprintf(w, sizeof w, "[%s#%u]", n, (unsigned)dest);
  logpkts("TX", w, pl);
  return MIDISend(port, dest, pl);
}
INTERPOSE(my_MIDISend, MIDISend)

static OSStatus my_MIDISendSysex(MIDISysexSendRequest *r) {
  char n[128]; epname(r->destination, n, sizeof n);
  char *h = malloc(r->bytesToSend * 2 + 4); hex(h, r->bytesToSend * 2 + 4, r->data, r->bytesToSend);
  logline("MIDI TXSYSEX [%s#%u] len=%u %s", n, (unsigned)r->destination, (unsigned)r->bytesToSend, h); free(h);
  return MIDISendSysex(r);
}
INTERPOSE(my_MIDISendSysex, MIDISendSysex)

typedef struct { MIDIReadProc proc; void *refCon; } RP;
static void my_readproc(const MIDIPacketList *pl, void *refCon, void *srcRef) {
  RP *rp = refCon; char w[64]; snprintf(w, sizeof w, "[src=%p]", srcRef);
  logpkts("RX", w, pl);
  rp->proc(pl, rp->refCon, srcRef);
}
static OSStatus my_MIDIInputPortCreate(MIDIClientRef c, CFStringRef name, MIDIReadProc proc, void *refCon, MIDIPortRef *out) {
  RP *rp = malloc(sizeof *rp); rp->proc = proc; rp->refCon = refCon;
  OSStatus s = MIDIInputPortCreate(c, name, my_readproc, rp, out);
  logline("MIDI InputPortCreate status=%d port=%u", (int)s, out ? (unsigned)*out : 0);
  return s;
}
INTERPOSE(my_MIDIInputPortCreate, MIDIInputPortCreate)

static OSStatus my_MIDIPortConnectSource(MIDIPortRef port, MIDIEndpointRef src, void *connRefCon) {
  char n[128]; epname(src, n, sizeof n); SInt32 uid = 0, priv = 0;
  MIDIObjectGetIntegerProperty(src, kMIDIPropertyUniqueID, &uid); MIDIObjectGetIntegerProperty(src, kMIDIPropertyPrivate, &priv);
  logline("MIDI ConnectSource port=%u src=%u name='%s' uid=%d private=%d connRefCon=%p", (unsigned)port, (unsigned)src, n, uid, priv, connRefCon);
  return MIDIPortConnectSource(port, src, connRefCon);
}
INTERPOSE(my_MIDIPortConnectSource, MIDIPortConnectSource)

static OSStatus my_MIDIObjectFindByUniqueID(MIDIUniqueID uid, MIDIObjectRef *obj, MIDIObjectType *type) {
  OSStatus s = MIDIObjectFindByUniqueID(uid, obj, type);
  char n[128] = ""; SInt32 priv = -1; if (s == noErr && obj) { epname(*obj, n, sizeof n); MIDIObjectGetIntegerProperty(*obj, kMIDIPropertyPrivate, &priv); }
  logline("MIDI FindByUniqueID uid=%d status=%d obj=%u type=%d name='%s' private=%d", (int)uid, (int)s, obj ? (unsigned)*obj : 0, type ? (int)*type : -1, n, priv);
  return s;
}
INTERPOSE(my_MIDIObjectFindByUniqueID, MIDIObjectFindByUniqueID)

// ---------- Core Audio properties ----------
#define NLAST 256
static struct { UInt32 obj, sel, scope, elem; uint64_t h; unsigned long n; } gLast[NLAST]; static int gNLast;
static uint64_t fnv(const uint8_t *p, size_t n) { uint64_t h = 1469598103934665603ULL; for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 1099511628211ULL; } return h; }

static OSStatus my_AOGet(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *sz, void *data) {
  OSStatus s = AudioObjectGetPropertyData(o, a, qs, q, sz, data);
  UInt32 n = (s == noErr && sz) ? *sz : 0; uint64_t h = fnv(data, n) ^ (uint64_t)s;
  int idx = -1, changed = 1;
  pthread_mutex_lock(&gMu);
  for (int i = 0; i < gNLast; i++) if (gLast[i].obj == o && gLast[i].sel == a->mSelector && gLast[i].scope == a->mScope && gLast[i].elem == a->mElement) { idx = i; break; }
  if (idx < 0 && gNLast < NLAST) { idx = gNLast++; gLast[idx].obj = o; gLast[idx].sel = a->mSelector; gLast[idx].scope = a->mScope; gLast[idx].elem = a->mElement; gLast[idx].h = ~h; gLast[idx].n = 0; }
  if (idx >= 0) { changed = gLast[idx].h != h; gLast[idx].h = h; gLast[idx].n++; }
  pthread_mutex_unlock(&gMu);
  if (changed) {
    char b1[5], b2[5]; char hx[1100]; hex(hx, sizeof hx, data, n > 512 ? 512 : n);
    char qx[200]; hex(qx, sizeof qx, q, qs > 64 ? 64 : qs);
    logline("AO GET obj=%u sel='%s' scope='%s' elem=%u q=%s status=%d size=%u %s", (unsigned)o, fourcc(a->mSelector, b1), fourcc(a->mScope, b2), (unsigned)a->mElement, qx, (int)s, (unsigned)n, hx);
  }
  return s;
}
INTERPOSE(my_AOGet, AudioObjectGetPropertyData)

static OSStatus my_AOSet(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 sz, const void *data) {
  char b1[5], b2[5]; char hx[1100]; hex(hx, sizeof hx, data, sz > 512 ? 512 : sz);
  char qx[200]; hex(qx, sizeof qx, q, qs > 64 ? 64 : qs);
  OSStatus s = AudioObjectSetPropertyData(o, a, qs, q, sz, data);
  logline("AO SET obj=%u sel='%s' scope='%s' elem=%u q=%s size=%u %s status=%d", (unsigned)o, fourcc(a->mSelector, b1), fourcc(a->mScope, b2), (unsigned)a->mElement, qx, (unsigned)sz, hx, (int)s);
  return s;
}
INTERPOSE(my_AOSet, AudioObjectSetPropertyData)


// ---------- extra diagnostics ----------
#include <semaphore.h>
#include <sys/mman.h>
static int my_shm_open(const char *name, int oflag, ...) { va_list ap; va_start(ap, oflag); int mode = va_arg(ap, int); va_end(ap);
  int r = shm_open(name, oflag, mode); logline("SHM open '%s' oflag=0x%x mode=0%o -> %d errno=%d", name, oflag, mode, r, r < 0 ? errno : 0); return r; }
INTERPOSE(my_shm_open, shm_open)
static int my_shm_unlink(const char *name) { int r = shm_unlink(name); logline("SHM unlink '%s' -> %d", name, r); return r; }
INTERPOSE(my_shm_unlink, shm_unlink)
static sem_t *my_sem_open(const char *name, int oflag, ...) { va_list ap; va_start(ap, oflag); int mode = va_arg(ap, int); unsigned v = va_arg(ap, unsigned); va_end(ap);
  sem_t *r = sem_open(name, oflag, mode, v); logline("SEM open '%s' oflag=0x%x -> %p", name, oflag, r); return r; }
INTERPOSE(my_sem_open, sem_open)
static int my_sem_trywait(sem_t *s) { int r = sem_trywait(s); logline("SEM trywait %p -> %d", s, r); return r; }
INTERPOSE(my_sem_trywait, sem_trywait)
static void *my_mmap(void *a, size_t l, int prot, int fl, int fd, off_t off) { void *r = mmap(a, l, prot, fl, fd, off);
  if (fd >= 0 && (fl & MAP_SHARED) && l <= 4096) { char h[200]; hex(h, sizeof h, r, l > 64 ? 64 : l); logline("MMAP shared fd=%d len=%zu -> %p content=%s", fd, l, r, h); } return r; }
INTERPOSE(my_mmap, mmap)
static OSStatus my_MIDIGetInt(MIDIObjectRef o, CFStringRef p, SInt32 *v) { OSStatus s = MIDIObjectGetIntegerProperty(o, p, v); char b[64]; CFStringGetCString(p, b, sizeof b, kCFStringEncodingUTF8);
  logline("MIDI GetInt obj=%u '%s' -> status=%d value=%d", (unsigned)o, b, (int)s, v ? (int)*v : 0); return s; }
INTERPOSE(my_MIDIGetInt, MIDIObjectGetIntegerProperty)
static OSStatus my_MIDIOutCreate(MIDIClientRef c, CFStringRef n, MIDIPortRef *out) { OSStatus s = MIDIOutputPortCreate(c, n, out); logline("MIDI OutputPortCreate status=%d", (int)s); return s; }
INTERPOSE(my_MIDIOutCreate, MIDIOutputPortCreate)
static OSStatus my_MIDIClientCreate(CFStringRef n, MIDINotifyProc p, void *rc, MIDIClientRef *out) { OSStatus s = MIDIClientCreate(n, p, rc, out); char b[64] = ""; if (n) CFStringGetCString(n, b, sizeof b, kCFStringEncodingUTF8); logline("MIDI ClientCreate '%s' status=%d", b, (int)s); return s; }
INTERPOSE(my_MIDIClientCreate, MIDIClientCreate)

// ---------- UI driver ----------
static NSWindow *winAt(int idx) {
  NSMutableArray *ws = [NSMutableArray array];
  for (NSWindow *w in [NSApp windows]) if (w.isVisible) [ws addObject:w];
  return (idx >= 0 && idx < (int)ws.count) ? ws[idx] : nil;
}
static NSString *cmd_wins(void) {
  NSMutableString *s = [NSMutableString string]; int i = 0;
  for (NSWindow *w in [NSApp windows]) if (w.isVisible) {
    NSRect f = w.frame, c = [w contentRectForFrameRect:f];
    [s appendFormat:@"%d num=%ld title='%@' frame=%.0fx%.0f at %.0f,%.0f titlebar=%.0f scale=%.1f key=%d class=%@\n", i++, (long)w.windowNumber, w.title, f.size.width, f.size.height, f.origin.x, f.origin.y, f.size.height - c.size.height, w.backingScaleFactor, w.isKeyWindow, NSStringFromClass(w.class)];
  }
  return s;
}
static NSString *cmd_shot(int idx, NSString *path) {
  NSWindow *w = winAt(idx); if (!w) return @"ERR no window";
  CGImageRef img = NULL; NSString *how = @"cg";
  CGImageRef (*cgw)(CGRect, uint32_t, uint32_t, uint32_t) = dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
  if (cgw) img = cgw(CGRectNull, 1 << 3 /*IncludingWindow*/, (uint32_t)w.windowNumber, 1 /*BoundsIgnoreFraming*/);
  if (img && (CGImageGetWidth(img) < 8)) { CGImageRelease(img); img = NULL; }
  NSBitmapImageRep *rep = nil;
  if (img) { rep = [[NSBitmapImageRep alloc] initWithCGImage:img]; CGImageRelease(img); }
  else {
    how = @"view"; NSView *v = w.contentView.superview ?: w.contentView;
    rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds]; [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
  }
  NSData *d = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
  if (![d writeToFile:path atomically:YES]) return @"ERR write";
  return [NSString stringWithFormat:@"OK %@ %ldx%ld px", how, (long)rep.pixelsWide, (long)rep.pixelsHigh];
}
static BOOL gSim; static NSUInteger gBtn; static NSPoint gLoc;
static NSUInteger (*orig_pressed)(id, SEL); static NSPoint (*orig_loc)(id, SEL);
static NSUInteger fake_pressed(id c, SEL s) { return gSim ? gBtn : orig_pressed(c, s); }
static NSPoint fake_loc(id c, SEL s) { return gSim ? gLoc : orig_loc(c, s); }
static void install_fakes(void) {
  static dispatch_once_t once; dispatch_once(&once, ^{
    Method m1 = class_getClassMethod([NSEvent class], @selector(pressedMouseButtons)); orig_pressed = (void *)method_setImplementation(m1, (IMP)fake_pressed);
    Method m2 = class_getClassMethod([NSEvent class], @selector(mouseLocation)); orig_loc = (void *)method_setImplementation(m2, (IMP)fake_loc);
  });
}
static void mouse(NSWindow *w, NSEventType t, double x, double y, int clicks) {
  static NSInteger en = 1000;
  NSPoint p = NSMakePoint(x, w.frame.size.height - y);
  install_fakes(); gLoc = [w convertPointToScreen:p];
  if (t == NSEventTypeLeftMouseDown) gBtn = 1; else if (t == NSEventTypeRightMouseDown) gBtn = 2; else if (t == NSEventTypeLeftMouseUp || t == NSEventTypeRightMouseUp) gBtn = 0;
  NSEvent *e = [NSEvent mouseEventWithType:t location:p modifierFlags:0 timestamp:[NSProcessInfo processInfo].systemUptime
                              windowNumber:w.windowNumber context:nil eventNumber:en++ clickCount:clicks pressure:(t == NSEventTypeLeftMouseUp ? 0 : 1)];
  [NSApp sendEvent:e];
}
static void spin(double sec) { [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:sec]]; }

static NSString *handle(NSString *line) {
  NSArray<NSString *> *a = [line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
  a = [a filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
  if (a.count == 0) return @"ERR empty";
  NSString *c = a[0];
  #define D(i) (a.count > (i) ? a[i].doubleValue : 0)
  if ([c isEqual:@"mark"]) { logline("MARK %s", [[line substringFromIndex:MIN(line.length, (NSUInteger)5)] UTF8String]); return @"OK"; }
  if ([c isEqual:@"wins"]) return cmd_wins();
  if ([c isEqual:@"quit"]) { dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; }); return @"OK"; }
  if ([c isEqual:@"shot"]) return cmd_shot((int)D(1), a.count > 2 ? a[2] : @"/dev/null");
  NSWindow *w = winAt((int)D(1)); if (!w) return @"ERR no window";
  if ([c isEqual:@"move"]) { mouse(w, NSEventTypeMouseMoved, D(2), D(3), 0); return @"OK"; }
  if ([c isEqual:@"click"] || [c isEqual:@"dclick"]) {
    int n = [c isEqual:@"dclick"] ? 2 : 1;
    mouse(w, NSEventTypeMouseMoved, D(2), D(3), 0); spin(0.03);
    for (int k = 1; k <= n; k++) { mouse(w, NSEventTypeLeftMouseDown, D(2), D(3), k); spin(0.04); mouse(w, NSEventTypeLeftMouseUp, D(2), D(3), k); spin(0.04); }
    return @"OK";
  }
  if ([c isEqual:@"rclick"]) { mouse(w, NSEventTypeRightMouseDown, D(2), D(3), 1); spin(0.04); mouse(w, NSEventTypeRightMouseUp, D(2), D(3), 1); return @"OK"; }
  if ([c isEqual:@"drag"]) { // drag win x1 y1 x2 y2 [steps]
    int steps = a.count > 6 ? (int)D(6) : 8; double x1 = D(2), y1 = D(3), x2 = D(4), y2 = D(5);
    mouse(w, NSEventTypeMouseMoved, x1, y1, 0); spin(0.03);
    mouse(w, NSEventTypeLeftMouseDown, x1, y1, 1); spin(0.05);
    for (int k = 1; k <= steps; k++) { mouse(w, NSEventTypeLeftMouseDragged, x1 + (x2 - x1) * k / steps, y1 + (y2 - y1) * k / steps, 1); spin(0.04); }
    mouse(w, NSEventTypeLeftMouseUp, x2, y2, 1); spin(0.05);
    return @"OK";
  }
  if ([c isEqual:@"scroll"]) { // scroll win x y dy
    NSPoint sp = [w convertPointToScreen:NSMakePoint(D(2), w.frame.size.height - D(3))];
    CGFloat H = NSMaxY([NSScreen screens][0].frame);
    CGEventRef ce = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, (int32_t)D(4));
    CGEventSetLocation(ce, CGPointMake(sp.x, H - sp.y));
    NSEvent *e = [NSEvent eventWithCGEvent:ce]; CFRelease(ce);
    [w sendEvent:e]; return @"OK";
  }
  if ([c isEqual:@"key"]) { // key win keycode [chars]
    NSString *ch = a.count > 3 ? a[3] : @"";
    for (int down = 1; down >= 0; down--) {
      NSEvent *e = [NSEvent keyEventWithType:down ? NSEventTypeKeyDown : NSEventTypeKeyUp location:NSZeroPoint modifierFlags:0 timestamp:[NSProcessInfo processInfo].systemUptime
                                windowNumber:w.windowNumber context:nil characters:ch charactersIgnoringModifiers:ch isARepeat:NO keyCode:(unsigned short)D(2)];
      [NSApp sendEvent:e]; spin(0.03);
    }
    return @"OK";
  }
  return @"ERR unknown";
}

static void *cmdthread(void *arg) {
  char fifo[1100], reply[1100]; snprintf(fifo, sizeof fifo, "%s/cmd.fifo", gDir); snprintf(reply, sizeof reply, "%s/reply.txt", gDir);
  unlink(fifo); mkfifo(fifo, 0600);
  for (;;) {
    FILE *f = fopen(fifo, "r"); if (!f) { sleep(1); continue; }
    char buf[2048];
    while (fgets(buf, sizeof buf, f)) {
      NSString *line = [[NSString stringWithUTF8String:buf] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
      __block NSString *r = nil;
      dispatch_sync(dispatch_get_main_queue(), ^{ @try { gSim = YES; r = handle(line); gSim = NO; gBtn = 0; } @catch (NSException *e) { r = [NSString stringWithFormat:@"ERR %@", e]; } });
      char tmp[1200]; snprintf(tmp, sizeof tmp, "%s.tmp", reply);
      [[NSString stringWithFormat:@"%@\n", r] writeToFile:@(tmp) atomically:NO encoding:NSUTF8StringEncoding error:nil];
      rename(tmp, reply);
    }
    fclose(f);
  }
  return NULL;
}

__attribute__((constructor)) static void init(void) {
  const char *d = getenv("URSPY_DIR"); if (!d) return;
  strlcpy(gDir, d, sizeof gDir);
  char p[1100]; snprintf(p, sizeof p, "%s/traffic.log", gDir);
  gLog = fopen(p, "a");
  logline("START pid=%d", getpid());
  pthread_t t; pthread_create(&t, NULL, cmdthread, NULL);
}
