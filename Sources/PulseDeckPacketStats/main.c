#include <Telemetry.h>

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int sample(PDPacketCapture *capture, unsigned seconds) {
    struct if_nameindex *interfaces = if_nameindex();
    if (!interfaces) {
        perror("if_nameindex");
        return EXIT_FAILURE;
    }
    size_t count = 0;
    while (interfaces[count].if_index) ++count;
    PDPacketTally *rows = calloc(count, sizeof(*rows));
    if (!rows) {
        if_freenameindex(interfaces);
        return EXIT_FAILURE;
    }
    for (size_t i = 0; i < count; ++i) strlcpy(rows[i].name, interfaces[i].if_name, sizeof(rows[i].name));
    if_freenameindex(interfaces);

    PDPacketLoss before, after;
    bool hasLoss = pd_packet_capture_loss(capture, &before);
    const uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + seconds * UINT64_C(1000000000);
    int result;
    do {
        result = pd_packet_capture_read(capture, rows, count);
        if (result == 0) usleep(5000);
    } while (result >= 0 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline);

    if (result < 0) {
        fprintf(stderr, "PulseDeck packet counters: %s\n", pd_packet_capture_error(capture));
        free(rows);
        return EXIT_FAILURE;
    }
    if (hasLoss && pd_packet_capture_loss(capture, &after)) {
        printf("capture_drops\t%" PRIu32 "\t%" PRIu32 "\n",
               after.dropped - before.dropped, after.interfaceDropped - before.interfaceDropped);
    }
    printf("interface\treceived_bytes\tsent_bytes\n");
    for (size_t i = 0; i < count; ++i) {
        if (rows[i].received || rows[i].sent)
            printf("%s\t%" PRIu64 "\t%" PRIu64 "\n", rows[i].name, rows[i].received, rows[i].sent);
    }
    free(rows);
    return EXIT_SUCCESS;
}

int main(int argc, char **argv) {
    long seconds = 2;
    if (argc == 2) {
        char *end;
        seconds = strtol(argv[1], &end, 10);
        if (*end || seconds < 1 || seconds > 30) seconds = 0;
    }
    if (argc > 2 || seconds == 0) {
        fprintf(stderr, "Usage: PulseDeckPacketStats [seconds, 1–30]\n");
        return EXIT_FAILURE;
    }
    char error[512] = {0};
    PDPacketCapture *capture = pd_packet_capture_open(error, sizeof(error));
    if (!capture) {
        fprintf(stderr, "PulseDeck packet counters: %s\n", error[0] ? error : "Cannot open PKTAP.");
        return EXIT_FAILURE;
    }
    int result = sample(capture, (unsigned)seconds);
    pd_packet_capture_close(capture);
    return result;
}
