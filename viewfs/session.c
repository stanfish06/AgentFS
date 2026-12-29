// One worker per mount. The host kernel arbitrates creates, renames and locks
// across workers. No command accepts a host path or raw file descriptor.
#include "viewfs.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/magic.h>
#include <linux/openat2.h>
#include <poll.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/time.h>
#include <sys/xattr.h>
#include <unistd.h>

// Cap retained objects even when a client suppresses FORGET and RELEASE.
// calloc only backs slots as they are used.
#define SLOT_BITS 17
#define NODES (1u << SLOT_BITS)
#define BUCKETS 16384U
#define HANDLES 8192U
#define WAITERS 128U
#define NO_REPLY INT_MAX

struct lock_owner {
  uint64_t key;
  int fd;
  struct lock_owner *next;
};

struct node {
  uint64_t id, lookups;
  dev_t dev;
  ino_t ino;
  int fd;
  unsigned next, opens;
  struct lock_owner *owners;
};

struct handle {
  uint64_t id, nodeid;
  int fd;
  unsigned next;
  bool dir;
};

struct waiter {
  uint64_t unique, nodeid;
  struct fuse_lk_in request;
};

union packet {
  struct fuse_in_header in;
  struct fuse_out_header out;
  unsigned char bytes[MAX_FRAME];
};

struct session {
  int channel;
  bool initialized, btrfs;
  uint64_t generation;
  unsigned used_nodes, free_node, used_handles, free_handle, owners, waiting;
  struct waiter waiters[WAITERS];
  unsigned buckets[BUCKETS];
  struct node nodes[NODES];
  struct handle handles[HANDLES];
  union packet request, reply;
};

// Slot numbers only identify entries in this worker. A generation invalidates
// released handles, and a new mount starts with an independent generation.
static unsigned slot_index(uint64_t id) { return id & (NODES - 1); }

static struct node *get_node(struct session *s, uint64_t id) {
  unsigned index = slot_index(id);
  if (!id || index >= NODES || s->nodes[index].id != id)
    return NULL;
  return &s->nodes[index];
}

static struct handle *get_handle(struct session *s, const struct node *node, uint64_t id) {
  unsigned index = slot_index(id);
  if (!id || index >= HANDLES || s->handles[index].id != id ||
      s->handles[index].nodeid != node->id)
    return NULL;
  return &s->handles[index];
}

static unsigned bucket(dev_t dev, ino_t ino) { return (ino ^ dev ^ (ino >> 19)) % BUCKETS; }

// The wire ID expires on FORGET. Tools and Git need the same st_ino on every
// lookup. Linux gives each live Btrfs subvolume a distinct nonzero 20-bit
// anonymous device minor. Reserve namespace zero for the exported subvolume.
static uint64_t visible_ino(const struct session *s, dev_t dev, ino_t ino) {
  if (!s->btrfs)
    return ino;
  if ((ino >> 44) || major(dev) || !minor(dev) || (minor(dev) >> 20))
    return 0;
  return dev == s->nodes[FUSE_ROOT_ID].dev ? ino : ((uint64_t)minor(dev) << 44) | ino;
}

static void attributes(struct fuse_attr *attr, const struct stat *st, uint64_t ino) {
  *attr = (struct fuse_attr){.ino = ino,
                             .size = st->st_size,
                             .blocks = st->st_blocks,
                             .atime = st->st_atim.tv_sec,
                             .mtime = st->st_mtim.tv_sec,
                             .ctime = st->st_ctim.tv_sec,
                             .atimensec = st->st_atim.tv_nsec,
                             .mtimensec = st->st_mtim.tv_nsec,
                             .ctimensec = st->st_ctim.tv_nsec,
                             .mode = st->st_mode,
                             .nlink = st->st_nlink,
                             .uid = st->st_uid,
                             .gid = st->st_gid,
                             .blksize = st->st_blksize};
}

// Pin each (device, inode) once, including all hard links. The supplied
// descriptor is consumed on every path.
static int remember(struct session *s, int fd, struct fuse_entry_out *out) {
  if (fd < 0)
    return -errno;
  struct stat st;
  if (fstat(fd, &st) < 0) {
    int error = errno;
    close(fd);
    return -error;
  }
  if (!visible_ino(s, st.st_dev, st.st_ino)) {
    close(fd);
    return -EOVERFLOW;
  }
  unsigned *head = &s->buckets[bucket(st.st_dev, st.st_ino)];
  unsigned i = *head;
  while (i && (s->nodes[i].dev != st.st_dev || s->nodes[i].ino != st.st_ino))
    i = s->nodes[i].next;
  if (i) {
    close(fd);
  } else {
    if (s->free_node) {
      i = s->free_node;
      s->free_node = s->nodes[i].next;
    } else if (s->used_nodes + 1 < NODES) {
      i = ++s->used_nodes;
    } else {
      close(fd);
      return -EMFILE;
    }
    uint64_t id = i == FUSE_ROOT_ID ? i : (++s->generation << SLOT_BITS) | i;
    s->nodes[i] = (struct node){
        .id = id, .fd = fd, .dev = st.st_dev, .ino = st.st_ino, .next = *head};
    *head = i;
  }
  struct node *node = &s->nodes[i];
  node->lookups++;
  // Zero name and attribute lifetimes force revalidation against the shared tree.
  *out = (struct fuse_entry_out){.nodeid = node->id, .generation = node->id};
  attributes(&out->attr, &st, visible_ino(s, st.st_dev, st.st_ino));
  return sizeof(*out);
}

static void forget(struct session *s, uint64_t id, uint64_t count) {
  struct node *node = get_node(s, id);
  if (!node || id == FUSE_ROOT_ID)
    return;
  node->lookups -= count > node->lookups ? node->lookups : count;
  if (node->lookups || node->opens)
    return;
  unsigned index = slot_index(id);
  unsigned *slot = &s->buckets[bucket(node->dev, node->ino)];
  while (*slot != index)
    slot = &s->nodes[*slot].next;
  *slot = node->next;
  while (node->owners) {
    struct lock_owner *owner = node->owners;
    node->owners = owner->next;
    close(owner->fd);
    free(owner);
    s->owners--;
  }
  close(node->fd);
  *node = (struct node){.next = s->free_node};
  s->free_node = index;
}

static int lookup(int parent, const char *name) {
  struct open_how how = {.flags = O_PATH | O_NOFOLLOW | O_CLOEXEC,
                         .resolve =
                             RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS | RESOLVE_NO_XDEV};
  return syscall(SYS_openat2, parent, name, &how, sizeof(how));
}

static void fd_path(char path[64], int fd) { snprintf(path, 64, "/proc/self/fd/%d", fd); }

// Only reopen a pinned regular file or directory. The final component of a
// guest path may be a symlink, FIFO or device even if it was regular at lookup.
static int reopen(int fd, int flags) {
  struct stat st;
  if (fstat(fd, &st))
    return -1;
  if (!(S_ISREG(st.st_mode) || S_ISDIR(st.st_mode))) {
    errno = S_ISLNK(st.st_mode) ? ELOOP : EPERM;
    return -1;
  }
  if (S_ISDIR(st.st_mode) && !(flags & O_DIRECTORY)) {
    errno = EISDIR;
    return -1;
  }
  char path[64];
  fd_path(path, fd);
  return open(path, flags | O_CLOEXEC);
}

static int open_handle(struct session *s, struct node *node, int fd, bool dir,
                       struct fuse_open_out *out) {
  if (fd < 0)
    return -errno;
  unsigned index;
  if (s->free_handle) {
    index = s->free_handle;
    s->free_handle = s->handles[index].next;
  } else if (s->used_handles + 1 < HANDLES)
    index = ++s->used_handles;
  else {
    close(fd);
    return -EMFILE;
  }
  uint64_t id = (++s->generation << SLOT_BITS) | index;
  s->handles[index] = (struct handle){.id = id, .nodeid = node->id, .fd = fd, .dir = dir};
  node->opens++;
  // Leave KEEP_CACHE clear so a reopened file sees edits from the other mounts.
  *out = (struct fuse_open_out){.fh = id};
  return sizeof(*out);
}

static int release(struct session *s, struct node *node, struct handle *h) {
  unsigned index = slot_index(h->id);
  int error = close(h->fd) ? -errno : 0;
  *h = (struct handle){.next = s->free_handle};
  s->free_handle = index;
  node->opens--;
  forget(s, node->id, 0);
  return error;
}

static int open_flags(uint32_t flags) {
  return flags & (O_ACCMODE | O_TRUNC | O_APPEND | O_DSYNC | O_SYNC | O_NONBLOCK);
}

// The worker is single-threaded. Check the descriptor budget and both slot
// tables before O_TRUNC or creation can change the tree. CREATE needs a file
// description for I/O and a separate O_PATH pin for the new node.
static int check_capacity(struct session *s, const struct node *parent, unsigned opcode) {
  if ((opcode == FUSE_OPEN || opcode == FUSE_OPENDIR || opcode == FUSE_CREATE) &&
      !s->free_handle && s->used_handles + 1 >= HANDLES)
    return -EMFILE;
  if (opcode != FUSE_MKDIR && opcode != FUSE_MKNOD && opcode != FUSE_SYMLINK &&
      opcode != FUSE_LINK && opcode != FUSE_CREATE)
    return 0;
  if (!s->free_node && s->used_nodes + 1 >= NODES)
    return -EMFILE;
  int pin = dup(parent->fd);
  if (pin < 0)
    return -errno;
  int result = 0;
  if (opcode == FUSE_CREATE) {
    int handle = dup(parent->fd);
    if (handle < 0)
      result = -errno;
    else
      close(handle);
  }
  close(pin);
  return result;
}

static int create_file(struct session *s, const struct node *parent, const char *name,
                       const struct fuse_create_in *in, struct fuse_entry_out *out) {
  int flags = open_flags(in->flags);
  // O_EXCL here also prevents a racing device or FIFO from being opened.
  int fd = openat(parent->fd, name, flags | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                  in->mode & 0777);
  if (fd < 0 && errno == EEXIST && !(in->flags & O_EXCL)) {
    int found = lookup(parent->fd, name);
    if (found < 0)
      return -errno;
    fd = reopen(found, flags);
    int error = errno;
    close(found);
    if (fd < 0)
      return -error;
  }
  if (fd < 0)
    return -errno;
  char path[64];
  fd_path(path, fd);
  int size = remember(s, open(path, O_PATH | O_CLOEXEC), out);
  if (size < 0) {
    close(fd);
    return size;
  }
  int opened = open_handle(s, get_node(s, out->nodeid), fd, false,
                           (struct fuse_open_out *)(out + 1));
  if (opened < 0) {
    forget(s, out->nodeid, 1);
    return opened;
  }
  return size + opened;
}

static int read_dir(const struct session *s, const struct node *node, int fd,
                    const struct fuse_read_in *in, unsigned char *buf) {
  // A single buffer per active READDIR bounds memory even if a client opens
  // thousands of directories. The next request supplies the last emitted cookie.
  _Alignas(struct dirent64) unsigned char entries[16384];
  if (lseek(fd, in->offset, SEEK_SET) < 0)
    return -errno;
  size_t offset = 0;
  ssize_t end = 0, pos = 0;
  while (offset < in->size) {
    if (pos == end) {
      end = getdents64(fd, entries, sizeof(entries));
      if (end <= 0)
        return end < 0 && !offset ? -errno : (int)offset;
      pos = 0;
    }
    const struct dirent64 *entry = (const struct dirent64 *)(entries + pos);
    pos += entry->d_reclen;
    size_t length = strlen(entry->d_name);
    size_t bytes = FUSE_DIRENT_ALIGN(FUSE_NAME_OFFSET + length);
    if (bytes > in->size - offset)
      break;
    struct fuse_dirent *d = (struct fuse_dirent *)(buf + offset);
    memset(d, 0, bytes);
    d->ino = visible_ino(s, node->dev, entry->d_ino);
    // A nested subvolume's directory entry carries its subvolume ID. Read
    // the child's own device and inode to match stat without following links.
    if (s->btrfs && entry->d_type == DT_DIR && strcmp(entry->d_name, ".") &&
        strcmp(entry->d_name, "..")) {
      int fd = lookup(node->fd, entry->d_name);
      if (fd >= 0) {
        struct stat st;
        if (!fstat(fd, &st))
          d->ino = visible_ino(s, st.st_dev, st.st_ino);
        close(fd);
      }
    }
    if (!d->ino)
      return -EOVERFLOW;
    d->off = entry->d_off;
    d->type = entry->d_type;
    d->namelen = length;
    memcpy(d->name, entry->d_name, length);
    offset += bytes;
  }
  return offset;
}

static int getattr_out(const struct session *s, const struct node *node,
                       struct fuse_attr_out *out) {
  struct stat st;
  if (fstat(node->fd, &st))
    return -errno;
  *out = (struct fuse_attr_out){0};
  attributes(&out->attr, &st, visible_ino(s, node->dev, node->ino));
  return sizeof(*out);
}

static int setattr(struct session *s, struct node *node, const struct fuse_setattr_in *in,
                   struct fuse_attr_out *out) {
  uint32_t valid = in->valid;
  if (((valid & FATTR_UID) && in->uid != geteuid()) ||
      ((valid & FATTR_GID) && in->gid != getegid()))
    return -EPERM;
  if ((valid & (FATTR_UID | FATTR_GID)) &&
      fchownat(node->fd, "", valid & FATTR_UID ? in->uid : (uid_t)-1,
               valid & FATTR_GID ? in->gid : (gid_t)-1,
               AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW))
    return -errno;
  if (valid & FATTR_SIZE) {
    struct handle *handle = NULL;
    if ((valid & FATTR_FH) && !(handle = get_handle(s, node, in->fh)))
      return -EBADF;
    int fd = handle ? handle->fd : reopen(node->fd, O_WRONLY);
    if (fd < 0)
      return -errno;
    int error = ftruncate(fd, in->size) ? -errno : 0;
    if (!handle)
      close(fd);
    if (error)
      return error;
  }
  if (valid & FATTR_MODE) {
    struct stat st;
    if (fstat(node->fd, &st))
      return -errno;
    if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode))
      return -EPERM;
    if (syscall(SYS_fchmodat2, node->fd, "", in->mode & 0777, AT_EMPTY_PATH))
      return -errno;
  }
  if (valid & (FATTR_ATIME | FATTR_MTIME | FATTR_ATIME_NOW | FATTR_MTIME_NOW)) {
    struct timespec times[2] = {
        {.tv_sec = (time_t)in->atime, .tv_nsec = (long)in->atimensec},
        {.tv_sec = (time_t)in->mtime, .tv_nsec = (long)in->mtimensec}};
    if (valid & FATTR_ATIME_NOW)
      times[0].tv_nsec = UTIME_NOW;
    else if (!(valid & FATTR_ATIME))
      times[0].tv_nsec = UTIME_OMIT;
    if (valid & FATTR_MTIME_NOW)
      times[1].tv_nsec = UTIME_NOW;
    else if (!(valid & FATTR_MTIME))
      times[1].tv_nsec = UTIME_OMIT;
    if (utimensat(node->fd, "", times, AT_EMPTY_PATH | AT_SYMLINK_NOFOLLOW))
      return -errno;
  }
  return getattr_out(s, node, out);
}

// POSIX locks belong to the caller's lock owner, not to an individual open
// handle or the serving process. Give each (mount, inode, owner) an independent
// open description and use OFD locks, which also conflict with native fcntl.
static void unlock_owner(struct session *s, struct node *node, uint64_t key) {
  struct lock_owner **slot = &node->owners;
  while (*slot && (*slot)->key != key)
    slot = &(*slot)->next;
  if (*slot) {
    struct lock_owner *owner = *slot;
    *slot = owner->next;
    close(owner->fd);
    free(owner);
    s->owners--;
  }
}

static int lock_file(struct session *s, struct node *node, const struct fuse_lk_in *in,
                     bool query, struct fuse_lk_out *out) {
  struct handle *handle = get_handle(s, node, in->fh);
  if (!handle)
    return -EBADF;
  unsigned type = in->lk.type;
  if (type != F_RDLCK && type != F_WRLCK && type != F_UNLCK)
    return -EINVAL;
  if (in->lk_flags & FUSE_LK_FLOCK) {
    if (query)
      return -EINVAL;
    int op = type == F_RDLCK ? LOCK_SH : type == F_WRLCK ? LOCK_EX : LOCK_UN;
    return flock(handle->fd, op | LOCK_NB) ? -errno : 0;
  }
  if (in->lk.start > in->lk.end || in->lk.end > INT64_MAX || handle->dir)
    return -EINVAL;

  struct lock_owner *owner = node->owners;
  while (owner && owner->key != in->owner)
    owner = owner->next;
  if (!owner && type == F_UNLCK)
    return 0;
  struct flock lock = {.l_type = type,
                       .l_whence = SEEK_SET,
                       .l_start = in->lk.start,
                       .l_len =
                           in->lk.end == INT64_MAX ? 0 : in->lk.end - in->lk.start + 1};
  if (query) {
    if (fcntl(owner ? owner->fd : handle->fd, F_OFD_GETLK, &lock))
      return -errno;
    out->lk = (struct fuse_file_lock){
        .type = lock.l_type,
        .start = lock.l_start,
        .end = lock.l_len ? (uint64_t)lock.l_start + lock.l_len - 1 : INT64_MAX};
    return sizeof(*out);
  }
  bool fresh = !owner;
  if (fresh) {
    if (s->owners >= HANDLES)
      return -ENOLCK;
    int fd = reopen(node->fd, O_RDWR);
    if (fd < 0)
      fd = reopen(node->fd, type == F_RDLCK ? O_RDONLY : O_WRONLY);
    if (fd < 0)
      return -errno;
    owner = malloc(sizeof(*owner));
    if (!owner) {
      close(fd);
      return -ENOMEM;
    }
    *owner = (struct lock_owner){.key = in->owner, .fd = fd, .next = node->owners};
    node->owners = owner;
    s->owners++;
  }
  if (fcntl(owner->fd, F_OFD_SETLK, &lock)) {
    int error = errno;
    if (fresh)
      unlock_owner(s, node, in->owner);
    return -error;
  }
  if (type == F_UNLCK && !lock.l_start && !lock.l_len)
    unlock_owner(s, node, in->owner);
  return 0;
}

static int send_reply(struct session *s, uint64_t unique, int size) {
  if (size == NO_REPLY)
    return 0;
  size_t length = sizeof(s->reply.out) + (size < 0 ? 0 : (size_t)size);
  s->reply.out = (struct fuse_out_header){
      .len = length, .unique = unique, .error = size < 0 ? size : 0};
  size_t sent = 0;
  while (sent < length) {
    ssize_t n = send(s->channel, s->reply.bytes + sent, length - sent, MSG_NOSIGNAL);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return -1;
    sent += (size_t)n;
  }
  return 0;
}

// Blocking the worker in F_SETLKW would deadlock an unlock from this mount.
// Retry contended ranges while still servicing this connection's other requests.
static int retry_locks(struct session *s) {
  for (unsigned i = 0; i < s->waiting;) {
    struct waiter *w = &s->waiters[i];
    struct node *node = get_node(s, w->nodeid);
    int result = node ? lock_file(s, node, &w->request, false, NULL) : -ESTALE;
    if (result == -EAGAIN) {
      i++;
      continue;
    }
    if (send_reply(s, w->unique, result))
      return -1;
    *w = s->waiters[--s->waiting];
  }
  return 0;
}

static int interrupt_lock(struct session *s, uint64_t unique) {
  for (unsigned i = 0; i < s->waiting; ++i)
    if (s->waiters[i].unique == unique) {
      s->waiters[i] = s->waiters[--s->waiting];
      if (send_reply(s, unique, -EINTR))
        return -EIO;
      return NO_REPLY;
    }
  return -EAGAIN;
}

// Only one non-special component is allowed in a directory operation.
static bool component(const char *name, size_t size) {
  if (size < 2 || size > NAME_MAX + 1 || name[size - 1] || memchr(name, 0, size - 1) ||
      memchr(name, '/', size))
    return false;
  return strcmp(name, ".") != 0 && strcmp(name, "..") != 0;
}

static int attributes_op(unsigned opcode, struct node *node, const void *data, size_t size,
                         unsigned char *out) {
  struct stat st;
  if (fstat(node->fd, &st))
    return -errno;
  if (!S_ISREG(st.st_mode) && !S_ISDIR(st.st_mode))
    return -EOPNOTSUPP;
  char path[64];
  fd_path(path, node->fd);
  // Protocol 7.31 uses the original two-word SETXATTR header.
  struct legacy_set {
    uint32_t size, flags;
  };
  const struct legacy_set *set = data;
  const struct fuse_getxattr_in *get = data;
  size_t prefix = opcode == FUSE_REMOVEXATTR ? 0 : sizeof(*get);
  if (size < prefix)
    return -EINVAL;
  const char *name = (const char *)data + prefix;
  size -= prefix;
  if (opcode == FUSE_SETXATTR) {
    if (set->size > size || set->size > XATTR_SIZE_MAX)
      return -EINVAL;
    size -= set->size;
  }
  if (opcode != FUSE_LISTXATTR) {
    if (size < 2 || size > XATTR_NAME_MAX + 1 || name[size - 1] ||
        memchr(name, 0, size - 1))
      return -EINVAL;
    if (strncmp(name, "user.", 5))
      return opcode == FUSE_GETXATTR ? -ENODATA : -EOPNOTSUPP;
  }
  if (opcode == FUSE_SETXATTR)
    return setxattr(path, name, name + size, set->size, set->flags) ? -errno : 0;
  if (opcode == FUSE_REMOVEXATTR)
    return removexattr(path, name) ? -errno : 0;

  ssize_t n;
  if (opcode == FUSE_GETXATTR) {
    n = getxattr(path, name, out, XATTR_SIZE_MAX);
  } else {
    n = listxattr(path, (char *)out, XATTR_LIST_MAX);
    if (n >= 0) {
      size_t kept = 0;
      for (size_t i = 0; i < (size_t)n;) {
        size_t len = strlen((char *)out + i) + 1;
        if (!strncmp((char *)out + i, "user.", 5)) {
          memmove(out + kept, out + i, len);
          kept += len;
        }
        i += len;
      }
      n = (ssize_t)kept;
    }
  }
  if (n < 0)
    return -errno;
  if (get->size == 0) {
    *(struct fuse_getxattr_out *)out = (struct fuse_getxattr_out){.size = n};
    return sizeof(struct fuse_getxattr_out);
  }
  return n > get->size ? -ERANGE : (int)n;
}

static int init(struct session *s, const struct fuse_init_in *in, size_t len,
                struct fuse_init_out *out) {
  if (s->initialized || len < 16 || in->major != FUSE_KERNEL_VERSION || in->minor < 31)
    return -EPROTO;
  unsigned locking = FUSE_POSIX_LOCKS | FUSE_FLOCK_LOCKS;
  if ((in->flags & locking) != locking)
    return -EOPNOTSUPP;
  // Never negotiate writeback or directory caching for a multi-writer view.
  unsigned flags = locking | FUSE_ATOMIC_O_TRUNC | FUSE_BIG_WRITES | FUSE_ASYNC_READ |
                   FUSE_AUTO_INVAL_DATA | FUSE_PARALLEL_DIROPS;
  *out = (struct fuse_init_out){.major = FUSE_KERNEL_VERSION,
                                .minor = 31,
                                .flags = in->flags & flags,
                                .max_readahead =
                                    in->max_readahead < MAX_IO ? in->max_readahead : MAX_IO,
                                .max_write = MAX_IO,
                                .max_background = 16,
                                .congestion_threshold = 12,
                                .time_gran = 1};
  s->initialized = true;
  return sizeof(*out);
}

// Variable-sized names and byte payloads follow a fixed-size, aligned header.
#define PARSE(type)                                                                        \
  const struct fuse_##type##_in *in = data;                                                \
  if (size < sizeof(*in))                                                                  \
    return -EINVAL;                                                                        \
  data = in + 1;                                                                           \
  size -= sizeof(*in)

static int dispatch(struct session *s) {
  const struct fuse_in_header *h = &s->request.in;
  const void *data = s->request.bytes + sizeof(*h);
  size_t size = h->len - sizeof(*h);
  void *out = s->reply.bytes + sizeof(s->reply.out);
  if (h->opcode == FUSE_INIT)
    return init(s, data, size, out);
  if (!s->initialized)
    return -EPROTO;
  switch (h->opcode) {
  case FUSE_FORGET: {
    PARSE(forget);
    forget(s, h->nodeid, in->nlookup);
    return NO_REPLY;
  }
  case FUSE_BATCH_FORGET: {
    PARSE(batch_forget);
    const struct fuse_forget_one *items = data;
    if (in->count > size / sizeof(*items))
      return -EINVAL;
    for (unsigned i = 0; i < in->count; ++i)
      forget(s, items[i].nodeid, items[i].nlookup);
    return NO_REPLY;
  }
  case FUSE_INTERRUPT: {
    PARSE(interrupt);
    return interrupt_lock(s, in->unique);
  }
  case FUSE_DESTROY:
    return 0;
  case FUSE_STATFS: {
    struct statvfs st;
    if (fstatvfs(s->nodes[FUSE_ROOT_ID].fd, &st))
      return -errno;
    struct fuse_statfs_out *res = out;
    *res = (struct fuse_statfs_out){.st = {.blocks = st.f_blocks,
                                           .bfree = st.f_bfree,
                                           .bavail = st.f_bavail,
                                           .files = st.f_files,
                                           .ffree = st.f_ffree,
                                           .bsize = st.f_bsize,
                                           .namelen = st.f_namemax,
                                           .frsize = st.f_frsize}};
    return sizeof(*res);
  }
  }

  struct node *node = get_node(s, h->nodeid);
  if (!node)
    return -ESTALE;
  int capacity = check_capacity(s, node, h->opcode);
  if (capacity)
    return capacity;
  switch (h->opcode) {
  case FUSE_LOOKUP:
    if (!component(data, size))
      return -EINVAL;
    return remember(s, lookup(node->fd, data), out);
  case FUSE_GETATTR:
    return getattr_out(s, node, out);
  case FUSE_SETATTR: {
    PARSE(setattr);
    return setattr(s, node, in, out);
  }
  case FUSE_READLINK: {
    ssize_t n = readlinkat(node->fd, "", out, PATH_MAX);
    return n < 0 ? -errno : (int)n;
  }
  case FUSE_MKDIR: {
    PARSE(mkdir);
    if (!component(data, size))
      return -EINVAL;
    if (mkdirat(node->fd, data, in->mode & 07777))
      return -errno;
    return remember(s, lookup(node->fd, data), out);
  }
  case FUSE_MKNOD: {
    PARSE(mknod);
    if (!component(data, size))
      return -EINVAL;
    if (!S_ISREG(in->mode))
      return -EPERM;
    if (mknodat(node->fd, data, S_IFREG | (in->mode & 0777), 0))
      return -errno;
    return remember(s, lookup(node->fd, data), out);
  }
  case FUSE_SYMLINK: {
    const char *target = memchr(data, 0, size);
    if (!target)
      return -EINVAL;
    size_t name_len = ++target - (const char *)data;
    size_t target_len = size - name_len;
    if (!component(data, name_len) || !target_len || target_len > PATH_MAX ||
        target[target_len - 1] || memchr(target, 0, target_len - 1))
      return -EINVAL;
    if (symlinkat(target, node->fd, data))
      return -errno;
    return remember(s, lookup(node->fd, data), out);
  }
  case FUSE_LINK: {
    PARSE(link);
    if (!component(data, size))
      return -EINVAL;
    struct node *src = get_node(s, in->oldnodeid);
    if (!src)
      return -ESTALE;
    struct stat st;
    if (fstat(src->fd, &st))
      return -errno;
    if (!S_ISREG(st.st_mode))
      return -EPERM;
    char path[64];
    fd_path(path, src->fd);
    if (linkat(AT_FDCWD, path, node->fd, data, AT_SYMLINK_FOLLOW))
      return -errno;
    return remember(s, lookup(node->fd, data), out);
  }
  case FUSE_UNLINK:
  case FUSE_RMDIR:
    if (!component(data, size))
      return -EINVAL;
    return unlinkat(node->fd, data, h->opcode == FUSE_RMDIR ? AT_REMOVEDIR : 0) ? -errno
                                                                                : 0;
  case FUSE_RENAME:
  case FUSE_RENAME2: {
    uint64_t dir;
    unsigned flags = 0;
    if (h->opcode == FUSE_RENAME2) {
      PARSE(rename2);
      dir = in->newdir;
      flags = in->flags;
    } else {
      PARSE(rename);
      dir = in->newdir;
    }
    struct node *dest = get_node(s, dir);
    if (!dest)
      return -ESTALE;
    const char *other = memchr(data, 0, size);
    if (!other)
      return -EINVAL;
    size_t first = ++other - (const char *)data;
    if (!component(data, first) || !component(other, size - first) ||
        (flags & ~(RENAME_NOREPLACE | RENAME_EXCHANGE)))
      return -EINVAL;
    return renameat2(node->fd, data, dest->fd, other, flags) ? -errno : 0;
  }
  case FUSE_CREATE: {
    PARSE(create);
    if (!component(data, size))
      return -EINVAL;
    return create_file(s, node, data, in, out);
  }
  case FUSE_OPEN:
  case FUSE_OPENDIR: {
    PARSE(open);
    bool dir = h->opcode == FUSE_OPENDIR;
    int flags = dir ? O_DIRECTORY | O_RDONLY : open_flags(in->flags);
    return open_handle(s, node, reopen(node->fd, flags), dir, out);
  }
  case FUSE_READ:
  case FUSE_READDIR: {
    PARSE(read);
    struct handle *f = get_handle(s, node, in->fh);
    if (!f || f->dir != (h->opcode == FUSE_READDIR))
      return -EBADF;
    if (in->size > MAX_IO || in->offset > INT64_MAX)
      return -EINVAL;
    if (f->dir)
      return read_dir(s, node, f->fd, in, out);
    ssize_t result = pread(f->fd, out, in->size, in->offset);
    return result < 0 ? -errno : (int)result;
  }
  case FUSE_WRITE: {
    PARSE(write);
    struct handle *f = get_handle(s, node, in->fh);
    if (!f || f->dir)
      return -EBADF;
    if (in->size > MAX_IO || in->size != size || in->offset > INT64_MAX)
      return -EINVAL;
    // On Linux O_APPEND takes precedence over the pwrite offset, giving
    // concurrent appends across mounts a single ordering on the backing file.
    ssize_t n = pwrite(f->fd, data, size, in->offset);
    if (n < 0)
      return -errno;
    *(struct fuse_write_out *)out = (struct fuse_write_out){.size = n};
    return sizeof(struct fuse_write_out);
  }
  case FUSE_FLUSH: {
    PARSE(flush);
    struct handle *f = get_handle(s, node, in->fh);
    if (!f)
      return -EBADF;
    unlock_owner(s, node, in->lock_owner);
    int copy = dup(f->fd);
    return copy < 0 || close(copy) ? -errno : 0;
  }
  case FUSE_RELEASE:
  case FUSE_RELEASEDIR: {
    PARSE(release);
    struct handle *f = get_handle(s, node, in->fh);
    if (!f)
      return -EBADF;
    if (in->release_flags & FUSE_RELEASE_FLUSH)
      unlock_owner(s, node, in->lock_owner);
    return release(s, node, f);
  }
  case FUSE_FSYNC:
  case FUSE_FSYNCDIR: {
    PARSE(fsync);
    struct handle *f = get_handle(s, node, in->fh);
    if (!f)
      return -EBADF;
    int r = in->fsync_flags & FUSE_FSYNC_FDATASYNC ? fdatasync(f->fd) : fsync(f->fd);
    return r == 0 ? 0 : -errno;
  }
  case FUSE_GETLK:
  case FUSE_SETLK:
  case FUSE_SETLKW: {
    PARSE(lk);
    int r = lock_file(s, node, in, h->opcode == FUSE_GETLK, out);
    if (r == -EAGAIN && h->opcode == FUSE_SETLKW) {
      if (s->waiting == WAITERS)
        return -ENOLCK;
      s->waiters[s->waiting++] =
          (struct waiter){.unique = h->unique, .nodeid = h->nodeid, .request = *in};
      return NO_REPLY;
    }
    return r;
  }
  case FUSE_GETXATTR:
  case FUSE_SETXATTR:
  case FUSE_REMOVEXATTR:
  case FUSE_LISTXATTR:
    return attributes_op(h->opcode, node, data, size, out);
  case FUSE_FALLOCATE: {
    PARSE(fallocate);
    struct handle *f = get_handle(s, node, in->fh);
    if (!f)
      return -EBADF;
    return fallocate(f->fd, in->mode, in->offset, in->length) ? -errno : 0;
  }
  case FUSE_LSEEK: {
    PARSE(lseek);
    struct handle *f = get_handle(s, node, in->fh);
    if (!f)
      return -EBADF;
    if (in->whence != SEEK_HOLE && in->whence != SEEK_DATA)
      return -EINVAL;
    off_t pos = lseek(f->fd, in->offset, in->whence);
    if (pos < 0)
      return -errno;
    *(struct fuse_lseek_out *)out = (struct fuse_lseek_out){.offset = pos};
    return sizeof(struct fuse_lseek_out);
  }
  default:
    return -ENOSYS;
  }
}

// Idle mounts may stay connected indefinitely. Once a frame begins, a stalled
// sender must not occupy a worker and retain its locks indefinitely.
static int receive(int channel, unsigned char *buf, size_t size) {
  size_t done = 0;
  while (done < size) {
    ssize_t n = recv(channel, buf + done, size - done, 0);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return -1;
    done += (size_t)n;
  }
  return 0;
}

int serve_session(int root, int channel) {
  struct session *s = calloc(1, sizeof(*s));
  if (!s)
    return 1;
  if (getrandom(&s->generation, sizeof(s->generation), 0) != sizeof(s->generation))
    return 1;
  struct statfs fs;
  if (fstatfs(root, &fs))
    return 1;
  s->btrfs = fs.f_type == BTRFS_SUPER_MAGIC;
  struct fuse_entry_out root_entry;
  if (remember(s, root, &root_entry) < 0)
    return 1;
  s->channel = channel;
  struct timeval timeout = {.tv_sec = 30};
  if (setsockopt(channel, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
      setsockopt(channel, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)))
    return 1;
  for (;;) {
    struct pollfd fd = {.fd = channel, .events = POLLIN};
    int available = poll(&fd, 1, !s->initialized ? 30000 : s->waiting ? 10 : -1);
    if (!available && !s->initialized)
      return 0;
    if (available < 0 && errno != EINTR)
      return 1;
    if (available > 0) {
      struct fuse_in_header *h = &s->request.in;
      if (receive(channel, s->request.bytes, sizeof(*h)))
        return 0;
      if (h->len < sizeof(*h) || h->len > MAX_FRAME)
        return 1;
      if (receive(channel, s->request.bytes + sizeof(*h), h->len - sizeof(*h)))
        return 1;
      int size = dispatch(s);
      if (send_reply(s, h->unique, size) || h->opcode == FUSE_DESTROY)
        return 0;
    }
    if (retry_locks(s))
      return 0;
  }
}
