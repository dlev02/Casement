/*
 * CasementMicConfig.h
 *
 * Shared identifiers, audio format constants, and sizing parameters for the
 * Casement CoreAudio virtual microphone AudioServerPlugIn (CasementMic.driver).
 *
 * Copyright (C) 2026 Casement Contributors
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#ifndef CASEMENT_MIC_CONFIG_H
#define CASEMENT_MIC_CONFIG_H

#include <stdint.h>

/* Bundle and CFPlugIn factory identifiers. */
#define CASEMENT_MIC_BUNDLE_ID        "me.drewlevinson.casement.mic.driver"
#define CASEMENT_MIC_FACTORY_UUID_STR "C923A24D-AFC2-46BE-8C8A-25788E679E1B"
#define CASEMENT_MIC_MANUFACTURER     "Casement"
#define CASEMENT_MIC_MODEL_UID        "me.drewlevinson.casement.mic.model"

/*
 * Two-device HAL loopback architecture:
 *   1. Public input device  ("Casement Microphone", IsHidden = 0):
 *      Visible to System Settings and recording apps (Zoom, Discord, T3 Code,
 *      Skydive, Codex). Eligible as default input, never default system device.
 *   2. Hidden feed output device ("Casement Microphone Feed", IsHidden = 1):
 *      Excluded from kAudioHardwarePropertyDevices and System Settings output
 *      pickers so macOS never routes speakers to it. Casement Host resolves it
 *      directly by UID via kAudioHardwarePropertyTranslateUIDToDevice (the
 *      modern replacement for kAudioHardwarePropertyDeviceForUID).
 */
#define CASEMENT_MIC_INPUT_DEVICE_NAME "Casement Microphone"
#define CASEMENT_MIC_INPUT_DEVICE_UID  "me.drewlevinson.casement.mic.input"

#define CASEMENT_MIC_FEED_DEVICE_NAME  "Casement Microphone Feed"
#define CASEMENT_MIC_FEED_DEVICE_UID   "me.drewlevinson.casement.mic.feed"

#define CASEMENT_MIC_INPUT_STREAM_NAME "Casement Microphone Input Stream"
#define CASEMENT_MIC_FEED_STREAM_NAME  "Casement Microphone Feed Stream"

/* Shared clock domain ('CASM') so both devices run on one monotonic timeline. */
#define CASEMENT_MIC_CLOCK_DOMAIN      0x4341534Du

/* Native audio format: 48 kHz, mono, 32-bit float. */
#define CASEMENT_MIC_SAMPLE_RATE       48000.0
#define CASEMENT_MIC_CHANNELS          1u
#define CASEMENT_MIC_BITS_PER_CHANNEL  32u
#define CASEMENT_MIC_BYTES_PER_FRAME   4u

/*
 * Ring buffer and clock sizing:
 *   - Ring capacity: 32,768 frames (2^15) ~= 682.67 ms at 48 kHz.
 *   - ZeroTimeStampPeriod: 16,384 frames ~= 341.33 ms (above CoreAudio's
 *     minimum allowed value of 10,923 frames per AudioServerPlugIn.h).
 *   - Default read latency offset: 1,024 frames ~= 21.33 ms behind requested
 *     input sample time to absorb scheduling jitter without underrunning.
 *     Reported once on the public Input device's kAudioDevicePropertyLatency
 *     (stream latency stays 0 because CoreAudio sums device + stream latency).
 *     Exact live coreaudiod timing separation will be measured once installed.
 *   - Safety offset: 256 frames (~5.33 ms) for input and output devices.
 *   - Writer heartbeat timeout: 250 ms. If the feed writer stops delivering
 *     buffers without calling StopIO, readers output silence after 250 ms.
 */
#define CASEMENT_RING_CAPACITY_LOG2          15u
#define CASEMENT_RING_CAPACITY               (1u << CASEMENT_RING_CAPACITY_LOG2)
#define CASEMENT_RING_MASK                   (CASEMENT_RING_CAPACITY - 1u)

#define CASEMENT_ZERO_TIMESTAMP_PERIOD       16384u
#define CASEMENT_DEFAULT_READ_LATENCY_FRAMES 1024
#define CASEMENT_INPUT_SAFETY_OFFSET_FRAMES  256u
#define CASEMENT_FEED_SAFETY_OFFSET_FRAMES   256u
#define CASEMENT_INPUT_LATENCY_FRAMES        ((uint32_t)CASEMENT_DEFAULT_READ_LATENCY_FRAMES)
#define CASEMENT_FEED_LATENCY_FRAMES         0u
#define CASEMENT_WRITER_STALE_TIMEOUT_NS     250000000ull

/* Fixed AudioObjectID assignments inside the plug-in (1 is reserved by CoreAudio). */
enum CasementMicObjectID {
    kCasementObjectID_PlugIn             = 1,
    kCasementObjectID_InputDevice        = 2,
    kCasementObjectID_InputStream        = 3,
    kCasementObjectID_InputVolumeControl = 4,
    kCasementObjectID_InputMuteControl   = 5,
    kCasementObjectID_FeedDevice         = 6,
    kCasementObjectID_FeedStream         = 7
};

/* Input volume control range in decibels. */
#define CASEMENT_VOLUME_MIN_DB (-96.0f)
#define CASEMENT_VOLUME_MAX_DB (0.0f)

#endif /* CASEMENT_MIC_CONFIG_H */
