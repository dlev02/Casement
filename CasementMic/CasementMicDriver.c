/*
 * CasementMicDriver.c
 *
 * Standalone CoreAudio AudioServerPlugIn implementing a two-device HAL
 * loopback virtual microphone for Casement:
 *
 *   - Public Input Device ("Casement Microphone", UID: me.drewlevinson.casement.mic.input)
 *     1 input stream (48 kHz, mono, Float32), 0 output streams, IsHidden = 0,
 *     DeviceCanBeDefaultDevice(Input) = 1, DeviceCanBeDefaultSystemDevice = 0.
 *
 *   - Hidden Feed Output Device ("Casement Microphone Feed", UID: me.drewlevinson.casement.mic.feed)
 *     0 input streams, 1 output stream (48 kHz, mono, Float32), IsHidden = 1,
 *     DeviceCanBeDefaultDevice(Output) = 0, DeviceCanBeDefaultSystemDevice = 0.
 *
 * SDK Header Verification (MacOSX27.3.sdk, CoreAudio headers dated Aug 8):
 *   1. AudioHardwareBase.h:716-720 defines kAudioDevicePropertyIsHidden ('hidn'):
 *      A non-zero UInt32 excludes the device from kAudioHardwarePropertyDevices
 *      and prevents it from becoming a default device. Hidden devices are
 *      reachable only by knowing their UID. (That comment still cites the older
 *      name kAudioHardwarePropertyDeviceForUID ('duid') from
 *      AudioHardwareDeprecated.h:203-219.)
 *   2. AudioHardware.h:481-487 & 612 defines the modern replacement
 *      kAudioHardwarePropertyTranslateUIDToDevice ('uidd'), taking a CFStringRef
 *      qualifier and returning AudioObjectID (or kAudioObjectUnknown).
 *   3. AudioHardwareBase.h:372-381 & 406-407 defines kAudioPlugInPropertyDeviceList
 *      and kAudioPlugInPropertyTranslateUIDToDevice ('uidd'). This plug-in lists
 *      both devices on kAudioPlugInPropertyDeviceList and resolves both UIDs on
 *      kAudioPlugInPropertyTranslateUIDToDevice so coreaudiod can hide the feed
 *      device from System Settings while Casement Host looks it up by UID.
 *
 * Note on buffer frame size:
 *   Per AudioServerPlugIn.h, coreaudiod owns kAudioDevicePropertyBufferFrameSize
 *   and kAudioDevicePropertyBufferFrameSizeRange on behalf of client processes,
 *   bounded by the plug-in's kAudioDevicePropertyZeroTimeStampPeriod (16,384
 *   frames here, above the documented 10,923-frame minimum).
 *
 * Note on live coreaudiod verification:
 *   Runtime confirmation that coreaudiod hides the feed device from
 *   kAudioHardwarePropertyDevices while still returning it from
 *   kAudioHardwarePropertyTranslateUIDToDevice requires installing the bundle
 *   into /Library/Audio/Plug-Ins/HAL/ during integration testing.
 *
 * Real-time safety:
 *   GetZeroTimeStamp, BeginIOOperation, DoIOOperation, and EndIOOperation perform
 *   zero memory allocations, zero mutex locks, zero logging, and zero Objective-C
 *   or Swift calls. StartIO/StopIO serialize state changes on stateMutex outside
 *   the IO thread.
 *
 * Copyright (C) 2026 Casement Contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#include "CasementMicConfig.h"
#include "CasementRingBuffer.h"

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* ============================================================================
 * Driver State
 * ========================================================================= */

typedef struct CasementClockSnapshot {
    uint64_t seed;
    uint64_t anchorHostTime;
} CasementClockSnapshot;

typedef struct CasementDriverState {
    /* Non-RT serialization mutex (used in Initialize, StartIO, StopIO, properties). */
    pthread_mutex_t stateMutex;
    bool            mutexInitialized;

    AudioServerPlugInHostRef host;
    _Atomic uint_least32_t   refCount;

    /* Immutable timing constants computed once in Initialize (or first create). */
    mach_timebase_info_data_t timebase;
    double                    hostTicksPerFrame;
    double                    hostTicksPerPeriod;
    uint64_t                  writerStaleHostTicks;

    /* Running IO client counts (protected by stateMutex). */
    uint64_t inputIORunningCount;
    uint64_t feedIORunningCount;

    /* Lock-free atomic flags read by property queries / RT paths. */
    _Atomic uint_least32_t inputDeviceRunning;
    _Atomic uint_least32_t feedDeviceRunning;
    _Atomic uint_least32_t activeFeedClientID;   /* Single active Feed writer in ProcessOutput */
    _Atomic uint_least32_t inputMuted;
    _Atomic uint_least32_t inputVolumeScalarBits; /* IEEE-754 float bits [0, 1] */
    _Atomic uint_least32_t inputVolumeGainBits;   /* Precomputed linear gain bits */

    /* Lock-free clock snapshot (writer = stateMutex in StartIO/StopIO, reader = RT). */
    _Atomic uint_least64_t clockSeq;
    _Atomic uint_least64_t clockSeed;
    _Atomic uint_least64_t anchorHostTime;

    /* Timestamp-indexed multi-reader ring buffer shared between feed and input. */
    CasementRingBuffer ringBuffer;
} CasementDriverState;

static CasementDriverState gState;
static pthread_once_t      gInitOnce = PTHREAD_ONCE_INIT;

/* Forward declaration of interface table. */
static AudioServerPlugInDriverInterface  gDriverInterface;
static AudioServerPlugInDriverInterface* gDriverInterfacePtr = &gDriverInterface;

/* ============================================================================
 * Small Pure Helpers
 * ========================================================================= */

static inline uint32_t casement_float_to_bits(float value) {
    uint32_t bits = 0u;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static inline float casement_bits_to_float(uint32_t bits) {
    float value = 0.0f;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static inline float casement_clamp_float(float value, float lo, float hi) {
    if (value < lo) {
        return lo;
    }
    if (value > hi) {
        return hi;
    }
    return value;
}

static inline float casement_scalar_to_db(float scalar) {
    float s = casement_clamp_float(scalar, 0.0f, 1.0f);
    return CASEMENT_VOLUME_MIN_DB + s * (CASEMENT_VOLUME_MAX_DB - CASEMENT_VOLUME_MIN_DB);
}

static inline float casement_db_to_scalar(float db) {
    float clamped = casement_clamp_float(db, CASEMENT_VOLUME_MIN_DB, CASEMENT_VOLUME_MAX_DB);
    return (clamped - CASEMENT_VOLUME_MIN_DB) / (CASEMENT_VOLUME_MAX_DB - CASEMENT_VOLUME_MIN_DB);
}

static inline float casement_scalar_to_gain(float scalar) {
    float s = casement_clamp_float(scalar, 0.0f, 1.0f);
    if (s <= 0.0f) {
        return 0.0f;
    }
    if (s >= 1.0f) {
        return 1.0f;
    }
    float db = casement_scalar_to_db(s);
    return powf(10.0f, db / 20.0f);
}

static inline int64_t casement_round_sample_time(double sampleTime) {
    if (!isfinite(sampleTime)) {
        return 0;
    }
    double rounded = (sampleTime >= 0.0) ? (sampleTime + 0.5) : (sampleTime - 0.5);
    if (rounded >= (double)INT64_MAX) {
        return INT64_MAX;
    }
    if (rounded <= (double)INT64_MIN) {
        return INT64_MIN;
    }
    return (int64_t)rounded;
}

static void casement_init_once(void) {
    memset(&gState, 0, sizeof(gState));
    if (pthread_mutex_init(&gState.stateMutex, NULL) == 0) {
        gState.mutexInitialized = true;
    }

    mach_timebase_info(&gState.timebase);
    if (gState.timebase.numer == 0u || gState.timebase.denom == 0u) {
        gState.timebase.numer = 1u;
        gState.timebase.denom = 1u;
    }

    double hostTicksPerSecond = 1.0e9 * (double)gState.timebase.denom / (double)gState.timebase.numer;
    gState.hostTicksPerFrame = hostTicksPerSecond / CASEMENT_MIC_SAMPLE_RATE;
    gState.hostTicksPerPeriod = gState.hostTicksPerFrame * (double)CASEMENT_ZERO_TIMESTAMP_PERIOD;
    gState.writerStaleHostTicks = (uint64_t)((double)CASEMENT_WRITER_STALE_TIMEOUT_NS *
                                             (double)gState.timebase.denom /
                                             (double)gState.timebase.numer);

    atomic_init(&gState.refCount, 0u);
    atomic_init(&gState.inputDeviceRunning, 0u);
    atomic_init(&gState.feedDeviceRunning, 0u);
    atomic_init(&gState.activeFeedClientID, 0u);
    atomic_init(&gState.inputMuted, 0u);
    atomic_init(&gState.inputVolumeScalarBits, casement_float_to_bits(1.0f));
    atomic_init(&gState.inputVolumeGainBits, casement_float_to_bits(1.0f));

    atomic_init(&gState.clockSeq, 0ull);
    /* Seed 0 means clock has not started yet; StartIO transitions it to >= 1. */
    atomic_init(&gState.clockSeed, 0ull);
    atomic_init(&gState.anchorHostTime, 0ull);

    casement_ring_buffer_init(&gState.ringBuffer, gState.writerStaleHostTicks);
}

static inline void casement_cpu_pause(void) {
#if defined(__aarch64__) || defined(__arm64__)
    __builtin_arm_yield();
#elif defined(__x86_64__) || defined(__i386__)
    __builtin_ia32_pause();
#endif
}

static void casement_publish_clock_anchor_locked(uint64_t seed, uint64_t anchorHostTime) {
    uint64_t seq = atomic_load_explicit(&gState.clockSeq, memory_order_relaxed);
    atomic_store_explicit(&gState.clockSeq, seq + 1ull, memory_order_relaxed);
    /*
     * ARM64 requires an explicit release fence AFTER the odd sequence store
     * (before relaxed payload stores); stlr alone only orders prior accesses.
     */
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&gState.clockSeed, seed, memory_order_relaxed);
    atomic_store_explicit(&gState.anchorHostTime, anchorHostTime, memory_order_relaxed);
    atomic_store_explicit(&gState.clockSeq, seq + 2ull, memory_order_release);
}

static bool casement_read_clock_snapshot_rt(CasementClockSnapshot* outSnapshot) {
    for (unsigned int attempt = 0; attempt < 64u; ++attempt) {
        uint64_t seq1 = atomic_load_explicit(&gState.clockSeq, memory_order_acquire);
        if ((seq1 & 1ull) != 0ull) {
            casement_cpu_pause();
            continue;
        }
        uint64_t seed = atomic_load_explicit(&gState.clockSeed, memory_order_relaxed);
        uint64_t anchor = atomic_load_explicit(&gState.anchorHostTime, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        uint64_t seq2 = atomic_load_explicit(&gState.clockSeq, memory_order_relaxed);
        if (seq1 == seq2) {
            if (seed == 0ull) {
                return false;
            }
            outSnapshot->seed = seed;
            outSnapshot->anchorHostTime = anchor;
            return true;
        }
        casement_cpu_pause();
    }
    return false;
}

static void casement_fill_stream_format(AudioStreamBasicDescription* outFormat) {
    memset(outFormat, 0, sizeof(*outFormat));
    outFormat->mSampleRate = CASEMENT_MIC_SAMPLE_RATE;
    outFormat->mFormatID = kAudioFormatLinearPCM;
    outFormat->mFormatFlags = kAudioFormatFlagIsFloat |
                              kAudioFormatFlagsNativeEndian |
                              kAudioFormatFlagIsPacked;
    outFormat->mBytesPerPacket = CASEMENT_MIC_BYTES_PER_FRAME;
    outFormat->mFramesPerPacket = 1u;
    outFormat->mBytesPerFrame = CASEMENT_MIC_BYTES_PER_FRAME;
    outFormat->mChannelsPerFrame = CASEMENT_MIC_CHANNELS;
    outFormat->mBitsPerChannel = CASEMENT_MIC_BITS_PER_CHANNEL;
    outFormat->mReserved = 0u;
}

static bool casement_is_valid_object(AudioObjectID objectID) {
    switch (objectID) {
        case kCasementObjectID_PlugIn:
        case kCasementObjectID_InputDevice:
        case kCasementObjectID_InputStream:
        case kCasementObjectID_InputVolumeControl:
        case kCasementObjectID_InputMuteControl:
        case kCasementObjectID_FeedDevice:
        case kCasementObjectID_FeedStream:
            return true;
        default:
            return false;
    }
}

static bool casement_object_is_class_or_subclass(AudioObjectID objectID, AudioClassID filterClassID) {
    if (filterClassID == kAudioObjectClassID || filterClassID == kAudioObjectClassIDWildcard) {
        return true;
    }

    switch (objectID) {
        case kCasementObjectID_PlugIn:
            return filterClassID == kAudioPlugInClassID;
        case kCasementObjectID_InputDevice:
        case kCasementObjectID_FeedDevice:
            return filterClassID == kAudioDeviceClassID;
        case kCasementObjectID_InputStream:
        case kCasementObjectID_FeedStream:
            return filterClassID == kAudioStreamClassID;
        case kCasementObjectID_InputVolumeControl:
            return filterClassID == kAudioVolumeControlClassID ||
                   filterClassID == kAudioLevelControlClassID ||
                   filterClassID == kAudioControlClassID;
        case kCasementObjectID_InputMuteControl:
            return filterClassID == kAudioMuteControlClassID ||
                   filterClassID == kAudioBooleanControlClassID ||
                   filterClassID == kAudioControlClassID;
        default:
            return false;
    }
}

static bool casement_object_matches_qualifier(AudioObjectID  objectID,
                                              UInt32         qualifierDataSize,
                                              const void*    qualifierData) {
    UInt32 count = qualifierDataSize / (UInt32)sizeof(AudioClassID);
    if (count == 0u || qualifierData == NULL) {
        return true;
    }
    const AudioClassID* classes = (const AudioClassID*)qualifierData;
    for (UInt32 i = 0; i < count; ++i) {
        if (casement_object_is_class_or_subclass(objectID, classes[i])) {
            return true;
        }
    }
    return false;
}

static UInt32 casement_collect_owned_objects(AudioObjectID             parentID,
                                             AudioObjectPropertyScope  scope,
                                             UInt32                    qualifierDataSize,
                                             const void*               qualifierData,
                                             AudioObjectID*            outIDs,
                                             UInt32                    maxCount) {
    AudioObjectID candidates[4];
    UInt32 candidateCount = 0u;

    if (parentID == kCasementObjectID_PlugIn) {
        if (scope == kAudioObjectPropertyScopeGlobal) {
            candidates[candidateCount++] = kCasementObjectID_InputDevice;
            candidates[candidateCount++] = kCasementObjectID_FeedDevice;
        }
    } else if (parentID == kCasementObjectID_InputDevice) {
        if (scope == kAudioObjectPropertyScopeGlobal ||
            scope == kAudioObjectPropertyScopeInput) {
            candidates[candidateCount++] = kCasementObjectID_InputStream;
            candidates[candidateCount++] = kCasementObjectID_InputVolumeControl;
            candidates[candidateCount++] = kCasementObjectID_InputMuteControl;
        }
    } else if (parentID == kCasementObjectID_FeedDevice) {
        if (scope == kAudioObjectPropertyScopeGlobal ||
            scope == kAudioObjectPropertyScopeOutput) {
            candidates[candidateCount++] = kCasementObjectID_FeedStream;
        }
    }

    UInt32 written = 0u;
    for (UInt32 i = 0; i < candidateCount; ++i) {
        if (casement_object_matches_qualifier(candidates[i], qualifierDataSize, qualifierData)) {
            if (outIDs != NULL && written < maxCount) {
                outIDs[written] = candidates[i];
            }
            ++written;
        }
    }
    return written;
}

static OSStatus casement_copy_cfstring_property(const char* cString,
                                                UInt32      inDataSize,
                                                UInt32*     outDataSize,
                                                void*       outData) {
    if (inDataSize < sizeof(CFStringRef)) {
        return kAudioHardwareBadPropertySizeError;
    }
    CFStringRef str = CFStringCreateWithCString(kCFAllocatorDefault, cString, kCFStringEncodingUTF8);
    if (str == NULL) {
        return kAudioHardwareUnspecifiedError;
    }
    *(CFStringRef*)outData = str;
    *outDataSize = (UInt32)sizeof(CFStringRef);
    return kAudioHardwareNoError;
}

static OSStatus casement_write_u32(UInt32 value, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDataSize < sizeof(UInt32)) {
        return kAudioHardwareBadPropertySizeError;
    }
    *(UInt32*)outData = value;
    *outDataSize = (UInt32)sizeof(UInt32);
    return kAudioHardwareNoError;
}

static OSStatus casement_write_f32(Float32 value, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDataSize < sizeof(Float32)) {
        return kAudioHardwareBadPropertySizeError;
    }
    *(Float32*)outData = value;
    *outDataSize = (UInt32)sizeof(Float32);
    return kAudioHardwareNoError;
}

static OSStatus casement_write_f64(Float64 value, UInt32 inDataSize, UInt32* outDataSize, void* outData) {
    if (inDataSize < sizeof(Float64)) {
        return kAudioHardwareBadPropertySizeError;
    }
    *(Float64*)outData = value;
    *outDataSize = (UInt32)sizeof(Float64);
    return kAudioHardwareNoError;
}

/* ============================================================================
 * IUnknown Methods
 * ========================================================================= */

static HRESULT Casement_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    (void)inDriver;

    if (outInterface == NULL) {
        return E_POINTER;
    }
    *outInterface = NULL;

    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, inUUID);
    if (requested == NULL) {
        return E_NOINTERFACE;
    }

    Boolean match = CFEqual(requested, IUnknownUUID) ||
                    CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);

    if (!match) {
        return E_NOINTERFACE;
    }

    atomic_fetch_add_explicit(&gState.refCount, 1u, memory_order_relaxed);
    *outInterface = &gDriverInterfacePtr;
    return S_OK;
}

static ULONG Casement_AddRef(void* inDriver) {
    (void)inDriver;
    uint32_t prev = atomic_fetch_add_explicit(&gState.refCount, 1u, memory_order_relaxed);
    return (ULONG)(prev + 1u);
}

static ULONG Casement_Release(void* inDriver) {
    (void)inDriver;
    uint32_t current = atomic_load_explicit(&gState.refCount, memory_order_relaxed);
    while (current > 0u) {
        if (atomic_compare_exchange_weak_explicit(&gState.refCount,
                                                  &current,
                                                  current - 1u,
                                                  memory_order_relaxed,
                                                  memory_order_relaxed)) {
            return (ULONG)(current - 1u);
        }
    }
    return 0u;
}

/* ============================================================================
 * Basic Plug-In Operations
 * ========================================================================= */

static OSStatus Casement_Initialize(AudioServerPlugInDriverRef inDriver,
                                    AudioServerPlugInHostRef   inHost) {
    (void)inDriver;
    if (inHost == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    pthread_once(&gInitOnce, casement_init_once);
    if (!gState.mutexInitialized) {
        return kAudioHardwareUnspecifiedError;
    }

    pthread_mutex_lock(&gState.stateMutex);
    gState.host = inHost;
    pthread_mutex_unlock(&gState.stateMutex);
    return kAudioHardwareNoError;
}

static OSStatus Casement_CreateDevice(AudioServerPlugInDriverRef          inDriver,
                                      CFDictionaryRef                     inDescription,
                                      const AudioServerPlugInClientInfo*  inClientInfo,
                                      AudioObjectID*                      outDeviceObjectID) {
    (void)inDriver;
    (void)inDescription;
    (void)inClientInfo;
    if (outDeviceObjectID != NULL) {
        *outDeviceObjectID = kAudioObjectUnknown;
    }
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Casement_DestroyDevice(AudioServerPlugInDriverRef inDriver,
                                       AudioObjectID              inDeviceObjectID) {
    (void)inDriver;
    (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Casement_AddDeviceClient(AudioServerPlugInDriverRef         inDriver,
                                         AudioObjectID                      inDeviceObjectID,
                                         const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver;
    (void)inClientInfo;
    if (inDeviceObjectID != kCasementObjectID_InputDevice &&
        inDeviceObjectID != kCasementObjectID_FeedDevice) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareNoError;
}

static OSStatus Casement_RemoveDeviceClient(AudioServerPlugInDriverRef         inDriver,
                                            AudioObjectID                      inDeviceObjectID,
                                            const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver;
    if (inDeviceObjectID != kCasementObjectID_InputDevice &&
        inDeviceObjectID != kCasementObjectID_FeedDevice) {
        return kAudioHardwareBadObjectError;
    }
    if (inDeviceObjectID == kCasementObjectID_FeedDevice &&
        inClientInfo != NULL &&
        inClientInfo->mClientID != 0u) {
        uint_least32_t expected = (uint_least32_t)inClientInfo->mClientID;
        atomic_compare_exchange_strong_explicit(&gState.activeFeedClientID,
                                                &expected,
                                                0u,
                                                memory_order_acq_rel,
                                                memory_order_relaxed);
    }
    return kAudioHardwareNoError;
}

static OSStatus Casement_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                          AudioObjectID              inDeviceObjectID,
                                                          UInt64                     inChangeAction,
                                                          void*                      inChangeInfo) {
    (void)inDriver;
    (void)inChangeAction;
    (void)inChangeInfo;
    if (inDeviceObjectID != kCasementObjectID_InputDevice &&
        inDeviceObjectID != kCasementObjectID_FeedDevice) {
        return kAudioHardwareBadObjectError;
    }
    /* This plug-in never requests configuration changes; reject unknown actions. */
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Casement_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver,
                                                        AudioObjectID              inDeviceObjectID,
                                                        UInt64                     inChangeAction,
                                                        void*                      inChangeInfo) {
    (void)inDriver;
    (void)inChangeAction;
    (void)inChangeInfo;
    if (inDeviceObjectID != kCasementObjectID_InputDevice &&
        inDeviceObjectID != kCasementObjectID_FeedDevice) {
        return kAudioHardwareBadObjectError;
    }
    return kAudioHardwareUnsupportedOperationError;
}

/* ============================================================================
 * Property Queries: HasProperty / IsPropertySettable
 * ========================================================================= */

static Boolean Casement_HasProperty_PlugIn(const AudioObjectPropertyAddress* addr) {
    if (addr->mElement != kAudioObjectPropertyElementMain) {
        return false;
    }
    if (addr->mScope != kAudioObjectPropertyScopeGlobal) {
        return false;
    }
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyBundleID:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyClockDeviceList:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
            return true;
        default:
            return false;
    }
}

static Boolean Casement_HasProperty_Device(AudioObjectID                     deviceID,
                                           const AudioObjectPropertyAddress* addr) {
    bool isInputDevice = (deviceID == kCasementObjectID_InputDevice);

    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
        case kAudioDevicePropertyWantsControlsRestored:
        case kAudioDevicePropertyWantsStreamFormatsRestored:
            return (addr->mScope == kAudioObjectPropertyScopeGlobal &&
                    addr->mElement == kAudioObjectPropertyElementMain);

        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            return ((addr->mScope == kAudioObjectPropertyScopeGlobal ||
                     addr->mScope == kAudioObjectPropertyScopeInput ||
                     addr->mScope == kAudioObjectPropertyScopeOutput) &&
                    addr->mElement == kAudioObjectPropertyElementMain);

        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
            if (addr->mElement != kAudioObjectPropertyElementMain) {
                return false;
            }
            if (isInputDevice) {
                return (addr->mScope == kAudioObjectPropertyScopeInput);
            }
            return (addr->mScope == kAudioObjectPropertyScopeOutput);

        default:
            return false;
    }
}

static Boolean Casement_HasProperty_Stream(const AudioObjectPropertyAddress* addr) {
    if (addr->mScope != kAudioObjectPropertyScopeGlobal ||
        addr->mElement != kAudioObjectPropertyElementMain) {
        return false;
    }
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
        default:
            return false;
    }
}

static Boolean Casement_HasProperty_VolumeControl(const AudioObjectPropertyAddress* addr) {
    if (addr->mScope != kAudioObjectPropertyScopeGlobal ||
        addr->mElement != kAudioObjectPropertyElementMain) {
        return false;
    }
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyDecibelRange:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return true;
        default:
            return false;
    }
}

static Boolean Casement_HasProperty_MuteControl(const AudioObjectPropertyAddress* addr) {
    if (addr->mScope != kAudioObjectPropertyScopeGlobal ||
        addr->mElement != kAudioObjectPropertyElementMain) {
        return false;
    }
    switch (addr->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioBooleanControlPropertyValue:
            return true;
        default:
            return false;
    }
}

static Boolean Casement_HasProperty(AudioServerPlugInDriverRef        inDriver,
                                    AudioObjectID                     inObjectID,
                                    pid_t                             inClientProcessID,
                                    const AudioObjectPropertyAddress* inAddress) {
    (void)inDriver;
    (void)inClientProcessID;
    if (inAddress == NULL) {
        return false;
    }

    switch (inObjectID) {
        case kCasementObjectID_PlugIn:
            return Casement_HasProperty_PlugIn(inAddress);
        case kCasementObjectID_InputDevice:
        case kCasementObjectID_FeedDevice:
            return Casement_HasProperty_Device(inObjectID, inAddress);
        case kCasementObjectID_InputStream:
        case kCasementObjectID_FeedStream:
            return Casement_HasProperty_Stream(inAddress);
        case kCasementObjectID_InputVolumeControl:
            return Casement_HasProperty_VolumeControl(inAddress);
        case kCasementObjectID_InputMuteControl:
            return Casement_HasProperty_MuteControl(inAddress);
        default:
            return false;
    }
}

static OSStatus Casement_IsPropertySettable(AudioServerPlugInDriverRef        inDriver,
                                            AudioObjectID                     inObjectID,
                                            pid_t                             inClientProcessID,
                                            const AudioObjectPropertyAddress* inAddress,
                                            Boolean*                          outIsSettable) {
    (void)inDriver;
    (void)inClientProcessID;
    if (inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!casement_is_valid_object(inObjectID)) {
        return kAudioHardwareBadObjectError;
    }
    if (!Casement_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    *outIsSettable = false;
    if (inObjectID == kCasementObjectID_InputVolumeControl &&
        (inAddress->mSelector == kAudioLevelControlPropertyScalarValue ||
         inAddress->mSelector == kAudioLevelControlPropertyDecibelValue)) {
        *outIsSettable = true;
    } else if (inObjectID == kCasementObjectID_InputMuteControl &&
               inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        *outIsSettable = true;
    }
    return kAudioHardwareNoError;
}

/* ============================================================================
 * Property Size Queries: GetPropertyDataSize
 * ========================================================================= */

static OSStatus Casement_GetPropertyDataSize(AudioServerPlugInDriverRef        inDriver,
                                             AudioObjectID                     inObjectID,
                                             pid_t                             inClientProcessID,
                                             const AudioObjectPropertyAddress* inAddress,
                                             UInt32                            inQualifierDataSize,
                                             const void*                       inQualifierData,
                                             UInt32*                           outDataSize) {
    (void)inClientProcessID;
    if (inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!casement_is_valid_object(inObjectID)) {
        return kAudioHardwareBadObjectError;
    }
    if (!Casement_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    *outDataSize = 0u;
    AudioObjectPropertySelector sel = inAddress->mSelector;

    if (inObjectID == kCasementObjectID_PlugIn) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
                *outDataSize = (UInt32)sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwner:
            case kAudioPlugInPropertyTranslateUIDToDevice:
            case kAudioPlugInPropertyTranslateUIDToBox:
            case kAudioPlugInPropertyTranslateUIDToClockDevice:
                *outDataSize = (UInt32)sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer:
            case kAudioPlugInPropertyBundleID:
                *outDataSize = (UInt32)sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects: {
                UInt32 count = casement_collect_owned_objects(inObjectID,
                                                              inAddress->mScope,
                                                              inQualifierDataSize,
                                                              inQualifierData,
                                                              NULL,
                                                              0u);
                *outDataSize = count * (UInt32)sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            }
            case kAudioPlugInPropertyDeviceList:
                *outDataSize = 2u * (UInt32)sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioPlugInPropertyBoxList:
            case kAudioPlugInPropertyClockDeviceList:
                *outDataSize = 0u;
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (inObjectID == kCasementObjectID_InputDevice ||
        inObjectID == kCasementObjectID_FeedDevice) {
        bool isInputDevice = (inObjectID == kCasementObjectID_InputDevice);
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
                *outDataSize = (UInt32)sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwner:
            case kAudioDevicePropertyRelatedDevices:
                *outDataSize = (UInt32)sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer:
            case kAudioDevicePropertyDeviceUID:
            case kAudioDevicePropertyModelUID:
                *outDataSize = (UInt32)sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwnedObjects: {
                UInt32 count = casement_collect_owned_objects(inObjectID,
                                                              inAddress->mScope,
                                                              inQualifierDataSize,
                                                              inQualifierData,
                                                              NULL,
                                                              0u);
                *outDataSize = count * (UInt32)sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            }
            case kAudioObjectPropertyControlList:
                if (isInputDevice &&
                    (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                     inAddress->mScope == kAudioObjectPropertyScopeInput)) {
                    *outDataSize = 2u * (UInt32)sizeof(AudioObjectID);
                } else {
                    *outDataSize = 0u;
                }
                return kAudioHardwareNoError;
            case kAudioDevicePropertyStreams: {
                bool hasStream = (isInputDevice &&
                                  (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                                   inAddress->mScope == kAudioObjectPropertyScopeInput)) ||
                                 (!isInputDevice &&
                                  (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                                   inAddress->mScope == kAudioObjectPropertyScopeOutput));
                *outDataSize = hasStream ? (UInt32)sizeof(AudioObjectID) : 0u;
                return kAudioHardwareNoError;
            }
            case kAudioDevicePropertyTransportType:
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceIsAlive:
            case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyIsHidden:
            case kAudioDevicePropertyZeroTimeStampPeriod:
            case kAudioDevicePropertyClockAlgorithm:
            case kAudioDevicePropertyClockIsStable:
            case kAudioDevicePropertyWantsControlsRestored:
            case kAudioDevicePropertyWantsStreamFormatsRestored:
                *outDataSize = (UInt32)sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyNominalSampleRate:
                *outDataSize = (UInt32)sizeof(Float64);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyAvailableNominalSampleRates:
                *outDataSize = (UInt32)sizeof(AudioValueRange);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelsForStereo:
                *outDataSize = 2u * (UInt32)sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioDevicePropertyPreferredChannelLayout:
                *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                        sizeof(AudioChannelDescription));
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (inObjectID == kCasementObjectID_InputStream ||
        inObjectID == kCasementObjectID_FeedStream) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
                *outDataSize = (UInt32)sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwner:
                *outDataSize = (UInt32)sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyName:
                *outDataSize = (UInt32)sizeof(CFStringRef);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
                *outDataSize = (UInt32)sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                *outDataSize = (UInt32)sizeof(AudioStreamBasicDescription);
                return kAudioHardwareNoError;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                *outDataSize = (UInt32)sizeof(AudioStreamRangedDescription);
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (inObjectID == kCasementObjectID_InputVolumeControl) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
                *outDataSize = (UInt32)sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwner:
                *outDataSize = (UInt32)sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioControlPropertyScope:
            case kAudioControlPropertyElement:
                *outDataSize = (UInt32)sizeof(UInt32);
                return kAudioHardwareNoError;
            case kAudioLevelControlPropertyScalarValue:
            case kAudioLevelControlPropertyDecibelValue:
            case kAudioLevelControlPropertyConvertScalarToDecibels:
            case kAudioLevelControlPropertyConvertDecibelsToScalar:
                *outDataSize = (UInt32)sizeof(Float32);
                return kAudioHardwareNoError;
            case kAudioLevelControlPropertyDecibelRange:
                *outDataSize = (UInt32)sizeof(AudioValueRange);
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    if (inObjectID == kCasementObjectID_InputMuteControl) {
        switch (sel) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
                *outDataSize = (UInt32)sizeof(AudioClassID);
                return kAudioHardwareNoError;
            case kAudioObjectPropertyOwner:
                *outDataSize = (UInt32)sizeof(AudioObjectID);
                return kAudioHardwareNoError;
            case kAudioControlPropertyScope:
            case kAudioControlPropertyElement:
            case kAudioBooleanControlPropertyValue:
                *outDataSize = (UInt32)sizeof(UInt32);
                return kAudioHardwareNoError;
            default:
                return kAudioHardwareUnknownPropertyError;
        }
    }

    return kAudioHardwareBadObjectError;
}

/* ============================================================================
 * Property Reads: GetPropertyData
 * ========================================================================= */

static OSStatus Casement_GetPropertyData_PlugIn(const AudioObjectPropertyAddress* inAddress,
                                                UInt32                            inQualifierDataSize,
                                                const void*                       inQualifierData,
                                                UInt32                            inDataSize,
                                                UInt32*                           outDataSize,
                                                void*                             outData) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return casement_write_u32(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return casement_write_u32(kAudioPlugInClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return casement_write_u32(kAudioObjectUnknown, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyName:
            return casement_copy_cfstring_property(CASEMENT_MIC_INPUT_DEVICE_NAME, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyManufacturer:
            return casement_copy_cfstring_property(CASEMENT_MIC_MANUFACTURER, inDataSize, outDataSize, outData);
        case kAudioPlugInPropertyBundleID:
            return casement_copy_cfstring_property(CASEMENT_MIC_BUNDLE_ID, inDataSize, outDataSize, outData);

        case kAudioObjectPropertyOwnedObjects: {
            UInt32 maxItems = inDataSize / (UInt32)sizeof(AudioObjectID);
            UInt32 total = casement_collect_owned_objects(kCasementObjectID_PlugIn,
                                                          inAddress->mScope,
                                                          inQualifierDataSize,
                                                          inQualifierData,
                                                          (AudioObjectID*)outData,
                                                          maxItems);
            UInt32 returned = (total < maxItems) ? total : maxItems;
            *outDataSize = returned * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioPlugInPropertyDeviceList: {
            AudioObjectID devices[2] = {
                kCasementObjectID_InputDevice,
                kCasementObjectID_FeedDevice
            };
            UInt32 maxItems = inDataSize / (UInt32)sizeof(AudioObjectID);
            UInt32 count = (maxItems < 2u) ? maxItems : 2u;
            memcpy(outData, devices, count * sizeof(AudioObjectID));
            *outDataSize = count * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (inQualifierDataSize != sizeof(CFStringRef) || inQualifierData == NULL) {
                return kAudioHardwareBadPropertySizeError;
            }
            if (inDataSize < sizeof(AudioObjectID)) {
                return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef uid = *(const CFStringRef*)inQualifierData;
            AudioObjectID resolved = kAudioObjectUnknown;
            if (uid != NULL) {
                if (CFStringCompare(uid, CFSTR(CASEMENT_MIC_INPUT_DEVICE_UID), 0) == kCFCompareEqualTo) {
                    resolved = kCasementObjectID_InputDevice;
                } else if (CFStringCompare(uid, CFSTR(CASEMENT_MIC_FEED_DEVICE_UID), 0) == kCFCompareEqualTo) {
                    /* Resolve hidden feed device directly by UID for Casement Host. */
                    resolved = kCasementObjectID_FeedDevice;
                }
            }
            *(AudioObjectID*)outData = resolved;
            *outDataSize = (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
            *outDataSize = 0u;
            return kAudioHardwareNoError;

        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice:
            return casement_write_u32(kAudioObjectUnknown, inDataSize, outDataSize, outData);

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Casement_GetPropertyData_Device(AudioObjectID                     deviceID,
                                                const AudioObjectPropertyAddress* inAddress,
                                                UInt32                            inQualifierDataSize,
                                                const void*                       inQualifierData,
                                                UInt32                            inDataSize,
                                                UInt32*                           outDataSize,
                                                void*                             outData) {
    bool isInputDevice = (deviceID == kCasementObjectID_InputDevice);

    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return casement_write_u32(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return casement_write_u32(kAudioDeviceClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return casement_write_u32(kCasementObjectID_PlugIn, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyName:
            return casement_copy_cfstring_property(isInputDevice ? CASEMENT_MIC_INPUT_DEVICE_NAME
                                                                 : CASEMENT_MIC_FEED_DEVICE_NAME,
                                                   inDataSize,
                                                   outDataSize,
                                                   outData);
        case kAudioObjectPropertyManufacturer:
            return casement_copy_cfstring_property(CASEMENT_MIC_MANUFACTURER, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceUID:
            return casement_copy_cfstring_property(isInputDevice ? CASEMENT_MIC_INPUT_DEVICE_UID
                                                                 : CASEMENT_MIC_FEED_DEVICE_UID,
                                                   inDataSize,
                                                   outDataSize,
                                                   outData);
        case kAudioDevicePropertyModelUID:
            return casement_copy_cfstring_property(CASEMENT_MIC_MODEL_UID, inDataSize, outDataSize, outData);

        case kAudioObjectPropertyOwnedObjects: {
            UInt32 maxItems = inDataSize / (UInt32)sizeof(AudioObjectID);
            UInt32 total = casement_collect_owned_objects(deviceID,
                                                          inAddress->mScope,
                                                          inQualifierDataSize,
                                                          inQualifierData,
                                                          (AudioObjectID*)outData,
                                                          maxItems);
            UInt32 returned = (total < maxItems) ? total : maxItems;
            *outDataSize = returned * (UInt32)sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioObjectPropertyControlList:
            if (isInputDevice &&
                (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                 inAddress->mScope == kAudioObjectPropertyScopeInput)) {
                AudioObjectID controls[2] = {
                    kCasementObjectID_InputVolumeControl,
                    kCasementObjectID_InputMuteControl
                };
                UInt32 maxItems = inDataSize / (UInt32)sizeof(AudioObjectID);
                UInt32 count = (maxItems < 2u) ? maxItems : 2u;
                memcpy(outData, controls, count * sizeof(AudioObjectID));
                *outDataSize = count * (UInt32)sizeof(AudioObjectID);
            } else {
                *outDataSize = 0u;
            }
            return kAudioHardwareNoError;

        case kAudioDevicePropertyStreams: {
            bool hasStream = (isInputDevice &&
                              (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                               inAddress->mScope == kAudioObjectPropertyScopeInput)) ||
                             (!isInputDevice &&
                              (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                               inAddress->mScope == kAudioObjectPropertyScopeOutput));
            if (hasStream) {
                if (inDataSize < sizeof(AudioObjectID)) {
                    return kAudioHardwareBadPropertySizeError;
                }
                *(AudioObjectID*)outData = isInputDevice ? kCasementObjectID_InputStream
                                                         : kCasementObjectID_FeedStream;
                *outDataSize = (UInt32)sizeof(AudioObjectID);
            } else {
                *outDataSize = 0u;
            }
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyTransportType:
            return casement_write_u32(kAudioDeviceTransportTypeVirtual, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyRelatedDevices:
            /* Report only self so clients never pair the hidden feed with the public mic. */
            return casement_write_u32(deviceID, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockDomain:
            return casement_write_u32(CASEMENT_MIC_CLOCK_DOMAIN, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceIsAlive:
            return casement_write_u32(1u, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceIsRunning: {
            uint32_t running = isInputDevice
                                   ? atomic_load_explicit(&gState.inputDeviceRunning, memory_order_acquire)
                                   : atomic_load_explicit(&gState.feedDeviceRunning, memory_order_acquire);
            return casement_write_u32((running != 0u) ? 1u : 0u, inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: {
            UInt32 canBeDefault = 0u;
            if (isInputDevice && inAddress->mScope == kAudioObjectPropertyScopeInput) {
                canBeDefault = 1u;
            }
            return casement_write_u32(canBeDefault, inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            return casement_write_u32(0u, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyLatency: {
            /*
             * Report the ring read offset once on the public Input device
             * (stream latency stays 0 because CoreAudio adds device + stream).
             * Live coreaudiod timing separation will be measured once installed.
             */
            UInt32 latency = 0u;
            if (isInputDevice &&
                (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                 inAddress->mScope == kAudioObjectPropertyScopeInput)) {
                latency = CASEMENT_INPUT_LATENCY_FRAMES;
            }
            return casement_write_u32(latency, inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertySafetyOffset:
            return casement_write_u32(isInputDevice ? CASEMENT_INPUT_SAFETY_OFFSET_FRAMES
                                                    : CASEMENT_FEED_SAFETY_OFFSET_FRAMES,
                                      inDataSize,
                                      outDataSize,
                                      outData);
        case kAudioDevicePropertyNominalSampleRate:
            return casement_write_f64(CASEMENT_MIC_SAMPLE_RATE, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            if (inDataSize < sizeof(AudioValueRange)) {
                return kAudioHardwareBadPropertySizeError;
            }
            AudioValueRange range = { CASEMENT_MIC_SAMPLE_RATE, CASEMENT_MIC_SAMPLE_RATE };
            *(AudioValueRange*)outData = range;
            *outDataSize = (UInt32)sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyIsHidden:
            return casement_write_u32(isInputDevice ? 0u : 1u, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyWantsControlsRestored:
            return casement_write_u32(isInputDevice ? 1u : 0u, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyWantsStreamFormatsRestored:
            return casement_write_u32(0u, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return casement_write_u32(CASEMENT_ZERO_TIMESTAMP_PERIOD, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockAlgorithm:
            return casement_write_u32(kAudioDeviceClockAlgorithmRaw, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockIsStable:
            return casement_write_u32(1u, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2u * sizeof(UInt32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            UInt32* channels = (UInt32*)outData;
            channels[0] = 1u;
            channels[1] = 1u;
            *outDataSize = 2u * (UInt32)sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 required = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                       sizeof(AudioChannelDescription));
            if (inDataSize < required) {
                return kAudioHardwareBadPropertySizeError;
            }
            AudioChannelLayout* layout = (AudioChannelLayout*)outData;
            memset(layout, 0, required);
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout->mNumberChannelDescriptions = 1u;
            layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
            *outDataSize = required;
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Casement_GetPropertyData_Stream(AudioObjectID                     streamID,
                                                const AudioObjectPropertyAddress* inAddress,
                                                UInt32                            inDataSize,
                                                UInt32*                           outDataSize,
                                                void*                             outData) {
    bool isInputStream = (streamID == kCasementObjectID_InputStream);

    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return casement_write_u32(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return casement_write_u32(kAudioStreamClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return casement_write_u32(isInputStream ? kCasementObjectID_InputDevice
                                                    : kCasementObjectID_FeedDevice,
                                      inDataSize,
                                      outDataSize,
                                      outData);
        case kAudioObjectPropertyName:
            return casement_copy_cfstring_property(isInputStream ? CASEMENT_MIC_INPUT_STREAM_NAME
                                                                 : CASEMENT_MIC_FEED_STREAM_NAME,
                                                   inDataSize,
                                                   outDataSize,
                                                   outData);
        case kAudioStreamPropertyIsActive:
            return casement_write_u32(1u, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyDirection:
            /* CoreAudio: 1 = input stream, 0 = output stream. */
            return casement_write_u32(isInputStream ? 1u : 0u, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyTerminalType:
            return casement_write_u32(isInputStream ? kAudioStreamTerminalTypeMicrophone
                                                    : kAudioStreamTerminalTypeLine,
                                      inDataSize,
                                      outDataSize,
                                      outData);
        case kAudioStreamPropertyStartingChannel:
            return casement_write_u32(1u, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyLatency:
            /* Keep stream latency 0 so CoreAudio does not double-count device latency. */
            return casement_write_u32(0u, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            if (inDataSize < sizeof(AudioStreamBasicDescription)) {
                return kAudioHardwareBadPropertySizeError;
            }
            casement_fill_stream_format((AudioStreamBasicDescription*)outData);
            *outDataSize = (UInt32)sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            if (inDataSize < sizeof(AudioStreamRangedDescription)) {
                return kAudioHardwareBadPropertySizeError;
            }
            AudioStreamRangedDescription* desc = (AudioStreamRangedDescription*)outData;
            casement_fill_stream_format(&desc->mFormat);
            desc->mSampleRateRange.mMinimum = CASEMENT_MIC_SAMPLE_RATE;
            desc->mSampleRateRange.mMaximum = CASEMENT_MIC_SAMPLE_RATE;
            *outDataSize = (UInt32)sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Casement_GetPropertyData_VolumeControl(const AudioObjectPropertyAddress* inAddress,
                                                       UInt32                            inDataSize,
                                                       UInt32*                           outDataSize,
                                                       void*                             outData) {
    float scalar = casement_bits_to_float(
        atomic_load_explicit(&gState.inputVolumeScalarBits, memory_order_relaxed));

    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return casement_write_u32(kAudioLevelControlClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return casement_write_u32(kAudioVolumeControlClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return casement_write_u32(kCasementObjectID_InputDevice, inDataSize, outDataSize, outData);
        case kAudioControlPropertyScope:
            return casement_write_u32(kAudioObjectPropertyScopeInput, inDataSize, outDataSize, outData);
        case kAudioControlPropertyElement:
            return casement_write_u32(kAudioObjectPropertyElementMain, inDataSize, outDataSize, outData);
        case kAudioLevelControlPropertyScalarValue:
            return casement_write_f32(scalar, inDataSize, outDataSize, outData);
        case kAudioLevelControlPropertyDecibelValue:
            return casement_write_f32(casement_scalar_to_db(scalar), inDataSize, outDataSize, outData);
        case kAudioLevelControlPropertyDecibelRange: {
            if (inDataSize < sizeof(AudioValueRange)) {
                return kAudioHardwareBadPropertySizeError;
            }
            AudioValueRange range = { CASEMENT_VOLUME_MIN_DB, CASEMENT_VOLUME_MAX_DB };
            *(AudioValueRange*)outData = range;
            *outDataSize = (UInt32)sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }
        case kAudioLevelControlPropertyConvertScalarToDecibels: {
            if (inDataSize < sizeof(Float32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            Float32 input = *(const Float32*)outData;
            return casement_write_f32(casement_scalar_to_db(input), inDataSize, outDataSize, outData);
        }
        case kAudioLevelControlPropertyConvertDecibelsToScalar: {
            if (inDataSize < sizeof(Float32)) {
                return kAudioHardwareBadPropertySizeError;
            }
            Float32 input = *(const Float32*)outData;
            return casement_write_f32(casement_db_to_scalar(input), inDataSize, outDataSize, outData);
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Casement_GetPropertyData_MuteControl(const AudioObjectPropertyAddress* inAddress,
                                                     UInt32                            inDataSize,
                                                     UInt32*                           outDataSize,
                                                     void*                             outData) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return casement_write_u32(kAudioBooleanControlClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return casement_write_u32(kAudioMuteControlClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return casement_write_u32(kCasementObjectID_InputDevice, inDataSize, outDataSize, outData);
        case kAudioControlPropertyScope:
            return casement_write_u32(kAudioObjectPropertyScopeInput, inDataSize, outDataSize, outData);
        case kAudioControlPropertyElement:
            return casement_write_u32(kAudioObjectPropertyElementMain, inDataSize, outDataSize, outData);
        case kAudioBooleanControlPropertyValue: {
            uint32_t muted = atomic_load_explicit(&gState.inputMuted, memory_order_relaxed);
            return casement_write_u32((muted != 0u) ? 1u : 0u, inDataSize, outDataSize, outData);
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Casement_GetPropertyData(AudioServerPlugInDriverRef        inDriver,
                                         AudioObjectID                     inObjectID,
                                         pid_t                             inClientProcessID,
                                         const AudioObjectPropertyAddress* inAddress,
                                         UInt32                            inQualifierDataSize,
                                         const void*                       inQualifierData,
                                         UInt32                            inDataSize,
                                         UInt32*                           outDataSize,
                                         void*                             outData) {
    (void)inClientProcessID;
    if (inAddress == NULL || outDataSize == NULL || (inDataSize > 0u && outData == NULL)) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!casement_is_valid_object(inObjectID)) {
        return kAudioHardwareBadObjectError;
    }
    if (!Casement_HasProperty(inDriver, inObjectID, inClientProcessID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }

    switch (inObjectID) {
        case kCasementObjectID_PlugIn:
            return Casement_GetPropertyData_PlugIn(inAddress,
                                                   inQualifierDataSize,
                                                   inQualifierData,
                                                   inDataSize,
                                                   outDataSize,
                                                   outData);
        case kCasementObjectID_InputDevice:
        case kCasementObjectID_FeedDevice:
            return Casement_GetPropertyData_Device(inObjectID,
                                                   inAddress,
                                                   inQualifierDataSize,
                                                   inQualifierData,
                                                   inDataSize,
                                                   outDataSize,
                                                   outData);
        case kCasementObjectID_InputStream:
        case kCasementObjectID_FeedStream:
            return Casement_GetPropertyData_Stream(inObjectID, inAddress, inDataSize, outDataSize, outData);
        case kCasementObjectID_InputVolumeControl:
            return Casement_GetPropertyData_VolumeControl(inAddress, inDataSize, outDataSize, outData);
        case kCasementObjectID_InputMuteControl:
            return Casement_GetPropertyData_MuteControl(inAddress, inDataSize, outDataSize, outData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

/* ============================================================================
 * Property Writes: SetPropertyData
 * ========================================================================= */

static OSStatus Casement_SetPropertyData(AudioServerPlugInDriverRef        inDriver,
                                         AudioObjectID                     inObjectID,
                                         pid_t                             inClientProcessID,
                                         const AudioObjectPropertyAddress* inAddress,
                                         UInt32                            inQualifierDataSize,
                                         const void*                       inQualifierData,
                                         UInt32                            inDataSize,
                                         const void*                       inData) {
    (void)inQualifierDataSize;
    (void)inQualifierData;
    if (inAddress == NULL || inData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    Boolean settable = false;
    OSStatus status = Casement_IsPropertySettable(inDriver, inObjectID, inClientProcessID, inAddress, &settable);
    if (status != kAudioHardwareNoError) {
        return status;
    }
    if (!settable) {
        return kAudioHardwareUnsupportedOperationError;
    }

    AudioServerPlugInHostRef host = NULL;
    bool notifyVolume = false;
    bool notifyMute = false;

    if (inObjectID == kCasementObjectID_InputVolumeControl) {
        if (inDataSize != sizeof(Float32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        Float32 raw = *(const Float32*)inData;
        if (!isfinite(raw)) {
            return kAudioHardwareIllegalOperationError;
        }
        float scalar = (inAddress->mSelector == kAudioLevelControlPropertyScalarValue)
                           ? casement_clamp_float(raw, 0.0f, 1.0f)
                           : casement_db_to_scalar(raw);
        float gain = casement_scalar_to_gain(scalar);

        pthread_mutex_lock(&gState.stateMutex);
        uint32_t newBits = casement_float_to_bits(scalar);
        uint32_t oldBits = atomic_exchange_explicit(&gState.inputVolumeScalarBits,
                                                    newBits,
                                                    memory_order_relaxed);
        /* Precompute linear gain here so DoIOOperation never calls powf on RT thread. */
        atomic_store_explicit(&gState.inputVolumeGainBits,
                              casement_float_to_bits(gain),
                              memory_order_relaxed);
        host = gState.host;
        notifyVolume = (oldBits != newBits);
        pthread_mutex_unlock(&gState.stateMutex);
    } else if (inObjectID == kCasementObjectID_InputMuteControl) {
        if (inDataSize != sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        uint32_t newMute = (*(const UInt32*)inData != 0u) ? 1u : 0u;

        pthread_mutex_lock(&gState.stateMutex);
        uint32_t oldMute = atomic_exchange_explicit(&gState.inputMuted,
                                                    newMute,
                                                    memory_order_relaxed);
        host = gState.host;
        notifyMute = (oldMute != newMute);
        pthread_mutex_unlock(&gState.stateMutex);
    }

    /* Notify CoreAudio host outside stateMutex to avoid re-entrancy deadlocks. */
    if (host != NULL && host->PropertiesChanged != NULL) {
        if (notifyVolume) {
            AudioObjectPropertyAddress changed[2] = {
                { kAudioLevelControlPropertyScalarValue,  kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
            };
            host->PropertiesChanged(host, kCasementObjectID_InputVolumeControl, 2u, changed);
        }
        if (notifyMute) {
            AudioObjectPropertyAddress changed[1] = {
                { kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
            };
            host->PropertiesChanged(host, kCasementObjectID_InputMuteControl, 1u, changed);
        }
    }

    return kAudioHardwareNoError;
}

/* ============================================================================
 * IO Lifecycle (Non-Real-Time): StartIO / StopIO / WillDoIOOperation
 * ========================================================================= */

static OSStatus Casement_StartIO(AudioServerPlugInDriverRef inDriver,
                                 AudioObjectID              inDeviceObjectID,
                                 UInt32                     inClientID) {
    (void)inDriver;

    if (inDeviceObjectID != kCasementObjectID_InputDevice &&
        inDeviceObjectID != kCasementObjectID_FeedDevice) {
        return kAudioHardwareBadObjectError;
    }

    pthread_once(&gInitOnce, casement_init_once);
    if (!gState.mutexInitialized) {
        return kAudioHardwareUnspecifiedError;
    }
    uint64_t now = mach_absolute_time();

    pthread_mutex_lock(&gState.stateMutex);

    uint64_t totalBefore = gState.inputIORunningCount + gState.feedIORunningCount;
    if (totalBefore == 0ull) {
        uint64_t nextSeed = atomic_load_explicit(&gState.clockSeed, memory_order_relaxed) + 1ull;
        if (nextSeed == 0ull) {
            nextSeed = 1ull;
        }
        casement_publish_clock_anchor_locked(nextSeed, now);
    }

    if (inDeviceObjectID == kCasementObjectID_InputDevice) {
        if (gState.inputIORunningCount == 0ull) {
            atomic_store_explicit(&gState.inputDeviceRunning, 1u, memory_order_release);
        }
        ++gState.inputIORunningCount;
    } else {
        if (gState.feedIORunningCount == 0ull) {
            /*
             * coreaudiod invokes StartIO on the 0->1 device transition and may
             * pass clientID 0 or the initiating client's ID. Single-writer audio
             * isolation is enforced per-client in ProcessOutput (plus Hog Mode
             * in the host), so StartIO/StopIO never reject by client ID.
             */
            atomic_store_explicit(&gState.activeFeedClientID,
                                  (uint_least32_t)inClientID,
                                  memory_order_release);
            casement_ring_buffer_set_feed_running(&gState.ringBuffer, true, now);
            atomic_store_explicit(&gState.feedDeviceRunning, 1u, memory_order_release);
        }
        ++gState.feedIORunningCount;
    }

    pthread_mutex_unlock(&gState.stateMutex);
    return kAudioHardwareNoError;
}

static OSStatus Casement_StopIO(AudioServerPlugInDriverRef inDriver,
                                AudioObjectID              inDeviceObjectID,
                                UInt32                     inClientID) {
    (void)inDriver;
    (void)inClientID;

    if (inDeviceObjectID != kCasementObjectID_InputDevice &&
        inDeviceObjectID != kCasementObjectID_FeedDevice) {
        return kAudioHardwareBadObjectError;
    }

    pthread_once(&gInitOnce, casement_init_once);
    if (!gState.mutexInitialized) {
        return kAudioHardwareUnspecifiedError;
    }
    uint64_t now = mach_absolute_time();

    pthread_mutex_lock(&gState.stateMutex);

    if (inDeviceObjectID == kCasementObjectID_InputDevice) {
        if (gState.inputIORunningCount > 0ull) {
            --gState.inputIORunningCount;
            if (gState.inputIORunningCount == 0ull) {
                atomic_store_explicit(&gState.inputDeviceRunning, 0u, memory_order_release);
            }
        }
    } else {
        if (gState.feedIORunningCount > 0ull) {
            --gState.feedIORunningCount;
            if (gState.feedIORunningCount == 0ull) {
                atomic_store_explicit(&gState.activeFeedClientID, 0u, memory_order_release);
                /* Immediately silence all readers when the feed stops. */
                casement_ring_buffer_set_feed_running(&gState.ringBuffer, false, now);
                atomic_store_explicit(&gState.feedDeviceRunning, 0u, memory_order_release);
            }
        }
    }

    pthread_mutex_unlock(&gState.stateMutex);
    return kAudioHardwareNoError;
}

static OSStatus Casement_WillDoIOOperation(AudioServerPlugInDriverRef inDriver,
                                           AudioObjectID              inDeviceObjectID,
                                           UInt32                     inClientID,
                                           UInt32                     inOperationID,
                                           Boolean*                   outWillDo,
                                           Boolean*                   outWillDoInPlace) {
    (void)inDriver;
    (void)inClientID;
    if (outWillDo == NULL || outWillDoInPlace == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    *outWillDo = false;
    *outWillDoInPlace = true;

    if (inDeviceObjectID == kCasementObjectID_InputDevice) {
        if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
            *outWillDo = true;
            *outWillDoInPlace = true;
        }
        return kAudioHardwareNoError;
    }

    if (inDeviceObjectID == kCasementObjectID_FeedDevice) {
        if (inOperationID == kAudioServerPlugInIOOperationProcessOutput ||
            inOperationID == kAudioServerPlugInIOOperationWriteMix) {
            *outWillDo = true;
            *outWillDoInPlace = true;
        }
        return kAudioHardwareNoError;
    }

    return kAudioHardwareBadObjectError;
}

/* ============================================================================
 * Real-Time IO Path (STRICTLY: no locks, no allocations, no logging, no ObjC)
 * ========================================================================= */

static OSStatus Casement_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver,
                                          AudioObjectID              inDeviceObjectID,
                                          UInt32                     inClientID,
                                          Float64*                   outSampleTime,
                                          UInt64*                    outHostTime,
                                          UInt64*                    outSeed) {
    (void)inDriver;
    (void)inClientID;

    if (inDeviceObjectID != kCasementObjectID_InputDevice &&
        inDeviceObjectID != kCasementObjectID_FeedDevice) {
        return kAudioHardwareBadObjectError;
    }
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    CasementClockSnapshot clock;
    if (!casement_read_clock_snapshot_rt(&clock) || gState.hostTicksPerPeriod <= 0.0) {
        /* Never fabricate a bogus seed (CoreAudio treats seed changes as discontinuities). */
        return kAudioHardwareNotRunningError;
    }

    uint64_t now = mach_absolute_time();
    uint64_t elapsed = (now >= clock.anchorHostTime) ? (now - clock.anchorHostTime) : 0ull;
    uint64_t periodIndex = (uint64_t)((double)elapsed / gState.hostTicksPerPeriod);

    *outSampleTime = (Float64)periodIndex * (Float64)CASEMENT_ZERO_TIMESTAMP_PERIOD;
    *outHostTime = clock.anchorHostTime + (uint64_t)((double)periodIndex * gState.hostTicksPerPeriod);
    *outSeed = clock.seed;
    return kAudioHardwareNoError;
}

static OSStatus Casement_BeginIOOperation(AudioServerPlugInDriverRef          inDriver,
                                          AudioObjectID                       inDeviceObjectID,
                                          UInt32                              inClientID,
                                          UInt32                              inOperationID,
                                          UInt32                              inIOBufferFrameSize,
                                          const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static OSStatus Casement_DoIOOperation(AudioServerPlugInDriverRef          inDriver,
                                       AudioObjectID                       inDeviceObjectID,
                                       AudioObjectID                       inStreamObjectID,
                                       UInt32                              inClientID,
                                       UInt32                              inOperationID,
                                       UInt32                              inIOBufferFrameSize,
                                       const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                                       void*                               ioMainBuffer,
                                       void*                               ioSecondaryBuffer) {
    (void)inDriver;
    (void)inClientID;
    (void)ioSecondaryBuffer;

    if (inIOBufferFrameSize == 0u || ioMainBuffer == NULL || inIOCycleInfo == NULL) {
        return kAudioHardwareNoError;
    }

    uint64_t nowHostTime = (inIOCycleInfo->mCurrentTime.mHostTime != 0ull)
                               ? inIOCycleInfo->mCurrentTime.mHostTime
                               : mach_absolute_time();

    if (inDeviceObjectID == kCasementObjectID_FeedDevice &&
        inStreamObjectID == kCasementObjectID_FeedStream &&
        inOperationID == kAudioServerPlugInIOOperationProcessOutput) {
        /*
         * Enforce single-writer audio isolation before coreaudiod mixes client
         * output buffers into WriteMix: only the active owner client's samples
         * pass through; any concurrent writer's buffer is zeroed in-place.
         */
        uint_least32_t owner = atomic_load_explicit(&gState.activeFeedClientID, memory_order_acquire);
        if (owner == 0u && inClientID != 0u) {
            uint_least32_t expected = 0u;
            if (atomic_compare_exchange_strong_explicit(&gState.activeFeedClientID,
                                                        &expected,
                                                        (uint_least32_t)inClientID,
                                                        memory_order_acq_rel,
                                                        memory_order_acquire)) {
                owner = (uint_least32_t)inClientID;
            } else {
                owner = expected;
            }
        }
        if (owner != 0u && (uint_least32_t)inClientID != owner) {
            memset(ioMainBuffer, 0, (size_t)inIOBufferFrameSize * CASEMENT_MIC_BYTES_PER_FRAME);
        }
        return kAudioHardwareNoError;
    }

    if (inDeviceObjectID == kCasementObjectID_FeedDevice &&
        inStreamObjectID == kCasementObjectID_FeedStream &&
        inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        int64_t writeStart = casement_round_sample_time(inIOCycleInfo->mOutputTime.mSampleTime);
        casement_ring_buffer_write(&gState.ringBuffer,
                                   writeStart,
                                   (const float*)ioMainBuffer,
                                   (size_t)inIOBufferFrameSize,
                                   nowHostTime);
        return kAudioHardwareNoError;
    }

    if (inDeviceObjectID == kCasementObjectID_InputDevice &&
        inStreamObjectID == kCasementObjectID_InputStream &&
        inOperationID == kAudioServerPlugInIOOperationReadInput) {
        float* out = (float*)ioMainBuffer;
        uint32_t muted = atomic_load_explicit(&gState.inputMuted, memory_order_relaxed);
        if (muted != 0u) {
            memset(out, 0, (size_t)inIOBufferFrameSize * sizeof(float));
            return kAudioHardwareNoError;
        }

        int64_t baseSampleTime = casement_round_sample_time(inIOCycleInfo->mInputTime.mSampleTime);
        int64_t readStart = (baseSampleTime > (INT64_MIN + CASEMENT_DEFAULT_READ_LATENCY_FRAMES))
                                ? (baseSampleTime - CASEMENT_DEFAULT_READ_LATENCY_FRAMES)
                                : INT64_MIN;

        size_t copied = casement_ring_buffer_read(&gState.ringBuffer,
                                                  readStart,
                                                  out,
                                                  (size_t)inIOBufferFrameSize,
                                                  nowHostTime);

        if (copied > 0u) {
            float gain = casement_bits_to_float(
                atomic_load_explicit(&gState.inputVolumeGainBits, memory_order_relaxed));
            if (gain == 0.0f) {
                memset(out, 0, (size_t)inIOBufferFrameSize * sizeof(float));
            } else if (gain != 1.0f) {
                for (UInt32 i = 0u; i < inIOBufferFrameSize; ++i) {
                    out[i] *= gain;
                }
            }
        }
        return kAudioHardwareNoError;
    }

    if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
        memset(ioMainBuffer, 0, (size_t)inIOBufferFrameSize * sizeof(float));
    }
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus Casement_EndIOOperation(AudioServerPlugInDriverRef          inDriver,
                                        AudioObjectID                       inDeviceObjectID,
                                        UInt32                              inClientID,
                                        UInt32                              inOperationID,
                                        UInt32                              inIOBufferFrameSize,
                                        const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver;
    (void)inDeviceObjectID;
    (void)inClientID;
    (void)inOperationID;
    (void)inIOBufferFrameSize;
    (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

/* ============================================================================
 * Interface Table and CFPlugIn Factory Entry Point
 * ========================================================================= */

static AudioServerPlugInDriverInterface gDriverInterface = {
    /* _reserved */
    NULL,
    /* IUnknown */
    Casement_QueryInterface,
    Casement_AddRef,
    Casement_Release,
    /* Basic Operations */
    Casement_Initialize,
    Casement_CreateDevice,
    Casement_DestroyDevice,
    Casement_AddDeviceClient,
    Casement_RemoveDeviceClient,
    Casement_PerformDeviceConfigurationChange,
    Casement_AbortDeviceConfigurationChange,
    /* Property Operations */
    Casement_HasProperty,
    Casement_IsPropertySettable,
    Casement_GetPropertyDataSize,
    Casement_GetPropertyData,
    Casement_SetPropertyData,
    /* IO Operations */
    Casement_StartIO,
    Casement_StopIO,
    Casement_GetZeroTimeStamp,
    Casement_WillDoIOOperation,
    Casement_BeginIOOperation,
    Casement_DoIOOperation,
    Casement_EndIOOperation
};

__attribute__((visibility("default")))
void* CasementMicCreate(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    pthread_once(&gInitOnce, casement_init_once);
    if (!gState.mutexInitialized) {
        return NULL;
    }

    if (inRequestedTypeUUID == NULL) {
        return NULL;
    }
    if (!CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }

    atomic_fetch_add_explicit(&gState.refCount, 1u, memory_order_relaxed);
    return &gDriverInterfacePtr;
}
