#include "PacketCapture.h"

#include <pcap/pcap.h>
#include <stdlib.h>
#include <string.h>

#ifdef __APPLE__
// Darwin libpcap exports this opt-in but does not declare it in the public SDK.
extern int pcap_set_want_pktap(pcap_t *, int) __attribute__((weak_import));
#endif

// PKTAP v1 ABI prefix through the direction flags (XNU bsd/net/pktap.h).
// All fields after this prefix are outside the snapshot used by PulseDeck.
typedef struct {
    uint32_t length;
    uint32_t type;
    uint32_t linkType;
    char interfaceName[IF_NAMESIZE + 8];
    uint32_t flags;
} PDPktapPrefix;

enum {
    PDPktapPacket = 1,
    PDPktapIncoming = 1,
    PDPktapOutgoing = 2,
    PDPktapVersion2 = 0x00080000
};

_Static_assert(sizeof(PDPktapPrefix) == 40, "Unexpected PKTAP v1 prefix layout");

struct PDPacketCapture {
    pcap_t *handle;
};

static uint64_t adding_bytes(uint64_t total, uint32_t bytes) {
    return UINT64_MAX - total < bytes ? UINT64_MAX : total + bytes;
}

bool pd_packet_count(const uint8_t *data, uint32_t capturedLength, uint32_t wireLength,
                     PDPacketTally *rows, size_t count) {
    if (capturedLength < sizeof(PDPktapPrefix) || capturedLength > wireLength) return false;
    PDPktapPrefix prefix;
    memcpy(&prefix, data, sizeof(prefix));
    if ((prefix.flags & PDPktapVersion2) || prefix.type != PDPktapPacket ||
        prefix.length < sizeof(prefix) || prefix.length >= wireLength) return false;
    const uint32_t direction = prefix.flags & (PDPktapIncoming | PDPktapOutgoing);
    if (direction != PDPktapIncoming && direction != PDPktapOutgoing) return false;
    const size_t nameLength = strnlen(prefix.interfaceName, sizeof(prefix.interfaceName));
    if (nameLength == 0 || nameLength >= IF_NAMESIZE) return false;

    for (size_t i = 0; i < count; ++i) {
        if (strcmp(rows[i].name, prefix.interfaceName) != 0) continue;
        uint64_t *total = direction == PDPktapIncoming ? &rows[i].received : &rows[i].sent;
        *total = adding_bytes(*total, wireLength - prefix.length);
        return true;
    }
    return false;
}

PDPacketCapture *pd_packet_capture_open(char *message, size_t capacity) {
    char error[PCAP_ERRBUF_SIZE] = {0};
    pcap_t *handle = pcap_create("pktap,all", error);
    if (!handle) {
        strlcpy(message, error, capacity);
        return NULL;
    }
#ifdef __APPLE__
    // Darwin otherwise hides DLT_PKTAP from the BPF descriptor during activation.
    if (pcap_set_want_pktap) pcap_set_want_pktap(handle, 1);
#endif
    if (pcap_set_snaplen(handle, sizeof(PDPktapPrefix)) != 0 ||
        pcap_set_timeout(handle, 50) != 0 ||
        pcap_set_buffer_size(handle, 1024 * 1024) != 0 ||
        pcap_activate(handle) < 0) {
        strlcpy(message, pcap_geterr(handle), capacity);
        pcap_close(handle);
        return NULL;
    }
    if (pcap_datalink(handle) != DLT_PKTAP && pcap_set_datalink(handle, DLT_PKTAP) != 0) {
        strlcpy(message, pcap_geterr(handle), capacity);
        pcap_close(handle);
        return NULL;
    }

    // Limit the kernel copy to the interface and direction metadata.
    struct bpf_insn prefixOnly[] = { BPF_STMT(BPF_RET | BPF_K, sizeof(PDPktapPrefix)) };
    struct bpf_program filter = { .bf_len = 1, .bf_insns = prefixOnly };
    if (pcap_setfilter(handle, &filter) != 0 || pcap_setnonblock(handle, 1, error) != 0) {
        strlcpy(message, error[0] ? error : pcap_geterr(handle), capacity);
        pcap_close(handle);
        return NULL;
    }
    PDPacketCapture *capture = malloc(sizeof(*capture));
    if (!capture) {
        strlcpy(message, "Cannot allocate a packet counter.", capacity);
        pcap_close(handle);
        return NULL;
    }
    capture->handle = handle;
    return capture;
}

void pd_packet_capture_close(PDPacketCapture *capture) {
    pcap_close(capture->handle);
    free(capture);
}

struct Batch {
    PDPacketTally *rows;
    size_t count;
};

static void count_packet(unsigned char *context, const struct pcap_pkthdr *header, const unsigned char *data) {
    struct Batch *batch = (void *)context;
    pd_packet_count(data, header->caplen, header->len, batch->rows, batch->count);
}

int pd_packet_capture_read(PDPacketCapture *capture, PDPacketTally *rows, size_t count) {
    struct Batch batch = {rows, count};
    return pcap_dispatch(capture->handle, 4096, count_packet, (void *)&batch);
}

bool pd_packet_capture_loss(PDPacketCapture *capture, PDPacketLoss *loss) {
    struct pcap_stat stats;
    if (pcap_stats(capture->handle, &stats) != 0) return false;
    loss->dropped = stats.ps_drop;
    loss->interfaceDropped = stats.ps_ifdrop;
    return true;
}

const char *pd_packet_capture_error(PDPacketCapture *capture) {
    return pcap_geterr(capture->handle);
}
