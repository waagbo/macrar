// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

#include "names.h"
// The original encoder, compiled as part of this file so names.h reaches all of it.
#include "lzma465/LzmaEnc.c"
#include "lzma465/LzFind.c"
#include "lzma465/LzFindMt.c"

#include "include/Torrent7z.h"
#include "programs.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <zlib.h>

static void *allocate(void *context, size_t size) { return size ? malloc(size) : NULL; }
static void release(void *context, void *address) { free(address); }
static ISzAlloc memory = { allocate, release };

struct T7Packer {
    CLzmaEncHandle encoders[T7_CHOICES];
    ProgramFilter *filter;  // or NULL
};

// MARK: Reading the files

typedef struct {
    ISeqInStream stream;  // has to come first
    T7File *files;
    size_t count, current;
    uint64_t done;        // of the current file
    int descriptor;
    ProgramFilter *filter;
    T7Status status;
    int error;
} Input;

static ptrdiff_t stopReading(Input *input, T7Status status)
{
    input->error = errno;
    input->status = status;
    return -1;
}

// Reads the files as if they were one. Returns 0 after the last, or -1 if something is wrong.
static ptrdiff_t readFiles(void *context, uint8_t *buffer, size_t size)
{
    Input *input = context;
    if (input->status != T7_SUCCESS) return -1;
    while (size > 0 && input->current < input->count) {
        T7File *file = &input->files[input->current];
        if (input->descriptor < 0) {
            input->descriptor = open(file->path, O_RDONLY | O_CLOEXEC);
            if (input->descriptor < 0) return stopReading(input, T7_DISK_ERROR);
            input->done = 0;
            file->checksum = 0;
        }
        // One more byte than expected would show that the file has grown.
        uint8_t extra;
        uint64_t left = file->size - input->done;
        size_t wanted = size < left ? size : (size_t)left;
        if (wanted > 1 << 20) wanted = 1 << 20;
        ssize_t count = left ? read(input->descriptor, buffer, wanted) : read(input->descriptor, &extra, 1);
        if (count < 0) {
            if (errno == EINTR) continue;
            return stopReading(input, T7_DISK_ERROR);
        }
        if ((count == 0) != (left == 0)) return stopReading(input, T7_CHANGED);
        if (left == 0) {
            close(input->descriptor);
            input->descriptor = -1;
            input->current++;
            continue;
        }
        file->checksum = (uint32_t)crc32(file->checksum, buffer, (uInt)count);
        input->done += (uint64_t)count;
        return count;
    }
    return 0;
}

static SRes readMain(void *context, void *buffer, size_t *size)
{
    Input *input = context;
    ptrdiff_t count = input->filter ? filterRead(input->filter, buffer, *size) : readFiles(input, buffer, *size);
    *size = count > 0 ? (size_t)count : 0;
    return count < 0 ? SZ_ERROR_READ : SZ_OK;
}

typedef struct {
    ISeqInStream stream;  // has to come first
    FILE *file;
} SideInput;

static SRes readSide(void *context, void *buffer, size_t *size)
{
    FILE *file = ((SideInput *)context)->file;
    *size = fread(buffer, 1, *size, file);
    return ferror(file) ? SZ_ERROR_READ : SZ_OK;
}

// MARK: Writing

typedef struct {
    ISeqOutStream stream;  // has to come first
    int descriptor;
    uint64_t size;
    int error;
} Output;

static size_t writeOutput(void *context, const void *data, size_t size)
{
    Output *output = context;
    size_t done = 0;
    while (done < size) {
        ssize_t count = write(output->descriptor, (const uint8_t *)data + done, size - done);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { output->error = errno; return done; }
        done += (size_t)count;
    }
    output->size += size;
    return size;
}

typedef struct {
    ICompressProgress base;  // has to come first
    T7Progress progress;
    uint64_t before;
} Reporter;

static SRes report(void *context, UInt64 read, UInt64 written)
{
    Reporter *reporter = context;
    return reporter->progress.report(reporter->progress.context, reporter->before + read) ? SZ_OK : SZ_ERROR_PROGRESS;
}

// MARK: Packing

void t7_close(T7Packer *packer)
{
    if (!packer) return;
    for (int i = 0; i < T7_CHOICES; i++)
        if (packer->encoders[i]) LzmaEnc_Destroy(packer->encoders[i], &memory, &memory);
    free(packer->filter);
    free(packer);
}

T7Packer *t7_open(uint32_t dictionary, uint32_t sideDictionary)
{
    T7Packer *packer = calloc(1, sizeof(T7Packer));
    if (!packer) return NULL;
    if (sideDictionary && !(packer->filter = malloc(sizeof(ProgramFilter)))) { t7_close(packer); return NULL; }
    for (int i = 0; i < (sideDictionary ? T7_CHOICES : 1); i++) {
        CLzmaEncProps options;
        LzmaEncProps_Init(&options);
        options.algo = 1;
        options.btMode = 1;
        if (i == T7_MAIN) {
            options.dictSize = dictionary;
            options.numHashBytes = 4;
            options.fb = 128;
            options.mc = 80;
            options.lc = 4;
            options.lp = 0;
            options.pb = 2;
        } else {
            options.dictSize = sideDictionary;
            options.numHashBytes = 2;
            options.fb = 64;
        }
        // The encoder finds other matches with two threads than with one.
        options.numThreads = 2;
        packer->encoders[i] = LzmaEnc_Create(&memory);
        if (!packer->encoders[i] || LzmaEnc_SetProps(packer->encoders[i], &options) != SZ_OK) { t7_close(packer); return NULL; }
    }
    return packer;
}

static T7Status encode(T7Packer *packer, int which, ISeqInStream *input, Output *output, Reporter *reporter, T7Block *block)
{
    SizeT size = 5;
    uint64_t before = output->size;
    SRes result = LzmaEnc_WriteProperties(packer->encoders[which], block->properties[which], &size);
    if (result == SZ_OK)
        result = LzmaEnc_Encode(packer->encoders[which], &output->stream, input, &reporter->base, &memory, &memory);
    block->packed[which] = output->size - before;
    if (output->error) { errno = output->error; return T7_DISK_ERROR; }
    switch (result) {
        case SZ_OK: return T7_SUCCESS;
        case SZ_ERROR_PROGRESS: return T7_STOPPED;
        case SZ_ERROR_MEM: return T7_NO_MEMORY;
        default: return T7_FAILED;
    }
}

// The original keeps these in memory or in temporary files until the main stream is done.
static T7Status copyChoices(FILE *file, Output *output)
{
    uint8_t buffer[1 << 16];
    size_t count;
    rewind(file);
    while ((count = fread(buffer, 1, sizeof buffer, file)) > 0)
        if (writeOutput(output, buffer, count) != count) { errno = output->error; return T7_DISK_ERROR; }
    return ferror(file) ? T7_DISK_ERROR : T7_SUCCESS;
}

T7Status t7_pack(T7Packer *packer, T7File *files, size_t count, int descriptor, T7Progress progress, T7Block *block, size_t *failed)
{
    ProgramFilter *filter = packer->filter;
    Input input = { { readMain }, files, count, 0, 0, -1, filter, T7_SUCCESS, 0 };
    Output output = { { writeOutput }, descriptor, 0, 0 };
    Reporter reporter = { { report }, progress, 0 };
    FILE *sides[T7_STREAMS] = { NULL };
    uint64_t *sizes = NULL;
    T7Status status = T7_SUCCESS;
    memset(block, 0, sizeof *block);

    if (filter) {
        if (!(sizes = malloc(count * sizeof *sizes))) status = T7_NO_MEMORY;
        else for (size_t i = 0; i < count; i++) sizes[i] = files[i].size;
        for (int i = T7_CALLS; i <= T7_CHOICES && status == T7_SUCCESS; i++)
            if (!(sides[i] = tmpfile())) status = T7_DISK_ERROR;
        filter->read = readFiles;
        filter->context = &input;
        filter->sizes = sizes;
        filter->calls = sides[T7_CALLS];
        filter->jumps = sides[T7_JUMPS];
        filter->choices = sides[T7_CHOICES];
        filterStart(filter);
    }

    if (status == T7_SUCCESS) status = encode(packer, T7_MAIN, &input.stream, &output, &reporter, block);
    if (input.descriptor >= 0) close(input.descriptor);
    if (input.status != T7_SUCCESS && status != T7_STOPPED) {
        status = input.status;
        *failed = input.current;
        errno = input.error;
    }
    for (size_t i = 0; i < count; i++) block->unpacked[T7_MAIN] += files[i].size;

    if (filter && status == T7_SUCCESS) {
        reporter.before = filter->main;
        block->unpacked[T7_MAIN] = filter->main;
        for (int i = T7_CALLS; i <= T7_CHOICES && status == T7_SUCCESS; i++)
            if (fflush(sides[i]) || ferror(sides[i])) status = T7_DISK_ERROR;
        if (status == T7_SUCCESS) {
            status = copyChoices(sides[T7_CHOICES], &output);
            block->packed[T7_CHOICES] = output.size - block->packed[T7_MAIN];
        }
        for (int i = T7_CALLS; i <= T7_JUMPS && status == T7_SUCCESS; i++) {
            block->unpacked[i] = (uint64_t)ftello(sides[i]);
            rewind(sides[i]);
            SideInput side = { { readSide }, sides[i] };
            status = encode(packer, i, &side.stream, &output, &reporter, block);
            reporter.before += block->unpacked[i];
        }
    }
    int error = errno;
    for (int i = 0; i < T7_STREAMS; i++) if (sides[i]) fclose(sides[i]);
    free(sizes);
    errno = error;
    return status;
}

T7Status t7_pack_header(const void *data, size_t size, uint32_t dictionary,
                        uint8_t **packed, size_t *packedSize, uint8_t properties[5])
{
    CLzmaEncProps options;
    LzmaEncProps_Init(&options);
    options.dictSize = dictionary;
    options.algo = 1;
    options.btMode = 1;
    options.numHashBytes = 2;
    options.fb = 273;
    options.numThreads = 1;
    SizeT propertySize = 5;
    // Data that can't be packed grows by about one percent.
    SizeT room = size + size / 8 + 1024;
    *packed = malloc(room);
    CLzmaEncHandle encoder = LzmaEnc_Create(&memory);
    SRes result = *packed && encoder ? LzmaEnc_SetProps(encoder, &options) : SZ_ERROR_MEM;
    if (result == SZ_OK) result = LzmaEnc_WriteProperties(encoder, properties, &propertySize);
    if (result == SZ_OK) result = LzmaEnc_MemEncode(encoder, *packed, &room, data, size, 0, NULL, &memory, &memory);
    if (encoder) LzmaEnc_Destroy(encoder, &memory, &memory);
    *packedSize = room;
    if (result == SZ_OK) return T7_SUCCESS;
    free(*packed);
    *packed = NULL;
    return result == SZ_ERROR_MEM ? T7_NO_MEMORY : T7_FAILED;
}
