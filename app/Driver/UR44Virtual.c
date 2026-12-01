// UR44Virtual: a minimal Core Audio server plug-in that publishes named loopback devices.
// Whatever is played to a device's output can be recorded from its input (2 channels, float32).
// Devices: "UR44 Stream Mix" and "UR44 Chat Mix". No controls, no drivers below it, no kernel code.

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#define kNumDevices 2
#define kChannels 2
#define kRingFrames 65536u                      // loopback storage per device (power of two)
#define kZeroPeriod 16384u                      // frames between zero time stamps
#define kLatencyFrames 0
#define kSafetyFrames 0
#define kPlugInBundleID "local.ur44mixer.UR44Virtual"

enum { kObjPlugIn = kAudioObjectPlugInObject };
static inline AudioObjectID devID(int d) { return (AudioObjectID)(10 * (d + 1)); }
static inline AudioObjectID inStreamID(int d) { return devID(d) + 1; }
static inline AudioObjectID outStreamID(int d) { return devID(d) + 2; }

static const char *const kNames[kNumDevices] = { "UR44 Stream Mix", "UR44 Chat Mix" };
static const char *const kUIDs[kNumDevices] = { "local.ur44mixer.virtual.stream", "local.ur44mixer.virtual.chat" };
static const Float64 kRates[] = { 44100, 48000, 88200, 96000 };
#define kNumRates (sizeof(kRates) / sizeof(kRates[0]))

typedef struct {
    pthread_mutex_t mutex;                      // state changes (never taken on the IO path)
    Float64 sampleRate;
    UInt32 ioClients;
    UInt64 anchorHostTime;
    UInt64 timeStampCount;
    Float64 hostTicksPerFrame;
    Float32 *ring;                              // kRingFrames * kChannels
    _Atomic(SInt64) writtenEnd;                 // sample time just past the newest written frame
} Device;

static Device gDev[kNumDevices];
static AudioServerPlugInHostRef gHost = NULL;
static _Atomic(UInt32) gRefCount = 1;
static mach_timebase_info_data_t gTimebase;

// ---------- helpers ----------

static int deviceIndexForObject(AudioObjectID o, int *kind) {    // kind: 0 device, 1 input stream, 2 output stream
    for (int d = 0; d < kNumDevices; d++) {
        if (o == devID(d)) { *kind = 0; return d; }
        if (o == inStreamID(d)) { *kind = 1; return d; }
        if (o == outStreamID(d)) { *kind = 2; return d; }
    }
    return -1;
}

static AudioStreamBasicDescription formatFor(Float64 rate) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = rate; f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = sizeof(Float32) * kChannels; f.mFramesPerPacket = 1; f.mBytesPerFrame = sizeof(Float32) * kChannels;
    f.mChannelsPerFrame = kChannels; f.mBitsPerChannel = 32;
    return f;
}

static Boolean rateSupported(Float64 r) { for (unsigned i = 0; i < kNumRates; i++) if (kRates[i] == r) return true; return false; }

static void updateTicks(Device *dev) {
    Float64 nsPerFrame = 1e9 / dev->sampleRate;
    dev->hostTicksPerFrame = nsPerFrame * (Float64)gTimebase.denom / (Float64)gTimebase.numer;
}

#define RETURN_VALUE(type, value) do { \
    if (inDataSize < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
    *((type *)outData) = (value); *outDataSize = sizeof(type); return kAudioHardwareNoError; } while (0)

// Copies up to as many items as fit; reports the bytes used.
static OSStatus returnList(const void *items, UInt32 itemSize, UInt32 count, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    UInt32 fit = inDataSize / itemSize; if (fit > count) fit = count;
    memcpy(outData, items, (size_t)fit * itemSize); *outDataSize = fit * itemSize; return kAudioHardwareNoError;
}

// ---------- COM plumbing ----------

static HRESULT QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG AddRef(void *inDriver) { (void)inDriver; return atomic_fetch_add(&gRefCount, 1) + 1; }
static ULONG Release(void *inDriver) { (void)inDriver; UInt32 v = atomic_load(&gRefCount); if (v > 0) v = atomic_fetch_sub(&gRefCount, 1) - 1; return v; }

static OSStatus Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    (void)inDriver; gHost = inHost;
    mach_timebase_info(&gTimebase);
    for (int d = 0; d < kNumDevices; d++) {
        Device *dev = &gDev[d];
        pthread_mutex_init(&dev->mutex, NULL);
        dev->sampleRate = 48000; dev->ioClients = 0; dev->anchorHostTime = 0; dev->timeStampCount = 0;
        if (!dev->ring) dev->ring = (Float32 *)calloc((size_t)kRingFrames * kChannels, sizeof(Float32));
        atomic_store(&dev->writtenEnd, 0);
        updateTicks(dev);
    }
    return kAudioHardwareNoError;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *ci, AudioObjectID *outID) { (void)d; (void)desc; (void)ci; (void)outID; return kAudioHardwareUnsupportedOperationError; }
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID id) { (void)d; (void)id; return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *ci) { (void)d; (void)id; (void)ci; return kAudioHardwareNoError; }
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID id, const AudioServerPlugInClientInfo *ci) { (void)d; (void)id; (void)ci; return kAudioHardwareNoError; }

// The only configuration change is the sample rate; the new rate travels in inChangeAction.
static OSStatus PerformDeviceConfigurationChange(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt64 inChangeAction, void *inChangeInfo) {
    (void)drv; (void)inChangeInfo;
    int kind; int d = deviceIndexForObject(id, &kind);
    if (d < 0 || kind != 0) return kAudioHardwareBadObjectError;
    Float64 rate = (Float64)inChangeAction;
    if (!rateSupported(rate)) return kAudioHardwareBadPropertySizeError;
    Device *dev = &gDev[d];
    pthread_mutex_lock(&dev->mutex);
    dev->sampleRate = rate; updateTicks(dev);
    memset(dev->ring, 0, (size_t)kRingFrames * kChannels * sizeof(Float32)); atomic_store(&dev->writtenEnd, 0);
    pthread_mutex_unlock(&dev->mutex);
    return kAudioHardwareNoError;
}
static OSStatus AbortDeviceConfigurationChange(AudioServerPlugInDriverRef d, AudioObjectID id, UInt64 a, void *i) { (void)d; (void)id; (void)a; (void)i; return kAudioHardwareNoError; }

// ---------- properties ----------

static Boolean HasProperty(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a) {
    (void)drv; (void)pid;
    if (obj == kObjPlugIn) {
        switch (a->mSelector) {
            case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: case kAudioObjectPropertyOwner: case kAudioObjectPropertyManufacturer:
            case kAudioObjectPropertyOwnedObjects: case kAudioPlugInPropertyDeviceList: case kAudioPlugInPropertyTranslateUIDToDevice: case kAudioPlugInPropertyResourceBundle:
                return true;
        }
        return false;
    }
    int kind; int d = deviceIndexForObject(obj, &kind);
    if (d < 0) return false;
    if (kind == 0) {
        switch (a->mSelector) {
            case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: case kAudioObjectPropertyOwner: case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer: case kAudioObjectPropertyOwnedObjects: case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID:
            case kAudioDevicePropertyTransportType: case kAudioDevicePropertyRelatedDevices: case kAudioDevicePropertyClockDomain: case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning: case kAudioDevicePropertyDeviceCanBeDefaultDevice: case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency: case kAudioDevicePropertyStreams: case kAudioObjectPropertyControlList: case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyNominalSampleRate: case kAudioDevicePropertyAvailableNominalSampleRates: case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyZeroTimeStampPeriod: case kAudioDevicePropertyPreferredChannelsForStereo: case kAudioDevicePropertyPreferredChannelLayout:
                return true;
        }
        return false;
    }
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: case kAudioObjectPropertyOwner: case kAudioObjectPropertyOwnedObjects:
        case kAudioStreamPropertyIsActive: case kAudioStreamPropertyDirection: case kAudioStreamPropertyTerminalType: case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency: case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
    }
    return false;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (!HasProperty(drv, obj, pid, a)) return kAudioHardwareUnknownPropertyError;
    int kind = -1; deviceIndexForObject(obj, &kind);
    *out = (kind == 0 && a->mSelector == kAudioDevicePropertyNominalSampleRate)
        || (kind > 0 && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat));
    return kAudioHardwareNoError;
}

static UInt32 streamCountForScope(AudioObjectPropertyScope s) { return s == kAudioObjectPropertyScopeGlobal ? 2 : 1; }

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qSize, const void *q, UInt32 *out) {
    (void)qSize; (void)q;
    if (!HasProperty(drv, obj, pid, a)) return kAudioHardwareUnknownPropertyError;
    int kind = -1; deviceIndexForObject(obj, &kind);
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: *out = sizeof(AudioClassID); break;
        case kAudioObjectPropertyOwner: *out = sizeof(AudioObjectID); break;
        case kAudioObjectPropertyName: case kAudioObjectPropertyManufacturer: case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID:
        case kAudioPlugInPropertyResourceBundle: *out = sizeof(CFStringRef); break;
        case kAudioObjectPropertyOwnedObjects:
            *out = (obj == kObjPlugIn ? kNumDevices : (kind == 0 ? streamCountForScope(a->mScope) : 0)) * sizeof(AudioObjectID); break;
        case kAudioPlugInPropertyDeviceList: *out = kNumDevices * sizeof(AudioObjectID); break;
        case kAudioPlugInPropertyTranslateUIDToDevice: *out = sizeof(AudioObjectID); break;
        case kAudioDevicePropertyRelatedDevices: *out = sizeof(AudioObjectID); break;
        case kAudioDevicePropertyStreams: *out = streamCountForScope(a->mScope) * sizeof(AudioObjectID); break;
        case kAudioObjectPropertyControlList: *out = 0; break;
        case kAudioDevicePropertyNominalSampleRate: *out = sizeof(Float64); break;
        case kAudioDevicePropertyAvailableNominalSampleRates: *out = kNumRates * sizeof(AudioValueRange); break;
        case kAudioDevicePropertyPreferredChannelsForStereo: *out = 2 * sizeof(UInt32); break;
        case kAudioDevicePropertyPreferredChannelLayout: *out = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription)); break;
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: *out = sizeof(AudioStreamBasicDescription); break;
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats: *out = kNumRates * sizeof(AudioStreamRangedDescription); break;
        default: *out = sizeof(UInt32); break;      // every remaining property is a UInt32
    }
    return kAudioHardwareNoError;
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qSize, const void *q, UInt32 inDataSize, UInt32 *outDataSize, void *outData) {
    if (!HasProperty(drv, obj, pid, a)) return kAudioHardwareUnknownPropertyError;
    if (obj == kObjPlugIn) {
        AudioObjectID devs[kNumDevices]; for (int d = 0; d < kNumDevices; d++) devs[d] = devID(d);
        switch (a->mSelector) {
            case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioPlugInClassID);
            case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kAudioObjectUnknown);
            case kAudioObjectPropertyManufacturer: RETURN_VALUE(CFStringRef, CFSTR("EasyMacDSP"));
            case kAudioObjectPropertyOwnedObjects: case kAudioPlugInPropertyDeviceList: return returnList(devs, sizeof(AudioObjectID), kNumDevices, inDataSize, outDataSize, outData);
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                if (qSize < sizeof(CFStringRef) || !q) return kAudioHardwareBadPropertySizeError;
                CFStringRef uid = *(const CFStringRef *)q; AudioObjectID found = kAudioObjectUnknown;
                for (int d = 0; d < kNumDevices; d++) {
                    CFStringRef s = CFStringCreateWithCString(NULL, kUIDs[d], kCFStringEncodingUTF8);
                    if (uid && CFStringCompare(uid, s, 0) == kCFCompareEqualTo) found = devID(d);
                    CFRelease(s);
                }
                RETURN_VALUE(AudioObjectID, found);
            }
            case kAudioPlugInPropertyResourceBundle: RETURN_VALUE(CFStringRef, CFSTR(""));
        }
        return kAudioHardwareUnknownPropertyError;
    }
    int kind; int d = deviceIndexForObject(obj, &kind);
    Device *dev = &gDev[d];
    if (kind == 0) {
        switch (a->mSelector) {
            case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
            case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioDeviceClassID);
            case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, kObjPlugIn);
            case kAudioObjectPropertyName: RETURN_VALUE(CFStringRef, CFStringCreateWithCString(NULL, kNames[d], kCFStringEncodingUTF8));
            case kAudioObjectPropertyManufacturer: RETURN_VALUE(CFStringRef, CFSTR("EasyMacDSP"));
            case kAudioDevicePropertyDeviceUID: RETURN_VALUE(CFStringRef, CFStringCreateWithCString(NULL, kUIDs[d], kCFStringEncodingUTF8));
            case kAudioDevicePropertyModelUID: RETURN_VALUE(CFStringRef, CFSTR("local.ur44mixer.virtual"));
            case kAudioDevicePropertyTransportType: RETURN_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyRelatedDevices: RETURN_VALUE(AudioObjectID, devID(d));
            case kAudioDevicePropertyClockDomain: RETURN_VALUE(UInt32, 0);
            case kAudioDevicePropertyDeviceIsAlive: RETURN_VALUE(UInt32, 1);
            case kAudioDevicePropertyDeviceIsRunning: { pthread_mutex_lock(&dev->mutex); UInt32 r = dev->ioClients > 0; pthread_mutex_unlock(&dev->mutex); RETURN_VALUE(UInt32, r); }
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: RETURN_VALUE(UInt32, 1);
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RETURN_VALUE(UInt32, 0);    // never grab alert sounds
            case kAudioDevicePropertyLatency: RETURN_VALUE(UInt32, kLatencyFrames);
            case kAudioDevicePropertySafetyOffset: RETURN_VALUE(UInt32, kSafetyFrames);
            case kAudioDevicePropertyIsHidden: RETURN_VALUE(UInt32, 0);
            case kAudioDevicePropertyZeroTimeStampPeriod: RETURN_VALUE(UInt32, kZeroPeriod);
            case kAudioObjectPropertyControlList: *outDataSize = 0; return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects: case kAudioDevicePropertyStreams: {
                AudioObjectID ids[2]; UInt32 n = 0;
                if (a->mScope == kAudioObjectPropertyScopeGlobal || a->mScope == kAudioObjectPropertyScopeInput) ids[n++] = inStreamID(d);
                if (a->mScope == kAudioObjectPropertyScopeGlobal || a->mScope == kAudioObjectPropertyScopeOutput) ids[n++] = outStreamID(d);
                return returnList(ids, sizeof(AudioObjectID), n, inDataSize, outDataSize, outData);
            }
            case kAudioDevicePropertyNominalSampleRate: { pthread_mutex_lock(&dev->mutex); Float64 r = dev->sampleRate; pthread_mutex_unlock(&dev->mutex); RETURN_VALUE(Float64, r); }
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                AudioValueRange r[kNumRates]; for (unsigned i = 0; i < kNumRates; i++) { r[i].mMinimum = kRates[i]; r[i].mMaximum = kRates[i]; }
                return returnList(r, sizeof(AudioValueRange), kNumRates, inDataSize, outDataSize, outData);
            }
            case kAudioDevicePropertyPreferredChannelsForStereo: {
                if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                ((UInt32 *)outData)[0] = 1; ((UInt32 *)outData)[1] = 2; *outDataSize = 2 * sizeof(UInt32); return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyPreferredChannelLayout: {
                UInt32 need = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kChannels * sizeof(AudioChannelDescription));
                if (inDataSize < need) return kAudioHardwareBadPropertySizeError;
                AudioChannelLayout *l = (AudioChannelLayout *)outData; memset(l, 0, need);
                l->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions; l->mNumberChannelDescriptions = kChannels;
                l->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left; l->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                *outDataSize = need; return kAudioHardwareNoError;
            }
        }
        return kAudioHardwareUnknownPropertyError;
    }
    // streams
    pthread_mutex_lock(&dev->mutex); Float64 rate = dev->sampleRate; pthread_mutex_unlock(&dev->mutex);
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: RETURN_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: RETURN_VALUE(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: RETURN_VALUE(AudioObjectID, devID(d));
        case kAudioObjectPropertyOwnedObjects: *outDataSize = 0; return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive: RETURN_VALUE(UInt32, 1);
        case kAudioStreamPropertyDirection: RETURN_VALUE(UInt32, kind == 1 ? 1 : 0);
        case kAudioStreamPropertyTerminalType: RETURN_VALUE(UInt32, kind == 1 ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: RETURN_VALUE(UInt32, 1);
        case kAudioStreamPropertyLatency: RETURN_VALUE(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: RETURN_VALUE(AudioStreamBasicDescription, formatFor(rate));
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription r[kNumRates];
            for (unsigned i = 0; i < kNumRates; i++) { r[i].mFormat = formatFor(kRates[i]); r[i].mSampleRateRange.mMinimum = kRates[i]; r[i].mSampleRateRange.mMaximum = kRates[i]; }
            return returnList(r, sizeof(AudioStreamRangedDescription), kNumRates, inDataSize, outDataSize, outData);
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, UInt32 qSize, const void *q, UInt32 inDataSize, const void *inData) {
    (void)pid; (void)qSize; (void)q;
    int kind; int d = deviceIndexForObject(obj, &kind);
    if (d < 0) return kAudioHardwareBadObjectError;
    Float64 rate = 0;
    if (kind == 0 && a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        rate = *(const Float64 *)inData;
    } else if (kind > 0 && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inDataSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription *f = (const AudioStreamBasicDescription *)inData;
        if (f->mFormatID != kAudioFormatLinearPCM || f->mChannelsPerFrame != kChannels || f->mBitsPerChannel != 32) return kAudioDeviceUnsupportedFormatError;
        rate = f->mSampleRate;
    } else return kAudioHardwareUnknownPropertyError;
    if (!rateSupported(rate)) return kAudioHardwareIllegalOperationError;
    Device *dev = &gDev[d];
    pthread_mutex_lock(&dev->mutex); Float64 current = dev->sampleRate; pthread_mutex_unlock(&dev->mutex);
    // The host stops IO, calls PerformDeviceConfigurationChange with the rate, and restarts IO.
    if (rate != current && gHost) return gHost->RequestDeviceConfigurationChange(gHost, devID(d), (UInt64)rate, NULL);
    (void)drv;
    return kAudioHardwareNoError;
}

// ---------- IO ----------

static OSStatus StartIO(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 client) {
    (void)drv; (void)client;
    int kind; int d = deviceIndexForObject(id, &kind);
    if (d < 0 || kind != 0) return kAudioHardwareBadObjectError;
    Device *dev = &gDev[d];
    pthread_mutex_lock(&dev->mutex);
    if (dev->ioClients == 0) {
        dev->anchorHostTime = mach_absolute_time(); dev->timeStampCount = 0;
        memset(dev->ring, 0, (size_t)kRingFrames * kChannels * sizeof(Float32)); atomic_store(&dev->writtenEnd, 0);
    }
    dev->ioClients++;
    pthread_mutex_unlock(&dev->mutex);
    return kAudioHardwareNoError;
}

static OSStatus StopIO(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 client) {
    (void)drv; (void)client;
    int kind; int d = deviceIndexForObject(id, &kind);
    if (d < 0 || kind != 0) return kAudioHardwareBadObjectError;
    Device *dev = &gDev[d];
    pthread_mutex_lock(&dev->mutex);
    if (dev->ioClients > 0) dev->ioClients--;
    pthread_mutex_unlock(&dev->mutex);
    return kAudioHardwareNoError;
}

static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 client, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)drv; (void)client;
    int kind; int d = deviceIndexForObject(id, &kind);
    if (d < 0 || kind != 0) return kAudioHardwareBadObjectError;
    Device *dev = &gDev[d];
    Float64 ticksPerPeriod = dev->hostTicksPerFrame * (Float64)kZeroPeriod;
    UInt64 now = mach_absolute_time();
    UInt64 next = dev->anchorHostTime + (UInt64)((Float64)(dev->timeStampCount + 1) * ticksPerPeriod);
    if (next <= now) dev->timeStampCount++;
    *outSampleTime = (Float64)(dev->timeStampCount * kZeroPeriod);
    *outHostTime = dev->anchorHostTime + (UInt64)((Float64)dev->timeStampCount * ticksPerPeriod);
    *outSeed = 1;
    return kAudioHardwareNoError;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 client, UInt32 op, Boolean *outWillDo, Boolean *outInPlace) {
    (void)drv; (void)id; (void)client;
    *outWillDo = (op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix);
    *outInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus BeginIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info) { (void)drv; (void)id; (void)client; (void)op; (void)frames; (void)info; return kAudioHardwareNoError; }
static OSStatus EndIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID id, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info) { (void)drv; (void)id; (void)client; (void)op; (void)frames; (void)info; return kAudioHardwareNoError; }

static OSStatus DoIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID id, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *info, void *ioMain, void *ioSecondary) {
    (void)drv; (void)stream; (void)client; (void)ioSecondary;
    int kind; int d = deviceIndexForObject(id, &kind);
    if (d < 0 || kind != 0) return kAudioHardwareBadObjectError;
    Device *dev = &gDev[d];
    Float32 *buf = (Float32 *)ioMain;
    if (!buf || !dev->ring) return kAudioHardwareNoError;
    if (op == kAudioServerPlugInIOOperationWriteMix) {
        SInt64 t = (SInt64)info->mOutputTime.mSampleTime;
        for (UInt32 i = 0; i < frames; i++) {
            UInt32 pos = (UInt32)((UInt64)(t + i) & (kRingFrames - 1));
            dev->ring[pos * kChannels] = buf[i * kChannels]; dev->ring[pos * kChannels + 1] = buf[i * kChannels + 1];
        }
        atomic_store(&dev->writtenEnd, t + (SInt64)frames);
    } else if (op == kAudioServerPlugInIOOperationReadInput) {
        SInt64 t = (SInt64)info->mInputTime.mSampleTime;
        SInt64 end = atomic_load(&dev->writtenEnd);
        for (UInt32 i = 0; i < frames; i++) {
            SInt64 st = t + i;
            // Only frames that something actually played recently are returned; everything else is silence.
            if (st >= 0 && st < end && end - st <= (SInt64)kRingFrames) {
                UInt32 pos = (UInt32)((UInt64)st & (kRingFrames - 1));
                buf[i * kChannels] = dev->ring[pos * kChannels]; buf[i * kChannels + 1] = dev->ring[pos * kChannels + 1];
            } else { buf[i * kChannels] = 0; buf[i * kChannels + 1] = 0; }
        }
    }
    return kAudioHardwareNoError;
}

// ---------- interface table and factory ----------

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, AddDeviceClient, RemoveDeviceClient,
    PerformDeviceConfigurationChange, AbortDeviceConfigurationChange, HasProperty, IsPropertySettable, GetPropertyDataSize,
    GetPropertyData, SetPropertyData, StartIO, StopIO, GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation
};
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

static HRESULT QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface) {
    (void)inDriver;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gRefCount, 1); *outInterface = gDriverRef; result = S_OK;
    } else if (outInterface) { *outInterface = NULL; }
    CFRelease(requested);
    return result;
}

__attribute__((visibility("default")))
void *UR44Virtual_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID) {
    (void)allocator;
    if (!CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriverRef;
}
