#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <string.h>

enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_Room = 2,
    kObjectID_RoomInput = 3,
    kObjectID_RoomOutput = 4,
    kObjectID_Bridge = 5,
    kObjectID_BridgeInput = 6,
    kObjectID_BridgeOutput = 7,
};

#define kSampleRate 48000.0
#define kRingFrames 32768u
#define kReadableFrames (kRingFrames / 2u)
#define kContiguitySlackFrames 4u
#define kReadDelayFrames 512u
#define kZeroTimeStampPeriod 16384u
#define kClockDomain 0x524D4155u

typedef struct {
    Float32 samples[kRingFrames];
    _Atomic uint64_t runStart;
    _Atomic uint64_t writeEnd;
} Ring;

typedef struct {
    AudioObjectID device;
    AudioObjectID input;
    AudioObjectID output;
    CFStringRef name;
    CFStringRef inputName;
    CFStringRef outputName;
    CFStringRef uid;
    CFStringRef modelUID;
    bool hidden;
    bool canBeDefault;
    Ring *readRing;
    Ring *writeRing;
    UInt32 ioCount;
} Device;

static Ring gRoomInputRing;
static Ring gBridgeInputRing;

static Device gDevices[2] = {
    {
        .device = kObjectID_Room,
        .input = kObjectID_RoomInput,
        .output = kObjectID_RoomOutput,
        .name = CFSTR("OpenRooms Audio"),
        .inputName = CFSTR("OpenRooms Audio Microphone"),
        .outputName = CFSTR("OpenRooms Audio Speaker"),
        .uid = CFSTR("dk.stephenson.openrooms.audio"),
        .modelUID = CFSTR("dk.stephenson.openrooms.audio.model"),
        .hidden = false,
        .canBeDefault = true,
        .readRing = &gRoomInputRing,
        .writeRing = &gBridgeInputRing,
    },
    {
        .device = kObjectID_Bridge,
        .input = kObjectID_BridgeInput,
        .output = kObjectID_BridgeOutput,
        .name = CFSTR("OpenRooms Audio Bridge"),
        .inputName = CFSTR("OpenRooms Audio Bridge Input"),
        .outputName = CFSTR("OpenRooms Audio Bridge Output"),
        .uid = CFSTR("dk.stephenson.openrooms.bridge"),
        .modelUID = CFSTR("dk.stephenson.openrooms.bridge.model"),
        .hidden = true,
        .canBeDefault = false,
        .readRing = &gBridgeInputRing,
        .writeRing = &gRoomInputRing,
    },
};

static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gRefCount;
static uint64_t gAnchorHostTime;
static Float64 gHostTicksPerFrame;

static Device *DeviceForObject(AudioObjectID objectID) {
    for (int i = 0; i < 2; i++) {
        if (gDevices[i].device == objectID) return &gDevices[i];
    }
    return NULL;
}

static Device *DeviceForStream(AudioObjectID objectID, bool *isInput) {
    for (int i = 0; i < 2; i++) {
        if (gDevices[i].input == objectID) {
            *isInput = true;
            return &gDevices[i];
        }
        if (gDevices[i].output == objectID) {
            *isInput = false;
            return &gDevices[i];
        }
    }
    return NULL;
}

static void RingReset(Ring *ring) {
    atomic_store_explicit(&ring->writeEnd, 0, memory_order_release);
    atomic_store_explicit(&ring->runStart, 0, memory_order_release);
}

static void RingWrite(Ring *ring, uint64_t start, UInt32 frames, const Float32 *source) {
    uint64_t end = atomic_load_explicit(&ring->writeEnd, memory_order_relaxed);
    if (start + kContiguitySlackFrames < end || start > end + kContiguitySlackFrames) {
        atomic_store_explicit(&ring->runStart, start, memory_order_relaxed);
    }
    for (UInt32 i = 0; i < frames; i++) {
        ring->samples[(start + i) % kRingFrames] = source[i];
    }
    atomic_store_explicit(&ring->writeEnd, start + frames, memory_order_release);
}

static void RingRead(Ring *ring, uint64_t start, UInt32 frames, Float32 *destination) {
    uint64_t end = atomic_load_explicit(&ring->writeEnd, memory_order_acquire);
    uint64_t low = atomic_load_explicit(&ring->runStart, memory_order_relaxed);
    if (end > kReadableFrames && end - kReadableFrames > low) low = end - kReadableFrames;
    for (UInt32 i = 0; i < frames; i++) {
        uint64_t t = start + i;
        destination[i] = (t >= low && t < end) ? ring->samples[t % kRingFrames] : 0.0f;
    }
}

static uint64_t FrameFromSampleTime(Float64 sampleTime, uint64_t delay) {
    return sampleTime <= delay ? 0 : (uint64_t)(sampleTime + 0.5) - delay;
}

static AudioStreamBasicDescription StreamFormat(void) {
    AudioStreamBasicDescription format = {
        .mSampleRate = kSampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = sizeof(Float32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(Float32),
        .mChannelsPerFrame = 1,
        .mBitsPerChannel = 32,
    };
    return format;
}

static bool IsStreamFormat(const AudioStreamBasicDescription *format) {
    AudioStreamBasicDescription expected = StreamFormat();
    return format->mSampleRate == expected.mSampleRate && format->mFormatID == expected.mFormatID &&
           format->mFormatFlags == expected.mFormatFlags && format->mChannelsPerFrame == expected.mChannelsPerFrame &&
           format->mBitsPerChannel == expected.mBitsPerChannel && format->mBytesPerFrame == expected.mBytesPerFrame;
}

static OSStatus Reply(const void *value, UInt32 size, UInt32 inSize, UInt32 *outSize, void *outData) {
    if (outData) {
        if (inSize < size) return kAudioHardwareBadPropertySizeError;
        memcpy(outData, value, size);
    }
    *outSize = size;
    return kAudioHardwareNoError;
}

static OSStatus ReplyU32(UInt32 value, UInt32 inSize, UInt32 *outSize, void *outData) {
    return Reply(&value, sizeof(value), inSize, outSize, outData);
}

static OSStatus ReplyF64(Float64 value, UInt32 inSize, UInt32 *outSize, void *outData) {
    return Reply(&value, sizeof(value), inSize, outSize, outData);
}

static OSStatus ReplyString(CFStringRef value, UInt32 inSize, UInt32 *outSize, void *outData) {
    if (outData) {
        if (inSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
        *(CFStringRef *)outData = (CFStringRef)CFRetain(value);
    }
    *outSize = sizeof(CFStringRef);
    return kAudioHardwareNoError;
}

static OSStatus ReplyIDs(const AudioObjectID *ids, UInt32 count, UInt32 inSize, UInt32 *outSize, void *outData) {
    if (outData) {
        UInt32 fitting = inSize / sizeof(AudioObjectID);
        if (fitting < count) count = fitting;
        memcpy(outData, ids, count * sizeof(AudioObjectID));
    }
    *outSize = count * sizeof(AudioObjectID);
    return kAudioHardwareNoError;
}

static OSStatus PlugInProperty(const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                               UInt32 inSize, UInt32 *outSize, void *outData) {
    static const AudioObjectID devices[] = {kObjectID_Room, kObjectID_Bridge};
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return ReplyU32(kAudioObjectClassID, inSize, outSize, outData);
        case kAudioObjectPropertyClass:
            return ReplyU32(kAudioPlugInClassID, inSize, outSize, outData);
        case kAudioObjectPropertyOwner:
            return ReplyU32(kAudioObjectUnknown, inSize, outSize, outData);
        case kAudioObjectPropertyManufacturer:
            return ReplyString(CFSTR("OpenRooms"), inSize, outSize, outData);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
            return ReplyIDs(devices, 2, inSize, outSize, outData);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID found = kAudioObjectUnknown;
            if (outData) {
                if (qualifierSize != sizeof(CFStringRef) || !qualifier) return kAudioHardwareBadPropertySizeError;
                CFStringRef uid = *(const CFStringRef *)qualifier;
                for (int i = 0; i < 2; i++) {
                    if (uid && CFStringCompare(uid, gDevices[i].uid, 0) == kCFCompareEqualTo) found = gDevices[i].device;
                }
            }
            return ReplyU32(found, inSize, outSize, outData);
        }
        case kAudioPlugInPropertyResourceBundle:
            return ReplyString(CFSTR(""), inSize, outSize, outData);
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus DeviceProperty(Device *device, const AudioObjectPropertyAddress *address, UInt32 inSize,
                               UInt32 *outSize, void *outData) {
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return ReplyU32(kAudioObjectClassID, inSize, outSize, outData);
        case kAudioObjectPropertyClass:
            return ReplyU32(kAudioDeviceClassID, inSize, outSize, outData);
        case kAudioObjectPropertyOwner:
            return ReplyU32(kObjectID_PlugIn, inSize, outSize, outData);
        case kAudioObjectPropertyName:
            return ReplyString(device->name, inSize, outSize, outData);
        case kAudioObjectPropertyManufacturer:
            return ReplyString(CFSTR("OpenRooms"), inSize, outSize, outData);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: {
            AudioObjectID streams[2];
            UInt32 count = 0;
            if (address->mScope != kAudioObjectPropertyScopeOutput) streams[count++] = device->input;
            if (address->mScope != kAudioObjectPropertyScopeInput) streams[count++] = device->output;
            return ReplyIDs(streams, count, inSize, outSize, outData);
        }
        case kAudioObjectPropertyControlList:
            return ReplyIDs(NULL, 0, inSize, outSize, outData);
        case kAudioDevicePropertyDeviceUID:
            return ReplyString(device->uid, inSize, outSize, outData);
        case kAudioDevicePropertyModelUID:
            return ReplyString(device->modelUID, inSize, outSize, outData);
        case kAudioDevicePropertyTransportType:
            return ReplyU32(kAudioDeviceTransportTypeVirtual, inSize, outSize, outData);
        case kAudioDevicePropertyRelatedDevices:
            return ReplyIDs(&device->device, 1, inSize, outSize, outData);
        case kAudioDevicePropertyClockDomain:
            return ReplyU32(kClockDomain, inSize, outSize, outData);
        case kAudioDevicePropertyDeviceIsAlive:
            return ReplyU32(1, inSize, outSize, outData);
        case kAudioDevicePropertyDeviceIsRunning: {
            pthread_mutex_lock(&gStateMutex);
            UInt32 running = device->ioCount > 0;
            pthread_mutex_unlock(&gStateMutex);
            return ReplyU32(running, inSize, outSize, outData);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            return ReplyU32(device->canBeDefault, inSize, outSize, outData);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            return ReplyU32(0, inSize, outSize, outData);
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
            return ReplyU32(0, inSize, outSize, outData);
        case kAudioDevicePropertyNominalSampleRate:
            return ReplyF64(kSampleRate, inSize, outSize, outData);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            AudioValueRange range = {kSampleRate, kSampleRate};
            if (outData && inSize < sizeof(range)) {
                *outSize = 0;
                return kAudioHardwareNoError;
            }
            return Reply(&range, sizeof(range), inSize, outSize, outData);
        }
        case kAudioDevicePropertyIsHidden:
            return ReplyU32(device->hidden, inSize, outSize, outData);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            UInt32 channels[2] = {1, 1};
            return Reply(channels, sizeof(channels), inSize, outSize, outData);
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            AudioChannelLayout layout = {
                .mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions,
                .mNumberChannelDescriptions = 1,
                .mChannelDescriptions = {{.mChannelLabel = kAudioChannelLabel_Mono}},
            };
            return Reply(&layout, sizeof(layout), inSize, outSize, outData);
        }
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return ReplyU32(kZeroTimeStampPeriod, inSize, outSize, outData);
        case kAudioDevicePropertyConfigurationApplication:
            return ReplyString(CFSTR("com.apple.audio.AudioMIDISetup"), inSize, outSize, outData);
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus StreamProperty(Device *device, bool isInput, const AudioObjectPropertyAddress *address, UInt32 inSize,
                               UInt32 *outSize, void *outData) {
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return ReplyU32(kAudioObjectClassID, inSize, outSize, outData);
        case kAudioObjectPropertyClass:
            return ReplyU32(kAudioStreamClassID, inSize, outSize, outData);
        case kAudioObjectPropertyOwner:
            return ReplyU32(device->device, inSize, outSize, outData);
        case kAudioObjectPropertyName:
            return ReplyString(isInput ? device->inputName : device->outputName, inSize, outSize, outData);
        case kAudioObjectPropertyOwnedObjects:
            return ReplyIDs(NULL, 0, inSize, outSize, outData);
        case kAudioStreamPropertyIsActive:
            return ReplyU32(1, inSize, outSize, outData);
        case kAudioStreamPropertyDirection:
            return ReplyU32(isInput ? 1 : 0, inSize, outSize, outData);
        case kAudioStreamPropertyTerminalType:
            return ReplyU32(isInput ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker, inSize,
                            outSize, outData);
        case kAudioStreamPropertyStartingChannel:
            return ReplyU32(1, inSize, outSize, outData);
        case kAudioStreamPropertyLatency:
            return ReplyU32(isInput ? kReadDelayFrames : 0, inSize, outSize, outData);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            AudioStreamBasicDescription format = StreamFormat();
            return Reply(&format, sizeof(format), inSize, outSize, outData);
        }
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription ranged = {.mFormat = StreamFormat(), .mSampleRateRange = {kSampleRate, kSampleRate}};
            if (outData && inSize < sizeof(ranged)) {
                *outSize = 0;
                return kAudioHardwareNoError;
            }
            return Reply(&ranged, sizeof(ranged), inSize, outSize, outData);
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus ObjectProperty(AudioObjectID objectID, const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                               const void *qualifier, UInt32 inSize, UInt32 *outSize, void *outData) {
    if (!address || !outSize) return kAudioHardwareIllegalOperationError;
    if (objectID == kObjectID_PlugIn) return PlugInProperty(address, qualifierSize, qualifier, inSize, outSize, outData);
    Device *device = DeviceForObject(objectID);
    if (device) return DeviceProperty(device, address, inSize, outSize, outData);
    bool isInput = false;
    device = DeviceForStream(objectID, &isInput);
    if (device) return StreamProperty(device, isInput, address, inSize, outSize, outData);
    return kAudioHardwareBadObjectError;
}

static HRESULT RoomAudio_QueryInterface(void *driver, REFIID uuid, LPVOID *outInterface);
static ULONG RoomAudio_AddRef(void *driver);
static ULONG RoomAudio_Release(void *driver);
static OSStatus RoomAudio_Initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host);
static OSStatus RoomAudio_CreateDevice(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                                       const AudioServerPlugInClientInfo *clientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus RoomAudio_DestroyDevice(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID);
static OSStatus RoomAudio_AddDeviceClient(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                          const AudioServerPlugInClientInfo *clientInfo);
static OSStatus RoomAudio_RemoveDeviceClient(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                             const AudioServerPlugInClientInfo *clientInfo);
static OSStatus RoomAudio_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef driver,
                                                           AudioObjectID deviceObjectID, UInt64 changeAction,
                                                           void *changeInfo);
static OSStatus RoomAudio_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef driver,
                                                         AudioObjectID deviceObjectID, UInt64 changeAction,
                                                         void *changeInfo);
static Boolean RoomAudio_HasProperty(AudioServerPlugInDriverRef driver, AudioObjectID objectID, pid_t clientPID,
                                     const AudioObjectPropertyAddress *address);
static OSStatus RoomAudio_IsPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID objectID,
                                             pid_t clientPID, const AudioObjectPropertyAddress *address,
                                             Boolean *outIsSettable);
static OSStatus RoomAudio_GetPropertyDataSize(AudioServerPlugInDriverRef driver, AudioObjectID objectID,
                                              pid_t clientPID, const AudioObjectPropertyAddress *address,
                                              UInt32 qualifierDataSize, const void *qualifierData,
                                              UInt32 *outDataSize);
static OSStatus RoomAudio_GetPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID objectID, pid_t clientPID,
                                          const AudioObjectPropertyAddress *address, UInt32 qualifierDataSize,
                                          const void *qualifierData, UInt32 inDataSize, UInt32 *outDataSize,
                                          void *outData);
static OSStatus RoomAudio_SetPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID objectID, pid_t clientPID,
                                          const AudioObjectPropertyAddress *address, UInt32 qualifierDataSize,
                                          const void *qualifierData, UInt32 inDataSize, const void *inData);
static OSStatus RoomAudio_StartIO(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID, UInt32 clientID);
static OSStatus RoomAudio_StopIO(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID, UInt32 clientID);
static OSStatus RoomAudio_GetZeroTimeStamp(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                           UInt32 clientID, Float64 *outSampleTime, UInt64 *outHostTime,
                                           UInt64 *outSeed);
static OSStatus RoomAudio_WillDoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                            UInt32 clientID, UInt32 operationID, Boolean *outWillDo,
                                            Boolean *outWillDoInPlace);
static OSStatus RoomAudio_BeginIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                           UInt32 clientID, UInt32 operationID, UInt32 ioBufferFrameSize,
                                           const AudioServerPlugInIOCycleInfo *ioCycleInfo);
static OSStatus RoomAudio_DoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                        AudioObjectID streamObjectID, UInt32 clientID, UInt32 operationID,
                                        UInt32 ioBufferFrameSize, const AudioServerPlugInIOCycleInfo *ioCycleInfo,
                                        void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus RoomAudio_EndIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                         UInt32 clientID, UInt32 operationID, UInt32 ioBufferFrameSize,
                                         const AudioServerPlugInIOCycleInfo *ioCycleInfo);

static AudioServerPlugInDriverInterface gDriverInterface = {
    NULL,
    RoomAudio_QueryInterface,
    RoomAudio_AddRef,
    RoomAudio_Release,
    RoomAudio_Initialize,
    RoomAudio_CreateDevice,
    RoomAudio_DestroyDevice,
    RoomAudio_AddDeviceClient,
    RoomAudio_RemoveDeviceClient,
    RoomAudio_PerformDeviceConfigurationChange,
    RoomAudio_AbortDeviceConfigurationChange,
    RoomAudio_HasProperty,
    RoomAudio_IsPropertySettable,
    RoomAudio_GetPropertyDataSize,
    RoomAudio_GetPropertyData,
    RoomAudio_SetPropertyData,
    RoomAudio_StartIO,
    RoomAudio_StopIO,
    RoomAudio_GetZeroTimeStamp,
    RoomAudio_WillDoIOOperation,
    RoomAudio_BeginIOOperation,
    RoomAudio_DoIOOperation,
    RoomAudio_EndIOOperation,
};

static AudioServerPlugInDriverInterface *gDriverInterfacePtr = &gDriverInterface;
static AudioServerPlugInDriverRef gDriverRef = &gDriverInterfacePtr;

void *RoomAudio_Create(CFAllocatorRef allocator, CFUUIDRef requestedTypeUUID) {
    (void)allocator;
    if (!CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    return gDriverRef;
}

static HRESULT RoomAudio_QueryInterface(void *driver, REFIID uuid, LPVOID *outInterface) {
    if (driver != gDriverRef || !outInterface) return kAudioHardwareBadObjectError;
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    bool supported = CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (!supported) return E_NOINTERFACE;
    pthread_mutex_lock(&gStateMutex);
    gRefCount++;
    pthread_mutex_unlock(&gStateMutex);
    *outInterface = gDriverRef;
    return S_OK;
}

static ULONG RoomAudio_AddRef(void *driver) {
    if (driver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    ULONG count = ++gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static ULONG RoomAudio_Release(void *driver) {
    if (driver != gDriverRef) return 0;
    pthread_mutex_lock(&gStateMutex);
    if (gRefCount > 0) gRefCount--;
    ULONG count = gRefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static OSStatus RoomAudio_Initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    (void)host;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    gHostTicksPerFrame = (1.0e9 / kSampleRate) * (Float64)timebase.denom / (Float64)timebase.numer;
    gAnchorHostTime = mach_absolute_time();
    RingReset(&gRoomInputRing);
    RingReset(&gBridgeInputRing);
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_CreateDevice(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                                       const AudioServerPlugInClientInfo *clientInfo,
                                       AudioObjectID *outDeviceObjectID) {
    (void)driver, (void)description, (void)clientInfo, (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus RoomAudio_DestroyDevice(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID) {
    (void)driver, (void)deviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus RoomAudio_AddDeviceClient(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                          const AudioServerPlugInClientInfo *clientInfo) {
    (void)clientInfo;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    return DeviceForObject(deviceObjectID) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus RoomAudio_RemoveDeviceClient(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                             const AudioServerPlugInClientInfo *clientInfo) {
    (void)clientInfo;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    return DeviceForObject(deviceObjectID) ? kAudioHardwareNoError : kAudioHardwareBadObjectError;
}

static OSStatus RoomAudio_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef driver,
                                                           AudioObjectID deviceObjectID, UInt64 changeAction,
                                                           void *changeInfo) {
    (void)driver, (void)deviceObjectID, (void)changeAction, (void)changeInfo;
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef driver,
                                                         AudioObjectID deviceObjectID, UInt64 changeAction,
                                                         void *changeInfo) {
    (void)driver, (void)deviceObjectID, (void)changeAction, (void)changeInfo;
    return kAudioHardwareNoError;
}

static Boolean RoomAudio_HasProperty(AudioServerPlugInDriverRef driver, AudioObjectID objectID, pid_t clientPID,
                                     const AudioObjectPropertyAddress *address) {
    (void)clientPID;
    if (driver != gDriverRef) return false;
    UInt32 size = 0;
    return ObjectProperty(objectID, address, 0, NULL, 0, &size, NULL) == kAudioHardwareNoError;
}

static OSStatus RoomAudio_IsPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID objectID,
                                             pid_t clientPID, const AudioObjectPropertyAddress *address,
                                             Boolean *outIsSettable) {
    (void)clientPID;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!outIsSettable) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus status = ObjectProperty(objectID, address, 0, NULL, 0, &size, NULL);
    if (status != kAudioHardwareNoError) return status;
    *outIsSettable = false;
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_GetPropertyDataSize(AudioServerPlugInDriverRef driver, AudioObjectID objectID,
                                              pid_t clientPID, const AudioObjectPropertyAddress *address,
                                              UInt32 qualifierDataSize, const void *qualifierData,
                                              UInt32 *outDataSize) {
    (void)clientPID;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    return ObjectProperty(objectID, address, qualifierDataSize, qualifierData, UINT32_MAX, outDataSize, NULL);
}

static OSStatus RoomAudio_GetPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID objectID, pid_t clientPID,
                                          const AudioObjectPropertyAddress *address, UInt32 qualifierDataSize,
                                          const void *qualifierData, UInt32 inDataSize, UInt32 *outDataSize,
                                          void *outData) {
    (void)clientPID;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!outData) return kAudioHardwareIllegalOperationError;
    return ObjectProperty(objectID, address, qualifierDataSize, qualifierData, inDataSize, outDataSize, outData);
}

static OSStatus RoomAudio_SetPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID objectID, pid_t clientPID,
                                          const AudioObjectPropertyAddress *address, UInt32 qualifierDataSize,
                                          const void *qualifierData, UInt32 inDataSize, const void *inData) {
    (void)clientPID, (void)qualifierDataSize, (void)qualifierData;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    if (!address || !inData) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus status = ObjectProperty(objectID, address, 0, NULL, 0, &size, NULL);
    if (status != kAudioHardwareNoError) return status;
    switch (address->mSelector) {
        case kAudioDevicePropertyNominalSampleRate:
            if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            return *(const Float64 *)inData == kSampleRate ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            return IsStreamFormat((const AudioStreamBasicDescription *)inData) ? kAudioHardwareNoError
                                                                                 : kAudioDeviceUnsupportedFormatError;
        default:
            return kAudioHardwareUnsupportedOperationError;
    }
}

static OSStatus RoomAudio_StartIO(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID, UInt32 clientID) {
    (void)clientID;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    Device *device = DeviceForObject(deviceObjectID);
    if (!device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    device->ioCount++;
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_StopIO(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID, UInt32 clientID) {
    (void)clientID;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    Device *device = DeviceForObject(deviceObjectID);
    if (!device) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gStateMutex);
    if (device->ioCount > 0) device->ioCount--;
    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_GetZeroTimeStamp(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                           UInt32 clientID, Float64 *outSampleTime, UInt64 *outHostTime,
                                           UInt64 *outSeed) {
    (void)clientID;
    if (driver != gDriverRef || !DeviceForObject(deviceObjectID)) return kAudioHardwareBadObjectError;
    Float64 ticksPerPeriod = gHostTicksPerFrame * kZeroTimeStampPeriod;
    uint64_t periods = (uint64_t)((Float64)(mach_absolute_time() - gAnchorHostTime) / ticksPerPeriod);
    *outSampleTime = (Float64)periods * kZeroTimeStampPeriod;
    *outHostTime = gAnchorHostTime + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed = 1;
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_WillDoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                            UInt32 clientID, UInt32 operationID, Boolean *outWillDo,
                                            Boolean *outWillDoInPlace) {
    (void)clientID;
    if (driver != gDriverRef || !DeviceForObject(deviceObjectID)) return kAudioHardwareBadObjectError;
    bool willDo = operationID == kAudioServerPlugInIOOperationReadInput ||
                  operationID == kAudioServerPlugInIOOperationWriteMix;
    if (outWillDo) *outWillDo = willDo;
    if (outWillDoInPlace) *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_BeginIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                           UInt32 clientID, UInt32 operationID, UInt32 ioBufferFrameSize,
                                           const AudioServerPlugInIOCycleInfo *ioCycleInfo) {
    (void)clientID, (void)operationID, (void)ioBufferFrameSize, (void)ioCycleInfo;
    if (driver != gDriverRef || !DeviceForObject(deviceObjectID)) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_DoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                        AudioObjectID streamObjectID, UInt32 clientID, UInt32 operationID,
                                        UInt32 ioBufferFrameSize, const AudioServerPlugInIOCycleInfo *ioCycleInfo,
                                        void *ioMainBuffer, void *ioSecondaryBuffer) {
    (void)clientID, (void)streamObjectID, (void)ioSecondaryBuffer;
    if (driver != gDriverRef) return kAudioHardwareBadObjectError;
    Device *device = DeviceForObject(deviceObjectID);
    if (!device || !ioCycleInfo || !ioMainBuffer) return kAudioHardwareBadObjectError;
    if (operationID == kAudioServerPlugInIOOperationReadInput) {
        RingRead(device->readRing, FrameFromSampleTime(ioCycleInfo->mInputTime.mSampleTime, kReadDelayFrames), ioBufferFrameSize,
                 ioMainBuffer);
    } else if (operationID == kAudioServerPlugInIOOperationWriteMix) {
        RingWrite(device->writeRing, FrameFromSampleTime(ioCycleInfo->mOutputTime.mSampleTime, 0), ioBufferFrameSize,
                  ioMainBuffer);
    }
    return kAudioHardwareNoError;
}

static OSStatus RoomAudio_EndIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID deviceObjectID,
                                         UInt32 clientID, UInt32 operationID, UInt32 ioBufferFrameSize,
                                         const AudioServerPlugInIOCycleInfo *ioCycleInfo) {
    (void)clientID, (void)operationID, (void)ioBufferFrameSize, (void)ioCycleInfo;
    if (driver != gDriverRef || !DeviceForObject(deviceObjectID)) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}
