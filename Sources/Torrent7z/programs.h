// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

// The BCJ2 filter as in 7-Zip 4.65 (CPP/7zip/Compress/Bcj2Coder.cpp by Igor Pavlov, GNU LGPL). It makes x86 programs
// easier to pack by moving the targets of calls and jumps to streams of their own, as absolute addresses.
#ifndef MACRAR_PROGRAMS_H
#define MACRAR_PROGRAMS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum { FILTER_ROOM = 1 << 17, FILTER_BIG_FILE = 1 << 24 };

typedef struct {
    // Fills the buffer as far as it can and returns the size, 0 at the end, or -1 to stop.
    ptrdiff_t (*read)(void *context, uint8_t *buffer, size_t size);
    void *context;
    const uint64_t *sizes;                // of the files that make up the input
    FILE *calls, *jumps, *choices;

    uint8_t input[FILTER_ROOM], output[FILTER_ROOM];
    size_t held, outputStart, outputEnd;
    uint64_t position, fileStart, fileEnd, main;
    size_t file;
    uint8_t previous;
    bool isDone, hasFailed;
    // The range coder that stores which targets were moved
    uint16_t odds[256 + 2];
    uint64_t low;
    uint32_t range, waiting;
    uint8_t cache;
} ProgramFilter;

static void filterShift(ProgramFilter *f)
{
    if ((uint32_t)f->low < 0xFF000000u || f->low >> 32) {
        uint8_t byte = f->cache;
        do {
            putc_unlocked((uint8_t)(byte + (uint8_t)(f->low >> 32)), f->choices);
            byte = 0xFF;
        } while (--f->waiting);
        f->cache = (uint8_t)(f->low >> 24);
    }
    f->waiting++;
    f->low = (uint32_t)f->low << 8;
}

static void filterChoose(ProgramFilter *f, uint8_t byte, bool moved)
{
    uint16_t *odds = &f->odds[byte == 0xE8 ? f->previous : byte == 0xE9 ? 256 : 257];
    uint32_t bound = (f->range >> 11) * *odds;
    if (moved) {
        f->low += bound;
        f->range -= bound;
        *odds -= *odds >> 5;
    } else {
        f->range = bound;
        *odds += (2048 - *odds) >> 5;
    }
    if (f->range < 1 << 24) {
        f->range <<= 8;
        filterShift(f);
    }
}

static void filterStart(ProgramFilter *f)
{
    f->held = f->outputStart = f->outputEnd = 0;
    f->position = f->fileStart = f->fileEnd = f->main = 0;
    f->file = 0;
    f->previous = 0;
    f->isDone = f->hasFailed = false;
    for (int i = 0; i < 256 + 2; i++) f->odds[i] = 1024;
    f->low = 0;
    f->range = 0xFFFFFFFF;
    f->waiting = 1;
    f->cache = 0;
}

static bool filterIsJump(uint8_t previous, uint8_t byte)
{
    return (byte & 0xFE) == 0xE8 || (previous == 0x0F && (byte & 0xF0) == 0x80);
}

// Whether the four bytes after `at` look like the distance to somewhere in the same file.
static bool filterIsTarget(ProgramFilter *f, uint64_t at, uint32_t distance)
{
    // A file's first byte still counts as part of the file before it, as in the original.
    while (f->fileEnd < at) {
        f->fileStart = f->fileEnd;
        f->fileEnd += f->sizes[f->file++];
    }
    if (f->fileEnd - f->fileStart > FILTER_BIG_FILE) return distance >> 24 == 0 || distance >> 24 == 0xFF;
    uint64_t target = at + 5 + (uint64_t)(int64_t)(int32_t)distance;
    return target >= f->fileStart && target < f->fileEnd;
}

// Makes the next piece of the main stream in `output`.
static void filterStep(ProgramFilter *f)
{
    size_t end = f->held, made = 0, at = 0;
    while (end < FILTER_ROOM) {
        ptrdiff_t count = f->read(f->context, f->input + end, FILTER_ROOM - end);
        if (count < 0) { f->hasFailed = true; return; }
        if (count == 0) break;
        end += (size_t)count;
    }
    if (end < 5) {
        for (; at < end; at++) {
            uint8_t byte = f->input[at];
            f->output[made++] = byte;
            if (filterIsJump(f->previous, byte)) filterChoose(f, byte, false);
            f->previous = byte;
        }
        for (int i = 0; i < 5; i++) filterShift(f);
        f->isDone = true;
    } else {
        while (at <= end - 5) {
            uint8_t byte = f->input[at];
            f->output[made++] = byte;
            if (!filterIsJump(f->previous, byte)) {
                f->previous = byte;
                at++;
                continue;
            }
            const uint8_t *next = f->input + at + 1;
            uint32_t distance = next[0] | (uint32_t)next[1] << 8 | (uint32_t)next[2] << 16 | (uint32_t)next[3] << 24;
            bool moves = filterIsTarget(f, f->position + at, distance);
            filterChoose(f, byte, moves);
            if (moves) {
                uint32_t target = (uint32_t)(f->position + at + 5) + distance;
                FILE *stream = byte == 0xE8 ? f->calls : f->jumps;
                for (int shift = 24; shift >= 0; shift -= 8) putc_unlocked((uint8_t)(target >> shift), stream);
                f->previous = next[3];
                at += 5;
            } else {
                f->previous = byte;
                at++;
            }
        }
        f->position += at;
        f->held = end - at;
        memmove(f->input, f->input + at, f->held);
    }
    f->outputStart = 0;
    f->outputEnd = made;
    f->main += made;
}

// Reads from the main stream. Returns 0 at the end, or -1 to stop.
static ptrdiff_t filterRead(ProgramFilter *f, uint8_t *buffer, size_t size)
{
    while (f->outputStart == f->outputEnd) {
        if (f->hasFailed) return -1;
        if (f->isDone) return 0;
        filterStep(f);
    }
    size_t count = f->outputEnd - f->outputStart;
    if (count > size) count = size;
    memcpy(buffer, f->output + f->outputStart, count);
    f->outputStart += count;
    return (ptrdiff_t)count;
}

#endif
