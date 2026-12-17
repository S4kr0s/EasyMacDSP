// Exercises UR44Virtual without installing it: every property of every object, IO loopback, clock, rate change.
#include "UR44Virtual.c"
#include <stdio.h>
#include <unistd.h>
static int fails = 0;
#define CHECK(c, ...) do { if (!(c)) { fails++; printf("FAIL: " __VA_ARGS__); printf("\n"); } } while (0)

static OSStatus hostPropsChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a) { (void)h; (void)o; (void)n; (void)a; return 0; }
static OSStatus hostRequestChange(AudioServerPlugInHostRef h, AudioObjectID dev, UInt64 action, void *info) { (void)h; return PerformDeviceConfigurationChange(gDriverRef, dev, action, info); }
static AudioServerPlugInHostInterface host = { hostPropsChanged, NULL, NULL, NULL, hostRequestChange };

static const AudioObjectPropertySelector sels[] = {
    kAudioObjectPropertyBaseClass, kAudioObjectPropertyClass, kAudioObjectPropertyOwner, kAudioObjectPropertyName, kAudioObjectPropertyManufacturer,
    kAudioObjectPropertyOwnedObjects, kAudioPlugInPropertyDeviceList, kAudioPlugInPropertyResourceBundle, kAudioDevicePropertyDeviceUID, kAudioDevicePropertyModelUID,
    kAudioDevicePropertyTransportType, kAudioDevicePropertyRelatedDevices, kAudioDevicePropertyClockDomain, kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyDeviceIsRunning,
    kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioDevicePropertyLatency, kAudioDevicePropertyStreams,
    kAudioObjectPropertyControlList, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyAvailableNominalSampleRates,
    kAudioDevicePropertyIsHidden, kAudioDevicePropertyZeroTimeStampPeriod, kAudioDevicePropertyPreferredChannelsForStereo, kAudioDevicePropertyPreferredChannelLayout,
    kAudioStreamPropertyIsActive, kAudioStreamPropertyDirection, kAudioStreamPropertyTerminalType, kAudioStreamPropertyStartingChannel, kAudioStreamPropertyLatency,
    kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyPhysicalFormat, kAudioStreamPropertyAvailableVirtualFormats, kAudioStreamPropertyAvailablePhysicalFormats,
    'xxxx' };

int main(void) {
    void *f = UR44Virtual_Create(NULL, kAudioServerPlugInTypeUUID);
    CHECK(f == gDriverRef, "factory");
    AudioServerPlugInDriverInterface *I = *gDriverRef;
    void *iface = NULL; CHECK(I->QueryInterface(gDriverRef, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &iface) == S_OK && iface == gDriverRef, "QueryInterface");
    CHECK(I->Initialize(gDriverRef, &host) == 0, "Initialize");

    AudioObjectID objs[1 + kNumDevices * 3]; int n = 0; objs[n++] = kObjPlugIn;
    for (int d = 0; d < kNumDevices; d++) { objs[n++] = devID(d); objs[n++] = inStreamID(d); objs[n++] = outStreamID(d); }
    AudioObjectPropertyScope scopes[] = { kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput };
    int props = 0;
    for (int o = 0; o < n; o++) for (unsigned s = 0; s < sizeof(sels) / sizeof(sels[0]); s++) for (int sc = 0; sc < 3; sc++) {
        AudioObjectPropertyAddress a = { sels[s], scopes[sc], 0 };
        if (!I->HasProperty(gDriverRef, objs[o], 0, &a)) { UInt32 z; CHECK(I->GetPropertyDataSize(gDriverRef, objs[o], 0, &a, 0, NULL, &z) != 0, "size of missing property"); continue; }
        UInt32 size = 0xdead; Boolean settable;
        CHECK(I->GetPropertyDataSize(gDriverRef, objs[o], 0, &a, 0, NULL, &size) == 0 && size <= 4096, "size obj %u sel %.4s", objs[o], (char *)&sels[s]);
        CHECK(I->IsPropertySettable(gDriverRef, objs[o], 0, &a, &settable) == 0, "settable");
        char *buf = malloc(size + 1); UInt32 got = 0xdead;       // exact-size buffer: the sanitizer catches any overrun
        OSStatus st = I->GetPropertyData(gDriverRef, objs[o], 0, &a, 0, NULL, size, &got, buf);
        CHECK(st == 0 && got == size, "data obj %u sel %c%c%c%c scope %d: status %d got %u want %u", objs[o], (char)(sels[s] >> 24), (char)(sels[s] >> 16), (char)(sels[s] >> 8), (char)sels[s], sc, (int)st, got, size);
        free(buf); props++;
    }
    printf("properties read: %d\n", props);

    // UID translation
    for (int d = 0; d < kNumDevices; d++) {
        CFStringRef uid = kUIDCF[d]; AudioObjectID out = 0; UInt32 got;
        AudioObjectPropertyAddress a = { kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, 0 };
        CHECK(I->GetPropertyData(gDriverRef, kObjPlugIn, 0, &a, sizeof(uid), &uid, sizeof(out), &got, &out) == 0 && out == devID(d), "translate UID %d", d);
    }

    // IO: play a ramp, record it back, then check that stale audio is not replayed
    AudioObjectID dev = devID(0); enum { N = 512 };
    CHECK(I->StartIO(gDriverRef, dev, 1) == 0, "StartIO");
    Float32 out[N * 2], in[N * 2]; AudioServerPlugInIOCycleInfo info = {0}; int bad = 0;
    for (int cycle = 0; cycle < 300; cycle++) {                       // 300 cycles > ring size: wraps twice
        SInt64 t = (SInt64)cycle * N;
        for (int i = 0; i < N; i++) { out[i * 2] = (Float32)((t + i) % 1000) / 1000.f; out[i * 2 + 1] = -out[i * 2]; }
        info.mOutputTime.mSampleTime = (Float64)t; info.mInputTime.mSampleTime = (Float64)(t - N);   // input lags one cycle
        I->DoIOOperation(gDriverRef, dev, outStreamID(0), 1, kAudioServerPlugInIOOperationWriteMix, N, &info, out, NULL);
        I->DoIOOperation(gDriverRef, dev, inStreamID(0), 1, kAudioServerPlugInIOOperationReadInput, N, &info, in, NULL);
        if (cycle > 0) for (int i = 0; i < N; i++) { Float32 want = (Float32)((t - N + i) % 1000) / 1000.f; if (in[i * 2] != want || in[i * 2 + 1] != -want) bad++; }
        else for (int i = 0; i < N * 2; i++) if (in[i] != 0) bad++;
    }
    CHECK(bad == 0, "loopback mismatches: %d", bad);
    int stale = 0;
    for (int cycle = 300; cycle < 304; cycle++) {                     // writer stopped: reader must get silence after the last written frame
        info.mInputTime.mSampleTime = (Float64)((SInt64)cycle * N);
        I->DoIOOperation(gDriverRef, dev, inStreamID(0), 1, kAudioServerPlugInIOOperationReadInput, N, &info, in, NULL);
        for (int i = 0; i < N * 2; i++) if (in[i] != 0) stale++;
    }
    CHECK(stale == 0, "stale samples replayed: %d", stale);
    // devices are independent
    info.mInputTime.mSampleTime = 0; I->StartIO(gDriverRef, devID(1), 1);
    I->DoIOOperation(gDriverRef, devID(1), inStreamID(1), 1, kAudioServerPlugInIOOperationReadInput, N, &info, in, NULL);
    int leak = 0; for (int i = 0; i < N * 2; i++) if (in[i] != 0) leak++;
    CHECK(leak == 0, "audio leaked between devices");

    // clock: zero time stamps advance by one period at the right pace
    Float64 st0, st1; UInt64 h0, h1, seed;
    I->GetZeroTimeStamp(gDriverRef, dev, 1, &st0, &h0, &seed);
    usleep(400000);                                                   // 0.4 s > one period at 48 kHz (0.341 s)
    I->GetZeroTimeStamp(gDriverRef, dev, 1, &st1, &h1, &seed);
    Float64 ns = (Float64)(h1 - h0) * gTimebase.numer / gTimebase.denom;
    CHECK(st1 - st0 == kZeroPeriod && ns > 0.34e9 && ns < 0.343e9, "zero time stamp: dSample %.0f dHost %.4f s", st1 - st0, ns / 1e9);

    // sample rate change through the host
    Float64 rate = 96000; AudioObjectPropertyAddress ra = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0 }; UInt32 got;
    CHECK(I->SetPropertyData(gDriverRef, dev, 0, &ra, 0, NULL, sizeof(rate), &rate) == 0, "set rate");
    Float64 back = 0; I->GetPropertyData(gDriverRef, dev, 0, &ra, 0, NULL, sizeof(back), &got, &back);
    AudioStreamBasicDescription fmt; AudioObjectPropertyAddress fa = { kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0 };
    I->GetPropertyData(gDriverRef, inStreamID(0), 0, &fa, 0, NULL, sizeof(fmt), &got, &fmt);
    CHECK(back == 96000 && fmt.mSampleRate == 96000, "rate after change %.0f / %.0f", back, fmt.mSampleRate);
    rate = 12345; CHECK(I->SetPropertyData(gDriverRef, dev, 0, &ra, 0, NULL, sizeof(rate), &rate) != 0, "bad rate accepted");
    CHECK(I->StopIO(gDriverRef, dev, 1) == 0 && I->StopIO(gDriverRef, devID(1), 1) == 0, "StopIO");

    // NULL-pointer & edge-case safety
    const AudioObjectPropertyAddress *volatile nullAddr = NULL;
    const AudioServerPlugInIOCycleInfo *volatile nullInfo = NULL;
    Float64 *volatile nullSample = NULL;
    CHECK(I->QueryInterface(gDriverRef, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), NULL) == E_POINTER, "QueryInterface NULL");
    CHECK(UR44Virtual_Create(NULL, NULL) == NULL, "Create NULL");
    CHECK(I->HasProperty(gDriverRef, dev, 0, nullAddr) == false, "HasProperty NULL");
    CHECK(I->DoIOOperation(gDriverRef, dev, outStreamID(0), 1, kAudioServerPlugInIOOperationWriteMix, N, nullInfo, out, NULL) == 0, "DoIO NULL info");
    CHECK(I->GetZeroTimeStamp(gDriverRef, dev, 1, nullSample, &h0, &seed) != 0, "GetZeroTimeStamp NULL");
    // Partial overlap (leading + trailing silence) & ring-wrap boundary read
    CHECK(I->StartIO(gDriverRef, dev, 1) == 0, "StartIO wrap");
    Float32 wbuf[8] = { 1, -1, 2, -2, 3, -3, 4, -4 }, rbuf[16];
    info.mOutputTime.mSampleTime = 0;
    I->DoIOOperation(gDriverRef, dev, outStreamID(0), 1, kAudioServerPlugInIOOperationWriteMix, 2, &info, wbuf, NULL);
    info.mInputTime.mSampleTime = -2;
    I->DoIOOperation(gDriverRef, dev, inStreamID(0), 1, kAudioServerPlugInIOOperationReadInput, 6, &info, rbuf, NULL);
    CHECK(rbuf[0] == 0 && rbuf[3] == 0 && rbuf[4] == 1 && rbuf[5] == -1 && rbuf[6] == 2 && rbuf[7] == -2 && rbuf[8] == 0 && rbuf[11] == 0, "leading+trailing silence");
    info.mOutputTime.mSampleTime = (Float64)(kRingFrames - 2);
    I->DoIOOperation(gDriverRef, dev, outStreamID(0), 1, kAudioServerPlugInIOOperationWriteMix, 4, &info, wbuf, NULL);
    info.mInputTime.mSampleTime = (Float64)(kRingFrames - 4);
    I->DoIOOperation(gDriverRef, dev, inStreamID(0), 1, kAudioServerPlugInIOOperationReadInput, 8, &info, rbuf, NULL);
    CHECK(rbuf[0] == 0 && rbuf[3] == 0 && rbuf[4] == 1 && rbuf[5] == -1 && rbuf[10] == 4 && rbuf[11] == -4 && rbuf[12] == 0 && rbuf[15] == 0, "partial wrap overlap");
    CHECK(I->StopIO(gDriverRef, dev, 1) == 0, "StopIO wrap");

    printf(fails ? "%d FAILURE(S)\n" : "ALL DRIVER CHECKS PASSED\n", fails);
    return fails != 0;
}
