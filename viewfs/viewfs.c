// An export is one private directory. Every connection gets its own descriptor
// tables and process, including clients that connect over different transports.
#include "viewfs.h"

#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <linux/vm_sockets.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

union address {
  struct sockaddr sa;
  struct sockaddr_un local;
  struct sockaddr_vm vm;
};

static int address(union address *addr, const char *endpoint) {
  memset(addr, 0, sizeof(*addr));
  if (strncmp(endpoint, "unix:/", 6) == 0) {
    const char *path = endpoint + 5;
    size_t n = strlen(path);
    if (n >= sizeof(addr->local.sun_path)) {
      errno = ENAMETOOLONG;
      return -1;
    }
    addr->local.sun_family = AF_UNIX;
    memcpy(addr->local.sun_path, path, n + 1);
    return (int)(offsetof(struct sockaddr_un, sun_path) + n + 1);
  }
  if (strncmp(endpoint, "vsock:", 6) == 0) {
    char *rest;
    const char *start = endpoint + 6;
    unsigned long cid = strtoul(start, &rest, 10);
    if (rest != start && *rest == ':' && cid > 1 && cid < VMADDR_CID_ANY) {
      start = rest + 1;
      unsigned long port = strtoul(start, &rest, 10);
      if (rest != start && !*rest && port && port < VMADDR_PORT_ANY) {
        addr->vm.svm_family = AF_VSOCK;
        addr->vm.svm_cid = cid;
        addr->vm.svm_port = port;
        return sizeof(addr->vm);
      }
    }
  }
  errno = EINVAL;
  return -1;
}

int connect_endpoint(const char *endpoint) {
  union address addr;
  int len = address(&addr, endpoint);
  if (len < 0)
    return -1;
  int fd = socket(addr.sa.sa_family, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd >= 0 && connect(fd, &addr.sa, len) < 0) {
    int error = errno;
    close(fd);
    errno = error;
    return -1;
  }
  return fd;
}

struct listener {
  union address addr;
  dev_t dev;
  ino_t ino;
  uint32_t allowed[MAX_CLIENTS];
  size_t count;
};

static int listen_on(struct listener *entry, int len) {
  union address addr = entry->addr;
  if (addr.sa.sa_family == AF_VSOCK)
    addr.vm.svm_cid = VMADDR_CID_ANY;
  int fd = socket(addr.sa.sa_family, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
  if (fd < 0)
    return -1;
  // Never remove an existing path. Only clean up the socket we just created.
  if (bind(fd, &addr.sa, len) < 0)
    goto fail;
  if (addr.sa.sa_family == AF_UNIX) {
    struct stat st;
    if (lstat(addr.local.sun_path, &st) < 0)
      goto fail;
    entry->dev = st.st_dev;
    entry->ino = st.st_ino;
  }
  if (listen(fd, MAX_CLIENTS) == 0)
    return fd;
fail: {
  int error = errno;
  close(fd);
  errno = error;
  return -1;
}
}

static bool allowed(const struct listener *entry, const union address *peer) {
  if (entry->addr.sa.sa_family == AF_UNIX)
    return true; // The Unix socket has mode 0600.
  for (size_t i = 0; i < entry->count; ++i)
    if (peer->vm.svm_cid == entry->allowed[i])
      return true;
  return false;
}

static volatile sig_atomic_t stopping;

static void stop(int sig) {
  (void)sig;
  stopping = 1;
}

static int worker(int root, const struct stat *owner, int channel, pid_t parent) {
  signal(SIGINT, SIG_DFL);
  signal(SIGTERM, SIG_DFL);
  // A stop sent immediately after fork may have run the listener's handler.
  if (stopping)
    return 0;
  // Guest-supplied UID and GID fields never grant host credentials.
  if (geteuid() == 0 &&
      (setgroups(0, NULL) || setgid(owner->st_gid) || setuid(owner->st_uid))) {
    perror("viewfs: drop privileges");
    return 1;
  }
  // setuid clears the parent-death signal, install it only afterwards.
  if (prctl(PR_SET_NO_NEW_PRIVS, 1UL, 0UL, 0UL, 0UL) || prctl(PR_SET_PDEATHSIG, SIGTERM) ||
      getppid() != parent)
    return 1;
  umask(0); // The FUSE client kernel already applied the caller's umask.
  return serve_session(root, channel);
}

static void reap(pid_t *children, size_t *count) {
  pid_t pid;
  while ((pid = waitpid(-1, NULL, WNOHANG)) > 0) {
    for (size_t i = 0; i < *count; ++i)
      if (children[i] == pid) {
        children[i] = children[--*count];
        break;
      }
  }
}

static int serve(const char *path, int n, char **endpoints) {
  int root = open(path, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
  struct stat owner;
  if (root < 0 || fstat(root, &owner)) {
    perror(path);
    return 1;
  }
  if (owner.st_uid == 0 || (geteuid() && geteuid() != owner.st_uid)) {
    fprintf(
        stderr,
        "viewfs: run as the non-root view owner or as root with a non-root-owned view\n");
    return 1;
  }

  struct sigaction sa = {.sa_handler = stop};
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGINT, &sa, NULL);
  umask(0177);
  struct listener entries[MAX_CLIENTS] = {0};
  struct pollfd sockets[MAX_CLIENTS];
  size_t count = 0, active = 0;
  pid_t children[MAX_CLIENTS];
  pid_t parent = getpid();
  int status = 1;
  for (int i = 0; i < n; ++i) {
    struct listener *entry = &entries[count];
    int len = address(&entry->addr, endpoints[i]);
    if (len < 0) {
      perror(endpoints[i]);
      goto done;
    }
    if (entry->addr.sa.sa_family == AF_VSOCK) {
      size_t j = 0;
      while (j < count && (entries[j].addr.sa.sa_family != AF_VSOCK ||
                           entries[j].addr.vm.svm_port != entry->addr.vm.svm_port))
        ++j;
      struct listener *same = &entries[j];
      same->allowed[same->count++] = entry->addr.vm.svm_cid;
      if (j < count)
        continue;
    }
    int fd = listen_on(entry, len);
    sockets[count++] = (struct pollfd){.fd = fd, .events = POLLIN};
    if (fd < 0) {
      perror(endpoints[i]);
      goto done;
    }
  }
  fprintf(stderr, "viewfs: ready\n");
  while (!stopping) {
    int events = poll(sockets, count, 500);
    if (events < 0) {
      if (errno == EINTR)
        continue;
      perror("viewfs: poll listeners");
      goto done;
    }
    reap(children, &active);
    for (size_t i = 0; i < count && !stopping; ++i) {
      if (!sockets[i].revents)
        continue;
      if (!(sockets[i].revents & POLLIN)) {
        fprintf(stderr, "viewfs: listener closed\n");
        goto done;
      }
      union address peer = {0};
      socklen_t len = sizeof(peer);
      int channel = accept4(sockets[i].fd, &peer.sa, &len, SOCK_CLOEXEC);
      if (channel < 0) {
        if (errno == EINTR || errno == ECONNABORTED || errno == EAGAIN)
          continue;
        perror("viewfs: accept");
        goto done;
      }
      if (active < MAX_CLIENTS && allowed(&entries[i], &peer)) {
        pid_t pid = fork();
        if (pid == 0) {
          for (size_t j = 0; j < count; ++j)
            close(sockets[j].fd);
          _exit(worker(root, &owner, channel, parent));
        }
        if (pid > 0)
          children[active++] = pid;
        else
          perror("viewfs: fork");
      }
      close(channel);
    }
  }
  status = 0;
done:
  for (size_t i = 0; i < active; ++i)
    kill(children[i], SIGTERM);
  for (size_t i = 0; i < count; ++i) {
    close(sockets[i].fd);
    const struct listener *entry = &entries[i];
    const char *socket_path = entry->addr.local.sun_path;
    struct stat st;
    if (entry->ino && !lstat(socket_path, &st) && st.st_ino == entry->ino &&
        st.st_dev == entry->dev && S_ISSOCK(st.st_mode))
      unlink(socket_path);
  }
  while (wait(NULL) > 0 || errno == EINTR)
    ;
  close(root);
  return status;
}

int main(int argc, char **argv) {
  signal(SIGPIPE, SIG_IGN);
  if (argc >= 4 && argc <= 3 + MAX_CLIENTS && strcmp(argv[1], "serve") == 0)
    return serve(argv[2], argc - 3, argv + 3);
  if (argc == 4 && strcmp(argv[1], "mount") == 0)
    return mount_view(argv[2], argv[3]);
  fprintf(stderr, "Usage: viewfs serve VIEW ENDPOINT [ENDPOINT ...]\n"
                  "       viewfs mount MOUNTPOINT ENDPOINT\n"
                  "Endpoints: unix:/absolute/path or vsock:PEER_CID:PORT\n");
  return 2;
}
