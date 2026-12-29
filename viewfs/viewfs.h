// The little-endian Linux FUSE ABI carries its own frame length and request ID.
#pragma once

#include <linux/fuse.h>
#include <stdbool.h>
#include <stdint.h>

#if __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error "viewfs currently requires a little-endian host and guest"
#endif

#define MAX_IO (128u * 1024u)
#define MAX_FRAME (MAX_IO + FUSE_MIN_READ_BUFFER)
#define MAX_CLIENTS 64

int connect_endpoint(const char *endpoint);
int mount_view(const char *mountpoint, const char *endpoint);
int serve_session(int root, int channel);
