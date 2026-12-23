// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

// Packs data the way Torrent7z does, with the LZMA encoder from 7-Zip 4.65 in ../lzma465. Newer encoders
// make other bytes from the same data. ArchiveKit's Torrent7z.swift puts the archive together.
#ifndef MACRAR_TORRENT7Z_H
#define MACRAR_TORRENT7Z_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    T7_SUCCESS,
    T7_STOPPED,     // the progress callback asked to stop
    T7_DISK_ERROR,  // see errno
    T7_CHANGED,     // a file doesn't have the size it had
    T7_NO_MEMORY,
    T7_FAILED
} T7Status;

typedef struct {
    const char *path;
    uint64_t size;
    uint32_t checksum;  // set by t7_pack
} T7File;

// The streams of a packed block. Without the program filter there is only the main one.
enum { T7_MAIN, T7_CALLS, T7_JUMPS, T7_CHOICES, T7_STREAMS };

typedef struct {
    uint64_t packed[T7_STREAMS];
    uint64_t unpacked[T7_CHOICES];            // before LZMA. T7_CHOICES isn't packed with it.
    uint8_t properties[T7_CHOICES][5];
} T7Block;

typedef struct {
    void *context;
    // How far the block has come, in bytes of input. Return false to stop.
    bool (*report)(void *context, uint64_t done);
} T7Progress;

// Packs blocks one after another with the same settings.
typedef struct T7Packer T7Packer;
// `sideDictionary` is for the streams of the program filter, or 0 to leave the filter out.
T7Packer *t7_open(uint32_t dictionary, uint32_t sideDictionary);
void t7_close(T7Packer *packer);
// Packs the files into one block and writes it to the descriptor `output`, in the order main, choices, calls, jumps.
// If a file can't be read, `failed` is its index.
T7Status t7_pack(T7Packer *packer, T7File *files, size_t count, int output, T7Progress progress, T7Block *block, size_t *failed);

// Packs the archive's list of files. Free `packed` afterwards.
T7Status t7_pack_header(const void *data, size_t size, uint32_t dictionary,
                        uint8_t **packed, size_t *packedSize, uint8_t properties[5]);

#ifdef __cplusplus
}
#endif
#endif
