#pragma once

#include <net/if.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

typedef struct PDPacketCapture PDPacketCapture;

typedef struct {
    char name[IF_NAMESIZE];
    uint64_t received;
    uint64_t sent;
} PDPacketTally;

typedef struct {
    uint32_t dropped;
    uint32_t interfaceDropped;
} PDPacketLoss;

PDPacketCapture *pd_packet_capture_open(char *error, size_t capacity);
void pd_packet_capture_close(PDPacketCapture *capture);

// Reads at most one batch. A zero result means no packets are ready.
int pd_packet_capture_read(PDPacketCapture *capture, PDPacketTally *rows, size_t count);
bool pd_packet_capture_loss(PDPacketCapture *capture, PDPacketLoss *loss);
const char *pd_packet_capture_error(PDPacketCapture *capture);

// PKTAP v1 record header parser. Wire length includes the PKTAP header.
bool pd_packet_count(const uint8_t *data, uint32_t capturedLength, uint32_t wireLength,
                     PDPacketTally *rows, size_t count);
