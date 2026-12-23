// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

// Connects SevenZip.h to 7-Zip's own Zstandard decoder.

#include "7zip/C/Precomp.h"

#include <stdlib.h>

#include "7zip/C/Alloc.h"
#include "7zip/C/ZstdDec.h"
#include "include/SevenZip.h"

struct SZZstd {
    CZstdDecHandle decoder;
    CZstdDecState state;
};

SZZstd *sz_zstd_open(void) {
    SZZstd *stream = calloc(1, sizeof(SZZstd));
    if (!stream) return NULL;
    stream->decoder = ZstdDec_Create(&g_AlignedAlloc, &g_BigAlloc);
    if (!stream->decoder) { free(stream); return NULL; }
    ZstdDecState_Clear(&stream->state);
    ZstdDec_Init(stream->decoder);
    return stream;
}

void sz_zstd_close(SZZstd *stream) {
    if (!stream) return;
    ZstdDec_Destroy(stream->decoder);
    free(stream);
}

static SZStatus status(const SZZstd *stream, SRes result) {
    switch (result) {
        case SZ_OK: return SZ_SUCCESS;
        case SZ_ERROR_MEM: return SZ_NO_MEMORY;
        case SZ_ERROR_UNSUPPORTED: return SZ_UNSUPPORTED;
        case SZ_ERROR_INPUT_EOF: return SZ_CUT_SHORT;
        case SZ_ERROR_NO_ARCHIVE: return SZ_NOT_ARCHIVE;
        // Without its dictionary, a file looks damaged.
        default: return stream->state.info.dictionaryId ? SZ_UNSUPPORTED : SZ_DAMAGED;
    }
}

SZStatus sz_zstd_decode(SZZstd *stream, const void *input, size_t size, size_t *used,
                        const void **output, size_t *outputSize, bool *wantsInput) {
    CZstdDecState *state = &stream->state;
    state->inBuf = input;
    state->inPos = 0;
    state->inLim = size;
    const SRes result = ZstdDec_Decode(stream->decoder, state);
    *used = state->inPos;
    *output = state->win + state->wrPos;
    *outputSize = state->winPos - state->wrPos;
    state->wrPos = state->winPos; // the caller takes all of it
    *wantsInput = state->inPos == size && ZstdDecState_DOES_NEED_MORE_INPUT_OR_FINISHED_FRAME(state);
    return status(stream, result);
}

SZStatus sz_zstd_finish(const SZZstd *stream) {
    CZstdDecResInfo info;
    ZstdDec_GetResInfo(stream->decoder, &stream->state, SZ_OK, &info);
    if (info.decode_SRes != SZ_OK) return status(stream, info.decode_SRes);
    return info.is_NonFinishedFrame || info.extraSize ? SZ_CUT_SHORT : SZ_SUCCESS;
}
