// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later
// with an additional permission under section 7: see UNRAR-EXCEPTION.txt

// A small C interface over RARLAB's UnRAR source in ../unrar, so Swift can use it.
//
// That source has a licence of its own (../unrar/license.txt). As it asks, here is its paragraph 2:
//
//   UnRAR source code may be used in any software to handle
//   RAR archives without limitations free of charge, but cannot be
//   used to develop RAR (WinRAR) compatible archiver and to
//   re-create RAR compression algorithm, which is proprietary.
//   Distribution of modified UnRAR source code in separate form
//   or as a part of other software is permitted, provided that
//   full text of this paragraph, starting from "UnRAR source code"
//   words, is included in license, or in documentation if license
//   is not available, and in source code comments of resulting package.
//
// MacRAR only opens archives with it. Creating them is left to RARLAB's own rar program.
#ifndef MACRAR_UNRAR_H
#define MACRAR_UNRAR_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct URArchive URArchive;

typedef enum {
    UR_SUCCESS,
    UR_END,              // there are no more entries
    UR_NOT_ARCHIVE,
    UR_PASSWORD_REQUIRED,
    UR_WRONG_PASSWORD,
    UR_PART_MISSING,     // see ur_missing_part
    UR_CUT_SHORT,        // the end of the archive is missing
    UR_DAMAGED,
    UR_UNSUPPORTED,      // a newer kind of RAR than this source knows
    UR_TOO_LARGE,        // unpacking takes more memory than was allowed
    UR_STOPPED,          // the callback asked to stop
    UR_DISK_ERROR,
    UR_NO_MEMORY,
    UR_FAILED
} URStatus;

typedef enum {
    UR_FILE,
    UR_FOLDER,
    UR_SYMLINK,          // points to `target`
    UR_OLD_SYMLINK,      // its target has to be unpacked with ur_read_link
    UR_HARD_LINK,        // another name for the earlier entry `target`
    UR_COPY              // the same contents as the earlier entry `target`
} URKind;

typedef struct {
    // Both are UTF-8 and only valid until the next call to ur_next.
    const char *path, *target;
    uint64_t size, packedSize;
    uint64_t dictionary; // memory needed to unpack it
    int64_t modified;    // seconds since 1970
    uint32_t mode;       // Unix mode, or 0 if the archive was made on Windows
    uint32_t checksum;
    URKind kind;
    bool isRar5, isEncrypted, hasSize, hasModified, hasChecksum;
    // Set on a piece of a file that started in an earlier part of a split archive.
    bool isContinuation;
} UREntry;

// Receives unpacked data. Return false to stop.
typedef bool (*URWrite)(void *context, const void *data, size_t size);

// Opens an archive. Later parts of a split one are found by name. With `listing`, entries can only
// be skipped, and a file in several parts is reported once for each. `memoryLimit` is in bytes.
// Different threads can each have an archive open, but one archive must stay on one thread.
URStatus ur_open(const char *path, const char *password, bool listing, uint64_t memoryLimit, URArchive **archive);
void ur_close(URArchive *archive);

bool ur_is_solid(const URArchive *archive);
bool ur_is_volume(const URArchive *archive);
bool ur_is_locked(const URArchive *archive);
bool ur_has_recovery_data(const URArchive *archive);
bool ur_hides_names(const URArchive *archive);
// UTF-8, or NULL if there is none.
const char *ur_comment(const URArchive *archive);
// The file name of the part that UR_PART_MISSING is about.
const char *ur_missing_part(const URArchive *archive);

// Moves to the next entry, which must then be skipped or read.
URStatus ur_next(URArchive *archive, UREntry *entry);
URStatus ur_skip(URArchive *archive);
// Unpacks the entry, checks it against its checksum and hands the data to `write`.
URStatus ur_read(URArchive *archive, URWrite write, void *context);
// Finds out where an old kind of link points. `scratch` is a path nothing is using.
// `target` is empty if the link isn't safe, and valid until the next call.
URStatus ur_read_link(URArchive *archive, const char *scratch, const char **target);

#ifdef __cplusplus
}
#endif
#endif
