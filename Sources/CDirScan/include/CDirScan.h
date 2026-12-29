#ifndef CDIRSCAN_H
#define CDIRSCAN_H

#include <stdint.h>
#include <sys/types.h>

// Kinds of files. Must be in the same order as FileKind in Swift.
enum {
    DS_KIND_OTHER = 0,
    DS_KIND_IMAGE,
    DS_KIND_VIDEO,
    DS_KIND_AUDIO,
    DS_KIND_MODEL,
    DS_KIND_ARCHIVE,
    DS_KIND_DOCUMENT,
    DS_KIND_CODE,
    DS_KIND_DATABASE,
    DS_KIND_BINARY,
    DS_KIND_COUNT
};

// Marker files that tell what a folder is. Must match Markers in Swift.
enum {
    DS_MARK_GIT = 1u << 0,
    DS_MARK_PACKAGE_JSON = 1u << 1,
    DS_MARK_CARGO = 1u << 2,
    DS_MARK_PYVENV = 1u << 3,
    DS_MARK_CACHEDIR = 1u << 4,
    DS_MARK_GRADLE = 1u << 5,
    DS_MARK_PODFILE = 1u << 6,
    DS_MARK_PUBSPEC = 1u << 7,
    DS_MARK_PYPROJECT = 1u << 8,
    DS_MARK_CMAKE = 1u << 9,
    DS_MARK_ENV = 1u << 10,
    DS_MARK_KEY = 1u << 11,
    DS_MARK_SWIFTPM = 1u << 12,
    DS_MARK_REQUIREMENTS = 1u << 13,
    DS_MARK_SOCKET = 1u << 14,
    DS_MARK_LEVELDB = 1u << 15
};

enum { DS_ENTRY_DIR = 1, DS_ENTRY_FILE = 2, DS_ENTRY_HARDLINK = 3 };

typedef struct {
    const char *name;
    uint64_t bytes;
    uint64_t fileid;
    int64_t mtime;
    uint32_t flags;
    uint32_t uid;
    uint8_t type;
    uint8_t kind;
    uint8_t mountpoint;
} ds_entry;

typedef struct {
    uint64_t bytes;             // allocated size of small files merged into this folder
    uint64_t files;             // files directly in this folder (hard links excluded)
    uint64_t kind_bytes[DS_KIND_COUNT];
    int64_t newest;
    uint32_t markers;
    uint32_t entry_errors;
    uint64_t fileid;
    int error;                  // 0 if read to the end, otherwise errno
} ds_dir_result;

typedef void (*ds_entry_cb)(void *ctx, const ds_entry *entry);

// Reads one folder. Only subfolders, files of at least big_file and hard-linked files are reported to cb;
// the rest is added up in out. Symbolic links are not followed. EXDEV if dev differs.
void ds_scan_dir(const char *path, dev_t dev, uint64_t big_file, void *ctx,
                 ds_entry_cb cb, ds_dir_result *out);

uint8_t ds_kind_for_name(const char *name);
uint32_t ds_marker_for_name(const char *name);

// Keeps the scan from downloading files that are only in iCloud or similar.
void ds_disable_materialization(void);

// Deletes a whole tree. For symbolic links only the link goes. Returns 0 or errno.
// If a read-only folder of mine is in the way, gives it write permission and tries again.
int ds_remove_tree(const char *path);

typedef struct {
    uint8_t digest[32];     // hash of every item's name, inode, size, and modification and change times (ns)
    uint64_t entries;
    int64_t newest;         // latest modification time (seconds)
    uint64_t sockets;
    uint64_t locked;        // locked in Finder or protected by the system
    uint64_t unreadable;
    uint64_t apple_double;  // files starting with "._", which macOS tar takes for its own metadata and leaves out
    int64_t top_changed;    // change time of the top item (ns). Renaming alters it, so it is not part of the digest
} ds_tree_facts;

// Walks the whole tree and builds its fingerprint. Renaming the top item does not change it. Returns 0 or errno.
int ds_tree_signature(const char *path, ds_tree_facts *out);

// Waits until everything written to the volume of this path is really on the device. Returns 0 or errno.
int ds_flush_volume(const char *path);

// Reports every file, Unix socket and working directory that this user's processes have open.
typedef void (*ds_open_cb)(void *ctx, const char *path, int pid, int writable);
void ds_each_open_path(void *ctx, ds_open_cb cb);

#endif
