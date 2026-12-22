// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * kernarium-resize-agent: guest side of console auto-resize.
 *
 * The serial console is a raw byte stream with no winsize channel, so the
 * host forwards Ghostty grid resizes over vsock and this agent applies
 * them to the console tty. TIOCSWINSZ makes the kernel send SIGWINCH to
 * the tty's foreground process group, so shells and TUIs reflow.
 *
 * Protocol: host connects to vsock port 1025 and sends one ASCII line
 * "columns rows\n" per resize on a long-lived stream. One connection at
 * a time; a new connection replaces the old. Started by the boot /init
 * before switch_root (see resize-agent-init.patch); survives switch_root
 * because it holds no paths in the old root except /dev, which is moved.
 * It reopens the tty per resize, so it also survives the guest's own
 * devtmpfs remount.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/vm_sockets.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <termios.h>
#include <unistd.h>

#define RESIZE_VSOCK_PORT 1025

static void apply_winsize(unsigned short columns, unsigned short rows)
{
    static const char *const ttys[] = {"/dev/ttyS0", "/dev/console"};
    struct winsize size = {
        .ws_col = columns,
        .ws_row = rows,
    };
    for (size_t i = 0; i < sizeof(ttys) / sizeof(ttys[0]); i++) {
        int fd = open(ttys[i], O_RDWR | O_NOCTTY | O_CLOEXEC);
        if (fd < 0)
            continue;
        ioctl(fd, TIOCSWINSZ, &size);
        close(fd);
        return; /* ttyS0 is the console; /dev/console is only a fallback. */
    }
}

static void serve(int connection)
{
    char buffer[128];
    size_t used = 0;
    for (;;) {
        ssize_t count = read(connection, buffer + used,
                             sizeof(buffer) - used - 1);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0)
            return;
        used += (size_t)count;
        buffer[used] = '\0';
        char *line = buffer;
        char *newline;
        while ((newline = strchr(line, '\n')) != NULL) {
            *newline = '\0';
            unsigned columns = 0, rows = 0;
            if (sscanf(line, "%u %u", &columns, &rows) == 2 &&
                columns > 0 && columns <= 1000 &&
                rows > 0 && rows <= 1000)
                apply_winsize((unsigned short)columns,
                              (unsigned short)rows);
            line = newline + 1;
        }
        used = strlen(line);
        memmove(buffer, line, used);
    }
}

int main(void)
{
    int listener = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (listener < 0)
        return 1;
    struct sockaddr_vm address = {
        .svm_family = AF_VSOCK,
        .svm_cid = VMADDR_CID_ANY,
        .svm_port = RESIZE_VSOCK_PORT,
    };
    if (bind(listener, (struct sockaddr *)&address, sizeof(address)) < 0 ||
        listen(listener, 1) < 0)
        return 1;
    for (;;) {
        int connection = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
        if (connection < 0) {
            if (errno == EINTR)
                continue;
            return 1;
        }
        serve(connection);
        close(connection);
    }
}
