/*
 * test_driver_contract.c
 *
 * In-process contract verification for CasementMicDriver.c exercising:
 *   - CFPlugIn factory entry point, QueryInterface, and exact AddRef/Release counts
 *   - HAL validation edge cases (NULL host, bad config-change device/action,
 *     exact qualifier size on TranslateUIDToDevice, unsupported DoIOOperation)
 *   - Two-device layout (public input IsHidden=0, feed output IsHidden=1)
 *   - Accurate latency reporting (1024 on Input device only; 0 on Feed & streams)
 *   - DeviceCanBeDefaultSystemDevice across Global/Input/Output scopes
 *   - GetZeroTimeStamp returns kAudioHardwareNotRunningError before StartIO
 *   - StartIO / StopIO reference counting & shared monotonic GetZeroTimeStamp
 *   - DoIOOperation loopback from Feed -> Input plus precomputed Volume & Mute
 *
 * Copyright (C) 2026 Casement Contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#include "../CasementMicConfig.h"

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

extern void* CasementMicCreate(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

static UInt32 get_u32(AudioServerPlugInDriverRef driver,
                      AudioObjectID              objID,
                      AudioObjectPropertySelector sel,
                      AudioObjectPropertyScope   scope) {
    AudioObjectPropertyAddress addr = { sel, scope, kAudioObjectPropertyElementMain };
    UInt32 val = 0xDEADBEEFu;
    UInt32 size = sizeof(val);
    assert((*driver)->HasProperty(driver, objID, 0, &addr));
    assert((*driver)->GetPropertyData(driver, objID, 0, &addr, 0, NULL, sizeof(val), &size, &val) == kAudioHardwareNoError);
    assert(size == sizeof(val));
    return val;
}

static Float64 get_f64(AudioServerPlugInDriverRef driver,
                       AudioObjectID              objID,
                       AudioObjectPropertySelector sel,
                       AudioObjectPropertyScope   scope) {
    AudioObjectPropertyAddress addr = { sel, scope, kAudioObjectPropertyElementMain };
    Float64 val = -1.0;
    UInt32 size = sizeof(val);
    assert((*driver)->HasProperty(driver, objID, 0, &addr));
    assert((*driver)->GetPropertyData(driver, objID, 0, &addr, 0, NULL, sizeof(val), &size, &val) == kAudioHardwareNoError);
    assert(size == sizeof(val));
    return val;
}

static void assert_cfstring_eq(AudioServerPlugInDriverRef driver,
                               AudioObjectID              objID,
                               AudioObjectPropertySelector sel,
                               const char*                expected) {
    AudioObjectPropertyAddress addr = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef str = NULL;
    UInt32 size = sizeof(str);
    assert((*driver)->GetPropertyData(driver, objID, 0, &addr, 0, NULL, sizeof(str), &size, &str) == kAudioHardwareNoError);
    assert(str != NULL);
    CFStringRef exp = CFStringCreateWithCString(kCFAllocatorDefault, expected, kCFStringEncodingUTF8);
    assert(CFStringCompare(str, exp, 0) == kCFCompareEqualTo);
    CFRelease(exp);
    CFRelease(str);
}

static AudioObjectID translate_uid(AudioServerPlugInDriverRef driver, const char* uidStr) {
    AudioObjectPropertyAddress addr = {
        kAudioPlugInPropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef uid = CFStringCreateWithCString(kCFAllocatorDefault, uidStr, kCFStringEncodingUTF8);
    AudioObjectID outID = 999u;
    UInt32 size = sizeof(outID);
    OSStatus err = (*driver)->GetPropertyData(driver,
                                              kAudioObjectPlugInObject,
                                              0,
                                              &addr,
                                              sizeof(uid),
                                              &uid,
                                              sizeof(outID),
                                              &size,
                                              &outID);
    CFRelease(uid);
    assert(err == kAudioHardwareNoError);
    assert(size == sizeof(outID));
    return outID;
}

static OSStatus mock_properties_changed(AudioServerPlugInHostRef          inHost,
                                        AudioObjectID                     inObjectID,
                                        UInt32                            inNumberAddresses,
                                        const AudioObjectPropertyAddress* inAddresses) {
    (void)inHost;
    (void)inObjectID;
    (void)inNumberAddresses;
    (void)inAddresses;
    return kAudioHardwareNoError;
}

int main(void) {
    /* Wrong type UUID must fail cleanly. */
    assert(CasementMicCreate(kCFAllocatorDefault, IUnknownUUID) == NULL);

    /* Factory returns refCount = 1. */
    void* raw = CasementMicCreate(kCFAllocatorDefault, kAudioServerPlugInTypeUUID);
    assert(raw != NULL);

    /* QueryInterface increments refCount to 2. */
    AudioServerPlugInDriverRef driver = NULL;
    HRESULT hr = (*(IUnknownVTbl**)raw)->QueryInterface(
        raw,
        CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID),
        (LPVOID*)&driver);
    assert(hr == S_OK && driver != NULL);

    /* Verify exact AddRef/Release sequence. */
    assert((*driver)->AddRef(driver) == 3u);
    assert((*driver)->Release(driver) == 2u);

    /* NULL host must fail Initialize. */
    AudioServerPlugInHostRef nullHost = NULL;
    assert((*driver)->Initialize(driver, nullHost) == kAudioHardwareIllegalOperationError);

    AudioServerPlugInHostInterface host = {
        mock_properties_changed,
        NULL,
        NULL,
        NULL,
        NULL
    };
    assert((*driver)->Initialize(driver, &host) == kAudioHardwareNoError);

    /* Config change validation edge cases. */
    assert((*driver)->PerformDeviceConfigurationChange(driver, 999u, 0ull, NULL) == kAudioHardwareBadObjectError);
    assert((*driver)->AbortDeviceConfigurationChange(driver, 999u, 0ull, NULL) == kAudioHardwareBadObjectError);
    assert((*driver)->PerformDeviceConfigurationChange(driver, kCasementObjectID_InputDevice, 123ull, NULL) == kAudioHardwareUnsupportedOperationError);
    assert((*driver)->AbortDeviceConfigurationChange(driver, kCasementObjectID_FeedDevice, 123ull, NULL) == kAudioHardwareUnsupportedOperationError);

    /* GetZeroTimeStamp before any StartIO must NOT fabricate seed 1. */
    Float64 preSample = -1.0;
    UInt64 preHost = 0ull, preSeed = 0ull;
    assert((*driver)->GetZeroTimeStamp(driver, kCasementObjectID_InputDevice, 1u, &preSample, &preHost, &preSeed) == kAudioHardwareNotRunningError);
    assert(preSeed == 0ull);

    /* Plug-in metadata & device list. */
    assert_cfstring_eq(driver, kAudioObjectPlugInObject, kAudioPlugInPropertyBundleID, CASEMENT_MIC_BUNDLE_ID);
    AudioObjectPropertyAddress devListAddr = {
        kAudioPlugInPropertyDeviceList,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 listSize = 0u;
    assert((*driver)->GetPropertyDataSize(driver, kAudioObjectPlugInObject, 0, &devListAddr, 0, NULL, &listSize) == kAudioHardwareNoError);
    assert(listSize == 2u * sizeof(AudioObjectID));
    AudioObjectID devIDs[2] = { 0, 0 };
    assert((*driver)->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &devListAddr, 0, NULL, listSize, &listSize, devIDs) == kAudioHardwareNoError);
    assert(devIDs[0] == kCasementObjectID_InputDevice);
    assert(devIDs[1] == kCasementObjectID_FeedDevice);

    /* UID lookup resolves public input, hidden feed, unknown -> kAudioObjectUnknown, wrong size -> error. */
    assert(translate_uid(driver, CASEMENT_MIC_INPUT_DEVICE_UID) == kCasementObjectID_InputDevice);
    assert(translate_uid(driver, CASEMENT_MIC_FEED_DEVICE_UID) == kCasementObjectID_FeedDevice);
    assert(translate_uid(driver, "me.drewlevinson.casement.mic.nonexistent") == kAudioObjectUnknown);
    {
        AudioObjectPropertyAddress addr = {
            kAudioPlugInPropertyTranslateUIDToDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        UInt8 oversized[sizeof(CFStringRef) + 4u];
        memset(oversized, 0, sizeof(oversized));
        AudioObjectID outID = 0u;
        UInt32 size = sizeof(outID);
        assert((*driver)->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &addr, sizeof(oversized), oversized, sizeof(outID), &size, &outID) == kAudioHardwareBadPropertySizeError);
    }

    /* Public Input Device checks including reported 1024-frame latency. */
    assert_cfstring_eq(driver, kCasementObjectID_InputDevice, kAudioObjectPropertyName, CASEMENT_MIC_INPUT_DEVICE_NAME);
    assert_cfstring_eq(driver, kCasementObjectID_InputDevice, kAudioObjectPropertyManufacturer, CASEMENT_MIC_MANUFACTURER);
    assert_cfstring_eq(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyModelUID, CASEMENT_MIC_MODEL_UID);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) == 1u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeGlobal) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeInput) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput) == CASEMENT_INPUT_LATENCY_FRAMES);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeGlobal) == CASEMENT_INPUT_LATENCY_FRAMES);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyZeroTimeStampPeriod, kAudioObjectPropertyScopeGlobal) == CASEMENT_ZERO_TIMESTAMP_PERIOD);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyClockDomain, kAudioObjectPropertyScopeGlobal) == CASEMENT_MIC_CLOCK_DOMAIN);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) == kAudioDeviceTransportTypeVirtual);
    assert(get_f64(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal) == 48000.0);

    /* Hidden Feed Output Device checks. */
    assert_cfstring_eq(driver, kCasementObjectID_FeedDevice, kAudioObjectPropertyName, CASEMENT_MIC_FEED_DEVICE_NAME);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal) == 1u);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) == 0u);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) == 0u);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeGlobal) == 0u);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput) == 0u);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) == 0u);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyClockDomain, kAudioObjectPropertyScopeGlobal) == CASEMENT_MIC_CLOCK_DOMAIN);

    /* Stream format & zero stream latency checks (no double-counting). */
    AudioObjectPropertyAddress fmtAddr = {
        kAudioStreamPropertyPhysicalFormat,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioStreamBasicDescription fmt;
    UInt32 fmtSize = sizeof(fmt);
    assert((*driver)->GetPropertyData(driver, kCasementObjectID_InputStream, 0, &fmtAddr, 0, NULL, sizeof(fmt), &fmtSize, &fmt) == kAudioHardwareNoError);
    assert(fmt.mSampleRate == 48000.0);
    assert(fmt.mFormatID == kAudioFormatLinearPCM);
    assert(fmt.mChannelsPerFrame == 1u);
    assert(fmt.mBitsPerChannel == 32u);
    assert(fmt.mBytesPerFrame == 4u);
    assert((fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0u);
    assert((fmt.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0u);

    AudioStreamBasicDescription feedFmt;
    memset(&feedFmt, 0, sizeof(feedFmt));
    fmtSize = sizeof(feedFmt);
    fmtAddr.mSelector = kAudioStreamPropertyVirtualFormat;
    assert((*driver)->GetPropertyData(driver, kCasementObjectID_FeedStream, 0, &fmtAddr, 0, NULL, sizeof(feedFmt), &fmtSize, &feedFmt) == kAudioHardwareNoError);
    assert((feedFmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0u);
    assert((feedFmt.mFormatFlags & kAudioFormatFlagIsNonMixable) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputStream, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal) == 1u);
    assert(get_u32(driver, kCasementObjectID_FeedStream, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputStream, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) == 0u);
    assert(get_u32(driver, kCasementObjectID_FeedStream, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal) == 0u);

    /* WillDoIOOperation checks. */
    Boolean willDo = false, inPlace = false;
    assert((*driver)->WillDoIOOperation(driver, kCasementObjectID_InputDevice, 1u, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace) == kAudioHardwareNoError);
    assert(willDo && inPlace);
    assert((*driver)->WillDoIOOperation(driver, kCasementObjectID_InputDevice, 1u, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace) == kAudioHardwareNoError);
    assert(!willDo);
    assert((*driver)->WillDoIOOperation(driver, kCasementObjectID_FeedDevice, 2u, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace) == kAudioHardwareNoError);
    assert(willDo && inPlace);
    assert((*driver)->WillDoIOOperation(driver, kCasementObjectID_FeedDevice, 2u, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace) == kAudioHardwareNoError);
    assert(!willDo);

    /* StartIO / StopIO ref counting + shared clock seed. */
    assert((*driver)->StartIO(driver, kCasementObjectID_FeedDevice, 1u) == kAudioHardwareNoError);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 1u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 0u);

    /* Balanced StartIO/StopIO under different HAL client IDs must not strand running state. */
    assert((*driver)->StartIO(driver, kCasementObjectID_FeedDevice, 99u) == kAudioHardwareNoError);
    assert((*driver)->StopIO(driver, kCasementObjectID_FeedDevice, 99u) == kAudioHardwareNoError);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 1u);

    Float64 st1 = -1.0, st2 = -1.0;
    UInt64 ht1 = 0, ht2 = 0, seed1 = 0, seed2 = 0;
    assert((*driver)->GetZeroTimeStamp(driver, kCasementObjectID_FeedDevice, 1u, &st1, &ht1, &seed1) == kAudioHardwareNoError);
    assert(seed1 >= 1ull);
    assert((*driver)->StartIO(driver, kCasementObjectID_InputDevice, 2u) == kAudioHardwareNoError);
    assert((*driver)->GetZeroTimeStamp(driver, kCasementObjectID_InputDevice, 2u, &st2, &ht2, &seed2) == kAudioHardwareNoError);
    assert(seed1 == seed2);
    assert(ht2 >= ht1);

    /* Unsupported DoIOOperation returns kAudioHardwareUnsupportedOperationError and zeroes ReadInput buffer. */
    float junk[64];
    for (size_t i = 0u; i < 64u; ++i) {
        junk[i] = 1.0f;
    }
    AudioServerPlugInIOCycleInfo badCycle;
    memset(&badCycle, 0, sizeof(badCycle));
    assert((*driver)->DoIOOperation(driver,
                                    kCasementObjectID_FeedDevice,
                                    kCasementObjectID_FeedStream,
                                    1u,
                                    kAudioServerPlugInIOOperationReadInput,
                                    64u,
                                    &badCycle,
                                    junk,
                                    NULL) == kAudioHardwareUnsupportedOperationError);
    for (size_t i = 0u; i < 64u; ++i) {
        assert(junk[i] == 0.0f);
    }

    /* Single-writer ProcessOutput check: owner passes through, rogue concurrent writer is zeroed. */
    assert((*driver)->WillDoIOOperation(driver, kCasementObjectID_FeedDevice, 1u, kAudioServerPlugInIOOperationProcessOutput, &willDo, &inPlace) == kAudioHardwareNoError);
    assert(willDo && inPlace);

    /* Loopback audio check: write 2048 frames at outputTime=0, read at inputTime=1024 (offset -1024 => 0). */
    float writeBuf[2048];
    float rogueBuf[512];
    float readBuf[512];
    for (UInt32 i = 0u; i < 2048u; ++i) {
        writeBuf[i] = 0.25f + (float)(i % 64u) * 0.005f;
    }
    for (UInt32 i = 0u; i < 512u; ++i) {
        rogueBuf[i] = 0.75f;
    }

    uint64_t now = mach_absolute_time();
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    cycle.mIOCycleCounter = 1ull;
    cycle.mNominalIOBufferFrameSize = 512u;
    cycle.mCurrentTime.mHostTime = now;
    cycle.mOutputTime.mSampleTime = 0.0;
    cycle.mInputTime.mSampleTime = (Float64)CASEMENT_DEFAULT_READ_LATENCY_FRAMES;

    assert((*driver)->DoIOOperation(driver,
                                    kCasementObjectID_FeedDevice,
                                    kCasementObjectID_FeedStream,
                                    1u,
                                    kAudioServerPlugInIOOperationProcessOutput,
                                    512u,
                                    &cycle,
                                    writeBuf,
                                    NULL) == kAudioHardwareNoError);
    assert(fabsf(writeBuf[10] - (0.25f + 10.0f * 0.005f)) < 1e-6f);

    assert((*driver)->DoIOOperation(driver,
                                    kCasementObjectID_FeedDevice,
                                    kCasementObjectID_FeedStream,
                                    99u,
                                    kAudioServerPlugInIOOperationProcessOutput,
                                    512u,
                                    &cycle,
                                    rogueBuf,
                                    NULL) == kAudioHardwareNoError);
    for (UInt32 i = 0u; i < 512u; ++i) {
        assert(rogueBuf[i] == 0.0f);
    }

    assert((*driver)->DoIOOperation(driver,
                                    kCasementObjectID_FeedDevice,
                                    kCasementObjectID_FeedStream,
                                    1u,
                                    kAudioServerPlugInIOOperationWriteMix,
                                    2048u,
                                    &cycle,
                                    writeBuf,
                                    NULL) == kAudioHardwareNoError);

    assert((*driver)->DoIOOperation(driver,
                                    kCasementObjectID_InputDevice,
                                    kCasementObjectID_InputStream,
                                    2u,
                                    kAudioServerPlugInIOOperationReadInput,
                                    512u,
                                    &cycle,
                                    readBuf,
                                    NULL) == kAudioHardwareNoError);

    for (UInt32 i = 0u; i < 512u; ++i) {
        assert(fabsf(readBuf[i] - writeBuf[i]) < 1e-6f);
    }

    /* Mute control silences input immediately. */
    AudioObjectPropertyAddress muteAddr = {
        kAudioBooleanControlPropertyValue,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 muted = 1u;
    assert((*driver)->SetPropertyData(driver, kCasementObjectID_InputMuteControl, 0, &muteAddr, 0, NULL, sizeof(muted), &muted) == kAudioHardwareNoError);
    assert((*driver)->DoIOOperation(driver,
                                    kCasementObjectID_InputDevice,
                                    kCasementObjectID_InputStream,
                                    2u,
                                    kAudioServerPlugInIOOperationReadInput,
                                    512u,
                                    &cycle,
                                    readBuf,
                                    NULL) == kAudioHardwareNoError);
    for (UInt32 i = 0u; i < 512u; ++i) {
        assert(readBuf[i] == 0.0f);
    }

    /* Unmute + halve dB range (scalar 0.5 -> -48 dB ~= 0.00398107 precomputed gain). */
    muted = 0u;
    assert((*driver)->SetPropertyData(driver, kCasementObjectID_InputMuteControl, 0, &muteAddr, 0, NULL, sizeof(muted), &muted) == kAudioHardwareNoError);
    AudioObjectPropertyAddress volAddr = {
        kAudioLevelControlPropertyScalarValue,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    Float32 halfScalar = 0.5f;
    assert((*driver)->SetPropertyData(driver, kCasementObjectID_InputVolumeControl, 0, &volAddr, 0, NULL, sizeof(halfScalar), &halfScalar) == kAudioHardwareNoError);
    assert((*driver)->DoIOOperation(driver,
                                    kCasementObjectID_InputDevice,
                                    kCasementObjectID_InputStream,
                                    2u,
                                    kAudioServerPlugInIOOperationReadInput,
                                    512u,
                                    &cycle,
                                    readBuf,
                                    NULL) == kAudioHardwareNoError);
    float expectedGain = powf(10.0f, -48.0f / 20.0f);
    assert(fabsf(readBuf[0] - (writeBuf[0] * expectedGain)) < 1e-6f);

    /*
     * StopIO on Feed — even if coreaudiod reports a different trailing client ID
     * after overlapping writers — cleanly stops Feed, silences Input, and allows
     * a fresh writer to claim ownership next.
     */
    assert((*driver)->StopIO(driver, kCasementObjectID_FeedDevice, 99u) == kAudioHardwareNoError);
    assert(get_u32(driver, kCasementObjectID_FeedDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 0u);
    assert(get_u32(driver, kCasementObjectID_InputDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal) == 1u);
    assert((*driver)->DoIOOperation(driver,
                                    kCasementObjectID_InputDevice,
                                    kCasementObjectID_InputStream,
                                    2u,
                                    kAudioServerPlugInIOOperationReadInput,
                                    512u,
                                    &cycle,
                                    readBuf,
                                    NULL) == kAudioHardwareNoError);
    for (UInt32 i = 0u; i < 512u; ++i) {
        assert(readBuf[i] == 0.0f);
    }

    assert((*driver)->StopIO(driver, kCasementObjectID_InputDevice, 2u) == kAudioHardwareNoError);

    /* After owner stops feed IO, a different client can become the feed writer. */
    assert((*driver)->StartIO(driver, kCasementObjectID_FeedDevice, 42u) == kAudioHardwareNoError);
    assert((*driver)->StopIO(driver, kCasementObjectID_FeedDevice, 42u) == kAudioHardwareNoError);

    /* Release QueryInterface ref (2 -> 1), then factory ref (1 -> 0). */
    assert((*driver)->Release(driver) == 1u);
    assert((*(IUnknownVTbl**)raw)->Release(raw) == 0u);

    printf("ALL DRIVER CONTRACT TESTS PASSED\n");
    return 0;
}
