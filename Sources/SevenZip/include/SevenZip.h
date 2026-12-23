// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

// A small C interface over the 7-Zip source in ../7zip, so Swift can use it.
#ifndef MACRAR_SEVENZIP_H
#define MACRAR_SEVENZIP_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SZArchive SZArchive;

typedef enum {
    SZ_SUCCESS,
    SZ_NOT_ARCHIVE,
    SZ_PASSWORD_REQUIRED,
    SZ_WRONG_PASSWORD,
    SZ_CUT_SHORT,    // the end of the archive is missing
    SZ_DAMAGED,
    SZ_UNSUPPORTED,  // a compression method this build doesn't have
    SZ_STOPPED,      // a callback asked to stop
    SZ_DISK_ERROR,   // reading or writing a file failed, see errno
    SZ_NO_MEMORY,
    SZ_FAILED
} SZStatus;

// A Zstandard stream (.zst).
typedef struct SZZstd SZZstd;
SZZstd *sz_zstd_open(void);
void sz_zstd_close(SZZstd *stream);
// Unpacks some of `input` and says how much it `used`. The output is valid until the next call.
// Pass no input at the end, until it `wantsInput` anyway, then call sz_zstd_finish.
SZStatus sz_zstd_decode(SZZstd *stream, const void *input, size_t size, size_t *used,
                        const void **output, size_t *outputSize, bool *wantsInput);
// Whether the stream ended where it should.
SZStatus sz_zstd_finish(const SZZstd *stream);

typedef struct {
    const char *path;     // UTF-8, valid until the next sz_entry call
    uint64_t size;
    uint64_t packedSize;  // a block of files packed together is counted on its first file
    int64_t modified;     // Unix time
    uint32_t attributes;  // Windows attributes, plus the Unix mode in the top half if 0x8000 is set
    uint32_t checksum;
    uint32_t block;       // files in the same block are packed together
    bool isFolder, isEncrypted, hasModified, hasAttributes, hasChecksum, hasBlock;
} SZEntry;

typedef struct {
    void *context;
    // Returns a file descriptor to write entry `index` to, or one of the values below.
    // The caller of sz_extract closes it in `finish`.
    int (*open)(void *context, uint32_t index);
    // Called when the entry is complete. `data` holds the contents if `open` returned SZ_CAPTURE.
    bool (*finish)(void *context, uint32_t index, const void *data, size_t size);
    // May be called from other threads. Return false to stop.
    bool (*progress)(void *context, uint64_t done, uint64_t total);
} SZCallbacks;

enum { SZ_SKIP = -1, SZ_CAPTURE = -2, SZ_STOP = -3 };

// One entry of the archive to write: an old entry kept as it is, or something from disk.
typedef struct {
    int64_t keep;         // index in the old archive, or -1
    const char *path;     // name in the archive
    const char *source;   // file to read, or NULL for folders and links
    const char *link;     // where a symbolic link points, or NULL
    uint64_t size;
    int64_t modified;
    uint32_t mode;
} SZItem;

typedef struct {
    int level;            // 0 to 9
    const char *password; // or NULL
    bool hidesNames;
} SZOptions;

// `volumes` are the parts of the archive in order, usually one.
SZStatus sz_open(const char *const *volumes, size_t count, const char *password, SZArchive **archive);
void sz_close(SZArchive *archive);

uint32_t sz_count(SZArchive *archive);
bool sz_entry(SZArchive *archive, uint32_t index, SZEntry *entry);
bool sz_is_solid(SZArchive *archive);
bool sz_hides_names(SZArchive *archive);
bool sz_can_change(SZArchive *archive);

// Extracts or tests the entries in `indices`, which must be sorted. NULL means all of them.
// Stops at the first problem and stores that entry's index in `failed`.
SZStatus sz_extract(SZArchive *archive, const uint32_t *indices, uint32_t count, bool testOnly,
                    const SZCallbacks *callbacks, int64_t *failed);

// Writes a new archive to `output`, which must not exist. `old` may be NULL. Only `context` and
// `progress` are used from `callbacks`.
SZStatus sz_write(SZArchive *old, const char *output, const SZItem *items, uint32_t count,
                  const SZOptions *options, const SZCallbacks *callbacks);

#ifdef __cplusplus
}
#endif
#endif
