// Forward the guest loopback ADB daemon through a QEMU virtio serial port.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <string.h>
#include <unistd.h>

static int copy_ready(int from, int to) {
    char data[16384];
    ssize_t size = read(from, data, sizeof(data));
    if (size < 0 && (errno == EAGAIN || errno == EINTR)) return 0;
    if (size <= 0) return -1;
    size_t sent = 0;
    while (sent < (size_t)size) {
        ssize_t count = write(to, data + sent, (size_t)size - sent);
        if (count > 0) {
            sent += (size_t)count;
            continue;
        }
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && errno == EAGAIN) {
            struct pollfd peer = {.fd = to, .events = POLLOUT};
            if (poll(&peer, 1, 15000) > 0 && (peer.revents & POLLOUT)) continue;
        }
        return -1;
    }
    return 0;
}

static void forward(int port, int adb) {
    struct pollfd p[2] = {{.fd = port, .events = POLLIN}, {.fd = adb, .events = POLLIN}};
    for (;;) {
        int ready = poll(p, 2, -1);
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0 || p[0].revents & (POLLERR | POLLHUP | POLLNVAL)
                       || p[1].revents & (POLLERR | POLLHUP | POLLNVAL)) return;
        if ((p[0].revents & POLLIN) && copy_ready(port, adb) < 0) return;
        if ((p[1].revents & POLLIN) && copy_ready(adb, port) < 0) return;
    }
}

static void report(const char *message) {
    int log = open("/dev/kmsg", O_WRONLY | O_CLOEXEC);
    if (log >= 0) {
        (void)write(log, message, strlen(message));
        close(log);
    }
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    const char target[] = "railway-guest-adb";
    struct sockaddr_un local = {
        .sun_family = AF_UNIX,
    };
    memcpy(local.sun_path + 1, target, sizeof(target) - 1);
    socklen_t address_size = offsetof(struct sockaddr_un, sun_path) + sizeof(target);
    int port;
    while ((port = open("/dev/railway-adb", O_RDWR | O_NONBLOCK | O_CLOEXEC)) < 0) {
        usleep(200000);
    }
    report("Railway Android virtio bridge opened its port\n");
    int announced = 0;
    for (;;) {
        struct pollfd host = {.fd = port, .events = POLLIN};
        if (poll(&host, 1, 30000) > 0 && (host.revents & POLLIN) && !(host.revents & POLLHUP)) {
            int adb = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
            if (adb >= 0) {
                if (connect(adb, (struct sockaddr *)&local, address_size) == 0) {
                    if (!announced) {
                        report("Railway Android virtio bridge connected to guest ADB\n");
                        announced = 1;
                    }
                    if (fcntl(adb, F_SETFL, O_NONBLOCK) == 0) forward(port, adb);
                }
                close(adb);
            }
        }
        // Keep the port open while the host is idle so a new connection's first bytes survive.
        usleep(100000);
    }
}
