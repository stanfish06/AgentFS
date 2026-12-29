// Relay complete Linux FUSE requests without decoding paths or caching data in
// the guest process. A blocked lock request must never stall the unlock behind it.
#include "viewfs.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static volatile sig_atomic_t stopping;

static void stop(int sig) {
  (void)sig;
  stopping = 1;
}

static bool wait_ok(pid_t pid) {
  int status;
  pid_t result;
  do {
    result = waitpid(pid, &status, 0);
  } while (result < 0 && errno == EINTR);
  return result == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

// fusermount3 passes the mounted device through SCM_RIGHTS for local users.
// Guest images run the helper as root and only need the kernel FUSE driver.
static int user_mount(const char *path, const char *options) {
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) < 0)
    return -1;
  pid_t pid = fork();
  if (pid == 0) {
    close(pair[0]);
    char number[32];
    snprintf(number, sizeof(number), "%d", pair[1]);
    if (setenv("_FUSE_COMMFD", number, 1) == 0)
      execlp("fusermount3", "fusermount3", "-o", options, "--", path, (char *)NULL);
    perror("fusermount3");
    _exit(1);
  }
  close(pair[1]);
  if (pid < 0) {
    close(pair[0]);
    return -1;
  }
  char byte;
  struct iovec vec = {.iov_base = &byte, .iov_len = 1};
  union {
    struct cmsghdr align;
    char buf[CMSG_SPACE(sizeof(int))];
  } control;
  struct msghdr msg = {.msg_iov = &vec,
                       .msg_iovlen = 1,
                       .msg_control = control.buf,
                       .msg_controllen = sizeof(control.buf)};
  ssize_t received = recvmsg(pair[0], &msg, MSG_CMSG_CLOEXEC);
  close(pair[0]);
  struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
  if (!wait_ok(pid) || received != 1 || !cmsg || cmsg->cmsg_level != SOL_SOCKET ||
      cmsg->cmsg_type != SCM_RIGHTS || cmsg->cmsg_len != CMSG_LEN(sizeof(int))) {
    errno = EIO;
    return -1;
  }
  int fd;
  memcpy(&fd, CMSG_DATA(cmsg), sizeof(fd));
  return fd;
}

static int open_fuse(const char *path) {
  char options[256];
  if (geteuid()) {
    snprintf(options, sizeof(options),
             "fsname=viewfs,subtype=viewfs,default_permissions,nosuid,nodev,max_read=%u",
             MAX_IO);
    return user_mount(path, options);
  }
  int fd = open("/dev/fuse", O_RDWR | O_CLOEXEC);
  if (fd < 0)
    return -1;
  snprintf(options, sizeof(options),
           "fd=%d,rootmode=40000,user_id=0,group_id=0,allow_other,default_permissions,max_"
           "read=%u",
           fd, MAX_IO);
  if (mount("viewfs", path, "fuse.viewfs", MS_NOSUID | MS_NODEV, options)) {
    int error = errno;
    close(fd);
    errno = error;
    return -1;
  }
  return fd;
}

static int detach(const char *path, int pinned) {
  if (geteuid()) {
    pid_t pid = fork();
    if (pid == 0) {
      execlp("fusermount3", "fusermount3", "-uz", "--", path, (char *)NULL);
      _exit(1);
    }
    return pid > 0 && wait_ok(pid) ? 0 : -1;
  }
  // A replacement mount at the same path belongs to another process.
  char ref[64];
  snprintf(ref, sizeof(ref), "/proc/self/fd/%d", pinned);
  return umount2(ref, MNT_DETACH);
}

struct relay {
  unsigned char tx[MAX_FRAME];
  size_t sent, pending;
  union {
    struct fuse_out_header rx;
    unsigned char response[MAX_FRAME];
  };
  size_t received;
};

static int relay_frames(int dev, int channel, bool *mounted) {
  struct relay s = {0};
  if (fcntl(channel, F_SETFL, O_NONBLOCK) || fcntl(dev, F_SETFL, O_NONBLOCK))
    return -1;
  // Only one partial frame in each direction. Backpressure on a slow receiver
  // cannot stop the sender from processing replies and freeing the kernel queue.
  while (!stopping) {
    struct pollfd sockets[2] = {
        {.fd = dev, .events = s.pending ? 0 : POLLIN},
        {.fd = channel, .events = POLLIN | (s.pending ? POLLOUT : 0)},
    };
    if (poll(sockets, 2, 500) < 0) {
      if (errno == EINTR)
        continue;
      return -1;
    }
    if (sockets[0].revents && !s.pending) {
      ssize_t n = read(dev, s.tx, sizeof(s.tx));
      if (n < 0 && (errno == EAGAIN || errno == EINTR || errno == ENOENT))
        continue;
      if (n == 0 || (n < 0 && errno == ENODEV)) {
        *mounted = false;
        return 0;
      }
      if (n < 0)
        return -1;
      s.pending = (size_t)n;
      s.sent = 0;
    }
    if (s.pending) {
      ssize_t n = send(channel, s.tx + s.sent, s.pending, MSG_NOSIGNAL);
      if (n > 0) {
        s.pending -= (size_t)n;
        s.sent += (size_t)n;
      } else if (errno != EAGAIN && errno != EINTR)
        return -1;
    }
    if (sockets[1].revents & (POLLIN | POLLHUP | POLLERR)) {
      size_t want = s.received < sizeof(s.rx) ? sizeof(s.rx) : s.rx.len;
      ssize_t n = recv(channel, s.response + s.received, want - s.received, 0);
      if (n < 0 && (errno == EAGAIN || errno == EINTR))
        continue;
      if (n == 0)
        errno = ECONNRESET;
      if (n <= 0)
        return -1;
      s.received += (size_t)n;
      if (s.received < sizeof(s.rx))
        continue;
      if (s.rx.len < sizeof(s.rx) || s.rx.len > MAX_FRAME) {
        errno = EPROTO;
        return -1;
      }
      if (s.received == s.rx.len) {
        ssize_t written;
        do {
          written = write(dev, s.response, s.rx.len);
        } while (written < 0 && errno == EINTR);
        // Canceled requests need no reply.
        if (written < 0 && errno != ENOENT)
          return -1;
        s.received = 0;
      }
    }
  }
  return 0;
}

int mount_view(const char *path, const char *endpoint) {
  int channel = connect_endpoint(endpoint);
  if (channel < 0) {
    perror(endpoint);
    return 1;
  }
  struct sigaction sa = {.sa_handler = stop};
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGINT, &sa, NULL);
  int dev = open_fuse(path);
  if (dev < 0) {
    perror("viewfs: mount");
    return 1;
  }
  int pinned = open(path, O_PATH | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
  if (pinned < 0) {
    perror("viewfs: pin mount");
    return 1;
  }
  bool mounted = true;
  int status = relay_frames(dev, channel, &mounted);
  if (status < 0)
    perror("viewfs: relay");
  close(channel);
  close(dev);
  if (mounted && detach(path, pinned)) {
    perror("viewfs: unmount");
    status = -1;
  }
  close(pinned);
  return status < 0;
}
