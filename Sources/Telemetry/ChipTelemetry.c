#include "Telemetry.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { Efficiency, Performance, Graphics, TableCount };
enum { CPU, GPU, Energy, StreamCount };
enum { CPUPower, GPUPower, NeuralPower, MemoryPower, PowerCount };
enum { MaxStates = 64 };

typedef struct {
    double mhz[MaxStates];
    size_t count;
} FrequencyTable;

typedef struct {
    CFDictionaryRef channels;
    CFMutableDictionaryRef request;
    CFMutableDictionaryRef subscribed;
    CFTypeRef subscription;
    CFDictionaryRef previous;
    uint64_t previousTime;
} ReportStream;

struct PDChipReader {
    void *library;
    CFDictionaryRef (*copyChannels)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t);
    CFTypeRef (*subscribe)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef);
    CFDictionaryRef (*sample)(CFTypeRef, CFMutableDictionaryRef, CFTypeRef);
    CFDictionaryRef (*delta)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
    CFStringRef (*channelName)(CFDictionaryRef);
    int (*stateCount)(CFDictionaryRef);
    CFStringRef (*stateName)(CFDictionaryRef, int);
    int64_t (*residency)(CFDictionaryRef, int);
    CFStringRef (*unit)(CFDictionaryRef);
    int64_t (*energy)(CFDictionaryRef, int);
    FrequencyTable tables[TableCount];
    ReportStream streams[StreamCount];
};

static void loadTable(io_registry_entry_t pmgr, CFStringRef key, FrequencyTable *table) {
    CFTypeRef property = IORegistryEntryCreateCFProperty(pmgr, key, kCFAllocatorDefault, 0);
    if (!property) return;
    if (CFGetTypeID(property) == CFDataGetTypeID()) {
        CFIndex length = CFDataGetLength(property);
        if (length > 0 && length % 8 == 0 && length / 8 <= MaxStates) {
            const UInt8 *bytes = CFDataGetBytePtr(property);
            uint32_t maximum = 0;
            for (CFIndex i = 0; i < length; i += 8) {
                uint32_t raw = (uint32_t)bytes[i] | (uint32_t)bytes[i + 1] << 8
                             | (uint32_t)bytes[i + 2] << 16 | (uint32_t)bytes[i + 3] << 24;
                table->mhz[i / 8] = raw;
                if (raw > maximum) maximum = raw;
            }
            if (maximum >= 100000) {
                double divisor = maximum >= 100000000 ? 1000000.0 : 1000.0;
                table->count = (size_t)(length / 8);
                for (size_t i = 0; i < table->count; i++) table->mhz[i] /= divisor;
            }
        }
    }
    CFRelease(property);
}

static int startStream(PDChipReader *reader, ReportStream *stream, CFStringRef group, CFStringRef subgroup) {
    stream->channels = reader->copyChannels(group, subgroup, 0, 0, 0);
    if (!stream->channels) return 0;
    stream->request = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, stream->channels);
    if (!stream->request) return 0;
    stream->subscription = reader->subscribe(NULL, stream->request, &stream->subscribed, 0, NULL);
    return stream->subscription && stream->subscribed;
}

void pd_chip_destroy(PDChipReader *reader) {
    if (!reader) return;
    for (int i = 0; i < StreamCount; i++) {
        ReportStream *stream = &reader->streams[i];
        if (stream->previous) CFRelease(stream->previous);
        if (stream->subscription) CFRelease(stream->subscription);
        if (stream->subscribed) CFRelease(stream->subscribed);
        if (stream->request) CFRelease(stream->request);
        if (stream->channels) CFRelease(stream->channels);
    }
    if (reader->library) dlclose(reader->library);
    free(reader);
}

PDChipReader *pd_chip_create(void) {
    PDChipReader *reader = calloc(1, sizeof(*reader));
    if (!reader) return NULL;
    io_registry_entry_t pmgr = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("pmgr"));
    if (pmgr) {
        loadTable(pmgr, CFSTR("voltage-states1-sram"), &reader->tables[Efficiency]);
        loadTable(pmgr, CFSTR("voltage-states5-sram"), &reader->tables[Performance]);
        loadTable(pmgr, CFSTR("voltage-states9"), &reader->tables[Graphics]);
        IOObjectRelease(pmgr);
    }

    reader->library = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!reader->library) goto unavailable;
#define LOAD(member, name) \
    reader->member = dlsym(reader->library, name); \
    if (!reader->member) goto unavailable
    LOAD(copyChannels, "IOReportCopyChannelsInGroup");
    LOAD(subscribe, "IOReportCreateSubscription");
    LOAD(sample, "IOReportCreateSamples");
    LOAD(delta, "IOReportCreateSamplesDelta");
    LOAD(channelName, "IOReportChannelGetChannelName");
    LOAD(stateCount, "IOReportStateGetCount");
    LOAD(stateName, "IOReportStateGetNameForIndex");
    LOAD(residency, "IOReportStateGetResidency");
#undef LOAD

    int hasCPU = (reader->tables[Efficiency].count || reader->tables[Performance].count)
        && startStream(reader, &reader->streams[CPU], CFSTR("CPU Stats"), CFSTR("CPU Complex Performance States"));
    int hasGPU = reader->tables[Graphics].count
        && startStream(reader, &reader->streams[GPU], CFSTR("GPU Stats"), CFSTR("GPU Performance States"));
    reader->unit = dlsym(reader->library, "IOReportChannelGetUnitLabel");
    reader->energy = dlsym(reader->library, "IOReportSimpleGetIntegerValue");
    int hasEnergy = reader->unit && reader->energy
        && startStream(reader, &reader->streams[Energy], CFSTR("Energy Model"), NULL);
    if (hasCPU || hasGPU || hasEnergy) return reader;

unavailable:
    pd_chip_destroy(reader);
    return NULL;
}

typedef struct {
    double weighted;
    double active;
} Residency;

static int tableIndex(CFStringRef name, int stream) {
    if (!name) return -1;
    if (stream == GPU) return CFEqual(name, CFSTR("GPUPH")) ? Graphics : -1;
    if (CFStringHasPrefix(name, CFSTR("ECPU"))) return Efficiency;
    if (CFStringHasPrefix(name, CFSTR("PCPU"))) return Performance;
    return -1;
}

static Residency activeResidency(PDChipReader *reader, CFDictionaryRef channel, int tier) {
    const FrequencyTable *table = &reader->tables[tier];
    Residency total = {0};
    int count = reader->stateCount(channel);
    for (int i = 0; i < count; i++) {
        int64_t ticks = reader->residency(channel, i);
        if (ticks < 0) return (Residency){0};
        if (!ticks) continue;
        CFStringRef state = reader->stateName(channel, i);
        char name[32];
        if (!state || !CFStringGetCString(state, name, sizeof(name), kCFStringEncodingUTF8)) {
            return (Residency){0};
        }
        if (!strcmp(name, "IDLE") || !strcmp(name, "OFF") || !strcmp(name, "DOWN")) continue;
        if (name[0] != (tier == Graphics ? 'P' : 'V') || name[1] < '0' || name[1] > '9') {
            return (Residency){0};
        }
        char *end;
        unsigned long slot = strtoul(name + 1, &end, 10);
        if ((tier == Graphics ? *end != '\0' : *end != 'P')
            || slot >= table->count || table->mhz[slot] <= 0) return (Residency){0};
        total.weighted += table->mhz[slot] * (double)ticks;
        total.active += (double)ticks;
    }
    return total;
}

static double joulesPerUnit(CFStringRef unit) {
    if (!unit) return 0;
    if (CFEqual(unit, CFSTR("mJ"))) return 1e-3;
    if (CFEqual(unit, CFSTR("uJ")) || CFEqual(unit, CFSTR("µJ"))) return 1e-6;
    if (CFEqual(unit, CFSTR("nJ"))) return 1e-9;
    return 0;
}

static int energyIndex(CFStringRef name) {
    if (CFEqual(name, CFSTR("CPU Energy"))) return CPUPower;
    if (CFEqual(name, CFSTR("GPU Energy"))) return GPUPower;
    if (CFEqual(name, CFSTR("ANE"))) return NeuralPower;
    if (CFEqual(name, CFSTR("DRAM"))) return MemoryPower;
    return -1;
}

static void readEnergy(PDChipReader *reader, CFDictionaryRef channel, double seconds, double watts[PowerCount]) {
    CFStringRef name = reader->channelName(channel);
    if (!name || seconds <= 0 || seconds > 30) return;
    int index = energyIndex(name);
    if (index < 0) return;
    double scale = joulesPerUnit(reader->unit(channel));
    if (!scale) return;
    int64_t sample = reader->energy(channel, 0);
    if (sample >= 0) watts[index] = (double)sample * scale / seconds;
}

void pd_chip_sample(PDChipReader *reader, int includeFrequency, PDChipSample *out) {
    *out = (PDChipSample){.cpuWatts = -1, .graphicsWatts = -1, .neuralWatts = -1, .memoryWatts = -1};
    if (!reader) return;

    Residency totals[TableCount] = {0};
    double watts[PowerCount] = {-1, -1, -1, -1};
    for (int i = 0; i < StreamCount; i++) {
        ReportStream *stream = &reader->streams[i];
        if (!stream->subscription || !stream->subscribed) continue;
        if (i != Energy && !includeFrequency) {
            if (stream->previous) CFRelease(stream->previous);
            stream->previous = NULL;
            stream->previousTime = 0;
            continue;
        }
        CFDictionaryRef current = reader->sample(stream->subscription, stream->subscribed, NULL);
        CFDictionaryRef previous = stream->previous;
        stream->previous = current;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        uint64_t before = stream->previousTime;
        stream->previousTime = now;
        double seconds = now > before ? (double)(now - before) / 1e9 : 0;
        if (!previous) continue;
        CFDictionaryRef delta = current ? reader->delta(previous, current, NULL) : NULL;
        CFRelease(previous);
        if (!delta) continue;
        CFArrayRef channels = CFDictionaryGetValue(delta, CFSTR("IOReportChannels"));
        if (channels && CFGetTypeID(channels) == CFArrayGetTypeID()) {
            for (CFIndex j = 0; j < CFArrayGetCount(channels); j++) {
                CFDictionaryRef channel = CFArrayGetValueAtIndex(channels, j);
                if (i == Energy) {
                    readEnergy(reader, channel, seconds, watts);
                    continue;
                }
                int tier = tableIndex(reader->channelName(channel), i);
                if (tier < 0) continue;
                Residency measured = activeResidency(reader, channel, tier);
                totals[tier].weighted += measured.weighted;
                totals[tier].active += measured.active;
            }
        }
        CFRelease(delta);
    }

    out->cpuWatts = watts[CPUPower];
    out->graphicsWatts = watts[GPUPower];
    out->neuralWatts = watts[NeuralPower];
    out->memoryWatts = watts[MemoryPower];

    if (totals[Efficiency].active > 0) out->efficiencyMHz = totals[Efficiency].weighted / totals[Efficiency].active;
    if (totals[Performance].active > 0) out->performanceMHz = totals[Performance].weighted / totals[Performance].active;
    if (totals[Graphics].active > 0) out->graphicsMHz = totals[Graphics].weighted / totals[Graphics].active;
}
