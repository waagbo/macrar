// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later
// with an additional permission under section 7: see UNRAR-EXCEPTION.txt

// See include/UnRAR.h for what this does and for the UnRAR licence notice.
#include "unrar/rar.hpp"
#include "unrar/dll.hpp"
#include "include/UnRAR.h"

#include <mutex>
#include <string>
#include <unistd.h>
#include <vector>

// UnRAR keeps its error state in one global object, so two archives open at once would get each
// other's errors. Package.swift defines `ErrHandler` as a call to this, which gives each thread its own.
ErrorHandler *unrarErrors() {
    thread_local ErrorHandler errors;
    return &errors;
}

struct URArchive {
    HANDLE handle = nullptr;
    std::wstring password, currentPart;
    uint64_t memoryLimit = 0;
    unsigned flags = 0;
    bool hasEntry = false;
    std::string comment, missingPart, path, target;
    std::vector<wchar_t> pathBuffer = std::vector<wchar_t>(0x10000), targetBuffer = std::vector<wchar_t>(0x10000);

    URWrite write = nullptr;
    void *context = nullptr;
    bool stopped = false;

    ~URArchive() {
        if (handle) RARCloseArchive(handle);
        if (!password.empty()) cleandata(&password[0], password.size() * sizeof(wchar_t));
    }
};

namespace {

std::string utf8(const wchar_t *text) {
    std::string result;
    WideToUtf(std::wstring(text), result);
    return result;
}

// UnRAR first assumes that parts are numbered as in "x.part2.rar", and names the missing one that way
// even in sets such as "x.rar", "x.r00", "x.r01".
std::string missingPart(const std::wstring &current, const wchar_t *guess) {
    std::wstring name = PointToName(current);
    size_t number = name.rfind(L".part");
    if (number != std::wstring::npos && IsDigit(name[number + 5])) return utf8(PointToName(guess));
    NextVolumeName(name, true);
    return utf8(name.c_str());
}

int CALLBACK callback(UINT message, LPARAM user, LPARAM first, LPARAM second) {
    URArchive *archive = (URArchive *)user;
    switch (message) {
    case UCM_NEEDPASSWORDW: {
        if (archive->password.empty()) return -1;
        wcsncpyz((wchar_t *)first, archive->password.c_str(), (size_t)second);
        return 1;
    }
    case UCM_CHANGEVOLUMEW:
        if (second != RAR_VOL_ASK) {
            archive->currentPart = (const wchar_t *)first;
            return 1;
        }
        archive->missingPart = missingPart(archive->currentPart, (const wchar_t *)first);
        return -1;
    case UCM_CHANGEVOLUME:
        return second == RAR_VOL_ASK ? -1 : 1;
    case UCM_LARGEDICT: // in kilobytes
        return (uint64_t)first <= archive->memoryLimit / 1024 ? 1 : -1;
    case UCM_PROCESSDATA:
        if (archive->write && !archive->write(archive->context, (const void *)first, (size_t)second)) {
            archive->stopped = true;
            return -1;
        }
        return 1;
    default:
        return -1;
    }
}

URStatus convert(int code, const URArchive &archive) {
    if (archive.stopped) return UR_STOPPED;
    switch (code) {
    case ERAR_SUCCESS: return UR_SUCCESS;
    case ERAR_END_ARCHIVE: return UR_END;
    case ERAR_NO_MEMORY: return UR_NO_MEMORY;
    case ERAR_MISSING_PASSWORD: return UR_PASSWORD_REQUIRED;
    case ERAR_BAD_PASSWORD: return UR_WRONG_PASSWORD;
    case ERAR_BAD_DATA: case ERAR_BAD_ARCHIVE: return UR_DAMAGED;
    case ERAR_UNKNOWN_FORMAT: return UR_UNSUPPORTED;
    case ERAR_LARGE_DICT: return UR_TOO_LARGE;
    case ERAR_EOPEN: return archive.missingPart.empty() ? UR_DISK_ERROR : UR_PART_MISSING;
    case ERAR_EREAD: case ERAR_EWRITE: case ERAR_ECREATE: return UR_DISK_ERROR;
    default: return UR_FAILED;
    }
}

// Runs one call into UnRAR. Errors stay set until they are cleared, so start without any.
template <class Work> URStatus guarded(const URArchive &archive, Work work) {
    try {
        ErrHandler.Clean();
        return convert(work(), archive);
    } catch (const std::bad_alloc &) {
        return UR_NO_MEMORY;
    } catch (...) {
        return UR_DAMAGED;
    }
}

URKind kind(const RARHeaderDataEx &header) {
    switch (header.RedirType) {
    case FSREDIR_UNIXSYMLINK: return header.UnpVer < VER_PACK5 ? UR_OLD_SYMLINK : UR_SYMLINK;
    case FSREDIR_WINSYMLINK: case FSREDIR_JUNCTION: return UR_SYMLINK;
    case FSREDIR_HARDLINK: return UR_HARD_LINK;
    case FSREDIR_FILECOPY: return UR_COPY;
    default: return header.Flags & RHDF_DIRECTORY ? UR_FOLDER : UR_FILE;
    }
}

} // namespace

URStatus ur_open(const char *path, const char *password, bool listing, uint64_t memoryLimit, URArchive **result) {
    // Its AES tables are filled in by whoever comes first, with nothing to stop two from trying.
    static std::once_flag once;
    std::call_once(once, [] { Rijndael tables; });

    *result = nullptr;
    URArchive *archive = nullptr;
    try {
        archive = new URArchive;
        archive->memoryLimit = memoryLimit;
        if (password) CharToWide(std::string(password), archive->password);
        CharToWide(std::string(path), archive->currentPart);
    } catch (...) {
        delete archive;
        return UR_NO_MEMORY;
    }

    RAROpenArchiveDataEx data = {};
    URStatus status = guarded(*archive, [&] {
        std::vector<wchar_t> comment(0x40000);
        data.ArcName = (char *)path;
        data.OpenMode = listing ? RAR_OM_LIST_INCSPLIT : RAR_OM_EXTRACT;
        data.CmtBufW = comment.data();
        data.CmtBufSize = (unsigned)comment.size();
        data.Callback = callback;
        data.UserData = (LPARAM)archive;
        archive->handle = RAROpenArchiveEx(&data);
        archive->flags = data.Flags;
        if (archive->handle && data.CmtSize > 1) archive->comment = utf8(comment.data());
        return archive->handle ? ERAR_SUCCESS : (int)data.OpenResult;
    });
    if (status != UR_SUCCESS) {
        if (data.OpenResult == ERAR_BAD_ARCHIVE) status = UR_NOT_ARCHIVE;
        delete archive;
        return status;
    }
    *result = archive;
    return UR_SUCCESS;
}

void ur_close(URArchive *archive) { delete archive; }

bool ur_is_solid(const URArchive *archive) { return archive->flags & ROADF_SOLID; }
bool ur_is_volume(const URArchive *archive) { return archive->flags & ROADF_VOLUME; }
bool ur_is_locked(const URArchive *archive) { return archive->flags & ROADF_LOCK; }
bool ur_has_recovery_data(const URArchive *archive) { return archive->flags & ROADF_RECOVERY; }
bool ur_hides_names(const URArchive *archive) { return archive->flags & ROADF_ENCHEADERS; }
const char *ur_comment(const URArchive *archive) { return archive->comment.empty() ? nullptr : archive->comment.c_str(); }
const char *ur_missing_part(const URArchive *archive) { return archive->missingPart.c_str(); }

URStatus ur_next(URArchive *archive, UREntry *entry) {
    RARHeaderDataEx header = {};
    URStatus status = guarded(*archive, [&] {
        header.FileNameEx = archive->pathBuffer.data();
        header.FileNameExSize = (unsigned)archive->pathBuffer.size();
        header.RedirName = archive->targetBuffer.data();
        header.RedirNameSize = (unsigned)archive->targetBuffer.size();
        archive->targetBuffer[0] = 0;
        int code = RARReadHeaderEx(archive->handle, &header);
        if (code == ERAR_SUCCESS) {
            archive->path = utf8(archive->pathBuffer.data());
            archive->target = utf8(archive->targetBuffer.data());
        }
        return code;
    });
    // Reaching the end counts as success even if it came too soon.
    if (status == UR_END && ErrHandler.GetErrorCode() == RARX_WARNING) return UR_CUT_SHORT;
    if (status == UR_END && ErrHandler.GetErrorCode() != RARX_SUCCESS) status = UR_DAMAGED;
    // With hidden names, the wrong password shows up as a file list that makes no sense.
    if (status == UR_DAMAGED && ur_hides_names(archive) && !archive->hasEntry) return UR_WRONG_PASSWORD;
    if (status != UR_SUCCESS) return status;
    archive->hasEntry = true;

    *entry = {};
    entry->kind = kind(header);
    if (header.RedirType == FSREDIR_WINSYMLINK || header.RedirType == FSREDIR_JUNCTION) {
        for (char &c : archive->target) if (c == '\\') c = '/';
    }
    entry->path = archive->path.c_str();
    entry->target = archive->target.c_str();
    entry->size = (uint64_t)header.UnpSizeHigh << 32 | header.UnpSize;
    entry->hasSize = entry->size != (uint64_t)INT64NDF;
    entry->packedSize = (uint64_t)header.PackSizeHigh << 32 | header.PackSize;
    entry->dictionary = (uint64_t)header.DictSize * 1024;
    // Windows counts in units of 100 ns since 1601.
    uint64_t modified = (uint64_t)header.MtimeHigh << 32 | header.MtimeLow;
    entry->hasModified = modified != 0;
    entry->modified = (int64_t)(modified / 10000000) - 11644473600;
    entry->mode = header.HostOS == HOST_UNIX ? header.FileAttr : 0;
    entry->isRar5 = header.UnpVer >= VER_PACK5;
    entry->isEncrypted = header.Flags & RHDF_ENCRYPTED;
    // RAR 5 scrambles the checksums of encrypted files, which would otherwise be there for anyone to see.
    bool isScrambled = entry->isRar5 && entry->isEncrypted && !ur_hides_names(archive);
    bool hasContents = entry->kind == UR_FILE || entry->kind == UR_OLD_SYMLINK;
    entry->hasChecksum = header.HashType == RAR_HASH_CRC32 && hasContents && !isScrambled;
    entry->checksum = header.FileCRC;
    entry->isContinuation = header.Flags & RHDF_SPLITBEFORE;
    return UR_SUCCESS;
}

URStatus ur_skip(URArchive *archive) {
    return guarded(*archive, [&] { return RARProcessFileW(archive->handle, RAR_SKIP, nullptr, nullptr); });
}

URStatus ur_read(URArchive *archive, URWrite write, void *context) {
    archive->write = write;
    archive->context = context;
    URStatus status = guarded(*archive, [&] { return RARProcessFileW(archive->handle, RAR_TEST, nullptr, nullptr); });
    archive->write = nullptr;
    return status;
}

URStatus ur_read_link(URArchive *archive, const char *scratch, const char **target) {
    archive->target.clear();
    URStatus status = guarded(*archive, [&] {
        std::wstring name;
        CharToWide(std::string(scratch), name);
        return RARProcessFileW(archive->handle, RAR_EXTRACT, nullptr, &name[0]);
    });
    char buffer[4096];
    ssize_t length = readlink(scratch, buffer, sizeof(buffer));
    if (length > 0) archive->target.assign(buffer, (size_t)length);
    unlink(scratch);
    *target = archive->target.c_str();
    // UnRAR reports a link it won't make as a problem of an unknown kind.
    return status == UR_FAILED && length <= 0 ? UR_SUCCESS : status;
}
