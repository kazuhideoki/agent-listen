#import <AppKit/AppKit.h>
#include <stdbool.h>

#import <CoreAudio/CoreAudio.h>
#include <libproc.h>
#include <stdlib.h>

static NSDictionary *application_info(NSURL *url) {
    NSURL *resolved = url.URLByResolvingSymlinksInPath;
    NSBundle *bundle = [NSBundle bundleWithURL:resolved];
    if (bundle.bundleIdentifier.length == 0 || ![resolved.pathExtension isEqualToString:@"app"]) return nil;
    NSString *name = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (name.length == 0) name = [bundle objectForInfoDictionaryKey:@"CFBundleName"];
    if (name.length == 0) name = resolved.lastPathComponent;
    return @{@"bundle_id":bundle.bundleIdentifier, @"display_name":name, @"bundle_path":resolved.path};
}

static char *copy_json(id value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    if (data == nil) return NULL;
    char *result = malloc(data.length + 1);
    if (result == NULL) return NULL;
    memcpy(result, data.bytes, data.length);
    result[data.length] = 0;
    return result;
}

// Each JSON result has one owner: the Rust caller releases it with the matching free function.
char *agent_listen_audio_application(const char *selection) {
    @autoreleasepool {
        NSString *value = [NSString stringWithUTF8String:selection];
        NSURL *url = [value hasPrefix:@"/"] ? [NSURL fileURLWithPath:value] :
            [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:value];
        NSDictionary *info = url == nil ? nil : application_info(url);
        return info == nil ? NULL : copy_json(info);
    }
}

static OSStatus process_property(AudioObjectID object, AudioObjectPropertySelector selector, UInt32 *size, void *value) {
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(object, &address, 0, NULL, size, value);
}

char *agent_listen_application_audio_snapshot(void) {
    @autoreleasepool {
        NSMutableArray *applications = [NSMutableArray array];
        NSMutableSet *paths = [NSMutableSet set];
        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
            if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
            NSDictionary *info = app.bundleURL == nil ? nil : application_info(app.bundleURL);
            if (info != nil && ![paths containsObject:info[@"bundle_path"]]) {
                [applications addObject:info];
                [paths addObject:info[@"bundle_path"]];
            }
        }
        AudioObjectPropertyAddress address = {kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        UInt32 size = 0;
        OSStatus status = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size);
        if (status != noErr) return copy_json(@{@"error":[NSString stringWithFormat:@"process enumeration: %d", (int)status]});
        NSMutableData *objects = [NSMutableData dataWithLength:size];
        if (size > 0) {
            status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, objects.mutableBytes);
            if (status != noErr) return copy_json(@{@"error":[NSString stringWithFormat:@"process snapshot: %d", (int)status]});
        }
        NSMutableArray *processes = [NSMutableArray array];
        const AudioObjectID *ids = objects.bytes;
        for (UInt32 i = 0; i < size / sizeof(AudioObjectID); i++) {
            pid_t pid = 0;
            UInt32 property_size = sizeof(pid);
            if (process_property(ids[i], kAudioProcessPropertyPID, &property_size, &pid) != noErr) continue;
            char executable[PROC_PIDPATHINFO_MAXSIZE] = {0};
            int length = proc_pidpath(pid, executable, sizeof(executable));
            NSString *path = length > 0 ? [[NSString stringWithUTF8String:executable] stringByResolvingSymlinksInPath] : @"";
            CFStringRef bundle = NULL;
            property_size = sizeof(bundle);
            process_property(ids[i], kAudioProcessPropertyBundleID, &property_size, &bundle);
            NSString *bundle_id = CFBridgingRelease(bundle);
            UInt32 running = 0;
            property_size = sizeof(running);
            process_property(ids[i], kAudioProcessPropertyIsRunningOutput, &property_size, &running);
            [processes addObject:@{@"object_id":@(ids[i]), @"pid":@(pid), @"bundle_id":bundle_id ?: @"", @"executable_path":path ?: @"", @"running_output":[NSNumber numberWithBool:(running != 0)]}];
        }
        return copy_json(@{@"applications":applications, @"processes":processes});
    }
}

void agent_listen_application_audio_free(char *json) { free(json); }

uint32_t agent_listen_default_input_device(void) {
    AudioObjectPropertyAddress property={kAudioHardwarePropertyDefaultInputDevice,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    AudioDeviceID device=kAudioObjectUnknown;
    UInt32 size=sizeof(device);
    return AudioObjectGetPropertyData(kAudioObjectSystemObject,&property,0,NULL,&size,&device)==noErr?device:kAudioObjectUnknown;
}
