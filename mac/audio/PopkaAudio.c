// PopkaAudio — звуковое устройство macOS «PopkaDisplay» (docs/AUDIO.md): модуль системной службы звука
// (AudioServerPlugIn, грузит coreaudiod; ставится в /Library/Audio/Plug-Ins/HAL). Выход стерео 48 кГц float32,
// громкость и выключение звука — родные для macOS (клавиши, значок).
//
// Звук уходит программе PopkaDisplay по UDP внутри Mac (127.0.0.1:47210; сеть модулю разрешает AudioServerPlugIn_Network
// в Info.plist): поток ввода-вывода (реального времени) только кладёт отсчёты в кольцо и будит свой поток связи, тот шлёт.
// Программа отвечает раз в полсекунды: есть ли монитор (устройство видно в macOS только пока идёт картинка на
// монитор Малинки — как воткнутый кабель), поправка часов (ppm: часы устройства идут с темпом HDMI малинки — тогда
// пересчёт темпа делает сама macOS, а Pi играет пришедшее как есть) и задержка до звука из монитора (macOS сообщает её
// программам — видеоплееры сдвигают картинку под звук). Программа молчит 2 с — устройства нет.
//
// Объекты: модуль (1) → устройство (2) → поток вывода (3), громкость (4), выключение звука (5).
#include <CoreAudio/AudioServerPlugIn.h>
#include <arpa/inet.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <math.h>

enum { kPlugIn = kAudioObjectPlugInObject, kDevice = 2, kStream = 3, kVolume = 4, kMute = 5 };
#define RATE 48000.0
#define CHANNELS 2
#define PERIOD 9600                 // кадров между отметками времени (200 мс)
#define DEVICE_UID "com.popka.display.audio"
#define MIN_DB -64.0f

static os_log_t LOG;
static AudioServerPlugInHostRef host;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;   // свойства
static pthread_mutex_t ioLock = PTHREAD_MUTEX_INITIALIZER; // часы устройства
static UInt32 refs = 0;

// состояние
static Float32 volume = 1.0f;       // скаляр 0…1 (ползунок macOS)
static Boolean muted = false;
static UInt32 running = 0;          // клиентов с идущим вводом-выводом
static UInt64 anchorHost = 0;       // часы устройства: начало отсчёта
static Float64 ticksPerFrame = 0;   // тиков mach_absolute_time на кадр
static UInt64 periods = 0;          // сколько PERIOD прошло от начала
static Float64 anchorSample = 0;    // отметка времени в начале отсчёта (после смены темпа — не с нуля)
static Float64 baseTicksPerFrame = 0;
static _Atomic UInt64 framesIn = 0; // кадров звука пришло (для журнала)

// связь с программой
#define APP_PORT 47210
#define RING 16384                  // кадров в кольце (341 мс)
#define MAX_SEND 480                // кадров в пакете программе
static float ring[RING * CHANNELS];
static _Atomic UInt64 written = 0;  // кадров положено в кольцо (всего)
// когда играть: кадр кольца anchorIdx служба звука отдала для мига anchorHost (тики mach) — по нему время любого кадра
static _Atomic UInt64 anchorIdx = 0, anchorHostT = 0;
static UInt64 readPos = 0;          // сколько отдано (поток связи)
static semaphore_t wake;
static int sock = -1;
static _Atomic Boolean present = false;   // устройство видно: программа сказала, что монитор есть
static UInt32 latencyFrames = 0;
static Float64 ppm = 0;
enum { MAGIC_DATA = 0x44414B50, MAGIC_HELLO = 0x48414B50, MAGIC_CONTROL = 0x43414B50 };   // PKAD PKAH PKAC
struct DataHead { UInt32 magic, seq; UInt16 frames, flags; UInt32 pad; UInt64 hostTime; };   // hostTime — когда играть первый кадр
struct Hello { UInt32 magic, running, pad[2]; };
struct Control { UInt32 magic; UInt8 present, pad[3]; Float64 ppm; UInt32 latency, pad2; };
static void* linkLoop(void* arg);
static void setRate(Float64 newPpm);
static void changed(AudioObjectID o, AudioObjectPropertySelector s);

// ── фабрика и COM ──

static HRESULT QueryInterface(void* d, REFIID uuid, LPVOID* out);
static ULONG AddRef(void* d);
static ULONG Release(void* d);
static OSStatus Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef h);
static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo* c, AudioObjectID* out) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID dev) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID dev, const AudioServerPlugInClientInfo* c) { return 0; }
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID dev, const AudioServerPlugInClientInfo* c) { return 0; }
static OSStatus PerformConfigChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 a, void* i) { return 0; }
static OSStatus AbortConfigChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 a, void* i) { return 0; }
static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a);
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a, Boolean* out);
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a, UInt32 qs, const void* q, UInt32* out);
static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a, UInt32 qs, const void* q, UInt32 size, UInt32* outSize, void* out);
static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a, UInt32 qs, const void* q, UInt32 size, const void* data);
static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client);
static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client);
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, Float64* st, UInt64* ht, UInt64* seed);
static OSStatus WillDoIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, Boolean* will, Boolean* inPlace);
static OSStatus BeginIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo* c) { return 0; }
static OSStatus DoIO(AudioServerPlugInDriverRef d, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 n,
                     const AudioServerPlugInIOCycleInfo* c, void* main, void* secondary);
static OSStatus EndIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo* c) { return 0; }

static AudioServerPlugInDriverInterface vtable = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, AddDeviceClient, RemoveDeviceClient,
    PerformConfigChange, AbortConfigChange, HasProperty, IsPropertySettable, GetPropertyDataSize, GetPropertyData,
    SetPropertyData, StartIO, StopIO, GetZeroTimeStamp, WillDoIO, BeginIO, DoIO, EndIO,
};
static AudioServerPlugInDriverInterface* vtableRef = &vtable;
static AudioServerPlugInDriverRef driver = &vtableRef;

// точка входа (CFPlugInFactories в Info.plist)
void* PopkaAudio_Create(CFAllocatorRef alloc, CFUUIDRef type);
void* PopkaAudio_Create(CFAllocatorRef alloc, CFUUIDRef type) {
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    if (!LOG) LOG = os_log_create("com.popka.display", "audio");
    return driver;
}

static HRESULT QueryInterface(void* d, REFIID uuid, LPVOID* out) {
    CFUUIDRef want = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    Boolean ok = CFEqual(want, IUnknownUUID) || CFEqual(want, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(want);
    if (!ok) { *out = NULL; return E_NOINTERFACE; }
    pthread_mutex_lock(&lock); refs++; pthread_mutex_unlock(&lock);
    *out = driver;
    return S_OK;
}
static ULONG AddRef(void* d) { pthread_mutex_lock(&lock); ULONG r = ++refs; pthread_mutex_unlock(&lock); return r; }
static ULONG Release(void* d) { pthread_mutex_lock(&lock); ULONG r = refs > 0 ? --refs : 0; pthread_mutex_unlock(&lock); return r; }

static OSStatus Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef h) {
    host = h;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    baseTicksPerFrame = ticksPerFrame = (1e9 / RATE) * (Float64)tb.denom / (Float64)tb.numer;
    semaphore_create(mach_task_self(), &wake, SYNC_POLICY_FIFO, 0);
    sock = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in me = {0};
    me.sin_family = AF_INET; me.sin_addr.s_addr = htonl(INADDR_LOOPBACK); me.sin_port = 0;
    if (sock < 0 || bind(sock, (struct sockaddr*)&me, sizeof me) != 0) os_log(LOG, "PopkaAudio: сокет не открыть — звук не уйдёт");
    pthread_t t;
    pthread_create(&t, NULL, linkLoop, NULL);
    os_log(LOG, "PopkaAudio: загружен, жду программу PopkaDisplay (127.0.0.1:%d)", APP_PORT);
    return 0;
}

// ── свойства ──

static AudioStreamBasicDescription format(void) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = RATE;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 4 * CHANNELS;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = 4 * CHANNELS;
    f.mChannelsPerFrame = CHANNELS;
    f.mBitsPerChannel = 32;
    return f;
}

static Float32 toDb(Float32 v) { return v <= 0 ? MIN_DB : fmaxf(MIN_DB, 40.0f * log10f(v)); }   // ~ квадрат скаляра
static Float32 fromDb(Float32 db) { return db <= MIN_DB ? 0 : powf(10.0f, db / 40.0f); }

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a) {
    UInt32 size = 0;
    return GetPropertyDataSize(d, o, p, a, 0, NULL, &size) == 0;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a, Boolean* out) {
    UInt32 size = 0;
    if (GetPropertyDataSize(d, o, p, a, 0, NULL, &size) != 0) return kAudioHardwareUnknownPropertyError;
    AudioObjectPropertySelector s = a->mSelector;
    *out = (o == kDevice && s == kAudioDevicePropertyNominalSampleRate) ||
           (o == kStream && (s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyPhysicalFormat || s == kAudioStreamPropertyIsActive)) ||
           (o == kVolume && (s == kAudioLevelControlPropertyScalarValue || s == kAudioLevelControlPropertyDecibelValue)) ||
           (o == kMute && s == kAudioBooleanControlPropertyValue);
    return 0;
}

#define S(x) do { *out = (UInt32)(x); return 0; } while (0)
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a,
                                    UInt32 qs, const void* q, UInt32* out) {
    AudioObjectPropertySelector s = a->mSelector;
    Boolean output = a->mScope != kAudioObjectPropertyScopeInput;
    switch (o) {
    case kPlugIn:
        switch (s) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: S(sizeof(AudioClassID));
        case kAudioObjectPropertyOwner: S(sizeof(AudioObjectID));
        case kAudioObjectPropertyManufacturer: case kAudioPlugInPropertyResourceBundle: S(sizeof(CFStringRef));
        case kAudioObjectPropertyOwnedObjects: case kAudioPlugInPropertyDeviceList: S(atomic_load(&present) ? sizeof(AudioObjectID) : 0);
        case kAudioPlugInPropertyTranslateUIDToDevice: S(sizeof(AudioObjectID));
        }
        break;
    case kDevice:
        switch (s) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: S(sizeof(AudioClassID));
        case kAudioObjectPropertyOwner: S(sizeof(AudioObjectID));
        case kAudioObjectPropertyName: case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID: S(sizeof(CFStringRef));
        case kAudioObjectPropertyOwnedObjects: S((output ? 3 : 0) * sizeof(AudioObjectID));
        case kAudioDevicePropertyTransportType: case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive: case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency: case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden: case kAudioDevicePropertyZeroTimeStampPeriod: S(sizeof(UInt32));
        case kAudioDevicePropertyRelatedDevices: S(sizeof(AudioObjectID));
        case kAudioDevicePropertyStreams: S((output ? 1 : 0) * sizeof(AudioObjectID));
        case kAudioObjectPropertyControlList: S(2 * sizeof(AudioObjectID));
        case kAudioDevicePropertyNominalSampleRate: S(sizeof(Float64));
        case kAudioDevicePropertyAvailableNominalSampleRates: S(sizeof(AudioValueRange));
        case kAudioDevicePropertyPreferredChannelsForStereo: S(2 * sizeof(UInt32));
        }
        break;
    case kStream:
        switch (s) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: S(sizeof(AudioClassID));
        case kAudioObjectPropertyOwner: S(sizeof(AudioObjectID));
        case kAudioObjectPropertyOwnedObjects: S(0);
        case kAudioStreamPropertyIsActive: case kAudioStreamPropertyDirection: case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel: case kAudioStreamPropertyLatency: S(sizeof(UInt32));
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: S(sizeof(AudioStreamBasicDescription));
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats:
            S(sizeof(AudioStreamRangedDescription));
        }
        break;
    case kVolume:
        switch (s) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: S(sizeof(AudioClassID));
        case kAudioObjectPropertyOwner: S(sizeof(AudioObjectID));
        case kAudioObjectPropertyOwnedObjects: S(0);
        case kAudioControlPropertyScope: S(sizeof(AudioObjectPropertyScope));
        case kAudioControlPropertyElement: S(sizeof(AudioObjectPropertyElement));
        case kAudioLevelControlPropertyScalarValue: case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyConvertScalarToDecibels: case kAudioLevelControlPropertyConvertDecibelsToScalar:
            S(sizeof(Float32));
        case kAudioLevelControlPropertyDecibelRange: S(sizeof(AudioValueRange));
        }
        break;
    case kMute:
        switch (s) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass: S(sizeof(AudioClassID));
        case kAudioObjectPropertyOwner: S(sizeof(AudioObjectID));
        case kAudioObjectPropertyOwnedObjects: S(0);
        case kAudioControlPropertyScope: S(sizeof(AudioObjectPropertyScope));
        case kAudioControlPropertyElement: S(sizeof(AudioObjectPropertyElement));
        case kAudioBooleanControlPropertyValue: S(sizeof(UInt32));
        }
        break;
    }
    return kAudioHardwareUnknownPropertyError;
}
#undef S

#define PUT(type, v) do { if (size < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
                          *(type*)out = (v); *outSize = sizeof(type); return 0; } while (0)
static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a,
                                UInt32 qs, const void* q, UInt32 size, UInt32* outSize, void* out) {
    AudioObjectPropertySelector s = a->mSelector;
    Boolean output = a->mScope != kAudioObjectPropertyScopeInput;
    switch (o) {
    case kPlugIn:
        switch (s) {
        case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: PUT(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: PUT(CFStringRef, CFSTR("Popka"));
        case kAudioPlugInPropertyResourceBundle: PUT(CFStringRef, CFSTR(""));
        case kAudioObjectPropertyOwnedObjects: case kAudioPlugInPropertyDeviceList:
            if (!atomic_load(&present)) { *outSize = 0; return 0; }
            PUT(AudioObjectID, kDevice);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            CFStringRef uid = qs == sizeof(CFStringRef) ? *(CFStringRef*)q : NULL;
            PUT(AudioObjectID, atomic_load(&present) && uid && CFStringCompare(uid, CFSTR(DEVICE_UID), 0) == kCFCompareEqualTo ? kDevice : kAudioObjectUnknown);
        }
        }
        break;
    case kDevice:
        switch (s) {
        case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: PUT(AudioObjectID, kPlugIn);
        case kAudioObjectPropertyName: PUT(CFStringRef, CFSTR("PopkaDisplay"));
        case kAudioObjectPropertyManufacturer: PUT(CFStringRef, CFSTR("Popka"));
        case kAudioDevicePropertyDeviceUID: PUT(CFStringRef, CFSTR(DEVICE_UID));
        case kAudioDevicePropertyModelUID: PUT(CFStringRef, CFSTR("com.popka.display.audio.model"));
        case kAudioObjectPropertyOwnedObjects: {
            AudioObjectID list[3] = {kStream, kVolume, kMute};
            UInt32 n = output ? 3 : 0, bytes = (UInt32)(n * sizeof(AudioObjectID));
            if (size < bytes) n = size / sizeof(AudioObjectID), bytes = (UInt32)(n * sizeof(AudioObjectID));
            memcpy(out, list, bytes); *outSize = bytes; return 0;
        }
        case kAudioDevicePropertyTransportType: PUT(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: PUT(AudioObjectID, kDevice);
        case kAudioDevicePropertyClockDomain: PUT(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive: PUT(UInt32, 1);
        case kAudioDevicePropertyDeviceIsRunning: PUT(UInt32, running > 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: PUT(UInt32, output);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, 0);   // звуки системы — на Mac
        case kAudioDevicePropertyLatency: { pthread_mutex_lock(&lock); UInt32 l = latencyFrames; pthread_mutex_unlock(&lock); PUT(UInt32, l); }
        case kAudioDevicePropertySafetyOffset: PUT(UInt32, 0);
        case kAudioDevicePropertyIsHidden: PUT(UInt32, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, PERIOD);
        case kAudioDevicePropertyStreams:
            if (!output) { *outSize = 0; return 0; }
            PUT(AudioObjectID, kStream);
        case kAudioObjectPropertyControlList: {
            AudioObjectID list[2] = {kVolume, kMute};
            UInt32 bytes = size < sizeof(list) ? size / sizeof(AudioObjectID) * sizeof(AudioObjectID) : sizeof(list);
            memcpy(out, list, bytes); *outSize = bytes; return 0;
        }
        case kAudioDevicePropertyNominalSampleRate: PUT(Float64, RATE);
        case kAudioDevicePropertyAvailableNominalSampleRates: { AudioValueRange r = {RATE, RATE}; PUT(AudioValueRange, r); }
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (size < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            ((UInt32*)out)[0] = 1; ((UInt32*)out)[1] = 2; *outSize = 2 * sizeof(UInt32); return 0;
        }
        }
        break;
    case kStream:
        switch (s) {
        case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: PUT(AudioObjectID, kDevice);
        case kAudioObjectPropertyOwnedObjects: *outSize = 0; return 0;
        case kAudioStreamPropertyIsActive: PUT(UInt32, 1);
        case kAudioStreamPropertyDirection: PUT(UInt32, 0);   // вывод
        case kAudioStreamPropertyTerminalType: PUT(UInt32, kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: PUT(UInt32, 1);
        case kAudioStreamPropertyLatency: PUT(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: PUT(AudioStreamBasicDescription, format());
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription r = {format(), {RATE, RATE}};
            PUT(AudioStreamRangedDescription, r);
        }
        }
        break;
    case kVolume:
        switch (s) {
        case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioLevelControlClassID);
        case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioVolumeControlClassID);
        case kAudioObjectPropertyOwner: PUT(AudioObjectID, kDevice);
        case kAudioObjectPropertyOwnedObjects: *outSize = 0; return 0;
        case kAudioControlPropertyScope: PUT(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement: PUT(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
        case kAudioLevelControlPropertyScalarValue: { pthread_mutex_lock(&lock); Float32 v = volume; pthread_mutex_unlock(&lock); PUT(Float32, v); }
        case kAudioLevelControlPropertyDecibelValue: { pthread_mutex_lock(&lock); Float32 v = volume; pthread_mutex_unlock(&lock); PUT(Float32, toDb(v)); }
        case kAudioLevelControlPropertyDecibelRange: { AudioValueRange r = {MIN_DB, 0}; PUT(AudioValueRange, r); }
        case kAudioLevelControlPropertyConvertScalarToDecibels:
            if (size < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            *(Float32*)out = toDb(fminf(1, fmaxf(0, *(Float32*)out))); *outSize = sizeof(Float32); return 0;
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            if (size < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            *(Float32*)out = fromDb(*(Float32*)out); *outSize = sizeof(Float32); return 0;
        }
        break;
    case kMute:
        switch (s) {
        case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioBooleanControlClassID);
        case kAudioObjectPropertyClass: PUT(AudioClassID, kAudioMuteControlClassID);
        case kAudioObjectPropertyOwner: PUT(AudioObjectID, kDevice);
        case kAudioObjectPropertyOwnedObjects: *outSize = 0; return 0;
        case kAudioControlPropertyScope: PUT(AudioObjectPropertyScope, kAudioObjectPropertyScopeOutput);
        case kAudioControlPropertyElement: PUT(AudioObjectPropertyElement, kAudioObjectPropertyElementMain);
        case kAudioBooleanControlPropertyValue: { pthread_mutex_lock(&lock); UInt32 m = muted; pthread_mutex_unlock(&lock); PUT(UInt32, m); }
        }
        break;
    }
    return kAudioHardwareUnknownPropertyError;
}
#undef PUT

static void changed(AudioObjectID o, AudioObjectPropertySelector s) {
    AudioObjectPropertyAddress a = {s, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (host) host->PropertiesChanged(host, o, 1, &a);
}

static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress* a,
                                UInt32 qs, const void* q, UInt32 size, const void* data) {
    AudioObjectPropertySelector s = a->mSelector;
    if (o == kDevice && s == kAudioDevicePropertyNominalSampleRate) {
        if (size < sizeof(Float64) || *(const Float64*)data != RATE) return kAudioHardwareIllegalOperationError;
        return 0;
    }
    if (o == kStream && (s == kAudioStreamPropertyVirtualFormat || s == kAudioStreamPropertyPhysicalFormat)) {
        if (size < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription* f = data;
        return f->mSampleRate == RATE && f->mChannelsPerFrame == CHANNELS && f->mFormatID == kAudioFormatLinearPCM ? 0
             : kAudioDeviceUnsupportedFormatError;
    }
    if (o == kStream && s == kAudioStreamPropertyIsActive) return 0;
    if (o == kVolume && (s == kAudioLevelControlPropertyScalarValue || s == kAudioLevelControlPropertyDecibelValue)) {
        if (size < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
        Float32 v = *(const Float32*)data;
        v = s == kAudioLevelControlPropertyDecibelValue ? fromDb(v) : v;
        v = fminf(1, fmaxf(0, v));
        pthread_mutex_lock(&lock); Boolean ch = v != volume; volume = v; pthread_mutex_unlock(&lock);
        if (ch) { changed(kVolume, kAudioLevelControlPropertyScalarValue); changed(kVolume, kAudioLevelControlPropertyDecibelValue); }
        return 0;
    }
    if (o == kMute && s == kAudioBooleanControlPropertyValue) {
        if (size < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        Boolean m = *(const UInt32*)data != 0;
        pthread_mutex_lock(&lock); Boolean ch = m != muted; muted = m; pthread_mutex_unlock(&lock);
        if (ch) changed(kMute, kAudioBooleanControlPropertyValue);
        return 0;
    }
    return kAudioHardwareUnknownPropertyError;
}

// ── ввод-вывод ──

static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    pthread_mutex_lock(&ioLock);
    if (running++ == 0) { anchorHost = mach_absolute_time(); anchorSample = 0; periods = 0; atomic_store(&framesIn, 0); }
    pthread_mutex_unlock(&ioLock);
    os_log(LOG, "PopkaAudio: звук пошёл (клиентов %u)", running);
    return 0;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    pthread_mutex_lock(&ioLock);
    if (running > 0) running--;
    UInt32 r = running;
    pthread_mutex_unlock(&ioLock);
    os_log(LOG, "PopkaAudio: звук стоп (клиентов %u), кадров пришло %llu", r, atomic_load(&framesIn));
    return 0;
}

static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, Float64* st, UInt64* ht, UInt64* seed) {
    pthread_mutex_lock(&ioLock);
    UInt64 now = mach_absolute_time();
    Float64 perPeriod = ticksPerFrame * PERIOD;
    while (anchorHost + (UInt64)((Float64)(periods + 1) * perPeriod) <= now) periods++;
    *st = anchorSample + (Float64)(periods * PERIOD);
    *ht = anchorHost + (UInt64)((Float64)periods * perPeriod);
    *seed = 1;
    pthread_mutex_unlock(&ioLock);
    return 0;
}

static OSStatus WillDoIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, Boolean* will, Boolean* inPlace) {
    *will = op == kAudioServerPlugInIOOperationWriteMix;
    *inPlace = true;
    return 0;
}

// Поток реального времени: только кольцо и сигнал (без блокировок, выделений и системных вызовов, кроме сигнала).
static OSStatus DoIO(AudioServerPlugInDriverRef d, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 n,
                     const AudioServerPlugInIOCycleInfo* c, void* main, void* secondary) {
    if (op != kAudioServerPlugInIOOperationWriteMix || !main) return 0;
    atomic_fetch_add(&framesIn, n);
    Float32 g = muted ? 0 : volume * volume;   // громкость: скаляр² (~ 40·lg — как шкала в дБ выше)
    const float* in = main;
    UInt64 w = atomic_load_explicit(&written, memory_order_relaxed);
    if (c && (c->mOutputTime.mFlags & kAudioTimeStampHostTimeValid)) {   // когда служба звука хочет это слышать
        atomic_store_explicit(&anchorIdx, w, memory_order_relaxed);
        atomic_store_explicit(&anchorHostT, c->mOutputTime.mHostTime, memory_order_relaxed);
    }
    for (UInt32 i = 0; i < n; i++) {
        size_t k = (size_t)((w + i) % RING) * CHANNELS;
        ring[k] = in[i * CHANNELS] * g;
        ring[k + 1] = in[i * CHANNELS + 1] * g;
    }
    atomic_store_explicit(&written, w + n, memory_order_release);
    semaphore_signal(wake);
    return 0;
}

// ── связь с программой ──

/// Смена темпа часов устройства без скачка: отсчёт — с последней отметки, дальше — новый наклон.
static void setRate(Float64 newPpm) {
    pthread_mutex_lock(&ioLock);
    Float64 perPeriod = ticksPerFrame * PERIOD;
    anchorHost += (UInt64)((Float64)periods * perPeriod);
    anchorSample += (Float64)(periods * PERIOD);
    periods = 0;
    ticksPerFrame = baseTicksPerFrame * (1.0 + newPpm * 1e-6);
    pthread_mutex_unlock(&ioLock);
}

static void* linkLoop(void* arg) {
    struct sockaddr_in app = {0};
    app.sin_family = AF_INET; app.sin_addr.s_addr = htonl(INADDR_LOOPBACK); app.sin_port = htons(APP_PORT);
    static UInt8 pkt[sizeof(struct DataHead) + MAX_SEND * CHANNELS * sizeof(float)];
    UInt32 seq = 0;
    UInt64 lastHello = 0, lastControl = 0;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    for (;;) {
        mach_timespec_t to = {0, 100 * 1000 * 1000};
        semaphore_timedwait(wake, to);
        // звук — программе
        UInt64 w = atomic_load_explicit(&written, memory_order_acquire);
        if (w - readPos > RING) readPos = w - RING / 2;   // поток связи отстал — старое уже затёрто
        while (sock >= 0 && readPos < w) {
            UInt32 k = (UInt32)((w - readPos) < MAX_SEND ? (w - readPos) : MAX_SEND);
            struct DataHead* h = (struct DataHead*)pkt;
            h->magic = MAGIC_DATA; h->seq = seq++; h->frames = (UInt16)k; h->flags = 0; h->pad = 0;
            UInt64 ai = atomic_load_explicit(&anchorIdx, memory_order_relaxed), ah = atomic_load_explicit(&anchorHostT, memory_order_relaxed);
            h->hostTime = ah ? (UInt64)((SInt64)ah + (SInt64)((Float64)((SInt64)readPos - (SInt64)ai) * ticksPerFrame)) : 0;
            float* out = (float*)(pkt + sizeof *h);
            for (UInt32 i = 0; i < k; i++) {
                size_t j = (size_t)((readPos + i) % RING) * CHANNELS;
                out[i * CHANNELS] = ring[j]; out[i * CHANNELS + 1] = ring[j + 1];
            }
            if (atomic_load(&present)) sendto(sock, pkt, sizeof *h + k * CHANNELS * sizeof(float), 0, (struct sockaddr*)&app, sizeof app);
            readPos += k;
        }
        // указания программы
        struct Control c;
        ssize_t r;
        UInt64 now = mach_absolute_time() * tb.numer / tb.denom;
        while (sock >= 0 && (r = recv(sock, &c, sizeof c, MSG_DONTWAIT)) > 0) {
            if (r < (ssize_t)sizeof c || c.magic != MAGIC_CONTROL) continue;
            lastControl = now;
            if (c.ppm != ppm) { ppm = c.ppm; setRate(ppm); }
            pthread_mutex_lock(&lock);
            Boolean latCh = c.latency != latencyFrames;
            latencyFrames = c.latency;
            pthread_mutex_unlock(&lock);
            if (latCh) changed(kDevice, kAudioDevicePropertyLatency);
            if ((Boolean)(c.present != 0) != atomic_load(&present)) {
                atomic_store(&present, c.present != 0);
                os_log(LOG, "PopkaAudio: устройство %{public}s", c.present ? "есть (монитор Малинки)" : "убрано");
                changed(kPlugIn, kAudioPlugInPropertyDeviceList);
                changed(kPlugIn, kAudioObjectPropertyOwnedObjects);
            }
        }
        if (atomic_load(&present) && lastControl && now - lastControl > 2000000000ull) {   // программа молчит — монитора нет
            atomic_store(&present, false);
            if (ppm != 0) { ppm = 0; setRate(0); }
            os_log(LOG, "PopkaAudio: программа молчит 2 с — устройство убрано");
            changed(kPlugIn, kAudioPlugInPropertyDeviceList);
            changed(kPlugIn, kAudioObjectPropertyOwnedObjects);
        }
        // «я здесь» — программе: адрес для ответа
        if (sock >= 0 && now - lastHello > 500000000ull) {
            lastHello = now;
            struct Hello h = {MAGIC_HELLO, running, {0, 0}};
            sendto(sock, &h, sizeof h, 0, (struct sockaddr*)&app, sizeof app);
        }
    }
    return NULL;
}
