// SPDX-FileCopyrightText: 2026 Vidar Waagbø
// SPDX-License-Identifier: GPL-3.0-or-later

// Connects SevenZip.h to 7-Zip's own classes. The code in 7zip/ is unmodified.

#include "7zip/CPP/Common/Common.h"
#include "7zip/CPP/Common/MyWindows.h"
#include "7zip/CPP/Common/MyInitGuid.h"

#include "7zip/CPP/Common/MyCom.h"
#include "7zip/CPP/Common/UTFConvert.h"
#include "7zip/CPP/Windows/PropVariant.h"
#include "7zip/CPP/Windows/TimeUtils.h"
#include "7zip/CPP/7zip/Archive/IArchive.h"
#include "7zip/CPP/7zip/Common/FileStreams.h"
#include "7zip/CPP/7zip/Common/StreamObjects.h"
#include "7zip/CPP/7zip/ICoder.h" // defines the IDs the engine's own files refer to
#include "7zip/CPP/7zip/IPassword.h"
#include "7zip/CPP/7zip/PropID.h"

#include <atomic>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

#include "include/SevenZip.h"

using NWindows::NCOM::CPropVariant;

STDAPI CreateArchiver(const GUID *clsid, const GUID *iid, void **outObject);

Z7_DEFINE_GUID(CLSID_CArchiveHandler, k_7zip_GUID_Data1, k_7zip_GUID_Data2, k_7zip_GUID_Data3_Common,
               0x10, 0x00, 0x00, 0x01, 0x10, 0x00, 0x00, 0x00);
// 7-Zip's class IDs differ only in the byte that names the format. 7z is number 7.
Z7_DEFINE_GUID(CLSID_Format7z, k_7zip_GUID_Data1, k_7zip_GUID_Data2, k_7zip_GUID_Data3_Common,
               0x10, 0x00, 0x00, 0x01, 0x10, 0x07, 0x00, 0x00);

static UString wide(const char *utf8)
{
    UString result;
    ConvertUTF8ToUnicode(AString(utf8), result);
    return result;
}

// MARK: Streams

/// The parts of a split archive, read as one file.
Z7_CLASS_IMP_COM_1(CVolumesInStream, IInStream)
    Z7_IFACE_COM7_IMP(ISequentialInStream)

    struct Part { int fd; UInt64 start, size; };
    std::vector<Part> _parts;
    UInt64 _total, _position;
public:
    CVolumesInStream(): _total(0), _position(0) {}
    ~CVolumesInStream() { for (const Part &part : _parts) ::close(part.fd); }

    bool Add(const char *path)
    {
        const int fd = ::open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return false;
        struct stat info;
        if (::fstat(fd, &info) != 0 || !S_ISREG(info.st_mode)) { ::close(fd); return false; }
        _parts.push_back({ fd, _total, (UInt64)info.st_size });
        _total += (UInt64)info.st_size;
        return true;
    }
};

Z7_COM7F_IMF(CVolumesInStream::Read(void *data, UInt32 size, UInt32 *processedSize))
{
    if (processedSize) *processedSize = 0;
    if (size == 0) return S_OK;
    for (const Part &part : _parts) {
        if (_position < part.start || _position >= part.start + part.size) continue;
        const UInt64 offset = _position - part.start;
        const UInt64 left = part.size - offset;
        ssize_t count;
        do count = ::pread(part.fd, data, left < size ? (size_t)left : size, (off_t)offset);
        while (count < 0 && errno == EINTR);
        if (count < 0) return E_FAIL;
        _position += (UInt64)count;
        if (processedSize) *processedSize = (UInt32)count;
        return S_OK;
    }
    return S_OK; // past the end
}

Z7_COM7F_IMF(CVolumesInStream::Seek(Int64 offset, UInt32 seekOrigin, UInt64 *newPosition))
{
    switch (seekOrigin) {
        case STREAM_SEEK_SET: break;
        case STREAM_SEEK_CUR: offset += (Int64)_position; break;
        case STREAM_SEEK_END: offset += (Int64)_total; break;
        default: return STG_E_INVALIDFUNCTION;
    }
    if (offset < 0) return HRESULT_WIN32_ERROR_NEGATIVE_SEEK;
    _position = (UInt64)offset;
    if (newPosition) *newPosition = _position;
    return S_OK;
}

/// Writes to a file the caller opened and will close.
Z7_CLASS_IMP_COM_1(CDescriptorOutStream, ISequentialOutStream)
    int _fd;
    int &_error;
public:
    CDescriptorOutStream(int fd, int &error): _fd(fd), _error(error) {}
};

Z7_COM7F_IMF(CDescriptorOutStream::Write(const void *data, UInt32 size, UInt32 *processedSize))
{
    if (processedSize) *processedSize = 0;
    while (size > 0) {
        const ssize_t count = ::write(_fd, data, size);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { _error = count < 0 ? errno : EIO; return E_FAIL; }
        data = (const Byte *)data + count;
        size -= (UInt32)count;
        if (processedSize) *processedSize += (UInt32)count;
    }
    return S_OK;
}

// MARK: Opening

class COpenCallback Z7_final:
    public IArchiveOpenCallback, public ICryptoGetTextPassword, public CMyUnknownImp
{
    Z7_IFACES_IMP_UNK_2(IArchiveOpenCallback, ICryptoGetTextPassword)
public:
    UString Password;
    bool HasPassword = false, WasAsked = false;
};

Z7_COM7F_IMF(COpenCallback::SetTotal(const UInt64 *, const UInt64 *)) { return S_OK; }
Z7_COM7F_IMF(COpenCallback::SetCompleted(const UInt64 *, const UInt64 *)) { return S_OK; }
Z7_COM7F_IMF(COpenCallback::CryptoGetTextPassword(BSTR *password))
{
    WasAsked = true;
    return HasPassword ? StringToBstr(Password, password) : E_ABORT;
}

struct SZArchive {
    CMyComPtr<IInArchive> archive;
    UString password;
    bool hasPassword = false, hidesNames = false;
    AString path; // backs SZEntry.path
};

static UInt32 flags(IInArchive *archive)
{
    CPropVariant value;
    return archive->GetArchiveProperty(kpidErrorFlags, &value) == S_OK && value.vt == VT_UI4 ? value.ulVal : 0;
}

SZStatus sz_open(const char *const *volumes, size_t count, const char *password, SZArchive **result)
{
    *result = NULL;
    try {
        CVolumesInStream *parts = new CVolumesInStream;
        CMyComPtr<IInStream> stream = parts;
        for (size_t i = 0; i < count; i++)
            if (!parts->Add(volumes[i])) return SZ_DISK_ERROR;

        SZArchive opened;
        if (CreateArchiver(&CLSID_Format7z, &IID_IInArchive, (void **)&opened.archive) != S_OK) return SZ_FAILED;
        COpenCallback *callback = new COpenCallback;
        CMyComPtr<IArchiveOpenCallback> holder = callback;
        if (password) {
            callback->HasPassword = opened.hasPassword = true;
            callback->Password = opened.password = wide(password);
        }
        const UInt64 maxStart = 1 << 23; // room for a self-extractor in front
        const HRESULT code = opened.archive->Open(stream, &maxStart, callback);
        opened.hidesNames = callback->WasAsked;
        const UInt32 problems = flags(opened.archive);
        if (code != S_OK || problems != 0) {
            if (callback->WasAsked) return password ? SZ_WRONG_PASSWORD : SZ_PASSWORD_REQUIRED;
            if (code == E_OUTOFMEMORY) return SZ_NO_MEMORY;
            if (problems & kpv_ErrorFlags_IsNotArc) return SZ_NOT_ARCHIVE;
            if (problems & kpv_ErrorFlags_UnexpectedEnd) return SZ_CUT_SHORT;
            if (problems & kpv_ErrorFlags_UnsupportedFeature) return SZ_UNSUPPORTED;
            return SZ_DAMAGED;
        }
        *result = new SZArchive(opened);
        return SZ_SUCCESS;
    } catch (...) { return SZ_NO_MEMORY; }
}

void sz_close(SZArchive *archive)
{
    if (!archive) return;
    archive->password.Wipe_and_Empty();
    delete archive;
}

// MARK: Listing

uint32_t sz_count(SZArchive *archive)
{
    UInt32 count = 0;
    return archive->archive->GetNumberOfItems(&count) == S_OK ? count : 0;
}

static bool flag(IInArchive *archive, UInt32 index, PROPID id)
{
    CPropVariant value;
    return archive->GetProperty(index, id, &value) == S_OK && value.vt == VT_BOOL && value.boolVal != VARIANT_FALSE;
}

static bool archiveFlag(IInArchive *archive, PROPID id)
{
    CPropVariant value;
    return archive->GetArchiveProperty(id, &value) == S_OK && value.vt == VT_BOOL && value.boolVal != VARIANT_FALSE;
}

bool sz_entry(SZArchive *opened, uint32_t index, SZEntry *entry)
{
    IInArchive *archive = opened->archive;
    memset(entry, 0, sizeof(*entry));
    try {
        {
            CPropVariant value;
            if (archive->GetProperty(index, kpidPath, &value) != S_OK) return false;
            opened->path.Empty();
            if (value.vt == VT_BSTR) ConvertUnicodeToUTF8(UString(value.bstrVal), opened->path);
            entry->path = opened->path;
        }
        entry->isFolder = flag(archive, index, kpidIsDir);
        entry->isEncrypted = flag(archive, index, kpidEncrypted);
        { CPropVariant value; if (archive->GetProperty(index, kpidSize, &value) == S_OK && value.vt == VT_UI8) entry->size = value.uhVal.QuadPart; }
        { CPropVariant value; if (archive->GetProperty(index, kpidPackSize, &value) == S_OK && value.vt == VT_UI8) entry->packedSize = value.uhVal.QuadPart; }
        { CPropVariant value; if (archive->GetProperty(index, kpidAttrib, &value) == S_OK && value.vt == VT_UI4) { entry->hasAttributes = true; entry->attributes = value.ulVal; } }
        { CPropVariant value; if (archive->GetProperty(index, kpidCRC, &value) == S_OK && value.vt == VT_UI4) { entry->hasChecksum = true; entry->checksum = value.ulVal; } }
        { CPropVariant value; if (archive->GetProperty(index, kpidBlock, &value) == S_OK && value.vt == VT_UI4) { entry->hasBlock = true; entry->block = value.ulVal; } }
        {
            CPropVariant value;
            if (archive->GetProperty(index, kpidMTime, &value) == S_OK && value.vt == VT_FILETIME) {
                entry->hasModified = true;
                entry->modified = NWindows::NTime::FileTime_To_UnixTime64(value.filetime);
            }
        }
        return true;
    } catch (...) { return false; }
}

bool sz_is_solid(SZArchive *archive) { return archiveFlag(archive->archive, kpidSolid); }
bool sz_hides_names(SZArchive *archive) { return archive->hidesNames; }

bool sz_can_change(SZArchive *archive)
{
    CPropVariant offset; // set if there is a self-extractor in front
    archive->archive->GetArchiveProperty(kpidOffset, &offset);
    return offset.vt == VT_EMPTY && !archiveFlag(archive->archive, kpidReadOnly);
}

// MARK: Extracting

class CExtractCallback Z7_final:
    public IArchiveExtractCallback, public ICryptoGetTextPassword, public CMyUnknownImp
{
    Z7_IFACES_IMP_UNK_2(IArchiveExtractCallback, ICryptoGetTextPassword)
    Z7_IFACE_COM7_IMP(IProgress)

    SZArchive *_archive;
    const SZCallbacks &_calls;
    std::atomic<UInt64> _total;
    UInt32 _index = 0;
    Int32 _mode = 0;
    bool _isHandedOver = false, _hasDecrypted = false;
    CDynBufSeqOutStream *_captured = NULL;
    CMyComPtr<ISequentialOutStream> _stream;
public:
    std::atomic<bool> WasStopped;
    bool NeedsPassword = false;
    int WriteError = 0;
    SZStatus Problem = SZ_SUCCESS;
    Int64 Failed = -1;

    CExtractCallback(SZArchive *archive, const SZCallbacks &calls):
        _archive(archive), _calls(calls), _total(0), WasStopped(false) {}
};

Z7_COM7F_IMF(CExtractCallback::SetTotal(UInt64 total)) { _total = total; return S_OK; }

Z7_COM7F_IMF(CExtractCallback::SetCompleted(const UInt64 *done))
{
    if (_calls.progress(_calls.context, done ? *done : 0, _total)) return S_OK;
    WasStopped = true;
    return E_ABORT;
}

Z7_COM7F_IMF(CExtractCallback::GetStream(UInt32 index, ISequentialOutStream **outStream, Int32 askMode))
{
    *outStream = NULL;
    _stream.Release();
    _captured = NULL;
    _isHandedOver = false;
    _index = index;
    _mode = askMode;
    if (askMode != NArchive::NExtract::NAskMode::kExtract) return S_OK;

    const int target = _calls.open(_calls.context, index);
    if (target == SZ_STOP) { WasStopped = true; return E_ABORT; }
    if (target == SZ_SKIP) return S_OK;
    _isHandedOver = true;
    if (target == SZ_CAPTURE) {
        _captured = new CDynBufSeqOutStream;
        _stream = _captured;
    } else {
        _stream = new CDescriptorOutStream(target, WriteError);
    }
    CMyComPtr<ISequentialOutStream> result = _stream;
    *outStream = result.Detach();
    return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::PrepareOperation(Int32)) { return S_OK; }

Z7_COM7F_IMF(CExtractCallback::SetOperationResult(Int32 result))
{
    using namespace NArchive::NExtract;
    // Entries nobody asked for are only read to get to the next one in the same block.
    if (_mode == NAskMode::kSkip) return S_OK;
    const bool isEncrypted = flag(_archive->archive, _index, kpidEncrypted);
    if (result != NOperationResult::kOK) {
        Failed = _index;
        if (result == NOperationResult::kUnsupportedMethod) Problem = SZ_UNSUPPORTED;
        // A wrong password looks just like damage, unless something was already decrypted with it.
        else if (result == NOperationResult::kWrongPassword || (isEncrypted && !_hasDecrypted)) Problem = SZ_WRONG_PASSWORD;
        else Problem = result == NOperationResult::kUnexpectedEnd ? SZ_CUT_SHORT : SZ_DAMAGED;
        return E_ABORT;
    }
    if (isEncrypted) _hasDecrypted = true;
    if (!_isHandedOver) return S_OK;
    _isHandedOver = false;
    const bool goOn = _calls.finish(_calls.context, _index, _captured ? _captured->GetBuffer() : NULL,
                                    _captured ? _captured->GetSize() : 0);
    _stream.Release();
    _captured = NULL;
    if (goOn) return S_OK;
    WasStopped = true;
    return E_ABORT;
}

Z7_COM7F_IMF(CExtractCallback::CryptoGetTextPassword(BSTR *password))
{
    if (_archive->hasPassword) return StringToBstr(_archive->password, password);
    NeedsPassword = true;
    return E_ABORT;
}

SZStatus sz_extract(SZArchive *archive, const uint32_t *indices, uint32_t count, bool testOnly,
                    const SZCallbacks *callbacks, int64_t *failed)
{
    *failed = -1;
    try {
        CExtractCallback *callback = new CExtractCallback(archive, *callbacks);
        CMyComPtr<IArchiveExtractCallback> holder = callback;
        const HRESULT code = archive->archive->Extract(indices, indices ? count : (UInt32)(Int32)-1, testOnly, callback);
        *failed = callback->Failed;
        if (callback->NeedsPassword) return SZ_PASSWORD_REQUIRED;
        if (callback->WriteError) { errno = callback->WriteError; return SZ_DISK_ERROR; }
        if (callback->WasStopped) return SZ_STOPPED;
        if (callback->Problem != SZ_SUCCESS) return callback->Problem;
        if (code == E_OUTOFMEMORY) return SZ_NO_MEMORY;
        return code == S_OK ? SZ_SUCCESS : SZ_FAILED;
    } catch (...) { return SZ_NO_MEMORY; }
}

// MARK: Writing

class CWriteCallback Z7_final:
    public IArchiveUpdateCallback, public ICryptoGetTextPassword, public ICryptoGetTextPassword2,
    public CMyUnknownImp
{
    Z7_COM_UNKNOWN_IMP_3(IArchiveUpdateCallback, ICryptoGetTextPassword, ICryptoGetTextPassword2)
    Z7_IFACE_COM7_IMP(IProgress)
    Z7_IFACE_COM7_IMP(IArchiveUpdateCallback)
    Z7_IFACE_COM7_IMP(ICryptoGetTextPassword)
    Z7_IFACE_COM7_IMP(ICryptoGetTextPassword2)

    const SZItem *_items;
    const SZCallbacks &_calls;
    std::atomic<UInt64> _total;
    UString _password;
    bool _hasPassword;
public:
    std::atomic<bool> WasStopped;
    bool NeedsPassword = false;
    int ReadError = 0;

    CWriteCallback(const SZItem *items, const SZCallbacks &calls, const char *password):
        _items(items), _calls(calls), _total(0), _hasPassword(password != NULL), WasStopped(false)
    { if (password) _password = wide(password); }
    ~CWriteCallback() { _password.Wipe_and_Empty(); }
};

Z7_COM7F_IMF(CWriteCallback::SetTotal(UInt64 total)) { _total = total; return S_OK; }

Z7_COM7F_IMF(CWriteCallback::SetCompleted(const UInt64 *done))
{
    if (_calls.progress(_calls.context, done ? *done : 0, _total)) return S_OK;
    WasStopped = true;
    return E_ABORT;
}

Z7_COM7F_IMF(CWriteCallback::GetUpdateItemInfo(UInt32 index, Int32 *newData, Int32 *newProps, UInt32 *indexInArchive))
{
    const bool isNew = _items[index].keep < 0;
    if (newData) *newData = isNew;
    if (newProps) *newProps = isNew;
    if (indexInArchive) *indexInArchive = isNew ? (UInt32)(Int32)-1 : (UInt32)_items[index].keep;
    return S_OK;
}

Z7_COM7F_IMF(CWriteCallback::GetProperty(UInt32 index, PROPID id, PROPVARIANT *value))
{
    const SZItem &item = _items[index];
    const bool isFolder = S_ISDIR(item.mode);
    CPropVariant result;
    switch (id) {
        case kpidPath: result = wide(item.path); break;
        case kpidIsDir: result = isFolder; break;
        case kpidIsAnti: result = false; break;
        case kpidSize: result = (UInt64)(item.link ? strlen(item.link) : item.size); break;
        case kpidAttrib:
            result = (UInt32)((item.mode & 0xFFFF) << 16 | 0x8000 | (isFolder ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_ARCHIVE)
                              | (item.mode & 0222 ? 0 : FILE_ATTRIBUTE_READONLY));
            break;
        case kpidMTime: {
            FILETIME time;
            if (NWindows::NTime::UnixTime64_To_FileTime(item.modified, time)) result = time;
            break;
        }
        default: break;
    }
    return result.Detach(value);
}

Z7_COM7F_IMF(CWriteCallback::GetStream(UInt32 index, ISequentialInStream **inStream))
{
    *inStream = NULL;
    const SZItem &item = _items[index];
    if (S_ISDIR(item.mode)) return S_OK;
    if (item.link) {
        Create_BufInStream_WithNewBuffer(item.link, strlen(item.link), inStream);
        return S_OK;
    }
    CInFileStream *file = new CInFileStream;
    CMyComPtr<ISequentialInStream> holder = file;
    if (!file->Open(item.source)) { ReadError = errno ? errno : EIO; return E_ABORT; }
    *inStream = holder.Detach();
    return S_OK;
}

Z7_COM7F_IMF(CWriteCallback::SetOperationResult(Int32)) { return S_OK; }

Z7_COM7F_IMF(CWriteCallback::CryptoGetTextPassword(BSTR *password))
{
    if (_hasPassword) return StringToBstr(_password, password);
    NeedsPassword = true;
    return E_ABORT;
}

Z7_COM7F_IMF(CWriteCallback::CryptoGetTextPassword2(Int32 *isDefined, BSTR *password))
{
    *isDefined = _hasPassword;
    return StringToBstr(_password, password);
}

SZStatus sz_write(SZArchive *old, const char *output, const SZItem *items, uint32_t count,
                  const SZOptions *options, const SZCallbacks *callbacks)
{
    try {
        CMyComPtr<IOutArchive> writer;
        if (old) old->archive.QueryInterface(IID_IOutArchive, &writer);
        else CreateArchiver(&CLSID_Format7z, &IID_IOutArchive, (void **)&writer);
        CMyComPtr<ISetProperties> settings;
        if (writer) writer.QueryInterface(IID_ISetProperties, &settings);
        if (!settings) return SZ_FAILED;

        const wchar_t *names[] = { L"x", L"he" };
        CPropVariant values[2];
        values[0] = (UInt32)options->level;
        values[1] = options->hidesNames;
        if (settings->SetProperties(names, values, options->password ? 2 : 1) != S_OK) return SZ_FAILED;

        COutFileStream *file = new COutFileStream;
        CMyComPtr<IOutStream> stream = file;
        if (!file->Create_NEW(output)) return SZ_DISK_ERROR;
        CWriteCallback *callback = new CWriteCallback(items, *callbacks, options->password);
        CMyComPtr<IArchiveUpdateCallback> holder = callback;
        errno = 0;
        const HRESULT code = writer->UpdateItems(stream, count, callback);
        const int error = errno;
        const HRESULT closed = file->Close();
        if (callback->NeedsPassword) return SZ_PASSWORD_REQUIRED;
        if (callback->ReadError) { errno = callback->ReadError; return SZ_DISK_ERROR; }
        if (callback->WasStopped) return SZ_STOPPED;
        if (code == E_OUTOFMEMORY) return SZ_NO_MEMORY;
        if (code == S_FALSE) return SZ_DAMAGED;
        if (code == E_NOTIMPL) return SZ_UNSUPPORTED;
        if (code != S_OK || closed != S_OK) { errno = error ? error : EIO; return SZ_DISK_ERROR; }
        return SZ_SUCCESS;
    } catch (...) { return SZ_NO_MEMORY; }
}
