#include "CDirScan.h"

#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <libproc.h>
#include <removefile.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

#define BUF_SIZE (256 * 1024)

typedef struct { const char *ext; uint8_t kind; } ext_kind;

// Must be sorted in strcmp order (binary search). A test checks this.
static const ext_kind EXTS[] = {
    {"7z", DS_KIND_ARCHIVE}, {"a", DS_KIND_BINARY}, {"aac", DS_KIND_AUDIO},
    {"ai", DS_KIND_DOCUMENT}, {"aif", DS_KIND_AUDIO}, {"aiff", DS_KIND_AUDIO},
    {"apk", DS_KIND_ARCHIVE}, {"avi", DS_KIND_VIDEO}, {"avif", DS_KIND_IMAGE},
    {"bmp", DS_KIND_IMAGE}, {"bz2", DS_KIND_ARCHIVE}, {"c", DS_KIND_CODE},
    {"cc", DS_KIND_CODE}, {"ckpt", DS_KIND_MODEL}, {"class", DS_KIND_BINARY},
    {"cpp", DS_KIND_CODE}, {"cr2", DS_KIND_IMAGE}, {"cs", DS_KIND_CODE},
    {"css", DS_KIND_CODE}, {"csv", DS_KIND_DOCUMENT}, {"dart", DS_KIND_CODE},
    {"db", DS_KIND_DATABASE}, {"deb", DS_KIND_ARCHIVE}, {"dmg", DS_KIND_ARCHIVE},
    {"doc", DS_KIND_DOCUMENT}, {"docx", DS_KIND_DOCUMENT}, {"duckdb", DS_KIND_DATABASE},
    {"dylib", DS_KIND_BINARY}, {"exe", DS_KIND_BINARY}, {"exr", DS_KIND_IMAGE},
    {"fig", DS_KIND_DOCUMENT}, {"flac", DS_KIND_AUDIO}, {"flv", DS_KIND_VIDEO},
    {"gguf", DS_KIND_MODEL}, {"gif", DS_KIND_IMAGE}, {"go", DS_KIND_CODE},
    {"gz", DS_KIND_ARCHIVE}, {"h", DS_KIND_CODE}, {"heic", DS_KIND_IMAGE},
    {"hpp", DS_KIND_CODE}, {"html", DS_KIND_CODE}, {"hwp", DS_KIND_DOCUMENT},
    {"hwpx", DS_KIND_DOCUMENT}, {"icns", DS_KIND_IMAGE}, {"img", DS_KIND_ARCHIVE},
    {"ipa", DS_KIND_ARCHIVE}, {"ipynb", DS_KIND_CODE}, {"iso", DS_KIND_ARCHIVE},
    {"jar", DS_KIND_BINARY}, {"java", DS_KIND_CODE}, {"jpeg", DS_KIND_IMAGE},
    {"jpg", DS_KIND_IMAGE}, {"js", DS_KIND_CODE}, {"json", DS_KIND_CODE},
    {"jsx", DS_KIND_CODE}, {"key", DS_KIND_DOCUMENT}, {"kt", DS_KIND_CODE},
    {"m", DS_KIND_CODE}, {"m4a", DS_KIND_AUDIO}, {"m4v", DS_KIND_VIDEO},
    {"map", DS_KIND_CODE}, {"md", DS_KIND_DOCUMENT}, {"mdb", DS_KIND_DATABASE},
    {"mjs", DS_KIND_CODE}, {"mkv", DS_KIND_VIDEO}, {"mov", DS_KIND_VIDEO},
    {"mp3", DS_KIND_AUDIO}, {"mp4", DS_KIND_VIDEO}, {"mpg", DS_KIND_VIDEO},
    {"mts", DS_KIND_VIDEO}, {"node", DS_KIND_BINARY}, {"numbers", DS_KIND_DOCUMENT},
    {"o", DS_KIND_BINARY}, {"odt", DS_KIND_DOCUMENT}, {"ogg", DS_KIND_AUDIO},
    {"onnx", DS_KIND_MODEL}, {"opus", DS_KIND_AUDIO}, {"pages", DS_KIND_DOCUMENT},
    {"pdf", DS_KIND_DOCUMENT}, {"php", DS_KIND_CODE}, {"pkg", DS_KIND_ARCHIVE},
    {"png", DS_KIND_IMAGE}, {"ppt", DS_KIND_DOCUMENT}, {"pptx", DS_KIND_DOCUMENT},
    {"prproj", DS_KIND_DOCUMENT}, {"psd", DS_KIND_DOCUMENT}, {"pt", DS_KIND_MODEL},
    {"pth", DS_KIND_MODEL}, {"py", DS_KIND_CODE}, {"pyc", DS_KIND_BINARY},
    {"rar", DS_KIND_ARCHIVE}, {"raw", DS_KIND_IMAGE}, {"rb", DS_KIND_CODE},
    {"rlib", DS_KIND_BINARY}, {"rs", DS_KIND_CODE}, {"rtf", DS_KIND_DOCUMENT},
    {"safetensors", DS_KIND_MODEL}, {"scss", DS_KIND_CODE}, {"sh", DS_KIND_CODE},
    {"so", DS_KIND_BINARY}, {"sql", DS_KIND_DATABASE}, {"sqlite", DS_KIND_DATABASE},
    {"sqlite3", DS_KIND_DATABASE}, {"svg", DS_KIND_IMAGE}, {"swift", DS_KIND_CODE},
    {"tar", DS_KIND_ARCHIVE}, {"tflite", DS_KIND_MODEL}, {"tgz", DS_KIND_ARCHIVE},
    {"tif", DS_KIND_IMAGE}, {"tiff", DS_KIND_IMAGE}, {"ts", DS_KIND_CODE},
    {"tsx", DS_KIND_CODE}, {"txt", DS_KIND_DOCUMENT}, {"vsix", DS_KIND_ARCHIVE},
    {"wasm", DS_KIND_BINARY}, {"wav", DS_KIND_AUDIO}, {"webm", DS_KIND_VIDEO},
    {"webp", DS_KIND_IMAGE}, {"whl", DS_KIND_ARCHIVE}, {"wmv", DS_KIND_VIDEO},
    {"xip", DS_KIND_ARCHIVE}, {"xls", DS_KIND_DOCUMENT}, {"xlsx", DS_KIND_DOCUMENT},
    {"xml", DS_KIND_CODE}, {"xz", DS_KIND_ARCHIVE}, {"yaml", DS_KIND_CODE},
    {"yml", DS_KIND_CODE}, {"zip", DS_KIND_ARCHIVE}, {"zst", DS_KIND_ARCHIVE},
};

uint8_t ds_kind_for_name(const char *name) {
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name) return DS_KIND_OTHER;
    char ext[13];
    size_t n = 0;
    for (const char *p = dot + 1; *p; p++) {
        if (n >= sizeof(ext) - 1) return DS_KIND_OTHER;
        char c = *p;
        ext[n++] = (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c;
    }
    ext[n] = 0;
    size_t lo = 0, hi = sizeof(EXTS) / sizeof(EXTS[0]);
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        int cmp = strcmp(ext, EXTS[mid].ext);
        if (cmp == 0) return EXTS[mid].kind;
        if (cmp < 0) hi = mid; else lo = mid + 1;
    }
    return DS_KIND_OTHER;
}

static int has_suffix(const char *s, size_t len, const char *suffix) {
    size_t n = strlen(suffix);
    return len >= n && strcmp(s + len - n, suffix) == 0;
}

uint32_t ds_marker_for_name(const char *name) {
    size_t len = strlen(name);
    switch (name[0]) {
    case '.':
        if (!strcmp(name, ".git")) return DS_MARK_GIT;
        if (!strncmp(name, ".env", 4) && (len == 4 || name[4] == '.') &&
            !has_suffix(name, len, ".example") && !has_suffix(name, len, ".sample") &&
            !has_suffix(name, len, ".template")) return DS_MARK_ENV;
        break;
    case 'p':
        if (!strcmp(name, "package.json")) return DS_MARK_PACKAGE_JSON;
        if (!strcmp(name, "pyvenv.cfg")) return DS_MARK_PYVENV;
        if (!strcmp(name, "pubspec.yaml")) return DS_MARK_PUBSPEC;
        if (!strcmp(name, "pyproject.toml")) return DS_MARK_PYPROJECT;
        break;
    case 'r':
        if (!strcmp(name, "requirements.txt")) return DS_MARK_REQUIREMENTS;
        break;
    case 's':
        if (!strcmp(name, "setup.py")) return DS_MARK_PYPROJECT;
        if (!strcmp(name, "settings.gradle") || !strcmp(name, "settings.gradle.kts"))
            return DS_MARK_GRADLE;
        break;
    case 'b':
        if (!strcmp(name, "build.gradle") || !strcmp(name, "build.gradle.kts"))
            return DS_MARK_GRADLE;
        break;
    case 'i':
        if (!strcmp(name, "id_rsa") || !strcmp(name, "id_ed25519") || !strcmp(name, "id_ecdsa"))
            return DS_MARK_KEY;
        break;
    case 'C':
        if (!strcmp(name, "Cargo.toml")) return DS_MARK_CARGO;
        if (!strcmp(name, "CACHEDIR.TAG")) return DS_MARK_CACHEDIR;
        if (!strcmp(name, "CMakeLists.txt")) return DS_MARK_CMAKE;
        if (!strcmp(name, "CURRENT")) return DS_MARK_LEVELDB;
        break;
    case 'P':
        if (!strcmp(name, "Podfile")) return DS_MARK_PODFILE;
        if (!strcmp(name, "Package.swift")) return DS_MARK_SWIFTPM;
        break;
    }
    if (has_suffix(name, len, ".pem") || has_suffix(name, len, ".p12") ||
        has_suffix(name, len, ".pfx") || has_suffix(name, len, ".kdbx") ||
        has_suffix(name, len, ".p8")) return DS_MARK_KEY;
    if (len > 4 && has_suffix(name, len, ".env")) return DS_MARK_ENV;
    return 0;
}

void ds_disable_materialization(void) {
    setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS,
                   IOPOL_MATERIALIZE_DATALESS_FILES_OFF);
}

void ds_scan_dir(const char *path, dev_t dev, uint64_t big_file, void *ctx,
                 ds_entry_cb cb, ds_dir_result *out) {
    memset(out, 0, sizeof(*out));
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) { out->error = errno; return; }

    struct stat st;
    if (fstat(fd, &st) != 0) { out->error = errno; close(fd); return; }
    out->fileid = st.st_ino;
    if (dev != 0 && st.st_dev != dev) { out->error = EXDEV; close(fd); return; }

    static _Thread_local char *buf = NULL;
    if (!buf) buf = malloc(BUF_SIZE);
    if (!buf) { out->error = ENOMEM; close(fd); return; }

    struct attrlist al = {0};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME |
                    ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_OWNERID | ATTR_CMN_FLAGS | ATTR_CMN_FILEID;
    al.dirattr = ATTR_DIR_MOUNTSTATUS;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE;

    for (;;) {
        int n = getattrlistbulk(fd, &al, buf, BUF_SIZE, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            out->error = errno;
            break;
        }
        if (n == 0) break;

        char *entry = buf;
        for (int i = 0; i < n; i++) {
            uint32_t length;
            memcpy(&length, entry, 4);
            char *f = entry + 4;
            char *next = entry + length;
            entry = next;

            attribute_set_t ret;
            memcpy(&ret, f, sizeof(ret));
            f += sizeof(ret);

            uint32_t err = 0;
            if (ret.commonattr & ATTR_CMN_ERROR) { memcpy(&err, f, 4); f += 4; }
            ds_entry e = {0};
            e.name = "";
            if (ret.commonattr & ATTR_CMN_NAME) {
                attrreference_t ref;
                memcpy(&ref, f, sizeof(ref));
                e.name = f + ref.attr_dataoffset;
                f += sizeof(ref);
            }
            if (err) { out->entry_errors++; continue; }

            fsobj_type_t objtype = VNON;
            if (ret.commonattr & ATTR_CMN_OBJTYPE) { memcpy(&objtype, f, sizeof(objtype)); f += sizeof(objtype); }
            if (ret.commonattr & ATTR_CMN_MODTIME) {
                struct timespec ts;
                memcpy(&ts, f, sizeof(ts));
                e.mtime = ts.tv_sec;
                f += sizeof(ts);
            }
            if (ret.commonattr & ATTR_CMN_OWNERID) { memcpy(&e.uid, f, 4); f += 4; }
            if (ret.commonattr & ATTR_CMN_FLAGS) { memcpy(&e.flags, f, 4); f += 4; }
            if (ret.commonattr & ATTR_CMN_FILEID) { memcpy(&e.fileid, f, 8); f += 8; }

            out->markers |= ds_marker_for_name(e.name);
            if (objtype == VSOCK) out->markers |= DS_MARK_SOCKET;

            if (objtype == VDIR) {
                uint32_t mount = 0;
                if (ret.dirattr & ATTR_DIR_MOUNTSTATUS) { memcpy(&mount, f, 4); f += 4; }
                e.type = DS_ENTRY_DIR;
                e.mountpoint = (mount & DIR_MNTSTATUS_MNTPOINT) ? 1 : 0;
                cb(ctx, &e);
                continue;
            }

            uint32_t links = 1;
            off_t alloc = 0;
            if (ret.fileattr & ATTR_FILE_LINKCOUNT) { memcpy(&links, f, 4); f += 4; }
            if (ret.fileattr & ATTR_FILE_ALLOCSIZE) { memcpy(&alloc, f, sizeof(alloc)); f += sizeof(alloc); }
            e.bytes = alloc > 0 ? (uint64_t)alloc : 0;
            e.kind = ds_kind_for_name(e.name);
            if (objtype == VREG && e.mtime > out->newest) out->newest = e.mtime;

            if (links > 1 && objtype == VREG) {
                e.type = DS_ENTRY_HARDLINK;
                cb(ctx, &e);
                continue;
            }
            out->files++;
            if (e.bytes >= big_file && objtype == VREG) {
                e.type = DS_ENTRY_FILE;
                cb(ctx, &e);
                continue;
            }
            out->bytes += e.bytes;
            out->kind_bytes[e.kind] += e.bytes;
        }
    }
    close(fd);
}

static int entry_cmp(const FTSENT **a, const FTSENT **b) { return strcmp((*a)->fts_name, (*b)->fts_name); }

int ds_tree_signature(const char *path, ds_tree_facts *out) {
    memset(out, 0, sizeof(*out));
    char *paths[] = {(char *)path, NULL};
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, entry_cmp);
    if (!fts) return errno;
    CC_SHA256_CTX sha;
    CC_SHA256_Init(&sha);
    size_t root = strlen(path);
    int err = 0;
    FTSENT *e;
    while ((errno = 0, e = fts_read(fts))) {
        if (e->fts_info == FTS_DP) continue;
        if (e->fts_info == FTS_NS || e->fts_info == FTS_ERR) {
            if (e->fts_level == 0) { err = e->fts_errno ? e->fts_errno : EIO; break; }
            out->unreadable++;
            continue;
        }
        if (e->fts_info == FTS_DNR) { out->unreadable++; continue; }
        const struct stat *st = e->fts_statp;
        out->entries++;
        if (S_ISSOCK(st->st_mode)) out->sockets++;
        if (e->fts_level > 0 && !strncmp(e->fts_name, "._", 2)) out->apple_double++;
        if (e->fts_level == 0) out->top_changed = (int64_t)st->st_ctimespec.tv_sec * 1000000000 + st->st_ctimespec.tv_nsec;
        if (st->st_flags & (UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED | SF_NOUNLINK)) out->locked++;
        if (st->st_mtimespec.tv_sec > out->newest) out->newest = st->st_mtimespec.tv_sec;
        // The top item is renamed while moving, so its name and ctime are left out, and for folders the mtime too.
        int top = e->fts_level == 0, top_dir = top && S_ISDIR(st->st_mode);
        int64_t facts[8] = {
            (int64_t)st->st_ino, st->st_mode, top_dir ? 0 : st->st_size,
            top_dir ? 0 : st->st_mtimespec.tv_sec, top_dir ? 0 : st->st_mtimespec.tv_nsec,
            top ? 0 : st->st_ctimespec.tv_sec, top ? 0 : st->st_ctimespec.tv_nsec, st->st_uid,
        };
        const char *rel = e->fts_path + (e->fts_pathlen > root ? root : e->fts_pathlen);
        CC_SHA256_Update(&sha, rel, (CC_LONG)strlen(rel) + 1);
        CC_SHA256_Update(&sha, facts, sizeof(facts));
    }
    if (!e && errno && !err) err = errno;
    fts_close(fts);
    CC_SHA256_Final(out->digest, &sha);
    return err;
}

int ds_flush_volume(const char *path) {
    return sync_volume_np(path, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT) == 0 ? 0 : errno;
}

void ds_each_open_path(void *ctx, ds_open_cb cb) {
    int capacity = proc_listallpids(NULL, 0) + 128;
    pid_t *pids = malloc((size_t)capacity * sizeof(pid_t));
    if (!pids) return;
    int count = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    for (int i = 0; i < count; i++) {
        struct proc_vnodepathinfo cwd;
        if (proc_pidinfo(pids[i], PROC_PIDVNODEPATHINFO, 0, &cwd, sizeof(cwd)) == sizeof(cwd) && cwd.pvi_cdir.vip_path[0])
            cb(ctx, cwd.pvi_cdir.vip_path, pids[i], 0);
        int size = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, NULL, 0);
        if (size <= 0) continue;
        size += 32 * (int)sizeof(struct proc_fdinfo);
        struct proc_fdinfo *fds = malloc((size_t)size);
        if (!fds) break;
        size = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, fds, size);
        for (int k = 0; k < size / (int)sizeof(struct proc_fdinfo); k++) {
            if (fds[k].proc_fdtype == PROX_FDTYPE_VNODE) {
                struct vnode_fdinfowithpath info;
                if (proc_pidfdinfo(pids[i], fds[k].proc_fd, PROC_PIDFDVNODEPATHINFO, &info, sizeof(info)) == sizeof(info) && info.pvip.vip_path[0])
                    cb(ctx, info.pvip.vip_path, pids[i], (info.pfi.fi_openflags & FWRITE) != 0);
            } else if (fds[k].proc_fdtype == PROX_FDTYPE_SOCKET) {
                struct socket_fdinfo info;
                if (proc_pidfdinfo(pids[i], fds[k].proc_fd, PROC_PIDFDSOCKETINFO, &info, sizeof(info)) == sizeof(info) &&
                    info.psi.soi_kind == SOCKINFO_UN && info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path[0] == '/')
                    cb(ctx, info.psi.soi_proto.pri_un.unsi_addr.ua_sun.sun_path, pids[i], 1);
            }
        }
        free(fds);
    }
    free(pids);
}

// Gives write permission to a folder I own. Items inside a read-only folder cannot be deleted otherwise.
static void unlock_directories(const char *path) {
    char *paths[] = {(char *)path, NULL};
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
    if (!fts) return;
    FTSENT *e;
    while ((e = fts_read(fts))) {
        if (e->fts_info == FTS_D && e->fts_statp->st_uid == geteuid() && (e->fts_statp->st_mode & S_IRWXU) != S_IRWXU)
            fchmodat(AT_FDCWD, e->fts_path, (e->fts_statp->st_mode & 07777) | S_IRWXU, AT_SYMLINK_NOFOLLOW);
    }
    fts_close(fts);
}

static int remove_once(const char *path);

int ds_remove_tree(const char *path) {
    int err = remove_once(path);
    if (err != EACCES && err != EPERM) return err;
    unlock_directories(path);
    return remove_once(path);
}

static int remove_once(const char *path) {
    removefile_state_t state = removefile_state_alloc();
    int rc = removefile(path, state, REMOVEFILE_RECURSIVE);
    int err = rc == 0 ? 0 : errno;
    if (rc != 0 && err == 0) err = EIO;
    removefile_state_free(state);
    return err;
}
