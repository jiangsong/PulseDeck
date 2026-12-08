#include "Telemetry.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <errno.h>
#include <ifaddrs.h>
#include <libproc.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_mib.h>
#include <net/if_types.h>
#include <net/route.h>
#include <netinet6/in6_var.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

bool pd_space_path_idle(const char *path) {
    int pids[32];
    return proc_listpidspath(PROC_ALL_PIDS, 0, path, 0, pids, sizeof(pids)) == 0;
}

static int process_table_entry(int pid, struct kinfo_proc *info) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    size_t length = sizeof(*info);
    return sysctl(mib, 4, info, &length, NULL, 0) == 0 &&
           length == sizeof(*info) && info->kp_proc.p_pid == pid;
}

static uint64_t process_table_start(const struct kinfo_proc *info) {
    struct timeval start = info->kp_proc.p_starttime;
    if (start.tv_sec <= 0 || start.tv_usec < 0 || start.tv_usec >= 1000000) return 0;
    return (uint64_t)start.tv_sec * 1000000 + (uint64_t)start.tv_usec;
}

size_t pd_copy_processes(PDProcess **out) {
    *out = NULL;
    int estimated = proc_listallpids(NULL, 0);
    if (estimated <= 0) return 0;
    size_t capacity = (size_t)estimated + 128;
    int *pids = NULL;
    int found = 0;
    while (capacity <= INT_MAX / sizeof(*pids)) {
        pids = malloc(capacity * sizeof(*pids));
        if (!pids) return 0;
        found = proc_listallpids(pids, (int)(capacity * sizeof(*pids)));
        if (found > 0 && (size_t)found < capacity) break;
        free(pids);
        pids = NULL;
        if (found <= 0) return 0;
        capacity *= 2;
    }
    if (!pids) return 0;
    PDProcess *rows = malloc((size_t)found * sizeof(*rows));
    if (!rows) {
        free(pids);
        return 0;
    }
    size_t written = 0;
    mach_timebase_info_data_t timebase = {0};
    mach_timebase_info(&timebase);
#if defined(RUSAGE_INFO_V6) && defined(__arm64__)
    int energyAvailable = 0;
    if (__builtin_available(macOS 15.0, *)) energyAvailable = 1;
#endif
    for (int i = 0; i < found; ++i) {
        if (pids[i] <= 0) continue;
        PDProcess row = {.pid = pids[i]};
        int named = proc_name(row.pid, row.name, sizeof(row.name)) > 0;
        struct proc_bsdinfo bsd = {0};
        if (named && proc_pidinfo(row.pid, PROC_PIDTBSDINFO, 0, &bsd, sizeof(bsd)) == sizeof(bsd)) {
            row.parent = (int)bsd.pbi_ppid;
            row.hasStatus = bsd.pbi_status != 0;
            row.isStopped = bsd.pbi_status == SSTOP;
            if (bsd.pbi_start_tvsec != 0 && bsd.pbi_start_tvusec < 1000000) {
                row.wallStartUS = bsd.pbi_start_tvsec * 1000000 + bsd.pbi_start_tvusec;
            }
        } else {
            // macOS can expose the process table while denying libproc access.
            struct kinfo_proc info = {0};
            if (process_table_entry(row.pid, &info)) {
                if (!named && info.kp_proc.p_comm[0] != '\0') {
                    strlcpy(row.name, info.kp_proc.p_comm, sizeof(row.name));
                    named = 1;
                }
                row.parent = info.kp_eproc.e_ppid;
                row.hasStatus = info.kp_proc.p_stat != 0;
                row.isStopped = info.kp_proc.p_stat == SSTOP;
                row.wallStartUS = process_table_start(&info);
            }
            if (!named) continue;
        }
        int flavor = RUSAGE_INFO_V4;
#if defined(RUSAGE_INFO_V6) && defined(__arm64__)
        // V6 retains the V4 fields at the start of the buffer.
        struct rusage_info_v6 usage = {0};
        if (energyAvailable) flavor = RUSAGE_INFO_V6;
#else
        struct rusage_info_v4 usage = {0};
#endif
        int result = proc_pid_rusage(row.pid, flavor, (rusage_info_t *)&usage);
#if defined(RUSAGE_INFO_V6) && defined(__arm64__)
        if (flavor == RUSAGE_INFO_V6) {
            if (result == 0) {
                row.hasEnergy = 1;
                row.energyNanojoules = usage.ri_energy_nj;
            } else if (errno == EINVAL) {
                energyAvailable = 0;
                result = proc_pid_rusage(row.pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage);
            }
        }
#endif
        if (result == 0) {
            row.hasUsage = 1;
            row.started = usage.ri_proc_start_abstime;
            if (timebase.denom != 0) {
                __uint128_t ticks = (__uint128_t)usage.ri_user_time + usage.ri_system_time;
                row.cpuNS = (uint64_t)(ticks * timebase.numer / timebase.denom);
            }
            row.memory = usage.ri_phys_footprint;
            row.readBytes = usage.ri_diskio_bytesread;
            row.writeBytes = usage.ri_diskio_byteswritten;
            row.wakeups = usage.ri_interrupt_wkups;
            row.packageIdleWakeups = usage.ri_pkg_idle_wkups;
        }
        rows[written++] = row;
    }
    free(pids);
    *out = rows;
    return written;
}

int pd_process_path(int pid, char *out, size_t capacity) {
    return proc_pidpath(pid, out, (uint32_t)capacity);
}

int pd_process_working_directory(int pid, char *out, size_t capacity) {
    struct proc_vnodepathinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) != sizeof(info)) return 0;
    size_t length = strnlen(info.pvi_cdir.vip_path, sizeof(info.pvi_cdir.vip_path));
    if (length == 0 || length >= capacity || length >= sizeof(info.pvi_cdir.vip_path)) return 0;
    memcpy(out, info.pvi_cdir.vip_path, length + 1);
    return (int)length;
}

size_t pd_copy_process_arguments(int pid, char **out) {
    *out = NULL;
    int limit = 0;
    size_t limitSize = sizeof(limit);
    int limitMib[] = {CTL_KERN, KERN_ARGMAX};
    if (sysctl(limitMib, 2, &limit, &limitSize, NULL, 0) != 0 || limit <= (int)sizeof(int)) return 0;

    char *buffer = malloc((size_t)limit);
    if (!buffer) return 0;
    int mib[] = {CTL_KERN, KERN_PROCARGS2, pid};
    size_t size = (size_t)limit;
    size_t result = 0;
    if (sysctl(mib, 3, buffer, &size, NULL, 0) == 0 && size > sizeof(int)) {
        int argc = 0;
        memcpy(&argc, buffer, sizeof(argc));
        const char *end = buffer + size;
        const char *executable = buffer + sizeof(argc);
        const char *argument = memchr(executable, '\0', (size_t)(end - executable));
        // Skip the executable record and its NUL padding, then read only argc arguments.
        if (argument) {
            while (argument < end && *argument == '\0') ++argument;
        }
        if (argc > 0 && argument && (size_t)(end - argument) >= (size_t)argc) {
            const char *next = argument;
            for (int index = 0; index < argc; ++index) {
                const char *terminator = memchr(next, '\0', (size_t)(end - next));
                if (!terminator) { next = NULL; break; }
                next = terminator + 1;
            }
            if (next) {
                result = (size_t)(next - argument);
                memmove(buffer, argument, result);
                *out = buffer;
                return result;
            }
        }
    }
    free(buffer);
    return result;
}

int pd_process_web_app_path(int pid, char *out, size_t capacity) {
    char *arguments = NULL;
    size_t size = pd_copy_process_arguments(pid, &arguments);
    if (!arguments) return 0;
    const char *end = arguments + size;
    const char *argument = arguments + strlen(arguments) + 1; // Skip argv[0].
    int result = 0;
    for (; argument < end; argument += strlen(argument) + 1) {
        if (strcmp(argument, "--bundlepath") != 0) continue;
        argument += strlen(argument) + 1;
        if (argument < end && *argument == '/') {
            size_t length = strlen(argument);
            if (length < capacity) {
                memcpy(out, argument, length + 1);
                result = (int)length;
            }
        }
        break;
    }
    free(arguments);
    return result;
}

uint64_t pd_process_start(int pid) {
    struct rusage_info_v4 usage = {0};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) return 0;
    return usage.ri_proc_start_abstime;
}

uint64_t pd_process_wall_start(int pid) {
    struct kinfo_proc info = {0};
    return process_table_entry(pid, &info) ? process_table_start(&info) : 0;
}

size_t pd_cpu_ticks(uint32_t *out, size_t capacity) {
    natural_t cores = 0;
    mach_msg_type_number_t words = 0;
    processor_info_array_t ticks = NULL;
    host_t host = mach_host_self();
    kern_return_t result = host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cores, &ticks, &words);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS) return 0;
    size_t n = words < capacity ? words : capacity;
    memcpy(out, ticks, n * sizeof(*out));
    vm_deallocate(mach_task_self(), (vm_address_t)ticks, words * sizeof(*ticks));
    return n;
}

enum { MaxCPUPerfLevels = 3, CPUPerfLevelNameSize = 32 };

typedef struct {
    char name[CPUPerfLevelNameSize];
    int expected;
    int found;
    uint8_t cluster;
    uint8_t type;
} CPUPerfLevel;

static int configureCPUPerfLevels(CPUPerfLevel *levels, int levelCount, size_t logicalCount) {
    size_t total = 0;
    for (int index = 0; index < levelCount; ++index) {
        CPUPerfLevel *level = &levels[index];
        if (!strcmp(level->name, "Super")) {
            level->cluster = 'P';
            level->type = 'S';
        } else if (!strcmp(level->name, "Performance")) {
            // Device tree uses M for the middle tier on chips with Super cores.
            level->cluster = !strcmp(levels[0].name, "Super") ? 'M' : 'P';
            level->type = 'P';
        } else if (!strcmp(level->name, "Efficiency")) {
            level->cluster = 'E';
            level->type = 'E';
        } else {
            return 0;
        }
        if (level->expected <= 0 || (size_t)level->expected > logicalCount - total) return 0;
        total += (size_t)level->expected;
        for (int previous = 0; previous < index; ++previous) {
            if (levels[previous].cluster == level->cluster || levels[previous].type == level->type) return 0;
        }
    }
    return total == logicalCount;
}

static int recordCPUCore(CPUPerfLevel *levels, int levelCount, uint8_t *types, size_t logicalID, uint8_t cluster) {
    for (int index = 0; index < levelCount; ++index) {
        CPUPerfLevel *level = &levels[index];
        if (level->cluster != cluster) continue;
        if (types[logicalID]) return 0;
        ++level->found;
        types[logicalID] = level->type;
        return 1;
    }
    return 1;
}

static int matchesCPUPerfLevels(const CPUPerfLevel *levels, int levelCount) {
    for (int index = 0; index < levelCount; ++index) {
        if (levels[index].found != levels[index].expected) return 0;
    }
    return 1;
}

int pd_cpu_core_types(uint8_t *out, size_t count) {
    int levelCount = 0;
    size_t size = sizeof(levelCount);
    if (sysctlbyname("hw.nperflevels", &levelCount, &size, NULL, 0) != 0 ||
        size != sizeof(levelCount) || levelCount < 2 || levelCount > MaxCPUPerfLevels) return 0;
    CPUPerfLevel levels[MaxCPUPerfLevels] = {0};
    for (int index = 0; index < levelCount; ++index) {
        CPUPerfLevel *level = &levels[index];
        char key[40];
        snprintf(key, sizeof(key), "hw.perflevel%d.name", index);
        size = sizeof(level->name) - 1;
        if (sysctlbyname(key, level->name, &size, NULL, 0) != 0) return 0;
        snprintf(key, sizeof(key), "hw.perflevel%d.logicalcpu_max", index);
        size = sizeof(level->expected);
        if (sysctlbyname(key, &level->expected, &size, NULL, 0) != 0 || size != sizeof(level->expected)) return 0;
    }
    if (!configureCPUPerfLevels(levels, levelCount, count)) return 0;

    io_registry_entry_t cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus");
    if (!cpus) return 0;
    io_iterator_t children = IO_OBJECT_NULL;
    kern_return_t result = IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &children);
    IOObjectRelease(cpus);
    if (result != KERN_SUCCESS) return 0;
    uint8_t *types = calloc(count, sizeof(*types));
    if (!types) {
        IOObjectRelease(children);
        return 0;
    }
    int uniqueIDs = 1;
    io_registry_entry_t entry;
    while (uniqueIDs && (entry = IOIteratorNext(children)) != IO_OBJECT_NULL) {
        CFTypeRef id = IORegistryEntryCreateCFProperty(entry, CFSTR("logical-cpu-id"), NULL, 0);
        CFTypeRef cluster = IORegistryEntryCreateCFProperty(entry, CFSTR("cluster-type"), NULL, 0);
        IOObjectRelease(entry);
        int32_t logicalID = -1;
        if (id && CFGetTypeID(id) == CFNumberGetTypeID() &&
            CFNumberGetValue(id, kCFNumberSInt32Type, &logicalID) &&
            logicalID >= 0 && (size_t)logicalID < count &&
            cluster && CFGetTypeID(cluster) == CFDataGetTypeID()) {
            CFDataRef data = cluster;
            CFIndex length = CFDataGetLength(data);
            const UInt8 *bytes = CFDataGetBytePtr(data);
            if (length == 1 || (length == 2 && bytes[1] == 0)) {
                uniqueIDs = recordCPUCore(levels, levelCount, types, (size_t)logicalID, bytes[0]);
            }
        }
        if (id) CFRelease(id);
        if (cluster) CFRelease(cluster);
    }
    IOObjectRelease(children);

    int valid = 0;
    // BASIC_INFO uses the same array order as CPU_LOAD_INFO and exposes each logical CPU ID.
    if (uniqueIDs && matchesCPUPerfLevels(levels, levelCount)) {
        natural_t cores = 0;
        mach_msg_type_number_t words = 0;
        processor_info_array_t info = NULL;
        host_t host = mach_host_self();
        result = host_processor_info(host, PROCESSOR_BASIC_INFO, &cores, &info, &words);
        mach_port_deallocate(mach_task_self(), host);
        if (result == KERN_SUCCESS) {
            valid = cores == count && words == cores * PROCESSOR_BASIC_INFO_COUNT;
            processor_basic_info_t basic = (processor_basic_info_t)info;
            for (size_t index = 0; valid && index < count; ++index) {
                integer_t slot = basic[index].slot_num;
                valid = slot >= 0 && (size_t)slot < count && types[slot] != 0;
                if (valid) {
                    out[index] = types[slot];
                    types[slot] = 0;
                }
            }
            vm_deallocate(mach_task_self(), (vm_address_t)info, words * sizeof(*info));
        }
    }
    free(types);
    return valid;
}

int pd_memory(PDMemory *out) {
    vm_statistics64_data_t stats = {0};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    host_t host = mach_host_self();
    kern_return_t result = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&stats, &count);
    mach_port_deallocate(mach_task_self(), host);
    if (result != KERN_SUCCESS) return 0;
    size_t size = sizeof(out->total);
    if (sysctlbyname("hw.memsize", &out->total, &size, NULL, 0) != 0) return 0;
    out->wired = stats.wire_count * (uint64_t)vm_kernel_page_size;
    out->active = stats.internal_page_count > stats.purgeable_count
        ? (stats.internal_page_count - stats.purgeable_count) * (uint64_t)vm_kernel_page_size : 0;
    out->compressed = stats.compressor_page_count * (uint64_t)vm_kernel_page_size;
    out->pageIns = stats.pageins;
    out->pageOuts = stats.pageouts;
    out->pageSize = vm_kernel_page_size;
    struct xsw_usage swap = {0};
    size = sizeof(swap);
    out->swapAvailable = sysctlbyname("vm.swapusage", &swap, &size, NULL, 0) == 0;
    if (out->swapAvailable) out->swapUsed = swap.xsu_used;
    return 1;
}

enum PDIPv6AddressKind pd_ipv6_address_kind(int socketFD, const char *interfaceName,
                                           const struct sockaddr_in6 *address) {
    struct in6_ifreq request = {0};
    if (socketFD < 0 || strlcpy(request.ifr_name, interfaceName, sizeof(request.ifr_name)) >= sizeof(request.ifr_name)) {
        return PDIPv6Other;
    }
    request.ifr_ifru.ifru_addr = *address;
    if (ioctl(socketFD, SIOCGIFAFLAG_IN6, &request) != 0) {
        return PDIPv6Other;
    }
    const int flags = request.ifr_ifru.ifru_flags6;
    if (flags & IN6_IFF_TEMPORARY) return PDIPv6Temporary;
    if (flags & IN6_IFF_DYNAMIC) return PDIPv6Dynamic;
    if (flags & IN6_IFF_SECURED) return PDIPv6Secured;
    return PDIPv6Other;
}

size_t pd_network_interfaces(PDNetworkInterface *out, size_t capacity) {
    int mib[] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
    size_t size = 0;
    if (sysctl(mib, 6, NULL, &size, NULL, 0) != 0 || !size) return 0;
    char *buffer = malloc(size);
    if (!buffer) return 0;
    size_t count = 0;
    if (sysctl(mib, 6, buffer, &size, NULL, 0) == 0) {
        for (size_t offset = 0; size - offset >= sizeof(struct if_msghdr); ) {
            const struct if_msghdr *header = (const void *)(buffer + offset);
            if (!header->ifm_msglen || header->ifm_msglen > size - offset) break;
            if (header->ifm_type == RTM_IFINFO2 && header->ifm_msglen >= sizeof(struct if_msghdr2)) {
                struct if_msghdr2 item;
                memcpy(&item, header, sizeof(item));
                if (!(item.ifm_flags & IFF_LOOPBACK)) {
                    const size_t addressSize = header->ifm_msglen - sizeof(item);
                    const struct sockaddr_dl *link = (const void *)(buffer + offset + sizeof(item));
                    const size_t nameOffset = offsetof(struct sockaddr_dl, sdl_data);
                    PDNetworkInterface row = {
                        .index = item.ifm_index,
                        .isUp = (item.ifm_flags & IFF_UP) != 0,
                        .countsTowardTotal = item.ifm_data.ifi_type == IFT_ETHER,
                        .receivedBytes = item.ifm_data.ifi_ibytes,
                        .sentBytes = item.ifm_data.ifi_obytes
                    };
                    if (item.ifm_addrs == RTA_IFP && addressSize >= nameOffset && link->sdl_family == AF_LINK &&
                        link->sdl_len <= addressSize && nameOffset + link->sdl_nlen <= link->sdl_len &&
                        link->sdl_nlen > 0 && link->sdl_nlen < sizeof(row.name) &&
                        link->sdl_index == item.ifm_index) {
                        memcpy(row.name, link->sdl_data, link->sdl_nlen);
                    } else {
                        char name[IF_NAMESIZE];
                        if (if_indextoname(item.ifm_index, name)) strlcpy(row.name, name, sizeof(row.name));
                    }
                    if (row.name[0]) {
                        if (count < capacity) out[count] = row;
                        ++count;
                    }
                }
            }
            offset += header->ifm_msglen;
        }
    }
    free(buffer);
    return count;
}

size_t pd_network_interfaces_mib(PDNetworkInterface *out, size_t capacity) {
    struct if_nameindex *interfaces = if_nameindex();
    if (!interfaces) return 0;
    size_t count = 0;
    for (const struct if_nameindex *entry = interfaces; entry->if_index; ++entry) {
        if (entry->if_index > UINT16_MAX) continue;
        int mib[] = {CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, (int)entry->if_index, IFDATA_GENERAL};
        struct ifmibdata stats;
        size_t size = sizeof(stats);
        if (sysctl(mib, 6, &stats, &size, NULL, 0) != 0 || size != sizeof(stats) ||
            strncmp(stats.ifmd_name, entry->if_name, sizeof(stats.ifmd_name)) != 0 ||
            (stats.ifmd_flags & IFF_LOOPBACK)) continue;

        PDNetworkInterface row = {
            .index = (uint16_t)entry->if_index,
            .isUp = (stats.ifmd_flags & IFF_UP) != 0,
            .countsTowardTotal = stats.ifmd_data.ifi_type == IFT_ETHER,
            .receivedBytes = stats.ifmd_data.ifi_ibytes,
            .sentBytes = stats.ifmd_data.ifi_obytes
        };
        if (strlcpy(row.name, entry->if_name, sizeof(row.name)) >= sizeof(row.name)) continue;
        if (count < capacity) out[count] = row;
        ++count;
    }
    if_freenameindex(interfaces);
    return count;
}

#include <dlfcn.h>
#include <math.h>
#include <stdio.h>



typedef struct {
    uint8_t major, minor, build, reserved;
    uint16_t release;
} SMCVersion;

typedef struct {
    uint32_t version, cpu, gpu, memory;
} SMCLimits;

typedef struct {
    uint32_t size, type;
    uint8_t attributes;
} SMCKeyInfo;

typedef struct {
    uint32_t key;
    SMCVersion version;
    SMCLimits limits;
    SMCKeyInfo keyInfo;
    uint8_t result, status, command;
    uint32_t index;
    uint8_t bytes[32];
} SMCMessage;

static int smc_call(io_connect_t connection, const SMCMessage *input, SMCMessage *output) {
    size_t size = sizeof(*output);
    memset(output, 0, size);
    return IOConnectCallStructMethod(connection, 2, input, sizeof(*input), output, &size) == KERN_SUCCESS
        && size == sizeof(*output) && output->result == 0;
}

static SMCMessage smc_request(const char *key, uint8_t command) {
    SMCMessage input = {.command = command};
    for (int i = 0; i < 4; ++i) input.key = (input.key << 8) | (unsigned char)key[i];
    return input;
}

static int smc_read_bytes(io_connect_t connection, const char *key, SMCKeyInfo *info, SMCMessage *output) {
    SMCMessage input = smc_request(key, 9);
    if (!smc_call(connection, &input, output)) return 0;
    *info = output->keyInfo;
    if (!info->size || info->size > sizeof(output->bytes)) return 0;
    input.keyInfo.size = info->size;
    input.command = 5;
    return smc_call(connection, &input, output);
}

static int smc_read(io_connect_t connection, const char *key, double *value) {
    SMCKeyInfo info;
    SMCMessage output;
    if (!smc_read_bytes(connection, key, &info, &output)) return 0;
    switch (info.type) {
        case 0x75693820: // ui8
            if (info.size != 1) return 0;
            *value = output.bytes[0];
            break;
        case 0x75693136: // ui16
            if (info.size != 2) return 0;
            *value = (output.bytes[0] << 8) | output.bytes[1];
            break;
        case 0x66706532: // fpe2
            if (info.size != 2) return 0;
            *value = ((output.bytes[0] << 8) | output.bytes[1]) / 4.0;
            break;
        case 0x73703738: // sp78, signed 7.8 fixed point
            if (info.size != 2) return 0;
            *value = (int16_t)((output.bytes[0] << 8) | output.bytes[1]) / 256.0;
            break;
        case 0x66703838: // fp88, unsigned 8.8 fixed point
            if (info.size != 2) return 0;
            *value = ((output.bytes[0] << 8) | output.bytes[1]) / 256.0;
            break;
        case 0x66703265: // fp2e, unsigned 2.14 fixed point
            if (info.size != 2) return 0;
            *value = ((output.bytes[0] << 8) | output.bytes[1]) / 16384.0;
            break;
        case 0x666c7420: { // flt
            float number;
            if (info.size != sizeof(number)) return 0;
            memcpy(&number, output.bytes, sizeof(number));
            *value = number;
            break;
        }
        default: return 0;
    }
    return isfinite(*value);
}

static io_connect_t smc_open(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return IO_OBJECT_NULL;
    io_connect_t connection = IO_OBJECT_NULL;
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    return result == KERN_SUCCESS ? connection : IO_OBJECT_NULL;
}

static double smc_fan_rpm(io_connect_t connection, char index, char first, char second) {
    const char key[] = {'F', index, first, second, 0};
    double rpm;
    return smc_read(connection, key, &rpm) && rpm >= 0 && rpm <= 30000 ? rpm : NAN;
}

static int smc_fan_mode(io_connect_t connection, char index) {
    char key[] = {'F', index, 'M', 'd', 0};
    double mode;
    if (!smc_read(connection, key, &mode)) {
        key[2] = 'm';
        if (!smc_read(connection, key, &mode)) return -1;
    }
    return mode >= 0 && mode <= UINT8_MAX && mode == floor(mode) ? (int)mode : -1;
}

typedef enum {
    SMCFanFloorFixed = 0x66706532, // fpe2
    SMCFanFloorFloat = 0x666c7420, // flt
} SMCFanFloorType;

static int smc_writable_fan_rpm(io_connect_t connection, const char *key,
                                SMCFanFloorType type, double *value) {
    SMCKeyInfo info;
    SMCMessage output;
    if (!smc_read_bytes(connection, key, &info, &output) ||
        info.type != (uint32_t)type || !(info.attributes & 0x40)) return 0;
    if (type == SMCFanFloorFixed && info.size == 2) {
        *value = ((output.bytes[0] << 8) | output.bytes[1]) / 4.0;
        return 1;
    }
    if (type == SMCFanFloorFloat && info.size == sizeof(float)) {
        float rpm;
        memcpy(&rpm, output.bytes, sizeof(rpm));
        *value = rpm;
        return isfinite(rpm) && rpm >= 0;
    }
    return 0;
}

static int smc_encode_fan_floor(SMCMessage *input, SMCFanFloorType type, double rpm) {
    if (!isfinite(rpm) || rpm < 0) return 0;
    if (type == SMCFanFloorFixed) {
        double encoded = rpm * 4;
        if (encoded > UINT16_MAX || encoded != floor(encoded)) return 0;
        input->keyInfo.size = 2;
        input->bytes[0] = (uint8_t)((uint16_t)encoded >> 8);
        input->bytes[1] = (uint8_t)(uint16_t)encoded;
    } else {
        if (rpm > 30000) return 0;
        float encoded = (float)rpm;
        if ((double)encoded != rpm) return 0;
        input->keyInfo.size = sizeof(encoded);
        memcpy(input->bytes, &encoded, sizeof(encoded));
    }
    return 1;
}

static int smc_fan_count(io_connect_t connection) {
    double count;
    if (!smc_read(connection, "FNum", &count) ||
        count < 0 || count > PDMaxFans || count != floor(count)) return -1;
    return (int)count;
}

static PDFanFloorResult smc_compare_fan_floor(io_connect_t connection, int fan, SMCFanFloorType type,
                                             double expectedRPM, double requestedRPM) {
    if (fan < 0 || fan >= smc_fan_count(connection)) return PDFanFloorUnavailable;

    char index = (char)('0' + fan);
    double forcedMask;
    int hasMask = smc_read(connection, "FS! ", &forcedMask) && forcedMask >= 0 && forcedMask <= UINT16_MAX
        && forcedMask == floor(forcedMask);
    int mode = smc_fan_mode(connection, index);
    if ((hasMask && ((uint16_t)forcedMask & (1U << fan))) || (mode >= 0 && mode != 0 && mode != 3))
        return PDFanFloorConflict;
    if (mode < 0 && (type == SMCFanFloorFloat || !hasMask)) return PDFanFloorUnavailable;

    const char key[] = {'F', index, 'M', 'n', 0};
    const double maximum = smc_fan_rpm(connection, index, 'M', 'x');
    double before;
    SMCMessage input = smc_request(key, 6), output;
    if (!isfinite(maximum) || maximum <= 0 || requestedRPM > maximum ||
        !smc_encode_fan_floor(&input, type, expectedRPM) ||
        !smc_encode_fan_floor(&input, type, requestedRPM) ||
        !smc_writable_fan_rpm(connection, key, type, &before) || before > maximum)
        return PDFanFloorUnavailable;
    if (before != expectedRPM) return PDFanFloorConflict;
    if (before == requestedRPM) return PDFanFloorUnchanged;

    // Even a failed call can have reached the controller. Apple Silicon can publish
    // the change asynchronously, so an unchanged first read does not settle the write.
    const int acknowledged = smc_call(connection, &input, &output);
    const int retries = type == SMCFanFloorFloat ? 40 : 0;
    const struct timespec delay = {.tv_nsec = 50000000};
    for (int attempt = 0; ; ++attempt) {
        double after;
        int readable = smc_writable_fan_rpm(connection, key, type, &after);
        if (readable && after == requestedRPM) return PDFanFloorApplied;
        if (readable && after != before) return PDFanFloorConflict;
        if (attempt == retries) {
            return readable && (!acknowledged || retries == 0)
                ? PDFanFloorRejected : PDFanFloorUnverified;
        }
        nanosleep(&delay, NULL);
    }
}

#if defined(__x86_64__)
static int smc_native_intel(void) {
    int translated = 0;
    size_t length = sizeof(translated);
    int result = sysctlbyname("sysctl.proc_translated", &translated, &length, NULL, 0);
    return !translated && (result == 0 || errno == ENOENT);
}
#endif

#if defined(__arm64__)
static int smc_read_writable_fan_mode(io_connect_t connection, const char *key) {
    SMCKeyInfo info;
    SMCMessage output;
    return smc_read_bytes(connection, key, &info, &output) &&
        info.type == 0x75693820 && info.size == 1 && (info.attributes & 0x40) ? output.bytes[0] : -1;
}

static int smc_fan_target_mode(io_connect_t connection, int fan, char modeKey[5]) {
    if (fan < 0 || fan >= smc_fan_count(connection)) return -1;
    const char preferredMode[] = {'F', (char)('0' + fan), 'M', 'd', 0};
    memcpy(modeKey, preferredMode, sizeof(preferredMode));
    int mode = smc_read_writable_fan_mode(connection, modeKey);
    if (mode < 0) {
        modeKey[2] = 'm';
        mode = smc_read_writable_fan_mode(connection, modeKey);
    }
    return mode;
}

static bool smc_read_fan_target(io_connect_t connection, int fan, PDFanTargetState *state, char modeKey[5]) {
    int mode = smc_fan_target_mode(connection, fan, modeKey);
    if (mode < 0) return false;
    const char index = (char)('0' + fan);
    const char targetKey[] = {'F', index, 'T', 'g', 0};
    const double minimum = smc_fan_rpm(connection, index, 'M', 'n');
    const double maximum = smc_fan_rpm(connection, index, 'M', 'x');
    double target;
    if (!(maximum >= 2 && minimum <= maximum) ||
        !smc_writable_fan_rpm(connection, targetKey, SMCFanFloorFloat, &target) || target > maximum) return false;
    *state = (PDFanTargetState){smc_fan_rpm(connection, index, 'A', 'c'), minimum, maximum, target, mode};
    return true;
}

static PDFanFloorResult smc_write_fan_target(io_connect_t connection, const SMCMessage *input,
                                            const char *key, bool isMode, double requested, bool needsAcknowledgment) {
    SMCMessage output;
    // A transport error does not establish that the SMC ignored the write.
    const bool acknowledged = smc_call(connection, input, &output);
    const struct timespec delay = {.tv_nsec = 50000000};
    const bool restoring = isMode && requested == 0;
    int consecutiveMatches = 0;
    for (int attempt = 0; attempt <= 20; ++attempt) {
        double value;
        bool read;
        if (isMode) {
            value = smc_read_writable_fan_mode(connection, key);
            read = value >= 0;
        } else {
            read = smc_writable_fan_rpm(connection, key, SMCFanFloorFloat, &value);
        }
        // An automatic-mode recovery can be sent while mode still reads 0
        // after an ambiguous acquire. Give firmware time to settle before confirming it.
        consecutiveMatches = read && value == requested ? consecutiveMatches + 1 : 0;
        if ((!needsAcknowledgment || acknowledged) && consecutiveMatches > 0 &&
            (!restoring || (attempt == 20 && consecutiveMatches >= 4)))
            return PDFanFloorApplied;
        if (attempt < 20) nanosleep(&delay, NULL);
    }
    return PDFanFloorUnverified;
}

static bool smc_can_set_fan_target(const PDFanTargetState *state, double rpm) {
    return state->actualRPM >= 0 && state->actualRPM <= rpm && state->targetRPM <= rpm &&
        rpm >= state->minimumRPM && rpm <= state->maximumRPM && (double)(float)rpm == rpm;
}

static PDFanFloorResult smc_acquire_fan_target(io_connect_t connection, int fan, double rpm) {
    PDFanTargetState state;
    char key[5];
    if (!smc_read_fan_target(connection, fan, &state, key)) return PDFanFloorUnavailable;
    if (state.mode != 0 || !smc_can_set_fan_target(&state, rpm)) return PDFanFloorConflict;
    SMCMessage input = smc_request(key, 6);
    input.keyInfo.size = 1;
    input.bytes[0] = 1;
    return smc_write_fan_target(connection, &input, key, true, 1, false);
}

static PDFanControlCapability smc_fan_control_capability(io_connect_t connection) {
    const int count = smc_fan_count(connection);
    bool minimumSupported = count > 0;
    bool targetKeysPresent = count > 0;
    for (int fan = 0; fan < count && (minimumSupported || targetKeysPresent); ++fan) {
        char index = (char)('0' + fan);
        const double maximum = smc_fan_rpm(connection, index, 'M', 'x');
        const char minimumKey[] = {'F', index, 'M', 'n', 0};
        double writableMinimum;
        minimumSupported = minimumSupported && maximum >= 2 && maximum <= UINT16_MAX / 4.0 &&
            smc_writable_fan_rpm(connection, minimumKey, SMCFanFloorFloat, &writableMinimum) &&
            writableMinimum <= maximum && smc_fan_mode(connection, index) >= 0;
        if (targetKeysPresent) {
            PDFanTargetState state;
            char modeKey[5];
            targetKeysPresent = smc_read_fan_target(connection, fan, &state, modeKey);
        }
    }
    if (minimumSupported) return PDFanControlMinimum;
    return targetKeysPresent ? PDFanControlTargetKeys : PDFanControlUnavailable;
}
#endif

bool pd_smc_read_fan_target(int fan, PDFanTargetState *state) {
#if defined(__arm64__)
    if (!state) return false;
    io_connect_t connection = smc_open();
    if (!connection) return false;
    char modeKey[5];
    bool result = smc_read_fan_target(connection, fan, state, modeKey);
    IOServiceClose(connection);
    return result;
#else
    return false;
#endif
}

int pd_smc_read_fan_target_mode(int fan) {
#if defined(__arm64__)
    io_connect_t connection = smc_open();
    if (!connection) return -1;
    char key[5];
    const int mode = smc_fan_target_mode(connection, fan, key);
    IOServiceClose(connection);
    return mode;
#else
    return -1;
#endif
}

PDFanFloorResult pd_smc_acquire_fan_target(int fan, double requestedRPM) {
#if defined(__arm64__)
    if (geteuid() != 0) return PDFanFloorUnavailable;
    io_connect_t connection = smc_open();
    if (!connection) return PDFanFloorUnavailable;
    const PDFanFloorResult result = smc_acquire_fan_target(connection, fan, requestedRPM);
    IOServiceClose(connection);
    return result;
#else
    return PDFanFloorUnavailable;
#endif
}

PDFanFloorResult pd_smc_restore_fan_target_mode(int fan, int expectedMode) {
#if defined(__arm64__)
    if (geteuid() != 0 || (expectedMode != 0 && expectedMode != 1)) return PDFanFloorUnavailable;
    io_connect_t connection = smc_open();
    if (!connection) return PDFanFloorUnavailable;
    char key[5];
    const int mode = smc_fan_target_mode(connection, fan, key);
    PDFanFloorResult result = PDFanFloorUnavailable;
    if (mode >= 0) {
        result = PDFanFloorConflict;
        if (mode == expectedMode) {
            SMCMessage input = smc_request(key, 6);
            input.keyInfo.size = 1;
            input.bytes[0] = 0;
            result = smc_write_fan_target(connection, &input, key, true, 0, expectedMode == 0);
        }
    }
    IOServiceClose(connection);
    return result;
#else
    return PDFanFloorUnavailable;
#endif
}

PDFanFloorResult pd_smc_compare_fan_target_rpm(int fan, double expectedRPM, double requestedRPM) {
#if defined(__arm64__)
    if (geteuid() != 0) return PDFanFloorUnavailable;
    io_connect_t connection = smc_open();
    if (!connection) return PDFanFloorUnavailable;
    PDFanTargetState state;
    char modeKey[5];
    PDFanFloorResult result = PDFanFloorUnavailable;
    if (smc_read_fan_target(connection, fan, &state, modeKey)) {
        const char key[] = {'F', (char)('0' + fan), 'T', 'g', 0};
        SMCMessage input = smc_request(key, 6);
        if (state.mode != 1 || state.targetRPM != expectedRPM) {
            result = PDFanFloorConflict;
        } else if (requestedRPM == expectedRPM) {
            result = PDFanFloorUnchanged;
        } else if (smc_can_set_fan_target(&state, requestedRPM) &&
                   smc_encode_fan_floor(&input, SMCFanFloorFloat, requestedRPM)) {
            result = smc_write_fan_target(connection, &input, key, false, requestedRPM, false);
            if (smc_read_writable_fan_mode(connection, modeKey) != 1) result = PDFanFloorUnverified;
        }
    }
    IOServiceClose(connection);
    return result;
#else
    return PDFanFloorUnavailable;
#endif
}

PDFanControlCapability pd_smc_fan_control_capability(void) {
#if defined(__arm64__)
    io_connect_t connection = smc_open();
    if (!connection) return PDFanControlUnavailable;
    PDFanControlCapability capability = smc_fan_control_capability(connection);
    IOServiceClose(connection);
    return capability;
#elif defined(__x86_64__)
    return smc_native_intel() ? PDFanControlMinimum : PDFanControlUnavailable;
#else
    return PDFanControlUnavailable;
#endif
}

bool pd_smc_supports_fan_floor(void) {
    return pd_smc_fan_control_capability() == PDFanControlMinimum;
}

PDFanFloorResult pd_smc_compare_fan_floor(int fan, double expectedRPM, double requestedRPM) {
#if defined(__arm64__) || defined(__x86_64__)
#if defined(__x86_64__)
    if (!smc_native_intel()) return PDFanFloorUnavailable;
    const SMCFanFloorType type = SMCFanFloorFixed;
#else
    const SMCFanFloorType type = SMCFanFloorFloat;
#endif
    io_connect_t connection = smc_open();
    if (connection) {
        PDFanFloorResult outcome = smc_compare_fan_floor(connection, fan, type, expectedRPM, requestedRPM);
        IOServiceClose(connection);
        return outcome;
    }
#endif
    return PDFanFloorUnavailable;
}

static bool smc_read_multiplier(io_connect_t connection, const char *key, double *value) {
    return smc_read(connection, key, value) && *value >= 0;
}

static size_t smc_multiplier_sensors(io_connect_t connection, PDSensor *out, size_t capacity) {
    io_service_t provider = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("FakeSMC"));
    if (!provider) return 0;
    IOObjectRelease(provider);

    size_t recorded = 0;
    double multiplier;
    if (smc_read_multiplier(connection, "MlCP", &multiplier) ||
        smc_read_multiplier(connection, "MPkC", &multiplier)) {
        out[recorded++] = (PDSensor){
            .name = "CPU Package Multiplier", .value = multiplier, .kind = PDSensorMultiplier
        };
    }

    int physicalCores = 0;
    size_t size = sizeof(physicalCores);
    if (sysctlbyname("hw.physicalcpu", &physicalCores, &size, NULL, 0) != 0) return recorded;
    const char indices[] = "0123456789ABCDEF";
    double total = 0;
    int availableCores = 0;
    for (int index = 0; index < physicalCores && index < (int)sizeof(indices) - 1; ++index) {
        const char primary[] = {'M', 'l', 'C', indices[index], 0};
        const char alternate[] = {'M', 'C', indices[index], 'C', 0};
        if (!smc_read_multiplier(connection, primary, &multiplier) &&
            !smc_read_multiplier(connection, alternate, &multiplier)) continue;
        total += multiplier;
        ++availableCores;
        if (recorded < capacity) {
            PDSensor row = {.value = multiplier, .kind = PDSensorMultiplier};
            snprintf(row.name, sizeof(row.name), "CPU Core %d Multiplier", index + 1);
            out[recorded++] = row;
        }
    }
    if (availableCores > 0 && recorded < capacity) {
        out[recorded++] = (PDSensor){
            .name = "CPU Core Multiplier Average", .value = total / availableCores, .kind = PDSensorMultiplier
        };
    }
    return recorded;
}

size_t pd_smc_sensors(PDSensor *out, size_t capacity, PDFanReading *fans, int *fanCount) {
    *fanCount = -1;
    io_connect_t connection = smc_open();
    if (!connection) return 0;

    size_t recorded = 0;
    *fanCount = smc_fan_count(connection);
    if (*fanCount > 0) {
        for (int i = 0; i < *fanCount; ++i) {
            char index = (char)('0' + i);
            fans[i] = (PDFanReading){
                .actualRPM = smc_fan_rpm(connection, index, 'A', 'c'),
                .minimumRPM = smc_fan_rpm(connection, index, 'M', 'n'),
                .maximumRPM = smc_fan_rpm(connection, index, 'M', 'x'),
                .targetRPM = smc_fan_rpm(connection, index, 'T', 'g'),
                .mode = smc_fan_mode(connection, index),
            };
            if (isfinite(fans[i].actualRPM) && recorded < capacity) {
                PDSensor row = {.value = fans[i].actualRPM, .kind = PDSensorFan};
                snprintf(row.name, sizeof(row.name), "Fan %d", i + 1);
                out[recorded++] = row;
            }
        }
    }
    static const struct {
        const char key[5];
        const char *name;
        enum PDSensorKind kind;
    } readings[] = {
        {"TH0x", "Internal storage temperature", PDSensorTemperature},
        {"TB0T", "Battery temperature", PDSensorTemperature},
        {"VD0R", "Adapter voltage", PDSensorVoltage},
        {"ID0R", "Adapter current", PDSensorCurrent},
        {"PSTR", "System power", PDSensorPower},
        {"PDTR", "Adapter power", PDSensorPower},
        {"PPBR", "Battery rail power", PDSensorPower},
        {"PHPC", "SoC heat dissipation estimate", PDSensorPower}
    };
    for (size_t i = 0; i < sizeof(readings) / sizeof(*readings) && recorded < capacity; ++i) {
        double value;
        if (!smc_read(connection, readings[i].key, &value)) continue;
        int kind = readings[i].kind;
        if (kind == PDSensorTemperature && (value <= 0 || value >= 150)) continue;
        PDSensor row = {.value = value, .kind = kind};
        snprintf(row.name, sizeof(row.name), "%s", readings[i].name);
        out[recorded++] = row;
    }

    if (recorded < capacity) {
        recorded += smc_multiplier_sensors(connection, out + recorded, capacity - recorded);
    }
    IOServiceClose(connection);
    return recorded;
}

size_t pd_smc_chip_temperatures(PDSensor *out, size_t capacity) {
    char chip[128] = {0};
    size_t chipLength = sizeof(chip);
    if (sysctlbyname("machdep.cpu.brand_string", chip, &chipLength, NULL, 0) != 0) return 0;
    const bool baseM3 = strcmp(chip, "Apple M3") == 0;
    const bool m3 = baseM3 || strcmp(chip, "Apple M3 Pro") == 0 ||
        strcmp(chip, "Apple M3 Max") == 0 || strcmp(chip, "Apple M3 Ultra") == 0;
    const bool m5 = strcmp(chip, "Apple M5") == 0 || strcmp(chip, "Apple M5 Pro") == 0 ||
        strcmp(chip, "Apple M5 Max") == 0;
    if (!m3 && !m5) return 0;

    io_connect_t connection = smc_open();
    if (!connection) return 0;
    static const char *const m3EfficiencyKeys[] = {"Te05", "Te0L", "Te0P", "Te0S", NULL};
    // One midpoint channel per CPU performance sensor group on the base M3.
    static const char *const basePerformanceKeys[] = {
        "Tp01", "Tp05", "Tp09", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0T",
        "Tp0X", "Tp0b", "Tp0f", "Tp0j", "Tp0n", "Tp0r", "Tp0v", "Tp0z", NULL
    };
    // The base M3 GPU exposes these channels while its thermal sensors are awake.
    static const char *const baseGPUKeys[] = {
        "Tg0C", "Tg0D", "Tg0O", "Tg0P", "Tg0W", "Tg0X",
        "Tg0a", "Tg0b", "Tg0i", "Tg0j", "Tg0u", "Tg0v", NULL
    };
    static const char *const otherM3GPUKeys[] = {
        "Tf14", "Tf18", "Tf19", "Tf1A", "Tf24", "Tf28", "Tf29", "Tf2A", NULL
    };
    // Chip-tier channels, whose count can differ from the number of enabled logical cores.
    static const char *const m5SuperKeys[] = {"Tp00", "Tp04", "Tp08", "Tp0C", "Tp0G", "Tp0K", NULL};
    static const char *const m5PerformanceKeys[] = {
        "Tp0O", "Tp0R", "Tp0U", "Tp0X", "Tp0a", "Tp0d", "Tp0g", "Tp0j", "Tp0m", "Tp0p", "Tp0u", "Tp0y", NULL
    };
    static const char *const m5GPUKeys[] = {"Tg0U", "Tg0X", "Tg0d", "Tg0g", "Tg0j", "Tg1Y", "Tg1c", "Tg1g", NULL};
    const struct {
        const char *label;
        enum PDThermalDomain domain;
        const char *const *keys;
    } groups[] = {
        {"CPU efficiency temperature", PDThermalCPUEfficiency, m3 ? m3EfficiencyKeys : NULL},
        {"CPU performance temperature", PDThermalCPUPerformance, m5 ? m5PerformanceKeys : (baseM3 ? basePerformanceKeys : NULL)},
        {"CPU super core temperature", PDThermalCPUSuper, m5 ? m5SuperKeys : NULL},
        {"GPU temperature", PDThermalGPU, m5 ? m5GPUKeys : (baseM3 ? baseGPUKeys : otherM3GPUKeys)}
    };
    size_t count = 0;
    for (size_t i = 0; i < sizeof(groups) / sizeof(*groups); ++i) {
        const char *const *keys = groups[i].keys;
        if (!keys) continue;
        for (size_t j = 0; keys[j] && count < capacity; ++j) {
            const char *key = keys[j];
            double temperature;
            if (!smc_read(connection, key, &temperature) || !(temperature > 0 && temperature < 150)) continue;
            PDSensor row = {.value = temperature, .kind = PDSensorTemperature, .thermalDomain = groups[i].domain};
            snprintf(row.name, sizeof(row.name), "%s (%s)", groups[i].label, key);
            out[count++] = row;
        }
    }
    IOServiceClose(connection);
    return count;
}

static enum PDThermalDomain hid_thermal_domain(const char *name) {
    if (strncmp(name, "GPU MTR Temp Sensor", sizeof("GPU MTR Temp Sensor") - 1) == 0) {
        return PDThermalGPU;
    }
    if (strncmp(name, "eACC MTR Temp Sensor", sizeof("eACC MTR Temp Sensor") - 1) == 0) {
        return PDThermalCPUEfficiency;
    }
    if (strncmp(name, "pACC MTR Temp Sensor", sizeof("pACC MTR Temp Sensor") - 1) == 0) {
        return PDThermalCPUPerformance;
    }
    return PDThermalUnknown;
}

static uint32_t hid_number_property(CFTypeRef service, CFStringRef key,
                                    CFTypeRef (*copy_property)(CFTypeRef, CFStringRef)) {
    CFTypeRef property = copy_property(service, key);
    int64_t value = 0;
    if (property) {
        if (CFGetTypeID(property) == CFNumberGetTypeID() &&
            !CFNumberGetValue(property, kCFNumberSInt64Type, &value)) value = 0;
        CFRelease(property);
    }
    return value > 0 && value <= UINT32_MAX ? (uint32_t)value : 0;
}

size_t pd_hid_temperatures(PDSensor *out, size_t capacity) {
    size_t count = 0;
    CFTypeRef (*create)(CFAllocatorRef) = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
    CFArrayRef (*copy_services)(CFTypeRef) = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
    CFTypeRef (*copy_property)(CFTypeRef, CFStringRef) = dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyProperty");
    CFTypeRef (*copy_event)(CFTypeRef, int64_t, int32_t, int64_t) = dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyEvent");
    double (*get_float)(CFTypeRef, int32_t) = dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue");
    if (!create || !copy_services || !copy_property || !copy_event || !get_float) return 0;

    CFTypeRef client = create(kCFAllocatorDefault);
    if (!client) return 0;
    CFArrayRef services = copy_services(client);
    if (services) {
        for (CFIndex i = 0; i < CFArrayGetCount(services) && count < capacity; ++i) {
            CFTypeRef service = CFArrayGetValueAtIndex(services, i);
            CFTypeRef event = copy_event(service, 15, 0, 0);
            const double temperature = event ? get_float(event, 15 << 16) : NAN;
            if (event) CFRelease(event);
            const bool valid = isfinite(temperature) && temperature > 0 && temperature < 150;
            // Keep registered temperature channels in the inventory when their readings are temporarily absent.
            if (!valid && (hid_number_property(service, CFSTR("PrimaryUsagePage"), copy_property) != 0xff00 ||
                           hid_number_property(service, CFSTR("PrimaryUsage"), copy_property) != 5)) continue;

            CFTypeRef product = copy_property(service, CFSTR("Product"));
            PDSensor row = {.value = valid ? temperature : NAN, .kind = PDSensorTemperature};
            if (product && CFGetTypeID(product) == CFStringGetTypeID() &&
                CFStringGetCString(product, row.name, sizeof(row.name), kCFStringEncodingUTF8)) {
                row.thermalDomain = hid_thermal_domain(row.name);
                row.locationID = hid_number_property(service, CFSTR("LocationID"), copy_property);
                out[count++] = row;
            }
            if (product) CFRelease(product);
        }
        CFRelease(services);
    }
    CFRelease(client);
    return count;
}

double pd_hid_ambient_light(void) {
    CFTypeRef (*create)(CFAllocatorRef) = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
    void (*set_matching)(CFTypeRef, CFDictionaryRef) = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientSetMatching");
    CFArrayRef (*copy_services)(CFTypeRef) = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
    CFTypeRef (*copy_event)(CFTypeRef, int64_t, int32_t, int64_t) = dlsym(RTLD_DEFAULT, "IOHIDServiceClientCopyEvent");
    double (*get_float)(CFTypeRef, int32_t) = dlsym(RTLD_DEFAULT, "IOHIDEventGetFloatValue");
    if (!create || !set_matching || !copy_services || !copy_event || !get_float) return NAN;

    // The built-in light sensor publishes a lux measurement as an Apple vendor HID event.
    enum { ambientLightEvent = 12 };
    const int page = 0xff00, usage = 4;
    CFNumberRef page_number = CFNumberCreate(NULL, kCFNumberIntType, &page);
    CFNumberRef usage_number = CFNumberCreate(NULL, kCFNumberIntType, &usage);
    CFTypeRef client = create(kCFAllocatorDefault);
    double lux = NAN;
    if (client && page_number && usage_number) {
        const void *keys[] = {CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage")};
        const void *values[] = {page_number, usage_number};
        CFDictionaryRef match = CFDictionaryCreate(NULL, keys, values, 2,
                                                   &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (match) {
            set_matching(client, match);
            CFArrayRef services = copy_services(client);
            if (services) {
                for (CFIndex i = 0; i < CFArrayGetCount(services); ++i) {
                    CFTypeRef event = copy_event(CFArrayGetValueAtIndex(services, i), ambientLightEvent, 0, 0);
                    if (!event) continue;
                    double measurement = get_float(event, ambientLightEvent << 16);
                    CFRelease(event);
                    if (!isfinite(measurement) || measurement < 0) continue;
                    lux = measurement;
                    break;
                }
                CFRelease(services);
            }
            CFRelease(match);
        }
    }
    if (client) CFRelease(client);
    if (page_number) CFRelease(page_number);
    if (usage_number) CFRelease(usage_number);
    return lux;
}
