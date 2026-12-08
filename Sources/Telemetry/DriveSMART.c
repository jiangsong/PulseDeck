#include "Telemetry.h"
#include <CoreFoundation/CFNumber.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/IOBlockStorageDevice.h>
#include <IOKit/storage/ata/ATASMARTLib.h>
#include <stdbool.h>

int pd_ata_smart_temperature_celsius(const uint8_t *sector, size_t size) {
    if (!sector || size != sizeof(ATASMARTData)) return -1;

    uint8_t checksum = 0;
    for (size_t index = 0; index < size; index++) checksum += sector[index];
    if (checksum != 0) return -1;

    // The conventional ATA layout has two revision bytes and thirty 12-byte attributes.
    // Prefer drive temperature (194) over airflow temperature (190).
    int airflowTemperature = -1;
    for (size_t offset = 2; offset < offsetof(ATASMARTData, offLineDataCollectionStatus); offset += 12) {
        int temperature = sector[offset + 5];
        if (temperature == 0 || temperature > 125) continue;
        if (sector[offset] == 194) return temperature;
        if (sector[offset] == 190) airflowTemperature = temperature;
    }
    return airflowTemperature;
}

PDATASMARTReading pd_ata_smart_read(uint32_t media) {
    PDATASMARTReading reading = { PDATASMARTUnavailable, -1 };
    if (media == IO_OBJECT_NULL || IOObjectRetain(media) != KERN_SUCCESS) return reading;

    io_registry_entry_t device = media;
    while (!IOObjectConformsTo(device, kIOBlockStorageDeviceClass)) {
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t result = IORegistryEntryGetParentEntry(device, kIOServicePlane, &parent);
        IOObjectRelease(device);
        if (result != KERN_SUCCESS || parent == IO_OBJECT_NULL) return reading;
        device = parent;
    }

    CFTypeRef capable = IORegistryEntryCreateCFProperty(device, CFSTR(kIOPropertySMARTCapableKey),
                                                        kCFAllocatorDefault, 0);
    bool supportsATA = capable && CFEqual(capable, kCFBooleanTrue);
    if (capable) CFRelease(capable);
    if (!supportsATA && !IOObjectConformsTo(device, "IOATABlockStorageDevice") &&
        !IOObjectConformsTo(device, "IOAHCIBlockStorageDevice")) {
        IOObjectRelease(device);
        return reading;
    }

    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t result = IOCreatePlugInInterfaceForService(device, kIOATASMARTUserClientTypeID,
                                                            kIOCFPlugInInterfaceID, &plugin, &score);
    IOObjectRelease(device);
    if (result != KERN_SUCCESS || !plugin) return reading;

    IOATASMARTInterface **smart = NULL;
    HRESULT query = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOATASMARTInterfaceID), (void **)&smart);
    if (query == S_OK && smart) {
        Boolean failing = false;
        if ((*smart)->SMARTReturnStatus(smart, &failing) == kIOReturnSuccess) {
            reading.status = failing ? PDATASMARTFailing : PDATASMARTVerified;
        }
        ATASMARTData sector = {0};
        if ((*smart)->SMARTReadData(smart, &sector) == kIOReturnSuccess) {
            reading.temperatureCelsius = pd_ata_smart_temperature_celsius((const uint8_t *)&sector, sizeof(sector));
        }
        (*smart)->Release(smart);
    }
    IODestroyPlugInInterface(plugin);
    return reading;
}
