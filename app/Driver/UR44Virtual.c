// UR44Virtual: minimal Core Audio server plug-in publishing named 2-channel float32 loopback devices
// ("UR44 Stream Mix" and "UR44 Chat Mix"). No controls, no kernel code.

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#define kNumDevices 2
#define kChannels 2
#define kRingFrames 65536u
#define kZeroPeriod 16384u
#define kRingBytes ((size_t)kRingFrames * kChannels * sizeof(Float32))

enum { kObjPlugIn = kAudioObjectPlugInObject, K_PLG = 1, K_DEV = 2, K_STR = 4, K_ALL = 7, DYN = 0xFFFF };
enum { M_SPEC = 0, M_U32, M_CF, M_EMPTY };
static inline AudioObjectID devID(int d) { return (AudioObjectID)(10 * (d + 1)); }
static inline AudioObjectID inStreamID(int d) { return devID(d) + 1; }
static inline AudioObjectID outStreamID(int d) { return devID(d) + 2; }

static CFStringRef const kNameCF[kNumDevices] = { CFSTR("UR44 Stream Mix"), CFSTR("UR44 Chat Mix") };
static CFStringRef const kUIDCF[kNumDevices] = { CFSTR("local.ur44mixer.virtual.stream"), CFSTR("local.ur44mixer.virtual.chat") };
static const Float64 kRates[] = { 44100, 48000, 88200, 96000 };
#define kNumRates ((UInt32)(sizeof(kRates) / sizeof(kRates[0])))
#define kLayoutBytes ((UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription)))

typedef struct {
    pthread_mutex_t mutex; bool mutexReady; Float64 sampleRate; UInt32 ioClients;
    _Atomic(UInt64) anchorHostTime, ticksPerPeriodBits;
    Float32 *ring; _Atomic(SInt64) writtenEnd;
} Device;

static Device gDev[kNumDevices];
static AudioServerPlugInHostRef gHost = NULL;
static _Atomic(UInt32) gRefCount = 1;
static mach_timebase_info_data_t gTimebase;

static int objectInfo(AudioObjectID o, int *kind) {
    if (o == kObjPlugIn) { *kind = K_PLG; return -1; }
    for (int d = 0; d < kNumDevices; d++) {
        if (o == devID(d)) { *kind = K_DEV; return d; }
        if (o == inStreamID(d)) { *kind = K_STR; return d; }
        if (o == outStreamID(d)) { *kind = K_STR | 8; return d; }
    }
    *kind = 0; return -1;
}

static AudioStreamBasicDescription formatFor(Float64 r) {
    return (AudioStreamBasicDescription){ r, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked, sizeof(Float32) * kChannels, 1, sizeof(Float32) * kChannels, kChannels, 32, 0 };
}
static bool rateSupported(Float64 r) { for (UInt32 i = 0; i < kNumRates; i++) if (kRates[i] == r) return true; return false; }
static void updateTicks(Device *dev) {
    Float64 tpp = (1e9 / dev->sampleRate) * (Float64)gTimebase.denom / (Float64)gTimebase.numer * (Float64)kZeroPeriod;
    UInt64 bits = 0; memcpy(&bits, &tpp, sizeof(bits));
    atomic_store_explicit(&dev->ticksPerPeriodBits, bits, memory_order_release);
}

#define RET(T, v) do { if (!outDataSize || !outData) return kAudioHardwareIllegalOperationError; if (inDataSize < sizeof(T)) return kAudioHardwareBadPropertySizeError; *((T *)outData) = (v); *outDataSize = sizeof(T); return kAudioHardwareNoError; } while (0)
static OSStatus returnList(const void *items, UInt32 itemSize, UInt32 count, UInt32 inSize, UInt32 *outSize, void *outData) {
    if (!outSize || (inSize > 0 && !outData)) return kAudioHardwareIllegalOperationError;
    UInt32 fit = inSize / itemSize; if (fit > count) fit = count;
    if (fit > 0) memcpy(outData, items, (size_t)fit * itemSize);
    *outSize = fit * itemSize; return kAudioHardwareNoError;
}

// ---------- COM & lifecycle ----------

static HRESULT QueryInterface(void *drv, REFIID uuid, LPVOID *out);
static ULONG AddRef(void *d) { (void)d; return atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed) + 1; }
static ULONG Release(void *d) {
    (void)d; UInt32 v = atomic_load_explicit(&gRefCount, memory_order_relaxed);
    while (v > 0 && !atomic_compare_exchange_weak_explicit(&gRefCount, &v, v - 1, memory_order_acq_rel, memory_order_relaxed)) {}
    return v > 0 ? v - 1 : 0;
}

static OSStatus Initialize(AudioServerPlugInDriverRef drv, AudioServerPlugInHostRef host) {
    (void)drv; gHost = host;
    if (mach_timebase_info(&gTimebase) != KERN_SUCCESS || gTimebase.numer == 0) gTimebase = (mach_timebase_info_data_t){ 1, 1 };
    for (int d = 0; d < kNumDevices; d++) {
        Device *dev = &gDev[d];
        if (!dev->mutexReady) { pthread_mutex_init(&dev->mutex, NULL); dev->mutexReady = true; }
        dev->sampleRate = 48000; dev->ioClients = 0;
        if (!dev->ring && !(dev->ring = (Float32 *)calloc((size_t)kRingFrames * kChannels, sizeof(Float32)))) return kAudioHardwareUnspecifiedError;
        memset(dev->ring, 0, kRingBytes);
        atomic_store_explicit(&dev->anchorHostTime, 0, memory_order_release);
        atomic_store_explicit(&dev->writtenEnd, 0, memory_order_release);
        updateTicks(dev);
    }
    return kAudioHardwareNoError;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *c, AudioObjectID *o) { (void)d;(void)desc;(void)c;(void)o; return kAudioHardwareUnsupportedOperationError; }
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) { (void)d;(void)id; return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) { (void)d;(void)id;(void)c; return kAudioHardwareNoError; }
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *c) { (void)d;(void)id;(void)c; return kAudioHardwareNoError; }
static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) { (void)d;(void)id;(void)a;(void)i; return kAudioHardwareNoError; }
static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 f, const AudioServerPlugInIOCycleInfo *i) { (void)d;(void)id;(void)c;(void)op;(void)f;(void)i; return kAudioHardwareNoError; }
static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID id, UInt32 c, UInt32 op, UInt32 f, const AudioServerPlugInIOCycleInfo *i) { (void)d;(void)id;(void)c;(void)op;(void)f;(void)i; return kAudioHardwareNoError; }

static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt64 action, void *info) {
    (void)drv; (void)info; int kind, d = objectInfo(id, &kind);
    if (d < 0 || kind != K_DEV) return kAudioHardwareBadObjectError;
    Float64 rate = (Float64)action;
    if (!rateSupported(rate)) return kAudioHardwareBadPropertySizeError;
    pthread_mutex_lock(&gDev[d].mutex);
    gDev[d].sampleRate = rate; updateTicks(&gDev[d]);
    if (gDev[d].ring) memset(gDev[d].ring, 0, kRingBytes);
    atomic_store_explicit(&gDev[d].writtenEnd, 0, memory_order_release);
    pthread_mutex_unlock(&gDev[d].mutex);
    return kAudioHardwareNoError;
}

// ---------- table-driven properties ----------

typedef struct { AudioObjectPropertySelector sel; UInt8 kinds, settable, mode; UInt16 size; UInt32 u32; CFStringRef cf; } PropDesc;
#define PS(s, k, w, sz) { s, k, w, M_SPEC, (UInt16)(sz), 0, NULL }
#define PU(s, k, v)     { s, k, 0, M_U32, sizeof(UInt32), (UInt32)(v), NULL }
#define PC(s, k, str)   { s, k, 0, M_CF, sizeof(CFStringRef), 0, CFSTR(str) }
static const PropDesc kProps[] = {
    PU(kAudioObjectPropertyBaseClass, K_ALL, kAudioObjectClassID), PS(kAudioObjectPropertyClass, K_ALL, 0, sizeof(AudioClassID)),
    PS(kAudioObjectPropertyOwner, K_ALL, 0, sizeof(AudioObjectID)), PS(kAudioObjectPropertyOwnedObjects, K_ALL, 0, DYN),
    PC(kAudioObjectPropertyManufacturer, K_PLG | K_DEV, "EasyMacDSP"), PS(kAudioPlugInPropertyDeviceList, K_PLG, 0, kNumDevices * sizeof(AudioObjectID)),
    PS(kAudioPlugInPropertyTranslateUIDToDevice, K_PLG, 0, sizeof(AudioObjectID)), PC(kAudioPlugInPropertyResourceBundle, K_PLG, ""),
    PS(kAudioObjectPropertyName, K_DEV, 0, sizeof(CFStringRef)), PS(kAudioDevicePropertyDeviceUID, K_DEV, 0, sizeof(CFStringRef)),
    PC(kAudioDevicePropertyModelUID, K_DEV, "local.ur44mixer.virtual"), PU(kAudioDevicePropertyTransportType, K_DEV, kAudioDeviceTransportTypeVirtual),
    PS(kAudioDevicePropertyRelatedDevices, K_DEV, 0, sizeof(AudioObjectID)), PU(kAudioDevicePropertyClockDomain, K_DEV, 0),
    PU(kAudioDevicePropertyDeviceIsAlive, K_DEV, 1), PS(kAudioDevicePropertyDeviceIsRunning, K_DEV, 0, sizeof(UInt32)),
    PU(kAudioDevicePropertyDeviceCanBeDefaultDevice, K_DEV, 1), PU(kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, K_DEV, 0),
    PU(kAudioDevicePropertyLatency, K_DEV | K_STR, 0), PS(kAudioDevicePropertyStreams, K_DEV, 0, DYN),
    { kAudioObjectPropertyControlList, K_DEV, 0, M_EMPTY, 0, 0, NULL }, PU(kAudioDevicePropertySafetyOffset, K_DEV, 0),
    PS(kAudioDevicePropertyNominalSampleRate, K_DEV, 1, sizeof(Float64)), PS(kAudioDevicePropertyAvailableNominalSampleRates, K_DEV, 0, kNumRates * sizeof(AudioValueRange)),
    PU(kAudioDevicePropertyIsHidden, K_DEV, 0), PU(kAudioDevicePropertyZeroTimeStampPeriod, K_DEV, kZeroPeriod),
    PS(kAudioDevicePropertyPreferredChannelsForStereo, K_DEV, 0, 2 * sizeof(UInt32)), PS(kAudioDevicePropertyPreferredChannelLayout, K_DEV, 0, kLayoutBytes),
    PU(kAudioStreamPropertyIsActive, K_STR, 1), PS(kAudioStreamPropertyDirection, K_STR, 0, sizeof(UInt32)),
    PS(kAudioStreamPropertyTerminalType, K_STR, 0, sizeof(UInt32)), PU(kAudioStreamPropertyStartingChannel, K_STR, 1),
    PS(kAudioStreamPropertyVirtualFormat, K_STR, 1, sizeof(AudioStreamBasicDescription)), PS(kAudioStreamPropertyPhysicalFormat, K_STR, 1, sizeof(AudioStreamBasicDescription)),
    PS(kAudioStreamPropertyAvailableVirtualFormats, K_STR, 0, kNumRates * sizeof(AudioStreamRangedDescription)),
    PS(kAudioStreamPropertyAvailablePhysicalFormats, K_STR, 0, kNumRates * sizeof(AudioStreamRangedDescription)),
};
#undef PS
#undef PU
#undef PC

static const PropDesc *findProp(AudioObjectID obj, const AudioObjectPropertyAddress *a, int *outD, int *outKind) {
    if (!a) return NULL;
    int kind, d = objectInfo(obj, &kind);
    if (outD) *outD = d; if (outKind) *outKind = kind;
    UInt8 mask = (UInt8)(kind & K_ALL);
    for (size_t i = 0; mask && i < sizeof(kProps) / sizeof(kProps[0]); i++)
        if (kProps[i].sel == a->mSelector && (kProps[i].kinds & mask)) return &kProps[i];
    return NULL;
}

static Boolean HasProperty(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a) { (void)drv; (void)pid; return findProp(obj, a, NULL, NULL) != NULL; }
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    (void)drv; (void)pid; if (!out) return kAudioHardwareIllegalOperationError;
    const PropDesc *p = findProp(obj, a, NULL, NULL); if (!p) return kAudioHardwareUnknownPropertyError;
    *out = p->settable != 0; return kAudioHardwareNoError;
}
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    (void)drv; (void)pid; (void)qs; (void)q; if (!out) return kAudioHardwareIllegalOperationError;
    int kind; const PropDesc *p = findProp(obj, a, NULL, &kind); if (!p) return kAudioHardwareUnknownPropertyError;
    UInt32 sc = a->mScope == kAudioObjectPropertyScopeGlobal ? 2 : 1;
    *out = p->size != DYN ? p->size : (kind == K_PLG ? kNumDevices : (kind == K_DEV ? sc : 0)) * (UInt32)sizeof(AudioObjectID);
    return kAudioHardwareNoError;
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qSize, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    (void)drv; (void)pid; int d, kind;
    const PropDesc *p = findProp(obj, a, &d, &kind);
    if (!p) return kAudioHardwareUnknownPropertyError;
    if (!outDataSize) return kAudioHardwareIllegalOperationError;
    if (p->mode == M_U32) RET(UInt32, p->u32);
    if (p->mode == M_CF) RET(CFStringRef, p->cf);
    if (p->mode == M_EMPTY) { *outDataSize = 0; return kAudioHardwareNoError; }
    switch (a->mSelector) {
        case kAudioObjectPropertyClass: RET(AudioClassID, kind == K_PLG ? kAudioPlugInClassID : (kind == K_DEV ? kAudioDeviceClassID : kAudioStreamClassID));
        case kAudioObjectPropertyOwner: RET(AudioObjectID, kind == K_PLG ? kAudioObjectUnknown : (kind == K_DEV ? kObjPlugIn : devID(d)));
        case kAudioObjectPropertyOwnedObjects:
            if (kind == K_PLG) { AudioObjectID devs[kNumDevices] = { devID(0), devID(1) }; return returnList(devs, sizeof(AudioObjectID), kNumDevices, inDataSize, outDataSize, outData); }
            if (kind != K_DEV) { *outDataSize = 0; return kAudioHardwareNoError; }
            /* fallthrough */
        case kAudioDevicePropertyStreams: {
            AudioObjectID ids[2]; UInt32 n = 0;
            if (a->mScope == kAudioObjectPropertyScopeGlobal || a->mScope == kAudioObjectPropertyScopeInput) ids[n++] = inStreamID(d);
            if (a->mScope == kAudioObjectPropertyScopeGlobal || a->mScope == kAudioObjectPropertyScopeOutput) ids[n++] = outStreamID(d);
            return returnList(ids, sizeof(AudioObjectID), n, inDataSize, outDataSize, outData);
        }
        case kAudioPlugInPropertyDeviceList: { AudioObjectID devs[kNumDevices] = { devID(0), devID(1) }; return returnList(devs, sizeof(AudioObjectID), kNumDevices, inDataSize, outDataSize, outData); }
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (qSize < sizeof(CFStringRef) || !q) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef *)q; AudioObjectID found = kAudioObjectUnknown;
            if (uid) for (int i = 0; i < kNumDevices; i++) if (CFEqual(uid, kUIDCF[i])) { found = devID(i); break; }
            RET(AudioObjectID, found);
        }
        case kAudioObjectPropertyName: RET(CFStringRef, kNameCF[d]);
        case kAudioDevicePropertyDeviceUID: RET(CFStringRef, kUIDCF[d]);
        case kAudioDevicePropertyRelatedDevices: RET(AudioObjectID, devID(d));
        case kAudioDevicePropertyDeviceIsRunning: { pthread_mutex_lock(&gDev[d].mutex); UInt32 r = gDev[d].ioClients > 0; pthread_mutex_unlock(&gDev[d].mutex); RET(UInt32, r); }
        case kAudioDevicePropertyNominalSampleRate: { pthread_mutex_lock(&gDev[d].mutex); Float64 r = gDev[d].sampleRate; pthread_mutex_unlock(&gDev[d].mutex); RET(Float64, r); }
        case kAudioDevicePropertyAvailableNominalSampleRates: { AudioValueRange r[kNumRates]; for (UInt32 i = 0; i < kNumRates; i++) r[i] = (AudioValueRange){ kRates[i], kRates[i] }; return returnList(r, sizeof(AudioValueRange), kNumRates, inDataSize, outDataSize, outData); }
        case kAudioDevicePropertyPreferredChannelsForStereo: { static const UInt32 ch[2] = { 1, 2 }; return inDataSize < sizeof(ch) ? kAudioHardwareBadPropertySizeError : returnList(ch, sizeof(UInt32), 2, inDataSize, outDataSize, outData); }
        case kAudioDevicePropertyPreferredChannelLayout: {
            if (!outData) return kAudioHardwareIllegalOperationError;
            if (inDataSize < kLayoutBytes) return kAudioHardwareBadPropertySizeError;
            AudioChannelLayout *l = (AudioChannelLayout *)outData; memset(l, 0, kLayoutBytes);
            l->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions; l->mNumberChannelDescriptions = kChannels;
            l->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left; l->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            *outDataSize = kLayoutBytes; return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyDirection: RET(UInt32, kind == K_STR ? 1 : 0);
        case kAudioStreamPropertyTerminalType: RET(UInt32, kind == K_STR ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: { pthread_mutex_lock(&gDev[d].mutex); Float64 rate = gDev[d].sampleRate; pthread_mutex_unlock(&gDev[d].mutex); RET(AudioStreamBasicDescription, formatFor(rate)); }
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats: { AudioStreamRangedDescription r[kNumRates]; for (UInt32 i = 0; i < kNumRates; i++) r[i] = (AudioStreamRangedDescription){ formatFor(kRates[i]), { kRates[i], kRates[i] } }; return returnList(r, sizeof(AudioStreamRangedDescription), kNumRates, inDataSize, outDataSize, outData); }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 inSize, const void *inData) {
    (void)drv; (void)pid; (void)qs; (void)q;
    if (!a || !inData) return kAudioHardwareIllegalOperationError;
    int kind, d = objectInfo(obj, &kind);
    if (d < 0) return kAudioHardwareBadObjectError;
    Float64 rate = 0;
    if (kind == K_DEV && a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inSize != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        rate = *(const Float64 *)inData;
    } else if ((kind & K_STR) && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *f = (const AudioStreamBasicDescription *)inData;
        if (f->mFormatID != kAudioFormatLinearPCM || f->mChannelsPerFrame != kChannels || f->mBitsPerChannel != 32) return kAudioDeviceUnsupportedFormatError;
        rate = f->mSampleRate;
    } else return kAudioHardwareUnknownPropertyError;
    if (!rateSupported(rate)) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&gDev[d].mutex); Float64 cur = gDev[d].sampleRate; pthread_mutex_unlock(&gDev[d].mutex);
    return (rate != cur && gHost) ? gHost->RequestDeviceConfigurationChange(gHost, devID(d), (UInt64)rate, NULL) : kAudioHardwareNoError;
}

// ---------- IO ----------

static OSStatus StartIO(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 c) {
    (void)drv; (void)c; int kind, d = objectInfo(id, &kind);
    if (d < 0 || kind != K_DEV) return kAudioHardwareBadObjectError;
    Device *dev = &gDev[d]; pthread_mutex_lock(&dev->mutex);
    if (!dev->ring) { pthread_mutex_unlock(&dev->mutex); return kAudioHardwareUnspecifiedError; }
    if (dev->ioClients == 0) {
        atomic_store_explicit(&dev->anchorHostTime, mach_absolute_time(), memory_order_release);
        memset(dev->ring, 0, kRingBytes); atomic_store_explicit(&dev->writtenEnd, 0, memory_order_release);
    }
    dev->ioClients++; pthread_mutex_unlock(&dev->mutex); return kAudioHardwareNoError;
}
static OSStatus StopIO(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 c) {
    (void)drv; (void)c; int kind, d = objectInfo(id, &kind);
    if (d < 0 || kind != K_DEV) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gDev[d].mutex); if (gDev[d].ioClients > 0) gDev[d].ioClients--; pthread_mutex_unlock(&gDev[d].mutex);
    return kAudioHardwareNoError;
}
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 c, Float64 *outS, UInt64 *outH, UInt64 *outSeed) {
    (void)drv; (void)c; if (!outS || !outH || !outSeed) return kAudioHardwareIllegalOperationError;
    int kind, d = objectInfo(id, &kind); if (d < 0 || kind != K_DEV) return kAudioHardwareBadObjectError;
    UInt64 anchor = atomic_load_explicit(&gDev[d].anchorHostTime, memory_order_acquire), bits = atomic_load_explicit(&gDev[d].ticksPerPeriodBits, memory_order_acquire);
    Float64 tpp = 0; memcpy(&tpp, &bits, sizeof(tpp));
    UInt64 now = mach_absolute_time(), periods = (now > anchor && tpp > 0.0) ? (UInt64)((Float64)(now - anchor) / tpp) : 0;
    *outS = (Float64)(periods * kZeroPeriod); *outH = anchor + (UInt64)((Float64)periods * tpp); *outSeed = 1;
    return kAudioHardwareNoError;
}
static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 c, UInt32 op, Boolean *w, Boolean *ip) {
    (void)drv; (void)id; (void)c; if (!w || !ip) return kAudioHardwareIllegalOperationError;
    *w = (op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix); *ip = true; return kAudioHardwareNoError;
}
static OSStatus DoIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID id, AudioObjectID st, UInt32 c, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info, void *ioMain, void *ioSec) {
    (void)drv; (void)st; (void)c; (void)ioSec; int kind, d = objectInfo(id, &kind);
    if (d < 0 || kind != K_DEV) return kAudioHardwareBadObjectError;
    Device *dev = &gDev[d]; Float32 *buf = (Float32 *)ioMain;
    if (!buf || !dev->ring || !info || frames == 0) return kAudioHardwareNoError;
    const size_t fb = kChannels * sizeof(Float32);
    if (op == kAudioServerPlugInIOOperationWriteMix) {
        SInt64 t = (SInt64)info->mOutputTime.mSampleTime, end = t + (SInt64)frames; UInt32 n = frames;
        if (n > kRingFrames) { buf += (size_t)(n - kRingFrames) * kChannels; t += (SInt64)(n - kRingFrames); n = kRingFrames; }
        UInt32 pos = (UInt32)((UInt64)t & (kRingFrames - 1)), first = kRingFrames - pos; if (first > n) first = n;
        memcpy(dev->ring + (size_t)pos * kChannels, buf, (size_t)first * fb);
        if (n > first) memcpy(dev->ring, buf + (size_t)first * kChannels, (size_t)(n - first) * fb);
        atomic_store_explicit(&dev->writtenEnd, end, memory_order_release);
    } else if (op == kAudioServerPlugInIOOperationReadInput) {
        SInt64 t = (SInt64)info->mInputTime.mSampleTime, end = atomic_load_explicit(&dev->writtenEnd, memory_order_acquire);
        SInt64 validStart = end > (SInt64)kRingFrames ? end - (SInt64)kRingFrames : 0;
        SInt64 lo = t > validStart ? t : validStart, hi = t + (SInt64)frames < end ? t + (SInt64)frames : end;
        if (lo >= hi) { memset(buf, 0, (size_t)frames * fb); return kAudioHardwareNoError; }
        UInt32 lead = (UInt32)(lo - t), copy = (UInt32)(hi - lo), trail = frames - lead - copy;
        if (lead > 0) memset(buf, 0, (size_t)lead * fb);
        UInt32 pos = (UInt32)((UInt64)lo & (kRingFrames - 1)), first = kRingFrames - pos; if (first > copy) first = copy;
        memcpy(buf + (size_t)lead * kChannels, dev->ring + (size_t)pos * kChannels, (size_t)first * fb);
        if (copy > first) memcpy(buf + (size_t)(lead + first) * kChannels, dev->ring, (size_t)(copy - first) * fb);
        if (trail > 0) memset(buf + (size_t)(lead + copy) * kChannels, 0, (size_t)trail * fb);
    }
    return kAudioHardwareNoError;
}

// ---------- interface table & factory ----------

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, AddDeviceClient, RemoveDeviceClient,
    PerformDeviceConfigurationChange, AbortDeviceConfigurationChange, HasProperty, IsPropertySettable, GetPropertyDataSize,
    GetPropertyData, SetPropertyData, StartIO, StopIO, GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

static HRESULT QueryInterface(void *drv, REFIID uuid, LPVOID *out) {
    (void)drv; if (!out) return E_POINTER;
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, uuid); if (!req) { *out = NULL; return E_OUTOFMEMORY; }
    HRESULT res = E_NOINTERFACE;
    if (CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID)) { atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed); *out = gDriverRef; res = S_OK; }
    else { *out = NULL; }
    CFRelease(req); return res;
}
__attribute__((visibility("default")))
void *UR44Virtual_Create(CFAllocatorRef alloc, CFUUIDRef typeUUID) { (void)alloc; return (typeUUID && CFEqual(typeUUID, kAudioServerPlugInTypeUUID)) ? gDriverRef : NULL; }
