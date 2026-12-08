#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <net/if.h>
#include <netinet/in.h>
#include "PacketCapture.h"

// Checks open references to this exact local path, including working directories.
bool pd_space_path_idle(const char *path);

typedef enum {
    PDATASMARTUnavailable,
    PDATASMARTVerified,
    PDATASMARTFailing
} PDATASMARTStatus;

typedef struct {
    PDATASMARTStatus status;
    int temperatureCelsius;
} PDATASMARTReading;

// A temperature of -1 signals unavailable data.
int pd_ata_smart_temperature_celsius(const uint8_t *sector, size_t size);
PDATASMARTReading pd_ata_smart_read(uint32_t media);

typedef struct {
    int pid, parent, hasUsage, hasEnergy, hasStatus, isStopped;
    char name[128];
    uint64_t started, cpuNS, memory, readBytes, writeBytes, wakeups, packageIdleWakeups, energyNanojoules;
    uint64_t wallStartUS;
} PDProcess;

// The caller frees the returned rows with free().
size_t pd_copy_processes(PDProcess **out);
int pd_process_path(int pid, char *out, size_t capacity);
int pd_process_working_directory(int pid, char *out, size_t capacity);
// Returns a malloc-owned block of NUL-terminated argv entries and its byte length.
size_t pd_copy_process_arguments(int pid, char **out);
int pd_process_web_app_path(int pid, char *out, size_t capacity);
uint64_t pd_process_start(int pid);
uint64_t pd_process_wall_start(int pid);
size_t pd_cpu_ticks(uint32_t *out, size_t capacity);
int pd_cpu_core_types(uint8_t *out, size_t count);
typedef struct {
    char name[IF_NAMESIZE];
    uint16_t index;
    int isUp, countsTowardTotal;
    uint64_t receivedBytes, sentBytes;
} PDNetworkInterface;
size_t pd_network_interfaces(PDNetworkInterface *out, size_t capacity);
size_t pd_network_interfaces_mib(PDNetworkInterface *out, size_t capacity);
enum PDIPv6AddressKind {
    PDIPv6Other,
    PDIPv6Secured,
    PDIPv6Temporary,
    PDIPv6Dynamic
};
enum PDIPv6AddressKind pd_ipv6_address_kind(int socketFD, const char *interfaceName,
                                           const struct sockaddr_in6 *address);

typedef struct {
    uint64_t total, wired, active, compressed, swapUsed;
    uint64_t pageIns, pageOuts, pageSize;
    int swapAvailable;
} PDMemory;
int pd_memory(PDMemory *out);

enum PDSensorKind {
    PDSensorTemperature,
    PDSensorFan,
    PDSensorVoltage,
    PDSensorCurrent,
    PDSensorPower,
    PDSensorMultiplier
};

enum PDThermalDomain {
    PDThermalUnknown,
    PDThermalCPUEfficiency,
    PDThermalGPU,
    PDThermalCPUPerformance,
    PDThermalCPUSuper
};

typedef struct {
    char name[128];
    double value;
    int kind;
    enum PDThermalDomain thermalDomain;
    uint32_t locationID;
} PDSensor;
enum { PDMaxFans = 10 };

typedef struct {
    double actualRPM, minimumRPM, maximumRPM, targetRPM;
    int mode;
} PDFanReading;

// fanCount is -1 when FNum is unavailable. Unreadable RPM fields are NaN.
size_t pd_smc_sensors(PDSensor *out, size_t capacity, PDFanReading *fans, int *fanCount);

typedef enum {
    PDFanFloorUnavailable,
    PDFanFloorConflict,
    PDFanFloorUnchanged,
    PDFanFloorApplied,
    PDFanFloorRejected,
    PDFanFloorUnverified
} PDFanFloorResult;

typedef enum {
    PDFanControlUnavailable,
    PDFanControlMinimum,
    PDFanControlTargetKeys
} PDFanControlCapability;

// TargetKeys describes SMC metadata. It does not establish write access.
PDFanControlCapability pd_smc_fan_control_capability(void);
bool pd_smc_supports_fan_floor(void);
// Use only in a controller that retains the baseline and restores it when the session ends.
// A conflict means the mode or floor changed outside the controller.
PDFanFloorResult pd_smc_compare_fan_floor(int fan, double expectedRPM, double requestedRPM);

// Mode and target refer to the same validated writable SMC keys.
typedef struct {
    double actualRPM, minimumRPM, maximumRPM, targetRPM;
    int mode;
} PDFanTargetState;
bool pd_smc_read_fan_target(int fan, PDFanTargetState *state);
int pd_smc_read_fan_target_mode(int fan);
PDFanFloorResult pd_smc_acquire_fan_target(int fan, double requestedRPM);
PDFanFloorResult pd_smc_restore_fan_target_mode(int fan, int expectedMode);
PDFanFloorResult pd_smc_compare_fan_target_rpm(int fan, double expectedRPM, double requestedRPM);

size_t pd_hid_temperatures(PDSensor *out, size_t capacity);
double pd_hid_ambient_light(void);
size_t pd_smc_chip_temperatures(PDSensor *out, size_t capacity);

typedef struct PDChipReader PDChipReader;

typedef struct {
    double efficiencyMHz, performanceMHz, graphicsMHz;
    double cpuWatts, graphicsWatts, neuralWatts, memoryWatts;
} PDChipSample;

PDChipReader *pd_chip_create(void);
void pd_chip_destroy(PDChipReader *reader);
void pd_chip_sample(PDChipReader *reader, int includeFrequency, PDChipSample *out);
