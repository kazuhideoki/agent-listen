#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PROCESS_TAP_RING_CAPACITY (4u * 1024u * 1024u)

_Static_assert(
    __atomic_always_lock_free(sizeof(uint64_t), 0),
    "process tap ring positions require lock-free 64-bit atomics"
);

typedef struct {
    AudioObjectID tap_id;
    AudioObjectID aggregate_device_id;
    AudioDeviceIOProcID io_proc_id;
    AudioStreamBasicDescription format;
    uint8_t *ring_buffer;
    size_t ring_capacity;
    _Atomic(uint64_t) ring_write_position;
    _Atomic(uint64_t) ring_read_position;
    _Atomic(uint64_t) dropped_bytes;
    _Atomic(uint64_t) callback_count;
    bool started;
} AgentListenProcessTap;

static void write_error(char *buffer, size_t buffer_length, NSString *operation, OSStatus status) {
    if (buffer == NULL || buffer_length == 0) {
        return;
    }
    snprintf(
        buffer,
        buffer_length,
        "%s failed: OSStatus=%d",
        operation.UTF8String,
        (int)status
    );
}

static void write_message(char *buffer, size_t buffer_length, NSString *message) {
    if (buffer == NULL || buffer_length == 0) {
        return;
    }
    snprintf(buffer, buffer_length, "%s", message.UTF8String);
}

static bool write_process_tap_ring(
    AgentListenProcessTap *tap,
    const uint8_t *bytes,
    size_t byte_count
) {
    const uint64_t write_position =
        atomic_load_explicit(&tap->ring_write_position, memory_order_relaxed);
    const uint64_t read_position =
        atomic_load_explicit(&tap->ring_read_position, memory_order_acquire);
    const uint64_t used = write_position - read_position;
    if (byte_count > tap->ring_capacity - (size_t)used) {
        atomic_fetch_add_explicit(&tap->dropped_bytes, byte_count, memory_order_relaxed);
        return false;
    }

    const size_t write_offset = (size_t)(write_position % tap->ring_capacity);
    const size_t first_copy = MIN(byte_count, tap->ring_capacity - write_offset);
    memcpy(tap->ring_buffer + write_offset, bytes, first_copy);
    memcpy(tap->ring_buffer, bytes + first_copy, byte_count - first_copy);
    atomic_store_explicit(
        &tap->ring_write_position,
        write_position + byte_count,
        memory_order_release
    );
    return true;
}

static OSStatus process_tap_io(
    AudioObjectID device_id,
    const AudioTimeStamp *now,
    const AudioBufferList *input_data,
    const AudioTimeStamp *input_time,
    AudioBufferList *output_data,
    const AudioTimeStamp *output_time,
    void *client_data
) {
    (void)device_id;
    (void)now;
    (void)input_time;
    (void)output_data;
    (void)output_time;

    AgentListenProcessTap *tap = client_data;
    if (tap == NULL || input_data == NULL || tap->ring_buffer == NULL) {
        return noErr;
    }

    atomic_fetch_add_explicit(&tap->callback_count, 1, memory_order_relaxed);
    for (UInt32 index = 0; index < input_data->mNumberBuffers; index++) {
        const AudioBuffer buffer = input_data->mBuffers[index];
        if (buffer.mData == NULL || buffer.mDataByteSize == 0) {
            continue;
        }
        write_process_tap_ring(tap, buffer.mData, buffer.mDataByteSize);
    }

    return noErr;
}

static void destroy_partial_process_tap(AgentListenProcessTap *tap) {
    if (tap == NULL) {
        return;
    }
    if (tap->started && tap->io_proc_id != NULL) {
        AudioDeviceStop(tap->aggregate_device_id, tap->io_proc_id);
    }
    if (tap->io_proc_id != NULL) {
        AudioDeviceDestroyIOProcID(tap->aggregate_device_id, tap->io_proc_id);
    }
    if (tap->aggregate_device_id != kAudioObjectUnknown) {
        AudioHardwareDestroyAggregateDevice(tap->aggregate_device_id);
    }
    if (tap->tap_id != kAudioObjectUnknown) {
        AudioHardwareDestroyProcessTap(tap->tap_id);
    }
    free(tap->ring_buffer);
    free(tap);
}

void *agent_listen_process_tap_create(
    const uint32_t *process_ids,
    size_t process_count,
    int32_t mute_behavior,
    double *sample_rate,
    uint32_t *bits_per_channel,
    bool *is_float,
    char *error_buffer,
    size_t error_buffer_length
) {
    if (@available(macOS 26.0, *)) {
        if (
            (process_ids == NULL && process_count > 0) ||
            sample_rate == NULL ||
            bits_per_channel == NULL ||
            is_float == NULL
        ) {
            write_message(error_buffer, error_buffer_length, @"process IDs and format outputs are required");
            return NULL;
        }
        if (mute_behavior != CATapUnmuted) {
            write_message(error_buffer, error_buffer_length, @"only CATapUnmuted is supported");
            return NULL;
        }

        NSMutableArray<NSNumber *> *processes = [NSMutableArray arrayWithCapacity:process_count];
        for (size_t index = 0; index < process_count; index++) {
            [processes addObject:@(process_ids[index])];
        }

        AgentListenProcessTap *tap = calloc(1, sizeof(AgentListenProcessTap));
        if (tap == NULL) {
            write_message(error_buffer, error_buffer_length, @"failed to allocate process tap");
            return NULL;
        }
        tap->tap_id = kAudioObjectUnknown;
        tap->aggregate_device_id = kAudioObjectUnknown;

        CATapDescription *tap_description = [[CATapDescription alloc] init];
        tap_description.name = @"agent-listen application audio";
        tap_description.processes = processes;
        tap_description.privateTap = YES;
        tap_description.mixdown = YES;
        tap_description.mono = YES;
        tap_description.exclusive = NO;
        tap_description.processRestoreEnabled = NO;
        tap_description.muteBehavior = (CATapMuteBehavior)mute_behavior;

        OSStatus status = AudioHardwareCreateProcessTap(tap_description, &tap->tap_id);
        if (status != noErr) {
            write_error(error_buffer, error_buffer_length, @"AudioHardwareCreateProcessTap", status);
            destroy_partial_process_tap(tap);
            return NULL;
        }

        AudioObjectPropertyAddress format_address = {
            kAudioTapPropertyFormat,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        UInt32 format_size = sizeof(tap->format);
        status = AudioObjectGetPropertyData(
            tap->tap_id,
            &format_address,
            0,
            NULL,
            &format_size,
            &tap->format
        );
        if (status != noErr) {
            write_error(error_buffer, error_buffer_length, @"read process tap format", status);
            destroy_partial_process_tap(tap);
            return NULL;
        }
        const bool supported_float =
            (tap->format.mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
            tap->format.mBitsPerChannel == 32;
        const bool supported_integer =
            (tap->format.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 &&
            tap->format.mBitsPerChannel == 16;
        if (
            tap->format.mFormatID != kAudioFormatLinearPCM ||
            tap->format.mChannelsPerFrame != 1 ||
            tap->format.mBytesPerFrame == 0 ||
            (tap->format.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0 ||
            (!supported_float && !supported_integer)
        ) {
            write_message(error_buffer, error_buffer_length, @"unsupported process tap PCM format");
            destroy_partial_process_tap(tap);
            return NULL;
        }
        tap->ring_capacity = PROCESS_TAP_RING_CAPACITY;
        tap->ring_buffer = malloc(tap->ring_capacity);
        if (tap->ring_buffer == NULL) {
            write_message(error_buffer, error_buffer_length, @"failed to allocate process tap ring buffer");
            destroy_partial_process_tap(tap);
            return NULL;
        }
        atomic_init(&tap->ring_write_position, 0);
        atomic_init(&tap->ring_read_position, 0);
        atomic_init(&tap->dropped_bytes, 0);
        atomic_init(&tap->callback_count, 0);

        NSString *tap_uid = tap_description.UUID.UUIDString;

        NSString *aggregate_uid = [NSString stringWithFormat:@"com.kazuhideoki.agent-listen.tap.%@", NSUUID.UUID.UUIDString];
        NSDictionary *sub_tap_description = @{
            @kAudioSubTapUIDKey: tap_uid,
            @kAudioSubTapDriftCompensationKey: @YES
        };
        NSDictionary *aggregate_description = @{
            @kAudioAggregateDeviceNameKey: @"agent-listen application audio",
            @kAudioAggregateDeviceUIDKey: aggregate_uid,
            @kAudioAggregateDeviceTapListKey: @[sub_tap_description],
            @kAudioAggregateDeviceTapAutoStartKey: @NO,
            @kAudioAggregateDeviceIsPrivateKey: @YES
        };
        status = AudioHardwareCreateAggregateDevice(
            (__bridge CFDictionaryRef)aggregate_description,
            &tap->aggregate_device_id
        );
        if (status != noErr) {
            write_error(error_buffer, error_buffer_length, @"AudioHardwareCreateAggregateDevice", status);
            destroy_partial_process_tap(tap);
            return NULL;
        }

        status = AudioDeviceCreateIOProcID(
            tap->aggregate_device_id,
            process_tap_io,
            tap,
            &tap->io_proc_id
        );
        if (status != noErr) {
            write_error(error_buffer, error_buffer_length, @"AudioDeviceCreateIOProcID", status);
            destroy_partial_process_tap(tap);
            return NULL;
        }

        status = AudioDeviceStart(tap->aggregate_device_id, tap->io_proc_id);
        if (status != noErr) {
            write_error(error_buffer, error_buffer_length, @"AudioDeviceStart", status);
            destroy_partial_process_tap(tap);
            return NULL;
        }
        tap->started = true;
        *sample_rate = tap->format.mSampleRate;
        *bits_per_channel = tap->format.mBitsPerChannel;
        *is_float = (tap->format.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
        return tap;
    }

    write_message(error_buffer, error_buffer_length, @"Core Audio process tap requires macOS 26 or later");
    return NULL;
}

size_t agent_listen_process_tap_read(
    void *opaque_tap,
    uint8_t *output,
    size_t output_capacity,
    uint64_t *dropped_bytes
) {
    AgentListenProcessTap *tap = opaque_tap;
    if (tap == NULL || output == NULL || output_capacity == 0 || dropped_bytes == NULL) {
        return 0;
    }

    *dropped_bytes = atomic_exchange_explicit(
        &tap->dropped_bytes,
        0,
        memory_order_relaxed
    );
    const uint64_t read_position =
        atomic_load_explicit(&tap->ring_read_position, memory_order_relaxed);
    const uint64_t write_position =
        atomic_load_explicit(&tap->ring_write_position, memory_order_acquire);
    const size_t available = (size_t)(write_position - read_position);
    size_t byte_count = MIN(available, output_capacity);
    byte_count -= byte_count % tap->format.mBytesPerFrame;
    if (byte_count == 0) {
        return 0;
    }

    const size_t read_offset = (size_t)(read_position % tap->ring_capacity);
    const size_t first_copy = MIN(byte_count, tap->ring_capacity - read_offset);
    memcpy(output, tap->ring_buffer + read_offset, first_copy);
    memcpy(output + first_copy, tap->ring_buffer, byte_count - first_copy);
    atomic_store_explicit(
        &tap->ring_read_position,
        read_position + byte_count,
        memory_order_release
    );
    return byte_count;
}

void agent_listen_process_tap_destroy(void *opaque_tap) {
    destroy_partial_process_tap(opaque_tap);
}

// Called off the audio thread; update the existing tap when HAL processes appear or exit.
bool agent_listen_process_tap_update(void *opaque, const uint32_t *ids, size_t count, char *error, size_t error_length) {
    @autoreleasepool {
        AgentListenProcessTap *tap = opaque;
        AudioObjectPropertyAddress address = {kAudioTapPropertyDescription, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        CFTypeRef raw = NULL;
        UInt32 size = sizeof(raw);
        OSStatus status = AudioObjectGetPropertyData(tap->tap_id, &address, 0, NULL, &size, &raw);
        if (status != noErr) { write_error(error, error_length, @"read tap description", status); return false; }
        CATapDescription *description = CFBridgingRelease(raw);
        NSMutableArray<NSNumber *> *processes = [NSMutableArray arrayWithCapacity:count];
        for (size_t i = 0; i < count; i++) [processes addObject:@(ids[i])];
        description.processes = processes;
        status = AudioObjectSetPropertyData(tap->tap_id, &address, 0, NULL, sizeof(description), &description);
        if (status != noErr) { write_error(error, error_length, @"update tap description", status); return false; }
        return true;
    }
}

void agent_listen_process_tap_progress(void *opaque, uint64_t *callbacks, uint64_t *bytes) {
    AgentListenProcessTap *tap = opaque;
    *callbacks = atomic_load_explicit(&tap->callback_count, memory_order_relaxed);
    *bytes = atomic_load_explicit(&tap->ring_write_position, memory_order_acquire);
}
